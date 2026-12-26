local ItemUtils = require("scripts/utilities/items")
local mod = get_mod("Power_DI")
local new_attack_hp_estimate = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\modules\attack_hp_estimate]])
local player_ability_preview = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\modules\player_ability_preview]])

local dataset_templates

-- These releases recorded both inputs to the original lethal-hit formula.
local legacy_hp_versions = {
    ["1.1.16"] = true, ["1.1.17"] = true, ["1.1.18"] = true,
    ["1.1.19"] = true, ["1.1.20"] = true, ["1.1.21"] = true,
    ["1.2.0"] = true,
}

local attack_inputs = {
    attacking_unit_uuid = true, attacked_unit_uuid = true,
    attacking_unit_position = true, attacked_unit_position = true,
    attack_direction = true, hit_world_position = true,
    is_critical_strike = true, hit_weakspot = true, actual_health_damage = true,
    client_minion_attack_id = true, client_minion_max_health = true, client_ledger_start_hp = true,
    client_ledger_invalid = true, client_cached_hp = true,
}

local attack_reports = function(data)
    local info = data.session.info
    local local_character_id = info and info.local_player_character_id
    local legacy = info and legacy_hp_versions[info.power_di_version]
    local hp = new_attack_hp_estimate(data.session_id == "local")
    local spawns = data.datasources.UnitSpawnerManager
    local profiles = data.datasources.PlayerProfiles
    local attack_count = #data.datasources.AttackReportManager
    local combatants, categories = {}, {}
    local minion_categories = data.lookup_proxies.minion_categories
    local damage_categories = data.lookup_proxies.damage_categories
    local player_state_categories = data.lookup_proxies.player_state_categories

    local function combatant(uuid)
        if not uuid then return end
        local known = combatants[uuid]
        if known then return known end
        local profile, spawn = profiles[uuid], spawns[uuid]
        if not profile and not spawn then return end
        local player = profile ~= nil or spawn.unit_template_name == "player_character"
        local key = player and "player" or spawn.unit_name
        local category = key and categories[key]
        if key and category == nil then
            category = minion_categories[key] or false
            categories[key] = category
        end
        local id = profile and profile.character_id
        local actor = {player = player, profiled = profile ~= nil, category = category,
            name = profile and profile.name, max_health = spawn and spawn.max_health,
            character_id = type(id) == "string" and id ~= "" and id or nil}
        combatants[uuid] = actor
        return actor
    end

    local function project(raw, clone)
        local row = {}
        for field, value in pairs(raw) do
            if not attack_inputs[field] then
                row[field] = type(value) == "table" and clone(value, true) or value
            end
        end
        local attacker, defender = combatant(raw.attacking_unit_uuid), combatant(raw.attacked_unit_uuid)
        local attacker_category = attacker and attacker.category
        local defender_category = defender and defender.category
        if attacker_category then
            row.attacker_attack_type = attacker_category.attack_type
            row.attacker_faction = attacker_category.faction
            row.attacker_type = attacker_category.type
            row.attacker_class = attacker_category.class
            row.attacker_armor_type = attacker_category.armor_type
            if not attacker.player then row.attacker_name = attacker_category.display_name end
        end
        if defender_category then
            row.defender_attack_type = defender_category.attack_type
            row.defender_faction = defender_category.faction
            row.defender_type = defender_category.type
            row.defender_class = defender_category.class
            row.defender_armor_type = defender_category.armor_type
            row.defender_max_health = defender.max_health
            if not defender.player then row.defender_name = defender_category.display_name end
        end
        if attacker and attacker.profiled then
            row.attacker_player, row.attacker_name = attacker.character_id, attacker.name
        end
        if defender and defender.profiled then
            row.defender_player, row.defender_name = defender.character_id, defender.name
        end
        if row.defender_state then
            row.defender_state_category = player_state_categories and player_state_categories[row.defender_state] or "mloc_other"
        elseif defender and defender.player then
            row.defender_state, row.defender_state_source = "unknown", "unknown"
            row.defender_state_category = "mloc_defender_state_unknown"
        end
        row.attacker_is_local_player = local_character_id ~= nil and row.attacker_player == local_character_id and 1 or 0
        row.defender_is_local_player = local_character_id ~= nil and row.defender_player == local_character_id and 1 or 0
        row.killed = raw.attack_result == "died" and 1 or 0
        local amount, source = hp.estimate(raw, legacy and defender and defender.max_health)
        row.estimated_health_damage = amount
        row.estimated_health_damage_source = source
        row.reported_only_kill = source == "reported" and row.killed or 0
        row.health_damage = raw.actual_health_damage

        local damage_profile_name = raw.damage_profile_name
        row.damage_category = damage_profile_name and (damage_categories[damage_profile_name] or "mloc_7_other_damage")
        row.critical_hit = raw.is_critical_strike and 1 or 0
        row.weakspot_hit = raw.hit_weakspot and 1 or 0
        local reported_hit = type(raw.damage) == "number" and raw.damage > 0 and 1 or 0
        row.reported_hit = reported_hit
        row.reported_critical_hit = reported_hit * row.critical_hit
        row.reported_weakspot_hit = reported_hit * row.weakspot_hit
        return row
    end

    local function build()
        return data:project_append("AttackReportManager", attack_count, project):next(function()
            data:complete_dataset()
        end)
    end
    local wounds = data.datasources.ClientAttackWounds
    if wounds and next(wounds) then
        return data:iterate_datasource("ClientAttackWounds", hp.observe_wound):next(build)
    end
    return build()
