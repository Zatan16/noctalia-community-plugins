--!nonstrict
-- Umbriel data service for Keymap.
-- Umbriel exposes no keybinding registry over IPC, so this service reads the
-- active TOML configuration and its include files. Heavy work is sliced across
-- update ticks so no single callback exceeds the host CPU budget.

local SNAPSHOT_KEY = "keymap.snapshot"
local REFRESH_REQUEST_KEY = "keymap.refresh_request"
local MAX_FILES = 64
local MAX_SOURCE_BYTES = 512 * 1024
local MAX_HIDDEN_BYTES = 2 * 1024 * 1024
local EXACT_SOURCE_FINGERPRINT = "exact-v1"
local PARSE_LINE_SLICE = 25
local PARSE_SLICE_SECONDS = 0.005
local sliceStartedAt = nil

local function noteSliceStart()
	if type(os) == "table" and type(os.clock) == "function" then
		sliceStartedAt = os.clock()
	else
		sliceStartedAt = nil
	end
end

local function sliceExpired()
	if sliceStartedAt == nil then
		return false
	end
	return os.clock() - sliceStartedAt >= PARSE_SLICE_SECONDS
end

local refreshing = false
local refreshQueued = false
local lastRefreshRequest = nil
local pendingRefresh = false
local parseCoroutine = nil
local parseSource = ""
local parseUpdatedAt = ""
local parseGeneration = 0
local linesThisResume = 0
local fastTicks = false

local function setFastTicks(enabled)
	if fastTicks == enabled then return end
	if type(noctalia.setUpdateInterval) ~= "function" then return end
	fastTicks = enabled
	noctalia.setUpdateInterval(enabled and 60 or 1000)
end

local function config(key, fallback)
	local value = noctalia.getConfig(key)
	if value == nil then
		return fallback
	end
	return value
end

local function trim(value)
	if type(value) ~= "string" then
		return ""
	end
	return value:match("^%s*(.-)%s*$") or ""
end

local function env(name)
	return trim(noctalia.getenv(name))
end

local function detectedCompositor()
	local selected = trim(config("compositor", "auto")):lower()
	if selected ~= "" and selected ~= "auto" then
		if selected == "mango" then
			return "mangowc"
		end
		return selected
	end
	if env("UMBRIEL_SOCKET") ~= "" then
		return "umbriel"
	end
	if env("NIRI_SOCKET") ~= "" then
		return "niri"
	end
	if env("HYPRLAND_INSTANCE_SIGNATURE") ~= "" then
		return "hyprland"
	end
	if env("MANGO_INSTANCE_SIGNATURE") ~= "" then
		return "mangowc"
	end
	local desktop = (env("XDG_CURRENT_DESKTOP") .. ":" .. env("XDG_SESSION_DESKTOP")
		.. ":" .. env("DESKTOP_SESSION")):lower()
	if desktop:find("umbriel", 1, true) ~= nil then
		return "umbriel"
	end
	if desktop:find("niri", 1, true) ~= nil then
		return "niri"
	end
	if desktop:find("hyprland", 1, true) ~= nil then
		return "hyprland"
	end
	if desktop:find("mangowc", 1, true) ~= nil or desktop:find("mango", 1, true) ~= nil then
		return "mangowc"
	end
	return "unknown"
end

