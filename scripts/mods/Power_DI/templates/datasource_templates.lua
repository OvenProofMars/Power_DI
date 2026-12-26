local mod = get_mod("Power_DI")
local utilities, get_unit_uuid, get_position, get_gameplay_time, vector_to_string
local observe_attack_report
local Block = require("scripts/utilities/attack/block")
local skull_settings = require("scripts/settings/companion/companion_servo_skull_settings")
local skull_states, skull_flame_types = skull_settings.STATES, skull_settings.FLAMETHROWER_TYPES
local datasource_templates = {}
local data_locations = {}


mod.cache.active_interactions = {}
mod.cache.active_player_states = {}
mod.cache.player_ability_num_charges = {}
mod.cache.player_psyker_grenade_abilities = {}
mod.cache.husk_ability_actions = {}
mod.cache.local_ability_coverage = {}
mod.cache.ability_deployment_units = {}
mod.cache.ability_skull_states = {}
mod.cache.ability_skull_effects = {}
mod.cache.buffs = {}

local ability_types = {"combat_ability", "grenade_ability"}
local managers_state = Managers.state

--Function to lookup which data location to use for the buff functions--
local buff_data_location_lookup = function (class_name)
    if class_name == "MinionBuffExtension" then
        return data_locations.MinionBuffExtension()
    end
    return data_locations.PlayerBuffExtension()
end
local function read_defender_state(unit)
    local data = unit and ScriptUnit.has_extension(unit, "unit_data_system")
    if data and data.has_component and data:has_component("character_state") then
        local state = data:read_component("character_state").state_name
        if type(state) == "string" and state ~= "" and state ~= "dummy" then return state end
    end
end

