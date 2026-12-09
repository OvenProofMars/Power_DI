local DamageProfiles = require("scripts/settings/damage/damage_profile_templates")
local WeaponTemplates = require("scripts/settings/equipment/weapon_templates/weapon_templates")
local Archetypes = require("scripts/settings/archetype/archetypes")
local AbilityTemplates = require("scripts/settings/ability/ability_templates/ability_templates")
local LungeTemplates = require("scripts/settings/lunge/lunge_templates")
local PlayerProjectiles = require("scripts/settings/projectile/player_projectile_templates")
local Breeds = require("scripts/settings/breed/breeds")
local Breed = require("scripts/utilities/breed")
local BreedActions = require("scripts/settings/breed/breed_actions")
local BreedShootTemplates = require("scripts/settings/breed/breed_shoot_templates")
local BuffTemplates = require("scripts/settings/buff/buff_templates")

local MELEE = "mloc_1_melee_weapon_damage"
local RANGED = "mloc_2_ranged_weapon_damage"
local BLITZ = "mloc_3_blitz_damage"
local COMBAT_ABILITY = "mloc_4_combat_ability_damage"
local DEBUFF = "mloc_5_debuff_damage"
local ENVIRONMENTAL = "mloc_6_environmental_damage"
local OTHER = "mloc_7_other_damage"
local COMPANION = "mloc_9_companion"

-- Higher ranks win; retain both categories when weapon uses disagree at one rank.
local GENERIC = 9
local ABILITY_SLOT = 8
local COMPANION_ACTION = 7
local WEAPON_CHANNEL = 6
local BUFF = 5
local GRENADE = 4
local WEAPON_ACTION = 3
local WEAPON_KEYWORD = 2
local WORLD = 1
local EMPTY = {}

local exceptions = {
    -- Historical keys, no longer linked by the active weapon actions.
    force_staff_demolition_default = RANGED,
    force_staff_demolition_close = RANGED,
    plasma_demolition = RANGED,
    powersword_explosion = MELEE, -- Close blast from the overheat-lockout blessing.
    -- Pounce logic selects the profile, including variants on the target.
    adamant_companion_pounce = COMPANION,
    adamant_companion_human_pounce = COMPANION,
    adamant_companion_ogryn_pounce = COMPANION,
    adamant_companion_monster_pounce = COMPANION,
    adamant_companion_initial_pounce = COMPANION,
    adamant_companion_no_damage_pounce = COMPANION,
    psyker_heavy_swings_shock = BLITZ,
    psyker_smite_kill = BLITZ,
    psyker_protectorate_channel_chain_lightning_activated = BLITZ,
    psyker_protectorate_spread_chain_lightning_interval = BLITZ,
    psyker_protectorate_chain_lighting = BLITZ,
    psyker_throwing_knives_psychic_fortress = BLITZ,
    broker_missile_launcher_explosion = BLITZ,
    broker_missile_launcher_explosion_close = BLITZ,
    broker_missile_launcher_impact = BLITZ,
    missile_launcher_knockback = BLITZ,
    broker_vultures_mark_aoe_stagger = BLITZ,
    -- Whistle and deployable expiry blasts are selected by callbacks.
    close_whistle_explosion = BLITZ,
    whistle_explosion = BLITZ,
    shock_mine_self_destruct = BLITZ, -- Also used by Nuncio-Aquila; Blitz wins the slot tie.
    -- Cryptic Force Field is slotted as a Blitz; its secondary hits are selected in code.
    force_field_explosion_damage = BLITZ,
    force_field_chain_jump_damage = BLITZ,
    cryptic_arc_chain_lightning_link_damage = BLITZ,
    broker_punk_rage_shout = COMBAT_ABILITY,
    broker_stimm_field = COMBAT_ABILITY,
    broker_stimm_field_close = COMBAT_ABILITY,
    companion_servo_skull_flamer = COMBAT_ABILITY, -- Purgator Servoskull active ability
    cryptic_discharge_shock_damage = COMBAT_ABILITY,
    cryptic_discharge_weapon_shock = COMBAT_ABILITY,
    discharge_chain_jump_damage = COMBAT_ABILITY,
    cryptic_discharge_explosion = COMBAT_ABILITY,
    cryptic_discharge_weapon_malfunction_explosion = COMBAT_ABILITY,
    shockmaul_stun_interval_damage = DEBUFF,
    shockmaul_shield_stun_interval_damage = DEBUFF,
    dauntless_whip_electrocution = DEBUFF,
    -- Status ticks and toxin death procs execute damage from buff callbacks.
    cryptic_arc_grenade_shock_damage = DEBUFF,
    cryptic_arc_shock_damage = DEBUFF,
    powermaul_p2_stun_interval = DEBUFF,
    powermaul_p2_stun_interval_basic = DEBUFF,
    primer_explosion = DEBUFF,
    primer_explosion_close = DEBUFF,
    psyker_stun = DEBUFF,
    shock_grenade_stun_interval = DEBUFF,
    cryptic_corruption_resistance_doom_tick = OTHER,
    cryptic_overload_keystone_debuff_explosion = OTHER,
}