local function normalizePath(path)
	local absolute = path:sub(1, 1) == "/"
	local parts = {}
	for part in path:gmatch("[^/]+") do
		if part == ".." then
			if #parts > 0 and parts[#parts] ~= ".." then
				table.remove(parts)
			elseif not absolute then
				parts[#parts + 1] = part
			end
		elseif part ~= "." and part ~= "" then
			parts[#parts + 1] = part
		end
	end
	local normalized = table.concat(parts, "/")
	if absolute then
		return "/" .. normalized
	end
	return normalized ~= "" and normalized or "."
end

local function dirname(path)
	local directory = path:match("^(.*)/[^/]*$")
	return directory ~= nil and directory ~= "" and directory or "."
end

local function expandHome(path)
	if path == "~" then
		return env("HOME")
	end
	if path:sub(1, 2) == "~/" then
		return env("HOME") .. path:sub(2)
	end
	return path
end

local function sourcePath()
	local configured = trim(config("umbriel_config", ""))
	if configured == "" then
		configured = "~/.config/umbriel/config.toml"
	end
	local expanded = normalizePath(expandHome(configured))
	if noctalia.fileExists(expanded) then return expanded end

	local xdg = env("XDG_CONFIG_HOME")
	local configDir = normalizePath((xdg ~= "" and xdg or (env("HOME") .. "/.config")) .. "/umbriel")
	local candidates = {
		normalizePath(expandHome(env("UMBRIEL_CONFIG"))),
		normalizePath(configDir .. "/config.toml"),
	}
	for _, path in ipairs(candidates) do
		if path ~= "." and noctalia.fileExists(path) then return path end
	end

	local entries = noctalia.listDir(configDir)
	if type(entries) ~= "table" then return expanded end
	table.sort(entries)
	local bestPath, bestScore = nil, -1
	for _, name in ipairs(entries) do
		if type(name) == "string" and name:match("%.toml$") and name ~= "keymap.toml"
			and not name:lower():find("backup", 1, true) then
			local path = normalizePath(configDir .. "/" .. name)
			local source = noctalia.readFile(path)
			if type(source) == "string" and #source <= MAX_SOURCE_BYTES then
				local _, binds = source:gsub("%[keybinds%]", "")
				local _, includes = source:gsub("%[include", "")
				local score = binds * 20 + includes * 2
				if name:lower():find("config", 1, true) then score = score + 5 end
				if score > bestScore then bestPath, bestScore = path, score end
			end
		end
	end
	return bestScore > 0 and bestPath or expanded
end

local function resolveInclude(currentFile, path)
	local expanded = expandHome(path)
	if expanded:sub(1, 1) == "/" then
		return normalizePath(expanded)
	end
	return normalizePath(dirname(currentFile) .. "/" .. expanded)
end

local MODIFIER_ALIASES = {
	mod = "SUPER", super = "SUPER", win = "SUPER", logo = "SUPER",
	meta = "SUPER", mod4 = "SUPER", super_l = "SUPER", super_r = "SUPER",
	ctrl = "CTRL", control = "CTRL", ctrl_l = "CTRL", ctrl_r = "CTRL",
	shift = "SHIFT", shift_l = "SHIFT", shift_r = "SHIFT",
	alt = "ALT", option = "ALT", mod1 = "ALT", alt_l = "ALT", alt_r = "ALT",
}

local KEY_NAMES = {
	RETURN = "Enter", SPACE = "Space", ESCAPE = "Esc", PRINT = "PrtSc",
	PRIOR = "PgUp", NEXT = "PgDn", PAGE_UP = "PgUp", PAGE_DOWN = "PgDn",
	BRACKETLEFT = "[", BRACKETRIGHT = "]",
	LEFT = "Left", RIGHT = "Right", UP = "Up", DOWN = "Down",
	EQUAL = "=", MINUS = "-", PLUS = "+",
	COMMA = ",", PERIOD = ".", SEMICOLON = ";", APOSTROPHE = "'", GRAVE = "`",
	SLASH = "/", BACKSLASH = "\\",
	WHEELUP = "Scroll Up", WHEELDOWN = "Scroll Down", WHEELLEFT = "Scroll Left", WHEELRIGHT = "Scroll Right",
	WHEELSCROLLUP = "Scroll Up", WHEELSCROLLDOWN = "Scroll Down",
	WHEELSCROLLLEFT = "Scroll Left", WHEELSCROLLRIGHT = "Scroll Right",
	MOUSELEFT = "Left Click", MOUSERIGHT = "Right Click", MOUSEMIDDLE = "Middle Click",
	MOUSEFORWARD = "Mouse Forward", MOUSEBACK = "Mouse Back",
	MOUSE_DOWN = "Scroll Down", MOUSE_UP = "Scroll Up",
	XF86AUDIORAISEVOLUME = "Vol Up", XF86AUDIOLOWERVOLUME = "Vol Down",
	XF86AUDIOMUTE = "Mute", XF86AUDIOMICMUTE = "Mic Mute",
	XF86AUDIOPLAY = "Play", XF86AUDIOPAUSE = "Pause", XF86AUDIONEXT = "Next",
	XF86AUDIOPREV = "Prev", XF86AUDIOSTOP = "Stop", XF86AUDIOMEDIA = "Media",
	XF86MONBRIGHTNESSUP = "Bright Up", XF86MONBRIGHTNESSDOWN = "Bright Down",
}

local function splitCombo(combo)
	combo = trim(combo)
	local submap = false
	local sub = combo:match("^submap%b[],%s*(.*)$")
	if sub ~= nil then
		combo = sub
		submap = true
	end
	local modifiers = {}
	local mainKey = ""
	local seen = {}
	for part in combo:gmatch("[^+]+") do
		local item = trim(part)
		local modifier = MODIFIER_ALIASES[item:lower()]
		if modifier ~= nil then
			if not seen[modifier] then
				seen[modifier] = true
				modifiers[#modifiers + 1] = modifier
			end
		elseif item ~= "" then
			mainKey = item
		end
	end
	local displayKey = KEY_NAMES[mainKey:upper()] or mainKey
	local signatureParts = {}
	for _, modifier in ipairs(modifiers) do signatureParts[#signatureParts + 1] = modifier:lower() end
	if mainKey ~= "" then signatureParts[#signatureParts + 1] = mainKey:lower() end
	return modifiers, displayKey, mainKey, table.concat(signatureParts, "+"), submap
end

-- Decode a TOML basic or literal string beginning at `startAt`. Returns the
-- decoded value and the position just after the closing quote.
local TOML_ESCAPES = {
	n = "\n", r = "\r", t = "\t", b = "\b", f = "\f",
	["\\"] = "\\", ['"'] = '"', ["'"] = "'",
}

local function decodeTomlString(text, startAt)
	local start = startAt or 1
	while start <= #text and text:sub(start, start):match("%s") do start = start + 1 end
	local quote = text:sub(start, start)
	if quote ~= '"' and quote ~= "'" then return nil, nil end
	if text:sub(start, start + 2) == quote .. quote .. quote then
		local closeAt = text:find(quote .. quote .. quote, start + 3, true)
		if closeAt == nil then return nil, nil end
		local raw = text:sub(start + 3, closeAt - 1)
		if quote == '"' then
			raw = raw:gsub("\\\n%s*", ""):gsub("\\(.)", TOML_ESCAPES)
		end
		return raw, closeAt + 3
	end
	local output = {}
	local escaped = false
	local index = start + 1
	if quote == "'" then
		local closeAt = text:find("'", index, true)
		if closeAt == nil then return nil, nil end
		return text:sub(index, closeAt - 1), closeAt + 1
	end
	while index <= #text do
		local char = text:sub(index, index)
		if escaped then
			output[#output + 1] = TOML_ESCAPES[char] or char
			escaped = false
		elseif char == "\\" then
			escaped = true
		elseif char == '"' then
			return table.concat(output), index + 1
		else
			output[#output + 1] = char
		end
		index = index + 1
	end
	return nil, nil
end

-- Strip a TOML `#` comment outside strings. Returns code, comment.
local function stripTomlComment(line)
	if line:find("#") == nil and line:find('["\']') == nil then
		return line, nil
	end
	local quote = nil
	local escaped = false
	local index = 1
	while index <= #line do
		local char = line:sub(index, index)
		if quote ~= nil then
			if quote == '"' and escaped then
				escaped = false
			elseif quote == '"' and char == "\\" then
				escaped = true
			elseif char == quote then
				quote = nil
			end
		elseif char == '"' or char == "'" then
			quote = char
		elseif char == "#" then
			return line:sub(1, index - 1), line:sub(index + 1)
		end
		index = index + 1
	end
	return line, nil
end

-- Find a key/value separator outside quotes and inline tables. Returns the
-- byte offset of `=` or nil.
local function topLevelEquals(text)
	local quote = nil
	local escaped = false
	local depth = 0
	local index = 1
	while index <= #text do
		local char = text:sub(index, index)
		if quote ~= nil then
			if quote == '"' and escaped then
				escaped = false
			elseif quote == '"' and char == "\\" then
				escaped = true
			elseif char == quote then
				quote = nil
			end
		elseif char == '"' or char == "'" then
			quote = char
		elseif char == "{" or char == "[" then
			depth = depth + 1
		elseif char == "}" or char == "]" then
			depth = math.max(0, depth - 1)
		elseif char == "=" and depth == 0 then
			return index
		end
		index = index + 1
	end
	return nil
end

-- True when a TOML value is syntactically closed (strings closed, inline
-- tables/arrays balanced). Used only to accumulate multiline inline tables.
local function valueComplete(text)
	local quote = nil
	local escaped = false
	local depth = 0
	local index = 1
	while index <= #text do
		local char = text:sub(index, index)
		if quote ~= nil then
			if quote == '"' and escaped then
				escaped = false
			elseif quote == '"' and char == "\\" then
				escaped = true
			elseif char == quote then
				quote = nil
			end
		elseif char == '"' or char == "'" then
			quote = char
		elseif char == "{" or char == "[" then
			depth = depth + 1
		elseif char == "}" or char == "]" then
			depth = depth - 1
		end
		index = index + 1
	end
	return quote == nil and depth <= 0
end

local function splitTopLevel(text, separator)
	local parts = {}
	local quote = nil
	local escaped = false
	local depth = 0
	local start = 1
	local index = 1
	while index <= #text do
		local char = text:sub(index, index)
		if quote ~= nil then
			if quote == '"' and escaped then
				escaped = false
			elseif quote == '"' and char == "\\" then
				escaped = true
			elseif char == quote then
				quote = nil
			end
		elseif char == '"' or char == "'" then
			quote = char
		elseif char == "{" or char == "[" then
			depth = depth + 1
		elseif char == "}" or char == "]" then
			depth = depth - 1
		elseif char == separator and depth == 0 then
			parts[#parts + 1] = text:sub(start, index - 1)
			start = index + 1
		end
		index = index + 1
	end
	parts[#parts + 1] = text:sub(start)
	return parts
end

local function parseBindValue(rawValue)
	local value = trim(rawValue)
	local action, release, hasTable = "", "", false
	if value:sub(1, 1) == "{" then
		hasTable = true
		local inner = value:sub(2, -2)
		for _, field in ipairs(splitTopLevel(inner, ",")) do
			local eq = topLevelEquals(field)
			if eq ~= nil then
				local keyText = trim(field:sub(1, eq - 1))
				local key = keyText
				if keyText:sub(1, 1) == '"' or keyText:sub(1, 1) == "'" then
					key = decodeTomlString(keyText, 1) or keyText
				end
				local fieldValue = trim(field:sub(eq + 1))
				if key == "action" then
					action = decodeTomlString(fieldValue, 1) or ""
				elseif key == "release" then
					release = decodeTomlString(fieldValue, 1) or ""
				end
			end
		end
	else
		action = decodeTomlString(value, 1) or ""
	end
	return action, release, hasTable
end

local function actionCategory(action, verb)
	local lower = action:lower()
	if lower:find("noctalia", 1, true) ~= nil
		and (lower:find(" msg ", 1, true) ~= nil or lower:find(" ipc ", 1, true) ~= nil)
	then
		return noctalia.tr("category.noctalia")
	end
	return noctalia.tr("category.other")
end

local function slug(value)
	local id = value:lower():gsub("[^%a%d]+", "-"):gsub("^-+", ""):gsub("-+$", "")
	return id ~= "" and id or "category"
end

local function xorByte(left, right)
	local result = 0
	local place = 1
	for _ = 1, 8 do
		local leftBit = left % 2
		local rightBit = right % 2
		if leftBit ~= rightBit then result = result + place end
		left = math.floor(left / 2)
		right = math.floor(right / 2)
		place = place * 2
	end
	return result
end

local xorByteFast = type(bit32) == "table" and type(bit32.bxor) == "function" and bit32.bxor or xorByte

local function stableFingerprint(value)
	local hash = 2166136261
	for index = 1, #value do
		local low = hash % 256
		hash = hash - low + xorByteFast(low, value:byte(index))
		hash = (hash * 403 + (hash % 256) * 16777216) % 4294967296
	end
	return string.format("%08x", hash)
end

local function stableBindId(fields)
	local identity = {}
	for _, value in ipairs(fields) do
		local field = tostring(value or "")
		identity[#identity + 1] = tostring(#field) .. ":" .. field
	end
	return "umbriel:" .. table.concat(identity)
end

local function sourceLines(source)
	local lines = {}
	for line in (source .. "\n"):gmatch("([^\n]*)\n") do lines[#lines + 1] = line end
	return lines
end

local function hexDecode(value)
	if value == "" or #value % 2 ~= 0 or value:find("[^0-9a-f]") ~= nil then return nil end
	local output = {}
	for index = 1, #value, 2 do output[#output + 1] = string.char(tonumber(value:sub(index, index + 1), 16)) end
	return table.concat(output)
end

local function hiddenBlockAt(lines, startLine)
	local namespace = "^([\t ]*)# Keymap hidden "
	if lines[startLine]:match(namespace) == nil then return nil, startLine, false end
	local indent, blockId, originalFingerprint = lines[startLine]:match(
		namespace .. "v1 begin ([0-9a-f]+) ([0-9a-f]+)$"
	)
	if indent == nil or #blockId ~= 8 or #originalFingerprint ~= 8 then return nil, startLine, true end
	local marker = indent .. "# Keymap hidden v1"
	local escaped = marker:gsub("(%W)", "%%%1")
	local encoded, cursor = {}, startLine + 1
	while cursor <= #lines do
		local chunk = lines[cursor]:match("^" .. escaped .. " data ([0-9a-f]+)$")
		if chunk ~= nil then
			if #chunk > 96 or #chunk % 2 ~= 0 then return nil, cursor, true end
			encoded[#encoded + 1] = chunk
			cursor = cursor + 1
		else
			local endId = lines[cursor]:match("^" .. escaped .. " end ([0-9a-f]+)$")
			if endId == nil then return nil, math.max(startLine, cursor - 1), true end
			local original = hexDecode(table.concat(encoded))
			if #encoded == 0 or endId ~= blockId or original == nil or original == ""
				or #original > MAX_HIDDEN_BYTES or stableFingerprint(original) ~= originalFingerprint
				or stableFingerprint("Umbriel\0" .. original) ~= blockId then return nil, cursor, true end
			return { block_id = blockId, original = original, original_fingerprint = originalFingerprint,
				raw_snippet = table.concat(lines, "\n", startLine, cursor) }, cursor, true
		end
	end
	return nil, #lines, true
end

local function categoryHeading(comment)
	if type(comment) ~= "string" then return nil end
	local text = trim(comment)
	local inner = text:match("^%-%-+%s*(.-)%s*%-%-+$")
	if inner ~= nil and inner ~= "" and not inner:match("^=+$") then
		return inner
	end
	return nil
end

local function parseActionFields(action)
	action = trim(action)
	local verb, rest = action:match("^(%S+)%s*(.*)$")
	if verb == nil then return nil end
	-- Native actions carry the whole action string in `command`, matching
	-- the writer/panel round trip for editable command fields.
	local command = action
	local kind = "native"
	local dispatcher = verb
	if verb == "spawn" or verb == "spawn-floating" then
		command = trim(rest)
		kind = "shell"
	end
	return dispatcher, kind, command, action
end

local function buildBind(combo, actionText, provenance, categoryOverride, descriptionOverride, submap)
	local modifiers, key, rawKey, signature, hasSubmap = splitCombo(combo)
	local action = trim(actionText)
	if rawKey == "" or action == "" then return nil end
	local dispatcher, kind, command = parseActionFields(action)
	if dispatcher == nil then return nil end
	local description = descriptionOverride
	local hasOverlayTitle = type(description) == "string" and description ~= ""
	if not hasOverlayTitle then
		if kind == "shell" and command ~= "" then
			description = noctalia.tr("actions.run", { command = command })
		else
			description = noctalia.tr("actions.native", { action = action })
		end
	end
	local bind = {
		id = stableBindId({ signature, dispatcher, action, tostring(provenance.source or ""), tostring(provenance.start_line or 0) }),
		modifiers = modifiers, key = key, description = description, dispatcher = dispatcher,
		activation = provenance.activation or "press", command = command, command_kind = kind, action = action,
		has_overlay_title = hasOverlayTitle,
		source = provenance.source, start_line = provenance.start_line,
		end_line = provenance.end_line, raw_snippet = provenance.raw_snippet or "",
		fingerprint = EXACT_SOURCE_FINGERPRINT,
		managed = false,
		capabilities = {
			combo = not (hasSubmap or provenance.submap == true), category = true, description = true,
			command = true, native_spawn = false, activation = true,
		},
		_rawKey = rawKey, _signature = signature,
		_category = categoryOverride or actionCategory(action, dispatcher),
	}
	if provenance.activation == "release" and provenance.displayCategory == nil then
		bind._category = categoryOverride or actionCategory(action, dispatcher)
	end
	return bind
end

local function cleanBind(bind)
	return {
		id = bind.id, modifiers = bind.modifiers, key = bind.key,
		keys = { bind._rawKey },
		description = bind.description, dispatcher = bind.dispatcher,
		activation = bind.activation or "press", command = bind.command, command_kind = bind.command_kind,
		action = bind.action,
		has_overlay_title = bind.has_overlay_title,
		source = bind.source, start_line = bind.start_line, end_line = bind.end_line,
		raw_snippet = bind.raw_snippet, fingerprint = bind.fingerprint,
		managed = bind.managed == true, capabilities = bind.capabilities,
	}
end

local function mergeSequential(binds)
	local groups = {}
	for index, bind in ipairs(binds) do
		local number = bind._rawKey:match("^%d+$") and tonumber(bind._rawKey) or nil
		local template, replacements = bind.description:gsub("%f[%d]%d+%f[%D]", "%%N%%")
		if number ~= nil and replacements > 0 then
			local signature = table.concat(bind.modifiers, "+") .. "|" .. bind.dispatcher .. "|" .. template
			groups[signature] = groups[signature] or {}
			groups[signature][#groups[signature] + 1] = { index = index, number = number, bind = bind }
		end
	end
	local replacements = {}
	local skipped = {}
	for _, group in pairs(groups) do
		table.sort(group, function(a, b)
			return a.number == b.number and a.index < b.index or a.number < b.number
		end)
		local runStart = 1
		for cursor = 2, #group + 1 do
			local continues = cursor <= #group and group[cursor].number == group[cursor - 1].number + 1
			if not continues then
				if cursor - runStart >= 3 then
					local first = group[runStart]
					local last = group[cursor - 1]
					local range = tostring(first.number) .. "-" .. tostring(last.number)
					local merged = cleanBind(first.bind)
					merged.id = "range:" .. first.bind.id .. ":" .. last.bind.id
					merged.key = range
					merged.keys = nil
					merged.description = first.bind.description:gsub("%f[%d]%d+%f[%D]", range, 1)
					replacements[first.index] = merged
					for item = runStart + 1, cursor - 1 do
						skipped[group[item].index] = true
					end
				end
				runStart = cursor
			end
		end
	end
	local output = {}
	for index, bind in ipairs(binds) do
		if replacements[index] ~= nil then
			output[#output + 1] = replacements[index]
		elseif not skipped[index] then
			output[#output + 1] = cleanBind(bind)
		end
	end
	return output
end

local function mergeSimilar(binds)
	local grouped = {}
	local order = {}
	for index, bind in ipairs(binds) do
		local signature = "action:" .. tostring(bind.dispatcher) .. "\0" .. tostring(bind.action)
		local group = grouped[signature]
		if group == nil then
			group = { first = index, parts = {} }
			grouped[signature] = group
			order[#order + 1] = signature
		end
		group.parts[#group.parts + 1] = bind
	end
	local mergedAt = {}
	local swallowed = {}
	for _, signature in ipairs(order) do
		local group = grouped[signature]
		if #group.parts > 1 then
			local first = group.parts[1]
			local combos = {}
			local ids = {}
			for _, part in ipairs(group.parts) do
				combos[#combos + 1] = { modifiers = part.modifiers, key = part.key }
				ids[#ids + 1] = part.id
			end
			mergedAt[group.first] = {
				id = "similar:" .. table.concat(ids, "|"),
				modifiers = {}, key = combos[1].key, combos = combos,
				description = first.description, dispatcher = first.dispatcher,
				activation = first.activation or "press",
				command = first.command, action = first.action,
				capabilities = {
					combo = false, category = false, description = false,
					command = false, activation = false,
				},
			}
			for partIndex = 2, #group.parts do swallowed[group.parts[partIndex]] = true end
		end
	end
	local output = {}
	for index, bind in ipairs(binds) do
		if mergedAt[index] ~= nil then
			output[#output + 1] = mergedAt[index]
		elseif not swallowed[bind] then
			output[#output + 1] = bind
		end
	end
	return output
end

local function buildCategories(records)
	local showUndescribed = config("show_undescribed", true) == true
	local shouldMerge = config("merge_sequential", true) == true
	local shouldMergeSimilar = config("merge_similar", false) == true
	local byName = {}
	local order = {}
	local seen = {}
	local total = 0
	for _, bind in ipairs(records) do
		if not bind._overridden and (showUndescribed or bind.has_overlay_title ~= false) then
			if not seen[bind._category] then
				seen[bind._category] = true
				order[#order + 1] = bind._category
			end
			byName[bind._category] = byName[bind._category] or {}
			byName[bind._category][#byName[bind._category] + 1] = bind
			total = total + 1
		end
	end
	local categories = {}
	local usedIds = {}
	for _, name in ipairs(order) do
		local baseId = slug(name)
		local id = baseId
		local suffix = 2
		while usedIds[id] do
			id = baseId .. "-" .. tostring(suffix)
			suffix = suffix + 1
		end
		usedIds[id] = true
		local binds = byName[name]
		local output = {}
		if shouldMerge then
			output = mergeSequential(binds)
		else
			for _, bind in ipairs(binds) do output[#output + 1] = cleanBind(bind) end
		end
		if shouldMergeSimilar then output = mergeSimilar(output) end
		categories[#categories + 1] = { id = id, name = name, binds = output }
	end
	return categories, total
end

local function parseBindSnippet(snippet)
	local lines = sourceLines(snippet)
	local markedCategory, markedDescription = nil, nil
	local bindLines = {}
	for _, raw in ipairs(lines) do
		local code, comment = stripTomlComment(raw)
		local trimmedCode = trim(code)
		local commentText = trim(comment)
		local cat = commentText:match("^Keymap bind%-category:%s*(.-)$")
		if cat ~= nil and cat ~= "" then
			markedCategory = cat
		else
			local desc = commentText:match("^Keymap bind%-description:%s*(.-)$")
			if desc ~= nil and desc ~= "" then
				markedDescription = desc
			end
		end
		if trimmedCode ~= "" then bindLines[#bindLines + 1] = trimmedCode end
	end
	local text = table.concat(bindLines, "\n")
	local eq = topLevelEquals(text)
	if eq == nil then return nil end
	local keyText = trim(text:sub(1, eq - 1))
	local keyValue = keyText
	if keyText:sub(1, 1) == '"' or keyText:sub(1, 1) == "'" then
		keyValue = decodeTomlString(keyText, 1) or keyText
	end
	local valueText = trim(text:sub(eq + 1))
	local action, release = parseBindValue(valueText)
	local activation = "press"
	if action == "" and release ~= "" then
		action = release
		activation = "release"
	end
	if trim(action) == "unbind" or trim(action) == "" then return nil end
	local dispatcher, kind, command, normalized = parseActionFields(action)
	if dispatcher == nil then return nil end
	return keyValue, normalized, dispatcher, kind, command, activation, markedCategory, markedDescription
end

local function hiddenTarget(block, path, startLine, endLine, inheritedCategory)
	local combo, action, dispatcher, kind, command, activation, markedCategory, markedDescription =
		parseBindSnippet(block.original)
	if combo == nil then return nil end
	local modifiers, key, rawKey, signature, _ = splitCombo(combo)
	if rawKey == "" or action == "" then return nil end
	local description = markedDescription
	if description == nil or description == "" then
		if kind == "shell" and command ~= "" then
			description = noctalia.tr("actions.run", { command = command })
		else
			description = noctalia.tr("actions.native", { action = action })
		end
	end
	return {
		hidden = true, id = "hidden:umbriel:" .. stableFingerprint(path .. "\0" .. tostring(startLine) .. "\0" .. block.block_id),
		source = path, start_line = startLine, end_line = endLine,
		raw_snippet = block.raw_snippet, fingerprint = stableFingerprint(block.raw_snippet),
		original_fingerprint = block.original_fingerprint, modifiers = modifiers, key = key,
		description = description, dispatcher = dispatcher, command = command, command_kind = kind,
		action = action, activation = activation,
		category = markedCategory or inheritedCategory or actionCategory(action, dispatcher),
		has_overlay_title = markedDescription ~= nil and markedDescription ~= "",
		capabilities = { restore = true, delete = true }, _signature = signature,
	}
end

local function parseConfig(root, rootSource)
	local records = {}
	local hidden = {}
	local activeByCombo = {}
	local warnings = {}
	local warningSeen = {}
	local visiting = {}
	local filesRead = 0
	local fatalError = nil

	local function warn(value)
		if not warningSeen[value] then
			warningSeen[value] = true
			warnings[#warnings + 1] = value
		end
	end

	local function decodeStringArray(text)
		local result = {}
		local index = 1
		local length = #text
		while index <= length do
			local char = text:sub(index, index)
			if char == '"' or char == "'" then
				local value, nextAt = decodeTomlString(text, index)
				if value ~= nil then result[#result + 1] = value end
				index = nextAt or (length + 1)
			else
				index = index + 1
			end
		end
		return result
	end

	local parseFile
	parseFile = function(path, optional, providedSource)
		if visiting[path] then
			warn("umbriel_include_cycle:" .. path)
			return
		end
		if filesRead >= MAX_FILES then
			warn("umbriel_file_limit_reached")
			return
		end
		local source = providedSource or noctalia.readFile(path)
		if type(source) ~= "string" then
			warn((optional and "umbriel_optional_include_missing:" or "umbriel_include_unreadable:") .. path)
			if not optional then
				fatalError = "umbriel_required_include_missing"
			end
			return
		end
		filesRead = filesRead + 1
		visiting[path] = true
		if #source > MAX_SOURCE_BYTES then
			source = source:sub(1, MAX_SOURCE_BYTES)
			warn("umbriel_source_truncated:" .. path)
		end

		if source:find("# Keymap hidden ", 1, true) ~= nil then
			local hiddenLines = sourceLines(source)
			local hiddenCategory = nil
			local hiddenCursor = 1
			while hiddenCursor <= #hiddenLines do
				local block, blockEnd, candidate = hiddenBlockAt(hiddenLines, hiddenCursor)
				if candidate then
					if block == nil then
						warn("hidden_block_invalid:" .. path .. ":" .. tostring(hiddenCursor))
					else
						local target = hiddenTarget(block, path, hiddenCursor, blockEnd, hiddenCategory)
						if target ~= nil then hidden[#hidden + 1] = target end
					end
					hiddenCursor = blockEnd + 1
				else
					local _, comment = stripTomlComment(hiddenLines[hiddenCursor])
					local heading = categoryHeading(comment)
					if heading ~= nil then hiddenCategory = heading end
					hiddenCursor = hiddenCursor + 1
				end
			end
		end

		local lowerSource = source:lower()
		if lowerSource:find("keybinds", 1, true) == nil and lowerSource:find("include", 1, true) == nil then
			visiting[path] = nil
			return
		end

		local currentTable = nil
		local inKeybinds = false
		local includeKind = nil
		local includeText = nil
		local currentCategory = nil
		local pendingCategory = nil
		local pendingDescription = nil
		local pendingLines = nil
		local pendingStart = nil
		local pendingCombo = nil
		local pendingValueParts = nil
		local pendingBindLines = nil
		local pendingActivation = "press"
		local lineNumber = 0
		local includeFirstLine = nil

		local function clearPending()
			pendingCategory = nil
			pendingDescription = nil
			pendingLines = nil
			pendingStart = nil
			pendingCombo = nil
			pendingValueParts = nil
			pendingBindLines = nil
		end

		local function finishBind()
			local rawSnippet = table.concat(pendingLines or pendingBindLines or {}, "\n")
			local valueText = table.concat(pendingValueParts or {}, "\n")
			local action, release = parseBindValue(valueText)
			local activation = pendingActivation or "press"
			if action == "" and release ~= "" then
				action = release
				activation = "release"
			end
			local cleaned = trim(action)
			if cleaned ~= "" then
				local modifiers, key, rawKey, signature, _ = splitCombo(pendingCombo)
				if rawKey ~= "" then
					if cleaned == "unbind" then
						local previous = activeByCombo[signature]
						if previous ~= nil then previous._overridden = true end
						activeByCombo[signature] = nil
					else
						local dispatcher, kind, command, normalized = parseActionFields(cleaned)
						if dispatcher ~= nil then
							local previous = activeByCombo[signature]
							if previous ~= nil then previous._overridden = true end
							local bind = buildBind(
								pendingCombo, normalized,
								{
									source = path, start_line = pendingStart or lineNumber,
									end_line = lineNumber, raw_snippet = rawSnippet,
									activation = activation,
								},
								pendingCategory or currentCategory,
								pendingDescription
							)
							if bind ~= nil then
								records[#records + 1] = bind
								activeByCombo[bind._signature] = bind
							end
						end
					end
				end
			end
			clearPending()
		end

		for rawLine in (source .. "\n"):gmatch("([^\n]*)\n") do
			lineNumber = lineNumber + 1
			linesThisResume = linesThisResume + 1
			if linesThisResume >= PARSE_LINE_SLICE or sliceExpired() then
				linesThisResume = 0
				coroutine.yield()
			end

			local code, comment = stripTomlComment(rawLine)
			local stripped = trim(code)

			-- Accumulating a multiline include array.
			if includeKind ~= nil and includeText ~= nil then
				includeText[#includeText + 1] = code
				local joined = table.concat(includeText, "\n")
				if valueComplete(joined) then
					local array = joined:match("%[%s*(.-)%s*%]")
					local optional = includeKind == "optional"
					includeKind = nil
					includeText = nil
					if array ~= nil then
						for _, includePath in ipairs(decodeStringArray(array)) do
							parseFile(resolveInclude(path, includePath), optional)
						end
					end
				end
			elseif includeKind ~= nil and stripped ~= "" and stripped:sub(1, 1) ~= "[" and stripped:find("files%s*=") ~= nil then
				local eq = topLevelEquals(code)
				if eq ~= nil then
					local valueText = trim(code:sub(eq + 1))
					if valueComplete(valueText) then
						local array = valueText:match("%[(.-)%]")
						local optional = includeKind == "optional"
						includeKind = nil
						includeText = nil
						if array ~= nil then
							for _, includePath in ipairs(decodeStringArray(array)) do
								parseFile(resolveInclude(path, includePath), optional)
							end
						end
					else
						includeText = { valueText }
					end
				end
			elseif pendingCombo ~= nil then
				-- Accumulating a multiline bind value.
				pendingBindLines[#pendingBindLines + 1] = rawLine
				pendingValueParts[#pendingValueParts + 1] = code
				if valueComplete(table.concat(pendingValueParts, "\n")) then
					finishBind()
				end
			else
				local header = stripped:match("^%[(.-)%]$")
				if header ~= nil then
					local inner = trim(header)
					if inner:sub(1, 1) == "[" and inner:sub(-1) == "]" then
						inner = trim(inner:sub(2, -2))
					end
					currentTable = inner
					inKeybinds = currentTable == "keybinds"
					if inKeybinds then
						currentCategory = nil
					end
					if currentTable == "include" then
						includeKind = "required"
						includeText = nil
					elseif currentTable == "include.optional" then
						includeKind = "optional"
						includeText = nil
					else
						includeKind = nil
						includeText = nil
					end
					if not inKeybinds then clearPending() end
				elseif inKeybinds then
					local commentText = trim(comment)
					local markerCategory = commentText:match("^Keymap bind%-category:%s*(.-)$")
					local markerDescription = commentText:match("^Keymap bind%-description:%s*(.-)$")
					if markerCategory ~= nil and markerCategory ~= "" then
						pendingCategory = markerCategory
						pendingLines = pendingLines or {}
						pendingLines[#pendingLines + 1] = rawLine
						pendingStart = pendingStart or lineNumber
					elseif markerDescription ~= nil and markerDescription ~= "" then
						pendingDescription = markerDescription
						pendingLines = pendingLines or {}
						pendingLines[#pendingLines + 1] = rawLine
						pendingStart = pendingStart or lineNumber
					elseif stripped ~= "" then
						local eq = topLevelEquals(stripped)
						if eq ~= nil then
							local keyText = trim(stripped:sub(1, eq - 1))
							local combo = keyText
							if keyText:sub(1, 1) == '"' or keyText:sub(1, 1) == "'" then
								combo = decodeTomlString(keyText, 1) or keyText
							end
							local valueText = trim(stripped:sub(eq + 1))
							pendingCombo = combo
							pendingValueParts = { valueText }
							pendingBindLines = pendingLines or {}
							pendingBindLines[#pendingBindLines + 1] = rawLine
							pendingLines = pendingBindLines
							pendingStart = pendingStart or lineNumber
							pendingActivation = "press"
							if valueComplete(valueText) then
								finishBind()
							end
						else
							if pendingLines ~= nil then clearPending() end
						end
					elseif commentText == "" then
						if pendingLines ~= nil then clearPending() end
					else
						local heading = categoryHeading(comment)
						if heading ~= nil then
							currentCategory = heading
						end
						if pendingLines ~= nil then clearPending() end
					end
				end
			end
		end
		visiting[path] = nil
	end

	parseFile(root, false, rootSource)
	local categories, total = buildCategories(records)
	return categories, total, hidden, warnings, fatalError
end

local function snapshot(status, source, errorCode, categories, total, warnings, updatedAt, hidden, errorDetail)
	return {
		status = status,
		error = errorCode or "",
		error_detail = errorDetail or "",
		compositor = "Umbriel",
		source = source,
		updated_at = updatedAt or "",
		total = total or 0,
		categories = categories or {},
		warnings = warnings or {},
		hidden = hidden or {},
	}
end

local function finishRefresh()
	refreshing = false
	if refreshQueued then
		refreshQueued = false
		refresh()
	end
end

function refresh()
	if detectedCompositor() ~= "umbriel" then
		parseGeneration = parseGeneration + 1
		parseCoroutine = nil
		refreshing = false
		refreshQueued = false
		setFastTicks(false)
		return
	end
	if refreshing then
		refreshQueued = true
		return
	end
	refreshing = true
	parseGeneration = parseGeneration + 1
	local generation = parseGeneration
	local source = sourcePath()
	parseSource = source
	parseUpdatedAt = os.date("%H:%M:%S")
	noctalia.state.set(
		SNAPSHOT_KEY,
		snapshot("loading", source, "", {}, 0, {}, "", {})
	)

	local rootSource = noctalia.readFile(source)
	if type(rootSource) ~= "string" then
		noctalia.state.set(
			SNAPSHOT_KEY,
			snapshot("error", source, "umbriel_config_unreadable", {}, 0, {}, parseUpdatedAt)
		)
		finishRefresh()
		return
	end

	parseCoroutine = coroutine.create(function()
		local categories, total, hidden, warnings, fatalError = parseConfig(source, rootSource)
		if generation ~= parseGeneration then
			return
		end
		if fatalError ~= nil then
			noctalia.state.set(
				SNAPSHOT_KEY,
				snapshot("error", source, fatalError, {}, 0, warnings, parseUpdatedAt)
			)
		elseif total == 0 and #hidden == 0 then
			noctalia.state.set(
				SNAPSHOT_KEY,
				snapshot("error", source, "umbriel_no_binds", {}, 0, warnings, parseUpdatedAt)
			)
		else
			noctalia.state.set(
				SNAPSHOT_KEY,
				snapshot("ready", source, "", categories, total, warnings, parseUpdatedAt, hidden)
			)
		end
	end)
	pumpParse()
end

function pumpParse()
	if parseCoroutine == nil then
		return
	end
	noteSliceStart()
	linesThisResume = 0
	local ok, err = coroutine.resume(parseCoroutine)
	if not ok then
		parseCoroutine = nil
		setFastTicks(false)
		noctalia.state.set(
			SNAPSHOT_KEY,
			snapshot("error", parseSource, "umbriel_parse_failed", {}, 0, {}, parseUpdatedAt, {}, tostring(err))
		)
		finishRefresh()
		return
	end
	if coroutine.status(parseCoroutine) == "dead" then
		parseCoroutine = nil
		setFastTicks(false)
		finishRefresh()
		return
	end
	setFastTicks(true)
end

function onIpc(event, _payload)
	if event == "refresh" then
		local current = tonumber(noctalia.state.get(REFRESH_REQUEST_KEY)) or 0
		noctalia.state.set(REFRESH_REQUEST_KEY, current + 1)
	end
end

function onConfigChanged()
	pendingRefresh = true
end

function update()
	if pendingRefresh then
		pendingRefresh = false
		refresh()
	elseif parseCoroutine ~= nil then
		pumpParse()
	else
		setFastTicks(false)
	end
end

lastRefreshRequest = noctalia.state.get(REFRESH_REQUEST_KEY)
noctalia.state.watch(REFRESH_REQUEST_KEY, function(request)
	if request ~= lastRefreshRequest then
		lastRefreshRequest = request
		pendingRefresh = true
		if detectedCompositor() == "umbriel" then
			local current = noctalia.state.get(SNAPSHOT_KEY)
			local source = type(current) == "table" and current.source or nil
			noctalia.state.set(SNAPSHOT_KEY, snapshot("loading", source, "", {}, 0, {}, "", {}))
		end
	end
end)

refresh()
