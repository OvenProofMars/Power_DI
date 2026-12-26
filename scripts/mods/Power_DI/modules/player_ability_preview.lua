-- Talent definitions refer to the native ability object, whose name is the
-- equipped key. Pick a stable label when multiple talents use the same object.
local labels
local function ability_labels()
    if labels then return labels end
    labels = {}
    local talents = require("scripts/settings/ability/archetype_talents/archetype_talents")
    for _, archetype in pairs(talents) do
        for _, talent in pairs(archetype) do
            local ability = talent.player_ability and talent.player_ability.ability
            local name, label = ability and ability.name, talent.display_name
            if name and type(label) == "string" and (not labels[name] or label < labels[name]) then
                labels[name] = label
            end
        end
    end
    return labels
end

local types = {combat_ability = "mloc_combat_ability", grenade_ability = "mloc_blitz_ability"}
local accepted = {cast = true, release = true, deployment_confirmed = true, injection_confirmed = true}
local variants = {
    action_throw_grenade = "mloc_ability_variant_overhand", action_underhand_throw_grenade = "mloc_ability_variant_underhand",
    action_whip_left = "mloc_ability_variant_left", action_whip_right = "mloc_ability_variant_right",
    action_lunge_aim_transition_from_instant = "mloc_ability_variant_instant",
    action_lunge_aim_transition_from_charge = "mloc_ability_variant_charged",
    action_spread = "mloc_ability_variant_uncharged", action_spread_charged = "mloc_ability_variant_charged",
    action_place_force_field = "mloc_ability_variant_aimed", action_instant_place_force_field = "mloc_ability_variant_instant",
    action_release_drone = "mloc_ability_variant_aimed", action_instant_release_drone = "mloc_ability_variant_instant",
    inject_ally = "mloc_ability_variant_inject_ally", flamethrower = "mloc_ability_variant_flamethrower",
    action_rapid_left = "mloc_ability_variant_left", action_rapid_right = "mloc_ability_variant_right",
    action_rapid_zoomed = "mloc_ability_variant_zoomed",
}
local branching = {
    frag_grenade = true, smoke_grenade = true, krak_grenade = true, shock_grenade = true, fire_grenade = true,
    ogryn_grenade_frag = true, ogryn_grenade_box = true, ogryn_grenade_box_cluster = true,
    ogryn_grenade_friend_rock = true, adamant_grenade = true, shock_mine = true, tox_grenade = true,
    arc_grenade = true, holy_grenade = true, dauntless_whip = true, cryptic_transonic_claw = true,
    psyker_chain_lightning = true, psyker_force_field = true, psyker_force_field_dome = true,
    adamant_area_buff_drone = true, cryptic_servo_skull_order = true, psyker_throwing_knives = true,
}
local function valid_name(name)
    return type(name) == "string" and name ~= "" and name ~= "dauntless_dummy_ability_resource_pool"
        and name ~= "cryptic_servo_skull_order_base_inactive"
end
local function finite(n) return type(n) == "number" and n == n and n >= 0 and n < math.huge end
local aliases = {
    veteran_frag_grenade = "frag_grenade", veteran_smoke_grenade = "smoke_grenade",
    veteran_krak_grenade = "krak_grenade", zealot_shock_grenade = "shock_grenade",
    zealot_fire_grenade = "fire_grenade", adamant_grenade_improved = "adamant_grenade",
    adamant_shock_mine = "shock_mine", broker_tox_grenade = "tox_grenade",
    dauntless_holy_grenade = "holy_grenade", cryptic_chordclaw = "cryptic_transonic_claw",
    psyker_force_field_improved = "psyker_force_field",
}
local function variant(event, detector)
    if detector == "dauntless_syringe" then
        local previous = event.previous_action_name
        if previous == "action_select_lunge_or_use" then return "mloc_ability_variant_injection_close" end
        if previous == "action_lunge_start" then return "mloc_ability_variant_injection_lunge" end
        return "mloc_ability_variant_unknown"
    end
    if detector == "cryptic_servo_skull_order" then
        local mode = event.skull_order_mode
        if mode == "cone" then return "mloc_ability_variant_flame_cone" end
        if mode == "circle" then return "mloc_ability_variant_flame_circle" end
        if mode == "inject_ally" then return "mloc_ability_variant_inject_ally" end
    end
    if detector == "psyker_smite" then
        local previous = event.previous_action_name
        if event.action_name == "action_use_power" then
            if previous == "action_charge_target_sticky" then return "mloc_ability_variant_target_first" end
            if previous == "action_charge_target_lock_on" then return "mloc_ability_variant_charge_first" end
        end
        return "mloc_ability_variant_unknown"
    end
    local value = variants[event.action_name]
    if value then return value end
    if branching[aliases[detector] or detector] then return "mloc_ability_variant_unknown" end
