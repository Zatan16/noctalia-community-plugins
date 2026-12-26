-- Umbriel service + writer regression test against an in-memory config.
local files = {
	["/fixture/config.toml"] = [=[
# Umbriel fixture
[include.optional]
files = ["extra.toml"]

[keybinds]
# --- Apps ---
"Mod+T" = "spawn kitty"
"Mod+Return" = { action = "spawn dropkitty toggle", repeat = false, allow_when_locked = true }
"Mod+W" = "window-close"
"Mod+Q" = { release = "session-quit" }

# --- Windows ---
"Mod+M" = { action = "window-toggle-maximize", repeat = false }

[[window_rule]]
match = "kitty"
]=],
	["/fixture/extra.toml"] = "[colors]\nbackground = \"#000000\"\n",
}
local stateValues = {}
local watchers = {}
local requestCounter = 0
local commands = {}

noctalia = {
	getConfig = function(key)
		if key == "compositor" then return "umbriel" end
		if key == "umbriel_config" then return "/fixture/config.toml" end
		return nil
	end,
	getenv = function(name)
		if name == "UMBRIEL_SOCKET" then return "/run/user/1000/test.sock" end
		if name == "HOME" then return "/fixture/home" end
		return ""
	end,
	listDir = function() return {} end,
	setUpdateInterval = function() end,
	state = {
		get = function(key) return stateValues[key] end,
		set = function(key, value)
			stateValues[key] = value
			local list = watchers[key]
			if list ~= nil then
				for _, callback in ipairs(list) do callback(value) end
			end
		end,
		watch = function(key, callback)
			watchers[key] = watchers[key] or {}
			watchers[key][#watchers[key] + 1] = callback
		end,
	},
	readFile = function(path)
		if path == "command_library.json" then return "decode-from-mock" end
		return files[path]
	end,
	fileExists = function(path) return files[path] ~= nil end,
	writeFile = function(path, content) files[path] = content return true end,
	renameFile = function(source, target)
		if files[source] == nil then return false end
		files[target] = files[source]
		files[source] = nil
		return true
	end,
	removeFile = function(path) files[path] = nil return true end,
	runAsync = function(command, callback, timeout)
		commands[#commands + 1] = { command = command, timeout = timeout }
		callback({ exitCode = 0, timedOut = false })
		return true
	end,
	json = {
		decode = function()
			return {
				schema = 1,
				entries = {
					{
						id = "umbriel/workspace-switch",
						source = "umbriel",
						kind = "native",
						template = "workspace-switch {{index}}",
					},
					{
						id = "umbriel/scratchpad-toggle",
						source = "umbriel",
						kind = "native",
						template = "scratchpad-toggle {{scratchpad}}",
					},
				},
			}
		end,
	},
	tr = function(key, args)
		if type(args) == "table" and args.command ~= nil then
			return key .. " " .. tostring(args.command)
		end
		if type(args) == "table" and args.action ~= nil then
			return key .. " " .. tostring(args.action)
		end
		return key
	end,
	log = function() end,
}

local function loadPlugin(name)
	local file = assert(io.open(name, "rb"))
	local source = file:read("*a")
	file:close()
	local chunk, err = load(source, "@" .. name)
	assert(chunk, tostring(err))
	chunk()
end

loadPlugin("writer_service.luau")
loadPlugin("umbriel_service.luau")

local function snapshot() return stateValues["keymap.snapshot"] end
local function drain()
	refresh()
	local guard = 0
	while true do
		local current = snapshot()
		if current == nil or current.status ~= "loading" then break end
		update()
		guard = guard + 1
		assert(guard < 20000, "service did not settle")
	end
	local current = snapshot()
	assert(current ~= nil and current.status == "ready",
		"snapshot not ready: " .. tostring(current and current.status) .. " " .. tostring(current and current.error)
		.. " " .. tostring(current and current.error_detail))
	return current
end

local function findBind(s, predicate)
	for _, category in ipairs(s.categories) do
		for _, bind in ipairs(category.binds) do
			if predicate(bind) then return bind, category end
		end
	end
end

local function nextId(prefix)
	requestCounter = requestCounter + 1
	return prefix .. "-" .. tostring(requestCounter)
end

local function create(request)
	request.request_id = nextId("create")
	request.compositor = "Umbriel"
	request.source = "/fixture/config.toml"
	stateValues["keymap.create_result"] = nil
	noctalia.state.set("keymap.create_request", request)
	local result = stateValues["keymap.create_result"]
	assert(type(result) == "table" and result.ok == true,
		"create failed: " .. tostring(result and result.error))
	local current = snapshot()
	assert(current.status == "loading", "expected refresh after create")
	return drain()
end

local function update(request)
	request.request_id = nextId("update")
	request.compositor = "Umbriel"
	request.source = "/fixture/config.toml"
	stateValues["keymap.update_result"] = nil
	noctalia.state.set("keymap.update_request", request)
	local result = stateValues["keymap.update_result"]
	assert(type(result) == "table" and result.ok == true,
		"update failed: " .. tostring(result and result.error))
	local current = snapshot()
	assert(current.status == "loading", "expected refresh after update")
	return drain()
end

local function updateFor(bind, overrides)
	local request = {
		operation = "update",
		target_id = bind.id,
		modifiers = bind.modifiers,
		keys = bind.keys or { bind.key },
		activation = bind.activation,
		command = bind.command,
		command_kind = bind.command_kind,
		library_entry_id = "",
		description = bind.description,
	}
	local category
	for _, value in ipairs(snapshot().categories) do
		for _, candidate in ipairs(value.binds) do
			if candidate.id == bind.id then category = value.name end
		end
	end
	request.category = category
	for key, value in pairs(overrides or {}) do request[key] = value end
	return request
end

-- Initial parse: raw key names are preserved for the editor/writer.
local s = drain()
assert(s.total == 5 and #s.categories == 2, "initial counts")
local kitty = assert(findBind(s, function(bind) return bind.command == "kitty" end))
assert(kitty.keys ~= nil and kitty.keys[1] == "T", "kitty raw key")
local drop, apps = assert(findBind(s, function(bind)
	return bind.dispatcher == "spawn" and bind.command == "dropkitty toggle"
end))
assert(drop.key == "Enter" and drop.keys and drop.keys[1] == "Return", "raw Return key missing")
assert(drop.command_kind == "shell" and drop.activation == "press", "drop bind type")
assert(drop.raw_snippet:find("repeat = false", 1, true) ~= nil, "drop snippet options")
local native = assert(findBind(s, function(bind) return bind.command == "window-close" end))
assert(native.command_kind == "native" and native.command == "window-close", "native parse")
assert(apps.name == "Apps", "heading category")

-- Inline-table update must keep raw Mod+Return and preserve options.
s = update(updateFor(drop, { command = "dropkitty toggle --verbose", category = "Apps" }))
local updated = assert(findBind(s, function(bind)
	return bind.command == "dropkitty toggle --verbose"
end))
assert(updated.keys and updated.keys[1] == "Return", "updated raw key")
local content = files["/fixture/config.toml"]
assert(content:find('"Mod+Return" = { action = "spawn dropkitty toggle --verbose", repeat = false, allow_when_locked = true }', 1, true),
	"inline update output: " .. tostring(content:match('"Mod%+Return"[^\n]*')))
assert(not content:find("Mod+Enter", 1, true), "raw key was rewritten to display name")
assert(not content:find("Keymap bind-description: actions.run", 1, true), "auto description pinned")

-- Creating a bind lands inside [keybinds], before the next table header.
s = create({
	modifiers = { "CTRL", "ALT", "SHIFT" }, keys = { "F12" }, activation = "press",
	command = "kitty --hold", command_kind = "shell", library_entry_id = "",
	description = "Created shell bind", category = "Other",
})
content = files["/fixture/config.toml"]
local createdAt = assert(content:find("# Keymap bind-category: Other\n# Keymap bind-description: Created shell bind\n\"Ctrl+Alt+Shift+F12\" = \"spawn kitty --hold\"", 1, true), "created content:\n" .. content)
local rulesAt = assert(content:find("[[window_rule]]", 1, true))
assert(createdAt < rulesAt, "created bind inserted after next table")
assert(s.total == 6, "created total")

-- Free-form native action works without a library entry.
s = create({
	modifiers = { "SUPER" }, keys = { "F11" }, activation = "press",
	command = "overview-toggle", command_kind = "native", library_entry_id = "",
	description = "Created native bind", category = "Other",
})
local createdNative = assert(findBind(s, function(bind) return bind.description == "Created native bind" end))
assert(createdNative.command_kind == "native" and createdNative.command == "overview-toggle", "free native")

-- Library entry validates its template and persists the action.
s = create({
	modifiers = { "SUPER" }, keys = { "F10" }, activation = "press",
	command = "workspace-switch 3", command_kind = "native", library_entry_id = "umbriel/workspace-switch",
	description = "Created library bind", category = "Other",
})
local createdLibrary = assert(findBind(s, function(bind) return bind.description == "Created library bind" end))
assert(createdLibrary.command == "workspace-switch 3" and createdLibrary.dispatcher == "workspace-switch", "library create")

-- Scratchpad actions need their scratchpad argument before saving.
s = create({
	modifiers = { "SUPER" }, keys = { "F7" }, activation = "press",
	command = "scratchpad-toggle Default", command_kind = "native",
	library_entry_id = "umbriel/scratchpad-toggle",
	description = "Toggle scratchpad", category = "Apps",
})
local createdScratchpad = assert(findBind(s, function(bind) return bind.description == "Toggle scratchpad" end))
assert(createdScratchpad.command == "scratchpad-toggle Default"
	and createdScratchpad.dispatcher == "scratchpad-toggle", "scratchpad library create")
content = files["/fixture/config.toml"]
assert(content:find('"Mod+F7" = "scratchpad-toggle Default"', 1, true), "scratchpad output")

stateValues["keymap.create_result"] = nil
noctalia.state.set("keymap.create_request", {
	request_id = nextId("create"),
	compositor = "Umbriel",
	source = "/fixture/config.toml",
	modifiers = { "SUPER" }, keys = { "F6" }, activation = "press",
	command = "scratchpad-toggle", command_kind = "native",
	library_entry_id = "umbriel/scratchpad-toggle",
	description = "Missing scratchpad", category = "Apps",
})
local missingScratchpad = stateValues["keymap.create_result"]
assert(type(missingScratchpad) == "table" and missingScratchpad.ok == false
	and missingScratchpad.error == "library_entry_invalid",
	"missing scratchpad argument accepted: " .. tostring(missingScratchpad and missingScratchpad.error))

-- Invalid library template is rejected.
stateValues["keymap.create_result"] = nil
noctalia.state.set("keymap.create_request", {
	request_id = nextId("create"),
	compositor = "Umbriel",
	source = "/fixture/config.toml",
	modifiers = { "SUPER" }, keys = { "F9" }, activation = "press",
	command = "window-close", command_kind = "native", library_entry_id = "umbriel/workspace-switch",
	description = "Invalid library bind", category = "Other",
})
local rejected = stateValues["keymap.create_result"]
assert(type(rejected) == "table" and rejected.ok == false and rejected.error == "library_entry_invalid",
	"invalid library entry error: " .. tostring(rejected and rejected.error) .. " ok=" .. tostring(rejected and rejected.ok) .. " req=" .. tostring(rejected and rejected.request_id))

-- Release binds are emitted as inline tables.
s = create({
	modifiers = { "SUPER", "ALT" }, keys = { "F8" }, activation = "release",
	command = "session-quit", command_kind = "native", library_entry_id = "",
	description = "Created release bind", category = "Other",
})
content = files["/fixture/config.toml"]
assert(content:find('"Mod+Alt+F8" = { release = "session-quit" }', 1, true), "release output")
local createdRelease = assert(findBind(s, function(bind) return bind.description == "Created release bind" end))
assert(createdRelease.activation == "release", "release activation")

-- Editing an existing bind from the library (the edit dialog now exposes
-- Umbriel native actions) persists the chosen template and entry id.
local beforeLibraryEdit = assert(findBind(s, function(bind) return bind.command == "window-toggle-maximize" end))
s = update(updateFor(beforeLibraryEdit, {
	command = "workspace-switch 2", command_kind = "native",
	library_entry_id = "umbriel/workspace-switch", category = "Windows",
}))
local afterLibraryEdit = assert(findBind(s, function(bind) return bind.command == "workspace-switch 2" end))
assert(afterLibraryEdit.dispatcher == "workspace-switch", "library edit dispatcher")

-- Editing an existing native bind and persisting a custom description.
s = update(updateFor(native, {
	command = "window-toggle-floating", category = "Apps",
	description = "Float focused window",
}))
local edited = assert(findBind(s, function(bind) return bind.description == "Float focused window" end))
assert(edited.command == "window-toggle-floating" and edited.has_overlay_title == true, "native edit")
content = files["/fixture/config.toml"]
assert(content:find("# Keymap bind-description: Float focused window\n\"Mod+W\" = \"window-toggle-floating\"", 1, true),
	"description marker persistence")

print("ok: Umbriel service and writer test")