end

local function player_status(data)
    local profiles = data.datasources.PlayerProfiles or {}
    local categories = data.lookup_proxies.player_state_categories
    local last_by_unit = {}

    return data:append_dataset("PlayerUnitStatus"):next(function()
        return data:iterate_dataset(function(_, row)
            local unit, state, time = row.player_unit_uuid, row.state_name, row.time
            local profile = profiles[unit]
            row.player_name = profile and profile.name
            row.player = profile and profile.character_id
            row.state_entries = 0

            local named = type(state) == "string" and state ~= "" and state ~= "dummy"
            if unit then
                if named and type(time) == "number" and time >= 0 and time < math.huge then
                    local last = last_by_unit[unit]
                    -- First observations (including new recording segments) only set a baseline.
                    if last and row.previous_state_name == last.state and state ~= last.state and time >= last.row.time then
                        last.row.observed_state_seconds = time - last.row.time
                        row.state_entries = 1
                    end
                    if not last then
                        last = {}
                        last_by_unit[unit] = last
                    end
                    last.state, last.row = state, row
                else
                    last_by_unit[unit] = nil
                end
            end

            row.state_category = categories and categories[state] or "mloc_other"
            if type(state) == "string" then row.state_name = state:gsub("_", " ") end
            row.player_unit_uuid, row.player_unit_position = nil, nil
        end)
    end):next(function() data:complete_dataset() end)
end

local teammate_interactions = {revive = true, rescue = true, remove_net = true, pull_up = true}
local objective_interactions = {
    decoding = true, setup_decoding = true, scanning = true, servo_skull = true, servo_skull_activator = true,
    setup_breach_charge = true, luggable_socket = true, door_control_panel = true, expedition_loot_converter = true,
}

local player_interactions = function(data)
    local PlayerProfiles = {}
    local UnitSpawnerManager = data.datasource_proxies.UnitSpawnerManager
    return data:append_dataset("InteracteeSystem")
    :next(
        function()
            return data:iterate_datasource("PlayerProfiles",
            function(k,v)
                PlayerProfiles[k] = v
            end
        )
        end
    )
    :next(function()
        return data:iterate_dataset(
            function(k,v)
                local interactor_profile_lookup = PlayerProfiles[v.interactor_unit_uuid]
                local kind = v.interaction_type
                local assistance = teammate_interactions[kind]
                local objective = objective_interactions[kind]
                v.interaction_category = assistance and "mloc_interaction_assistance"
                    or objective and "mloc_interaction_objectives" or "mloc_interaction_other"
                v.interactor_name = interactor_profile_lookup and interactor_profile_lookup.name
                v.interactor_player = interactor_profile_lookup and interactor_profile_lookup.character_id

                local interactee_unit_uuid = v.interactee_unit_uuid
                local interactee_lookup = UnitSpawnerManager[interactee_unit_uuid]
                local target_profile = PlayerProfiles[interactee_unit_uuid]
                local unit_name = interactee_lookup and interactee_lookup.unit_name
                v.interaction_type = kind and kind:gsub("_", " ")
                if target_profile then
                    v.interactee_player = target_profile.character_id
                    v.interactee_name = target_profile.name
                end
                if not v.interactee_name or v.interactee_name == "" then
                    v.interactee_name = assistance and "mloc_interaction_unknown_teammate"
                        or unit_name and unit_name:gsub("_", " ")
                        or objective and "mloc_interaction_unknown_object"
                        or v.interaction_type or "Level unit"
                end

                v.interactor_unit_uuid = nil
                v.interactor_unit_position = nil
                v.interactee_unit_position = nil
            end
        )
    end
    )
    :next(
        function()
            data:complete_dataset()
        end
    )
