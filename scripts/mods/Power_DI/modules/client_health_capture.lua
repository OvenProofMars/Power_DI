local mod = get_mod("Power_DI")
local TARGET_LIMIT, HISTORY_LIMIT, REPORT_LIMIT = 128, 4, 512
local TIMELINE_LIMIT, EVENT_LIMIT = 64, 128
local WOUNDS_LIMIT = 2048
local PAIR_LIMIT = 512

local function finite(value)
    return type(value) == "number" and value > -math.huge and value < math.huge
end

local function positive(value)
    return finite(value) and value > 0
end

local function valid_damage(value)
    return finite(value) and value >= 0
end

local function valid_fraction(value)
    return valid_damage(value) and value <= 1
end

local function append_event(timeline, event)
    if #timeline.events < EVENT_LIMIT then
        timeline.events[#timeline.events + 1] = event
    else
        timeline.dropped_events = timeline.dropped_events + 1
    end
end

return function(PDI)
    local manager, recording, output
    local installed, spawn_installed, wounds_installed = false, false, false
    local tracked, pending, pairs_by_target = {}, {}, {}
    local count, pass, attack_id, pair_count = 0, 0, 0, 0

    local function active()
        return manager and Managers.state.game_session == manager and PDI.data.session_data == recording
    end

    local function is_husk(extension)
        return extension and getmetatable(extension) == CLASS.HuskHealthExtension
            and extension.game_session == manager:game_session()
    end

    local function correlation_slot(uuid, result, position)
        if pair_count > PAIR_LIMIT or not uuid or type(result) ~= "string" or not position then return end
        local x, y, z = position[1], position[2], position[3]
        if not (finite(x) and finite(y) and finite(z)) then return end
        pair_count = pair_count + 1
        if pair_count > PAIR_LIMIT then
            table.clear(pairs_by_target)
            if output then output.wound_pair_overflow_passes = output.wound_pair_overflow_passes + 1 end
            return
        end
        local positions = pairs_by_target[uuid]
        if not positions then
            positions = {}
            pairs_by_target[uuid] = positions
        end
        local key = string.format("%.17g|%.17g|%.17g|%s", x == 0 and 0 or x, y == 0 and 0 or y, z == 0 and 0 or z, result)
        local slot = positions[key]
        if not slot then
            slot = {}
            positions[key] = slot
        end
        return slot
    end

    local function close_pairs()
        if pair_count == 0 then return end
        -- Recovery can rebase append arrays while this Run is still active.
        local evidence = recording.datasources.ClientAttackWounds
        for uuid, positions in pairs(pairs_by_target) do
            for _, slot in pairs(positions) do
                local row = slot.attack
                if row and row.client_minion_max_health and row.client_minion_max_health == slot.wound_max_health
                    and valid_fraction(slot.fraction) then
                    evidence[#evidence + 1] = {attacked_unit_uuid = uuid,
                        client_minion_attack_id = row.client_minion_attack_id,
                        health_fraction_lost = slot.fraction, max_health = slot.wound_max_health}
                end
            end
        end
        table.clear(pairs_by_target)
        pair_count = 0
    end

    local function track(unit, extension, from_spawn)
        if not is_husk(extension) then return end
        local target = tracked[unit]
        if target and target.extension == extension then return target end
        if not target then
            if count == TARGET_LIMIT then
                if output then output.tracking_limit_hits = output.tracking_limit_hits + 1 end
                return
            end
            count = count + 1
        end
        target = {extension = extension, samples = {}, tracked_from_spawn = from_spawn == true}
        tracked[unit] = target
        return target
    end

    local function on_spawn(extension, _, unit)
        if active() then track(unit, extension, true) end
    end

    local function check_health_change(target, health, damage)
        if target.last_valid_health and
            (positive(health) and health ~= target.last_valid_health
            or valid_damage(damage) and damage < target.last_valid_damage) then
            target.health_changed = true
        end
    end

    local function observe_health(target, row, health)
        check_health_change(target, health, row.attacked_unit_damage_taken)
        local first_attack = not target.first_attack_seen
        target.first_attack_seen = true
        if target.health_changed then
            row.client_ledger_invalid = true
            return
        end
        if not positive(health) then return end
        if first_attack and target.tracked_from_spawn and target.full_health == health then
            row.client_ledger_start_hp = health
        end
        if row.attack_result ~= "died" or not positive(row.time) then return end
        local samples = target.samples
        for i = #samples, 1, -1 do
            local sample = samples[i]
            local damage = sample.damage_taken
            if sample.max_health == health and valid_damage(damage) and damage < health then
                if positive(sample.time) then
                    local age = row.time - sample.time
                    if age >= 0 and age <= 1 then row.client_cached_hp = health - damage end
                end
                return
            end
        end
    end

    -- Enroll on first observed combat, not on spawn: idle enemies should
    -- not consume the dump's timeline budget. Seed with the existing ring.
    local function observe_timeline(target, row)
        local timeline = target.timeline
        if not timeline then
            local timelines = output.enemy_timelines
            if #timelines == TIMELINE_LIMIT or not row.attacked_unit_uuid then return end
            timeline = {attacked_unit_uuid = row.attacked_unit_uuid,
                tracked_from_spawn = target.tracked_from_spawn, initial_history_truncated = target.history_truncated == true,
                dropped_events = 0, events = {}}
            for i, sample in ipairs(target.samples) do timeline.events[i] = sample end
            target.timeline = timeline
            timelines[#timelines + 1] = timeline
        end
        if #timeline.events == EVENT_LIMIT then
            timeline.dropped_events = timeline.dropped_events + 1
            return
        end
        append_event(timeline, {kind = "attack", last_completed_pass = pass, time = row.time,
            attacking_unit_uuid = row.attacking_unit_uuid, reported_damage = row.damage,
            damage_profile_name = row.damage_profile_name, attack_result = row.attack_result,
            hit_world_position = row.hit_world_position,
            callback_damage_taken = row.attacked_unit_damage_taken})
    end

    -- Capture the received fraction even if client-side wound rendering skips it.
    -- Keep it separate from attack events: the RPC has no attacker or shared hit ID.
    local function on_wounds(self, _, go_id, template_id, position, node_index, result_id, fraction, damage_type_id, hit_zone_id)
        if self._is_server ~= false or not active() or self._game_object_id ~= go_id then return end
        local reports = output and output.wounds_reports
        if reports and valid_fraction(fraction) then
            if #reports == WOUNDS_LIMIT then
                output.dropped_wounds_reports = output.dropped_wounds_reports + 1
                reports = nil
            end
        else
            reports = nil
        end
        local pairing = pair_count <= PAIR_LIMIT and position and go_id ~= nil
        if not pairing and not reports then return end
        local unit = self._unit
        if unit and not Unit.alive(unit) then unit = nil end
        local extension = unit and ScriptUnit.has_extension(unit, "health_system")
        local husk = is_husk(extension) and extension.game_object_id == go_id
        if not (reports or husk) then return end
        local uuid = PDI.utilities.get_unit_uuid(unit)
        local result = NetworkLookup.attack_results[result_id]
        local coordinates = position and PDI.utilities.vector_to_string(position)
        local slot = pairing and husk and correlation_slot(uuid, result, coordinates)
        local max_health = (slot or reports) and husk and extension:max_health() or nil
        if slot then
            if slot.wound_seen then
                slot.wound_max_health, slot.fraction = nil, nil
            else
                slot.wound_seen = true
                slot.wound_max_health, slot.fraction = max_health, fraction
            end
        end
        if not reports then return end
        reports[#reports + 1] = {
            attacked_unit_uuid = uuid,
            last_completed_pass = pass, time = PDI.utilities.get_gameplay_time(),
            hit_world_position = coordinates,
            attack_result = result, health_fraction_lost = fraction,
            callback_max_health = max_health,
            wounds_template_id = template_id, hit_actor_node_index = node_index,
            damage_type_id = damage_type_id, hit_zone_id = hit_zone_id,
        }
    end

    local function after_update(self)
        if self ~= manager or not active() then return end
        close_pairs()
        pass = pass + 1
        local time = PDI.utilities.get_gameplay_time()
        for unit, target in pairs(tracked) do
            local extension = target.extension
            if Unit.alive(unit) and ScriptUnit.has_extension(unit, "health_system") == extension then
                local health, damage = extension:max_health(), extension:damage_taken()
                if positive(health) and valid_damage(damage) then
                    check_health_change(target, health, damage)
                    target.last_valid_health, target.last_valid_damage = health, damage
                    if damage == 0 and not target.full_health then target.full_health = health end
                end
                if type(health) == "number" and type(damage) == "number" then
                    local samples = target.samples
                    local last = samples[#samples]
                    if not last or last.max_health ~= health or last.damage_taken ~= damage then
                        if #samples == HISTORY_LIMIT then
                            target.history_truncated = true
                            table.remove(samples, 1)
                        end
                        local sample = {kind = "sample", pass = pass, time = time, max_health = health, damage_taken = damage}
                        samples[#samples + 1] = sample
                        if target.timeline then append_event(target.timeline, sample) end
                    end
                    target.sampled_at = pass
                    if target.timeline then target.timeline.last_sampled_pass = pass end
                end
            else
                if target.timeline then target.timeline.removed_at_pass = pass end
                tracked[unit] = nil
                count = count - 1
            end
        end
        for i, item in ipairs(pending) do
            local target = tracked[item.unit]
            if target == item.target and target.sampled_at == pass then
                local sample = target.samples[#target.samples]
                item.row.after_report = {pass = pass, time = time,
                    max_health = sample.max_health, damage_taken = sample.damage_taken}
            end
            pending[i] = nil
        end
        if output then output.completed_passes = pass end
    end

    local function stop()
        manager, recording, output = nil, nil, nil
        count, pass, attack_id, pair_count = 0, 0, 0, 0
        table.clear(tracked)
        table.clear(pending)
        table.clear(pairs_by_target)
    end

    return {
        start = function(session)
            stop()
            PDI.data.client_health_diagnostic = nil
            local endpoint = Managers.state.game_session
            if session.info.session_id == "local"
                or not endpoint or not endpoint.is_server or endpoint:is_server() ~= false then return end
            local husk, game_session = CLASS.HuskHealthExtension, CLASS.GameSessionManager
            if not husk or not game_session or type(game_session.update) ~= "function" then return end
            if not spawn_installed and type(husk.init) == "function" then
                mod:hook_safe(husk, "init", on_spawn)
                spawn_installed = true
            end
            if not installed then
                mod:hook_safe(game_session, "update", after_update)
                installed = true
            end
            if not wounds_installed then
                local wounds = CLASS.WoundsExtension
                if wounds and type(wounds.rpc_minion_add_wounds) == "function" then
                    mod:hook_safe(wounds, "rpc_minion_add_wounds", on_wounds)
                    wounds_installed = true
                end
            end
            manager, recording = endpoint, session
            if not mod:get("client_health_diagnostic") then return end
            output = {session_id = session.info.session_id, capture_id = session.checkpoint_id,
                lethal_reports = {}, enemy_timelines = {}, timeline_limit = TIMELINE_LIMIT, timeline_event_limit = EVENT_LIMIT,
                wounds_reports = {}, wounds_hook_installed = wounds_installed, wounds_report_limit = WOUNDS_LIMIT,
                dropped_wounds_reports = 0, wound_pair_overflow_passes = 0,
                completed_passes = 0, tracking_limit_hits = 0, dropped_lethal_reports = 0}
            PDI.data.client_health_diagnostic = output
        end,
        stop = stop,
        observe_attack = function(receiver, row, unit, extension)
            if receiver._is_server ~= false or not active() then return end
            local target, health
            if unit and is_husk(extension) then
                target = track(unit, extension)
                if extension.game_object_id ~= nil and row.attacked_unit_uuid then
                    attack_id = attack_id + 1
                    row.client_minion_attack_id = attack_id
                    health = extension:max_health()
                    if positive(health) then row.client_minion_max_health = health end
                    if target then observe_health(target, row, health) end
                    if wounds_installed then
                        local slot = correlation_slot(row.attacked_unit_uuid, row.attack_result, row.hit_world_position)
                        if slot then
                            if slot.attack == nil then slot.attack = row else slot.attack = false end
                        end
                    end
                elseif target then
                    target.first_attack_seen = true
                end
            end
            if not output then return end
            if target then observe_timeline(target, row) end
            if row.attack_result ~= "died" then return end
            local reports = output.lethal_reports
            if #reports == REPORT_LIMIT then
                output.dropped_lethal_reports = output.dropped_lethal_reports + 1
                return
            end
            local entry = {attacked_unit_uuid = row.attacked_unit_uuid, attacking_unit_uuid = row.attacking_unit_uuid,
                time = row.time, damage_profile_name = row.damage_profile_name, reported_damage = row.damage,
                callback_damage_taken = row.attacked_unit_damage_taken, last_completed_pass = pass}
            reports[#reports + 1] = entry
            if target then
                entry.callback_max_health = health or extension:max_health()
                entry.history = {}
                entry.last_sampled_pass = target.sampled_at
                for i, sample in ipairs(target.samples) do entry.history[i] = sample end
                pending[#pending + 1] = {unit = unit, target = target, row = entry}
            end
        end,
    }
end
