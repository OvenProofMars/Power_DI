local fixture = dofile('tests/audit/fixture.lua')
local mod, Promise = fixture.mod, fixture.Promise
fixture.parse('modules/coroutine_manager.lua', 'modules/utilities.lua', 'modules/dataset_manager.lua',
    'modules/report_manager.lua', 'templates/dataset_templates.lua')
mod.settings.max_cycles = 1
fixture.install_capture_receivers()
Managers = {state = {}}
package.loaded['scripts/utilities/items'] = {trait_description = function() return 'perk' end, display_name = function() return 'trait' end}
local utilities = fixture.load('modules/utilities.lua')
local coroutines = fixture.load('modules/coroutine_manager.lua')
local datasets = fixture.load('modules/dataset_manager.lua')
local reports = fixture.load('modules/report_manager.lua')
local sources = fixture.load('modules/datasource_manager.lua')
local lookups = fixture.load('modules/lookup_manager.lua')
local api = fixture.load('modules/api_manager.lua')
local pdi = {promise = Promise, utilities = utilities, coroutine_manager = coroutines, dataset_manager = datasets,
    report_manager = reports, datasource_manager = sources, lookup_manager = lookups,
    debug = function() end, data = {save_data = {}}}
utilities.init(pdi); api.init(pdi); coroutines.init(pdi); sources.init(pdi)
mod.datasources.register_datasource({name = 'A'})
mod.datasources.register_datasource({name = 'B'})
datasets.init(pdi); reports.init(pdi)
local function pump(result)
    for _ = 1, 200 do
        fixture.pump(); coroutines.update(); fixture.pump()
        if result.done then return end
    end
    error('generation did not settle')
end
assert(not utilities.is_array(false))
assert(utilities.is_array({1, 2}) and not utilities.is_array({[1] = 1, [3] = 3}))
local worker = fixture.observe(coroutines.new(function() coroutine.yield(nil); return coroutine end))
coroutines.update(); fixture.pump(); assert(not worker.done)
coroutines.update(); fixture.pump(); assert(worker.done and worker.value == coroutine)
local template = {name = 'combined', required_datasources = {'A', 'B'}, legend = {}, dataset_function = function(data)
    return data:append_dataset('A'):next(function() return data:append_dataset('B') end):next(function() data:complete_dataset() end)
end}
datasets.register_dataset(template)
local function session(id, a, b)
    local value = {info = {session_id = id}, datasources = {A = a, B = b}}
    datasets.prepare_session(value); reports.prepare_session(value)
    return value
end
local a = session('a', {{x = 'A'}, {x = 'B'}}, {{x = 'C'}, {x = 'D'}})
local b = session('b', {{x = 'other'}}, {})
local first = fixture.observe(datasets.generate_dataset(a, template, false))
local second = fixture.observe(datasets.generate_dataset(b, template, true))
pump(first); pump(second)
assert(first.value[1][1].x == 'A' and first.value[1][4].x == 'D')
assert(second.value[1][1].x == 'other' and a.datasets.combined ~= b.datasets.combined)
assert(not a.dataset_template_hash_lookup.combined or a.dataset_revision_lookup.combined == 1)
local hit = fixture.observe(datasets.generate_dataset(a, template, false)); pump(hit); assert(hit.value[2])
datasets.invalidate_session(a); assert(not next(a.datasets) and not next(a.dataset_revision_lookup))
local failing = {name = 'failure', required_datasources = {'A'}, legend = {}, dataset_function = function(data)
    return data:iterate_datasource('A', function() error('transform failed') end):next(function() data:complete_dataset() end)
end}
datasets.register_dataset(failing)
local failed = fixture.observe(datasets.generate_dataset(a, failing, false)); pump(failed)
assert(failed.error and tostring(failed.error.error):find('transform failed', 1, true) and not a.datasets.failure)
local failed_report = fixture.observe(reports.generate_report(a, {
    id = 'failed-report', dataset_name = failing.name, columns = {}, rows = {}, values = {}, filters = {},
}, false))
pump(failed_report)
assert(failed_report.error and tostring(failed_report.error.error):find('transform failed', 1, true))
assert(not a.reports['failed-report'])
assert(not pcall(reports.register_report, {name = 42}))
assert(not pcall(reports.register_report, {name = ''}))
local new_template = {name = 'Duplicate'}
assert(reports.register_report({name = new_template.name}) and reports.register_report(new_template))
assert(reports.registered_reports.Duplicate == new_template)

local completed_then_failed = {name = 'completion failure', required_datasources = {'A'}, legend = {},
    dataset_function = function(data)
        return data:append_dataset('A'):next(function()
            data:complete_dataset()
            data:complete_dataset()
            return Promise.rejected('after completion')
        end)
    end}
datasets.register_dataset(completed_then_failed)
local bad_completion = fixture.observe(datasets.generate_dataset(a, completed_then_failed, false))
pump(bad_completion)
assert(bad_completion.error == 'after completion' and not a.datasets[completed_then_failed.name])

local legacy = {name = 'legacy', required_datasources = {'A'}, legend = {}, dataset_function = function(data)
    data:append_dataset('A'):next(function() data:complete_dataset() end)
end}
datasets.register_dataset(legacy)
local legacy_job = fixture.observe(datasets.generate_dataset(a, legacy, false)); pump(legacy_job)
assert(legacy_job.value[1][1].x == 'A')

