local mod = get_mod("Power_DI")

local function load_module(path)
    local ok, module = pcall(require, path)
    if ok and type(module) == "table" then return module end
end

local function native_add_damage(class, source)
    local method = class and rawget(class, "add_damage")
    if type(method) ~= "function" or not debug or not debug.getinfo then return end
    -- Check function provenance, not the call stack. A preexisting wrapper
    -- may be installed directly on the class before Power DI sees it.
    local ok, info = pcall(debug.getinfo, method, "S")
    if ok and info and info.source == source then return method end
end

return function(active_binding, read_defender_state)
    local frames, depth = {}, 0
    local installed, direct_hook = false, false
    local default_profile, buff_type

    local minion_class, player_class
    local minion_add_damage, player_add_damage

    local function supports_health_return(unit)
        local extension = ScriptUnit.has_extension(unit, "health_system")
        local class = extension and getmetatable(extension)
        if not class then return false end
        local method = extension.add_damage
        return type(method) == "function" and (
            class == minion_class and method == minion_add_damage
            or class == player_class and method == player_add_damage)
    end

    local function attach(frame)
        if frame.applications == 1 and frame.reports == 1 and frame.binding == active_binding() then
            local row = frame.row
            if frame.hp ~= nil then row.actual_health_damage = frame.hp end
            if frame.defender_state then
                row.defender_state, row.defender_state_source = frame.defender_state, "before_damage"
            end
        end
    end

    local function finish(frame, ok, ...)
        depth = depth - 1
        if ok then pcall(attach, frame) end
        table.clear(frame)
        if not ok then error((...), 0) end
        return ...
    end

    local function execute(original, ...)
        local ok, binding = pcall(active_binding)
        if not ok or not binding then return original(...) end

        depth = depth + 1
        local frame = frames[depth]
        if not frame then
            frame = {}
            frames[depth] = frame
        end
        frame.target, frame.profile = ...
        frame.binding = binding
        frame.applications, frame.reports = 0, 0
        return finish(frame, pcall(original, ...))
    end

    local function matching_application(frame, unit, breed, attacker, owner, result, attack_type, profile)
        if frame.suppressed or frame.target ~= unit or frame.profile ~= profile
            or frame.binding ~= active_binding() then return end
        if not direct_hook and attack_type == buff_type and (not default_profile or profile == default_profile) then return end

        frame.applications = frame.applications + 1
        if frame.applications == 1 then
            frame.owner, frame.attack_type = owner, attack_type
            frame.confirms_hp = supports_health_return(unit)
            if breed and breed.breed_type == "player" then
                local ok, state = pcall(read_defender_state, unit)
                if ok then frame.defender_state = state end
            end
            return frame.confirms_hp or frame.defender_state ~= nil
        end
    end

    local function observe_damage(frame, ...)
        frame.damage_returned = true
        if frame.confirms_hp then
            -- Native capped HP loss in the active health pool, not the reported attack amount.
            local hp = ...
            if type(hp) == "number" and hp >= 0 and hp < math.huge then frame.hp = hp end
        end
        return ...
    end

    local function deal_damage(original, ...)
        local frame = frames[depth]
        if frame then
            local ok, supported = pcall(matching_application, frame, ...)
            if ok and supported then return observe_damage(frame, original(...)) end
        end
        return original(...)
    end

    local function finish_direct(frame, suppressed, ok, ...)
        frame.suppressed = suppressed
        if not ok then error((...), 0) end
        return ...
    end

    local function direct_damage(original, ...)
        local frame = frames[depth]
        local ok, binding = pcall(active_binding)
        if not frame or not ok or frame.binding ~= binding then return original(...) end
        local suppressed = frame.suppressed
        frame.suppressed = true
        return finish_direct(frame, suppressed, pcall(original, ...))
    end

    return {
        start = function()
            if installed then return end
            local attack = load_module("scripts/utilities/attack/attack")
            local damage = load_module("scripts/utilities/attack/damage")
            if not attack or not damage or type(attack.execute) ~= "function" or type(damage.deal_damage) ~= "function" then return end
            minion_class, player_class = CLASS.HealthExtension, CLASS.PlayerUnitHealthExtension
            minion_add_damage = native_add_damage(minion_class, "@scripts/extension_systems/health/health_extension.lua")
            player_add_damage = native_add_damage(player_class, "@scripts/extension_systems/health/player_unit_health_extension.lua")
            local marks = load_module("scripts/settings/boss/grudge_marks/grudge_marks_utils")
            local direct = marks and marks.deal_direct_minion_damage
            if type(direct) == "function" then
                direct_hook = pcall(mod.hook, mod, marks, "deal_direct_minion_damage", direct_damage)
                    and marks.deal_direct_minion_damage ~= direct
            end
            if not direct_hook then
                local profiles = load_module("scripts/settings/damage/damage_profile_templates")
                local settings = load_module("scripts/settings/damage/attack_settings")
                default_profile = profiles and profiles.default
                buff_type = settings and settings.attack_types and settings.attack_types.buff
                if not buff_type then return end
            end
            mod:hook(damage, "deal_damage", deal_damage)
            mod:hook(attack, "execute", execute)
            installed = true
        end,
        observe_report = function(manager, row, profile, unit, owner, attack_type)
            local frame = frames[depth]
            if frame and frame.damage_returned and frame.target == unit and frame.profile == profile
                and frame.owner == owner and frame.attack_type == attack_type and not frame.suppressed
                and manager == Managers.state.attack_report and manager._is_server == true
                and frame.binding == active_binding() then
                frame.reports = frame.reports + 1
                frame.row = row
            end
        end,
    }
end