end
local function display(name)
    if name == "unknown" then return "mloc_ability_unknown" end
    return ability_labels()[name] or name:gsub("_", " ")
end

local function unit_table(root, unit)
    local value = root[unit]
    if not value then value = {}; root[unit] = value end
    return value
end

local function coverage_at(entries, time)
    local match
    if finite(time) then
        for _, entry in ipairs(entries) do
            if finite(entry.time) and entry.time <= time and (not match or entry.time >= match.time) then
                match = entry
            end
        end
    end
    return match
end

return function(data)
    return data:run_builtin(function(request, must_yield)
        local abilities = require("scripts/settings/ability/player_abilities/player_abilities")
        local sources = request.datasources
        local profiles, coverage, seen, legacy_drops = sources.PlayerProfiles or {}, {}, {}, {}
        local seeds = {}
        local output = request.dataset
        local function row(unit, slot, name, source, kind)
            local profile = profiles[unit]
            return {player = profile and profile.character_id, player_name = profile and profile.name,
                ability_type = types[slot], ability_name = name, ability_label = display(name),
                capture_source = source, evidence_kind = kind}
        end

        local entries = sources.PlayerAbilityCoverage or {}
        local events = sources.PlayerAbilities or {}
        local event_count = #events
        for i = 1, #entries do
            if must_yield() then coroutine.yield() end
            local entry = entries[i]
            local unit, slot = entry.player_unit_uuid, entry.ability_type
            if unit and types[slot] then
                local by_slot = unit_table(coverage, unit)
                local history = by_slot[slot]
                if not history then history = {}; by_slot[slot] = history end
                history[#history + 1] = entry
                unit_table(seen, unit)[slot] = true
                if valid_name(entry.equipped_ability) then
                    local seed = row(unit, slot, entry.equipped_ability, entry.capture_source, "coverage")
                    if entry.detector_supported then seed.observed_uses = 0 end
                    local ability = abilities[entry.equipped_ability]
                    if entry.detector_supported and entry.capture_source == "native_ability_use"
                        and ability and (ability.usage_cost_type or "charges") == "charges" then
                        seed.charges_spent = 0
                    end
                    local by_slot = unit_table(seeds, unit)
                    local candidates = unit_table(by_slot, slot)
                    local previous = candidates[entry.equipped_ability]
                    if not previous or previous.observed_uses == nil or seed.charges_spent ~= nil then
                        candidates[entry.equipped_ability] = seed
                    end
                end
            end
        end

        for i = 1, event_count do
            if must_yield() then coroutine.yield() end
            local event = events[i]
            local unit, slot, kind = event.player_unit_uuid, event.ability_type, event.event_kind
            if unit and types[slot] then
                local history = coverage[unit] and coverage[unit][slot]
                if not kind and not history and type(event.charge_delta) == "number" and event.charge_delta < 0 then
                    local counts = unit_table(legacy_drops, unit)
                    counts[slot] = (counts[slot] or 0) + 1
                elseif (kind == "native_use" or accepted[kind]) and event.charge_delta == nil then
                    local name, detector = event.ability_name, event.ability_name
                    local native = kind == "native_use"
                    if history and not native then
                        local match = coverage_at(history, event.time)
                        name = match and match.detector_supported and match.detector_template == detector
                            and match.equipped_ability or nil
                    end
                    if valid_name(name) then
                        unit_table(seen, unit)[slot] = true
                        local modern = native or history ~= nil
                        local out = row(unit, slot, name, event.capture_source, modern and "modern" or "legacy")
                        out.action_name, out.detector_template, out.time = event.action_name, detector, event.time
                        out.previous_action_name = event.previous_action_name
                        out.skull_order_mode = event.skull_order_mode
                        out.use_variant = variant(event, detector)
                        if modern then
                            out.observed_uses = 1
                            local candidates = seeds[unit] and seeds[unit][slot]
                            if candidates then candidates[name] = nil end
                            if native and finite(event.charges_spent) then out.charges_spent = event.charges_spent end
                        else
                            out.legacy_ability_events = 1
                        end
                        output[#output + 1] = out
                    end
                end
            end
        end

        -- Coverage fills empty cells; it is not another use with unknown cost.
        for _, by_slot in pairs(seeds) do
            for _, candidates in pairs(by_slot) do
                for _, seed in pairs(candidates) do
                    if must_yield() then coroutine.yield() end
                    output[#output + 1] = seed
                end
            end
        end

        for unit, profile in pairs(profiles) do
            if must_yield() then coroutine.yield() end
            if profile.character_id then
                for slot in pairs(types) do
                    if not (seen[unit] and seen[unit][slot]) then
                        local drops = legacy_drops[unit] and legacy_drops[unit][slot]
                        local out = row(unit, slot, "unknown", nil, drops and "legacy" or "unavailable")
                        out.legacy_ability_events = drops
                        output[#output + 1] = out
                    end
                end
            end
        end
        request:complete_dataset()
    end)
end
