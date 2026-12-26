local root = rawget(_G, "PDI_ROOT") or "scripts/mods/Power_DI"
local darktide = rawget(_G, "DARKTIDE_SOURCE") or os.getenv("DARKTIDE_SOURCE") or "/mnt/c/Staging/Darktide-Source-Code"
package.path = darktide .. "/?.lua;" .. package.path
BUILD = "release"
local guid = 0
Application = {guid = function() guid = guid + 1; return "test-" .. guid end}
local cpu_ms, query_step_ms, wall_ms = 0, 0, 0
Application.query_performance_counter = function() return cpu_ms end
Application.time_since_query = function(stamp)
    cpu_ms = cpu_ms + query_step_ms
    return cpu_ms - stamp
end
Application.time_since_launch = function() return (wall_ms + cpu_ms) / 1000 end
APPLICATION_SETTINGS = {game_version = "1.14.0"}
Log = {error = function() end, warning = function() end}
Mods = {lua = {loadstring = loadstring}}

function table.clear(t)
    for key in pairs(t) do t[key] = nil end
end

function table.clone(t)
    local copy = {}
    for key, value in pairs(t) do
        copy[key] = type(value) == "table" and table.clone(value) or value
    end
    return copy
end

function table.size(t)
    local n = 0
    for _ in pairs(t) do n = n + 1 end
    return n
end

function table.array_contains(t, target)
    for _, value in ipairs(t) do
        if value == target then return true end
    end
    return false
end

-- The native diagnostic formatter is not involved in Promise scheduling.
table.tostring = tostring
require("scripts/foundation/utilities/callback")
math.round = function(value) return math.floor(value + 0.5) end
math.degrees_to_radians = math.rad
Vector3Box = function(x, y, z) return {x, y, z} end
function table.index_lookup_table(...)
    local lookup = {...}
    for i, key in ipairs(lookup) do lookup[key] = i end
    return lookup
end

require("scripts/foundation/utilities/class")
require("scripts/foundation/utilities/settings")
local Promise = require("scripts/foundation/utilities/promise")
local fixture = {Promise = Promise}

function fixture.set_query_step_ms(step)
    query_step_ms = step
end

function fixture.advance_wall_ms(delta)
    wall_ms = wall_ms + delta
end

function fixture.load(path)
    return assert(loadfile(root .. "/" .. path))()
end

function fixture.parse(...)
    for _, path in ipairs({...}) do
        assert(loadfile(root .. "/" .. path))
    end
end

function fixture.install_enums()
    function table.enum_from_array(values)
        local enum = {}
        for _, value in ipairs(values) do enum[value] = value end
        return enum
    end
    function table.enum(...) return table.enum_from_array({...}) end
end

fixture.install_enums()

function fixture.install_damage_category_registries(overrides)
    upairs = pairs
    for _, path in ipairs({
        "scripts/settings/damage/damage_profile_templates",
        "scripts/settings/equipment/weapon_templates/weapon_templates",
        "scripts/settings/archetype/archetypes",
        "scripts/settings/ability/ability_templates/ability_templates",
        "scripts/settings/lunge/lunge_templates",
        "scripts/settings/projectile/player_projectile_templates",
        "scripts/settings/projectile/minion_projectile_templates",
        "scripts/settings/breed/breed_actions",
        "scripts/settings/breed/breed_shoot_templates",
        "scripts/settings/damage/explosion_templates/minion_explosion_templates",
        "scripts/settings/damage/explosion_templates/prop_explosion_templates",
        "scripts/settings/damage/explosion_templates/expedition_explosion_templates",
    }) do
        package.loaded[path] = {}
    end
    for _, partition in ipairs({"common", "artillery", "prop", "minion", "trap", "spillway_wizard", "buff"}) do
        local path = "scripts/settings/damage/damage_profiles/" .. partition .. "_damage_profile_templates"
        package.loaded[path] = {base_templates = {}, overrides = {}}
    end
    for path, registry in pairs(overrides or {}) do
        package.loaded[path] = registry
    end