--Datasource hook functions--
local add_attack_result = function (self, damage_profile, attacked_unit, attacking_unit, attack_direction, hit_world_position, hit_weakspot, damage, attack_result, attack_type, damage_efficiency, is_critical_strike)
    local output_table = data_locations.AttackReportManager()
    local attacked_unit_health_extension = attacked_unit and ScriptUnit.has_extension(attacked_unit, "health_system")

    local attack_report = {}
    
    attack_report.time = get_gameplay_time()
    attack_report.damage_profile_name = damage_profile.name
    attack_report.attacked_unit_uuid = get_unit_uuid(attacked_unit)
    attack_report.attacked_unit_damage_taken = attacked_unit_health_extension and attacked_unit_health_extension:damage_taken()
    attack_report.attacked_unit_position = get_position(attacked_unit)
    attack_report.attacking_unit_uuid = get_unit_uuid(attacking_unit)
    attack_report.attacking_unit_position = get_position(attacking_unit)
    attack_report.attack_direction = attack_direction and vector_to_string(attack_direction)
    attack_report.hit_world_position = hit_world_position and vector_to_string(hit_world_position)
    attack_report.hit_weakspot = hit_weakspot or false
    attack_report.damage = damage
    attack_report.attack_result = attack_result
    attack_report.attack_type = attack_type
    attack_report.damage_efficiency = damage_efficiency
    attack_report.is_critical_strike = is_critical_strike or false

    output_table[#output_table+1] = attack_report
    observe_attack_report(self, attack_report, damage_profile, attacked_unit, attacking_unit, attack_type, attacked_unit_health_extension)
    if self._is_server == false and self == managers_state.attack_report then
        local state = read_defender_state(attacked_unit)
        if state then
            attack_report.defender_state, attack_report.defender_state_source = state, "observed"
        end
    end
end
local player_blocked_attack = function (player_unit, attacking_unit, hit_world_position, block_broken, weapon_template, attack_type, block_cost, is_perfect_block)
    local output_table = data_locations.PlayerBlockedAttacks()

    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.player_unit_uuid = get_unit_uuid(player_unit)
    temp_table.player_unit_position = get_position(player_unit)
    temp_table.attacking_unit_uuid = get_unit_uuid(attacking_unit)
    temp_table.attacking_unit_position = get_position(attacking_unit)
    temp_table.weapon_template_name = weapon_template and weapon_template.name
    temp_table.attack_type = attack_type
    temp_table.hit_world_position = hit_world_position and vector_to_string(hit_world_position)
    temp_table.block_broken = block_broken
    temp_table.block_cost = block_cost
    temp_table.is_perfect_block = is_perfect_block

    output_table[#output_table+1] = temp_table
end
local rpc_player_suppressed = function (self, channel_id, unit_id, num_suppression_hits)
    local output_table = data_locations.PlayerSuppressionExtension()
    local unit_spawner_manager = managers_state.unit_spawner
    local player_unit = unit_spawner_manager:unit(unit_id)
    
    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.player_unit_uuid = get_unit_uuid(player_unit)
    temp_table.player_unit_position = get_position(player_unit)
    temp_table.num_suppression_hits = num_suppression_hits

    output_table[#output_table+1] = temp_table
end
local function record_interaction(output, event, interaction_type, interactee_unit, is_level_unit, interactor_unit, result, capture_scope)
    output[#output + 1] = {
        time = get_gameplay_time(),
        event = event,
        interaction_type = interaction_type,
        interactor_unit_uuid = get_unit_uuid(interactor_unit),
        interactor_unit_position = get_position(interactor_unit),
        interactee_unit_uuid = get_unit_uuid(interactee_unit),
        interactee_unit_position = get_position(interactee_unit),
        is_level_unit = is_level_unit,
        result = result,
        capture_scope = capture_scope,
    }
end
local rpc_interaction_started = function (self, channel_id, unit_id, is_level_unit, interactor_game_object_id)
    local unit_spawner = managers_state.unit_spawner
    local interactor = unit_spawner:unit(interactor_game_object_id, false)
    local interactee = unit_spawner:unit(unit_id, is_level_unit)
    local extension = self._unit_to_extension_map[interactee]
    record_interaction(data_locations.InteracteeSystem(), "interaction_started", extension:interaction_type(),
        interactee, is_level_unit, interactor)
    mod.cache.active_interactions[interactee] = interactor
end
local rpc_interaction_stopped = function (self, channel_id, unit_id, is_level_unit, interactor_game_object_id, result)
    local unit_spawner = managers_state.unit_spawner
    local interactee = unit_spawner:unit(unit_id, is_level_unit)
    local interactor
    if interactor_game_object_id ~= -1 then
        interactor = unit_spawner:unit(interactor_game_object_id, false)
    end
    local extension = self._unit_to_extension_map[interactee]
    record_interaction(data_locations.InteracteeSystem(), "interaction_stopped", extension:interaction_type(),
        interactee, is_level_unit, interactor, NetworkLookup.interaction_result[result])
    mod.cache.active_interactions[interactee] = nil
end
local rpc_interaction_set_missing_player = function (self, channel_id, unit_id, is_level_unit, is_missing)
    local output_table = data_locations.InteracteeSystem()
    local active_interactions = mod.cache.active_interactions
    local unit_spawner_manager = managers_state.unit_spawner
    local interactee_unit = unit_spawner_manager:unit(unit_id, is_level_unit)
    local interactor_unit = active_interactions[interactee_unit]

    local temp_table ={}

    temp_table.time = get_gameplay_time()
    temp_table.event = "interaction_set_missing_player"
    temp_table.interactor_unit_uuid = get_unit_uuid(interactor_unit)
    temp_table.interactor_unit_position = get_position(interactor_unit)
    temp_table.interactee_unit_uuid = get_unit_uuid(interactee_unit)
    temp_table.interactee_unit_position = get_position(interactee_unit)
    temp_table.is_level_unit = is_level_unit
    temp_table.is_missing = is_missing

    output_table[#output_table+1] = temp_table
end
local rpc_interaction_hot_join = function (self, channel_id, unit_id, is_level_unit, state, is_used, active_type_id)
    local output_table = data_locations.InteracteeSystem()
    local unit_spawner_manager = managers_state.unit_spawner
    local active_type = active_type_id ~= 0 and NetworkLookup.interaction_type_strings[active_type_id] or nil
    local interactee_unit = unit_spawner_manager:unit(unit_id, is_level_unit)
    
    local temp_table ={}

    temp_table.time = get_gameplay_time()
    temp_table.event = "interaction_hot_join"
    temp_table.interactee_unit_uuid = get_unit_uuid(interactee_unit)
    temp_table.interactee_unit_position = get_position(interactee_unit)
    temp_table.is_level_unit = is_level_unit
    temp_table.active_type = active_type

    output_table[#output_table+1] = temp_table
end
local rpc_player_unit_enter_coherency = function (self, channel_id, game_object_id, enter_game_object_id)
    local output_table = data_locations.HuskCoherencyExtension()
    local unit_spawner_manager = managers_state.unit_spawner
    local player_unit = unit_spawner_manager:unit(game_object_id)
    local coherency_unit = unit_spawner_manager:unit(enter_game_object_id)
    local coherency_player_unit = managers_state.player_unit_spawn:owner(coherency_unit).player_unit

    local temp_table = {}

    temp_table.time = Managers.time:time("gameplay")
    temp_table.event = "enter"
    temp_table.player_unit_uuid = get_unit_uuid(player_unit)
    temp_table.player_unit_position = get_position(player_unit)
    temp_table.coherency_player_unit_uuid = get_unit_uuid(coherency_player_unit)
    temp_table.coherency_player_unit_position = get_position(coherency_player_unit)

    output_table[#output_table+1] = temp_table
end
local rpc_player_unit_exit_coherency = function (self, channel_id, game_object_id, exit_game_object_id)
    local output_table = data_locations.HuskCoherencyExtension()
    local unit_spawner_manager = managers_state.unit_spawner
    local player_unit = unit_spawner_manager:unit(game_object_id)
    local coherency_unit = unit_spawner_manager:unit(exit_game_object_id)
    local coherency_player_unit = managers_state.player_unit_spawn:owner(coherency_unit).player_unit

    local temp_table = {}

    temp_table.time = Managers.time:time("gameplay")
    temp_table.event = "exit"
    temp_table.player_unit_uuid = get_unit_uuid(player_unit)
    temp_table.player_unit_position = get_position(player_unit)
    temp_table.coherency_player_unit_uuid = get_unit_uuid(coherency_player_unit)
    temp_table.coherency_player_unit_position = get_position(coherency_player_unit)

    output_table[#output_table+1] = temp_table
end
local function add_buff_row(self, unit, unit_uuid, event, buff_template_id, optional_lerp_value, optional_item_slot_id, optional_parent_buff_template_id, from_talent_id, server_index)
    local names = NetworkLookup.buff_templates
    local talent_name = from_talent_id and NetworkLookup.archetype_talent_names[from_talent_id]
    local row = {
        event = event,
        unit_uuid = unit_uuid,
        unit_position = get_position(unit),
        time = get_gameplay_time(),
        buff_template_id = buff_template_id,
        buff_template_name = names[buff_template_id],
        optional_lerp_value = optional_lerp_value,
        optional_item_slot_id = optional_item_slot_id,
        optional_parent_buff_id = optional_parent_buff_template_id,
        parent_buff_template_name = optional_parent_buff_template_id and names[optional_parent_buff_template_id],
        from_talent_id = from_talent_id,
        from_talent_name = talent_name ~= "n/a" and talent_name or nil,
        from_specialization = from_talent_id,
        server_index = server_index,
    }
    local output = buff_data_location_lookup(self.__class_name)
    output[#output + 1] = row
    return row
end

local rpc_add_buff = function(self, channel_id, game_object_id, buff_template_id, server_index, _owner_unit_id, optional_lerp_value, optional_item_slot_id, optional_parent_buff_template_id, from_talent_id)
    local unit = managers_state.unit_spawner:unit(game_object_id)
    local unit_uuid = get_unit_uuid(unit)
    if unit_uuid and buff_template_id and server_index then
        mod.cache.buffs[unit_uuid.."_"..server_index] = add_buff_row(self, unit, unit_uuid, "add_buff", buff_template_id, optional_lerp_value, optional_item_slot_id, optional_parent_buff_template_id, from_talent_id, server_index)
    end
end

local rpc_add_buff_with_stacks = function(self, channel_id, game_object_id, buff_template_id, server_index_array, _owner_unit_id, optional_lerp_value, optional_item_slot_id, optional_parent_buff_template_id, from_talent_id)
    if not buff_template_id or type(server_index_array) ~= "table" or #server_index_array == 0 then
        return
    end
    local unit = managers_state.unit_spawner:unit(game_object_id)
    local unit_uuid = get_unit_uuid(unit)
    if not unit_uuid then
        return
    end
    local row = add_buff_row(self, unit, unit_uuid, "add_buff_with_stacks", buff_template_id, optional_lerp_value, optional_item_slot_id, optional_parent_buff_template_id, from_talent_id)
    local buffs = mod.cache.buffs
    for _, server_index in ipairs(server_index_array) do
        buffs[unit_uuid.."_"..server_index] = row
    end
end

local function record_buff_event(self, unit, unit_uuid, server_index, event, activation_frame)
    if not unit_uuid or not server_index then
        return
    end
    local buffs = mod.cache.buffs
    local key = unit_uuid.."_"..server_index
    local buff = buffs[key]
    if not buff then
        return
    end
    local row = add_buff_row(self, unit, unit_uuid, event, buff.buff_template_id, buff.optional_lerp_value, buff.optional_item_slot_id, buff.optional_parent_buff_id, buff.from_talent_id, server_index)
    row.activation_frame = activation_frame
    if event == "remove_buff" then
        buffs[key] = nil
    end
end

local rpc_remove_buff = function(self, channel_id, game_object_id, server_index)
    local unit = managers_state.unit_spawner:unit(game_object_id)
    record_buff_event(self, unit, get_unit_uuid(unit), server_index, "remove_buff")
end

local function record_buff_events(self, game_object_id, server_index_array, event, activation_frame)
    if type(server_index_array) ~= "table" or #server_index_array == 0 then
        return
    end
    local unit = managers_state.unit_spawner:unit(game_object_id)
    local unit_uuid = get_unit_uuid(unit)
    for _, server_index in ipairs(server_index_array) do
        record_buff_event(self, unit, unit_uuid, server_index, event, activation_frame)
    end
end

local rpc_remove_buff_stacks = function(self, channel_id, game_object_id, server_index_array)
    record_buff_events(self, game_object_id, server_index_array, "remove_buff")
end

local rpc_buff_batched_proc_set_active_time = function(self, channel_id, game_object_id, server_index_array, activation_frame)
    record_buff_events(self, game_object_id, server_index_array, "buff_proc_set_active_time", activation_frame)
end

local rpc_buff_set_start_time = function(self, channel_id, game_object_id, server_index, activation_frame)
    local unit = managers_state.unit_spawner:unit(game_object_id)
    record_buff_event(self, unit, get_unit_uuid(unit), server_index, "buff_set_start_time", activation_frame)
end
local rpc_player_collected_materials = function(self, channel_id, peer_id, material_type_lookup, material_size_lookup)
    local output_table = data_locations.PickupSystem()
    local player = Managers.player:player(peer_id, 1)
    local player_unit = player and player.player_unit
    
    local temp_table = {}
    temp_table.peer_id = peer_id

    temp_table.player_unit_uuid = get_unit_uuid(player_unit)
    temp_table.time = get_gameplay_time()
    temp_table.material_type = NetworkLookup.material_type_lookup[material_type_lookup]
    temp_table.material_size = NetworkLookup.material_size_lookup[material_size_lookup]

    output_table[#output_table+1] = temp_table
end
local add_network_unit = function(self, unit, game_object_id, is_husk)
    local go_field = GameSession.game_object_field
    local has_go_field = GameSession.has_game_object_field
    local game_session = managers_state.game_session:game_session()
    local unit_spawner_manager = managers_state.unit_spawner
    local unit_template_name = self._unit_template_network_lookup[go_field(game_session, game_object_id, "unit_template")]
    local unit_uuid = utilities.register_unit(unit)
    local unit_name, max_health, owner_unit
    
    if unit_template_name == "player_character" then
        local owner_peer_id = go_field(game_session, game_object_id, "owner_peer_id")     
        local local_player_id = go_field(game_session, game_object_id, "local_player_id")
        local player_target = owner_peer_id and Managers.player:player(owner_peer_id, local_player_id)
        if player_target and player_target:is_human_controlled() then
            local player_profile = player_target:profile()
            local profile_snapshot = utilities.copy(player_profile)
            unit_name = player_profile and player_profile.name
            utilities.clean_table_for_saving(profile_snapshot)
            data_locations.PlayerProfiles(unit_uuid, profile_snapshot)
        end
    elseif has_go_field(game_session, game_object_id, "breed_id") then
        local breed_id = go_field(game_session, game_object_id, "breed_id")
        unit_name = NetworkLookup.breed_names[breed_id]
    elseif has_go_field(game_session, game_object_id, "pickup_id") then
        local pickup_id = go_field(game_session, game_object_id, "pickup_id")
        unit_name = NetworkLookup.pickup_names[pickup_id]
    elseif has_go_field(game_session, game_object_id, "prop_id") then
        local prop_id = go_field(game_session, game_object_id, "prop_id")
		unit_name = NetworkLookup.level_props_names[prop_id]
    end
    if has_go_field(game_session, game_object_id, "health") then
        max_health = go_field(game_session, game_object_id, "health")
    end
    if has_go_field(game_session, game_object_id, "owner_unit_id") then
        local owner_unit_id = go_field(game_session, game_object_id, "owner_unit_id")
        owner_unit = unit_spawner_manager:unit(owner_unit_id)
    end

    local temp_table = {}
    temp_table.time = get_gameplay_time()
    temp_table.unit_template_name = unit_template_name
    temp_table.unit_name = unit_name
    temp_table.unit_position = get_position(unit)
    temp_table.max_health = max_health
    temp_table.owner_unit_uuid = owner_unit and get_unit_uuid(owner_unit)
    temp_table.owner_unit_position = owner_unit and get_position(owner_unit)

    data_locations.UnitSpawnerManager(unit_uuid, temp_table)
end
local rpc_start_boss_encounter = function(self, channel_id, unit_id)
    local output_table = data_locations.BossSystem()
    local unit_spawner_manager = managers_state.unit_spawner
    local boss_unit = unit_spawner_manager:unit(unit_id)

    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.boss_unit_uuid = get_unit_uuid(boss_unit)
    temp_table.boss_unit_position = get_position(boss_unit)

    output_table[#output_table+1] = temp_table
end
local rpc_start_pickup_animation = function (self, channel_id, pickup_id, pickup_is_level_unit, end_id, end_is_level_unit)
    local output_table = data_locations.PickupAnimationSystem()
	local unit_spawner_manager = managers_state.unit_spawner
	local pickup_unit = unit_spawner_manager:unit(pickup_id, pickup_is_level_unit)
	local player_unit = unit_spawner_manager:unit(end_id, end_is_level_unit)

	local temp_table = {}
    
    temp_table.time = get_gameplay_time()
    temp_table.event = "start_pickup_animation"
    temp_table.pickup_unit_uuid = get_unit_uuid(pickup_unit)
    temp_table.pickup_unit_position = get_position(pickup_unit)
    temp_table.player_unit_uuid = get_unit_uuid(player_unit)
    temp_table.player_unit_position = get_position(player_unit)

    output_table[#output_table+1] = temp_table
end
local rpc_start_place_animation = function (self, channel_id, pickup_id, pickup_is_level_unit, end_id, end_is_level_unit, swapped_pickup_id, swapped_pickup_is_level_unit)
    local output_table = data_locations.PickupAnimationSystem()
	local unit_spawner_manager = managers_state.unit_spawner
	local pickup_unit = unit_spawner_manager:unit(pickup_id, pickup_is_level_unit)
	local player_unit = unit_spawner_manager:unit(end_id, end_is_level_unit)
    local swapped_pickup_unit = swapped_pickup_id and unit_spawner_manager:unit(swapped_pickup_id, swapped_pickup_is_level_unit)

	local temp_table = {}
    
    temp_table.time = get_gameplay_time()
    temp_table.event = "start_place_animation"
    temp_table.pickup_unit_uuid = get_unit_uuid(pickup_unit)
    temp_table.pickup_unit_position = get_position(pickup_unit)
    temp_table.player_unit_uuid = get_unit_uuid(player_unit)
    temp_table.player_unit_position = get_position(player_unit)
    temp_table.swapped_pickup_unit_uuid = get_unit_uuid(swapped_pickup_unit)
    temp_table.swapped_pickup_unit_position = get_position(swapped_pickup_unit)

    output_table[#output_table+1] = temp_table
end
local rpc_luggable_socket_luggable = function (self, channel_id, socket_id, socket_is_level_unit, socketed_id, socketed_is_level_unit)
    local output_table = data_locations.LuggableSocketSystem()
    local unit_spawner_manager = managers_state.unit_spawner
	local socket_unit = unit_spawner_manager:unit(socket_id, socket_is_level_unit)
	local socketed_unit = unit_spawner_manager:unit(socketed_id, socketed_is_level_unit)

    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.event = "luggable_socket_luggable"
    temp_table.socket_unit_uuid = get_unit_uuid(socket_unit)
    temp_table.socket_unit_position = get_position(socket_unit)
    temp_table.socketed_unit_uuid = get_unit_uuid(socketed_unit)
    temp_table.socketed_unit_position = get_position(socketed_unit)

    output_table[#output_table+1] = temp_table
end
local rpc_luggable_socket_unlock = function (self, channel_id, socket_id, socket_is_level_unit)
    local output_table = data_locations.LuggableSocketSystem()
    local unit_spawner_manager = managers_state.unit_spawner
	local socket_unit = unit_spawner_manager:unit(socket_id, socket_is_level_unit)

    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.event = "luggable_socket_unlock"
    temp_table.socket_unit_uuid = get_unit_uuid(socket_unit)
    temp_table.socket_unit_position = get_position(socket_unit)

    output_table[#output_table+1] = temp_table
end
local rpc_luggable_socket_set_visibility = function (self, channel_id, socket_id, socket_is_level_unit, value)
    local output_table = data_locations.LuggableSocketSystem()
    local unit_spawner_manager = managers_state.unit_spawner
	local socket_unit = unit_spawner_manager:unit(socket_id, socket_is_level_unit)

    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.event = "luggable_socket_set_visibility"
    temp_table.socket_unit_uuid = get_unit_uuid(socket_unit)
    temp_table.socket_unit_position = get_position(socket_unit)
    temp_table.value = value

    output_table[#output_table+1] = temp_table
end
local rpc_player_wield_slot = function(self, channel_id, go_id, slot_id)
    local output_table = data_locations.VisualLoadoutSystem()
    local unit_spawner_manager = managers_state.unit_spawner
    local player_unit = unit_spawner_manager:unit(go_id)

    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.event = "player_wield_slot"
    temp_table.player_unit_uuid = get_unit_uuid(player_unit)
    temp_table.player_unit_position = get_position(player_unit)
    temp_table.slot_name = NetworkLookup.player_inventory_slot_names[slot_id]

    output_table[#output_table+1] = temp_table
end
local rpc_player_unwield_slot = function(self, channel_id, go_id, slot_id)
    local output_table = data_locations.VisualLoadoutSystem()
    local unit_spawner_manager = managers_state.unit_spawner
    local player_unit = unit_spawner_manager:unit(go_id)

    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.event = "player_unwield_slot"
    temp_table.player_unit_uuid = get_unit_uuid(player_unit)
    temp_table.player_unit_position = get_position(player_unit)
    temp_table.slot_name = NetworkLookup.player_inventory_slot_names[slot_id]

    output_table[#output_table+1] = temp_table
end
local on_slot_wielded = function(self, slot_name, t, skip_wield_action)
    local output_table = data_locations.VisualLoadoutSystem()
    local player_unit = self._unit

    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.event = "player_wield_slot_local"
    temp_table.player_unit_uuid = get_unit_uuid(player_unit)
    temp_table.player_unit_position = get_position(player_unit)
    temp_table.slot_name = slot_name

    output_table[#output_table+1] = temp_table
end
local on_slot_unwielded = function(self, slot_name, t)
    local output_table = data_locations.VisualLoadoutSystem()
    local player_unit = self._unit

    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.event = "player_unwield_slot_local"
    temp_table.player_unit_uuid = get_unit_uuid(player_unit)
    temp_table.player_unit_position = get_position(player_unit)
    temp_table.slot_name = slot_name

    output_table[#output_table+1] = temp_table
end
local rpc_player_equip_item_from_profile_to_slot = function(self, channel_id, go_id, slot_id, item_id)
    local output_table = data_locations.PlayerHuskVisualLoadoutExtension()
    local unit_spawner_manager = managers_state.unit_spawner
    local player_unit = unit_spawner_manager:unit(go_id)

    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.event = "player_equip_item_from_profile_to_slot"
    temp_table.player_unit_uuid = get_unit_uuid(player_unit)
    temp_table.player_unit_position = get_position(player_unit)
    temp_table.slot_name = NetworkLookup.player_inventory_slot_names[slot_id]
    temp_table.item_name = NetworkLookup.player_item_names[item_id]

    output_table[#output_table+1] = temp_table
end
local rpc_player_equip_item_to_slot = function(self, channel_id, go_id, slot_id, item_id, optional_existing_unit_3p_id)
    local output_table = data_locations.PlayerHuskVisualLoadoutExtension()
    local unit_spawner_manager = managers_state.unit_spawner
    local player_unit = unit_spawner_manager:unit(go_id)
    local optional_existing_unit_3p = unit_spawner_manager:unit(optional_existing_unit_3p_id)

    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.event = "player_equip_item_to_slot"
    temp_table.player_unit_uuid = get_unit_uuid(player_unit)
    temp_table.player_unit_position = get_position(player_unit)
    temp_table.optional_existing_unit_3p_uuid = optional_existing_unit_3p and get_unit_uuid(optional_existing_unit_3p)
    temp_table.optional_existing_unit_3p_position = optional_existing_unit_3p and get_position(optional_existing_unit_3p)
    temp_table.slot_name = NetworkLookup.player_inventory_slot_names[slot_id]
    temp_table.item_name = NetworkLookup.player_item_names[item_id]

    output_table[#output_table+1] = temp_table
end
local rpc_player_unequip_item_from_slot = function(self, channel_id, go_id, slot_id)
    local output_table = data_locations.PlayerHuskVisualLoadoutExtension()
    local unit_spawner_manager = managers_state.unit_spawner
    local player_unit = unit_spawner_manager:unit(go_id)
    local slot_name = NetworkLookup.player_inventory_slot_names[slot_id]
    local equipment = self._equipment
    local slot = equipment[slot_name]
    local item_name = slot.item.name

    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.event = "player_unequip_item_from_slot"
    temp_table.player_unit_uuid = get_unit_uuid(player_unit)
    temp_table.player_unit_position = get_position(player_unit)
    temp_table.slot_name = slot_name
    temp_table.item_name = item_name

    output_table[#output_table+1] = temp_table
end
local rpc_health_station_use = function(self, channel_id, level_unit_id)
    local output_table = data_locations.HealthStationSystem()
    local unit_spawner_manager = managers_state.unit_spawner
    local health_station_unit = unit_spawner_manager:unit(level_unit_id, true)
    
    local temp_table ={}

    temp_table.time = get_gameplay_time()
    temp_table.event = "health_station_use"
    temp_table.health_station_unit_uuid = get_unit_uuid(health_station_unit)
    temp_table.health_station_unit_position = get_position(health_station_unit)

    output_table[#output_table+1] = temp_table
end
local rpc_health_station_on_socket_spawned = function(self, channel_id, level_unit_id, socket_object_id)
    local output_table = data_locations.HealthStationSystem()
    local unit_spawner_manager = managers_state.unit_spawner
    local health_station_unit = unit_spawner_manager:unit(level_unit_id, true)
    local socket_unit = unit_spawner_manager:unit(socket_object_id, false)
   
    local temp_table ={}

    temp_table.time = get_gameplay_time()
    temp_table.event = "health_station_on_socket_spawned"
    temp_table.health_station_unit_uuid = get_unit_uuid(health_station_unit)
    temp_table.health_station_unit_position = get_position(health_station_unit)
    temp_table.socket_unit_uuid = get_unit_uuid(socket_unit)
    temp_table.socket_unit_position = get_position(socket_unit)

    output_table[#output_table+1] = temp_table
end
-- local rpc_health_station_on_battery_spawned = function(self, channel_id, level_unit_id, battery_id, battery_is_level_unit)
--     local output_table = data_locations.HealthStationSystem()
--     local unit_spawner_manager = managers_state.unit_spawner
--     local health_station_unit = unit_spawner_manager:unit(level_unit_id, true)
--     local battery_unit = unit_spawner_manager:unit(battery_id, battery_is_level_unit)
   
--     local temp_table ={}

--     temp_table.time = get_gameplay_time()
--     temp_table.event = "health_station_on_battery_spawned"
--     temp_table.health_station_unit_uuid = get_unit_uuid(health_station_unit)
--     temp_table.health_station_unit_position = get_position(health_station_unit)
--     temp_table.battery_unit_uuid = get_unit_uuid(battery_unit)
--     temp_table.battery_unit_position = get_position(battery_unit)

--     output_table[#output_table+1] = temp_table

-- end
local rpc_health_station_sync_charges = function(self, channel_id, level_unit_id, charge_amount)
    local output_table = data_locations.HealthStationSystem()
    local unit_spawner_manager = managers_state.unit_spawner
    local health_station_unit = unit_spawner_manager:unit(level_unit_id, true)

    local temp_table ={}
    
    temp_table.time = get_gameplay_time()
    temp_table.event = "health_station_sync_charges"
    temp_table.health_station_unit_uuid = get_unit_uuid(health_station_unit)
    temp_table.health_station_unit_position = get_position(health_station_unit)
    temp_table.charge_amount = charge_amount

    output_table[#output_table+1] = temp_table
end
local rpc_health_station_hot_join = function (self, channel_id, level_unit_id, charge_amount, socket_object_id, battery_id, battery_is_level_unit)
    local output_table = data_locations.HealthStationSystem()
    local unit_spawner_manager = managers_state.unit_spawner
	local health_station_unit = unit_spawner_manager:unit(level_unit_id, true)
	local socket_unit
    local battery_unit

	if socket_object_id ~= NetworkConstants.invalid_game_object_id then
		socket_unit = unit_spawner_manager:unit(socket_object_id, false)
	end
	if unit_spawner_manager:valid_unit_id(battery_id, battery_is_level_unit) then
		battery_unit = unit_spawner_manager:unit(battery_id, battery_is_level_unit)
	end

    local temp_table ={}
    temp_table.time = get_gameplay_time()
    temp_table.event = "health_station_hot_join"
    temp_table.health_station_unit_uuid = get_unit_uuid(health_station_unit)
    temp_table.health_station_unit_position = get_position(health_station_unit)
    temp_table.socket_unit_uuid = get_unit_uuid(socket_unit)
    temp_table.socket_unit_position = get_position(socket_unit)
    temp_table.battery_unit_uuid = get_unit_uuid(battery_unit)
    temp_table.battery_unit_position = get_position(battery_unit)
    temp_table.charge_amount = charge_amount

    output_table[#output_table+1] = temp_table
end
local rpc_servo_skull_do_pulse_fx = function (self, channel_id, game_object_id)
    local output_table = data_locations.ServoSkullEvents()
    local unit_spawner_manager = managers_state.unit_spawner
	local interactee_unit = unit_spawner_manager:unit(game_object_id, false)
    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.event = "servo_skull_do_pulse_fx"
    temp_table.interactee_unit = get_unit_uuid(interactee_unit)
    temp_table.interactee_unit_position = get_position(interactee_unit)

    output_table[#output_table+1] = temp_table
end
local rpc_servo_skull_player_nearby = function (self, channel_id, game_object_id, player_nearby)
    local output_table = data_locations.ServoSkullEvents()
    local unit_spawner_manager = managers_state.unit_spawner
	local interactee_unit = unit_spawner_manager:unit(game_object_id, false)
    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.event = "servo_skull_player_nearby"
    temp_table.interactee_unit = get_unit_uuid(interactee_unit)
    temp_table.unit_position = get_position(interactee_unit)
    temp_table.player_nearby = tostring(player_nearby)

    output_table[#output_table+1] = temp_table
end
local rpc_servo_skull_activator_set_visibility = function (self, channel_id, level_unit_id, value)
    local output_table = data_locations.ServoSkullEvents()
    local unit_spawner_manager = managers_state.unit_spawner
	local interactee_unit = unit_spawner_manager:unit(level_unit_id, true)
    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.event = "servo_skull_activator_set_visibility"
    temp_table.interactee_unit = get_unit_uuid(interactee_unit)
    temp_table.interactee_unit_position = get_position(interactee_unit)
    temp_table.visible = value

    output_table[#output_table+1] = temp_table
end
local rpc_servo_skull_set_scanning_active = function (self, channel_id, game_object_id, active)
    local output_table = data_locations.ServoSkullEvents()
    local unit_spawner_manager = managers_state.unit_spawner
	local interactee_unit = unit_spawner_manager:unit(game_object_id, false)
    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.event = "servo_skull_set_scanning_active"
    temp_table.interactee_unit_uuid = get_unit_uuid(interactee_unit)
    temp_table.interactee_unit_position = get_position(interactee_unit)
    temp_table.active = active

    output_table[#output_table+1] = temp_table
end
-- local rpc_minigame_hot_join = function (self, channel_id, unit_id, is_level_unit, state_id)
--     local output_table = data_locations.ServoSkullEvents()
--     local unit_spawner_manager = managers_state.unit_spawner
-- 	local interactee_unit = unit_spawner_manager:unit(unit_id, is_level_unit)
--     local temp_table = {}

--     temp_table.time = get_gameplay_time()
--     temp_table.event = "minigame_hot_join"
--     temp_table.interactee_unit = get_unit_uuid(interactee_unit)
--     temp_table.interactee_unit_position = get_position(interactee_unit)
--     temp_table.state = NetworkLookup.minigame_states[state_id]

--     output_table[#output_table+1] = temp_table
-- end
local rpc_minigame_sync_start = function (self, channel_id, unit_id, is_level_unit)
    local output_table = data_locations.ServoSkullEvents()
    local active_interactions = mod.cache.active_interactions
    local unit_spawner_manager = managers_state.unit_spawner
    local interactee_unit = unit_spawner_manager:unit(unit_id, is_level_unit)
    local interactor_unit = active_interactions[interactee_unit]
    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.event = "minigame_sync_start"
    temp_table.interactor_unit = get_unit_uuid(interactor_unit)
    temp_table.interactor_unit_position = get_position(interactor_unit)
    temp_table.interactee_unit = get_unit_uuid(interactee_unit)
    temp_table.interactee_unit_position = get_position(interactee_unit)

    output_table[#output_table+1] = temp_table
end
local rpc_minigame_sync_stop = function (self, channel_id, unit_id, is_level_unit)
    local output_table = data_locations.ServoSkullEvents()
    local active_interactions = mod.cache.active_interactions
    local unit_spawner_manager = managers_state.unit_spawner
    local interactee_unit = unit_spawner_manager:unit(unit_id, is_level_unit)
    local interactor_unit = active_interactions[interactee_unit]
    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.event = "minigame_sync_stop"
    temp_table.interactor_unit = get_unit_uuid(interactor_unit)
    temp_table.interactor_unit_position = get_position(interactor_unit)
    temp_table.interactee_unit = get_unit_uuid(interactee_unit)
    temp_table.interactee_unit_position = get_position(interactee_unit)

    output_table[#output_table+1] = temp_table
end
local rpc_minigame_sync_completed = function (self, channel_id, unit_id, is_level_unit)
    local output_table = data_locations.ServoSkullEvents()
    local active_interactions = mod.cache.active_interactions
    local unit_spawner_manager = managers_state.unit_spawner
    local interactee_unit = unit_spawner_manager:unit(unit_id, is_level_unit)
    local interactor_unit = active_interactions[interactee_unit]
    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.event = "minigame_sync_completed"
    temp_table.interactor_unit = get_unit_uuid(interactor_unit)
    temp_table.interactor_unit_position = get_position(interactor_unit)
    temp_table.interactee_unit = get_unit_uuid(interactee_unit)
    temp_table.interactee_unit_position = get_position(interactee_unit)

    output_table[#output_table+1] = temp_table
end
local rpc_decoder_device_hot_join = function (self, channel_id, unit_id, unit_is_enabled, is_placed, started_decode, decoding_interrupted, is_finished)
    local output_table = data_locations.ServoSkullEvents()
    local unit_spawner_manager = managers_state.unit_spawner
	local interactee_unit = unit_spawner_manager:unit(unit_id, true)
    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.event = "decoder_device_hot_join"
    temp_table.interactee_unit = get_unit_uuid(interactee_unit)
    temp_table.interactee_unit_position = get_position(interactee_unit)
    temp_table.unit_is_enabled = unit_is_enabled
    temp_table.is_placed = is_placed
    temp_table.started_decode = started_decode
    temp_table.decoding_interrupted = decoding_interrupted
    temp_table.is_finished = is_finished

    output_table[#output_table+1] = temp_table
end
local rpc_decoder_device_enable_unit = function (self, channel_id, unit_id)
    local output_table = data_locations.ServoSkullEvents()
    local unit_spawner_manager = managers_state.unit_spawner
	local interactee_unit = unit_spawner_manager:unit(unit_id, true)
    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.event = "decoder_device_enable_unit"
    temp_table.interactee_unit = get_unit_uuid(interactee_unit)
    temp_table.interactee_unit_position = get_position(interactee_unit)

    output_table[#output_table+1] = temp_table
end
local rpc_decoder_device_place_unit = function (self, channel_id, unit_id)
    local output_table = data_locations.ServoSkullEvents()
    local active_interactions = mod.cache.active_interactions
    local unit_spawner_manager = managers_state.unit_spawner
    local interactee_unit = unit_spawner_manager:unit(unit_id, true)
    local interactor_unit = active_interactions[interactee_unit]
    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.event = "decoder_device_place_unit"
    temp_table.interactor_unit = get_unit_uuid(interactor_unit)
    temp_table.interactor_unit_position = get_position(interactor_unit)
    temp_table.interactee_unit = get_unit_uuid(interactee_unit)
    temp_table.interactee_unit_position = get_position(interactee_unit)

    output_table[#output_table+1] = temp_table
end
local rpc_decoder_device_start_decode = function (self, channel_id, unit_id)
    local output_table = data_locations.ServoSkullEvents()
    local active_interactions = mod.cache.active_interactions
    local unit_spawner_manager = managers_state.unit_spawner
    local interactee_unit = unit_spawner_manager:unit(unit_id, true)
    local interactor_unit = active_interactions[interactee_unit]
    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.event = "decoder_device_start_decode"
    temp_table.interactor_unit = get_unit_uuid(interactor_unit)
    temp_table.interactor_unit_position = get_position(interactor_unit)
    temp_table.interactee_unit = get_unit_uuid(interactee_unit)
    temp_table.interactee_unit_position = get_position(interactee_unit)

    output_table[#output_table+1] = temp_table
end
local rpc_decoder_device_decode_interrupt = function (self, channel_id, unit_id)
    local output_table = data_locations.ServoSkullEvents()
    local active_interactions = mod.cache.active_interactions
    local unit_spawner_manager = managers_state.unit_spawner
    local interactee_unit = unit_spawner_manager:unit(unit_id, true)
    local interactor_unit = active_interactions[interactee_unit]
    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.event = "decoder_device_decode_interrupt"
    temp_table.interactor_unit = get_unit_uuid(interactor_unit)
    temp_table.interactor_unit_position = get_position(interactor_unit)
    temp_table.interactee_unit = get_unit_uuid(interactee_unit)
    temp_table.interactee_unit_position = get_position(interactee_unit)

    output_table[#output_table+1] = temp_table
end
local rpc_decoder_device_finished = function (self, channel_id, unit_id)
    local output_table = data_locations.ServoSkullEvents()
    local active_interactions = mod.cache.active_interactions
    local unit_spawner_manager = managers_state.unit_spawner
    local interactee_unit = unit_spawner_manager:unit(unit_id, true)
    local interactor_unit = active_interactions[interactee_unit]
    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.event = "decoder_device_finished"
    temp_table.interactor_unit = get_unit_uuid(interactor_unit)
    temp_table.interactor_unit_position = get_position(interactor_unit)
    temp_table.interactee_unit = get_unit_uuid(interactee_unit)
    temp_table.interactee_unit_position = get_position(interactee_unit)

    output_table[#output_table+1] = temp_table
end
local rpc_scanning_device_finished = function (self, channel_id, unit_id)
    local output_table = data_locations.ServoSkullEvents()
    local active_interactions = mod.cache.active_interactions
    local unit_spawner_manager = managers_state.unit_spawner
    local interactee_unit = unit_spawner_manager:unit(unit_id, true)
    local interactor_unit = active_interactions[interactee_unit]
    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.event = "scanning_device_finished"
    temp_table.interactor_unit = get_unit_uuid(interactor_unit)
    temp_table.interactor_unit_position = get_position(interactor_unit)
    temp_table.interactee_unit = get_unit_uuid(interactee_unit)
    temp_table.interactee_unit_position = get_position(interactee_unit)

    output_table[#output_table+1] = temp_table
end
local rpc_scanning_device_hot_join = function (self, channel_id, unit_id, past_spline_start_position, at_end_position, reached_end_of_spline)
    local output_table = data_locations.ServoSkullEvents()
    local unit_spawner_manager = managers_state.unit_spawner
    local interactee_unit = unit_spawner_manager:unit(unit_id, true)
    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.event = "scanning_device_hot_join"
    temp_table.interactee_unit = get_unit_uuid(interactee_unit)
    temp_table.interactee_unit_position = get_position(interactee_unit)
    temp_table.past_spline_start_position = past_spline_start_position
    temp_table.at_end_position = at_end_position
    temp_table.reached_end_of_spline = reached_end_of_spline

    output_table[#output_table+1] = temp_table
end
local function smart_tag_row(tag_id, event, template_name, tagger_unit, target_unit, target_location)
    local output = data_locations.SmartTagSystem()
    local row = {
        time = get_gameplay_time(),
        event = event,
        tag_id = tag_id,
        template_name = template_name,
        tagger_unit_uuid = get_unit_uuid(tagger_unit),
        target_unit_uuid = get_unit_uuid(target_unit),
        target_location = target_location and vector_to_string(target_location),
    }
    output[#output + 1] = row
    return row
end

local create_tag_locally = function(self, tag_id, template_name, tagger_unit, target_unit, target_location, replies, is_hotjoin_synced)
    local event = is_hotjoin_synced and "set_smart_tag_hot_join" or "set_smart_tag"
    local row = smart_tag_row(tag_id, event, template_name, tagger_unit, target_unit, target_location)
    if is_hotjoin_synced then
        local reply_names = {}
        if replies then
            for replier_unit, reply in pairs(replies) do
                local uuid = get_unit_uuid(replier_unit)
                if uuid then
                    reply_names[uuid] = reply.name
                end
            end
        end
        row.replies = reply_names
    end
end

local function existing_tag_row(self, tag_id, event)
    local tag = self._all_tags[tag_id]
    if tag then
        return smart_tag_row(tag_id, event, tag:template().name, tag:tagger_unit(), tag:target_unit(), tag:target_location())
    end
end

local remove_tag_locally = function(self, tag_id, reason)
    local row = existing_tag_row(self, tag_id, "remove_smart_tag")
    if row then
        row.reason = reason
    end
end

local add_reply_locally = function(self, tag_id, replier_unit, reply)
    local row = existing_tag_row(self, tag_id, "smart_tag_reply")
    if row then
        row.reply_name = reply.name
        row.replier_unit_uuid = get_unit_uuid(replier_unit)
    end
end
local PUME_update = function (self, unit, dt, t)
    local output_table = data_locations.PlayerUnitStatus()
    local active_player_states = mod.cache.active_player_states
    local unit_data_extension = ScriptUnit.extension(unit, "unit_data_system")
    local character_state_component = self._character_state_read_component
    local disabled_character_state_component = unit_data_extension:read_component("disabled_character_state")
    local state_name = character_state_component.state_name
    local unit_uuid = get_unit_uuid(unit)

    if active_player_states[unit_uuid] ~= state_name then
        local temp_table = {}

        temp_table.time = get_gameplay_time()
        temp_table.player_unit_uuid = unit_uuid
        temp_table.player_unit_position = get_position(unit)
        temp_table.state_name = state_name
        temp_table.previous_state_name = active_player_states[unit_uuid]
        if disabled_character_state_component and disabled_character_state_component.disabling_unit then
            local disabling_unit = disabled_character_state_component.disabling_unit
            temp_table.disabling_unit_uuid = get_unit_uuid(disabling_unit)
            temp_table.disabling_unit_position = get_position(disabling_unit)
        end
        
        output_table[#output_table+1] = temp_table
        active_player_states[unit_uuid] = state_name
    end

    local weapon_action_component = unit_data_extension:read_component("weapon_action")
    local template_name = weapon_action_component.template_name

    if template_name == "psyker_smite" or template_name == "psyker_chain_lightning" then
        local current_action_name = weapon_action_component.current_action_name
        local player_psyker_grenade_abilities = mod.cache.player_psyker_grenade_abilities
        local last_frame_action_name = player_psyker_grenade_abilities[unit_uuid]

        if last_frame_action_name ~= current_action_name then
            if current_action_name == "action_use_power" or current_action_name == "action_spread_charged" then
                local output_table = data_locations.PlayerAbilities()
                local temp_table = {}

                temp_table.player_unit_uuid = unit_uuid
                temp_table.ability_type = "grenade_ability"
                temp_table.player_unit_position = get_position(unit)
                temp_table.charge_delta = -1
                temp_table.time = get_gameplay_time()

                output_table[#output_table+1] = temp_table
            end
            player_psyker_grenade_abilities[unit_uuid] = current_action_name
        end
    end
end
local add_timed_mood = function (self, t, mood_type)
    local output_table = data_locations.PlayerUnitMoodExtension()
    local unit = self._unit
    local temp_table = {}

    temp_table.time = t
    temp_table.player_unit_uuid = get_unit_uuid(unit)
    temp_table.player_unit_position = get_position(unit)
    temp_table.mood_type = mood_type
    if mood_type == "suppression_low" or mood_type == "suppression_high" then
        -- The receive RPC cannot distinguish live effects from hot-join replays.
        temp_table.suppression_source = self._is_server and "authority" or "network"
    end

    output_table[#output_table+1] = temp_table
end
local rpc_minion_set_dead = function (self, channel_id, unit_id, attack_direction, hit_zone_id, damage_profile_id, do_ragdoll_push, herding_template_id_or_nil)
	local output_table = data_locations.MinionDeathManager()
    local unit = managers_state.unit_spawner:unit(unit_id)
	local hit_zone_name = hit_zone_id and NetworkLookup.hit_zones[hit_zone_id]
	local damage_profile_name = NetworkLookup.damage_profile_templates[damage_profile_id]
	local herding_template_name = herding_template_id_or_nil and NetworkLookup.herding_templates[herding_template_id_or_nil]
    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.unit_uuid = get_unit_uuid(unit)
    temp_table.unit_position = get_position(unit)
    temp_table.hit_zone_name = hit_zone_name
    temp_table.damage_profile_name = damage_profile_name
    temp_table.herding_template_name = herding_template_name
    output_table[#output_table+1] = temp_table
end
local rpc_server_reported_unit_suppression = function (self, channel_id, suppressed_unit_id, is_suppressed)
    local output_table = data_locations.MinionSuppressionHuskExtension()
    local unit = managers_state.unit_spawner:unit(suppressed_unit_id)
    local temp_table = {}

    temp_table.time = get_gameplay_time()
    temp_table.unit_uuid = get_unit_uuid(unit)
    temp_table.unit_position = get_position(unit)
    temp_table.is_suppressed = is_suppressed
    output_table[#output_table+1] = temp_table
end
local PlayerAbilityExtensionUpdate = function(self, unit, dt, t)
    for _, ability_type in ipairs(ability_types) do
        local enabled = self:ability_enabled(ability_type)
        if enabled then
            local player_unit_uuid = get_unit_uuid(unit)
            local player_ability_num_charges = mod.cache.player_ability_num_charges
            local lookup_string = ability_type.."_"..player_unit_uuid
            local previous_num_charges = player_ability_num_charges[lookup_string] or 0
            local ability_components = self._ability_components or self._components
            local component = ability_components[ability_type]
            local current_num_charges = component.num_charges

            if previous_num_charges ~= current_num_charges then
                local output_table = data_locations.PlayerAbilities()
                local temp_table = {}

                temp_table.player_unit_uuid = player_unit_uuid
                temp_table.ability_type = ability_type
                temp_table.player_unit_position = get_position(unit)
                temp_table.charge_delta = current_num_charges - previous_num_charges
                temp_table.time = get_gameplay_time()

                output_table[#output_table+1] = temp_table
                player_ability_num_charges[lookup_string] = current_num_charges
            end
        end
    end
end

-- Only phases whose native action commits the ability. Aiming and equipping
-- an ability slot are observations, not casts.
local husk_weapon_casts = {
    dauntless_prayer = {dual_slot = true, action_pray = true},
    dauntless_whip = {dual_slot = true, action_whip_left = true, action_whip_right = true},
    zealot_relic = {slot = "slot_combat_ability", type = "combat_ability", action_zealot_channel = true},
    psyker_force_field = {slot = "slot_combat_ability", type = "combat_ability", event_kind = "deployment_attempt",
        confirmation_source = "husk_deployable_spawn", action_place_force_field = true, action_instant_place_force_field = true},
    psyker_force_field_dome = {slot = "slot_combat_ability", type = "combat_ability", event_kind = "deployment_attempt",
        confirmation_source = "husk_deployable_spawn", action_place_force_field = true, action_instant_place_force_field = true},
    broker_stimm_field = {slot = "slot_combat_ability", type = "combat_ability", event_kind = "deployment_attempt",
        confirmation_source = "husk_deployable_spawn", action_release = true},
    dauntless_banner = {dual_slot = true, event_kind = "deployment_attempt",
        confirmation_source = "husk_predicted_consumption", action_place = true},
    dauntless_area_buff_drone = {dual_slot = true, event_kind = "deployment_attempt",
        confirmation_source = "husk_predicted_consumption", action_place = true},
    adamant_area_buff_drone = {slot = "slot_combat_ability", type = "combat_ability", event_kind = "deployment_attempt",
        confirmation_source = "husk_projectile_launch", action_release_drone = true, action_instant_release_drone = true},
    cryptic_transonic_claw = {slot = "slot_combat_ability", type = "combat_ability",
        action_lunge_aim_transition_from_instant = true, action_lunge_aim_transition_from_charge = true},
    psyker_smite = {slot = "slot_grenade_ability", type = "grenade_ability", action_use_power = true},
    psyker_chain_lightning = {slot = "slot_grenade_ability", type = "grenade_ability",
        action_spread = true, action_spread_charged = true},
    psyker_throwing_knives = {slot = "slot_grenade_ability", type = "grenade_ability", event_kind = "release",
        action_rapid_right = true, action_rapid_left = true, action_rapid_zoomed = true},
    missile_launcher = {slot = "slot_grenade_ability", type = "grenade_ability", event_kind = "release", action_shoot_hip = true},
    dauntless_syringe = {dual_slot = true, event_kind = "injection_attempt",
        confirmation_source = "husk_syringe_assist", action_use_syringe = true},
}

local husk_weapon_aliases = {
    cryptic_chordclaw = "cryptic_transonic_claw",
    psyker_force_field_improved = "psyker_force_field",
    broker_ability_stimm_field = "broker_stimm_field",
    broker_missile_launcher = "missile_launcher",
    dauntless_buff_drone = "dauntless_area_buff_drone",
    veteran_frag_grenade = "frag_grenade", veteran_smoke_grenade = "smoke_grenade", veteran_krak_grenade = "krak_grenade",
    zealot_shock_grenade = "shock_grenade", zealot_fire_grenade = "fire_grenade",
    adamant_grenade_improved = "adamant_grenade", adamant_shock_mine = "shock_mine",
    broker_tox_grenade = "tox_grenade", dauntless_holy_grenade = "holy_grenade",
}
local grenade_release = {slot = "slot_grenade_ability", type = "grenade_ability", event_kind = "release",
    action_throw_grenade = true, action_underhand_throw_grenade = true}
for _, template in ipairs({"frag_grenade", "smoke_grenade", "krak_grenade", "shock_grenade", "fire_grenade",
    "ogryn_grenade_frag", "ogryn_grenade_box", "ogryn_grenade_box_cluster", "ogryn_grenade_friend_rock",
    "adamant_grenade", "shock_mine", "tox_grenade", "arc_grenade"}) do
    husk_weapon_casts[template] = grenade_release
end
husk_weapon_casts.holy_grenade = {dual_slot = true, event_kind = "release",
    action_throw_grenade = true, action_underhand_throw_grenade = true}

local husk_slot_types = {slot_combat_ability = "combat_ability", slot_grenade_ability = "grenade_ability"}
local husk_shortcut_releases = {
    zealot_throwing_knives = "grenade_ability_zealot_throwing_knives",
    broker_flash_grenade = "grenade_ability_quick_flash_grenade",
    broker_flash_grenade_improved = "grenade_ability_quick_flash_grenade",
}
local husk_shortcut_actions = {
    grenade_ability_zealot_throwing_knives = true,
    grenade_ability_quick_flash_grenade = true,
}

local husk_combat_casts = {
    veteran_combat_ability = "action_veteran_combat_ability",
    veteran_stealth_combat_ability = "action_veteran_combat_ability",
    zealot_invisibility = "action_stance_change",
    ogryn_taunt_shout = "action_shout",
    ogryn_gunlugger_stance = "action_stance_change",
    broker_focus = "action_stance_change",
    broker_punk_rage = "action_stance_change",
    psyker_shout = "action_shout",
    adamant_stance = "action_stance_change",
    psyker_overcharge_stance = "action_stance_change",
}

local husk_lunge_casts = {
    zealot_dash = {zealot_dash = true},
    adamant_charge = {adamant_charge = true},
    ogryn_charge = {ogryn_charge = true, ogryn_charge_damage = true,
        ogryn_charge_increased_distance = true, ogryn_charge_bleed = true},
}

local discharge_abilities = {cryptic_discharge = true, cryptic_discharge_base = true}

local function observe_husk_loadout(self, unit_uuid, previous)
    local equipped = self:equipped_abilities()
    local loadout = previous.loadout
    for _, ability_type in ipairs(ability_types) do
        local ability = equipped[ability_type]
        local name = ability and ability.name
        local old_name = loadout[ability_type]
        if name ~= old_name then
            local detector_template, source, confirmation_source
            if name then
                local weapon_template = husk_weapon_aliases[name] or name
                local weapon_cast = husk_weapon_casts[weapon_template]
                if weapon_cast and (weapon_cast.type == ability_type
                    or weapon_cast.dual_slot and (ability_type == "combat_ability" or ability_type == "grenade_ability")) then
                    detector_template, source = weapon_template, "husk_weapon_action"
                    confirmation_source = weapon_cast.confirmation_source
                elseif ability_type == "grenade_ability" and husk_shortcut_releases[name] then
                    detector_template, source = name, "husk_weapon_shortcut"
                elseif ability_type == "grenade_ability" and name == "cryptic_force_field" then
                    detector_template, source = name, "husk_personal_shield_spawn"
                elseif ability_type == "grenade_ability" and name == "cryptic_servo_skull_order" then
                    detector_template, source = name, "husk_servo_skull_state"
                elseif ability_type == "grenade_ability" and name == "cryptic_servo_skull_order_base" then
                    detector_template, source = name, "husk_servo_skull_empowered"
                elseif ability_type == "combat_ability" and discharge_abilities[name] then
                    detector_template, source = name, "husk_discharge_sound"
                elseif ability_type == "combat_ability" and husk_combat_casts[ability.ability_template] then
                    detector_template, source = ability.ability_template, "husk_combat_action"
                elseif ability_type == "combat_ability" and husk_lunge_casts[ability.ability_template] then
                    detector_template, source = ability.name, "husk_lunge_state"
                elseif ability_type == "combat_ability" and ability.ability_template == "cryptic_precision_stance" then
                    detector_template, source = ability.ability_template, "husk_ability_active"
                end
            end
            local rows = data_locations.PlayerAbilityCoverage()
            rows[#rows + 1] = {
                player_unit_uuid = unit_uuid,
                ability_type = ability_type,
                equipped_ability = name,
                detector_supported = source ~= nil,
                detector_template = detector_template,
                confirmation_source = confirmation_source,
                capture_source = source,
                time = get_gameplay_time(),
            }
            loadout[ability_type] = name
        end
    end
end

local function valid_local_ability(ability)
    local name = ability and ability.name
    return type(name) == "string" and name ~= "" and name ~= "none"
        and name ~= "not_equipped" and name ~= "dummy"
end

local function observe_local_abilities(self, unit)
    if not self._is_local_unit or self._unit_data_extension.is_resimulating then return end
    local unit_uuid = get_unit_uuid(unit)
    if not unit_uuid then return end
    local equipped = self:equipped_abilities()
    local coverage = mod.cache.local_ability_coverage
    local state = coverage[unit_uuid]
    if not state then
        state = {}
        coverage[unit_uuid] = state
    end
    for _, ability_type in ipairs(ability_types) do
        local ability = equipped[ability_type]
        local name = valid_local_ability(ability) and ability.name or nil
        if name ~= state[ability_type] then
            state[ability_type] = name
            if name then
                local psyker = ability_type == "grenade_ability"
                    and (name == "psyker_smite" or name == "psyker_chain_lightning")
                local rows = data_locations.PlayerAbilityCoverage()
                rows[#rows + 1] = {
                    player_unit_uuid = unit_uuid,
                    ability_type = ability_type,
                    equipped_ability = name,
                    detector_supported = psyker,
                    detector_template = psyker and name or ability.ability_template,
                    capture_source = psyker and "native_weapon_action" or "native_ability_use",
                    time = get_gameplay_time(),
                }
            end
        end
    end

end

local skull_telemetry_modes = {
    cryptic_servo_skull_order_cone_flame = "cone",
    cryptic_servo_skull_order_circle_flame = "circle",
    cryptic_servo_skull_order_heal_ally = "inject_ally",
}
local function observe_native_ability_use(self, ability_type, actual, source, telemetry_name)
    if not self._is_local_unit or not self._unit_data_extension
        or self._unit_data_extension.is_resimulating
        or (ability_type ~= "combat_ability" and ability_type ~= "grenade_ability") then return end
    local ability = self._equipped_abilities[ability_type]
    if not valid_local_ability(ability) then return end
    local unit_uuid = get_unit_uuid(self._unit)
    if not unit_uuid then return end
    local data = self._unit_data_extension
    local direct = data:read_component(ability_type .. "_action")
    local inventory = data:read_component("inventory")
    local weapon = data:read_component("weapon_action")
    local slot = ability_type == "combat_ability" and "slot_combat_ability" or "slot_grenade_ability"
    local component = inventory and inventory.wielded_slot == slot and weapon or direct
    local action = component and component.current_action_name
    if action == "none" or action == "" then action = nil end
    local charges
    if (ability.usage_cost_type or "charges") == "charges"
        and type(actual) == "number" and actual == actual and actual >= 0 and actual < math.huge then
        charges = actual
    end
    local rows = data_locations.PlayerAbilities()
    rows[#rows + 1] = {
        event_kind = "native_use",
        player_unit_uuid = unit_uuid,
        ability_type = ability_type,
        ability_name = ability.name,
        action_name = action,
        previous_action_name = component == weapon and ((ability.name == "psyker_smite" and action == "action_use_power")
            or (ability.name == "dauntless_syringe" and action == "action_use_syringe"))
            and weapon.previous_action_name or nil,
        skull_order_mode = ability.name == "cryptic_servo_skull_order" and skull_telemetry_modes[telemetry_name] or nil,
        charges_spent = charges,
        capture_source = source or "native_ability_use",
        time = get_gameplay_time(),
    }
end

local function observe_psyker_weapon_use(self)
    local extension = self._ability_extension
    local data = self._unit_data_extension
    if not extension or not extension._is_local_unit or data.is_resimulating then return end
    local ability = extension._equipped_abilities.grenade_ability
    local name = valid_local_ability(ability) and ability.name
    local weapon = data:read_component("weapon_action")
    local action = weapon.current_action_name
    if weapon.template_name == name
        and ((name == "psyker_smite" and action == "action_use_power")
            or (name == "psyker_chain_lightning" and (action == "action_spread" or action == "action_spread_charged"))) then
        observe_native_ability_use(extension, "grenade_ability", nil, "native_weapon_action")
    end
end

local function record_husk_cast(unit_uuid, ability_type, template, action, source, start_time, event_kind, time)
    local rows = data_locations.PlayerAbilities()
    local row = {
        event_kind = event_kind or "cast",
        player_unit_uuid = unit_uuid,
        ability_type = ability_type,
        ability_name = template,
        action_name = action,
        capture_source = source,
        action_start_time = start_time,
        time = time or get_gameplay_time(),
    }
    rows[#rows + 1] = row
    return row
end

local function observe_discharge_sound(_, _, object_id, event_id)
    if rawget(NetworkLookup.player_character_sounds, event_id) ~= "wwise/events/player/play_player_ability_discharge" then
        return
    end
    local unit = managers_state.unit_spawner:unit(object_id)
    local unit_id = get_unit_uuid(unit)
    local state = unit_id and mod.cache.husk_ability_actions[unit_id]
    local ability = state and state.loadout.combat_ability
    if discharge_abilities[ability] then
        record_husk_cast(unit_id, "combat_ability", ability, "discharge_sound", "husk_discharge_sound")
    end
end

local function claim_ability_deployment(unit)
    local seen = mod.cache.ability_deployment_units
    if seen[unit] then return false end
    seen[unit] = true
    return managers_state.unit_spawner:is_hot_join_sync_complete()
end

-- The client can receive a spawn, consumption or assist without seeing a
-- cast. Correlate to an observed action before assigning it to an ability slot.
local function confirm_ability_attempt(owner, template, source, kind)
    local owner_id = owner and get_unit_uuid(owner)
    local state = owner_id and mod.cache.husk_ability_actions[owner_id]
    local pending = state and state.deployment
    if not pending or pending.template ~= template then return end
    local time = get_gameplay_time()
    -- Spawn/RPC can follow the last weapon snapshot. Expire stale requests;
    -- retrying actions (Stimm Field) refresh this while they are observed.
    if time < pending.observed_at or time - pending.observed_at > 1 then return end
    state.deployment = nil
    local row = record_husk_cast(owner_id, pending.ability_type, template, pending.action, source,
        pending.start_time, kind, time)
    row.previous_action_name = pending.previous_action_name
end

local function confirm_ability_deployment(unit, owner, template, source)
    if claim_ability_deployment(unit) then
        confirm_ability_attempt(owner, template, source, "deployment_confirmed")
    end
end

local function observe_syringe_assist(self, _, peer, player_id, _, _, assist_type_id)
    if NetworkLookup.assist_type_lookup[assist_type_id] ~= "syringe_dauntless" then return end
    local player = self:player(peer, player_id)
    confirm_ability_attempt(player and player.player_unit, "dauntless_syringe", "husk_syringe_assist", "injection_confirmed")
end

local function observe_skull_order(self, unit)
    local owner_id = get_unit_uuid(self._owner_unit)
    local owner = owner_id and mod.cache.husk_ability_actions[owner_id]
    if not owner or owner.loadout.grenade_ability ~= "cryptic_servo_skull_order"
        or not GameSession.game_object_exists(self._game_session, self._game_object_id) then return end
    local state = GameSession.game_object_field(self._game_session, self._game_object_id, "state")
    local active = state == skull_states.inject_ally or state == skull_states.flamethrower
        or state == skull_states.flamethrower_shooting
    local cache = mod.cache.ability_skull_states
    if active and cache[unit] == false then
        local action = state == skull_states.inject_ally and "inject_ally" or "flamethrower"
        local row = record_husk_cast(owner_id, "grenade_ability", "cryptic_servo_skull_order", action, "husk_servo_skull_state")
        if action == "flamethrower" then
            local mode = GameSession.game_object_field(self._game_session, self._game_object_id, "flamethrower_type")
            if mode == skull_flame_types.cone then row.skull_order_mode = "cone" end
            if mode == skull_flame_types.circle then row.skull_order_mode = "circle" end
        end
    end
    cache[unit] = active
end

-- The base order starts this effect on the skull when empowerment is applied.
-- FX starts are replayed at join; the effect buffer index is reusable after stop.
local function observe_skull_empowerment(_, _, buffer_index, template_id, unit_id)
    -- This observer only recognizes one effect; unknown IDs are not ours to decode.
    if rawget(NetworkLookup.effect_templates, template_id) ~= "companion_servo_skull_empowered_effect" then return end
    local effects = mod.cache.ability_skull_effects
    if effects[buffer_index] then return end
    effects[buffer_index] = true
    local spawner = managers_state.unit_spawner
    if not spawner:is_hot_join_sync_complete() then return end
    local skull = spawner:unit(unit_id)
    local player = skull and managers_state.player_unit_spawn:owner(skull)
    local owner_id = player and get_unit_uuid(player.player_unit)
    local owner = owner_id and mod.cache.husk_ability_actions[owner_id]
    if owner and owner.loadout.grenade_ability == "cryptic_servo_skull_order_base" then
        record_husk_cast(owner_id, "grenade_ability", "cryptic_servo_skull_order_base", "empowered", "husk_servo_skull_empowered")
    end
end

local function stop_skull_empowerment(_, _, buffer_index, is_player_effect)
    if not is_player_effect then mod.cache.ability_skull_effects[buffer_index] = nil end
end

local shield_weapon_by_unit_name = {
    ["content/characters/player/human/attachments_combat/psyker_shield/shield_wall_functional"] = "psyker_force_field",
    ["content/characters/player/human/attachments_combat/psyker_shield/shield_sphere_functional"] = "psyker_force_field_dome",
}

local shield_match_window = 0.25

local function queue_shield_spawn(unit, owner, template)
    if not claim_ability_deployment(unit) then return end
    local owner_id = get_unit_uuid(owner)
    local state = owner_id and mod.cache.husk_ability_actions[owner_id]
    if not state then return end
    local spawns = state.shield_spawns
    if not spawns then
        spawns = {}
        state.shield_spawns = spawns
    end
    spawns[#spawns + 1] = {template = template, time = get_gameplay_time()}
end

local function match_shield_deployments(unit_id, state)
    local spawns, attempts = state.shield_spawns, state.shield_attempts
    if not spawns and not attempts then return end
    local time = get_gameplay_time()
    -- The spawn callback can precede application of the matching weapon snapshot.
    -- Wait for that snapshot before letting an older attempt claim the spawn.
    while spawns and spawns[1] and time >= spawns[1].time + shield_match_window do
        local spawn = table.remove(spawns, 1)
        local best
        if attempts then
            for i, attempt in ipairs(attempts) do
                local age = spawn.time - attempt.start_time
                if attempt.template == spawn.template and age >= 0 and age <= shield_match_window
                    and attempt.observed_at <= spawn.time + shield_match_window
                    and (not best or attempt.start_time > attempts[best].start_time) then
                    best = i
                end
            end
        end
        if best then
            local attempt = table.remove(attempts, best)
            record_husk_cast(unit_id, attempt.ability_type, attempt.template, attempt.action, "husk_deployable_spawn",
                attempt.start_time, "deployment_confirmed", spawn.time)
        end
    end
    if spawns and #spawns == 0 then state.shield_spawns = nil end
    if attempts then
        for i = #attempts, 1, -1 do
            if time > attempts[i].start_time + 2 * shield_match_window then
                table.remove(attempts, i)
            end
        end
        if #attempts == 0 then state.shield_attempts = nil end
    end
end

local function observe_ability_deployable_spawn(self, unit, object_id, is_husk)
    if not is_husk then return end
    local session = managers_state.game_session:game_session()
    local field = GameSession.game_object_field
    local unit_template = self._unit_template_network_lookup[field(session, object_id, "unit_template")]
    local template
    if unit_template == "psyker_force_field" then
        local unit_name = NetworkLookup.force_field_unit_names[field(session, object_id, "unit_name_id")]
        template = shield_weapon_by_unit_name[unit_name]
    elseif unit_template == "broker_stimm_field_crate_deployable" then
        template = "broker_stimm_field"
    elseif unit_template == "cryptic_personal_force_field" then
        if not claim_ability_deployment(unit) then return end
        local owner_unit = managers_state.unit_spawner:unit(field(session, object_id, "owner_unit_id"))
        local owner_id = get_unit_uuid(owner_unit)
        local state = owner_id and mod.cache.husk_ability_actions[owner_id]
        if state and state.loadout.grenade_ability == "cryptic_force_field" then
            local remaining = field(session, object_id, "remaining_duration")
            local max_duration = field(session, object_id, "max_duration")
            if remaining > 0 and max_duration - remaining <= 1 then
                record_husk_cast(owner_id, "grenade_ability", "cryptic_force_field", "shield_spawn",
                    "husk_personal_shield_spawn", nil, "deployment_confirmed")
            end
        end
        return
    end
    if not template then return end
    local owner = managers_state.unit_spawner:unit(field(session, object_id, "owner_unit_id"))
    if unit_template == "psyker_force_field" then
        queue_shield_spawn(unit, owner, template)
    else
        confirm_ability_deployment(unit, owner, template, "husk_deployable_spawn")
    end
end

-- IDs are the sorted predictable_units list in predicted_unit_unit_template.
local predicted_deployment_weapons = {"dauntless_banner", "dauntless_area_buff_drone"}

local function observe_predicted_deployment(self, _, peer, local_player_id, component_id, context_id)
    local component = NetworkLookup.action_handler_component_names[component_id]
    if component ~= "weapon_action" then return end
    local hash = Application.make_hash(peer, local_player_id, component, context_id)
    local prepared = self._prepared_units[hash]
    if not prepared then return end
    for _, entry in ipairs(prepared) do
        if entry.unit and entry.peer_id == peer and entry.local_player_id == local_player_id
            and entry.action_component_name == component and entry.action_context_id == context_id then
            local object_id = managers_state.unit_spawner:game_object_id(entry.unit)
            local session = managers_state.game_session:game_session()
            local template = object_id and predicted_deployment_weapons[GameSession.game_object_field(session, object_id, "unit_name_id")]
            if template then
                local player = Managers.player:player(peer, local_player_id)
                confirm_ability_deployment(entry.unit, player and player.player_unit, template, "husk_predicted_consumption")
            end
            return
        end
    end
end

local function observe_drone_launch(self, state, unit)
    if (state ~= "true_flight" and state ~= "deployed") or self._projectile_template.name ~= "area_buff_drone" then return end
    local owner_id = GameSession.game_object_field(self._game_session, self._game_object_id, "owner_unit_id")
    local owner = managers_state.unit_spawner:unit(owner_id)
    confirm_ability_deployment(unit, owner, "adamant_area_buff_drone", "husk_projectile_launch")
end

local function observe_husk_ability(self, unit)
    local data = ScriptUnit.extension(unit, "unit_data_system")
    local weapon = data:read_component("weapon_action")
    local combat = data:read_component("combat_ability_action")
    local inventory = data:read_component("inventory")
    if not weapon or not combat or not inventory then return end
    local lunge = data:read_component("lunge_character_state")
    local is_lunging = lunge and lunge.is_lunging
    local combat_ability = data:read_component("combat_ability")
    local combat_active = combat_ability and combat_ability.active

    local unit_uuid = get_unit_uuid(unit)
    local cache = mod.cache.husk_ability_actions
    local previous = cache[unit_uuid]
    local template, action, start, slot = weapon.template_name, weapon.current_action_name, weapon.start_t, inventory.wielded_slot
    local combat_template, combat_action = combat.template_name, combat.current_action_name
    if previous then
        local cast = husk_weapon_casts[template]
        local ability_type = cast and (cast.dual_slot and husk_slot_types[slot] or cast.slot == slot and cast.type)
        if ability_type and cast[action] == true and type(start) == "number" then
            local changed = previous.template ~= template or previous.action ~= action or previous.start ~= start or previous.slot ~= slot
            if cast.confirmation_source then
                local time = get_gameplay_time()
                local shield = template == "psyker_force_field" or template == "psyker_force_field_dome"
                if changed then
                    local attempt = {template = template, action = action, start_time = start,
                        previous_action_name = template == "dauntless_syringe" and weapon.previous_action_name or nil,
                        ability_type = ability_type, observed_at = time}
                    if shield then
                        local attempts = previous.shield_attempts
                        if not attempts then
                            attempts = {}
                            previous.shield_attempts = attempts
                        end
                        attempts[#attempts + 1] = attempt
                    else
                        previous.deployment = attempt
                    end
                    local row = record_husk_cast(unit_uuid, ability_type, template, action, "husk_weapon_action", start, cast.event_kind, time)
                    row.previous_action_name = attempt.previous_action_name
                elseif not shield and previous.deployment then
                    previous.deployment.observed_at = time
                end
            elseif changed then
                local row = record_husk_cast(unit_uuid, ability_type, template, action, "husk_weapon_action", start, cast.event_kind)
                if template == "psyker_smite" then row.previous_action_name = weapon.previous_action_name end
            end
        end
        if husk_shortcut_actions[action] and type(start) == "number"
            and (previous.action ~= action or previous.start ~= start or previous.template ~= template) then
            local ability = self:equipped_abilities().grenade_ability
            local name = ability and ability.name
            if husk_shortcut_releases[name] == action then
                record_husk_cast(unit_uuid, "grenade_ability", name, action, "husk_weapon_shortcut", start, "release")
            end
        end
        if is_lunging and previous.is_lunging == false then
            local ability = self:equipped_abilities().combat_ability
            local templates = ability and husk_lunge_casts[ability.ability_template]
            if templates and templates[lunge.lunge_template] then
                record_husk_cast(unit_uuid, "combat_ability", ability.name, lunge.lunge_template, "husk_lunge_state")
            end
        end
        -- The toggle can finish before its current action reaches the husk.
        if combat_active == true and previous.combat_active == false
            and previous.loadout.combat_ability == "cryptic_precision_stance" then
            local ability = self:equipped_abilities().combat_ability
            if ability and ability.name == previous.loadout.combat_ability then
                record_husk_cast(unit_uuid, "combat_ability", ability.name, "stance_activated", "husk_ability_active")
            end
        end
        if combat_action and husk_combat_casts[combat_template] == combat_action
            and (previous.combat_template ~= combat_template or previous.combat_action ~= combat_action) then
            record_husk_cast(unit_uuid, "combat_ability", combat_template, combat_action, "husk_combat_action")
        end
    else
        previous = {loadout = {}}
        cache[unit_uuid] = previous
    end
    match_shield_deployments(unit_uuid, previous)
    observe_husk_loadout(self, unit_uuid, previous)
    previous.is_lunging = is_lunging
    previous.combat_active = combat_active
    previous.template, previous.action, previous.start, previous.slot = template, action, start, slot
    previous.combat_template, previous.combat_action = combat_template, combat_action
end

--Datasource template array--
datasource_templates = {
    {name = "ClientAttackWounds", hook_templates = {}},
    {   name = "AttackReportManager",
        hook_templates = {
            {
                hook_class = CLASS.AttackReportManager,
                hook_functions = {
                    add_attack_result = add_attack_result,
                },
            },
        },
    },
    {   name = "PlayerBlockedAttacks",
        hook_templates = {
            {
                hook_class = Block,
                hook_functions = {
                    player_blocked_attack = player_blocked_attack,
                },
            },
        },
    },
    {   name = "PlayerSuppressionExtension",
        hook_templates = {
            {
                hook_class = CLASS.PlayerSuppressionExtension,
                hook_functions = {
                    rpc_player_suppressed = rpc_player_suppressed,
                },
            },
        },
    },
    {   name = "InteracteeSystem",
        hook_templates = {
            {
                hook_class = CLASS.InteracteeSystem,
                hook_functions = {
                    rpc_interaction_started = rpc_interaction_started,
                    rpc_interaction_stopped = rpc_interaction_stopped,
                    rpc_interaction_set_missing_player = rpc_interaction_set_missing_player,
                    rpc_interaction_hot_join = rpc_interaction_hot_join,
                },
            },
        },
    },
    {   name = "HuskCoherencyExtension",
        hook_templates = {
            {
                hook_class = CLASS.HuskCoherencyExtension,
                hook_functions = {
                    rpc_player_unit_enter_coherency = rpc_player_unit_enter_coherency,
                    rpc_player_unit_exit_coherency = rpc_player_unit_exit_coherency,
                },
            },
        },
    },
    {   name = "PlayerBuffExtension",
        hook_templates = {
            {
                hook_class = CLASS.PlayerUnitBuffExtension,
                hook_functions = {
                    rpc_add_buff = rpc_add_buff,
                    rpc_add_buff_with_stacks = rpc_add_buff_with_stacks,
                    rpc_remove_buff = rpc_remove_buff,
                    rpc_remove_buff_stacks = rpc_remove_buff_stacks,
                    rpc_buff_batched_proc_set_active_time = rpc_buff_batched_proc_set_active_time,
                    rpc_buff_set_start_time = rpc_buff_set_start_time,
                },
            },
            {
                hook_class = CLASS.PlayerHuskBuffExtension,
                hook_functions = {
                    rpc_add_buff = rpc_add_buff,
                    rpc_remove_buff = rpc_remove_buff,
                    rpc_remove_buff_stacks = rpc_remove_buff_stacks,
                    rpc_buff_batched_proc_set_active_time = rpc_buff_batched_proc_set_active_time,
                    rpc_buff_set_start_time = rpc_buff_set_start_time,
                },
            },
        },
    },
    {   name = "MinionBuffExtension",
        hook_templates = {
            {
                hook_class = CLASS.MinionBuffExtension,
                hook_functions = {
                    rpc_add_buff = rpc_add_buff,
                    rpc_add_buff_with_stacks = rpc_add_buff_with_stacks,
                    rpc_remove_buff = rpc_remove_buff,
                    rpc_remove_buff_stacks = rpc_remove_buff_stacks,
                    rpc_buff_batched_proc_set_active_time = rpc_buff_batched_proc_set_active_time,
                    rpc_buff_set_start_time = rpc_buff_set_start_time,
                },
            },
        },
    },
    {   name = "UnitSpawnerManager",
        hook_templates = {
            {
                hook_class = CLASS.UnitSpawnerManager,
                hook_functions = {
                    _add_network_unit = add_network_unit,
                    _remove_network_unit = function(_, unit)
                        mod.cache.ability_deployment_units[unit] = nil
                        mod.cache.ability_skull_states[unit] = nil
                        utilities.unregister_unit(unit)
                    end,
                },
            },
        },
    },
    {   name = "PlayerProfiles",
        hook_templates = {},
    },
    {   name = "PickupSystem",
        hook_templates = {
            {
                hook_class = CLASS.PickupSystem,
                hook_functions = {
                    rpc_player_collected_materials = rpc_player_collected_materials,
                },
            },
        },
    },
    {   name = "BossSystem",
        hook_templates = {
            {
                hook_class = CLASS.BossSystem,
                hook_functions = {
                    rpc_start_boss_encounter = rpc_start_boss_encounter,
                },
            },
        },
    },
    {   name = "PickupAnimationSystem",
        hook_templates = {
            {
                hook_class = CLASS.PickupAnimationSystem,
                hook_functions = {
                    rpc_start_pickup_animation = rpc_start_pickup_animation,
                    rpc_start_place_animation = rpc_start_place_animation,
                },
            },
        },
    },
    {   name = "LuggableSocketSystem",
        hook_templates = {
            {
                hook_class = CLASS.LuggableSocketSystem,
                hook_functions = {
                    rpc_luggable_socket_luggable = rpc_luggable_socket_luggable,
                    rpc_luggable_socket_unlock = rpc_luggable_socket_unlock,
                    rpc_luggable_socket_set_visibility = rpc_luggable_socket_set_visibility,
                },
            },
        },
    },
    {   name = "VisualLoadoutSystem",
        hook_templates = {
            {
                hook_class = CLASS.VisualLoadoutSystem,
                hook_functions = {
                    rpc_player_wield_slot = rpc_player_wield_slot,
                    rpc_player_unwield_slot = rpc_player_unwield_slot,
                },
            },
            {
                hook_class = CLASS.PlayerUnitWeaponExtension,
                hook_functions = {
                    on_slot_wielded = on_slot_wielded,
                    on_slot_unwielded = on_slot_unwielded,
                },
            },
        },
    },
    {   name = "PlayerHuskVisualLoadoutExtension",
        hook_templates = {
            {
                hook_class = CLASS.PlayerHuskVisualLoadoutExtension,
                hook_functions = {
                    rpc_player_equip_item_from_profile_to_slot = rpc_player_equip_item_from_profile_to_slot,
                    rpc_player_equip_item_to_slot = rpc_player_equip_item_to_slot,
                    rpc_player_unequip_item_from_slot = rpc_player_unequip_item_from_slot,
                },
            },
        },
    },
    {   name = "HealthStationSystem",
        hook_templates = {
            {
                hook_class = CLASS.HealthStationSystem,
                hook_functions = {
                    rpc_health_station_use = rpc_health_station_use,
                    rpc_health_station_on_socket_spawned = rpc_health_station_on_socket_spawned,
                    --rpc_health_station_on_battery_spawned = rpc_health_station_on_battery_spawned,
                    rpc_health_station_sync_charges = rpc_health_station_sync_charges,
                    rpc_health_station_hot_join = rpc_health_station_hot_join,
                },
            },
        },
    },
    {   name = "ServoSkullEvents",
        hook_templates = {
            {
                hook_class = CLASS.ServoSkullSystem,
                hook_functions = {
                    rpc_servo_skull_do_pulse_fx = rpc_servo_skull_do_pulse_fx,
                    rpc_servo_skull_player_nearby = rpc_servo_skull_player_nearby,
                    rpc_servo_skull_activator_set_visibility = rpc_servo_skull_activator_set_visibility,
                    rpc_servo_skull_set_scanning_active = rpc_servo_skull_set_scanning_active,
                },
            },
            {
                hook_class = CLASS.MinigameSystem,
                hook_functions = {
                    --rpc_minigame_hot_join = rpc_minigame_hot_join,
                    rpc_minigame_sync_start = rpc_minigame_sync_start,
                    rpc_minigame_sync_stop = rpc_minigame_sync_stop,
                    rpc_minigame_sync_completed = rpc_minigame_sync_completed,
                },
            },
            {
                hook_class = CLASS.DecoderDeviceSystem,
                hook_functions = {
                    rpc_decoder_device_hot_join = rpc_decoder_device_hot_join,
                    rpc_decoder_device_enable_unit = rpc_decoder_device_enable_unit,
                    rpc_decoder_device_place_unit = rpc_decoder_device_place_unit,
                    rpc_decoder_device_start_decode = rpc_decoder_device_start_decode,
                    rpc_decoder_device_decode_interrupt = rpc_decoder_device_decode_interrupt,
                    rpc_decoder_device_finished = rpc_decoder_device_finished,
                },
            },
            {
                hook_class = CLASS.ScanningEventSystem,
                hook_functions = {
                    rpc_scanning_device_finished = rpc_scanning_device_finished,
                    rpc_scanning_device_hot_join = rpc_scanning_device_hot_join,
                },
            },
        },
    },
    {   name = "SmartTagSystem",
        hook_templates = {
            {
                hook_class = CLASS.SmartTagSystem,
                hook_functions = {
                    _create_tag_locally = create_tag_locally,
                    _remove_tag_locally = remove_tag_locally,
                    _add_reply_locally = add_reply_locally,
                },
            },
        },
    },
    {   name = "PlayerUnitStatus",
        hook_templates = {
            {
                hook_class = CLASS.PlayerUnitMoodExtension,
                hook_functions = {
                    update = PUME_update,
                },
            },
        },
    },
    {   name = "PlayerUnitMoodExtension",
        hook_templates = {
            {
                hook_class = CLASS.PlayerUnitMoodExtension,
                hook_functions = {
                    add_timed_mood = add_timed_mood,
                },
            },
        },
    },
    {name = "PlayerAbilityCoverage", hook_templates = {}},
    {   name = "PlayerAbilities",
        hook_templates = {
            {hook_class = CLASS.ActionDamageTarget, hook_functions = {start = observe_psyker_weapon_use}},
            {hook_class = CLASS.ActionChainLightning, hook_functions = {start = observe_psyker_weapon_use}},
            {hook_class = CLASS.UnitSpawnerManager, hook_functions = {_add_network_unit = observe_ability_deployable_spawn}},
            {hook_class = CLASS.PredictedUnitSpawnerSystem, hook_functions = {rpc_predicted_unit_consumed = observe_predicted_deployment}},
            {hook_class = CLASS.ProjectileHuskLocomotionExtension, hook_functions = {_switch_locomotion_state = observe_drone_launch}},
            {hook_class = CLASS.PlayerManager, hook_functions = {rpc_player_assisted_team = observe_syringe_assist}},
            {hook_class = CLASS.PlayerUnitFxExtension, hook_functions = {rpc_play_player_sound = observe_discharge_sound}},
            {hook_class = CLASS.FlyingCompanionHuskMovementExtension, hook_functions = {post_update = observe_skull_order}},
            {hook_class = CLASS.FxSystem, hook_functions = {
                rpc_start_template_effect = observe_skull_empowerment, rpc_stop_template_effect = stop_skull_empowerment,
            }},
            {
                hook_class = CLASS.PlayerUnitAbilityExtension,
                hook_functions = 
                {
                    update = function(self, unit, dt, t)
                        observe_local_abilities(self, unit)
                        PlayerAbilityExtensionUpdate(self, unit, dt, t)
                    end,
                },
            },
            {
                hook_class = CLASS.PlayerHuskAbilityExtension,
                hook_functions =
                {
                    update = function(self, unit, dt, t)
                        observe_husk_ability(self, unit)
                        PlayerAbilityExtensionUpdate(self, unit, dt, t)
                    end,
                },
            },
        },
    },
    {   name = "MinionDeathManager",
        hook_templates = {
            {
                hook_class = CLASS.MinionDeathManager,
                hook_functions = {
                    rpc_minion_set_dead = rpc_minion_set_dead,
                },
            },
        },
    },
    {   name = "MinionSuppressionHuskExtension",
        hook_templates = {
            {
                hook_class = CLASS.MinionSuppressionHuskExtension,
                hook_functions = {
                    rpc_server_reported_unit_suppression = rpc_server_reported_unit_suppression,
                },
            },
        },
    },
    {   name = "AuthorityPlayerBuffEvents",
        hook_templates = {},
    },
    {   name = "PlayerBuffUptime",
        hook_templates = {},
    },
    {   name = "Players",
    hook_templates = {},
},
}

local output = {
    datasource_templates = datasource_templates,
    data_locations = data_locations,
    record_interaction = record_interaction,
    read_defender_state = read_defender_state,
    observe_native_ability_use = observe_native_ability_use,
    bind_attack_observer = function(observer) observe_attack_report = observer end,
    bind_utilities = function(shared)
        utilities = shared
        get_unit_uuid = shared.get_unit_uuid
        get_position = shared.get_position
        get_gameplay_time = shared.get_gameplay_time
        vector_to_string = shared.vector_to_string
    end,
}

return output