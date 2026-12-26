local mod = get_mod("Power_DI")
local PDI

--Datasource manager data structure--
local datasource_manager = {}
datasource_manager.datasource_templates = {}
datasource_manager.registered_datasources = {}
datasource_manager.registered_datasource_hooks = {}
datasource_manager.session_datasource_proxies = {}
datasource_manager.checkpoint_modes = {}
datasource_manager.checkpoint_deletion = {}
local checkpoint_changes = setmetatable({}, {__mode = "k"})
local installed_hooks = {}
local capture_failures = {}
local native_ability_observer

--Function to get active datasource table--
local function get_session_datasource(datasource_name)
    local datasources = PDI.data.session_data and PDI.data.session_data.datasources
    return datasources and datasources[datasource_name]
end

datasource_manager.record_keyed = function(sources, name, key, value)
    sources[name][key] = value
    local changes = checkpoint_changes[sources]
    if not changes then changes = {}; checkpoint_changes[sources] = changes end
    local changed = changes[name]
    if not changed then changed = {}; changes[name] = changed end
    changed[key] = value == nil and datasource_manager.checkpoint_deletion or value
end

datasource_manager.peek_checkpoint_changes = function(sources)
    return checkpoint_changes[sources]
end

datasource_manager.take_checkpoint_changes = function(sources)
    local changes = checkpoint_changes[sources]
    checkpoint_changes[sources] = nil
    return changes
end

--Initializing the component, loads and registers the datasource templates--
datasource_manager.init = function(input_table)
    PDI = input_table
    local return_value = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\templates\datasource_templates]])
    local new_authority_capture = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\modules\authority_capture]])
    return_value.bind_utilities(PDI.utilities)
    native_ability_observer = return_value.observe_native_ability_use
    local datasource_templates = return_value.datasource_templates
    local data_locations = return_value.data_locations
    datasource_manager.authority_capture = new_authority_capture(PDI.utilities, return_value.record_interaction, function()
        return PDI.data.session_data
    end, return_value.read_defender_state)
    local new_client_capture = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\modules\client_health_capture]])
    local client_capture = new_client_capture(PDI)
    datasource_manager.client_health_capture = client_capture
    local new_uptime_capture = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\modules\player_buff_uptime_capture]])
    datasource_manager.player_buff_uptime_capture = new_uptime_capture(PDI)
    local observe_authority = datasource_manager.authority_capture.observe_attack_report
    return_value.bind_attack_observer(function(manager, row, profile, target, attacker, attack_type, health)
        observe_authority(manager, row, profile, target, attacker, attack_type)
        client_capture.observe_attack(manager, row, target, health)
    end)

    for _, datasource_template in ipairs(datasource_templates) do
        local datasource_name = datasource_template.name
        local accessor = mod.datasources.register_datasource(datasource_template)
        if datasource_name == "UnitSpawnerManager" or datasource_name == "PlayerProfiles" then
            datasource_manager.checkpoint_modes[datasource_name] = "keyed"
            data_locations[datasource_name] = function(key, value)
                datasource_manager.record_keyed(PDI.data.session_data.datasources, datasource_name, key, value)
            end
        else
            if datasource_name ~= "Players" then datasource_manager.checkpoint_modes[datasource_name] = "append" end
            data_locations[datasource_name] = accessor
        end
    end
end