end

function fixture.pump()
    Promise.update(0, 0)
end

function fixture.observe(promise)
    local result = {}
    promise:next(function(value)
        result.done, result.value = true, value
    end, function(err)
        result.done, result.error = true, err
    end)
    return result
end

function fixture.install_capture_receivers()
    CLASS = setmetatable({}, {__index = function(t, name)
        local receiver = setmetatable({}, {__index = function() return function() end end})
        t[name] = receiver
        return receiver
    end})
    package.loaded["scripts/utilities/attack/block"] = CLASS.Block
end

local mod = {cache = {}, version = "1.1.21", settings = {}, errors = {}, notifications = {}, hook_counts = {}}
fixture.mod = mod
local DMF = {}

function get_mod(name)
    if name == "DMF" then return DMF end
    assert(name == "Power_DI", name)
    return mod
end

function DMF.deepcopy(value)
    if type(value) ~= "table" then return value end
    local copy = {}
    for k, v in pairs(value) do copy[k] = DMF.deepcopy(v) end
    return copy
end

function mod:io_dofile(path)
    local relative = path:gsub("\\", "/"):match("^Power_DI/scripts/mods/Power_DI/(.+)$") .. ".lua"
    return fixture.load(relative)
end

function mod:get(key) return self.settings[key] end
function mod:localize(key) return key end
function mod:error(format, ...) self.errors[#self.errors + 1] = string.format(format, ...) end
function mod:notify(message) self.notifications[#self.notifications + 1] = message end
function mod:register_view() end
local enabled = true
local disabled_hooks = {}
function mod:enable_all_hooks()
    enabled = true
    table.clear(disabled_hooks)
end
function mod:disable_all_hooks() enabled = false end
function mod:hook_disable(object, method)
    assert(self.hook_counts[object][method], method)
    if not disabled_hooks[object] then disabled_hooks[object] = {} end
    disabled_hooks[object][method] = true
end

function mod:hook(object, method, handler)
    local original = assert(object[method], method)
    local object_counts = self.hook_counts[object] or {}
    self.hook_counts[object] = object_counts
    object_counts[method] = (object_counts[method] or 0) + 1
    object[method] = function(...)
        local disabled = disabled_hooks[object]
        if enabled and not (disabled and disabled[method]) then return handler(original, ...) end
        return original(...)
    end
end

local function pack(...)
    return {n = select("#", ...), ...}
end

function mod:hook_safe(object, method, handler)
    self:hook(object, method, function(original, ...)
        local result = pack(original(...))
        handler(...)
        return unpack(result, 1, result.n)
    end)
end

function fixture.install_save_system()
    local disk = {started = {}, closed = {}, active = {}, files = {}}
    local function start(kind, filename, data)
        local failure = disk.fail_start and disk.fail_start(filename, kind)
        if failure then error(failure, 0) end
        assert(not disk.active[filename], "overlapping native tokens for " .. filename)
        local token = {kind = kind, filename = filename, data = data}
        disk.started[#disk.started + 1] = token
        disk.active[filename] = token
        return token
    end
    function disk:finish(token, data, err)
        assert(token and self.active[token.filename] == token, "token is not active")
        if token.kind == "save" and not err then self.files[token.filename] = token.data end
        token.progress = {done = true, data = data, error = err}
    end
    function disk:complete(token)
        if token.kind == "save" then self:finish(token); return end
        local data = self.files[token.filename]
        self:finish(token, data, data == nil and "STINGRAY_SAVEDATA_ERROR_MISSING" or nil)
    end
    SaveSystem = {
        NOT_FOUND = {},
        auto_save = function(filename, data) return start("save", filename, data) end,
        auto_load = function(filename) return start("load", filename) end,
        progress = function(token) return token.progress end,
        close = function(token)
            assert(disk.active[token.filename] == token, "token is not active")
            disk.active[token.filename] = nil
            token.closed = true
            disk.closed[#disk.closed + 1] = token
        end,
    }
    return disk
end

return fixture
