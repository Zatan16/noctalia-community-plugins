-- The legacy Hyprland service still loads under every compositor. It must
-- recognize Umbriel and stay quiet instead of publishing compositor_unknown
-- error snapshots on startup and on every refresh request.
local values, watchers, writes = {}, {}, {}

local function stateSet(key, value)
  writes[#writes + 1] = { key = key, value = value }
  values[key] = value
  local callbacks = watchers[key]
  if callbacks ~= nil then
    for _, callback in ipairs(callbacks) do callback(value) end
  end
end

local state = {
  get = function(key) return values[key] end,
  set = stateSet,
  watch = function(key, callback)
    watchers[key] = watchers[key] or {}
    watchers[key][#watchers[key] + 1] = callback
  end,
}

local sourceFile = assert(io.open("service.luau", "rb"))
local source = sourceFile:read("*a")
sourceFile:close()
source = source:gsub("^%-%-!nonstrict\n", "")

local function loadService(config, env)
  writes = {}
  values = {}
  watchers = {}
  noctalia = {
    state = state,
    getConfig = function(key) return config[key] end,
    getenv = function(key) return env[key] or "" end,
    string = { trim = function(value) return (tostring(value):gsub("^%s*(.-)%s*$", "%1")) end },
    commandExists = function() return false end,
    runAsync = function() return false end,
  }
  assert(load(source, "@service.luau", "t", _G))()
  return writes
end

local function assertQuiet(label, config, env)
  local initial = loadService(config, env)
  assert(#initial == 0, label .. ": unexpected snapshot on load")
  local snapshot = values["keymap.snapshot"]
  assert(snapshot == nil or snapshot.error ~= "compositor_unknown", label .. ": compositor_unknown published")
  values["keymap.refresh_request"] = 1
  for _, callback in ipairs(watchers["keymap.refresh_request"] or {}) do callback(1) end
  update()
  for _, write in ipairs(writes) do
    assert(not (write.key == "keymap.snapshot" and type(write.value) == "table"
      and write.value.error == "compositor_unknown"), label .. ": refresh published compositor_unknown")
  end
end

assertQuiet("auto desktop Umbriel", { compositor = "auto" }, {
  XDG_CURRENT_DESKTOP = "umbriel",
  XDG_SESSION_DESKTOP = "umbriel",
})
assertQuiet("selected Umbriel", { compositor = "umbriel" }, {})
assertQuiet("UMBRIEL_SOCKET", { compositor = "auto" }, { UMBRIEL_SOCKET = "/run/user/1000/umbriel.sock" })

print("legacy service compositor tests: ok")
