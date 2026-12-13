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
        assert(row.from_talent_id == 13 and row.from_specialization == 13 and row.optional_lerp_value == 0.25)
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

check("timed mood host and receiver", function()
    local mood = setmetatable({_unit = actor}, {__index = CLASS.PlayerUnitMoodExtension})
    mood:add_timed_mood(8, "suppression_high")
    mood:rpc_trigger_timed_mood(7, 1, "suppression_low")
    local events = rows.PlayerUnitMoodExtension
    assert(mood_original_calls == 2 and #events == 2)
    assert(events[1].time == 8 and events[1].mood_type == "suppression_high" and events[1].player_unit_uuid == uuid(actor))
    assert(events[2].time == 12 and events[2].mood_type == "suppression_low")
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
    buffs:rpc_add_buff(7, actor.id, 3, 10)
    assert(#client.InteracteeSystem == 1 and not client.InteracteeSystem[1].capture_scope
        and client.InteracteeSystem[1].interactor_unit_uuid == uuid(actor))
    assert(#client.PlayerBuffExtension == 1 and #client.AuthorityPlayerBuffEvents == 0)

    game_session.host, game_session.server = true, true
    target._is_server = true
    local next_host = segment()
    target:stopped("success", actor)
    assert(#next_host.InteracteeSystem == 1 and #events == 3 and #client.InteracteeSystem == 1,
        "resumed host hooks must write once to the new recording")
    authority.stop()
end)

fixture.parse("modules/datasource_manager.lua", "templates/datasource_templates.lua")
assert(#failures == 0, table.concat(failures, "\n"))
