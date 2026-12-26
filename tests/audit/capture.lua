local fixture = dofile("tests/audit/fixture.lua")
local mod = fixture.mod
local function noop() end
local function class_double()
    return setmetatable({}, {__index = function(t, method)
        t[method] = noop
        return noop
    end})
end
CLASS = setmetatable({}, {__index = function(t, name)
    t[name] = class_double()
    return t[name]
end})

local server, level = {}, {}
local function unit(id, is_level, x)
    local value = {id = id, is_level = is_level, position = {x, 0, 0}}
    local units = is_level and level or server
    units[id] = value
    return value
end
local actor = unit(1, false, 1)
local replier = unit(2, false, 2)
local enemy = unit(3, false, 3)
local network_device = unit(9, false, 9)
local level_device = unit(9, true, 19)
local swapped = unit(10, true, 10)
local unit_spawner = {}
function unit_spawner:unit(id, is_level)
    assert(type(id) == "number" and id ~= -1, "not a game object/level ID")
    return (is_level and level or server)[id]
end
function unit_spawner:game_object_id_or_level_index(value) return value.is_level, value.id end
Managers = {
    state = {unit_spawner = unit_spawner},
    time = {has_timer = function() return true end, time = function() return 12 end},
    player = {player = function() return nil end},
}
Unit = {alive = function() return true end, world_position = function(value) return value.position end}
Vector3 = {to_array = function(value) return {unpack(value)} end}
NetworkLookup = {
    material_type_lookup = {"plasteel"}, material_size_lookup = {"small"},
    interaction_result = {"success"}, player_inventory_slot_names = {"slot_primary"},
    buff_templates = {[3] = "fixture_buff", [5] = "fixture_parent"},
    archetype_talent_names = {[1] = "n/a", [13] = "fixture_talent"},
}