end

local tagging = function(data)
    local PlayerProfiles = {}
    local UnitSpawnerManager = data.datasource_proxies.UnitSpawnerManager
    local minion_categories = data.lookup_proxies.minion_categories
    return data:append_dataset("SmartTagSystem")
    :next(
        function()
            return data:iterate_datasource("PlayerProfiles",
            function(k,v)
                PlayerProfiles[k] = v
            end
        )
        end
    )
    :next(function()
        return data:iterate_dataset(
            function(k,v)
                local tagger_profile_lookup = PlayerProfiles[v.tagger_unit_uuid]
                v.player_name = tagger_profile_lookup and tagger_profile_lookup.name
                v.player = tagger_profile_lookup and tagger_profile_lookup.character_id
                local replier = PlayerProfiles[v.replier_unit_uuid]
                v.replier_player = replier and replier.character_id
                v.replier_name = replier and replier.name
                v.tags_placed = v.event == "set_smart_tag" and 1 or 0
                -- Hot-join rows contain a reply snapshot, not new reply callbacks.
                v.tag_replies_received = v.event == "smart_tag_reply" and v.replier_unit_uuid ~= nil
                    and v.replier_unit_uuid ~= v.tagger_unit_uuid
                    and (not v.replier_player or v.replier_player ~= v.player) and 1 or 0
                
                v.tagger_unit_uuid = nil
                v.tagger_unit_position = nil

                local target_lookup = UnitSpawnerManager[v.target_unit_uuid]
                local target_profile = PlayerProfiles[v.target_unit_uuid]
                local unit_name = target_lookup and target_lookup.unit_name
                if v.template_name == "location_ping" or (not v.target_unit_uuid and v.target_location) then
                    v.target_kind = "mloc_tag_position"
                elseif target_profile and target_profile.name then
                    v.target_kind = "mloc_tag_known_target"
                    v.target_name = target_profile.name
                elseif unit_name and unit_name ~= "" then
                    v.target_kind = "mloc_tag_known_target"
                    local minion_lookup = minion_categories and minion_categories[unit_name]
                    if minion_lookup then
                        v.target_name = minion_lookup.display_name
                        v.target_type = minion_lookup.type
                        v.target_class = minion_lookup.class
                    else
                        local target_name = unit_name and string.gsub(unit_name,"_"," ")
                        v.target_name = target_name
                        v.target_type = target_name
                        v.target_class = target_name
                    end
                else
                    v.target_kind = "mloc_tag_unresolved_target"
                end
                
                v.target_unit_uuid = nil
                v.target_unit_position = nil

                local event = v.event
                if event then
                    v.event = string.gsub(event,"_"," ")
                end

                local template_name = v.template_name
                if template_name then
                    v.tag_type = string.gsub(template_name,"_"," ")
                    v.template_name = nil
                end

                local reason = v.reason
                if reason then
                    v.reason = string.gsub(reason,"_"," ")
                end
            end
        )
    end
    )
    :next(
        function()
            data:complete_dataset()
        end
    )
end

local player_suppression = function(data)
    local PlayerProfiles = {}
    return data:iterate_datasource("PlayerProfiles", function(k, v)
        PlayerProfiles[k] = v
    end):next(function()
        return data:iterate_datasource("PlayerUnitMoodExtension", function(_, v)
            if v.mood_type == "suppression_low" or v.mood_type == "suppression_high" then
                local profile = PlayerProfiles[v.player_unit_uuid]
                v.player_name = profile and profile.name
                v.player = profile and profile.character_id
                v.suppression_type = string.gsub(v.mood_type, "_", " ")
                v.suppression_severity = v.mood_type == "suppression_low" and "low" or "high"
                v.suppression_source = v.suppression_source or "legacy"
                v.player_unit_uuid = nil
                v.player_unit_position = nil
                v.mood_type = nil
                table.insert(data.dataset, v)
            end
        end)
    end):next(function()
        data:complete_dataset()
    end)