-- Table references apply to every registry key sharing that object. Exact names
-- (including resolved copies) only apply to the key they identify.
local evidence = {}
for _, profile in pairs(DamageProfiles) do
    evidence[profile] = true
end

local function mark(key, rank, category)
    local ranks = evidence[key]
    if not ranks or ranks == true then
        ranks = {}
        evidence[key] = ranks
    end
    if rank > (ranks[category] or 0) then
        ranks[category] = rank
    end
end

local function mark_profile_reference(value, rank, category)
    if type(value) == "table" then
        if evidence[value] then
            mark(value, rank, category)
            return true
        end
        value = rawget(value, "name")
    end
    if type(value) == "string" and rawget(DamageProfiles, value) then
        mark(value, rank, category)
        return true
    end
    return false
end

local function walk_settings(root, seen, rank, category, include_shotshells)
    if seen[root] then return end
    seen[root] = true
    if evidence[root] then
        mark(root, rank, category)
        return
    end
    for key, value in pairs(root) do
        local value_type = type(value)
        if (value_type == "table" or value_type == "string")
            and (include_shotshells or (key ~= "shotshell" and key ~= "shotshell_special")) then
            local profile_field = type(key) == "string"
                and (key:find("damage_profile", 1, true) or key == "damage_template")
            if not (profile_field and mark_profile_reference(value, rank, category)) and value_type == "table" then
                walk_settings(value, seen, rank, category, include_shotshells)
            end
        end
    end
end

local visited = {}
local pellet_visited = {}
local function walk(root, rank, category, include_shotshells)
    if type(root) ~= "table" then return end
    local visits = include_shotshells and pellet_visited or visited
    local by_category = visits[rank]
    if not by_category then
        by_category = {}
        visits[rank] = by_category
    end
    local seen = by_category[category]
    if not seen then
        seen = {}
        by_category[category] = seen
    end
    walk_settings(root, seen, rank, category, include_shotshells)
end

local function mark_channel_buff(buff_name, rank, category)
    local buff = buff_name and rawget(BuffTemplates, buff_name)
    if buff then
        mark_profile_reference(buff.interval_attack_damage_profile, rank, category)
    end
end

local function mark_channel(action, rank, category)
    if action.kind == "chain_lightning" then
        -- This interval is the channel's repeated hit, not a status effect it applies.
        mark_channel_buff(action.target_buff, rank, category)
        mark_channel_buff(action.improved_target_buff, rank, category)
    end
end

local function weapon_keyword_category(keywords)
    local category
    for _, keyword in ipairs(keywords or EMPTY) do
        if keyword == "grenade" then return BLITZ end
        if keyword == "ranged" then
            category = RANGED
        elseif keyword == "melee" and not category then
            category = MELEE
        end
    end
    return category
end

local function weapon_action_category(action)
    local attack_type = action.attack_type
    if attack_type == "melee" then return MELEE end
    if attack_type == "ranged" then return RANGED end

    local kind = action.kind
    if kind == "sweep" or kind == "push" or kind == "melee_explosive" then return MELEE end
    if kind == "flamer_gas" or kind == "flamer_gas_burst" or kind == "spawn_projectile"
        or (kind and kind:sub(1, 6) == "shoot_") then
        return RANGED
    end
end

