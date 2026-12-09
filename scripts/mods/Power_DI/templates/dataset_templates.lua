local ItemUtils = require("scripts/utilities/items")
local mod = get_mod("Power_DI")

local dataset_templates

local attack_reports = function(data)
    local UnitSpawnerManager = data.datasource_proxies.UnitSpawnerManager
    local PlayerProfiles = {}
    local minion_categories = data.lookup_proxies.minion_categories
    local damage_categories = data.lookup_proxies.damage_categories
    local is_local_session = data.session_id == "local"
    return data:append_dataset("AttackReportManager")
    :next(
        function()
            return data:iterate_datasource("PlayerProfiles",
            function(k,v)
                PlayerProfiles[k] = v
            end
        )
        end
    )
    :next(
        function()
            return data:iterate_dataset(
                function(k,v)
                    local attacking_unit_uuid = v.attacking_unit_uuid
                    local attacker_lookup = UnitSpawnerManager[attacking_unit_uuid]
                    if attacker_lookup then
                        local attacker_name = attacker_lookup.unit_name
                        local attacker_template_name = attacker_lookup.unit_template_name
                        local is_player = attacker_template_name == "player_character"
                        local lookup_value = is_player and "player" or attacker_name
                        local lookup = minion_categories[lookup_value]
                        if lookup then
                            v.attacker_attack_type = lookup.attack_type
                            v.attacker_faction = lookup.faction
                            v.attacker_type = lookup.type
                            v.attacker_class = lookup.class
                            v.attacker_armor_type = lookup.armor_type
                            v.attacker_name = lookup.display_name
                        else
                            --print(lookup_value)
                        end
                        if is_player then
                            local player_profile = PlayerProfiles[attacking_unit_uuid]
                            v.attacker_player = player_profile and player_profile.character_id
                            v.attacker_name = player_profile and player_profile.name
                        end
                    end
                    local defending_unit_uuid = v.attacked_unit_uuid
                    local defender_lookup = UnitSpawnerManager[defending_unit_uuid]
                    if defender_lookup then
                        local defender_name = defender_lookup.unit_name
                        local defender_template_name = defender_lookup.unit_template_name

                        local is_player = defender_template_name == "player_character"
                        local lookup_value = is_player and "player" or defender_name
                        local lookup = minion_categories[lookup_value]
                        local defender_max_health = defender_lookup.max_health
                        
                        if lookup then
                            v.defender_attack_type = lookup.attack_type
                            v.defender_faction = lookup.faction
                            v.defender_type = lookup.type
                            v.defender_class = lookup.class
                            v.defender_armor_type = lookup.armor_type
                            v.defender_name = lookup.display_name
                            v.defender_max_health = defender_max_health
                        end

                        if is_player then
                            local player_profile = PlayerProfiles[defending_unit_uuid]
                            v.defender_player = player_profile and player_profile.character_id
                            v.defender_name = player_profile and player_profile.name
                        end

                        if v.attack_result == "died" then
                            v.killed = 1
                            local attacked_unit_damage_taken = v.attacked_unit_damage_taken
                            if defender_max_health and not is_local_session then
                                v.health_damage = defender_max_health - attacked_unit_damage_taken
                            elseif defender_max_health and is_local_session then
                                v.health_damage = defender_max_health - attacked_unit_damage_taken + v.damage
                            else
                                v.health_damage = 1
                            end
                        else
                            v.killed = 0
                            v.health_damage = v.damage
                        end
                    end
                    
                    local damage_profile_name = v.damage_profile_name
                    v.damage_category = damage_profile_name and (damage_categories[damage_profile_name] or "mloc_7_other_damage")
                    v.critical_hit = v.is_critical_strike and 1 or 0
                    v.is_critical_strike = nil
                    v.weakspot_hit = v.hit_weakspot and 1 or 0
                    v.hit_weakspot = nil
                    v.attack_direction = nil
                    v.hit_world_position = nil
                    v.attacked_unit_uuid = nil
                    v.attacked_unit_position = nil
                    v.attacking_unit_uuid = nil
                    v.attacking_unit_position = nil
                    --v.attacked_unit_damage_taken = nil 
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

local player_status = function(data)
    local PlayerProfiles = {}
    local player_state_categories = data.lookup_proxies.player_state_categories
    return data:append_dataset("PlayerUnitStatus")
    :next(
        function()
            return data:iterate_datasource("PlayerProfiles",
            function(k,v)
                PlayerProfiles[k] = v
            end
        )
        end
    )
    :next(
        function()
            return data:iterate_dataset(
                function(k,v)
                    local player_profile_lookup = PlayerProfiles[v.player_unit_uuid]
                    v.player_name = player_profile_lookup and player_profile_lookup.name
                    v.player = player_profile_lookup and player_profile_lookup.character_id
                    
                    local state_name = v.state_name
                    v.state_category = player_state_categories[state_name] or "mloc_other"
                    v.state_name = string.gsub(state_name,"_", " ")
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
                local interaction_type = v.interaction_type and string.gsub(v.interaction_type,"_"," ")
                v.interactor_name = interactor_profile_lookup and interactor_profile_lookup.name
                v.interactor_player = interactor_profile_lookup and interactor_profile_lookup.character_id

                local interactee_unit_uuid = v.interactee_unit_uuid
                local interactee_lookup = UnitSpawnerManager[interactee_unit_uuid]
                if interactee_lookup then
                    local interactee_player_profile_lookup = PlayerProfiles[interactee_unit_uuid]
                    if interactee_player_profile_lookup then
                        v.interactee_name = interactee_player_profile_lookup.name
                        v.interactee_player = interactee_player_profile_lookup.character_id
                    else
                        local unit_name = interactee_lookup.unit_name
                        v.interactee_name = unit_name and string.gsub(unit_name,"_"," ")
                    end
                else
                    v.interactee_name = interaction_type or "Level unit"
                end
                v.interaction_type = interaction_type

                v.interactor_unit_uuid = nil
                v.interactor_unit_position = nil
                v.interactor_unit_uuid = nil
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
                
                v.tagger_unit_uuid = nil
                v.tagger_unit_position = nil

                local target_lookup = UnitSpawnerManager[v.target_unit_uuid]
                if target_lookup then
                    local unit_name = target_lookup.unit_name
                    local minion_lookup = unit_name and minion_categories[unit_name]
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
                    v.target_name = "Level unit"
                    v.target_type = "Level unit"
                    v.target_class = "Level unit"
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
    local PlayerProfiles = {}
    return data:append_dataset("VisualLoadoutSystem")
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

                local event = v.event
                v.event = event and string.gsub(event,"_"," ")
                local slot_name = v.slot_name
                v.slot_name = slot_name and string.gsub(slot_name,"_"," ")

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
                if v.charge_delta > 0 then
                    event_type = "mloc_ability_charge_gained"
                elseif v.charge_delta < 0 then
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

local player_buffs = function(data)
    local profiles, player_items = {}, {}
    local slots = {"slot_primary", "slot_secondary", "slot_attachment_1", "slot_attachment_2", "slot_attachment_3"}
    local types = {WEAPON_MELEE = "mloc_melee_weapon", WEAPON_RANGED = "mloc_ranged_weapon", GADGET = "mloc_curio"}
    local master_items = data.lookup_proxies.MasterItems
    if not master_items then
        local cache = Managers.backend.interfaces.master_data:items_cache()
        master_items = cache and cache:get_cached()
    end
    local traits = data.lookup_proxies.weapon_trait_templates
    local templates = data.lookup_proxies.BuffTemplates
    local talents = data.lookup_proxies.buff_to_talent
    local names = data.lookup_proxies.buff_templates
    return data:append_dataset("PlayerBuffExtension"):next(function()
        return data:iterate_datasource("PlayerProfiles", function(key, profile)
            profiles[key] = profile
            local items = {}
            player_items[key] = items
            for _, slot_name in ipairs(slots) do
                local slot = profile.loadout and profile.loadout[slot_name]
                local item = slot and slot.__master_item
                if item then
                    local function add(entries, kind)
                        for _, entry in ipairs(entries or {}) do
                            local definition = master_items and master_items[entry.id]
                            local trait = definition and definition.trait and traits[definition.trait]
                            local id = trait and trait.buffs and next(trait.buffs)
                            local buff = id and templates[id]
                            if buff and buff.name then
                                local display = kind == "Perk"
                                    and ItemUtils.trait_description(definition, entry.rarity, entry.value)
                                    or ItemUtils.display_name(definition)
                                if kind == "Perk" then display = string.gsub(display, "%%", " percent") end
                                local value = {item_type = types[item.item_type], item_display_name = item.display_name,
                                    type = kind, display_name = display, icon = definition.icon}
                                items[buff.name] = value
                                if buff.child_buff_template then items[buff.child_buff_template] = value end
                            end
                        end
                    end
                    add(item.perks, "Perk")
                    add(item.traits, "Blessing")
                end
            end
        end)
    end):next(function()
        return data:iterate_dataset(function(_, v)
            local profile = profiles[v.unit_uuid]
            v.player_name = profile and profile.name
            v.player = profile and profile.character_id
            local name = v.buff_template_id and names[v.buff_template_id]
            local template = name and templates[name]
            local category = template and template.buff_category
            v.template_name, v.buff_category = name, category
            v.class_name, v.icon = template and template.class_name, template and template.icon
            local parent_name = v.optional_parent_buff_id and names[v.optional_parent_buff_id]
            local parent = parent_name and templates[parent_name]
            if parent then
                v.parent_template_name, v.parent_buff_category = parent_name, parent.buff_category
                v.parent_class_name, v.parent_icon = parent.class_name, parent.icon
            end
            local items = player_items[v.unit_uuid]
            local item = items and name and items[name]
            local talent = name and talents[name]
            if item then
                v.source_category, v.source_sub_category = item.item_type, item.type
                v.source_item_name, v.source_name, v.source_icon = item.item_display_name, item.display_name, item.icon
            elseif talent then
                v.source_category, v.source_sub_category = "Talent", "Talent"
                v.source_item_name, v.source_name, v.source_icon = "N.a.", talent.display_name, talent.icon
            elseif category == "talents" then
                v.source_category, v.source_sub_category = "Talent", "Talent"
                v.source_item_name, v.source_name = "N.a.", "Unknown"
            else
                v.source_category, v.source_sub_category = "Generic", "Generic"
                v.source_item_name, v.source_name, v.source_icon = "Unknown", "Unknown", "Unknown"
            end
            v.buff_template_id, v.optional_lerp_value, v.optional_parent_buff_id = nil, nil, nil
            v.optional_item_slot_id, v.player_unit_uuid, v.unit_position, v.activation_frame = nil, nil, nil, nil
        end)
    end):next(function() data:complete_dataset() end)
end

dataset_templates = {
    attack_reports = {
        name = "mloc_dataset_attack_reports",
        dataset_function = attack_reports,
        uses_minion_categories = true,
        uses_damage_categories = true,
        required_datasources = {
            "AttackReportManager",
            "UnitSpawnerManager",
            "PlayerProfiles",
        },
        legend = {
            attacker_player = "player",
            defender_player = "player",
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
            event = "string",
            tag_type = "string",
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
    player_buffs = {
        name = "mloc_dataset_player_buffs",
        dataset_function = player_buffs,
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
}

return dataset_templates