end

local blocked_attacks = function(data)
    local PlayerProfiles = {}
    local UnitSpawnerManager = data.datasource_proxies.UnitSpawnerManager
    local minion_categories = data.lookup_proxies.minion_categories
    return data:append_dataset("PlayerBlockedAttacks")
    :next(
        function()
            return data:iterate_datasource("PlayerProfiles",
            function(k,v)
                PlayerProfiles[k] = v
            end
        )
        end
    )
    :next(function()
        return data:iterate_dataset(
            function(k,v)
                local player_profile_lookup = PlayerProfiles[v.player_unit_uuid]
                v.player_name = player_profile_lookup and player_profile_lookup.name
                v.player = player_profile_lookup and player_profile_lookup.character_id

                if v.block_broken == true then
                    v.block_outcome = "broken"
                elseif v.block_broken == false then
                    v.block_outcome = "held"
                else
                    v.block_outcome = "unknown"
                end

                local enemy_lookup = UnitSpawnerManager[v.attacking_unit_uuid]
                if enemy_lookup then
                    local enemy_name = enemy_lookup.unit_name
                    local lookup = minion_categories[enemy_name]
                    if lookup then
                        v.enemy_name = lookup.display_name
                        v.enemy_attack_type = lookup.attack_type
                        v.enemy_faction = lookup.faction
                        v.enemy_type = lookup.type
                        v.enemy_class = lookup.class
                        v.enemy_armor_type = lookup.armor_type
                    else
                        v.enemy_name = enemy_name
                    end
                end
                v.player_unit_uuid = nil
                v.player_unit_position = nil
                v.attacking_unit_position = nil
            end
        )
    end
    )
    :next(
        function()
            data:complete_dataset()
        end
    )
end

local slots = function(data)
    local profiles = data.datasources.PlayerProfiles or {}
    local by_unit = {}
    return data:append_dataset("VisualLoadoutSystem"):next(function()
        return data:iterate_dataset(function(_, row)
            local unit, event, slot, time = row.player_unit_uuid, row.event, row.slot_name, row.time
            local profile = profiles[unit]
            row.player_name = profile and profile.name
            row.player = profile and profile.character_id

            local wield = event == "player_wield_slot" or event == "player_wield_slot_local"
            local unwield = event == "player_unwield_slot" or event == "player_unwield_slot_local"
            if unit and (wield or unwield) then
                local state = by_unit[unit]
                if type(slot) ~= "string" or slot == "" or type(time) ~= "number"
                    or not (time >= 0 and time < math.huge) then
                    by_unit[unit] = nil
                else
                    if not state or time < state.last_time then
                        state = {}
                        by_unit[unit] = state
                    end
                    local held = state.held
                    if held and (wield or slot == state.slot) then
                        -- Only credit an interval bounded by slot observations.
                        held.observed_slot_seconds = time - held.time
                        state.held = nil
                    end
                    if wield then
                        -- The first wield can be join sync, not a switch. Unwield does
                        -- not erase the previous wielded slot or count as a switch.
                        row.slot_changes = state.slot and state.slot ~= slot and 1 or 0
                        state.slot, state.held = slot, row
                    end
                    state.last_time = time
                end
            end

            row.event = event and event:gsub("_", " ")
            row.slot_name = type(slot) == "string" and slot:gsub("_", " ") or nil
            row.player_unit_uuid, row.player_unit_position = nil, nil
        end)
    end):next(function() data:complete_dataset() end)
end

