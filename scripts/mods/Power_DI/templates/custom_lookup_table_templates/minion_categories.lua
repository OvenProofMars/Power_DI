local Breeds = require("scripts/settings/breed/breeds")
local Breed = require("scripts/utilities/breed")
local UiSettings = require("scripts/settings/ui/ui_settings")
local AchievementBreedGroups = require("scripts/settings/achievements/achievement_breed_groups")

local RANGED = "loc_contract_task_weapon_type_ranged"
local MELEE = "loc_contract_task_weapon_type_melee"
local HORDE = "mloc_horde"
local ELITE = "mloc_elite"
local NA = "mloc_n_a"
local EMPTY_TAGS = {}

local faction_labels = {
    renegade = "loc_contract_task_enemy_type_traitor",
    cultist = "loc_contract_task_enemy_type_cultist",
    chaos = "mloc_chaos_faction",
    imperium = "mloc_imperium_faction",
}
local group_label_overrides = {
    flamer = "mloc_flamer",
    grenadier = "mloc_bomber",
    berzerker = "mloc_rager",
    gunner = "mloc_gunner",
    shocktrooper = "mloc_gunner",
    renegade_plasma_gunner = "mloc_gunner",
    renegade_executor = "mloc_mauler",
    renegade_netgunner = "mloc_trapper",
    renegade_sniper = "mloc_sniper",
    chaos_hound = "mloc_hound",
    chaos_poxwalker_bomber = "mloc_burster",
}

local function nonempty_string(value)
    if type(value) == "string" and value ~= "" then
        return value
    end
end

local function humanize(value)
    return (value:gsub("_", " "))
end

local function metadata_label(value, labels)
    value = nonempty_string(value)
    return value and (labels[value] or humanize(value)) or NA
end

local function has_suffix(value, pattern)
    return type(value) == "string" and value:match(pattern) ~= nil
end

local function player_category(display_name)
    return {
        attack_type = "mloc_player",
        faction = "mloc_imperium_faction",
        type = "mloc_player",
        class = "mloc_player",
        display_name = display_name,
        armor_type = "mloc_toughness",
    }
end

local function attack_type(breed, tags)
    if tags.ritualist then
        return "mloc_none"
    end

    local power_level_type = breed.power_level_type
    local power_levels = type(power_level_type) == "table" and power_level_type
    local game_object_type = breed.game_object_type
    if breed.ranged or tags.far or tags.close or (power_levels and power_levels.ranged)
        or has_suffix(game_object_type, "_ranged$") then
        return RANGED
    elseif tags.melee or (power_levels and power_levels.melee)
        or has_suffix(power_level_type, "_melee$") or has_suffix(game_object_type, "_melee$")
        or game_object_type == "minion_chaos_hound" or game_object_type == "minion_cultist_mutant" then
        return MELEE
    end
    return NA
end

local function enemy_type(breed, tags)
    local native_type = Breed.enemy_type(breed)
    if breed.is_boss or native_type == "monster" or native_type == "captain" then
        return "mloc_monstrosity"
    elseif native_type == "elite" then
        return ELITE
    elseif native_type == "special" then
        return "mloc_specialist"
    elseif tags.horde or tags.roamer or tags.ritualist then
        return HORDE
    end
    return "mloc_8_minion"
end

local function enemy_class(group_label, tags, game_object_type, attack, category, display_name)
    if group_label then
        return group_label
    elseif tags.sniper then
        return "mloc_sniper"
    elseif tags.bomber then
        return "mloc_burster"
    elseif game_object_type == "minion_chaos_hound" then
        return "mloc_hound"
    elseif game_object_type == "minion_netgunner" then
        return "mloc_trapper"
    elseif has_suffix(game_object_type, "_flamer$") then
        return "mloc_flamer"
    elseif category == ELITE and attack == RANGED and not tags.ogryn then
        return "mloc_gunner"
    elseif category == HORDE then
        if tags.roamer then
            if tags.close then
                return "mloc_stalker"
            elseif attack == RANGED then
                return "mloc_shooter"
            elseif tags.melee and not tags.vanguard then
                return "mloc_bruiser"
            end
        end
        if tags.horde or tags.ritualist then
            return "mloc_basic"
        end
    end
    return display_name
end

local function build_minion_categories(breeds)
    local group_labels = {}
    for _, group in ipairs(AchievementBreedGroups.special_and_elite_breed_lookup) do
        group_labels[group.name] = group_label_overrides[group.name] or nonempty_string(group.title_local_variable)
    end

    local categories = {}
    for name, breed in pairs(breeds) do
        local tags = breed.tags or EMPTY_TAGS
        if Breed.is_player(breed) then
            categories[name] = player_category()
        elseif Breed.is_minion(breed) or (Breed.is_living_prop(breed) and tags.minion) then
            local display_name = nonempty_string(breed.display_name)
            if not display_name or display_name == "loc_breed_display_name_undefined" then
                display_name = humanize(name)
            end

            local faction = nonempty_string(breed.sub_faction_name) or breed.faction_name
            local attack = attack_type(breed, tags)
            local category = enemy_type(breed, tags)
            categories[name] = {
                attack_type = attack,
                faction = metadata_label(faction, faction_labels),
                type = category,
                class = enemy_class(group_labels[breed.achievement_breed_group], tags, breed.game_object_type,
                    attack, category, display_name),
                display_name = display_name,
                armor_type = metadata_label(breed.armor_type, UiSettings.weapon_stats_armor_types),
            }
        end
    end
    categories.player = player_category("mloc_player")
    return categories
end

return build_minion_categories(Breeds)