local function walk_action(action, rank, category, ability_tweak)
    local kind = action.kind
    -- Other firing actions can carry shotshell settings they never read.
    walk(action, rank, category, kind == "shoot_pellets")

    local lunge_params
    if kind == "lunge_start_and_wait_for_end" then
        lunge_params = action.lunge_state_params
    elseif kind == "character_state_change" and action.state_name == "lunging" then
        -- The ability's tweak data replaces, rather than merges with, the action defaults.
        lunge_params = ability_tweak and next(ability_tweak) and ability_tweak or action.state_params
    end
    local name = lunge_params and lunge_params.lunge_template_name
    if name then
        walk(rawget(LungeTemplates, name), rank, category)
    end
end

local function walk_weapon_action(weapon, action, rank, category)
    walk_action(action, rank, category)
    if action.kind == "spawn_projectile" and not action.projectile_template and not action.projectile_template_func then
        walk(weapon.projectile_template, rank, category)
    end
end

for _, weapon in pairs(WeaponTemplates) do
    local keyword_category = weapon_keyword_category(weapon.keywords)
    if keyword_category then
        local rank = keyword_category == BLITZ and GRENADE or WEAPON_KEYWORD
        walk(weapon.weapon_special_tweak_data, rank, keyword_category)
    end
    for _, action in pairs(weapon.actions or EMPTY) do
        if not (action.ability_type_func and action.override_origin_slot_func) then
            local action_category = keyword_category ~= BLITZ and weapon_action_category(action)
            local category = action_category or keyword_category
            if category then
                local rank = category == BLITZ and GRENADE or action_category and WEAPON_ACTION or WEAPON_KEYWORD
                walk_weapon_action(weapon, action, rank, category)
                mark_channel(action, WEAPON_CHANNEL, category)
            end
        end
    end
end