local player_abilities = function(data)
    local PlayerProfiles = {}
    local player_ability_types_lookup = {combat_ability = "mloc_combat_ability", grenade_ability = "mloc_blitz_ability"}
    return data:append_dataset("PlayerAbilities")
    :next(
        function()
            return data:iterate_datasource("PlayerProfiles",
            function(k,v)
                PlayerProfiles[k] = v
            end
        )
        end
    )
    :next(function()
        return data:iterate_dataset(
            function(k,v)
                local player_profile_lookup = PlayerProfiles[v.player_unit_uuid]
                v.player_name = player_profile_lookup and player_profile_lookup.name
                v.player = player_profile_lookup and player_profile_lookup.character_id

                local event_type
                local delta = v.charge_delta
                -- Experimental cast rows do not carry a charge delta.
                if delta and delta > 0 then
                    event_type = "mloc_ability_charge_gained"
                elseif delta and delta < 0 then
                    event_type = "mloc_ability_charge_used"
                end
                v.event_type = event_type
                local ability_type = v.ability_type
                v.ability_type = player_ability_types_lookup[ability_type]
                v.player_unit_uuid = nil
                v.player_unit_position = nil
            end
        )
    end
    )
    :next(
        function()
            data:complete_dataset()
        end
    )
end

local buff_item_slots = {"slot_primary", "slot_secondary", "slot_attachment_1", "slot_attachment_2", "slot_attachment_3"}
local buff_item_types = {WEAPON_MELEE = "mloc_melee_weapon", WEAPON_RANGED = "mloc_ranged_weapon", GADGET = "mloc_curio"}

local function visit_item_buffs(lookups, item, entries, visit, kind)
    local master_items, traits, templates = lookups.MasterItems, lookups.weapon_trait_templates, lookups.BuffTemplates
    for _, entry in ipairs(entries or {}) do
        local definition = master_items and master_items[entry.id]
        local trait = definition and definition.trait and traits[definition.trait]
        local id = trait and trait.buffs and next(trait.buffs)
        local buff = id and templates[id]
        if buff and buff.name then visit(buff, item, definition, entry, kind) end
    end
end

local player_buffs = function(data)
    local profiles, player_items = {}, {}
    local templates = data.lookup_proxies.BuffTemplates
    local talents = data.lookup_proxies.buff_to_talent
    local talent_sources = data.lookup_proxies.talent_sources
    -- Numeric buff, slot, and talent IDs come from build-specific registries.
    local game_version = data.session.info and data.session.info.game_version
    local same_build = game_version ~= nil and game_version == APPLICATION_SETTINGS.game_version
    local names = same_build and data.lookup_proxies.buff_templates
    local slot_names = same_build and data.lookup_proxies.player_inventory_slot_names
    local talent_names = same_build and data.lookup_proxies.archetype_talent_names
    local function record_item(by_slot, unique, name, item)
        by_slot[name] = by_slot[name] == nil and item or false
        unique[name] = unique[name] == nil and item or false
    end
    return data:append_dataset("PlayerBuffExtension"):next(function()
        return data:iterate_datasource("PlayerProfiles", function(key, profile)
            profiles[key] = profile
            local slot_items, unique_items = {}, {}
            player_items[key] = {slots = slot_items, unique = unique_items}
            for _, slot_name in ipairs(buff_item_slots) do
                local slot = profile.loadout and profile.loadout[slot_name]
                local item = slot and slot.__master_item
                if item then
                    local by_slot = {}
                    slot_items[slot_name] = by_slot
                    local function add(buff, item, definition, entry, kind)
                        local display = kind == "Perk" and ItemUtils.trait_description(definition, entry.rarity, entry.value)
                            or ItemUtils.display_name(definition)
                        if kind == "Perk" then display = string.gsub(display, "%%", " percent") end
                        local value = {item_type = buff_item_types[item.item_type], item_display_name = item.display_name,
                            type = kind, display_name = display, icon = definition.icon}
                        record_item(by_slot, unique_items, buff.name, value)
                        local child = buff.child_buff_template
                        if child and child ~= buff.name then record_item(by_slot, unique_items, child, value) end
                    end
                    visit_item_buffs(data.lookup_proxies, item, item.perks, add, "Perk")
                    visit_item_buffs(data.lookup_proxies, item, item.traits, add, "Blessing")
                end
            end
        end)
    end):next(function()
        return data:iterate_dataset(function(_, v)
            local profile = profiles[v.unit_uuid]
            v.player_name = profile and profile.name
            v.player = profile and profile.character_id
            local name = v.buff_template_name or names and v.buff_template_id and names[v.buff_template_id]
            local template = name and templates[name]
            local category = template and template.buff_category
            v.template_name, v.buff_category = name or "Unknown", category
            v.class_name, v.icon = template and template.class_name, template and template.icon
            local parent_id = v.optional_parent_buff_id
            local parent_name = v.parent_buff_template_name or names and parent_id and names[parent_id]
            v.parent_template_name = parent_name or parent_id and "Unknown"
            local parent = parent_name and templates[parent_name]
            if parent then
                v.parent_buff_category = parent.buff_category
                v.parent_class_name, v.parent_icon = parent.class_name, parent.icon
            end
            local talent_id = v.from_talent_id
            local talent_name = v.from_talent_name
            local explicit_talent = talent_name ~= nil or talent_id ~= nil and talent_id ~= 1 -- 1 is "n/a".
            local item, talent
            if explicit_talent then
                talent_name = talent_name or talent_names and talent_names[talent_id]
                talent = talent_name and talent_sources[talent_name]
            else
                local items = player_items[v.unit_uuid]
                item = items and items.unique[name]
                local slot_id = v.optional_item_slot_id
                if item ~= nil and slot_id ~= nil then
                    local slot = slot_names and slot_names[slot_id]
                    if slot ~= "none" then
                        local by_slot = items.slots[slot]
                        -- An explicit slot rules out a guess from another slot.
                        item = by_slot and by_slot[name] or false
                    end
                end
                if item == nil and name then talent = talents[name] end
            end
            if item then
                v.source_category, v.source_sub_category = item.item_type, item.type
                v.source_item_name, v.source_name, v.source_icon = item.item_display_name, item.display_name, item.icon
            elseif explicit_talent or item ~= false and (talent or category == "talents") then
                v.source_category, v.source_sub_category = "Talent", "Talent"
                v.source_item_name = "N.a."
                v.source_name = talent and talent.display_name or talent_name or "Unknown"
                v.source_icon = talent and talent.icon or nil
            else
                v.source_category, v.source_sub_category = "Generic", "Generic"
                v.source_item_name, v.source_name, v.source_icon = "Unknown", "Unknown", "Unknown"
            end
            v.buff_template_id, v.optional_lerp_value, v.optional_parent_buff_id = nil, nil, nil
            v.buff_template_name, v.parent_buff_template_name, v.from_talent_name = nil, nil, nil
            v.optional_item_slot_id, v.player_unit_uuid, v.unit_position, v.activation_frame = nil, nil, nil, nil
        end)
    end):next(function() data:complete_dataset() end)