local gate = Promise:new()
local delayed = {name = 'same name', required_datasources = {'A'}, legend = {}, dataset_function = function(data)
    return (data.force and gate or Promise.resolved()):next(function()
        return data:append_dataset('A')
    end):next(function()
        data.dataset[1].force = data.force
        data:complete_dataset()
    end)
end}
datasets.register_dataset(delayed)
local older = fixture.observe(datasets.generate_dataset(a, delayed, true))
local newer = fixture.observe(datasets.generate_dataset(a, delayed, false)); pump(newer)
gate:resolve()
pump(older)
assert(older.value[1][1].force and newer.value[1][1].force == false)
assert(a.datasets[delayed.name] == newer.value[1] and a.dataset_revision_lookup[delayed.name] == 1)


local pivot_data = {name = 'pivot', required_datasources = {'A'},
    legend = {health_damage = 'number', damage = 'number', attacker_name = 'string', group = 'string'},
    dataset_function = function(data)
        return data:append_dataset('A'):next(function() data:complete_dataset() end)
    end}
datasets.register_dataset(pivot_data)
local s = session('pivot', {
    {health_damage = 12, damage = 1, attacker_name = 'damage', group = 'one'},
    {health_damage = 2, damage = 12, attacker_name = 'damage', group = 'two'},
}, {})
local report = {id = 'r', dataset_name = 'pivot', columns = {'group'}, rows = {},
    filters = {'health_damage >= 10 and attacker_name = "damage" and [=[~=]=] == [=[~=]=] -- comment =',
        [===[ "escaped\" = ~" == [==[escaped" = ~]==] --[=[ >= ~= ]=] ]===],
        '(true -- a bare = before CR\r) and attacker_name = "damage"'},
    values = {{type = 'sum', label = 'Total damage', field_name = 'health_damage'},
        {type = 'calculated_field', label = 'ratio', function_string = 'arg1["Total damage"] / 0', format = 'percentage'},
        {type = 'calculated_field', label = 'negative', function_string = '-1/0', format = 'percentage'},
        {type = 'calculated_field', label = 'nan', function_string = '0/0', format = 'percentage'}}}
local result = fixture.observe(reports.generate_report(s, report, false)); pump(result)
assert(not result.error and result.value[1].data.child_columns.one.values['Total damage'] == 12)
assert(not result.value[1].data.child_columns.two)
assert(result.value[1].data.child_columns.one.values.ratio == '0.0%')
assert(result.value[1].data.child_columns.one.values.negative == '0.0%')
assert(result.value[1].data.child_columns.one.values.nan == '0.0%')
local cached = fixture.observe(reports.generate_report(s, report, false)); pump(cached); assert(cached.value[2])
s.datasources.A[1].health_damage = 20
local refreshed = fixture.observe(datasets.generate_dataset(s, pivot_data, true)); pump(refreshed)
local stale_report = fixture.observe(reports.generate_report(s, report, false)); pump(stale_report)
assert(not stale_report.value[2] and stale_report.value[1].data.child_columns.one.values['Total damage'] == 20)
s.dataset_template_hash_lookup.pivot = pivot_data.hash
s.report_template_hash_lookup.r = utilities.hash(report)
local legacy_cache = fixture.observe(reports.generate_report(s, report, false)); pump(legacy_cache)
assert(not legacy_cache.value[2])
local current_cache = fixture.observe(reports.generate_report(s, report, false)); pump(current_cache)
assert(current_cache.value[2])
local invalid = utilities.safe_clone(report); invalid.id = 'invalid'; invalid.filters = {'health_damage >'}
local rejected = fixture.observe(reports.generate_report(s, invalid, false)); pump(rejected)
assert(rejected.error and not s.reports.invalid)

fixture.install_enums()
Color = {}
local function player_slot_color() return {} end
for slot = 1, 4 do
    Color['player_slot_' .. slot] = player_slot_color
    Color['player_slot_' .. slot .. '_bright'] = player_slot_color
end
function Localize(key)
    return key == 'loc_breed_fixture_spitter' and 'Fixture Spitter' or key
end

package.loaded['scripts/settings/equipment/weapon_traits/weapon_trait_templates'] = {
    known_trait = {buffs = {known_buff = true}}, orphan_trait = {buffs = {unknown_template = true}},
}
package.loaded['scripts/settings/buff/buff_templates'] = {
    known_buff = {name = 'known_buff', buff_category = 'talents'},
}
package.loaded['scripts/settings/ability/archetype_talents/archetype_talents'] = {
    fixture_archetype = {fixture_talent = {buff_template_name = 'known_buff', display_name = 'joined talent'}},
}
NetworkLookup = {buff_templates = {'known_buff', 'unknown_buff'}}

local MELEE = 'mloc_1_melee_weapon_damage'
local RANGED = 'mloc_2_ranged_weapon_damage'
local BLITZ = 'mloc_3_blitz_damage'
local COMBAT = 'mloc_4_combat_ability_damage'
local DEBUFF = 'mloc_5_debuff_damage'
local ENVIRONMENTAL = 'mloc_6_environmental_damage'
local OTHER = 'mloc_7_other_damage'
local COMPANION = 'mloc_9_companion'

local profile_registry_path = 'scripts/settings/damage/damage_profile_templates'
local fixture_partition_path = 'tests/audit/fixture_damage_profile_templates'
local layout_path = 'tests/audit/fixture_talent_layout'
local specialization_path = 'tests/audit/fixture_specialization_layout'
local blade = {}
package.loaded[fixture_partition_path] = {
    base_templates = {fixture_blade = blade, fixture_bolt = {}},
    overrides = {fixture_bolt_variant = {
        parent_template_name = 'fixture_bolt',
        overrides = {{'armor_hint', 'fixture override'}},
    }},
}

local damage_profiles = {
    fixture_projectile = {}, fixture_close = {}, fixture_item_attack = {},
    fixture_pellet = {}, fixture_special_pellet = {}, fixture_unused_shotshell = {},
    fixture_weapon_slash = {}, fixture_weapon_explosion = {}, fixture_item_special = {},
    fixture_lunge = {}, fixture_lunge_finish = {}, fixture_tweaked_lunge = {},
    fixture_unused_lunge = {}, fixture_item_lunge = {},
    fixture_shared = {}, fixture_shared_heavy = {melee_attack_strength = 'heavy'},
    fixture_shared_ranged = {count_as_ranged_attack = true, melee_attack_strength = 'heavy'},
    fixture_blitz = {}, fixture_blitz_variant = {}, fixture_unlinked_inherited = {},
    fixture_combat = {}, fixture_conditional = {}, fixture_tweak = {},
    fixture_grenade_hit = {}, fixture_tick = {}, fixture_buff_flag = {is_buff_damage = true},
    fixture_channel = {}, fixture_improved_channel = {},
    fixture_pounce = {}, fixture_enemy = {}, fixture_skull = {}, fixture_improved_skull = {},
    fixture_unlinked = {}, fixture_exact_name = {}, fixture_fallback_projectile = {},
    fixture_callback_projectile = {}, fixture_generic = {}, fixture_world_partition = {},
    fixture_flag_melee = {melee_attack_strength = 'light'},
    fixture_flag_ranged = {count_as_ranged_attack = true},
    plasma_demolition = {},
}
local audited_categories = {
    powersword_explosion = MELEE,
    close_whistle_explosion = BLITZ,
    whistle_explosion = BLITZ,
    shock_mine_self_destruct = BLITZ,
    cryptic_arc_grenade_shock_damage = DEBUFF,
    cryptic_arc_shock_damage = DEBUFF,
    powermaul_p2_stun_interval = DEBUFF,
    powermaul_p2_stun_interval_basic = DEBUFF,
    primer_explosion = DEBUFF,
    primer_explosion_close = DEBUFF,
    psyker_stun = DEBUFF,
    shock_grenade_stun_interval = DEBUFF,
    powersword_explosion_outer = OTHER,
    primer_gas = OTHER,
    primer_stun = OTHER,
    shotgun_killshot = OTHER,
}
for name in pairs(audited_categories) do damage_profiles[name] = {} end
local native_bolt_explosion = {}
local shotshell = {damage = {impact = {damage_profile = damage_profiles.fixture_pellet}}}
local special_shotshell = {damage = {impact = {damage_profile = damage_profiles.fixture_special_pellet}}}
local cycle = {}
cycle.self = cycle
local function forbidden_callback() error('lookup called a gameplay callback') end
local sweep = {kind = 'sweep', damage_profile = blade, settings = {
    damage_profiles = {damage_profile = damage_profiles.fixture_shared,
        heavy = damage_profiles.fixture_shared_heavy, ranged = damage_profiles.fixture_shared_ranged},
    cycle = cycle,
}}
local shoot = {kind = 'shoot_projectile',
    damage_profiles = {damage_profile = damage_profiles.fixture_shared,
        heavy = damage_profiles.fixture_shared_heavy, ranged = damage_profiles.fixture_shared_ranged},
    fire_configurations = {
        {projectile = {damage = {impact = {damage_profile = damage_profiles.fixture_projectile},
            fuse = {explosion_template = native_bolt_explosion}}}},
        {projectile = {damage = {fuse = {explosion_template = {close_damage_profile = damage_profiles.fixture_close}}}},
            shotshell = {damage = {impact = {damage_profile = damage_profiles.fixture_unused_shotshell}}}},
    },
    effects = {name = 'fixture_unlinked', sound = 'fixture_unlinked'},
    unknown_damage_profile = {name = 'fixture_unregistered'},
}
local function inherited_action(profile)
    return {kind = 'spawn_projectile', damage_profile = profile, ability_type_func = forbidden_callback,
        override_origin_slot_func = forbidden_callback, projectile_template_func = forbidden_callback}
end
local weapons = {
    fixture_mixed = {keywords = {'ranged'}, actions = {
        sweep = sweep, shoot = shoot, knives = inherited_action(damage_profiles.fixture_blitz),
        pellets = {kind = 'shoot_pellets', fire_configuration = {shotshell = shotshell, shotshell_special = special_shotshell}},
        unlinked = inherited_action(damage_profiles.fixture_unlinked_inherited),
        channel = {kind = 'chain_lightning', target_buff = 'fixture_channel', improved_target_buff = 'fixture_improved_channel'},
        typed = {kind = 'sweep', attack_type = 'ranged', damage_template = 'fixture_exact_name',
            other_damage_profile = damage_profiles.fixture_generic},
    }},
    fixture_item_launcher = {
        actions = {
            attack = {kind = 'shoot_projectile', fire_configuration = {
                projectile = {damage = {impact = {damage_profile = damage_profiles.fixture_item_attack}}},
                shotshell = shotshell, shotshell_special = special_shotshell,
            }},
            lunge = {kind = 'lunge_start_and_wait_for_end', lunge_state_params = {lunge_template_name = 'fixture_item_lunge'}},
        },
        weapon_special_tweak_data = {explosion_template = {damage_profile = damage_profiles.fixture_item_special}},
    },
    fixture_special_weapon = {keywords = {'melee'}, weapon_special_tweak_data = {
        slash_settings = {levels = {high = {damage_profile = damage_profiles.fixture_weapon_slash}}},
        explosion_template = {close_damage_profile = damage_profiles.fixture_weapon_explosion},
    }},
    fixture_grenade = {keywords = {'melee', 'grenade'}, actions = {
        throw = {kind = 'spawn_projectile', damage_profile = damage_profiles.fixture_grenade_hit,
            explosion_template = {damage_profile = damage_profiles.fixture_tick}},
    }},
    fixture_projectile_fallback = {keywords = {'melee'}, actions = {spawn = {kind = 'spawn_projectile'}},
        projectile_template = {damage_profile = damage_profiles.fixture_fallback_projectile}},
    fixture_projectile_callback = {actions = {spawn = {kind = 'spawn_projectile', projectile_template_func = forbidden_callback}},
        projectile_template = {damage_profile = damage_profiles.fixture_callback_projectile}},
}
local function talent(ability)
    return {player_ability = {ability = ability}}
end
package.loaded[layout_path] = {nodes = {
    {talent = 'knives', choices = {{target_slot = 'slot_grenade_ability'}, {target_slot = 'slot_pocketable_small'}}},
    {talent = 'launcher', target_slot = 'slot_grenade_ability'},
    {talent = 'missing', target_slot = 'slot_combat_ability'},
}}
package.loaded[specialization_path] = {nodes = {
    {talent = 'tweak', target_slot = 'slot_combat_ability', choices = {{}}},
}}
fixture.install_damage_category_registries({
    [profile_registry_path] = damage_profiles,
    ['scripts/settings/equipment/weapon_templates/weapon_templates'] = weapons,
    ['scripts/settings/archetype/archetypes'] = {fixture_archetype = {
        talents = {
            knives = talent({inventory_item_reference = 'fixture_knives'}),
            launcher = talent({inventory_item_name = 'fixture_blitz_item'}),
            shout = talent({ability_template = 'fixture_shout'}),
            dash = talent({ability_template = 'fixture_dash'}),
            tweaked_dash = talent({ability_template = 'fixture_tweaked_dash',
                ability_template_tweak_data = {lunge_template_name = 'fixture_tweaked_lunge'}}),
            conditional = talent({ability_template = 'fixture_missing_template',
                ability_template_tweak_data = {damage_template = damage_profiles.fixture_conditional}}),
            tweak = talent({ability_template_tweak_data = {damage_profile = damage_profiles.fixture_tweak}}),
        },
        base_talents = {
            shout = {target_slot = 'slot_combat_ability'},
            dash = {target_slot = 'slot_combat_ability'},
            tweaked_dash = {target_slot = 'slot_combat_ability'},
        },
        conditional_base_talents = {conditional = {target_slot = 'slot_grenade_ability'}},
        talent_layout_file_path = layout_path, specialization_talent_layout_file_path = specialization_path,
    }},
    ['scripts/settings/ability/ability_templates/ability_templates'] = setmetatable({
        fixture_shout = {actions = {shout = {damage_profile = damage_profiles.fixture_combat},
            shared = {damage_profile = damage_profiles.fixture_blitz}}},
        fixture_dash = {actions = {
            aim = {kind = 'directional_dash_aim', lunge_template_name = 'fixture_unused_lunge'},
            dash = {kind = 'character_state_change', state_name = 'lunging',
                state_params = {lunge_template_name = 'fixture_lunge'}},
            missing = {kind = 'character_state_change', state_name = 'lunging',
                state_params = {lunge_template_name = 'fixture_missing_lunge'}},
        }},
        fixture_tweaked_dash = {actions = {
            dash = {kind = 'character_state_change', state_name = 'lunging',
                state_params = {lunge_template_name = 'fixture_unused_lunge'}},
        }},
    }, {__index = forbidden_callback}),
    ['scripts/settings/lunge/lunge_templates'] = setmetatable({
        fixture_lunge = {
            damage_settings = {damage_profile = damage_profiles.fixture_lunge},
            on_finish_explosion = {explosion_template = {damage_profile = damage_profiles.fixture_lunge_finish}},
        },
        fixture_tweaked_lunge = {damage_settings = {damage_profile = damage_profiles.fixture_tweaked_lunge}},
        fixture_unused_lunge = {damage_settings = {damage_profile = damage_profiles.fixture_unused_lunge}},
        fixture_item_lunge = {damage_settings = {damage_profile = damage_profiles.fixture_item_lunge}},
    }, {__index = forbidden_callback}),
    ['scripts/settings/projectile/player_projectile_templates'] = {
        knife = {item_name = 'fixture_knives', damage_profile = damage_profiles.fixture_blitz},
        alternate_knife = {item_name = 'fixture_knives', damage_profile = damage_profiles.fixture_blitz_variant},
    },
    ['scripts/settings/breed/breed_actions'] = {fixture_rager_actions = {
        attack = {damage_profile = damage_profiles.fixture_enemy},
        shared = {damage_profile = damage_profiles.fixture_blitz},
    }},
    ['scripts/settings/breed/breed_shoot_templates'] = {
        companion_servo_skull_default = {damage_profile = damage_profiles.fixture_skull},
        companion_servo_skull_improved = {damage_profile = damage_profiles.fixture_improved_skull},
    },
    ['scripts/settings/damage/damage_profiles/common_damage_profile_templates'] = {
        base_templates = {fixture_generic = {}, removed_generic = {}},
    },
    ['scripts/settings/damage/damage_profiles/trap_damage_profile_templates'] = {
        base_templates = {}, overrides = {fixture_world_partition = {}},
    },
})
local resolved_profiles = {}
require('scripts/utilities/weapon_tweaks').extract_weapon_tweaks(fixture_partition_path, resolved_profiles, {})
for name, profile in pairs(resolved_profiles) do profile.name = name end
damage_profiles.fixture_blade = resolved_profiles.fixture_blade
damage_profiles.fixture_bolt = resolved_profiles.fixture_bolt
for name, profile in pairs(damage_profiles) do profile.name = name end
damage_profiles.fixture_projectile_alias = damage_profiles.fixture_projectile

local buffs = package.loaded['scripts/settings/buff/buff_templates']
buffs.fixture_tick = {damage_template = damage_profiles.fixture_tick}
buffs.fixture_channel = {interval_attack_damage_profile = damage_profiles.fixture_channel}
buffs.fixture_improved_channel = {interval_attack_damage_profile = damage_profiles.fixture_improved_channel}

local items = {known = {trait = 'known_trait'}, unknown = {trait = 'unknown_trait'}, orphan = {trait = 'orphan_trait'}}
local cached_items
Managers.backend = {interfaces = {master_data = {items_cache = function()
    return {get_cached = function() return cached_items end}
end}}}
local function start_lookups(breeds, initial_items)
    package.loaded['scripts/settings/breed/breeds'] = breeds
    pdi.lookup_manager = fixture.load('modules/lookup_manager.lua')
    cached_items = initial_items
    pdi.lookup_manager.init(pdi)
    cached_items = initial_items or items
    return pdi.lookup_manager.get_lookup_tables().minion_categories
end

local breeds = {
    human = {breed_type = 'player'},
    ogryn = {breed_type = 'player'},
    cryptic = {breed_type = 'player'},
    cultist_berzerker = {
        breed_type = 'minion', achievement_breed_group = 'berzerker', tags = {elite = true, melee = true},
        sub_faction_name = 'cultist', faction_name = 'chaos', armor_type = 'berserker',
        behavior_tree_name = 'fixture_rager_actions', companion_pounce_setting = {damage_profile = damage_profiles.fixture_pounce},
        display_name = 'loc_breed_display_name_cultist_berzerker',
    },
    hostile_hazard = {breed_type = 'living_prop', tags = {minion = true}},
    ordinary_prop = {breed_type = 'prop', tags = {minion = true}},
    neutral_living_prop = {breed_type = 'living_prop'},
    companion = {breed_type = 'companion', tags = {minion = true}},
    uncatalogued_unit = {breed_type = 'minion'},
}
local melee_disablers = {
    chaos_armored_hound = 'minion_chaos_hound',
    chaos_hound = 'minion_chaos_hound',
    chaos_hound_mutator = 'minion_chaos_hound',
    cultist_mutant = 'minion_cultist_mutant',
    cultist_mutant_mutator = 'minion_cultist_mutant',
}
for name, game_object_type in pairs(melee_disablers) do
    breeds[name] = {breed_type = 'minion', game_object_type = game_object_type, tags = {special = true, disabler = true}}
end
local original_breeds_hash = utilities.hash(breeds)
local categories = start_lookups(breeds)
assert(utilities.hash(breeds) == original_breeds_hash)
for name in pairs(melee_disablers) do
    assert(categories[name].attack_type == 'loc_contract_task_weapon_type_melee', name)
end
assert(categories.hostile_hazard.display_name == 'hostile hazard' and categories.hostile_hazard.armor_type == 'mloc_n_a')
assert(not categories.companion and not categories.ordinary_prop and not categories.neutral_living_prop)
local uncatalogued = categories.uncatalogued_unit
assert(uncatalogued.display_name == 'uncatalogued unit' and uncatalogued.class == 'uncatalogued unit')
assert(uncatalogued.type == 'mloc_8_minion' and uncatalogued.faction == 'mloc_n_a'
    and uncatalogued.armor_type == 'mloc_n_a' and uncatalogued.attack_type == 'mloc_n_a')
for _, name in ipairs({'player', 'human', 'ogryn', 'cryptic'}) do
    local category = categories[name]
    assert(category.type == 'mloc_player' and category.attack_type == 'mloc_player' and category.class == 'mloc_player')
    assert(category.faction == 'mloc_imperium_faction' and category.armor_type == 'mloc_toughness')
    assert(category.display_name == (name == 'player' and 'mloc_player' or nil))
end

local function damage_lookup()
    return pdi.lookup_manager.get_lookup_tables().damage_categories
end

local expected_categories = {
    [MELEE] = {'fixture_blade', 'fixture_shared_heavy', 'fixture_flag_melee', 'fixture_weapon_slash', 'fixture_weapon_explosion'},
    [RANGED] = {'fixture_projectile', 'fixture_projectile_alias', 'fixture_close', 'fixture_item_attack',
        'fixture_shared', 'fixture_shared_ranged', 'fixture_exact_name', 'fixture_fallback_projectile',
        'fixture_pellet', 'fixture_special_pellet',
        'fixture_channel', 'fixture_improved_channel', 'fixture_flag_ranged', 'plasma_demolition'},
    [BLITZ] = {'fixture_blitz', 'fixture_blitz_variant', 'fixture_conditional', 'fixture_grenade_hit'},
    [COMBAT] = {'fixture_combat', 'fixture_tweak', 'fixture_lunge', 'fixture_lunge_finish', 'fixture_tweaked_lunge'},
    [DEBUFF] = {'fixture_tick', 'fixture_buff_flag'},
    [ENVIRONMENTAL] = {'fixture_enemy', 'fixture_world_partition'},
    [COMPANION] = {'fixture_pounce', 'fixture_skull', 'fixture_improved_skull'},
    [OTHER] = {'fixture_bolt', 'fixture_unlinked_inherited', 'fixture_unlinked', 'fixture_callback_projectile', 'fixture_generic',
        'fixture_unused_shotshell', 'fixture_unused_lunge', 'fixture_item_lunge', 'fixture_item_special'},
}
local generated_categories = damage_lookup()
for category, names in pairs(expected_categories) do
    for _, name in ipairs(names) do
        assert(generated_categories[name] == category, name .. ': ' .. tostring(generated_categories[name]))
    end
end
for name, category in pairs(audited_categories) do
    assert(generated_categories[name] == category, name .. ': ' .. tostring(generated_categories[name]))
end
for name in pairs(damage_profiles) do assert(generated_categories[name], name) end
for name in pairs(generated_categories) do assert(damage_profiles[name], name) end
assert(cycle.self == cycle and sweep.settings.cycle == cycle)
assert(sweep.damage_profile == blade and damage_profiles.fixture_blade == blade
    and blade.name == 'fixture_blade' and table.size(blade) == 1)

local builtins = fixture.load('templates/dataset_templates.lua')
local enriched = {info = {session_id = 'e'}, datasources = {
    PlayerProfiles = {p = {name = 'Player', character_id = 'id', loadout = {slot_primary = {__master_item = {
        item_type = 'WEAPON_MELEE', display_name = 'Sword',
        perks = {{id = 'missing'}, {id = 'unknown'}, {id = 'orphan'}, {id = 'known'}},
    }}}}},
    PlayerUnitMoodExtension = {{player_unit_uuid = 'p', mood_type = 'other'},
        {player_unit_uuid = 'p', mood_type = 'suppression_low'},
        {player_unit_uuid = 'p', mood_type = 'suppression_high'}},
    PlayerBlockedAttacks = {{player_unit_uuid = 'p', attacking_unit_uuid = 'e'}},
    VisualLoadoutSystem = {{player_unit_uuid = 'p'}},
    PlayerAbilities = {{player_unit_uuid = 'p', charge_delta = 1}},
    PlayerBuffExtension = {{unit_uuid = 'p', buff_template_id = 1}, {unit_uuid = 'unknown', buff_template_id = 2}, {unit_uuid = 'p'}},
    UnitSpawnerManager = {
        p = {unit_template_name = 'player_character'},
        rager = {unit_name = 'cultist_berzerker'},
        e = {unit_name = 'frontier_bile_spitter', max_health = 30},
    },
    AttackReportManager = {
        {attacking_unit_uuid = 'p', attacked_unit_uuid = 'rager', damage = 7, damage_profile_name = 'fixture_blade'},
        {attacking_unit_uuid = 'p', attacked_unit_uuid = 'e', damage = 25, damage_profile_name = 'fixture_blade',
            attack_result = 'died', attacked_unit_damage_taken = 5},
    },
    SmartTagSystem = {
        {tag_id = 42, event = 'set_smart_tag', template_name = 'enemy', tagger_unit_uuid = 'p', target_unit_uuid = 'e'},
        {tag_id = 42, event = 'set_smart_tag_hot_join', template_name = 'enemy', tagger_unit_uuid = 'p', target_unit_uuid = 'e'},
    },
}}
sources.add_datasources(enriched)
datasets.prepare_session(enriched); reports.prepare_session(enriched)
for _, key in ipairs({'player_suppression', 'blocked_attacks', 'slot_events', 'player_abilities', 'player_buffs'}) do
    local template = datasets.registered_datasets[builtins[key].name]
    local generated = fixture.observe(datasets.generate_dataset(enriched, template, false)); pump(generated)
    assert(not generated.error, key .. ': ' .. tostring(generated.error and (generated.error.error or generated.error.message)))
    assert(generated.value[1][1].player_name == 'Player', key)
    local rows = generated.value[1]
    if key == 'player_suppression' then
        assert(#rows == 2 and rows[1].suppression_type == 'suppression low' and rows[2].suppression_type == 'suppression high')
    elseif key == 'player_buffs' then
        assert(rows[1].source_name == 'perk' and rows[1].source_item_name == 'Sword')
        assert(rows[2].source_category == 'Generic' and rows[3].source_category == 'Generic')
    end
end

local function stock_report(name, id)
    local template = reports.get_report_template(name)
    template.id = id
    return template
end

local function generate_report(session, template, cache_hit)
    local generated = fixture.observe(reports.generate_report(session, template, false))
    pump(generated)
    assert(not generated.error, template.name or template.id)
    assert(generated.value[2] == cache_hit, template.id .. ': unexpected cache status')
    return generated.value[1].data
end

local attack_template = stock_report('mloc_attack_report', 'attacks')
local tag_template = stock_report('mloc_player_tagging_report', 'tags')
local block_template = stock_report('mloc_player_blocked_report', 'blocks')
local stock_templates = {attack_template, tag_template, block_template}

local function melee_rows(report_data)
    return report_data.child_rows.mloc_1_melee_weapon_damage.child_rows
end

local function rager_damage(rows)
    return rows.mloc_elite.child_rows.mloc_rager.child_columns.id.values.mloc_damage
end

local initial_attacks = melee_rows(generate_report(enriched, attack_template, false))
assert(rager_damage(initial_attacks) == '7' and not initial_attacks.mloc_specialist)
local initial_tags = generate_report(enriched, tag_template, false)
assert(initial_tags.child_columns.id.values.mloc_total_tags == '1')
assert(enriched.datasets[tag_template.dataset_name][1].target_name == 'frontier bile spitter')
local initial_blocks = generate_report(enriched, block_template, false)
assert(initial_blocks.child_columns.id.values.mloc_blocked_attacks == '1')
assert(enriched.datasets[block_template.dataset_name][1].enemy_name == 'frontier_bile_spitter')
for _, template in ipairs(stock_templates) do generate_report(enriched, template, true) end
generate_report(s, report, true)

local updated_breeds = utilities.safe_clone(breeds)
updated_breeds.frontier_bile_spitter = {
    breed_type = 'minion', tags = {special = true, scrambler = true}, faction_name = 'chaos',
    sub_faction_name = 'cultist', game_object_type = 'minion_special_ranged',
    armor_type = 'berserker', display_name = 'loc_breed_fixture_spitter',
}
start_lookups(updated_breeds)

local attacks = melee_rows(generate_report(enriched, attack_template, false))
local spitter_hits = attacks.mloc_specialist.child_rows.loc_breed_fixture_spitter.child_columns.id.values
assert(spitter_hits.mloc_damage == '25' and spitter_hits.mloc_kills == '1' and rager_damage(attacks) == '7')
local defender = enriched.datasets[attack_template.dataset_name][2]
assert(defender.defender_attack_type == 'loc_contract_task_weapon_type_ranged'
    and defender.defender_faction == 'loc_contract_task_enemy_type_cultist'
    and defender.defender_armor_type == 'loc_weapon_stats_display_berzerker'
    and defender.attacker_player == 'id')
assert(utilities.localize(defender.defender_name) == 'Fixture Spitter')

local function spitter_values(report_data)
    return report_data.child_rows.mloc_specialist.child_rows.loc_breed_fixture_spitter
        .child_rows.loc_breed_fixture_spitter.child_columns.id.values
end

local tags = generate_report(enriched, tag_template, false)
assert(tags.child_columns.id.values.mloc_total_tags == '1')
assert(spitter_values(tags.child_rows.enemy).mloc_total_tags == '1')
assert(spitter_values(generate_report(enriched, block_template, false)).mloc_blocked_attacks == '1')
generate_report(s, report, true)

start_lookups(utilities.safe_clone(updated_breeds))
for _, template in ipairs(stock_templates) do generate_report(enriched, template, true) end

local damage_report = stock_report('mloc_attack_report', 'damage-category-revisions')
local function damage_archive(session_id, hits)
    local archive = {info = {session_id = session_id}, datasources = {
        PlayerProfiles = {p = enriched.datasources.PlayerProfiles.p},
        UnitSpawnerManager = {p = enriched.datasources.UnitSpawnerManager.p, rager = enriched.datasources.UnitSpawnerManager.rager},
        AttackReportManager = hits,
    }}
    sources.add_datasources(archive)
    datasets.prepare_session(archive); reports.prepare_session(archive)
    return archive
end

local damage_hits = {
    {attacking_unit_uuid = 'p', attacked_unit_uuid = 'rager', damage = 7, damage_profile_name = 'fixture_blade'},
    {attacking_unit_uuid = 'p', attacked_unit_uuid = 'rager', damage = 11, damage_profile_name = 'fixture_bolt_variant'},
    {attacking_unit_uuid = 'p', attacked_unit_uuid = 'rager', damage = 17, damage_profile_name = 'fixture_item_attack'},
    {attacking_unit_uuid = 'p', attacked_unit_uuid = 'rager', damage = 5, damage_profile_name = 'retired_profile'},
}
local archived_damage = damage_archive('damage-archive', damage_hits)
local function assert_damage(archive, hit, totals)
    local rows = generate_report(archive, damage_report, hit).child_rows
    assert(table.size(rows) == table.size(totals))
    for category, total in pairs(totals) do
        assert(rows[category] and rager_damage(rows[category].child_rows) == total, category)
    end
end

-- A rejoin can reuse a defender handle for a different unit. The stock report
-- must still classify the checkpoint's damage and add new damage to the same player.
local actor_handle, recycled_handle = {}, {}
utilities.reset_unit_ids()
local old_actor = utilities.register_unit(actor_handle)
local old_defender = utilities.register_unit(recycled_handle)
local resumed_damage = damage_archive('damage-rejoin', {
    {attacking_unit_uuid = old_actor, attacked_unit_uuid = old_defender, damage = 16, damage_profile_name = 'fixture_blade'},
})
local capture = resumed_damage.datasources
capture.PlayerProfiles[old_actor] = capture.PlayerProfiles.p
capture.UnitSpawnerManager[old_actor] = capture.UnitSpawnerManager.p
capture.UnitSpawnerManager[old_defender] = capture.UnitSpawnerManager.rager
assert_damage(resumed_damage, false, {[MELEE] = '16'})
utilities.reset_unit_ids()
local new_actor = utilities.register_unit(actor_handle)
local unrelated = utilities.register_unit(recycled_handle)
local new_defender = utilities.register_unit({})
capture.PlayerProfiles[new_actor] = capture.PlayerProfiles.p
capture.UnitSpawnerManager[new_actor] = capture.UnitSpawnerManager.p
capture.UnitSpawnerManager[unrelated] = {unit_name = 'unclassified_unit'}
capture.UnitSpawnerManager[new_defender] = capture.UnitSpawnerManager.rager
capture.AttackReportManager[2] = {attacking_unit_uuid = new_actor, attacked_unit_uuid = new_defender,
    damage = 7, damage_profile_name = 'fixture_blade'}
local live_damage = fixture.observe(reports.generate_report(resumed_damage, damage_report, true))
pump(live_damage)
assert(not live_damage.error and rager_damage(melee_rows(live_damage.value[1].data)) == '23')

local audited_hits = {}
for name, category in pairs(audited_categories) do
    if category ~= OTHER then
        audited_hits[#audited_hits + 1] = {
            attacking_unit_uuid = 'p', attacked_unit_uuid = 'rager', damage = 1, damage_profile_name = name,
        }
    end
end
assert_damage(damage_archive('audited-damage', audited_hits), false, {[MELEE] = '1', [BLITZ] = '3', [DEBUFF] = '8'})

local function check_unaffected_reports()
    generate_report(enriched, tag_template, true)
    generate_report(enriched, block_template, true)
    generate_report(s, report, true)
end

assert_damage(archived_damage, false, {[MELEE] = '7', [RANGED] = '17', [OTHER] = '16'})
local variant = resolved_profiles.fixture_bolt_variant
assert(variant.armor_hint == 'fixture override' and not damage_profiles.fixture_bolt_variant)
damage_profiles.fixture_bolt_variant = variant
native_bolt_explosion.close_damage_profile = table.clone(variant)
start_lookups(updated_breeds)
local before_items = {[MELEE] = '7', [RANGED] = '28', [OTHER] = '5'}
assert_damage(archived_damage, false, before_items)
assert_damage(archived_damage, true, before_items)
check_unaffected_reports()

local keys, reordered_profiles = {}, {}
for name in pairs(damage_profiles) do keys[#keys + 1] = name end
for index = #keys, 1, -1 do
    local name = keys[index]
    reordered_profiles[name] = damage_profiles[name]
end
package.loaded[profile_registry_path] = reordered_profiles
start_lookups(updated_breeds)
assert_damage(archived_damage, true, before_items)
check_unaffected_reports()

local snapshot_archive = damage_archive('damage-snapshot', utilities.safe_clone(damage_hits))
local attack_dataset = datasets.get_dataset_template(damage_report.dataset_name)
local pending_damage = fixture.observe(datasets.generate_dataset(snapshot_archive, attack_dataset, false))
assert(not pending_damage.done)
cached_items.fixture_blitz_item = {weapon_template = 'fixture_item_launcher'}
pdi.save_manager = {save = function(name, payload)
    assert(name == 'game_lookup_tables' and payload.MasterItems.fixture_blitz_item.weapon_template == 'fixture_item_launcher')
end}
pdi.lookup_manager.add_master_item_lookup_table()
pump(pending_damage)
assert(not pending_damage.error and not pending_damage.value[2])
local old_item_hit = pending_damage.value[1][3]
assert(old_item_hit.damage_profile_name == 'fixture_item_attack'
    and old_item_hit.damage_category == RANGED and old_item_hit.health_damage == 17)
assert(not datasets.check_dataset_template_hash(snapshot_archive, attack_dataset))

local after_items = {[MELEE] = '7', [RANGED] = '11', [BLITZ] = '17', [OTHER] = '5'}
for _, archive in ipairs({archived_damage, snapshot_archive}) do
    assert_damage(archive, false, after_items)
    assert_damage(archive, true, after_items)
end
check_unaffected_reports()

local provenance = damage_archive('action-provenance', {
    {attacking_unit_uuid = 'p', attacked_unit_uuid = 'rager', damage = 8, damage_profile_name = 'fixture_pellet'},
    {attacking_unit_uuid = 'p', attacked_unit_uuid = 'rager', damage = 3, damage_profile_name = 'fixture_special_pellet'},
    {attacking_unit_uuid = 'p', attacked_unit_uuid = 'rager', damage = 13, damage_profile_name = 'fixture_tweaked_lunge'},
    {attacking_unit_uuid = 'p', attacked_unit_uuid = 'rager', damage = 5, damage_profile_name = 'fixture_weapon_slash'},
    {attacking_unit_uuid = 'p', attacked_unit_uuid = 'rager', damage = 2, damage_profile_name = 'fixture_item_special'},
    {attacking_unit_uuid = 'p', attacked_unit_uuid = 'rager', damage = 7, damage_profile_name = 'fixture_item_lunge'},
})
assert_damage(provenance, false, {[RANGED] = '11', [COMBAT] = '13', [MELEE] = '5', [BLITZ] = '9'})

-- A cached backend at startup produces the same lookup revision as the login refresh.
start_lookups(updated_breeds, cached_items)
assert_damage(archived_damage, true, after_items)
check_unaffected_reports()

local unprofiled = damage_archive('unprofiled', {{attacking_unit_uuid = 'p', attacked_unit_uuid = 'rager', damage = 1}})
local unprofiled_job = fixture.observe(datasets.generate_dataset(unprofiled, attack_dataset, false))
pump(unprofiled_job)
assert(unprofiled_job.value[1][1].damage_category == nil)

package.loaded[profile_registry_path] = {}

local empty = start_lookups({})
assert(empty.player.display_name == 'mloc_player' and not next(empty, 'player'))
assert(not next(damage_lookup()))