local projectile_items = {}
for _, projectile in pairs(PlayerProjectiles) do
    local item_name = projectile.item_name
    if item_name and item_name ~= "" then
        local projectiles = projectile_items[item_name]
        if not projectiles then
            projectiles = {}
            projectile_items[item_name] = projectiles
        end
        projectiles[#projectiles + 1] = projectile
    end
end

local slot_categories = {
    slot_grenade_ability = BLITZ,
    slot_combat_ability = COMBAT_ABILITY,
}
local master_items = Managers.backend.interfaces.master_data:items_cache():get_cached()

local function walk_projectile_item(item_name, category)
    for _, projectile in ipairs(projectile_items[item_name] or EMPTY) do
        walk(projectile, ABILITY_SLOT, category)
    end
end

local function walk_slotted_talent(talents, talent_name, target_slot)
    local category = slot_categories[target_slot]
    local talent = category and talents[talent_name]
    local player_ability = talent and talent.player_ability
    local ability = player_ability and player_ability.ability
    if not ability then return end

    local ability_tweak = ability.ability_template_tweak_data
    walk(ability_tweak, ABILITY_SLOT, category)
    local template = ability.ability_template and rawget(AbilityTemplates, ability.ability_template)
    if template then
        for _, action in pairs(template.actions or EMPTY) do
            walk_action(action, ABILITY_SLOT, category, ability_tweak)
            mark_channel(action, ABILITY_SLOT, category)
        end
    end
    local item_name = ability.inventory_item_name
    walk_projectile_item(item_name, category)
    walk_projectile_item(ability.inventory_item_reference, category)

    local item = master_items and item_name and master_items[item_name]
    local weapon = item and item.weapon_template and WeaponTemplates[item.weapon_template]
    if weapon then
        walk(weapon.weapon_special_tweak_data, ABILITY_SLOT, category)
        for _, action in pairs(weapon.actions or EMPTY) do
            walk_weapon_action(weapon, action, ABILITY_SLOT, category)
            mark_channel(action, ABILITY_SLOT, category)
        end
    end
end

local function walk_base_talents(talents, base_talents)
    for talent_name, data in pairs(base_talents or EMPTY) do
        walk_slotted_talent(talents, talent_name, data.target_slot)
    end
end

local function walk_talent_layout(talents, path)
    if not path then return end
    local layout = require(path)
    for _, node in ipairs(layout.nodes or EMPTY) do
        if node.talent then
            if node.choices then
                for _, choice in pairs(node.choices) do
                    walk_slotted_talent(talents, node.talent, choice.target_slot or node.target_slot)
                end
            else
                walk_slotted_talent(talents, node.talent, node.target_slot)
            end
        end
    end
end

for _, archetype in pairs(Archetypes) do
    local talents = archetype.talents or EMPTY
    walk_base_talents(talents, archetype.base_talents)
    walk_base_talents(talents, archetype.conditional_base_talents)
    walk_talent_layout(talents, archetype.talent_layout_file_path)
    walk_talent_layout(talents, archetype.specialization_talent_layout_file_path)
end

for name, breed in pairs(Breeds) do
    local actions = BreedActions[breed.behavior_tree_name or name]
    if Breed.is_companion(breed) then
        walk(actions, COMPANION_ACTION, COMPANION)
    elseif Breed.is_minion(breed) or (Breed.is_living_prop(breed) and breed.tags and breed.tags.minion) then
        walk(actions, WORLD, ENVIRONMENTAL)
    end
    walk(breed.companion_pounce_setting, COMPANION_ACTION, COMPANION)
end
walk(BreedShootTemplates.companion_servo_skull_default, COMPANION_ACTION, COMPANION)
walk(BreedShootTemplates.companion_servo_skull_improved, COMPANION_ACTION, COMPANION)

local function walk_world_templates(templates)
    for _, template in pairs(templates) do
        walk(template, WORLD, ENVIRONMENTAL)
    end
end

walk_world_templates(require("scripts/settings/projectile/minion_projectile_templates"))
walk_world_templates(require("scripts/settings/damage/explosion_templates/minion_explosion_templates"))
walk_world_templates(require("scripts/settings/damage/explosion_templates/prop_explosion_templates"))
walk_world_templates(require("scripts/settings/damage/explosion_templates/expedition_explosion_templates"))

for _, buff in pairs(BuffTemplates) do
    mark_profile_reference(buff.damage_template, BUFF, DEBUFF)
    mark_profile_reference(buff.interval_attack_damage_profile, BUFF, DEBUFF)
end

local function mark_partition_keys(templates, rank, category)
    if not templates then return end
    for name in upairs(templates) do
        if rawget(DamageProfiles, name) then mark(name, rank, category) end
    end
end

-- These purpose-specific partitions supplement action evidence, not the roster.
local function mark_partition(partition, rank, category)
    local path = "scripts/settings/damage/damage_profiles/" .. partition .. "_damage_profile_templates"
    local templates = require(path)
    mark_partition_keys(templates.base_templates, rank, category)
    mark_partition_keys(templates.overrides, rank, category)
end

mark_partition("common", GENERIC, OTHER)
mark_partition("artillery", GENERIC, OTHER)
mark_partition("prop", WORLD, ENVIRONMENTAL)
mark_partition("minion", WORLD, ENVIRONMENTAL)
mark_partition("trap", WORLD, ENVIRONMENTAL)
mark_partition("spillway_wizard", WORLD, ENVIRONMENTAL)
mark_partition("buff", BUFF, DEBUFF)

local function best_evidence(ranks, preferred_weapon, best_rank, best_category)
    if type(ranks) == "table" then
        for category, rank in pairs(ranks) do
            local wins_tie = category == BLITZ or (best_category ~= BLITZ and category == preferred_weapon)
            if rank > best_rank or (rank == best_rank and wins_tie) then
                best_rank, best_category = rank, category
            end
        end
    end
    return best_rank, best_category
end

local damage_categories = {}
for name, profile in pairs(DamageProfiles) do
    local category = exceptions[name]
    if not category then
        local rank, fallback = 0, OTHER
        local ranged = profile.count_as_ranged_attack == true
        local melee = profile.melee_attack_strength ~= nil
        local preferred_weapon = not ranged and melee and MELEE or RANGED
        if profile.is_buff_damage == true then
            rank, fallback = BUFF, DEBUFF
        elseif ranged or melee then
            fallback = preferred_weapon
        end
        local identity_rank, identity_category = best_evidence(evidence[profile], preferred_weapon, rank, fallback)
        local _, final_category = best_evidence(evidence[name], preferred_weapon, identity_rank, identity_category)
        category = final_category
    end
    damage_categories[name] = category
end

return damage_categories