-- Engine callbacks at the DMF boundary; the wrappers, registrations and row builders are PDI's.
local Block = {player_blocked_attack = noop}
package.loaded["scripts/utilities/attack/block"] = Block
-- Only the original implementation imports this reason enumeration.
package.loaded["scripts/extension_systems/smart_tag/smart_tag"] = {REMOVE_TAG_REASONS = {}}
table.keys = function(t)
    local keys = {}
    for key in pairs(t) do keys[#keys + 1] = key end
    return keys
end
table.mirror_array_inplace = function(t)
    for index, name in ipairs(t) do t[name] = index end
    return t
end

CLASS.PlayerUnitAbilityExtension.consume_ability_usage_cost = function(self)
    if self.fail then error(self.fail, 0) end
    return 3, self.actual, nil, "tail"
end
CLASS.ActionActivateForceShield._consume_ability_usage_cost = function() return 1, 1, nil, "shield" end
local material_calls = 0
CLASS.PickupSystem.rpc_player_collected_materials = function(_, channel, peer, material, size)
    assert(channel == 7 and peer == "unresolved-peer" and material == 1 and size == 1)
    material_calls = material_calls + 1
end
local tag_class = CLASS.SmartTagSystem
function tag_class:_create_tag_locally(id, name, tagger, target, location)
    self._all_tags[id] = {
        template = function() return {name = name} end,
        tagger_unit = function() return tagger end,
        target_unit = function() return target end,
        target_location = function() return location end,
    }
    return self._all_tags[id]
end
function tag_class:rpc_set_smart_tag(_, id, name, tagger, target)
    return self:_create_tag_locally(id, name, tagger, target)
end
function tag_class:_remove_tag_locally(id) self._all_tags[id] = nil end
local buff_original_calls = 0
CLASS.PlayerUnitBuffExtension.rpc_add_buff_with_stacks = function()
    buff_original_calls = buff_original_calls + 1
end
CLASS.PlayerHuskBuffExtension.rpc_add_buff = function()
    buff_original_calls = buff_original_calls + 1
end
CLASS.PlayerHuskVisualLoadoutExtension.rpc_player_unequip_item_from_slot = function(self)
    self._equipment.slot_primary.item = nil
end
local function interaction_started(self, actor)
    self.actor = actor
end
local function interaction_stopped(self, result, actor)
    self.actor, self.outcome = actor, result
    return nil, result
end
CLASS.InteracteeExtension.started = interaction_started
CLASS.InteracteeExtension.stopped = interaction_stopped
CLASS.PlayerInteracteeExtension.started = interaction_started
CLASS.PlayerInteracteeExtension.stopped = interaction_stopped
function CLASS.InteracteeSystem:rpc_interaction_stopped(_, id, is_level, actor_id, result)
    local extension = self._unit_to_extension_map[unit_spawner:unit(id, is_level)]
    if extension.stopped then
        local actor = actor_id ~= -1 and unit_spawner:unit(actor_id) or nil
        return extension:stopped(NetworkLookup.interaction_result[result], actor)
    end
end
local mood_original_calls = 0
CLASS.PlayerUnitMoodExtension.add_timed_mood = function() mood_original_calls = mood_original_calls + 1 end
function CLASS.PlayerUnitMoodExtension:rpc_trigger_timed_mood(_, _, mood)
    self:add_timed_mood(12, mood)
end

local PDI = {data = {session_data = {}}, debug = noop}
PDI.utilities = fixture.load("modules/utilities.lua")
PDI.utilities.init(PDI)
PDI.api_manager = fixture.load("modules/api_manager.lua")
PDI.datasource_manager = fixture.load("modules/datasource_manager.lua")
PDI.api_manager.init(PDI)
PDI.datasource_manager.init(PDI)
PDI.datasource_manager.add_datasources(PDI.data.session_data)
local rows = PDI.data.session_data.datasources
local uuid = PDI.utilities.get_unit_uuid

local original_failure = {}
local order = {}
local sample = {method = function(value)
    order[#order + 1] = "game"
    if value == "original error" then error(original_failure, 0) end
    return false, nil, "tail"
end}
local function register(name, fn)
    mod.datasources.register_datasource({name = name, hook_templates = {{hook_class = sample, hook_functions = {method = fn}}}})
end
register("sample A", function()
    order[#order + 1] = "A"
    error("capture error", 0)
end)
register("sample B", function() order[#order + 1] = "B" end)
PDI.datasource_manager.activate_hooks()

local failures = {}
local function check(name, run)
    local ok, err = xpcall(run, debug.traceback)
    if not ok then failures[#failures + 1] = name .. ": " .. tostring(err) end
end

check("wrapper preserves order, results and original failures", function()
    local function expect_tuple(...)
        local a, b, c = ...
        assert(select("#", ...) == 3 and a == false and b == nil and c == "tail")
    end
    expect_tuple(sample.method())
    assert(table.concat(order, ",") == "A,B,game")
    assert(#mod.errors == 1 and mod.errors[1]:find("capture error", 1, true))
    register("sample C", function() order[#order + 1] = "C" end)
    table.clear(order)
    expect_tuple(sample.method())
    assert(table.concat(order, ",") == "A,B,C,game" and #mod.errors == 1)
    local ok, err = pcall(sample.method, "original error")
    assert(not ok and err == original_failure and #mod.errors == 1)
    mod:disable_all_hooks()
    PDI.datasource_manager.clear_cache()
    PDI.datasource_manager.activate_hooks()
    mod:enable_all_hooks()
    expect_tuple(sample.method())
    assert(#mod.errors == 2 and mod.hook_counts[sample].method == 1)
end)

check("local ability use preserves native results and records actual evidence", function()
    local events, coverage = rows.PlayerAbilities, rows.PlayerAbilityCoverage
    local offset, coverage_offset = #events, #coverage
    local components = {
        weapon_action = {template_name = "psyker_smite", current_action_name = "none"},
        inventory = {wielded_slot = "slot_grenade_ability"},
        combat_ability_action = {current_action_name = "action_shout"},
        grenade_ability_action = {current_action_name = "none"},
    }
    local data = {is_resimulating = false, read_component = function(_, name) return components[name] end}
    local equipped = {combat_ability = {name = "veteran_shout", ability_template = "veteran_combat_ability"},
        grenade_ability = {name = "psyker_smite"}}
    local extension = {
        _is_local_unit = true, _unit = actor, _unit_data_extension = data, _equipped_abilities = equipped,
        equipped_abilities = function(self) return self._equipped_abilities end,
        ability_enabled = function() return false end,
        remaining_ability_charges = function() return 0 end,
        actual = 2,
    }
    local class = CLASS.PlayerUnitAbilityExtension
    class.update(extension, actor, 0, 12)
    assert(#coverage == coverage_offset + 2)
    assert(coverage[coverage_offset + 1].equipped_ability == "veteran_shout"
        and coverage[coverage_offset + 1].detector_supported == false)
    assert(coverage[coverage_offset + 2].equipped_ability == "psyker_smite"
        and coverage[coverage_offset + 2].detector_supported == true)
    local function expect_tuple(...)
        assert(select("#", ...) == 4 and select(1, ...) == 3 and select(2, ...) == extension.actual
            and select(3, ...) == nil and select(4, ...) == "tail")
    end
    expect_tuple(class.consume_ability_usage_cost(extension, "combat_ability"))
    local row = events[offset + 1]
    assert(row.event_kind == "native_use" and row.ability_name == "veteran_shout"
        and row.ability_type == "combat_ability" and row.action_name == "action_shout"
        and row.player_unit_uuid == uuid(actor) and row.charges_spent == 2
        and row.capture_source == "native_ability_use")
    extension.actual = 0
    expect_tuple(class.consume_ability_usage_cost(extension, "combat_ability"))
    assert(events[offset + 2].charges_spent == 0)
    equipped.combat_ability.usage_cost_type = "resource"
    extension.actual = 7
    expect_tuple(class.consume_ability_usage_cost(extension, "combat_ability"))
    assert(events[offset + 3].charges_spent == nil)
    extension.actual = math.huge
    equipped.combat_ability.usage_cost_type = "charges"
    expect_tuple(class.consume_ability_usage_cost(extension, "combat_ability"))
    assert(events[offset + 4].charges_spent == nil)
    data.is_resimulating = true
    expect_tuple(class.consume_ability_usage_cost(extension, "combat_ability"))
    data.is_resimulating = false
    extension._is_local_unit = false
    expect_tuple(class.consume_ability_usage_cost(extension, "combat_ability"))
    extension._is_local_unit = true
    assert(#events == offset + 4)
    local failure = {}
    extension.fail = failure
    local ok, err = pcall(class.consume_ability_usage_cost, extension, "combat_ability")
    assert(not ok and err == failure and #events == offset + 4)
    extension.fail = nil

    components.weapon_action.current_action_name = "action_use_power"
    components.weapon_action.previous_action_name = "action_charge_target_sticky"
    local action = {_ability_extension = extension, _unit_data_extension = data}
    CLASS.ActionDamageTarget.start(action)
    local psyker = events[offset + 5]
    assert(psyker.event_kind == "native_use" and psyker.ability_name == "psyker_smite"
        and psyker.action_name == "action_use_power" and psyker.charges_spent == nil
        and psyker.capture_source == "native_weapon_action"
        and psyker.previous_action_name == "action_charge_target_sticky")
    data.is_resimulating = true
    CLASS.ActionDamageTarget.start(action)
    data.is_resimulating = false
    extension._is_local_unit = false
    CLASS.ActionDamageTarget.start(action)
    extension._is_local_unit = true
    assert(#events == offset + 5)
    equipped.grenade_ability = {name = "psyker_chain_lightning"}
    components.weapon_action.template_name = "psyker_chain_lightning"
    components.weapon_action.current_action_name = "action_spread"
    CLASS.ActionChainLightning.start(action)
    components.weapon_action.current_action_name = "action_spread_charged"
    CLASS.ActionChainLightning.start(action)
    assert(events[offset + 6].action_name == "action_spread"
        and events[offset + 7].action_name == "action_spread_charged")
    local shield = {_ability_extension = extension, _ability_type = "combat_ability", _capacitance_cost_when_empty = 0.5}
    local function expect_shield(...)
        assert(select("#", ...) == 4 and select(1, ...) == 1 and select(2, ...) == 1
            and select(3, ...) == nil and select(4, ...) == "shield")
    end
    expect_shield(CLASS.ActionActivateForceShield._consume_ability_usage_cost(shield))
    assert(#events == offset + 8 and events[offset + 8].capture_source == "native_weapon_action"
        and events[offset + 8].charges_spent == nil)
    equipped.grenade_ability = {name = "dummy"}
    local previous_coverage = #coverage
    class.update(extension, actor, 0, 12)
    assert(#coverage == previous_coverage)
    mod:disable_all_hooks()
    expect_tuple(class.consume_ability_usage_cost(extension, "combat_ability"))
    assert(#events == offset + 8)
    mod:enable_all_hooks()
    equipped.grenade_ability = {name = "cryptic_servo_skull_order"}
    extension.actual = 1
    for i, variant in ipairs({{"cone_flame", "cone"}, {"circle_flame", "circle"}, {"heal_ally", "inject_ally"}}) do
        expect_tuple(class.consume_ability_usage_cost(extension, "grenade_ability", nil, nil,
            "cryptic_servo_skull_order_" .. variant[1]))
        local use = events[offset + 8 + i]
        assert(#events == offset + 8 + i and use.skull_order_mode == variant[2] and use.charges_spent == 1)
    end
    equipped.grenade_ability = {name = "dauntless_syringe", usage_cost_type = "resource"}
    components.weapon_action.current_action_name = "action_use_syringe"
    components.weapon_action.previous_action_name = "action_select_lunge_or_use"
    expect_tuple(class.consume_ability_usage_cost(extension, "grenade_ability"))
    assert(events[offset + 12].previous_action_name == "action_select_lunge_or_use"
        and not events[offset + 12].charges_spent)
end)

check("unresolved material collector", function()
    CLASS.PickupSystem.rpc_player_collected_materials({}, 7, "unresolved-peer", 1, 1)
    local material = assert(rows.PickupSystem[1])
    assert(material_calls == 1 and material.peer_id == "unresolved-peer")
    assert(material.player_unit_uuid == nil and material.material_type == "plasteel" and material.material_size == "small")
end)

check("smart tag host and receiver", function()
    local host = setmetatable({_all_tags = {}}, {__index = tag_class})
    local receiver = setmetatable({_all_tags = {}}, {__index = tag_class})
    assert(host:_create_tag_locally(42, "enemy", actor, enemy) == host._all_tags[42])
    receiver:rpc_set_smart_tag(7, 42, "enemy", actor, enemy)
    local events = rows.SmartTagSystem
    assert(#events == 2)
    for _, row in ipairs(events) do
        assert(row.event == "set_smart_tag" and row.tag_id == 42)
        assert(row.target_unit_uuid == uuid(enemy) and row.tagger_unit_uuid == uuid(actor))
    end
    local unresolved = {}
    receiver:_create_tag_locally(42, "enemy", actor, enemy, nil, {[replier] = {name = "ack"}, [unresolved] = {name = "ignored"}}, true)
    assert(events[3].event == "set_smart_tag_hot_join" and events[3].replies[uuid(replier)] == "ack")
    assert(next(events[3].replies, uuid(replier)) == nil)
    host:_add_reply_locally(42, replier, {name = "agree"})
    host:_remove_tag_locally(42, "expired")
    host:_remove_tag_locally(42, "expired")
    assert(#events == 5 and not host._all_tags[42])
    assert(events[4].event == "smart_tag_reply" and events[4].reply_name == "agree" and events[4].replier_unit_uuid == uuid(replier))
    assert(events[5].event == "remove_smart_tag" and events[5].reason == "expired")
    assert(events[4].target_unit_uuid == uuid(enemy) and events[5].tag_id == 42)
    host:_create_tag_locally(43, "spot", actor, nil, {4, 5, 6})
    host:_remove_tag_locally(43, "expired")
    assert(events[6].target_location[2] == 5 and events[7].target_location[3] == 6 and events[6].target_unit_uuid == nil)
end)

check("stack metadata lifetime and sparse capture", function()
    local buff_class = CLASS.PlayerUnitBuffExtension
    local self = {__class_name = "PlayerUnitBuffExtension"}
    buff_class.rpc_add_buff_with_stacks(self, 7, 1, 3, {7, 8}, 71, 0.25, 4, 5, 13)
    local events = rows.PlayerBuffExtension
    assert(#events == 1 and events[1].event == "add_buff_with_stacks")
    buff_class.rpc_buff_batched_proc_set_active_time(self, 7, 1, {8}, 46)
    buff_class.rpc_remove_buff_stacks(self, 7, 1, {7, 8})
    buff_class.rpc_buff_batched_proc_set_active_time(self, 7, 1, {8}, 47)
    buff_class.rpc_add_buff_with_stacks(self, 7, 1, 3, {}, 71)
    CLASS.PlayerHuskBuffExtension.rpc_add_buff({__class_name = "PlayerHuskBuffExtension"}, 7, 1)
    assert(#events == 4 and buff_original_calls == 3)
    assert(events[2].event == "buff_proc_set_active_time" and events[2].activation_frame == 46)
    assert(events[2].server_index == 8 and events[3].server_index == 7 and events[4].server_index == 8)
    for _, row in ipairs(events) do
        assert(row.buff_template_id == 3 and row.optional_parent_buff_id == 5 and row.optional_item_slot_id == 4)
        assert(row.buff_template_name == "fixture_buff" and row.parent_buff_template_name == "fixture_parent")
        assert(row.from_talent_id == 13 and row.from_specialization == 13 and row.optional_lerp_value == 0.25)
        assert(row.from_talent_name == "fixture_talent")
    end
end)

check("interaction unit identity and stop actor", function()
    local extension = {interaction_type = function() return "use" end}
    local system = setmetatable({_unit_to_extension_map = {[network_device] = extension, [level_device] = extension}}, {__index = CLASS.InteracteeSystem})
    system:rpc_interaction_started(7, 9, false, 1)
    system:rpc_interaction_started(7, 9, true, 2)
    local minigame = CLASS.MinigameSystem
    minigame.rpc_minigame_sync_completed({}, 7, 9, false)
    minigame.rpc_minigame_sync_completed({}, 7, 9, true)
    local events = rows.ServoSkullEvents
    assert(events[1].interactor_unit == uuid(actor) and events[2].interactor_unit == uuid(replier))
    assert(events[1].interactee_unit_position[1] == 9 and events[2].interactee_unit_position[1] == 19)
    system:rpc_interaction_stopped(7, 9, false, -1, 1)
    system:rpc_interaction_stopped(7, 9, false, 2, 1)
    local interactions = rows.InteracteeSystem
    assert(interactions[3].interactor_unit_uuid == nil and interactions[4].interactor_unit_uuid == uuid(replier))
end)

check("block flags and scanning snapshot", function()
    Block.player_blocked_attack(actor, enemy, {5, 6, 7}, false, {name = "sword"}, "melee", 3, false)
    local block = assert(rows.PlayerBlockedAttacks[1])
    assert(block.block_broken == false and block.is_perfect_block == false and block.block_cost == 3)
    assert(block.attack_type == "melee" and block.weapon_template_name == "sword" and block.hit_world_position[1] == 5)
    assert(block.player_unit_uuid == uuid(actor) and block.attacking_unit_uuid == uuid(enemy))
    CLASS.ScanningEventSystem.rpc_scanning_device_hot_join({}, 7, 9, false, true, false)
    local events = rows.ServoSkullEvents
    local snapshot = events[#events]
    assert(snapshot.event == "scanning_device_hot_join" and snapshot.past_spline_start_position == false)
    assert(snapshot.at_end_position == true and snapshot.reached_end_of_spline == false)
end)

check("swapped pickup and pre-unequip item", function()
    CLASS.PickupAnimationSystem.rpc_start_place_animation({}, 7, 9, true, 1, false, 10, true)
    local place = assert(rows.PickupAnimationSystem[1])
    assert(place.pickup_unit_uuid == uuid(level_device) and place.swapped_pickup_unit_uuid == uuid(swapped))
    assert(place.swapped_pickup_unit_position[1] == 10 and place.player_unit_uuid == uuid(actor))
    local slot = {item = {name = "test_sword"}}
    CLASS.PlayerHuskVisualLoadoutExtension.rpc_player_unequip_item_from_slot({_equipment = {slot_primary = slot}}, 7, 1, 1)
    assert(slot.item == nil and rows.PlayerHuskVisualLoadoutExtension[1].item_name == "test_sword")
end)

check("husk casts count observed commit phases only", function()
    local weapon = {template_name = "dauntless_prayer", current_action_name = "action_pray", start_t = 1}
    local combat = {template_name = "veteran_combat_ability", current_action_name = "action_aim"}
    local inventory = {wielded_slot = "slot_combat_ability"}
    local lunge = {is_lunging = true, lunge_template = "zealot_dash"}
    local combat_ability = {active = false}
    local components = {weapon_action = weapon, combat_ability_action = combat, inventory = inventory,
        lunge_character_state = lunge, combat_ability = combat_ability}
    local original_script_unit = ScriptUnit
    ScriptUnit = {extension = function()
        return {read_component = function(_, name) return components[name] end}
    end}
    local equipped = {
        combat_ability = {name = "dauntless_prayer"},
        grenade_ability = {name = "unmapped_blitz"},
    }
    local husk = {
        ability_enabled = function() return false end,
        equipped_abilities = function() return equipped end,
    }
    local coverage = rows.PlayerAbilityCoverage
    local coverage_offset = #coverage
    local events = rows.PlayerAbilities
    local offset = #events
    local function update()
        CLASS.PlayerHuskAbilityExtension.update(husk, actor, 0, 12)
    end
    update() -- Join during an active cast.
    update()
    weapon.current_action_name = "action_wield"
    update()
    assert(#events == offset)
    weapon.current_action_name, weapon.start_t = "action_pray", 2
    update()
    update()
    weapon.start_t = 3 -- Same phase in a later cast.
    update()
    equipped.combat_ability = {name = "dauntless_whip"}
    weapon.template_name, weapon.current_action_name, weapon.start_t = "dauntless_whip", "action_whip_left", 4
    update()
    weapon.current_action_name, weapon.start_t = "action_whip_right", 5
    update()
    combat.current_action_name = "action_veteran_combat_ability"
    update()
    update()
    local direct_casts = {
        {"psyker_discharge_shout_improved", "psyker_shout", "action_shout"},
        {"adamant_stance", "adamant_stance", "action_stance_change"},
        {"psyker_overcharge_stance", "psyker_overcharge_stance", "action_stance_change"},
        {"veteran_combat_ability_stealth", "veteran_stealth_combat_ability", "action_veteran_combat_ability"},
        {"zealot_invisibility", "zealot_invisibility", "action_stance_change"},
        {"ogryn_ranged_stance", "ogryn_gunlugger_stance", "action_stance_change"},
        {"ogryn_taunt_shout", "ogryn_taunt_shout", "action_shout"},
        {"broker_ability_focus", "broker_focus", "action_stance_change"},
        {"broker_ability_punk_rage", "broker_punk_rage", "action_stance_change"},
    }
    for i, cast in ipairs(direct_casts) do
        equipped.combat_ability = {name = cast[1], ability_template = cast[2]}
        combat.template_name, combat.current_action_name = cast[2], "action_aim"
        update()
        assert(#events == offset + 4 + i)
        combat.current_action_name = cast[3]
        update()
        update()
        assert(#events == offset + 5 + i and events[#events].ability_name == cast[2])
    end
    equipped.combat_ability = {name = "psyker_force_field_dome"}
    weapon.template_name, weapon.start_t = "psyker_force_field_dome", 6
    for _, action in ipairs({"action_wield", "action_aim_force_field", "action_cancel"}) do
        weapon.current_action_name = action
        update()
    end
    assert(#events == offset + 5 + #direct_casts)
    weapon.current_action_name, weapon.start_t = "action_place_force_field", 7
    update()
    update()
    assert(#events == offset + 6 + #direct_casts)
    local dome = events[#events]
    equipped.combat_ability = {name = "cryptic_chordclaw", ability_template = "cryptic_chordclaw"}
    combat.template_name, combat.current_action_name = "cryptic_chordclaw", "action_activate"
    weapon.template_name, weapon.current_action_name, weapon.start_t = "cryptic_transonic_claw", "action_instant_use", 8
    update()
    assert(#events == offset + 6 + #direct_casts)
    for i, action in ipairs({"action_lunge_aim_transition_from_instant", "action_lunge_aim_transition_from_charge"}) do
        weapon.current_action_name, weapon.start_t = action, 8 + i
        update()
        update()
        assert(#events == offset + 6 + #direct_casts + i)
        assert(events[#events].ability_name == "cryptic_transonic_claw" and events[#events].action_name == action)
    end
    equipped.grenade_ability = {name = "dauntless_prayer"}
    inventory.wielded_slot = "slot_grenade_ability"
    weapon.template_name, weapon.current_action_name, weapon.start_t = "dauntless_prayer", "action_pray", 11
    update()
    assert(events[#events].ability_type == "grenade_ability" and events[#events].event_kind == "cast")
    equipped.grenade_ability = {name = "veteran_frag_grenade"}
    weapon.template_name, weapon.current_action_name, weapon.start_t = "frag_grenade", "action_underhand_throw_grenade", 12
    update()
    update()
    assert(#events == offset + 10 + #direct_casts and events[#events].event_kind == "release")
    local before_lunges = #events
    lunge.is_lunging = false
    update()
    lunge.is_lunging = true
    update() -- Chordclaw is equipped, not Fury.
    assert(#events == before_lunges)
    local lunges = {
        {"zealot_dash", "zealot_dash", "zealot_dash"},
        {"ogryn_charge_increased_distance", "ogryn_charge", "ogryn_charge_increased_distance"},
        {"adamant_charge", "adamant_charge", "adamant_charge"},
    }
    for i, cast in ipairs(lunges) do
        equipped.combat_ability = {name = cast[1], ability_template = cast[2]}
        combat.template_name, combat.current_action_name = cast[2], "action_state_change"
        lunge.is_lunging = false
        update()
        assert(#events == before_lunges + i - 1)
        lunge.is_lunging, lunge.lunge_template = true, cast[3]
        update()
        update()
        assert(#events == before_lunges + i and events[#events].ability_name == cast[1]
            and events[#events].capture_source == "husk_lunge_state" and not events[#events].charge_delta)
    end
    local before_stance = #events
    equipped.combat_ability = {name = "cryptic_precision_stance", ability_template = "cryptic_precision_stance"}
    combat.template_name, combat.current_action_name = "cryptic_precision_stance", "none"
    combat_ability.active = true
    update() -- Already active when first seen with this loadout.
    assert(#events == before_stance)
    combat_ability.active = false
    combat.current_action_name = "action_stance_change"
    update() -- A toggle action by itself does not establish activation.
    assert(#events == before_stance)
    combat.current_action_name = "none"
    for i = 1, 2 do
        combat_ability.active = true
        update()
        update()
        assert(#events == before_stance + i and events[#events].capture_source == "husk_ability_active"
            and events[#events].ability_name == "cryptic_precision_stance"
            and events[#events].action_name == "stance_activated")
        combat_ability.active = false
        update()
        assert(#events == before_stance + i)
    end
    local before_discharge = #events
    NetworkLookup.player_character_sounds = setmetatable({"wwise/events/player/play_player_ability_discharge"}, {
        __index = function(_, id) error("unknown sound: " .. tostring(id)) end,
    })
    local sound = CLASS.PlayerUnitFxExtension.rpc_play_player_sound
    local errors_before = #mod.errors
    sound({}, 7, actor.id, 100)
    sound({}, 7, actor.id, 1) -- Wrong equipped ability.
    assert(#events == before_discharge and #mod.errors == errors_before)
    local discharge_variants = {"cryptic_discharge_base", "cryptic_discharge"}
    for i, name in ipairs(discharge_variants) do
        equipped.combat_ability = {name = name, ability_template = name}
        combat.template_name, combat.current_action_name = name, "action_activate"
        update()
        assert(#events == before_discharge + i - 1) -- No second detector on the action path.
        combat.current_action_name = "none"
        update()
        sound({}, 7, actor.id, 1)
        assert(#events == before_discharge + i and events[#events].ability_name == name
            and events[#events].capture_source == "husk_discharge_sound" and not events[#events].charge_delta)
    end
    local before_burst = #events
    equipped.grenade_ability = {name = "psyker_smite"}
    inventory.wielded_slot = "slot_grenade_ability"
    weapon.template_name, weapon.current_action_name, weapon.start_t = "psyker_smite", "action_charge_target", 20
    update()
    weapon.current_action_name, weapon.start_t = "action_charge_target_lock_on", 21
    update()
    assert(#events == before_burst) -- Charging and locking on are not uses.
    weapon.current_action_name, weapon.start_t = "action_use_power", 22
    weapon.previous_action_name = "action_charge_target_lock_on"
    update()
    update()
    assert(#events == before_burst + 1 and events[#events].ability_name == "psyker_smite"
        and events[#events].previous_action_name == "action_charge_target_lock_on")
    ScriptUnit = original_script_unit
    assert(dome.ability_name == "psyker_force_field_dome" and dome.action_start_time == 7
        and dome.event_kind == "deployment_attempt" and not dome.charge_delta)
    assert(events[offset + 1].ability_name == "dauntless_prayer" and events[offset + 1].action_start_time == 2)
    assert(events[offset + 2].action_start_time == 3)
    assert(events[offset + 3].action_name == "action_whip_left" and events[offset + 4].action_name == "action_whip_right")
    local shout = events[offset + 5]
    assert(shout.capture_source == "husk_combat_action" and shout.player_unit_uuid == uuid(actor))
    assert(shout.event_kind == "cast" and not shout.charge_delta)
    assert(#coverage == coverage_offset + 9 + #direct_casts + #lunges + #discharge_variants)
    local by_name = {}
    for i = coverage_offset + 1, #coverage do
        local row = coverage[i]
        by_name[row.equipped_ability] = row
        assert(row.player_unit_uuid == uuid(actor))
    end
    assert(by_name.dauntless_prayer.detector_supported
        and by_name.dauntless_prayer.detector_template == "dauntless_prayer")
    assert(by_name.dauntless_prayer.ability_type == "grenade_ability")
    assert(by_name.veteran_frag_grenade.detector_template == "frag_grenade")
    for _, name in ipairs(discharge_variants) do
        assert(by_name[name].detector_supported and by_name[name].detector_template == name
            and by_name[name].capture_source == "husk_discharge_sound")
    end
    assert(by_name.cryptic_precision_stance.detector_supported
        and by_name.cryptic_precision_stance.capture_source == "husk_ability_active")
    for _, cast in ipairs(lunges) do
        assert(by_name[cast[1]].detector_supported and by_name[cast[1]].detector_template == cast[1])
    end
    assert(by_name.unmapped_blitz.detector_supported == false)
    assert(by_name.dauntless_whip.capture_source == "husk_weapon_action")
    assert(by_name.psyker_force_field_dome.detector_supported
        and by_name.psyker_force_field_dome.capture_source == "husk_weapon_action")
    assert(by_name.cryptic_chordclaw.detector_supported
        and by_name.cryptic_chordclaw.detector_template == "cryptic_transonic_claw")
    for _, cast in ipairs(direct_casts) do
        local row = by_name[cast[1]]
        assert(row.detector_supported and row.detector_template == cast[2]
            and row.capture_source == "husk_combat_action")
    end
end)

check("deployment evidence matches one live attempt from its owner", function()
    local owner = unit(31, false, 1)
    local now = 12
    local original_script_unit, original_session = ScriptUnit, GameSession
    local original_time, original_player, original_hash = Managers.time.time, Managers.player.player, Application.make_hash
    local original_game_session, original_game_id = Managers.state.game_session, unit_spawner.game_object_id
    local original_sync_complete = unit_spawner.is_hot_join_sync_complete
    local original_player_spawn = Managers.state.player_unit_spawn
    local sync_complete = false
    local fields = {}
    local weapon = {template_name = "psyker_force_field_dome", current_action_name = "action_place_force_field", start_t = 1}
    local inventory = {wielded_slot = "slot_combat_ability"}
    local components = {weapon_action = weapon, combat_ability_action = {}, inventory = inventory}
    ScriptUnit = {extension = function()
        return {read_component = function(_, name) return components[name] end}
    end}
    Managers.time.time = function() return now end
    Managers.player.player = function(_, peer, id)
        if peer == "ally" and id == 1 then return {player_unit = owner} end
    end
    Managers.state.game_session = {game_session = function() return true end}
    unit_spawner.game_object_id = function(_, value) return value.id end
    unit_spawner.is_hot_join_sync_complete = function() return sync_complete end
    Application.make_hash = function() return "context" end
    GameSession = {
        game_object_field = function(_, id, key) return fields[id][key] end,
        has_game_object_field = function(_, id, key) return fields[id][key] ~= nil end,
        game_object_exists = function(_, id) return fields[id] ~= nil end,
    }
    NetworkLookup.force_field_unit_names = {
        "content/characters/player/human/attachments_combat/psyker_shield/shield_sphere_functional",
        "content/characters/player/human/attachments_combat/psyker_shield/shield_wall_functional",
        "expedition_shield",
    }
    NetworkLookup.action_handler_component_names = {"weapon_action"}
    local events, count = rows.PlayerAbilities, #rows.PlayerAbilities
    local equipped = {}
    local husk = {ability_enabled = function() return false end, equipped_abilities = function() return equipped end}
    local function update() CLASS.PlayerHuskAbilityExtension.update(husk, owner, 0, now) end
    local function attempt(template, action, start)
        weapon.template_name, weapon.current_action_name, weapon.start_t = template, action, start
        update()
        count = count + 1
        assert(#events == count and events[count].event_kind == "deployment_attempt")
    end
    local function spawn(id, template_id, name_id, owner_id, remaining)
        local object = unit(id, false, 1)
        fields[id] = {unit_template = template_id, unit_name_id = name_id, owner_unit_id = owner_id,
            remaining_duration = remaining, max_duration = 5}
        CLASS.UnitSpawnerManager._add_network_unit({
            _unit_template_network_lookup = {"psyker_force_field", "broker_stimm_field_crate_deployable", "cryptic_personal_force_field"},
        }, object, id, true)
        return object
    end
    local function confirmed(template, source, ability_type)
        count = count + 1
        local row = events[count]
        assert(#events == count and row.event_kind == "deployment_confirmed" and row.ability_name == template
            and row.capture_source == source and row.player_unit_uuid == uuid(owner)
            and row.ability_type == ability_type and row.charge_delta == nil)
    end
    update() -- Already-active placement on join is not a new attempt.
    spawn(32, 1, 1, owner.id)
    assert(#events == count)
    attempt("psyker_force_field_dome", "action_instant_place_force_field", now - 0.1)
    spawn(43, 1, 1, owner.id) -- A matching action cannot override the join gate.
    sync_complete = true
    spawn(33, 1, 3, owner.id)
    spawn(34, 1, 1, replier.id)
    assert(#events == count)
    spawn(35, 1, 1, owner.id)
    assert(#events == count) -- Wait for the snapshot even in action-first order.
    now = now + 0.3
    update()
    confirmed("psyker_force_field_dome", "husk_deployable_spawn", "combat_ability")
    spawn(36, 1, 1, owner.id)
    now = now + 0.3
    update()
    assert(#events == count) -- An attempt can confirm only one spawn.

    attempt("psyker_force_field", "action_instant_place_force_field", now - 0.1)
    now = now + 0.1
    spawn(37, 1, 2, owner.id) -- The older attempt is still within matching range.
    local wall_start, wall_spawn_time = now - 0.02, now
    now = now + 0.02
    attempt("psyker_force_field", "action_instant_place_force_field", wall_start)
    now = now + 0.3
    update()
    confirmed("psyker_force_field", "husk_deployable_spawn", "combat_ability")
    assert(events[count].action_start_time == wall_start and events[count].time == wall_spawn_time)

    attempt("psyker_force_field", "action_place_force_field", now - 0.05)
    now = now + 2
    spawn(47, 1, 2, owner.id)
    now = now + 0.3
    update()
    assert(#events == count) -- A stale attempt cannot confirm a later spawn.
    attempt("broker_stimm_field", "action_release", 4)
    spawn(38, 2, nil, owner.id)
    confirmed("broker_stimm_field", "husk_deployable_spawn", "combat_ability")

    local deployable = unit(39, false, 1)
    fields[39] = {unit_name_id = 1}
    local prepared = {unit = deployable, peer_id = "ally", local_player_id = 1,
        action_component_name = "weapon_action", action_context_id = 90}
    local predicted = {_prepared_units = {context = {prepared}}}
    local function consume()
        CLASS.PredictedUnitSpawnerSystem.rpc_predicted_unit_consumed(predicted, 7, "ally", 1, 1, 90)
    end
    consume() -- Only a replay, with no matching action.
    inventory.wielded_slot = "slot_grenade_ability"
    attempt("dauntless_banner", "action_place", 5)
    consume() -- Old unit cannot confirm the new attempt.
    assert(#events == count)
    prepared.unit = unit(40, false, 1)
    fields[40] = {unit_name_id = 1}
    consume()
    confirmed("dauntless_banner", "husk_predicted_consumption", "grenade_ability")
    consume()
    assert(#events == count)
    attempt("dauntless_area_buff_drone", "action_place", 6)
    prepared.unit = unit(41, false, 1)
    fields[41] = {unit_name_id = 2}
    consume()
    confirmed("dauntless_area_buff_drone", "husk_predicted_consumption", "grenade_ability")

    inventory.wielded_slot = "slot_combat_ability"
    attempt("adamant_area_buff_drone", "action_instant_release_drone", 7)
    local projectile = unit(42, false, 1)
    fields[42] = {owner_unit_id = owner.id}
    local extension = {_projectile_template = {name = "area_buff_drone"}, _game_session = true, _game_object_id = 42}
    local switch = CLASS.ProjectileHuskLocomotionExtension._switch_locomotion_state
    switch(extension, "sleep", projectile)
    assert(#events == count)
    switch(extension, "true_flight", projectile)
    confirmed("adamant_area_buff_drone", "husk_projectile_launch", "combat_ability")
    switch(extension, "deployed", projectile)
    assert(#events == count)

    local function action(template, name, start)
        weapon.template_name, weapon.current_action_name, weapon.start_t = template, name, start
        update()
    end
    local function expect_release(name, source)
        count = count + 1
        local row = events[count]
        assert(#events == count and row.event_kind == "release" and row.ability_name == name
            and row.capture_source == source and row.ability_type == "grenade_ability")
    end
    action("ordinary_weapon", "grenade_ability_zealot_throwing_knives", 8)
    assert(#events == count) -- Wrong loadout, even with a matching action.
    for i, shortcut in ipairs({
        {"zealot_throwing_knives", "grenade_ability_zealot_throwing_knives"},
        {"broker_flash_grenade", "grenade_ability_quick_flash_grenade"},
        {"broker_flash_grenade_improved", "grenade_ability_quick_flash_grenade"},
    }) do
        equipped.grenade_ability = {name = shortcut[1]}
        inventory.wielded_slot = "slot_primary"
        action("ordinary_weapon", shortcut[2], 8 + i)
        update()
        expect_release(shortcut[1], "husk_weapon_shortcut")
    end
    inventory.wielded_slot = "slot_grenade_ability"
    equipped.grenade_ability = {name = "broker_missile_launcher"}
    action("missile_launcher", "action_shoot_hip_blast", 12)
    assert(#events == count)
    action("missile_launcher", "action_shoot_hip", 13)
    expect_release("missile_launcher", "husk_weapon_action")
    equipped.grenade_ability = {name = "psyker_throwing_knives"}
    for i, name in ipairs({"action_rapid_right", "action_rapid_left", "action_rapid_zoomed"}) do
        action("psyker_throwing_knives", name, 13 + i)
        expect_release("psyker_throwing_knives", "husk_weapon_action")
    end

    NetworkLookup.assist_type_lookup = {"syringe_dauntless", "other"}
    equipped.grenade_ability = {name = "dauntless_syringe"}
    weapon.previous_action_name = "action_lunge_start"
    action("dauntless_syringe", "action_use_syringe", 17)
    count = count + 1
    assert(#events == count and events[count].event_kind == "injection_attempt")
    weapon.previous_action_name = "action_use_syringe"
    action("dauntless_syringe", "none", 18) -- Confirmation arrives after the injection action.
    local assist = CLASS.PlayerManager.rpc_player_assisted_team
    assist(Managers.player, 7, "ally", 1, "recipient", 1, 2)
    assert(#events == count)
    assist(Managers.player, 7, "ally", 1, "recipient", 1, 1)
    count = count + 1
    assert(#events == count and events[count].event_kind == "injection_confirmed"
        and events[count].ability_type == "grenade_ability"
        and events[count].previous_action_name == "action_lunge_start")
    assist(Managers.player, 7, "ally", 1, "another_recipient", 1, 1)
    assert(#events == count)

    equipped.grenade_ability = {name = "cryptic_force_field"}
    update()
    spawn(44, 3, nil, owner.id, 2)
    assert(#events == count)
    spawn(45, 3, nil, owner.id, 4.9)
    confirmed("cryptic_force_field", "husk_personal_shield_spawn", "grenade_ability")

    equipped.grenade_ability = {name = "cryptic_servo_skull_order"}
    update()
    local skull = unit(46, false, 1)
    local skull_settings = require("scripts/settings/companion/companion_servo_skull_settings")
    local skull_states, flame_types = skull_settings.STATES, skull_settings.FLAMETHROWER_TYPES
    fields[46] = {state = skull_states.flamethrower}
    local skull_extension = {_owner_unit = owner, _game_session = true, _game_object_id = 46}
    local observe_skull = CLASS.FlyingCompanionHuskMovementExtension.post_update
    observe_skull(skull_extension, skull) -- Already-active snapshot is a baseline.
    fields[46].state = skull_states.following
    observe_skull(skull_extension, skull)
    assert(#events == count)
    for _, mode in ipairs({"cone", "circle"}) do
        fields[46].flamethrower_type = flame_types[mode]
        observe_skull(skull_extension, skull) -- Selecting a mode does not dispatch an order.
        assert(#events == count)
        fields[46].state = skull_states.flamethrower
        observe_skull(skull_extension, skull)
        fields[46].state = skull_states.flamethrower_shooting
        observe_skull(skull_extension, skull)
        count = count + 1
        assert(#events == count and events[count].action_name == "flamethrower"
            and events[count].skull_order_mode == mode)
        fields[46].state = skull_states.following
        observe_skull(skull_extension, skull)
    end
    fields[46].state = skull_states.following
    observe_skull(skull_extension, skull)
    fields[46].state = skull_states.inject_ally
    observe_skull(skull_extension, skull)
    count = count + 1
    assert(#events == count and events[count].action_name == "inject_ally")

    equipped.grenade_ability = {name = "cryptic_servo_skull_order_base"}
    update()
    Managers.state.player_unit_spawn = {owner = function(_, value)
        if value == skull then return {player_unit = owner} end
    end}
    NetworkLookup.effect_templates = setmetatable({"companion_servo_skull_empowered_effect"}, {
        __index = function(_, id) error("unknown effect template: " .. tostring(id)) end,
    })
    local fx = CLASS.FxSystem
    local errors_before = #mod.errors
    fx.rpc_start_template_effect({}, 7, 1, 100, skull.id)
    assert(#events == count and #mod.errors == errors_before)
    sync_complete = false
    fx.rpc_start_template_effect({}, 7, 1, 1, skull.id)
    sync_complete = true
    fx.rpc_start_template_effect({}, 7, 1, 1, skull.id)
    assert(#events == count)
    fx.rpc_stop_template_effect({}, 7, 1, false)
    fx.rpc_start_template_effect({}, 7, 1, 1, skull.id)
    fx.rpc_start_template_effect({}, 7, 1, 1, skull.id)
    count = count + 1
    assert(#events == count and events[count].ability_name == "cryptic_servo_skull_order_base"
        and events[count].capture_source == "husk_servo_skull_empowered")

    ScriptUnit, GameSession = original_script_unit, original_session
    Managers.time.time, Managers.player.player, Application.make_hash = original_time, original_player, original_hash
    Managers.state.game_session, unit_spawner.game_object_id = original_game_session, original_game_id
    unit_spawner.is_hot_join_sync_complete = original_sync_complete
    Managers.state.player_unit_spawn = original_player_spawn
end)

check("timed mood host and receiver", function()
    local class = CLASS.PlayerUnitMoodExtension
    local host = setmetatable({_unit = actor, _is_server = true}, {__index = class})
    local receiver = setmetatable({_unit = actor, _is_server = false}, {__index = class})
    host:add_timed_mood(8, "suppression_high")
    -- Both a live notification and hot-join sync use this same RPC.
    receiver:rpc_trigger_timed_mood(7, 1, "suppression_low")
    receiver:rpc_trigger_timed_mood(7, 1, "suppression_high")
    local events = rows.PlayerUnitMoodExtension
    assert(mood_original_calls == 3 and #events == 3)
    assert(events[1].time == 8 and events[1].mood_type == "suppression_high" and events[1].player_unit_uuid == uuid(actor))
    assert(events[1].suppression_source == "authority")
    assert(events[2].time == 12 and events[2].mood_type == "suppression_low" and events[2].suppression_source == "network")
    assert(events[3].mood_type == "suppression_high" and events[3].suppression_source == "network")
end)

check("recycled handles do not overwrite captured unit metadata", function()
    GameSession = {
        game_object_field = function() return 1 end,
        has_game_object_field = function(_, _, field) return field == "breed_id" end,
    }
    ScriptUnit = {has_extension = noop}
    Managers.state.game_session = {game_session = noop}
    NetworkLookup.breed_names = {"first_breed"}
    local spawner = {_unit_template_network_lookup = {"minion"}}
    local class = CLASS.UnitSpawnerManager
    local function hit()
        CLASS.AttackReportManager.add_attack_result({}, {name = "fixture"}, enemy, actor, nil, nil, false, 1)
        return rows.AttackReportManager[#rows.AttackReportManager].attacked_unit_uuid
    end
    class._add_network_unit(spawner, enemy, enemy.id, true)
    local original = hit()
    assert(rows.UnitSpawnerManager[original].unit_name == "first_breed")
    class._remove_network_unit(spawner, enemy)
    local game_object_id = enemy.id
    enemy.id = nil
    assert(not uuid(enemy))
    enemy.id = game_object_id
    NetworkLookup.breed_names[1] = "second_breed"
    class._add_network_unit(spawner, enemy, enemy.id, true)
    local respawn = hit()
    assert(respawn ~= original and rows.UnitSpawnerManager[respawn].unit_name == "second_breed")

    PDI.utilities.reset_unit_ids()
    NetworkLookup.breed_names[1] = "third_breed"
    class._add_network_unit(spawner, enemy, enemy.id, true)
    local rejoin = hit()
    assert(rejoin ~= original and rejoin ~= respawn)
    assert(rows.UnitSpawnerManager[rejoin].unit_name == "third_breed")
    assert(rows.UnitSpawnerManager[original].unit_name == "first_breed")
end)

check("player spawn keeps basic metadata when player lookup is not ready", function()
    GameSession.game_object_field = function(_, _, field)
        if field == "health" then return 100 end
        return 1
    end
    GameSession.has_game_object_field = function(_, _, field) return field == "health" end
    CLASS.UnitSpawnerManager._add_network_unit({_unit_template_network_lookup = {"player_character"}}, actor, actor.id, true)
    local key = uuid(actor)
    assert(rows.UnitSpawnerManager[key].max_health == 100)
    assert(rows.UnitSpawnerManager[key].unit_template_name == "player_character" and not rows.PlayerProfiles[key])
end)

check("authority capture follows the live host and never echoes a client receive", function()
    local game_session = {
        is_server = function(self) return self.server end,
        is_host = function(self) return self.host end,
    }
    Managers.state.game_session = game_session
    local authority = PDI.datasource_manager.authority_capture
    local function segment()
        local session = {}
        PDI.data.session_data = session
        PDI.datasource_manager.add_datasources(session)
        mod:enable_all_hooks()
        authority.start(session)
        return session.datasources
    end
    local function interaction(class, device, is_level)
        return setmetatable({_unit = device, _is_level_unit = is_level, _is_server = true,
            interaction_type = function() return "use" end}, {__index = class})
    end
    local target = interaction(CLASS.InteracteeExtension, level_device, true)
    local player = interaction(CLASS.PlayerInteracteeExtension, replier)
    local receiver = setmetatable({_unit_to_extension_map = {[level_device] = target}}, {__index = CLASS.InteracteeSystem})
    local buffs = setmetatable({_unit = actor, _is_server = true, __class_name = "PlayerUnitBuffExtension"},
        {__index = CLASS.PlayerUnitBuffExtension})
    local buff = {
        template_name = function() return "fixture_buff" end,
        instance_id = function() return 7 end,
        stack_count = function() return 2 end,
        item_slot_name = function() return "slot_primary" end,
        additional_arguments = function() return {from_talent = "original_talent"} end,
    }

    -- Unknown or stale server flag without a live host is insufficient.
    game_session.server = true
    local client = segment()
    target:stopped("success", actor)
    buffs:_on_add_buff(buff)
    assert(target.outcome == "success" and #client.InteracteeSystem == 0 and #client.AuthorityPlayerBuffEvents == 0)
    assert(not mod.hook_counts[CLASS.InteracteeExtension] and not mod.hook_counts[CLASS.PlayerUnitBuffExtension]._on_add_buff)

    game_session.host = true
    local host_rows = segment()
    target:started(actor)
    target.interaction_type = function() return "none" end
    local first, outcome = target:stopped("success", actor)
    player:stopped("cancelled", nil)
    assert(first == nil and outcome == "success" and target.actor == actor)
    local events = host_rows.InteracteeSystem
    assert(#events == 3 and events[1].event == "interaction_started" and events[2].result == "success")
    assert(events[2].interaction_type == "use", "the target context can change before stop")
    assert(events[2].is_level_unit == true and events[2].interactee_unit_uuid == uuid(level_device))
    assert(events[2].interactor_unit_uuid == uuid(actor) and events[2].capture_scope == "authority")
    assert(events[3].is_level_unit == false and events[3].interactee_unit_uuid == uuid(replier)
        and events[3].result == "cancelled" and not events[3].interactor_unit_uuid)

    buffs:_on_add_buff(buff)
    buffs:_on_add_buff_stack(buff, 1, {item_slot_name = "slot_secondary"}, {from_talent = "new_talent"})
    buffs:_on_remove_buff(buff)
    local mutations = host_rows.AuthorityPlayerBuffEvents
    assert(#host_rows.PlayerBuffExtension == 0 and #mutations == 3)
    assert(mutations[1].unit_uuid == uuid(actor) and mutations[1].template_name == "fixture_buff"
        and mutations[1].instance_id == 7 and mutations[1].talent_name == "original_talent")
    assert(mutations[2].event == "add_buff_stack" and mutations[2].previous_stack_count == 1
        and mutations[2].stack_count == 2 and mutations[2].slot_name == "slot_secondary"
        and mutations[2].talent_name == "new_talent")
    assert(mutations[3].event == "remove_buff")

    target._is_server = false
    target:stopped("success", actor)
    target._is_server = true
    game_session.host = false
    target:stopped("success", actor)
    game_session.host = true
    Managers.state.game_session = setmetatable({host = true, server = true}, {__index = game_session})
    buffs:_on_add_buff(buff)
    assert(#events == 3 and #mutations == 3, "stale scope must not capture")
    Managers.state.game_session = game_session
    authority.stop()
    target:stopped("success", actor)
    assert(#events == 3, "a finished recording must not capture")

    game_session.host, game_session.server = false, false
    target._is_server = false
    client = segment()
    receiver:rpc_interaction_stopped(7, level_device.id, true, actor.id, 1)
    buffs:rpc_add_buff(7, actor.id, 3, 10, nil, nil, nil, nil, 1)
    assert(#client.InteracteeSystem == 1 and not client.InteracteeSystem[1].capture_scope
        and client.InteracteeSystem[1].interactor_unit_uuid == uuid(actor))
    assert(#client.PlayerBuffExtension == 1 and #client.AuthorityPlayerBuffEvents == 0)
    assert(client.PlayerBuffExtension[1].buff_template_name == "fixture_buff"
        and not client.PlayerBuffExtension[1].parent_buff_template_name
        and client.PlayerBuffExtension[1].from_talent_id == 1 and not client.PlayerBuffExtension[1].from_talent_name)

    game_session.host, game_session.server = true, true
    target._is_server = true
    local next_host = segment()
    target:stopped("success", actor)
    assert(#next_host.InteracteeSystem == 1 and #events == 3 and #client.InteracteeSystem == 1,
        "resumed host hooks must write once to the new recording")
    authority.stop()
end)
check("native damage is correlated to one report on the current host", function()
    local Attack, Damage, Grudges = {}, {}, {}
    local profile = {name = "default"}
    local host = {is_host = function() return true end, is_server = function() return true end}
    local report_class = CLASS.AttackReportManager
    local server_report = setmetatable({_is_server = true}, {__index = report_class})
    local client_report = setmetatable({_is_server = false}, {__index = report_class})
    local function mutation(_, hp) return hp end
    local function damage_taken() return 120 end
    local health_class = CLASS.HealthExtension
    health_class.__index = health_class
    health_class.add_damage = assert(loadstring("return function(_, hp) return hp end",
        "@scripts/extension_systems/health/health_extension.lua"))()
    local player_class = CLASS.PlayerUnitHealthExtension
    player_class.__index = player_class
    player_class.add_damage = assert(loadstring("return function(_, hp) return hp end",
        "@scripts/extension_systems/health/player_unit_health_extension.lua"))()
    local health = setmetatable({damage_taken = damage_taken}, health_class)
    local player_breed, character_state
    local data = {
        has_component = function(_, name) return name == "character_state" and character_state ~= nil end,
        read_component = function() return character_state end,
    }
    ScriptUnit = {has_extension = function(target, system)
        if target == enemy then
            if system == "health_system" then return health end
            if player_breed and system == "unit_data_system" then return data end
        end
    end}
    local function report(manager, owner, attack_type)
        manager:add_attack_result(profile, enemy, owner, nil, nil, false, 50, "died", attack_type)
    end
    local executes, applications = 0, 0
    function Attack.execute(target, attack_profile, action, ...)
        assert(target == enemy and attack_profile == profile)
        executes = executes + 1
        if action == "early" then return end
        if action then action(...) end
        return false, nil, "tail", nil
    end
    local function deal_damage(target, _, _, owner, result, attack_type, attack_profile, hp)
        assert(target == enemy and owner == actor and result == "damaged" and attack_type == "buff" and attack_profile == profile)
        applications = applications + 1
        if hp == "throw" then error(original_failure, 0) end
        return health:add_damage(hp), nil
    end
    local function apply(hp)
        return Damage.deal_damage(enemy, player_breed, actor, actor, "damaged", "buff", profile, hp)
    end
    function Grudges.deal_direct_minion_damage(hp, proc)
        apply(hp)
        if proc then proc() end
    end
    function report_class:rpc_add_attack_result()
        report(self, actor, "buff")
    end
    package.loaded["scripts/utilities/attack/attack"] = Attack
    package.loaded["scripts/utilities/attack/damage"] = Damage
    package.loaded["scripts/settings/boss/grudge_marks/grudge_marks_utils"] = Grudges
    Managers.state.game_session, Managers.state.attack_report = host, server_report
    local session = {}
    PDI.data.session_data = session
    PDI.datasource_manager.add_datasources(session)
    local authority = PDI.datasource_manager.authority_capture
    local attacks = session.datasources.AttackReportManager
    authority.start(session)
    assert(not mod.hook_counts[Attack] and not mod.hook_counts[Damage], "the native pair is installed together")
    Damage.deal_damage = deal_damage
    authority.start(session)
    assert(mod.hook_counts[Attack].execute == 1 and mod.hook_counts[Damage].deal_damage == 1)

    local function hit(hp)
        local function verify_damage_return(...)
            assert(select("#", ...) == 2 and (...) == hp)
        end
        verify_damage_return(apply(hp))
        report(server_report, actor, "buff")
    end
    local function execute(action, ...)
        return Attack.execute(enemy, profile, action, ...)
    end
    local function verify_return(...)
        assert(select("#", ...) == 4 and (...) == false and select(2, ...) == nil and select(3, ...) == "tail")
    end
    local function last(hp, state, source)
        local row = attacks[#attacks]
        assert(row.actual_health_damage == hp and row.damage == 50 and row.attack_result == "died")
        assert(row.defender_state == state and row.defender_state_source == source)
    end
    verify_return(execute())
    assert(#attacks == 0)
    verify_return(execute(hit, 30))
    assert(#attacks == 1 and executes == 2 and applications == 1)
    last(30)
    assert(select("#", execute("early")) == 0 and #attacks == 1)
    health = setmetatable({damage_taken = damage_taken}, player_class)
    execute(hit, 0)
    last(0)
    health = {add_damage = mutation, damage_taken = damage_taken}
    execute(hit, 50)
    last(nil)
    health = setmetatable({damage_taken = damage_taken}, health_class)
    health.add_damage = mutation
    execute(hit, 50)
    last(nil)
    health.add_damage = nil
    execute(hit, math.huge)
    last(nil)
    execute(function()
        apply(12)
        execute(hit, 5)
        last(5)
        report(server_report, actor, "buff")
    end)
    last(12)
    execute(hit, 6)
    last(6)
    execute(hit, 7)
    last(7)
    Grudges.deal_direct_minion_damage(20)
    report(server_report, actor, "buff")
    last(nil)
    execute(function()
        Grudges.deal_direct_minion_damage(20, function() execute(hit, 4) end)
        last(4)
        report(server_report, actor, "buff")
    end)
    last(nil)
    execute(function()
        hit(8)
        Grudges.deal_direct_minion_damage(20)
    end)
    last(8)
    execute(apply, 17)
    execute(function() report(server_report, actor, "buff") end)
    last(nil)
    execute(function()
        apply(nil)
        hit(23)
    end)
    last(nil)
    execute(function()
        hit(3)
        report(server_report, actor, "buff")
    end)
    last(nil)
    execute(function()
        apply(2)
        report(server_report, actor, "melee")
    end)
    last(nil)
    execute(function()
        apply(4)
        client_report:rpc_add_attack_result()
    end)
    last(nil)
    execute(function()
        hit(5)
        Managers.state.game_session = {is_host = host.is_host, is_server = host.is_server}
    end)
    last(nil)
    Managers.state.game_session = host
    local ok, err = pcall(execute, function()
        hit(8)
        error(original_failure, 0)
    end)
    assert(not ok and err == original_failure)
    last(nil)
    ok, err = pcall(execute, apply, "throw")
    assert(not ok and err == original_failure)
    execute(hit, 9)
    last(9)

    player_breed = {breed_type = "player"}
    character_state = {state_name = "walking"}
    health = setmetatable({damage_taken = damage_taken}, player_class)
    execute(function()
        apply(12)
        character_state.state_name = "knocked_down"
        report(server_report, actor, "buff")
    end)
    last(12, "walking", "before_damage")
    execute(hit, 7)
    last(7, "knocked_down", "before_damage")
    for _, state in ipairs({"jumping", "falling", "pounced", "stunned", "sprinting"}) do
        character_state.state_name = state
        execute(hit, 4)
        last(4, state, "before_damage")
    end
    execute(function()
        hit(8)
        report(server_report, actor, "buff")
    end)
    last(nil)
    health = {add_damage = mutation, damage_taken = damage_taken}
    execute(hit, 6)
    last(nil, "sprinting", "before_damage")

    Managers.state.attack_report = client_report
    for _, state in ipairs({"knocked_down", "walking"}) do
        character_state.state_name = state
        client_report:rpc_add_attack_result()
        last(nil, state, "observed")
    end
    character_state.state_name = "dummy"
    client_report:rpc_add_attack_result()
    last(nil)
    character_state = nil
    client_report:rpc_add_attack_result()
    last(nil)
    Managers.state.attack_report = server_report
    authority.start(session)
    assert(mod.hook_counts[Attack].execute == 1)
    Managers.state.game_session = {is_host = noop, is_server = noop}
    authority.start(session)
    execute(hit, 5)
    last(nil)
    authority.stop()
end)

check("client health diagnostic retains distinct pre-report samples", function()
    local husk = CLASS.HuskHealthExtension
    husk.__index = husk
    local native = {}
    function husk:init(_, _, _, game_session, go_id)
        self.game_session, self.game_object_id, self.damage = game_session, go_id, 0
    end
    function husk:max_health() return rawget(self, "health") or 100 end
    function husk:damage_taken() return self.damage end
    local class = CLASS.GameSessionManager
    local updates = 0
    function class:update()
        updates = updates + 1
        return "native"
    end
    local endpoint = setmetatable({is_server = function() return false end, game_session = function() return native end},
        {__index = class})
    local wounds = CLASS.WoundsExtension
    local wounds_calls = 0
    function wounds:rpc_minion_add_wounds(...)
        wounds_calls = wounds_calls + 1
        return "native wounds"
    end
    NetworkLookup.attack_results = {"damaged", "died"}
    local wound_receiver = setmetatable({_is_server = false, _unit = enemy, _game_object_id = enemy.id}, {__index = wounds})
    local receiver = setmetatable({_is_server = false}, {__index = CLASS.AttackReportManager})
    Managers.state.game_session = endpoint
    local session = {info = {session_id = "client"}}
    PDI.data.session_data = session
    PDI.datasource_manager.add_datasources(session)
    local diagnostic = PDI.datasource_manager.client_health_capture
    diagnostic.start(session)
    assert(not PDI.data.client_health_diagnostic)
    mod.settings.client_health_diagnostic = true
    diagnostic.start(session)
    local extension = setmetatable({}, husk)
    extension:init(nil, enemy, nil, native, enemy.id)
    ScriptUnit.has_extension = function(unit, system)
        if unit == enemy and system == "health_system" then return extension end
    end
    for _, damage in ipairs({0, 10, 20, 30, 70, 70}) do
        extension.damage = damage
        assert(endpoint:update() == "native")
        if damage == 10 then
            local position = {1, 2, 3}
            local function wound(id, fraction)
                return wound_receiver:rpc_minion_add_wounds(8, id, 11, position, 4, 1, fraction, 2, 3)
            end
            assert(wound(enemy.id + 1, 0.3) == "native wounds")
            wound_receiver._is_server = true
            wound(enemy.id, 0.3)
            wound_receiver._is_server = false
            assert(wound(enemy.id, 0.3) == "native wounds")
            receiver:add_attack_result({name = "probe"}, enemy, actor, nil, position, false, 10, "damaged", "ranged")
            position[1] = -1
            receiver:add_attack_result({name = "probe"}, enemy, replier, nil, nil, false, 10, "damaged", "ranged")
        end
    end
    extension.damage = 100
    receiver:add_attack_result({name = "probe"}, enemy, actor, nil, nil, false, 50, "died", "ranged")
    local raw = session.datasources.AttackReportManager[3]
    local dump = PDI.data.client_health_diagnostic
    local observation = dump.lethal_reports[1]
    assert(raw.damage == 50 and raw.attacked_unit_damage_taken == 100 and not raw.actual_health_damage)
    assert(observation.attacked_unit_uuid == raw.attacked_unit_uuid and observation.callback_damage_taken == 100)
    assert(#observation.history == 4 and observation.history[1].damage_taken == 10)
    assert(observation.history[4].damage_taken == 70 and observation.history[4].pass == 5)
    assert(observation.last_sampled_pass == 6 and observation.last_completed_pass == 6 and not observation.after_report)
    endpoint:update()
    assert(observation.after_report.pass == 7 and observation.after_report.damage_taken == 100)
    local timeline = dump.enemy_timelines[1]
    local events = timeline.events
    assert(#dump.enemy_timelines == 1 and timeline.tracked_from_spawn
        and not timeline.initial_history_truncated and timeline.attacked_unit_uuid == raw.attacked_unit_uuid)
    assert(#events == 9 and events[1].damage_taken == 0 and events[2].pass == 2)
    assert(events[3].kind == "attack" and events[3].last_completed_pass == 2 and events[3].attacking_unit_uuid == uuid(actor))
    assert(events[4].kind == "attack" and events[4].last_completed_pass == 2 and events[4].attacking_unit_uuid == uuid(replier))
    local wound = dump.wounds_reports[1]
    assert(dump.wounds_hook_installed and #dump.wounds_reports == 1 and wounds_calls == 3)
    assert(wound.attacked_unit_uuid == timeline.attacked_unit_uuid and wound.attack_result == "damaged"
        and wound.health_fraction_lost == 0.3 and wound.callback_max_health == 100
        and wound.last_completed_pass == events[3].last_completed_pass
        and wound.hit_world_position[1] == 1 and events[3].hit_world_position[1] == 1
        and not wound.attacking_unit_uuid)
    for _ = 1, dump.wounds_report_limit do
        wound_receiver:rpc_minion_add_wounds(8, enemy.id, 11, nil, 4, 1, 0, 2, nil)
    end
    assert(#dump.wounds_reports == dump.wounds_report_limit and dump.wounds_reports[2].health_fraction_lost == 0
        and dump.dropped_wounds_reports == 1)
    assert(events[8].attack_result == "died" and events[8].last_completed_pass == 6
        and events[9].kind == "sample" and events[9].pass == 7 and events[9].damage_taken == 100)
    for _ = 1, dump.timeline_event_limit do
        receiver:add_attack_result({name = "probe"}, enemy, actor, nil, nil, false, 0, "damaged", "ranged")
    end
    assert(#events == dump.timeline_event_limit and timeline.dropped_events == 9)
    diagnostic.stop()
    wound_receiver:rpc_minion_add_wounds(8, enemy.id, 11, nil, 4, 1, 0.3, 2, nil)
    assert(dump.dropped_wounds_reports == 1 and wounds_calls == dump.wounds_report_limit + 4)
    endpoint:update()
    receiver:add_attack_result({name = "probe"}, enemy, actor, nil, nil, false, 50, "died", "ranged")
    assert(updates == 8 and dump.completed_passes == 7 and #dump.lethal_reports == 1)
    assert(#events == dump.timeline_event_limit and timeline.dropped_events == 9)

    mod.settings.client_health_diagnostic = false
    setmetatable(husk, nil)
    local clock = 20
    Managers.time.time = function() return clock end
    local function start(id)
        local owner = {info = {session_id = id or "client"}}
        PDI.data.session_data = owner
        PDI.datasource_manager.add_datasources(owner)
        diagnostic.start(owner)
        return owner.datasources
    end
    local extensions = {[enemy] = extension}
    ScriptUnit.has_extension = function(unit, system)
        if system == "health_system" then return extensions[unit] end
    end
    local function attack(position, result, unit, damage)
        receiver:add_attack_result({name = "probe"}, unit or enemy, actor, nil, position, false, damage or 50,
            result or "died", "ranged")
        local attacks = PDI.data.session_data.datasources.AttackReportManager
        return attacks[#attacks]
    end
    local function wound(position, fraction, result, unit)
        unit = unit or enemy
        wound_receiver._unit, wound_receiver._game_object_id = unit, unit.id
        assert(wound_receiver:rpc_minion_add_wounds(8, unit.id, 11, position, 4, result or 2, fraction, 2, 3)
            == "native wounds")
    end
    local pos = {0, 2, 3}
    local sources = start()
    extension:init(nil, enemy, nil, native, enemy.id)
    endpoint:update()
    extension.damage, clock = 100, 21
    wound({-0.0, 2, 3}, 0.3)
    raw = attack(pos)
    assert(raw.client_minion_attack_id == 1 and raw.client_minion_max_health == 100
        and raw.client_ledger_start_hp == 100 and raw.client_cached_hp == 100)
    local old_evidence = sources.ClientAttackWounds
    sources.ClientAttackWounds = {}
    local evidence = sources.ClientAttackWounds
    assert(endpoint:update() == "native")
    assert(not PDI.data.client_health_diagnostic and #old_evidence == 0 and #evidence == 1)
    assert(evidence[1].client_minion_attack_id == raw.client_minion_attack_id
        and evidence[1].attacked_unit_uuid == raw.attacked_unit_uuid
        and evidence[1].max_health == 100 and evidence[1].health_fraction_lost == 0.3)
    assert(raw.damage == 50 and not raw.actual_health_damage)
    raw = attack(pos)
    wound(pos, 0)
    endpoint:update()
    assert(#evidence == 2 and evidence[2].client_minion_attack_id == raw.client_minion_attack_id
        and evidence[2].health_fraction_lost == 0 and raw.damage == 50)

    local function no_match()
        endpoint:update()
        assert(#evidence == 2)
    end
    attack(pos); attack(pos, "died", enemy, 0); wound(pos, 0.3); no_match()
    attack(pos); wound(pos, 0.3); wound(pos, 0); no_match()
    attack(pos); wound(pos, 0.3); wound(pos, 2); no_match()
    attack(pos); wound(pos, 0.3, 1); no_match()
    extensions[replier] = setmetatable({game_session = native, game_object_id = replier.id, damage = 0}, husk)
    attack(pos); wound(pos, 0.3, 2, replier); no_match()
    attack(pos); no_match(); wound(pos, 0.3); no_match()
    attack(nil); wound(pos, 0.3); no_match()
    extension.game_object_id = nil
    assert(not attack(pos).client_minion_attack_id)
    wound(pos, 0.3); no_match()
    extension.game_object_id = enemy.id
    attack(pos); extension.health = 110; wound(pos, 0.3); extension.health = nil; no_match()

    attack(pos); wound(pos, 0.3)
    for i = 1, 510 do attack({i, 2, 3}) end
    wound({0, 4, 3}, 0.3)
    local overflow = {0, 3, 3}
    attack(overflow); wound(overflow, 0.3); no_match()
    raw = attack(pos); wound(pos, 0.3)
    for i = 1, 510 do attack({i, 2, 3}) end
    endpoint:update()
    assert(#evidence == 3 and evidence[3].client_minion_attack_id == raw.client_minion_attack_id)
    attack(pos); wound(pos, 0.3)
    diagnostic.stop()
    local next_run = start()
    wound(pos, 0.3); endpoint:update()
    assert(#evidence == 3 and #next_run.ClientAttackWounds == 0)
    assert(attack(pos).client_minion_attack_id == 1)

    local function history(damage, elapsed, change, from_spawn)
        start()
        if from_spawn then extension:init(nil, enemy, nil, native, enemy.id) end
        extension.damage, extension.health = damage, nil
        if not from_spawn then attack(nil, "damaged") end
        endpoint:update()
        clock = clock + elapsed
        if change == "heal" then
            extension.damage = damage - 1
            endpoint:update()
        elseif change == "max" then
            extension.health = 101
        end
        extension.damage = 100
        return attack(nil)
    end
    raw = history(60, 1, nil, true)
    assert(raw.client_cached_hp == 40 and not raw.client_ledger_start_hp)
    assert(not history(60, 1.01, nil, true).client_cached_hp)
    for _, change in ipairs({"heal", "max"}) do
        raw = history(60, 1, change, true)
        assert(raw.client_ledger_invalid and not raw.client_cached_hp and not raw.client_ledger_start_hp)
    end
    assert(not history(0, 1, nil, false).client_ledger_start_hp)
    local capped_sources = start()
    for i = 1, 128 do
        local minion = unit(1000 + i, false, 0)
        local health = setmetatable({}, husk)
        extensions[minion] = health
        health:init(nil, minion, nil, native, minion.id)
    end
    extension:init(nil, enemy, nil, native, enemy.id)
    endpoint:update()
    extension.damage = 100
    raw = attack(pos)
    wound(pos, 0.3); endpoint:update()
    assert(raw.client_minion_max_health == 100 and not raw.client_cached_hp and not raw.client_ledger_start_hp
        and capped_sources.ClientAttackWounds[1].client_minion_attack_id == raw.client_minion_attack_id)
    local local_sources = start("local")
    assert(not attack(pos).client_minion_attack_id)
    wound(pos, 0.3); endpoint:update()
    assert(#local_sources.ClientAttackWounds == 0)
    endpoint.is_server = function() return true end
    local host_sources = start()
    assert(not attack(pos).client_minion_attack_id)
    wound(pos, 0.3); endpoint:update()
    assert(#host_sources.ClientAttackWounds == 0)
    diagnostic.stop()
end)

check("buff uptime samples full extensions and only credits bounded observed intervals", function()
    local session = {}
    local uptime = PDI.datasource_manager.player_buff_uptime_capture
    PDI.datasource_manager.add_datasources(session)
    local sources = session.datasources
    local recording, clock, has_timer, polls = session, 0, true, 0
    PDI.session_manager = {is_recording = function(owner) return owner == recording end}
    Managers.time.has_timer = function(_, timer) assert(timer == "gameplay"); return has_timer end
    Managers.time.time = function(_, timer) assert(timer == "gameplay"); return clock end
    local function player(unit, id, name)
        local profile = {character_id = id, name = name}
        return {player_unit = unit, profile = function() return profile end}
    end
    local local_player = player(actor, "local-char", "Alice")
    local remote_player = player(replier, "remote-char", "Bob")
    local humans = {peer_one = local_player, peer_two = remote_player}
    Managers.player = {human_players = function() polls = polls + 1; return humans end}
    Unit.alive = function(unit) return unit ~= swapped end
    local function buff(name, stacks, active, finished, proc)
        return {
            template_name = function() return name end,
            stack_count = function() return stacks end,
            finished = function() return finished end,
            _is_hud_active = function() assert(proc == nil); return active end,
            is_proc_active = proc ~= nil and function() return proc end or nil,
        }
    end
    local buffs = {
        buff("stacked", 2, true), buff("stacked", 1, true), buff("passive", 1, true),
        buff("inactive", 1, false), buff("finished", 3, true, true), buff("zero", 0, true),
        buff("proc_ready", 1, true, false, false), buff("proc_active", 1, false, false, true),
    }
    local full = {__class_name = "PlayerUnitBuffExtension", buffs = function() return buffs end}
    local husk = {__class_name = "PlayerHuskBuffExtension", buffs = function() error("husk sampled") end}
    local extensions = {[actor] = full, [replier] = husk, [enemy] = full, [swapped] = full}
    ScriptUnit.has_extension = function(unit, system) assert(system == "buff_system"); return extensions[unit] end
    local function tick(time)
        clock = time
        uptime.update()
    end
    uptime.start(session)
    uptime.start(session)
    local original = sources.PlayerBuffUptime
    assert(#original == 1 and original[1].kind == "capture_start")
    tick(0); tick(0); tick(0.125)
    assert(polls == 1)
    buffs = {}
    sources.PlayerBuffUptime = {original[1]}
    local output = sources.PlayerBuffUptime
    tick(0.25)
    uptime.flush(session)
    uptime.flush(session)
    local first = output[2]
    assert(#original == 1 and #output == 2 and first.observed_seconds == 0.25)
    assert(first.player == "local-char" and first.player_name == "Alice")
    assert(first.buffs.stacked["3"] == 0.25 and first.buffs.passive["1"] == 0.25
        and first.buffs.proc_active["1"] == 0.25)
    assert(not first.buffs.inactive and not first.buffs.finished and not first.buffs.zero and not first.buffs.proc_ready)

    tick(1) -- Gap, no credit.
    local_player.player_unit = enemy
    tick(1.25) -- Respawn, same character.
    tick(1.5)
    extensions[enemy] = husk
    tick(1.75)
    assert(#output == 3 and output[3].player == "local-char"
        and output[3].observed_seconds == 0.25 and not next(output[3].buffs))
    extensions[enemy] = full
    tick(2)
    humans.duplicate = player(swapped, "local-char", "Duplicate")
    tick(2.25)
    humans.duplicate = nil
    tick(2.5)
    has_timer = false
    tick(2.625)
    has_timer = true
    tick(2.75)
    humans.peer_one = player(enemy, "local-char", "Reconnected")
    tick(3)
    tick(3.25)
    tick(3.375)
    tick(3.25) -- Backwards even though this equals the last sample.
    assert(#output == 4 and output[4].player_name == "Reconnected" and output[4].observed_seconds == 0.25)
    for i = 1, 20 do tick(3.25 + i / 4) end
    assert(#output == 5 and output[5].observed_seconds == 5)
    humans.peer_one.player_unit = swapped
    tick(8.5)
    humans.peer_one.player_unit = enemy
    tick(8.75); tick(9)
    uptime.stop({})
    assert(uptime.is_active(session))
    recording = {}
    tick(9.25)
    assert(not uptime.is_active(session))
    uptime.stop(session)
    uptime.stop(session)
    tick(9.5)
    assert(#output == 6 and output[6].observed_seconds == 0.25)
    assert(first.observed_seconds == 0.25 and first.buffs.stacked["3"] == 0.25)
end)

fixture.parse("modules/datasource_manager.lua", "templates/datasource_templates.lua", "modules/player_buff_uptime_capture.lua")
assert(#failures == 0, table.concat(failures, "\n"))