--Function to get a list of the available datasources, accessible via the API--
datasource_manager.get_available_datasources = function()
    local output = {}
    local registered_datasources = datasource_manager.registered_datasources
    for datasource_name, _ in pairs(registered_datasources) do
        output[#output+1] = datasource_name
    end
    table.sort(output)
    return output
end

--Internal function to register datasources, accessible via the API--
datasource_manager.register_datasource = function(datasource_template)
    local datasource_name = datasource_template.name
    if not datasource_name then
        error("Template is missing datasource name")
    elseif datasource_manager.registered_datasources[datasource_name] then
        error("data source with the name \""..datasource_name.."\" already exists")
    end

    datasource_manager.registered_datasources[datasource_name] = datasource_template

    local hook_templates = datasource_template.hook_templates

    if hook_templates and next(hook_templates) then
        for _, hook_template in ipairs(hook_templates) do
            datasource_manager.register_datasource_hook(hook_template)
        end        
    end

    return callback(get_session_datasource, datasource_name)
end

--Function to register the hook templates found in the datasource templates--
datasource_manager.register_datasource_hook = function(hook_template)

    local registered_datasource_hooks = datasource_manager.registered_datasource_hooks
    local hook_class = hook_template.hook_class
    local hook_functions = hook_template.hook_functions

    registered_datasource_hooks[hook_class] = registered_datasource_hooks[hook_class] or {}

    local registered_hook_class = registered_datasource_hooks[hook_class]

    for hook_function_name, hook_function in pairs(hook_functions) do
        registered_hook_class[hook_function_name] = registered_hook_class[hook_function_name] or {}
        local registered_functions = registered_hook_class[hook_function_name]
        registered_functions[#registered_functions+1] = hook_function
    end
end

--Function to activate all the datasource hooks--
datasource_manager.activate_hooks = function()

    local class = CLASS.PlayerUnitAbilityExtension
    local installed = installed_hooks[class] or {}
    installed_hooks[class] = installed
    if not installed.consume_ability_usage_cost then
        local function capture_results(self, ability_type, telemetry_name, ...)
            local ok, err = pcall(native_ability_observer, self, ability_type, select(2, ...), nil, telemetry_name)
            if not ok and not capture_failures.native_ability_use then
                capture_failures.native_ability_use = true
                mod:error("Capture failed in consume_ability_usage_cost: %s", tostring(err))
            end
            return ...
        end
        mod:hook(class, "consume_ability_usage_cost", function(func, self, ability_type, ...)
            return capture_results(self, ability_type, select(3, ...), func(self, ability_type, ...))
        end)
        installed.consume_ability_usage_cost = true
    end

    local shield_class = CLASS.ActionActivateForceShield
    local shield_installed = installed_hooks[shield_class] or {}
    installed_hooks[shield_class] = shield_installed
    if not shield_installed._consume_ability_usage_cost then
        local function bypasses_usage_callback(self)
            local extension = self._ability_extension
            return extension._is_local_unit and not extension._unit_data_extension.is_resimulating
                and self._capacitance_cost_when_empty
                and extension:remaining_ability_charges(self._ability_type) <= 0
        end
        local function finish_shield(bypassed, self, ...)
            if bypassed then
                local ok, err = pcall(native_ability_observer, self._ability_extension, self._ability_type, nil, "native_weapon_action")
                if not ok and not capture_failures.native_shield_use then
                    capture_failures.native_shield_use = true
                    mod:error("Capture failed in force shield use: %s", tostring(err))
                end
            end
            return ...
        end
        mod:hook(shield_class, "_consume_ability_usage_cost", function(func, self, ...)
            local ok, bypassed = pcall(bypasses_usage_callback, self)
            return finish_shield(ok and bypassed, self, func(self, ...))
        end)
        shield_installed._consume_ability_usage_cost = true
    end

    local registered_datasource_hooks = datasource_manager.registered_datasource_hooks

    for hook_class, hook_functions in pairs(registered_datasource_hooks) do
        local installed = installed_hooks[hook_class] or {}
        installed_hooks[hook_class] = installed
        for hook_function_name, registered_functions in pairs(hook_functions) do
            if not installed[hook_function_name] then
                mod:hook(hook_class, hook_function_name, function(func, ...)
                    for _, capture in ipairs(registered_functions) do
                        local ok, err = pcall(capture, ...)
                        if not ok then
                            local failures = capture_failures[registered_functions]
                            if not failures then
                                failures = {}
                                capture_failures[registered_functions] = failures
                            end
                            if not failures[capture] then
                                failures[capture] = true
                                mod:error("Capture failed in %s: %s", hook_function_name, tostring(err))
                            end
                        end
                    end
                    return func(...)
                end)
                installed[hook_function_name] = true
            end
        end
    end
end

--Function to create the required datasource tables in the session data--
datasource_manager.add_datasources = function(session)
    session.datasources = session.datasources or {}

    for datasource_name in pairs(datasource_manager.registered_datasources) do
        session.datasources[datasource_name] = session.datasources[datasource_name] or {}
    end
end

--Function to clear the cache used by some datasource functions--
datasource_manager.clear_cache = function()
    capture_failures = {}
    for k, v in pairs(mod.cache) do
        mod.cache[k] = {}
    end
end

return datasource_manager