end

local function player_buff_uptime(data)
    local source = data.datasources.PlayerBuffUptime
    local prefix = source and #source or 0
    return data:run_builtin(function(data, must_yield)
        local function positive_finite(value)
            return type(value) == "number" and value > 0 and value < math.huge
        end
        local function nonempty(value)
            return type(value) == "string" and value ~= ""
        end
        local players = {}
        for i = 1, prefix do
            if must_yield() then coroutine.yield() end
            local block = source[i]
            if block.kind == "block" and nonempty(block.player) and positive_finite(block.observed_seconds) then
                local player = players[block.player]
                if not player then
                    player = {observed = 0, buffs = {}}
                    players[block.player] = player
                end
                player.observed = player.observed + block.observed_seconds
                if nonempty(block.player_name) then player.name = block.player_name end
                for template_name, histogram in pairs(block.buffs) do
                    if must_yield() then coroutine.yield() end
                    local totals = player.buffs[template_name]
                    for key, seconds in pairs(histogram) do
                        if must_yield() then coroutine.yield() end
                        local level = tonumber(key)
                        if level and level > 0 and level % 1 == 0 and positive_finite(seconds) then
                            if not totals then
                                totals = {highest = 0}
                                player.buffs[template_name] = totals
                            end
                            totals[level] = (totals[level] or 0) + seconds
                            if level > totals.highest then totals.highest = level end
                        end
                    end
                end
            end
        end
        local lookups, output = data.lookup_proxies, data.dataset
        local templates, talents, activity_types = lookups.BuffTemplates, lookups.buff_to_talent, lookups.buff_activity_types
        if next(players) and lookups.MasterItems then
            local categories
            local function record(name, category)
                local previous = categories[name]
                categories[name] = (previous == nil or previous == category) and category or false
            end
            local function add(buff, item)
                local category = buff_item_types[item.item_type]
                if not category then return end
                record(buff.name, category)
                if buff.child_buff_template then record(buff.child_buff_template, category) end
            end
            for _, profile in pairs(data.datasources.PlayerProfiles or {}) do
                if must_yield() then coroutine.yield() end
                local player = players[profile.character_id]
                if player and profile.loadout then
                    categories = player.item_categories or {}
                    player.item_categories = categories
                    for _, slot_name in ipairs(buff_item_slots) do
                        local slot = profile.loadout[slot_name]
                        local item = slot and slot.__master_item
                        if item then
                            visit_item_buffs(lookups, item, item.perks, add)
                            visit_item_buffs(lookups, item, item.traits, add)
                        end
                    end
                end
            end
        end
        for id, player in pairs(players) do
            if must_yield() then coroutine.yield() end
            for name, bins in pairs(player.buffs) do
                local template = templates and templates[name]
                local label = template and template.display_title
                if not nonempty(label) then label = template and template.title end
                if not nonempty(label) then label = name:gsub("_", " ") end
                local gear = player.item_categories and player.item_categories[name]
                local talent = (talents and talents[name]) or (template and template.buff_category == "talents")
                local activity_type = activity_types and activity_types[name] or "unknown"
                -- Uptime merges same-template stacks; conflicting sources cannot be split afterwards.
                local category = gear == nil and talent and "Talent" or gear and not talent and gear or "Generic"
                local active = 0
                for level = bins.highest, 1, -1 do
                    if must_yield() then coroutine.yield() end
                    active = active + (bins[level] or 0)
                    output[#output + 1] = {
                        player = id, player_name = player.name, template_name = name, buff_label = label,
                        source_category = category,
                        buff_activity_type = activity_type,
                        stack_level = level, active_seconds = active, observed_seconds = player.observed,
                        uptime = math.min(active / player.observed, 1),
                    }
                end
            end
        end
    end):next(function() data:complete_dataset() end)
