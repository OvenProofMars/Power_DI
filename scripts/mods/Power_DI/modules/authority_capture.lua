local mod = get_mod("Power_DI")
local interactions = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\modules\authority_interactions]])
local player_buffs = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\modules\authority_player_buffs]])
local attack_damage = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\modules\authority_attack_damage]])

local function active_host()
    local state = Managers.state
    local manager = state and state.game_session
    if manager and manager.is_server and manager:is_server() == true
        and manager.is_host and manager:is_host() == true then
        return manager
    end
end

return function(utilities, record_interaction, current_session, read_defender_state)
    local collectors, attempts = interactions(record_interaction)
    collectors.PlayerUnitBuffExtension = player_buffs(utilities)
    local installed = {}
    local owner, host
    local failures = {}
    local binding = 0
    local function active_binding()
        if owner and owner == current_session() and active_host() == host then return binding end
    end
    local attacks = attack_damage(active_binding, read_defender_state)

    local function install(class, class_name, method, capture)
        mod:hook(class, method, function(original, extension, ...)
            if extension._is_server == true and active_binding() then
                local ok, err = pcall(capture, owner, extension, ...)
                if not ok and not failures[capture] then
                    failures[capture] = true
                    mod:error("Authority capture failed in %s.%s: %s", class_name, method, tostring(err))
                end
            end
            return original(extension, ...)
        end)
    end

    return {
        observe_attack_report = attacks.observe_report,
        -- Called after the common DMF enable so an ordinary client run can
        -- disable hooks installed during an earlier host run in this process.
        start = function(session)
            host = active_host()
            owner = host and session
            binding = binding + 1
            if not host then
                for class, methods in pairs(installed) do
                    for method in pairs(methods) do mod:hook_disable(class, method) end
                end
                return
            end
            attacks.start()
            for class_name, handlers in pairs(collectors) do
                local class = CLASS[class_name]
                if class then
                    for method, capture in pairs(handlers) do
                        if type(class[method]) == "function" then
                            local methods = installed[class]
                            if not methods then methods = {}; installed[class] = methods end
                            if not methods[method] then
                                install(class, class_name, method, capture)
                                methods[method] = true
                            end
                        end
                    end
                end
            end
        end,
        stop = function()
            table.clear(attempts)
            owner, host = nil, nil
            table.clear(failures)
        end,
    }
end
