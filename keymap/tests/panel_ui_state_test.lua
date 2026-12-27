-- Panel UI state survival across close/reopen and plugin runtime reload.
local sourceFile = assert(io.open("panel.luau", "rb"))
local source = sourceFile:read("*a")
sourceFile:close()

-- README runs tests with plain Lua, while panel.luau uses Luau's compound
-- assignment syntax. Rewrite those simple assignments so the same test works
-- under both Lua 5.5 and Luau.
local luaSource = source:gsub("^%-%-!nonstrict\n", "")
luaSource = luaSource:gsub("([A-Za-z_][A-Za-z0-9_]*) %.%.= ([^\n]+)", "%1 = %1 .. %2")
luaSource = luaSource:gsub("([A-Za-z_][A-Za-z0-9_]*) %+= ([^\n]+)", "%1 = %1 + %2")
luaSource = luaSource:gsub("([A-Za-z_][A-Za-z0-9_]*) %-= ([^\n]+)", "%1 = %1 - %2")

local SNAPSHOT_SOURCE = "/home/zayaan/.config/umbriel/config.toml"
local function makeBind(id, command, description)
  return {
    id = id,
    modifiers = { "SUPER" },
    key = "T",
    keys = { "T" },
    dispatcher = "spawn",
    action = command,
    command = command,
    command_kind = "shell",
    description = description,
    activation = "press",
    category = "Apps",
    source = SNAPSHOT_SOURCE,
    start_line = 10,
    end_line = 11,
    raw_snippet = '"Mod+T" = "' .. command .. '"',
    fingerprint = "exact-v1",
    capabilities = {
      activation = true,
      category = true,
      combo = true,
      command = true,
      description = true,
      native_spawn = false,
    },
  }
end

local snapshot = {
  status = "ready",
  compositor = "umbriel",
  source = SNAPSHOT_SOURCE,
  updated_at = "now",
  total = 1,
  warnings = {},
  categories = {
    { id = "apps", name = "Apps", binds = { makeBind("bind-1", "spawn kitty", "Open kitty") } },
  },
  hidden = {},
}

local library = {
  schema = 1,
  entries = {
    {
      id = "umbriel/window-close",
      source = "umbriel",
      category = "windows",
      kind = "native",
      template = "window-close",
      usage = "window-close",
    },
  },
}

local function trim(value)
  return (tostring(value):gsub("^%s*(.-)%s*$", "%1"))
end

local function translate(key, args)
  local text = key
  if type(args) == "table" then
    for name, value in pairs(args) do
      text = text:gsub("{" .. name .. "}", tostring(value))
    end
  end
  return text
end

local function makeUiNode(name, props, children)
  return { type = name, props = props or {}, children = children or {} }
end