end

dataset_templates = {
    attack_reports = {
        name = "mloc_dataset_attack_reports",
        dataset_function = attack_reports,
        hp_estimation_revision = 3,
        uses_minion_categories = true,
        uses_damage_categories = true,
        required_datasources = {
            "AttackReportManager",
            "ClientAttackWounds",
            "UnitSpawnerManager",
            "PlayerProfiles",
        },
        legend = {
            attacker_player = "player",
            defender_player = "player",
            attacker_is_local_player = "number",
            defender_is_local_player = "number",
            defender_state = "string",
            defender_state_source = "string",
            defender_state_category = "string",
            damage_efficiency = "string",
            weakspot_hit = "number",
            defender_faction = "string",
            attack_result = "string",
            defender_name = "string",
            attacker_name = "string",
            damage_category = "string",
            time = "number",
            defender_attack_type = "string",
            defender_armor_type = "string",
            defender_type = "string",
            attacker_type = "string",
            critical_hit = "number",
            attacker_faction = "string",
            damage_profile_name = "string",
            attacker_attack_type = "string",
            killed = "number",
            damage = "number",
            attack_type = "string",
            defender_max_health = "number",
            health_damage = "number",
            estimated_health_damage = "number",
            estimated_health_damage_source = "string",
            reported_only_kill = "number",
            reported_hit = "number",
            reported_critical_hit = "number",
            reported_weakspot_hit = "number",
            attacker_class = "string",
            defender_class = "string",
            attacker_armor_type = "string",
        },
    },
    player_status = {
        name = "mloc_dataset_player_status",
        dataset_function = player_status,
        required_datasources = {
            "PlayerUnitStatus",
            "PlayerProfiles",
        },
        legend = {
            player_name = "string",
            player = "player",
            state_category = "string",
            state_name = "string",
            previous_state_name = "string",
            time = "number",
            state_entries = "number",
            observed_state_seconds = "number",
        },
    },
    player_interactions = {
        name = "mloc_dataset_player_interactions",
        dataset_function = player_interactions,
        required_datasources = {
            "InteracteeSystem",
            "UnitSpawnerManager",
            "PlayerProfiles",
        },
        legend = {
            interactor_name = "string",
            interactee_name = "string",
            interactor_player = "player",
            interactee_player = "player",
            interaction_category = "string",
            interaction_type = "string",
            event = "string",
            result = "string",
            time = "number",
        }
    },
    tagging = {
        name = "mloc_dataset_tagging",
        label = "Tagging",
        dataset_function = tagging,
        uses_minion_categories = true,
        required_datasources = {
            "SmartTagSystem",
            "UnitSpawnerManager",
            "PlayerProfiles",
        },
        legend = {
            player_name = "string",
            player = "player",
            target_name = "string",
            target_type = "string",
            target_class = "string",
            target_kind = "string",
            event = "string",
            tag_type = "string",
            tags_placed = "number",
            tag_replies_received = "number",
            replier_player = "player",
            replier_name = "string",
            reply_name = "string",
            reason = "string",
            time = "number",
            tag_id = "number",
        }
    },
    player_suppression = {
        name = "mloc_dataset_player_supression",
        dataset_function = player_suppression,
        required_datasources = {
            "PlayerUnitMoodExtension",
            "PlayerProfiles",
        },
        legend = {
            player_name = "string",
            player = "player",
            suppression_type = "string",
            suppression_severity = "string",
            suppression_source = "string",
            time = "number",
        }
    },
    blocked_attacks = {
        name = "mloc_dataset_blocked_attacks",
        dataset_function = blocked_attacks,
        uses_minion_categories = true,
        required_datasources = {
            "PlayerBlockedAttacks",
            "UnitSpawnerManager",
            "PlayerProfiles",
        },
        legend = {
            player_name = "string",
            player = "player",
            block_outcome = "string",
            attack_type = "string",
            enemy_name = "string",
            enemy_attack_type = "string",
            enemy_faction = "string",
            enemy_type = "string",
            enemy_class = "string",
            enemy_armor_type = "string",
            weapon_template_name = "string",
            time = "number",
        }
    },
    slot_events = {
        name = "mloc_dataset_slot_events",
        dataset_function = slots,
        required_datasources = {
            "VisualLoadoutSystem",
            "PlayerProfiles",
        },
        legend = {
            player_name = "string",
            player = "player",
            event = "string",
            slot_name = "string",
            slot_changes = "number",
            observed_slot_seconds = "number",
            time = "number",
        }
    },
    player_abilities = {
        name = "mloc_dataset_player_abilities",
        dataset_function = player_abilities,
        required_datasources = {
            "PlayerAbilities",
            "PlayerProfiles",
        },
        legend = {
            player_name = "string",
            player = "player",
            ability_type = "string",
            charge_delta = "number",
            event_type = "string",
            time = "number",
        }
    },
    player_ability_preview = {
        name = "mloc_dataset_player_ability_preview",
        dataset_function = player_ability_preview,
        uses_game_build = true,
        required_datasources = {"PlayerAbilities", "PlayerAbilityCoverage", "PlayerProfiles"},
        legend = {
            player = "player",
            player_name = "string",
            ability_type = "string",
            ability_name = "string",
            ability_label = "string",
            use_variant = "string",
            observed_uses = "number",
            charges_spent = "number",
            legacy_ability_events = "number",
            capture_source = "string",
            evidence_kind = "string",
            action_name = "string",
            previous_action_name = "string",
            skull_order_mode = "string",
            detector_template = "string",
            time = "number",
        },
    },
    player_buffs = {
        name = "mloc_dataset_player_buffs",
        dataset_function = player_buffs,
        uses_game_build = true,
        uses_master_items = true,
        required_datasources = {
            "PlayerBuffExtension",
            "UnitSpawnerManager",
            "PlayerProfiles",
        },
        legend = {
            player_name = "string",
            player = "player",
            template_name = "string",
            buff_category = "string",
            class_name = "string",
            icon = "string",
            parent_template_name = "string",
            parent_buff_category = "string",
            parent_class_name = "string",
            parent_icon = "string",
            source_category = "string",
            source_sub_category = "string",
            source_item_name = "string",
            source_icon = "string",
            source_name = "string",
            event = "string",
            time = "number",
        }
    },
    player_buff_uptime = {
        name = "mloc_dataset_player_buff_uptime",
        dataset_function = player_buff_uptime,
        uses_game_build = true,
        uses_master_items = true,
        required_datasources = {"PlayerBuffUptime", "PlayerProfiles"},
        legend = {
            player = "player",
            player_name = "string",
            template_name = "string",
            buff_label = "string",
            source_category = "string",
            buff_activity_type = "string",
            stack_level = "number",
            active_seconds = "number",
            observed_seconds = "number",
            uptime = "number",
        },
    },
}

return dataset_templates