local function loadPanel(shared)
  local ui = setmetatable({}, {
    __index = function(_, name)
      return function(props, children)
        return makeUiNode(name, props, children)
      end
    end,
  })
  local rendered = nil
  local closed = false
  local env = {}
  env.ui = ui
  env.panel = {
    render = function(tree) rendered = tree end,
    close = function() closed = true end,
  }
  env.noctalia = {
    getConfig = function(key)
      if key == "keyboard_layout" then return "100" end
      if key == "columns" then return 3 end
      return nil
    end,
    state = {
      get = function(key) return shared.values[key] end,
      set = function(key, value) shared.values[key] = value end,
      watch = function(key, callback)
        shared.watchers[key] = shared.watchers[key] or {}
        shared.watchers[key][#shared.watchers[key] + 1] = callback
      end,
    },
    string = { trim = trim },
    tr = translate,
    trp = translate,
    readFile = function(path)
      if path == "command_library.json" then return "{}" end
      return nil
    end,
    json = { decode = function() return shared.library or library end, encode = function() return "{}" end },
    notify = function() end,
    notifyError = function() end,
    expandPath = function(path) return path end,
    fileInfo = function() return { isDir = true, size = 0, mtime = 0 } end,
    commandExists = function() return false end,
    runAsync = function() return false end,
  }
  setmetatable(env, { __index = _G })
  assert(load(luaSource, "@panel.luau", "t", env))()
  return {
    env = env,
    tree = function() return rendered end,
    closed = function() return closed end,
  }
end

local function walk(node, visit)
  if type(node) ~= "table" then return end
  visit(node)
  for _, child in ipairs(type(node.children) == "table" and node.children or {}) do
    walk(child, visit)
  end
end

local function findInput(tree, prefix)
  local found = nil
  walk(tree, function(node)
    if found ~= nil or node.type ~= "input" then return end
    local key = node.props.key
    if type(key) == "string" and key:sub(1, #prefix) == prefix then
      found = node
    end
  end)
  return found
end

local function findNodeByKey(tree, key)
  local found = nil
  walk(tree, function(node)
    if found == nil and node.props.key == key then found = node end
  end)
  return found
end

local function findSelectWithOption(tree, option)
  local found = nil
  walk(tree, function(node)
    if found ~= nil or node.type ~= "select" then return end
    for _, value in ipairs(node.props.options or {}) do
      if value == option then found = node return end
    end
  end)
  return found
end

local function findButtonWithTooltip(tree, tooltip)
  local found = nil
  walk(tree, function(node)
    if found ~= nil or node.type ~= "button" then return end
    if node.props.tooltip == tooltip then found = node end
  end)
  return found
end

local function assertRestoredTree(tree, expected)
  local search = assert(findInput(tree, "search-"), "search input missing")
  assert(search.props.value == expected.searchQuery, "search query was not restored")
  local keys = assert(findInput(tree, "editor-keys-"), "editor keys input missing")
  assert(keys.props.value == expected.creatorKeysText, "key draft was not restored")
  local description = assert(findInput(tree, "creator-description-"), "description input missing")
  assert(description.props.value == expected.creatorDescription, "description draft was not restored")
  local command = assert(findInput(tree, "creator-command-"), "command input missing")
  assert(command.props.value == expected.creatorCommand, "command draft was not restored")
  local newCategory = assert(findInput(tree, "creator-new-category-"), "new category input missing")
  assert(newCategory.props.value == expected.creatorNewCategory, "new category draft was not restored")
  local picker = assert(findInput(tree, "command-library-search-"), "command library picker missing")
  assert(picker.props.value == expected.commandLibraryQuery, "command library query was not restored")
  local category = assert(findSelectWithOption(tree, "panel.creator.new_category"), "category select missing")
  assert(category.props.selectedIndex == expected.creatorCategoryIndex, "category index was not restored")
  local source = assert(
    findSelectWithOption(tree, "umbriel"),
    "command library source select missing"
  )
  assert(source.props.selectedIndex == expected.commandLibrarySourceIndex, "source filter was not restored")
  local readiness = assert(
    findSelectWithOption(tree, "panel.command_library.requires_input"),
    "command library readiness select missing"
  )
  assert(readiness.props.selectedIndex == expected.commandLibraryReadinessIndex, "readiness filter was not restored")
  local layout = assert(findNodeByKey(tree, "keyboard-layout-selector"), "layout select missing")
  assert(layout.props.selectedIndex == 1, "layout preview was not restored")
end

local shared = { values = { ["keymap.snapshot"] = snapshot }, watchers = {} }
local first = loadPanel(shared)
first.env.onOpen({})

-- Preserve a non-default menu, layout preview, search, edit form, and picker state.
first.env.onKeyboardLayoutChanged(1, "")
first.env.onShowList()
first.env.onSearchChanged("kitty")
first.env.onEditorToggle()
first.env.onIpc("editor-bind", "bind-1")
first.env.onToggleCtrl()
first.env.onIpc("keyboard-key", "K")
first.env.onCreatorDescriptionChanged("draft description")
first.env.onCreatorCommandChanged("spawn kitty --draft")
first.env.onCreatorCategoryChanged(1)
first.env.onCreatorNewCategoryChanged("Drafts")
first.env.onCommandLibraryToggle()
first.env.onCommandLibraryQueryChanged("window")
first.env.onCommandLibrarySourceChanged(2)
first.env.onCommandLibraryCategoryChanged(1)
first.env.onCommandLibraryReadinessChanged(1)

local expected = {
  searchQuery = "kitty",
  viewMode = "list",
  keyboardLayoutId = "96",
  selectedKeyboardKey = "k",
  activeModifiers = { SUPER = true, CTRL = true, SHIFT = false, ALT = false },
  creatorOpen = true,
  creatorKeys = { "k" },
  creatorKeysText = "K",
  creatorActivation = "press",
  creatorCommand = "spawn kitty --draft",
  creatorCommandKind = "shell",
  creatorLibraryEntryId = "",
  creatorDescription = "draft description",
  creatorCategoryIndex = 1,
  creatorNewCategory = "Drafts",
  creatorCategoryNamesFrozen = { "Apps" },
  creatorContextCompositor = "umbriel",
  creatorContextSource = SNAPSHOT_SOURCE,
  creatorBusy = false,
  creatorError = "",
  commandLibraryOpen = true,
  commandLibraryQuery = "window",
  commandLibrarySourceIndex = 2,
  commandLibraryCategoryIndex = 1,
  commandLibraryReadinessIndex = 1,
  formMode = "edit",
  editorMode = true,
  editingBindId = "bind-1",
  editingCategory = "Apps",
  editingAction = "spawn kitty",
  editingOperation = "update",
  deleteConfirmBindId = "",
  hiddenDeleteConfirmBindId = "",
  renamingCategoryId = "",
  renamingCategoryOriginal = "",
  renamingCategoryValue = "",
}

first.env.onClose()
local saved = assert(shared.values["keymap.ui_state"], "UI state was not saved on close")
assert(saved.version == 1, "unexpected UI state version")
for key, value in pairs(expected) do
  if type(value) == "table" and key ~= "creatorKeys" and key ~= "creatorCategoryNamesFrozen" then
    for nestedKey, nestedValue in pairs(value) do
      assert(saved[key][nestedKey] == nestedValue, "saved " .. key .. "." .. nestedKey .. " mismatch")
    end
  elseif key == "creatorKeys" or key == "creatorCategoryNamesFrozen" then
    assert(#saved[key] == #value, "saved " .. key .. " length mismatch")
    for index, item in ipairs(value) do
      assert(saved[key][index] == item, "saved " .. key .. " item mismatch")
    end
  else
    assert(saved[key] == value, "saved " .. key .. " mismatch")
  end
end
assert(saved.editingCapabilities.command == true, "editing capabilities were not saved")
assert(saved.editingCapabilities.native_spawn == false, "editing capabilities were not saved")
assert(saved.editingSnapshotBefore == nil, "transient optimistic snapshot must not be saved")
assert(saved.creatorRequestCounter >= 0, "request counter was not saved")

-- Same runtime reopen: globals stay live and the exact UI is rendered again.
first.env.onOpen({})
assertRestoredTree(first.tree(), expected)
assert(first.env.onCommandLibraryQueryChanged ~= nil, "callbacks missing after reopen")

-- Fresh runtime (e.g. plugin reload): restore the exact draft from state.
local second = loadPanel(shared)
second.env.onOpen({})
assertRestoredTree(second.tree(), expected)
local restored = shared.values["keymap.ui_state"]
assert(restored.creatorDescription == "draft description", "saved state was overwritten on reopen")
assert(restored.commandLibraryQuery == "window", "saved picker state was overwritten on reopen")

-- A fresh runtime that unloads before the panel opens must not clobber state
-- with module defaults.
local untouched = loadPanel(shared)
untouched.env.onExit(0, "reload")
assert(shared.values["keymap.ui_state"].creatorDescription == "draft description",
  "unopened runtime overwrote saved UI state")
assert(shared.values["keymap.ui_state"].searchQuery == "kitty",
  "unopened runtime overwrote saved search")

-- Category rename draft and delete confirmation also survive close/reopen.
local renameShared = { values = { ["keymap.snapshot"] = snapshot }, watchers = {} }
local renamePanel = loadPanel(renameShared)
renamePanel.env.onOpen({})
renamePanel.env.onEditorToggle()
local renameButton = assert(
  findButtonWithTooltip(renamePanel.tree(), "panel.editor.category_rename"),
  "category rename button missing"
)
renameButton.props.onClick()
renamePanel.env.onCategoryRenameChanged("Renamed Apps")
local deleteButton = assert(
  findButtonWithTooltip(renamePanel.tree(), "panel.editor.delete"),
  "delete button missing"
)
deleteButton.props.onClick()
renamePanel.env.onClose()
local renameSaved = assert(renameShared.values["keymap.ui_state"], "rename UI state not saved")
assert(renameSaved.renamingCategoryId == "apps", "category rename id was not saved")
assert(renameSaved.renamingCategoryOriginal == "Apps", "category rename original was not saved")
assert(renameSaved.renamingCategoryValue == "Renamed Apps", "category rename draft was not saved")
assert(renameSaved.deleteConfirmBindId == "bind-1", "delete confirmation was not saved")

local renameReloaded = loadPanel(renameShared)
renameReloaded.env.onOpen({})
local renameInput = assert(findInput(renameReloaded.tree(), "category-name-"), "category rename input missing")
assert(renameInput.props.value == "Renamed Apps", "category rename draft was not restored")
local confirmButton = assert(
  findButtonWithTooltip(renameReloaded.tree(), "panel.editor.confirm_delete"),
  "delete confirmation button missing after restore"
)
assert(confirmButton.props.variant == "destructive", "delete confirmation state was not restored")

-- The command picker shows every matching command inside the panel scroll area.
local scratchEntries = {}
for index = 1, 9 do
  scratchEntries[#scratchEntries + 1] = {
    id = "umbriel/scratchpad-" .. index,
    source = "umbriel",
    category = "windows",
    kind = "native",
    template = "scratchpad-action-" .. index .. " {{scratchpad}}",
    usage = "scratchpad-action-" .. index .. " <scratchpad>",
  }
end
local pickerShared = {
  values = { ["keymap.snapshot"] = snapshot },
  watchers = {},
  library = { schema = 1, entries = scratchEntries },
}
local pickerPanel = loadPanel(pickerShared)
pickerPanel.env.onOpen({})
pickerPanel.env.onCreatorToggle()
local closedNodeIndex = 0
local closedCancelIndex = nil
local closedPlaceholderIndex = nil
walk(pickerPanel.tree(), function(node)
  closedNodeIndex = closedNodeIndex + 1
  if node.type == "button" and node.props.text == translate("panel.creator.cancel") then
    closedCancelIndex = closedNodeIndex
  elseif node.type == "row" and node.props.visible == false
    and closedCancelIndex ~= nil and closedNodeIndex > closedCancelIndex
    and closedPlaceholderIndex == nil then
    closedPlaceholderIndex = closedNodeIndex
  end
end)
assert(closedCancelIndex ~= nil, "cancel button missing before picker opens")
assert(closedPlaceholderIndex ~= nil and closedCancelIndex < closedPlaceholderIndex,
  "form actions must stay before the hidden picker placeholder")
pickerPanel.env.onCommandLibraryToggle()
pickerPanel.env.onCommandLibraryQueryChanged("scratchpad")
local useButtons = {}
local scrollNode = nil
local countLabel = nil
local nodeIndex = 0
local cancelIndex = nil
local saveIndex = nil
local firstUseIndex = nil
walk(pickerPanel.tree(), function(node)
  nodeIndex = nodeIndex + 1
  if node.type == "button" and node.props.text == translate("panel.command_library.use") then
    useButtons[#useButtons + 1] = node
    if firstUseIndex == nil then firstUseIndex = nodeIndex end
  elseif node.type == "scroll" then
    scrollNode = node
  elseif node.type == "label" and node.props.text == "panel.command_library.showing" then
    countLabel = node.props.text
  elseif node.type == "button" and node.props.text == translate("panel.creator.cancel") then
    cancelIndex = nodeIndex
  elseif node.type == "button" and node.props.text == translate("panel.creator.save") then
    saveIndex = nodeIndex
  end
end)
assert(#useButtons == 9, "picker did not render all matching commands: " .. tostring(#useButtons))
assert(scrollNode ~= nil, "panel content is not inside a scroll container")
assert(scrollNode.props.flexGrow == 1 and scrollNode.props.height == nil,
  "panel scroll should fill the remaining panel height without a fixed height")
assert(countLabel == "panel.command_library.showing", "picker count label mismatch: " .. tostring(countLabel))
assert(cancelIndex ~= nil and saveIndex ~= nil and firstUseIndex ~= nil,
  "form action buttons or picker results missing")
assert(cancelIndex < firstUseIndex and saveIndex < firstUseIndex,
  "cancel and save buttons must stay above the open picker results")
useButtons[9].props.onClick()
local selectedCommand = assert(findInput(pickerPanel.tree(), "creator-command-"), "command input missing after use")
assert(selectedCommand.props.value == "scratchpad-action-9 {{scratchpad}}", "last picker result did not apply")

local singleShared = {
  values = { ["keymap.snapshot"] = snapshot },
  watchers = {},
  library = library,
}
local singlePanel = loadPanel(singleShared)
singlePanel.env.onOpen({})
singlePanel.env.onCreatorToggle()
singlePanel.env.onCommandLibraryToggle()
singlePanel.env.onCommandLibraryQueryChanged("window")
local singleScroll = nil
local singleLabel = nil
walk(singlePanel.tree(), function(node)
  if node.type == "scroll" then
    singleScroll = node
  elseif node.type == "label" and node.props.text == "panel.command_library.showing_one" then
    singleLabel = node.props.text
  end
end)
assert(singleScroll ~= nil and singleScroll.props.height == nil,
  "single picker result should still use the panel scroll area")
assert(singleLabel == "panel.command_library.showing_one", "single result label mismatch: " .. tostring(singleLabel))

-- Large result sets exceed the host's 256-child container limit, so rows are
-- split into columns while still remaining all present in the scroll area.
local largeEntries = {}
for index = 1, 300 do
  largeEntries[#largeEntries + 1] = {
    id = "umbriel/large-" .. index,
    source = "umbriel",
    category = "windows",
    kind = "native",
    template = "large-action-" .. index,
    usage = "large-action-" .. index,
  }
end
local largeShared = {
  values = { ["keymap.snapshot"] = snapshot },
  watchers = {},
  library = { schema = 1, entries = largeEntries },
}
local largePanel = loadPanel(largeShared)
largePanel.env.onOpen({})
largePanel.env.onCreatorToggle()
largePanel.env.onCommandLibraryToggle()
largePanel.env.onCommandLibraryQueryChanged("large-action")
local largeButtons = 0
local largestChildren = 0
walk(largePanel.tree(), function(node)
  if node.type == "button" and node.props.text == translate("panel.command_library.use") then
    largeButtons = largeButtons + 1
  end
  if type(node.children) == "table" and #node.children > largestChildren then
    largestChildren = #node.children
  end
end)
assert(largeButtons == 300, "large picker did not render every command: " .. tostring(largeButtons))
assert(largestChildren <= 256, "large picker exceeded host child limit: " .. tostring(largestChildren))

print("panel UI state tests: ok")
