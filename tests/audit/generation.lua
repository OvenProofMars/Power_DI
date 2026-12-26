local fixture = dofile('tests/audit/fixture.lua')
local mod, Promise = fixture.mod, fixture.Promise
fixture.parse('modules/coroutine_manager.lua', 'modules/utilities.lua', 'modules/dataset_manager.lua',
    'modules/report_manager.lua', 'templates/dataset_templates.lua')
fixture.set_query_step_ms(1)
fixture.install_capture_receivers()
Managers = {state = {}}
package.loaded['scripts/settings/ability/archetype_talents/archetype_talents'] = {}
package.loaded['scripts/settings/ability/player_abilities/player_abilities'] = {
    fixture_charge = {name = 'fixture_charge', usage_cost_type = 'charges'},
}
package.loaded['scripts/utilities/items'] = {
    trait_description = function(definition) return definition.fixture_display or 'perk' end,
    display_name = function() return 'trait' end,
}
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
local function pump(result, max_updates)
    for _ = 1, max_updates or 200 do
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

do
    local requested = true
    local function current() return requested end
    local slices = 0
    local suspended = fixture.observe(coroutines.new(function()
        slices = slices + 1
        coroutine.yield()
        slices = slices + 1
    end, nil, current))
    coroutines.update()
    assert(slices == 1 and not suspended.done)
    local queued = fixture.observe(coroutines.new(function()
        slices = slices + 1
    end, nil, current))
    local next_job = fixture.observe(coroutines.new(function() return 'next report' end))
    requested = false
    coroutines.update()
    fixture.pump()
    assert(slices == 1 and next_job.value == 'next report')
    assert(suspended.error == coroutines.cancelled and queued.error == coroutines.cancelled)
end

do
    -- Waiting between slices is wall time, not queue or execution time.
    fixture.set_query_step_ms(0.125)
    local timing = {}
    local job = fixture.observe(coroutines.new(function()
        for _ = 1, 3 do coroutines.must_yield() end
        coroutine.yield()
        coroutines.must_yield()
        return 'completed'
    end, timing))
    fixture.advance_wall_ms(12)
    coroutines.update(1 / 60)
    fixture.pump()
    fixture.advance_wall_ms(40)
    coroutines.update(1 / 60)
    fixture.pump()
    assert(job.value == 'completed' and math.abs(timing.queue_ms - 12) < 0.0001)
    assert(timing.slices == 2 and timing.work_ms == 0.75 and timing.peak_ms == 0.5)
end

do
    fixture.set_query_step_ms(0.125)
    for _, test in ipairs({
        {dt = 1 / 120, first_slice = 3},
        {dt = 1 / 60, first_slice = 6},
        {dt = 1 / 30, first_slice = 7},
        {dt = 1, first_slice = 7},
        {dt = 0, first_slice = 6},
        {dt = 0 / 0, first_slice = 6},
        {dt = math.huge, first_slice = 6},
        {fps = 60, dt = 1 / 120, first_slice = 31},
        {fps = 60, dt = 1 / 80, first_slice = 16},
        {fps = 100, dt = 1 / 120, first_slice = 6},
        {fps = 60, dt = 1 / 60, first_slice = 1},
        {fps = 60, dt = 1 / 30, first_slice = 1},
        {fps = 60, dt = 0, first_slice = 6},
        {fps = 0, dt = 1 / 120, first_slice = 3},
        {first_slice = 6},
    }) do
        coroutines.set_target_fps(test.fps)
        local processed = 0
        local job = fixture.observe(coroutines.new(function()
            for _ = 1, 40 do
                if coroutines.must_yield() then coroutine.yield() end
                processed = processed + 1
            end
            return processed
        end))
        coroutines.update(test.dt)
        fixture.pump()
        assert(not job.done and processed == test.first_slice, tostring(test.fps) .. " FPS target at dt=" .. tostring(test.dt))
        pump(job)
        assert(job.value == 40 and processed == 40)
    end
    fixture.set_query_step_ms(1)
end

local template = {name = 'combined', required_datasources = {'A', 'B'}, legend = {group = 'string', damage = 'number'}, dataset_function = function(data)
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

do
    local first = {group = 'actors', damage = 10}
    local second = {group = 'actors', damage = 1}
    local report = {id = 'append-report', dataset_name = template.name, columns = {'group'}, rows = {},
        values = {{type = 'sum', label = 'Damage', field_name = 'damage', visible = true}},
    }
    local disjoint = session('keyed-append', {['event-a'] = first}, {['event-b'] = second})
    local successful = fixture.observe(reports.generate_report(disjoint, report, false))
    pump(successful)
    assert(successful.value[1].values_as_rows[1].values[1] == 11)

    local function rejects_collision(archive, key)
        local rejected = fixture.observe(reports.generate_report(archive, report, false))
        pump(rejected)
        local message = rejected.error and tostring(rejected.error.error)
        assert(message and message:find('Dataset "combined" cannot append datasource "B": duplicate key "' .. key .. '"', 1, true))
        assert(not archive.reports[report.id])
    end
    local legacy = session('cached-key-collision', {['event-a'] = first}, {['event-a'] = second})
    legacy.datasets[template.name] = {['event-a'] = second}
    legacy.dataset_revision_lookup[template.name] = 1
    legacy.dataset_template_hash_lookup[template.name] = 'pdi-audit-1:' .. template.hash
    rejects_collision(legacy, 'event-a')
    local sparse = session('sparse-key-collision', {[1] = first, [3] = first}, {second})
    rejects_collision(sparse, '1')
    assert(not sparse.datasets[template.name] and sparse.datasources.A[1].damage == 10)
end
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
assert(not result.error and result.value[1].data.child_columns.one.values[1] == 12)
assert(not result.value[1].data.child_columns.two)
assert(result.value[1].data.child_columns.one.values[2] == '0.0%')
assert(result.value[1].data.child_columns.one.values[3] == '0.0%')
assert(result.value[1].data.child_columns.one.values[4] == '0.0%')
local cached = fixture.observe(reports.generate_report(s, report, false)); pump(cached); assert(cached.value[2])
s.datasources.A[1].health_damage = 20
local refreshed = fixture.observe(datasets.generate_dataset(s, pivot_data, true)); pump(refreshed)
local stale_report = fixture.observe(reports.generate_report(s, report, false)); pump(stale_report)
assert(not stale_report.value[2] and stale_report.value[1].data.child_columns.one.values[1] == 20)
s.dataset_template_hash_lookup.pivot = pivot_data.hash
s.report_template_hash_lookup.r = utilities.hash(report)
local legacy_cache = fixture.observe(reports.generate_report(s, report, false)); pump(legacy_cache)
assert(not legacy_cache.value[2])
local current_cache = fixture.observe(reports.generate_report(s, report, false)); pump(current_cache)
assert(current_cache.value[2])

do
    local archive = session('duplicate-labels', {{health_damage = 10, damage = 1, attacker_name = 'actor', group = 'one'}}, {})
    local duplicate = {id = 'duplicate-labels', dataset_name = 'pivot', columns = {'group'}, rows = {'attacker_name'},
        values = {
            {type = 'sum', label = 'Damage', field_name = 'health_damage', format = 'number', visible = true},
            {type = 'sum', label = 'Damage', field_name = 'damage', visible = true},
            {type = 'calculated_field', label = 'Result', function_string = '2', format = 'number', visible = true},
            {type = 'calculated_field', label = 'Result', function_string = '0.5', format = 'percentage', visible = true},
        },
    }
    local function generate()
        local generated = fixture.observe(reports.generate_report(archive, duplicate, false))
        pump(generated)
        return generated
    end
    local generated = generate()
    local pivot = assert(generated.value)[1]
    for i, expected in ipairs({'10', 1, '2', '50.0%'}) do
        local row = pivot.values_as_rows[i]
        assert(row.name == duplicate.values[i].label and row.values[1] == expected)
        assert(row.children[1].name == 'actor' and row.children[1].values[1] == expected)
    end
    assert(generate().value[2])
    local previous_key = archive.report_template_hash_lookup[duplicate.id]:gsub('^pdi%-audit%-%d+:', 'pdi-audit-2:')
    archive.report_template_hash_lookup[duplicate.id] = previous_key
    assert(not generate().value[2] and archive.reports[duplicate.id] ~= pivot)
    for _, formula in ipairs({'Damage + 1', 'arg1["Damage"] + 1', 'arg1.Result'}) do
        duplicate.values[4].function_string = formula
        local rejected = generate()
        assert(rejected.error and tostring(rejected.error.error):find('Ambiguous measure label', 1, true))
    end
end

do
    local archive = session('missing-intersection', {
        {group = 'one', attacker_name = 'first', damage = 0},
        {group = 'two', attacker_name = 'second', damage = 0},
    }, {})
    local template = {id = 'missing-intersection', dataset_name = 'pivot', columns = {'group'}, rows = {'attacker_name'},
        values = {
            {type = 'sum', label = 'Damage', field_name = 'damage', format = 'number', visible = true},
            {type = 'calculated_field', label = 'Ratio', function_string = 'Damage / 10', format = 'percentage', visible = true},
        },
    }
    local function generate()
        local generated = fixture.observe(reports.generate_report(archive, template, false))
        pump(generated)
        assert(not generated.error)
        return generated.value
    end
    local pivot = generate()[1]
    for i, zero in ipairs({'0', '0.0%'}) do
        local row = pivot.values_as_rows[i]
        assert(row.values[1] == zero and row.values[2] == zero)
        local first, second = row.children[1], row.children[2]
        assert(first.name == 'first' and first.values[1] == zero and first.values[2] == '—')
        assert(second.name == 'second' and second.values[1] == '—' and second.values[2] == zero)
    end
    local cache_keys = archive.report_template_hash_lookup
    cache_keys[template.id] = cache_keys[template.id]:gsub('^pdi%-audit%-%d+:', 'pdi-audit-3:')
    local rebuilt = generate()
    assert(not rebuilt[2] and rebuilt[1] ~= pivot and generate()[2])
end

do
    local events, names = {}, {'2', '100', '100', 'false', 'nil', '~missing', '—'}
    for i, value in ipairs({2, 100, '100', false, 'nil', '~missing'}) do
        events[i] = {group = value, attacker_name = value, damage = i}
    end
    events[7] = {damage = 7}
    local archive = session('mixed-pivot-groups', events, {})
    local template = {id = 'mixed-pivot-groups', dataset_name = 'pivot', columns = {'group'}, rows = {'attacker_name'},
        values = {{type = 'sum', label = 'Damage', field_name = 'damage', visible = true}},
    }
    local generated = fixture.observe(reports.generate_report(archive, template, false))
    pump(generated)
    local pivot = assert(generated.value, tostring(generated.error and generated.error.error))[1]
    assert(#pivot.rows == #names and #pivot.columns == #names)
    local measure = pivot.values_as_rows[1]
    for i, name in ipairs(names) do
        assert(pivot.rows[i].name == name and pivot.columns[i].name == name)
        assert(measure.values[i] == i and measure.children[i].values[i] == i)
        assert(measure.children[i].values[i % #names + 1] == '—')
    end
end

do
    local first = {group = 'one', attacker_name = 'actor', damage = 10}
    local second = {group = 'one', attacker_name = 'actor', damage = 1}
    local template = {id = 'keyed-pivot', dataset_name = 'pivot', columns = {'group'}, rows = {'attacker_name'},
        values = {{type = 'sum', label = 'Damage', field_name = 'damage', visible = true}},
    }
    for _, events in ipairs({{['event-a'] = first, ['event-b'] = second}, {[1] = first, [5] = second}}) do
        local archive = session('keyed-pivot', events, {})
        local function generate()
            local result = fixture.observe(reports.generate_report(archive, template, false))
            pump(result)
            assert(not result.error)
            return result.value
        end
        local initial = generate()
        local measure = initial[1].values_as_rows[1]
        assert(measure.values[1] == 11 and measure.children[1].name == 'actor' and measure.children[1].values[1] == 11)
        local keys = archive.report_template_hash_lookup
        keys[template.id] = keys[template.id]:gsub('^pdi%-audit%-6:', 'pdi-audit-5:')
        local rebuilt = generate()
        assert(not rebuilt[2] and rebuilt[1] ~= initial[1] and generate()[2])
    end
end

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
    gear_trait = {buffs = {gear_buff = true}}, ranged_trait = {buffs = {ranged_buff = true}},
}
package.loaded['scripts/settings/buff/buff_templates'] = {
    known_buff = {name = 'known_buff', buff_category = 'talents', child_buff_template = 'child_buff',
        display_title = 'loc_same_buff', title = 'not the display title'},
    child_buff = {name = 'child_buff', buff_category = 'talents', display_title = '', title = 'loc_same_buff'},
    gear_buff = {name = 'gear_buff', child_buff_template = 'gear_child'},
    gear_child = {name = 'gear_child'},
    ranged_buff = {name = 'ranged_buff'},
    gadget_stamina_regeneration = {class_name = 'buff', buff_category = 'gadget', stat_buffs = {stamina = 0.2}},
    player_toughness_node_buff_medium_4 = {class_name = 'buff', stat_buffs = {toughness = 15}},
    triggered = {class_name = 'server_only_proc_buff'},
    finite = {class_name = 'buff', duration = 5, check_active_func = function() return true end},
    conditional = {class_name = 'buff', conditional_stat_buffs_func = function() return true end},
    aura = {class_name = 'buff', stat_buffs = {damage = 0.1}},
    no_grant = {class_name = 'buff', stat_buffs = {damage = 0.1}},
    scripted = {class_name = 'buff', buff_category = 'gadget', stat_buffs = {stamina = 0.1},
        update_func = function() end},
}
package.loaded['scripts/settings/ability/archetype_talents/archetype_talents'] = {
    fixture_archetype = {
        fixture_ability = {display_name = 'loc_fixture_ability', player_ability = {
            ability = package.loaded['scripts/settings/ability/player_abilities/player_abilities'].fixture_charge}},
        fixture_talent = {buff_template_name = 'known_buff', display_name = 'joined talent'},
        toughness = {passive = {buff_template_name = 'player_toughness_node_buff_medium_4'}},
        damage_aura = {coherency = {buff_template_name = 'aura', is_aura = true}},
        recorded_talent = {display_name = 'Recorded talent', icon = 'recorded_icon'},
        shared_talent = {display_name = 'First label'},
    },
    other_archetype = {shared_talent = {display_name = 'Second label'}},
}
NetworkLookup = {
    buff_templates = {'known_buff', 'unknown_buff', 'child_buff'},
    player_inventory_slot_names = {'none', 'slot_attachment_1', 'slot_attachment_2', 'slot_attachment_3'},
    archetype_talent_names = {'n/a', 'fixture_talent', 'recorded_talent'},
}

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

local items = {known = {trait = 'known_trait'}, unknown = {trait = 'unknown_trait'}, orphan = {trait = 'orphan_trait'},
    gear = {trait = 'gear_trait'}, ranged = {trait = 'ranged_trait'}}
local cached_items, item_version
item_version = 'initial'
pdi.save_manager = {save = function() end}
Managers.backend = {interfaces = {master_data = {items_cache = function()
    return {get_cached = function() return cached_items end, get_version = function() return item_version end}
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
local categories = start_lookups(breeds, items)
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
local enriched = {info = {session_id = 'e', game_version = APPLICATION_SETTINGS.game_version}, datasources = {
    PlayerProfiles = {p = {name = 'Player', character_id = 'id', loadout = {slot_primary = {__master_item = {
        item_type = 'WEAPON_MELEE', display_name = 'Sword',
        perks = {{id = 'missing'}, {id = 'unknown'}, {id = 'orphan'}, {id = 'known'}},
    }}}}},
    PlayerUnitMoodExtension = {{player_unit_uuid = 'p', mood_type = 'other'},
        {player_unit_uuid = 'p', mood_type = 'suppression_low'},
        {player_unit_uuid = 'p', mood_type = 'suppression_low', suppression_source = 'network'},
        {player_unit_uuid = 'p', mood_type = 'suppression_high', suppression_source = 'authority'}},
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
            attack_result = 'died', actual_health_damage = 25},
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
        assert(#rows == 3 and rows[1].suppression_type == 'suppression low' and rows[3].suppression_type == 'suppression high')
    elseif key == 'player_buffs' then
        assert(rows[1].source_name == 'perk' and rows[1].source_item_name == 'Sword')
        assert(rows[2].source_category == 'Generic' and rows[3].source_category == 'Generic')
    end
end

do
    local template = datasets.registered_datasets[builtins.player_buff_uptime.name]
    local archive = session('uptime-prefix')
    local function block(player, name, observed, bins)
        return {kind = 'block', player = player, player_name = name, observed_seconds = observed,
            buffs = bins and {stable_template = bins} or {}}
    end
    local source = {
        {kind = 'capture_start'},
        block('first', 'Old name', 40, {['1'] = 30, ['0'] = 700, ['1.5'] = 700, bad = 700}),
        block('first', 'First', 30, {['2'] = 20, ['3'] = math.huge, ['4'] = 0, ['5'] = -1}),
        block('first', '', 30),
        block('other', 'Other', 40, {['3'] = 8}),
        block('neither', 'Neither', 0, {['1'] = 99}),
        block('neither', 'Neither', 0 / 0, {['1'] = 99}),
        block('neither', 'Neither', math.huge, {['1'] = 99}),
    }
    archive.datasources.PlayerBuffUptime = source
    local request = fixture.observe(datasets.generate_dataset(archive, template, false))
    fixture.pump() -- Schedule the immutable prefix before appending.
    source[#source + 1] = block('first', 'Appended', 100, {['1'] = 100})
    pump(request)
    assert(not request.error and #request.value[1] == 5)
    local levels = {first = {}, other = {}}
    for _, row in ipairs(request.value[1]) do
        assert(row.template_name == 'stable_template' and row.buff_label == 'stable template')
        levels[row.player][row.stack_level] = row
    end
    assert(levels.first[1].active_seconds == 50 and levels.first[1].observed_seconds == 100
        and levels.first[1].uptime == 0.5 and levels.first[1].player_name == 'First')
    assert(levels.first[2].active_seconds == 20 and levels.first[2].uptime == 0.2)
    for i = 1, 3 do
        local row = levels.other[i]
        assert(row.active_seconds == 8 and row.observed_seconds == 40 and row.uptime == 0.2)
    end
    local absent = session('uptime-missing')
    local missing = fixture.observe(datasets.generate_dataset(absent, template, false))
    pump(missing)
    assert(not missing.error and not next(missing.value[1]))

    local eligible = true
    local cancelled = fixture.observe(datasets.generate_dataset(archive, template, true, nil,
        function() return eligible end))
    fixture.pump(); coroutines.update(); fixture.pump()
    assert(not cancelled.done)
    eligible = false
    pump(cancelled)
    assert(cancelled.error == coroutines.cancelled and archive.datasets[template.name] == request.value[1])

    local report = {id = 'live-uptime', dataset_name = template.name, columns = {'player'}, rows = {},
        values = {{field_name = 'active_seconds', type = 'sum', label = 'Seconds', visible = true}}}
    local live = session('live-uptime')
    local live_source = {{kind = 'capture_start'}}
    live.datasources.PlayerBuffUptime = live_source
    local capture = pdi.datasource_manager.player_buff_uptime_capture
    local is_active, flush = capture.is_active, capture.flush
    capture.is_active = function(owner) return owner == live end
    capture.flush = function(owner)
        assert(owner == live)
        live_source[#live_source + 1] = block('first', 'First', 10, {['1'] = 5})
    end
    for i = 1, 2 do
        local generated = fixture.observe(reports.generate_report(live, report, false))
        pump(generated)
        assert(not generated.error and not generated.value[2])
        assert(generated.value[1].values_as_rows[1].values[1] == i * 5)
    end
    capture.is_active, capture.flush = is_active, flush
end

local function stock_report(name, id)
    local template = reports.get_report_template(name)
    template.id = id
    return template
end

do
    local archive = session('ability-preview')
    archive.datasources.PlayerProfiles = {
        local_player = {name = 'Local', character_id = 'local'},
        teammate = {name = 'Teammate', character_id = 'team'},
        old = {name = 'Old', character_id = 'old'},
        unavailable = {name = 'Unavailable', character_id = 'unavailable'},
        zero = {name = 'Zero', character_id = 'zero'},
    }
    archive.datasources.PlayerAbilityCoverage = {
        {player_unit_uuid = 'zero', ability_type = 'combat_ability', time = 0,
            equipped_ability = 'fixture_charge', detector_template = 'fixture_charge',
            detector_supported = true, capture_source = 'native_ability_use'},
        {player_unit_uuid = 'local_player', ability_type = 'combat_ability', time = 0,
            equipped_ability = 'fixture_charge', detector_template = 'fixture_charge',
            detector_supported = true, capture_source = 'native_ability_use'},
        {player_unit_uuid = 'teammate', ability_type = 'grenade_ability', time = 1,
            equipped_ability = 'veteran_frag_grenade', detector_template = 'frag_grenade',
            detector_supported = true, capture_source = 'husk_weapon_action'},
        {player_unit_uuid = 'teammate', ability_type = 'grenade_ability', time = 10,
            equipped_ability = 'veteran_krak_grenade', detector_template = 'krak_grenade',
            detector_supported = true, capture_source = 'husk_weapon_action'},
        {player_unit_uuid = 'unavailable', ability_type = 'combat_ability', time = 0,
            equipped_ability = 'fixture_unsupported', detector_supported = false},
        {player_unit_uuid = 'unavailable', ability_type = 'grenade_ability', time = 0,
            equipped_ability = 'dauntless_dummy_ability_resource_pool', detector_supported = false},
    }
    archive.datasources.PlayerAbilities = {
        {player_unit_uuid = 'local_player', ability_type = 'combat_ability', ability_name = 'fixture_charge',
            event_kind = 'native_use', charges_spent = 2, time = 2, capture_source = 'native_ability_use'},
        {player_unit_uuid = 'local_player', ability_type = 'combat_ability', charge_delta = -2, time = 2},
        {player_unit_uuid = 'local_player', ability_type = 'grenade_ability', ability_name = 'psyker_smite',
            event_kind = 'native_use', time = 3, action_name = 'action_use_power', capture_source = 'native_weapon_action'},
        {player_unit_uuid = 'local_player', ability_type = 'grenade_ability', ability_name = 'psyker_smite',
            event_kind = 'native_use', time = 4, action_name = 'action_use_power',
            previous_action_name = 'action_charge_target_sticky', capture_source = 'native_weapon_action'},
        {player_unit_uuid = 'local_player', ability_type = 'grenade_ability', ability_name = 'psyker_smite',
            event_kind = 'native_use', time = 5, action_name = 'action_use_power',
            previous_action_name = 'action_charge_target_lock_on', capture_source = 'native_weapon_action'},
        {player_unit_uuid = 'teammate', ability_type = 'grenade_ability', ability_name = 'frag_grenade',
            event_kind = 'release', action_name = 'action_underhand_throw_grenade', time = 4},
        {player_unit_uuid = 'teammate', ability_type = 'grenade_ability', ability_name = 'frag_grenade',
            event_kind = 'release', time = 11},
        {player_unit_uuid = 'teammate', ability_type = 'grenade_ability', ability_name = 'krak_grenade',
            event_kind = 'release', action_name = 'action_throw_grenade', time = 12},
        {player_unit_uuid = 'teammate', ability_type = 'grenade_ability', ability_name = 'krak_grenade',
            event_kind = 'deployment_attempt', time = 13},
        {player_unit_uuid = 'old', ability_type = 'grenade_ability', ability_name = 'psyker_throwing_knives',
            event_kind = 'release', action_name = 'action_rapid_zoomed'},
        {player_unit_uuid = 'old', ability_type = 'grenade_ability', charge_delta = -1},
        {player_unit_uuid = 'old', ability_type = 'grenade_ability', ability_name = 'psyker_throwing_knives',
            event_kind = 'injection_attempt'},
        {player_unit_uuid = 'unavailable', ability_type = 'combat_ability', ability_name = 'fixture_unsupported',
            event_kind = 'native_use', charges_spent = 1, time = 1},
    }
    sources.add_datasources(archive)
    local template = datasets.registered_datasets[builtins.player_ability_preview.name]
    local result = fixture.observe(datasets.generate_dataset(archive, template, false)); pump(result)
    assert(not result.error)
    local rows = result.value[1]
    local seeds, uses, use_count = {}, {}, {}
    for _, value in ipairs(rows) do
        assert(value.ability_name ~= 'dauntless_dummy_ability_resource_pool')
        if value.evidence_kind == 'coverage' then
            seeds[value.ability_name] = value
            assert(value.use_variant == nil)
        elseif value.observed_uses == 1 or value.legacy_ability_events == 1 then
            uses[value.ability_name] = value
            use_count[value.ability_name] = (use_count[value.ability_name] or 0) + 1
        end
    end
    assert(seeds.fixture_charge.ability_label == 'loc_fixture_ability'
        and seeds.fixture_charge.observed_uses == 0 and seeds.fixture_charge.charges_spent == 0)
    assert(seeds.fixture_unsupported == nil)
    assert(uses.fixture_unsupported.observed_uses == 1 and uses.fixture_unsupported.charges_spent == 1)
    assert(use_count.veteran_frag_grenade == 1 and use_count.veteran_krak_grenade == 1
        and uses.veteran_frag_grenade.use_variant == 'mloc_ability_variant_underhand'
        and uses.veteran_krak_grenade.use_variant == 'mloc_ability_variant_overhand')
    assert(uses.psyker_throwing_knives.legacy_ability_events == 1
        and uses.psyker_throwing_knives.observed_uses == nil
        and uses.psyker_throwing_knives.use_variant == 'mloc_ability_variant_zoomed')
    local pivot = {
        id = 'ability-preview-audit', dataset_name = template.name, report_type = 'pivot_table',
        columns = {'player'}, rows = {'ability_name', 'use_variant'}, filters = {'player ~ nil'},
        values = {
            {field_name = 'observed_uses', type = 'sum', label = 'Uses', visible = true, format = 'number'},
            {field_name = 'charges_spent', type = 'sum', label = 'Charges', visible = true, format = 'number'},
            {field_name = 'legacy_ability_events', type = 'sum', label = 'Legacy', visible = true, format = 'number'},
        },
    }
    local generated = fixture.observe(reports.generate_report(archive, pivot, false)); pump(generated, 400)
    assert(not generated.error)
    local groups = generated.value[1].data.child_rows
    local local_values = groups.fixture_charge.child_columns['local'].values
    assert(local_values[1] == '1' and local_values[2] == '2' and local_values[3] == '—')
    local totals = generated.value[1].data.child_columns['local'].values
    assert(totals[1] == '4' and totals[2] == '—')
    local burst = groups.psyker_smite
    assert(burst.child_columns['local'].values[1] == '3')
    for _, key in ipairs({'target_first', 'charge_first', 'unknown'}) do
        assert(burst.child_rows['mloc_ability_variant_' .. key].child_columns['local'].values[1] == '1')
    end
    local zero_values = groups.fixture_charge.child_columns.zero.values
    assert(zero_values[1] == '0' and zero_values[2] == '0' and zero_values[3] == '—')
    local captured_cost = groups.fixture_unsupported.child_columns.unavailable.values
    assert(captured_cost[1] == '1' and captured_cost[2] == '1')
    local teammate_values = groups.veteran_frag_grenade.child_columns.team.values
    assert(teammate_values[1] == '1' and teammate_values[2] == '—' and teammate_values[3] == '—')
    local old_values = groups.psyker_throwing_knives.child_columns.old.values
    assert(old_values[1] == '—' and old_values[2] == '—' and old_values[3] == '1')
end

do
    local archive = session('ability-preview-legacy')
    archive.datasources.PlayerProfiles = {p = {name = 'Old teammate', character_id = 'old'}}
    archive.datasources.PlayerAbilities = {
        {player_unit_uuid = 'p', ability_type = 'grenade_ability', charge_delta = -2, time = 3},
        {player_unit_uuid = 'p', ability_type = 'grenade_ability', charge_delta = -1, time = 4},
        {player_unit_uuid = 'p', ability_type = 'grenade_ability', charge_delta = 1, time = 5},
    }
    local template = stock_report('mloc_player_abilities_report', 'legacy-ability-observations')
    local generated = fixture.observe(reports.generate_report(archive, template, false)); pump(generated)
    assert(not generated.error)
    local report = generated.value[1]
    assert(#report.values_as_rows == 1 and report.values_as_rows[1].name == 'mloc_ability_legacy_events'
        and report.values_as_rows[1].values[1] == '2')
end

do
    local archive = session('skull-syringe-variants')
    archive.datasources.PlayerProfiles = {p = {name = 'Player', character_id = 'id'}}
    archive.datasources.PlayerAbilityCoverage = {
        {player_unit_uuid = 'p', ability_type = 'combat_ability', time = 0, equipped_ability = 'dauntless_syringe',
            detector_template = 'dauntless_syringe', detector_supported = true},
        {player_unit_uuid = 'p', ability_type = 'grenade_ability', time = 0, equipped_ability = 'cryptic_servo_skull_order',
            detector_template = 'cryptic_servo_skull_order', detector_supported = true},
    }
    local events = {}
    local function use(slot, name, kind, action, previous, mode)
        events[#events + 1] = {player_unit_uuid = 'p', ability_type = slot, time = #events + 1,
            ability_name = name, event_kind = kind, action_name = action,
            previous_action_name = previous, skull_order_mode = mode}
    end
    local syringe, skull = 'dauntless_syringe', 'cryptic_servo_skull_order'
    use('combat_ability', syringe, 'injection_attempt', 'action_use_syringe', 'action_lunge_start')
    use('combat_ability', syringe, 'injection_confirmed', 'action_use_syringe', 'action_lunge_start')
    use('combat_ability', syringe, 'native_use', 'action_use_syringe', 'action_select_lunge_or_use')
    use('combat_ability', syringe, 'injection_confirmed', 'action_use_syringe')
    use('grenade_ability', skull, 'cast', 'flamethrower', nil, 'cone')
    use('grenade_ability', skull, 'native_use', 'action_companion_start_ability', nil, 'circle')
    use('grenade_ability', skull, 'cast', 'flamethrower')
    use('grenade_ability', skull, 'cast', 'inject_ally')
    archive.datasources.PlayerAbilities = events
    local template = stock_report('mloc_player_abilities_report', 'skull-syringe-variants')
    local generated = fixture.observe(reports.generate_report(archive, template, false)); pump(generated, 400)
    assert(not generated.error)
    local groups = generated.value[1].data.child_rows
    local function expect_variants(row, expected)
        assert(row.child_columns.id.values[1] == tostring(#expected))
        for _, name in ipairs(expected) do
            assert(row.child_rows['mloc_ability_variant_' .. name].child_columns.id.values[1] == '1')
        end
    end
    expect_variants(groups.mloc_combat_ability.child_rows[syringe], {'injection_close', 'injection_lunge', 'unknown'})
    expect_variants(groups.mloc_blitz_ability.child_rows[skull], {'flame_cone', 'flame_circle', 'flamethrower', 'inject_ally'})
end

local function legacy_buff_report(id)
    local report = utilities.safe_clone(fixture.load('modules/stock_buff_report.lua').legacy)
    report.id = id
    return report
end

local function generate_report(session, template, cache_hit)
    local generated = fixture.observe(reports.generate_report(session, template, false))
    pump(generated)
    assert(not generated.error, template.name or template.id)
    assert(generated.value[2] == cache_hit, template.id .. ': unexpected cache status')
    return generated.value[1].data
end

do
    local template = stock_report('mloc_player_slots_report', 'slots')
    local archive = session('slots')
    archive.datasources.PlayerProfiles = {
        local_unit = {name = 'Local', character_id = 'local_player'},
        remote_unit = {name = 'Remote', character_id = 'remote_player'},
        replacement = {name = 'Local', character_id = 'local_player'},
    }
    local function event(unit, name, slot, time)
        return {player_unit_uuid = unit, event = 'player_' .. name, slot_name = slot, time = time}
    end
    local primary, secondary, other = 'slot_primary', 'slot_secondary', 'slot_pocketable'
    archive.datasources.VisualLoadoutSystem = {
        event('local_unit', 'wield_slot_local', primary, 10),
        event('remote_unit', 'unwield_slot', primary, 10),
        event('remote_unit', 'wield_slot', secondary, 11),
        event('local_unit', 'wield_slot_local', primary, 12),
        event('local_unit', 'unwield_slot_local', primary, 14),
        event('local_unit', 'wield_slot_local', secondary, 15),
        event('remote_unit', 'wield_slot', primary, 15),
        event('remote_unit', 'unwield_slot', secondary, 15),
        event('remote_unit', 'unwield_slot', primary, 18),
        event('local_unit', 'unwield_slot_local', secondary, 20),
        event('replacement', 'wield_slot_local', other, 30),
    }
    local rows = generate_report(archive, template, false).child_rows
    local p, s = rows['slot primary'].child_columns, rows['slot secondary'].child_columns
    assert(p.local_player.values[1] == '0' and p.local_player.values[2] == '0:04.0')
    assert(s.local_player.values[1] == '1' and s.local_player.values[2] == '0:05.0')
    assert(s.remote_player.values[1] == '0' and s.remote_player.values[2] == '0:04.0')
    assert(p.remote_player.values[1] == '1' and p.remote_player.values[2] == '0:03.0')
    local tail = rows['slot pocketable'].child_columns.local_player.values
    assert(tail[1] == '0' and tail[2] == '—')
end

do
    local template = stock_report('mloc_player_suppression_report', 'suppression')
    local pivot = generate_report(enriched, template, false)
    local low, high = pivot.child_rows.low, pivot.child_rows.high
    assert(low.child_columns.id.values[1] == '2' and high.child_columns.id.values[1] == '1')
    assert(not low.child_rows and not high.child_rows)
    template.id = 'suppression-custom-source'
    template.rows[2] = 'suppression_source'
    local custom = generate_report(enriched, template, false).child_rows
    assert(custom.low.child_rows.legacy.child_columns.id.values[1] == '1')
    assert(custom.low.child_rows.network.child_columns.id.values[1] == '1')
    assert(custom.high.child_rows.authority.child_columns.id.values[1] == '1')
end

do
    local original_localize = mod.localize
    local strings = fixture.load('Power_DI_localization.lua')
    function mod:localize(key, ...)
        local entry = strings[key]
        return entry and string.format(entry.en, ...) or original_localize(self, key, ...)
    end
    local template = stock_report('mloc_player_buffs_report', 'buff-uptime')
    template.template_name, template.name = template.name, 'My buff report'
    local archive = session('uptime-pivot')
    local function gear(item_type, id)
        return {__master_item = {item_type = item_type, traits = {{id = id}}}}
    end
    archive.datasources.PlayerProfiles = {
        unit = {character_id = 'alpha', name = 'Saved Alpha', loadout = {
            slot_primary = gear('WEAPON_MELEE', 'gear'), slot_secondary = gear('WEAPON_RANGED', 'ranged'),
        }},
        other = {character_id = 'beta', loadout = {
            slot_attachment_1 = gear('GADGET', 'gear'), slot_attachment_2 = gear('GADGET', 'gear'),
        }},
        remote = {character_id = 'remote', name = 'Remote', loadout = {slot_attachment_1 = gear('GADGET', 'gear')}},
    }
    local source = {
        {kind = 'capture_start'},
        {kind = 'block', player = 'alpha', player_name = 'Alpha', observed_seconds = 50, buffs = {
            known_buff = {['1'] = 30, ['2'] = 20}, child_buff = {['1'] = 12}, deep_buff = {['10'] = 5},
            gear_buff = {['1'] = 3}, ranged_buff = {['1'] = 4},
        }},
        {kind = 'block', player = 'alpha', observed_seconds = 50, buffs = {}},
        {kind = 'block', player = 'beta', player_name = 'Beta', observed_seconds = 20, buffs = {
            known_buff = {['1'] = 5},
            gear_child = {['1'] = 4},
        }},
    }
    archive.datasources.PlayerBuffUptime = source
    local data = generate_report(archive, template, false)
    local report = archive.reports[template.id]
    local heading = report.values_as_rows[1]
    assert(heading.name == 'mloc_buff_observed_uptime' and not next(heading.values))
    assert(#report.columns == 2 and report.columns[1].key == 'alpha' and report.columns[2].key == 'beta'
        and report.columns[2].player_name == 'Beta')
    assert(data.child_columns.alpha.values[1] == nil and data.child_columns.beta.values[1] == nil)
    local rows = {}
    for _, category in ipairs(heading.children) do
        assert(not next(category.values))
        for _, activity in ipairs(category.children) do
            assert(activity.key == 'unknown' and activity.name == 'Unknown' and not next(activity.values))
            for _, row in ipairs(activity.children) do rows[row.key] = row end
        end
    end
    local function unknown_buffs(pivot, category)
        return pivot.child_rows[category].child_rows.unknown.child_rows
    end
    assert(unknown_buffs(data, 'mloc_melee_weapon').gear_buff.child_columns.alpha.values[1] == '3.0%')
    assert(unknown_buffs(data, 'mloc_ranged_weapon').ranged_buff.child_columns.alpha.values[1] == '4.0%')
    assert(unknown_buffs(data, 'mloc_curio').gear_child.child_columns.beta.values[1] == '20.0%')
    assert(unknown_buffs(data, 'Generic').deep_buff and unknown_buffs(data, 'Talent').known_buff)
    local stacked, solo, deep = rows.known_buff, rows.child_buff, rows.deep_buff
    assert(stacked.name == 'loc_same_buff' and solo.name == stacked.name and stacked.key ~= solo.key)
    assert(stacked.values[1] == '50.0%' and stacked.values[2] == '25.0%')
    assert(stacked.children[1].name == 'Stack 1+' and stacked.children[1].values[1] == '50.0%')
    assert(stacked.children[2].name == 'Stack 2+' and stacked.children[2].values[1] == '20.0%'
        and stacked.children[2].values[2] == '—')
    assert(not solo.children and solo.values[1] == '12.0%' and solo.values[2] == '—'
        and unknown_buffs(data, 'Talent').child_buff.child_rows['~n1'])
    assert(deep.name == 'deep buff' and deep.children[2].name == 'Stack 2+' and deep.children[10].name == 'Stack 10+')
    assert(deep.children[8].values[1] == '5.0%')
    generate_report(archive, template, true)

    local custom = utilities.safe_clone(template)
    custom.id = 'custom-uptime'
    custom.rows = {'template_name', 'stack_level'}
    custom.filters[2] = 'arg1.template_name = "child_buff"'
    generate_report(archive, custom, false)
    local custom_report = archive.reports[custom.id]
    assert(#custom_report.rows == 1 and custom_report.rows[1].key == 'child_buff'
        and custom_report.rows[1].name == 'loc_same_buff' and custom_report.rows[1].children[1].name == 'Stack 1+')

    local old = session('legacy-buff-pivot')
    old.datasources.PlayerProfiles = archive.datasources.PlayerProfiles
    old.datasources.PlayerBuffExtension = {{unit_uuid = 'unit', event = 'add_buff'},
        {unit_uuid = 'unit', event = 'remove_buff'}}
    local legacy_data = generate_report(old, template, false)
    local legacy = old.reports[template.id]
    assert(legacy_data.child_columns.alpha.values[1] == '2' and legacy.values_as_rows[1].name == 'mloc_buff_events_legacy')
    assert(legacy.template.id == template.id and legacy.template.name == template.name
        and legacy.template.template_name == template.template_name
        and legacy.template.rows[1] == 'source_category')
    assert(template.rows[1] == 'source_category' and template.values[1].type == 'max')
    generate_report(old, template, true)
    old.datasources.PlayerBuffUptime = {}
    generate_report(old, template, true)
    assert(reports.effective_template(old, custom) == custom)

    -- Same archive object, different append prefix after recovery.
    old.datasources.PlayerBuffUptime = source
    datasets.invalidate_session(old)
    local recovered = generate_report(old, template, false)
    assert(old.reports[template.id] ~= legacy and old.reports[template.id].values_as_rows[1].name == heading.name)
    assert(unknown_buffs(recovered, 'Talent').known_buff.child_columns.alpha.values[1] == '50.0%')

    archive.datasources.PlayerProfiles.conflict = {character_id = 'alpha',
        loadout = {slot_attachment_1 = gear('GADGET', 'gear')}}
    datasets.invalidate_session(archive)
    local ambiguous = generate_report(archive, template, false)
    assert(not ambiguous.child_rows.mloc_melee_weapon
        and unknown_buffs(ambiguous, 'Generic').gear_buff.child_columns.alpha.values[1] == '3.0%')

    for i, no_data in ipairs({{}, {{kind = 'block', player = 'remote', observed_seconds = 0, buffs = {}}}}) do
        table.insert(no_data, 1, {kind = 'capture_start'})
        local empty = session('uptime-empty-' .. i)
        empty.datasources.PlayerBuffExtension = old.datasources.PlayerBuffExtension
        empty.datasources.PlayerBuffUptime = no_data
        generate_report(empty, template, false)
        local pivot = empty.reports[template.id]
        assert(#pivot.rows == 0 and #pivot.columns == 0 and pivot.values_as_rows[1].name == 'mloc_buff_no_uptime')
    end
    local activity_archive = session('uptime-activity')
    local expected = {
        gadget_stamina_regeneration = 'passive',
        player_toughness_node_buff_medium_4 = 'passive',
        triggered = 'timed_or_proc', finite = 'timed_or_proc',
        conditional = 'conditional', aura = 'conditional',
        no_grant = 'unknown', missing_template = 'unknown', scripted = 'unknown',
    }
    local histogram = {}
    for name in pairs(expected) do histogram[name] = {['1'] = 10} end
    activity_archive.datasources.PlayerBuffUptime = {
        {kind = 'capture_start'},
        {kind = 'block', player = 'alpha', observed_seconds = 10, buffs = histogram},
    }
    local activity_report = utilities.safe_clone(template)
    activity_report.id = 'uptime-activity'
    activity_report.rows = {'buff_activity_type', 'template_name'}
    activity_report.filters[2] = 'arg1.buff_activity_type ~ "passive"'
    local filtered = generate_report(activity_archive, activity_report, false)
    local categorized = activity_archive.datasets[template.dataset_name]
    assert(#categorized == table.size(expected))
    for _, row in ipairs(categorized) do
        assert(row.buff_activity_type == expected[row.template_name] and row.uptime == 1)
        if row.buff_activity_type ~= 'passive' then
            assert(filtered.child_rows[row.buff_activity_type].child_rows[row.template_name])
        end
    end
    assert(not filtered.child_rows.passive)
    local labels = {timed_or_proc = 'Timed / proc', conditional = 'Conditional', unknown = 'Unknown'}
    for _, row in ipairs(activity_archive.reports[activity_report.id].rows) do assert(row.name == labels[row.key]) end
    mod.localize = original_localize
end

do
    local function row(group, damage) return {group = group, damage = damage, player = 'player'} end
    local archive = session('max-nil', {
        row('early_nil'), row('early_nil', -9), row('early_nil', -4),
        row('late_nil', -6), row('late_nil', -8), row('late_nil'),
        row('all_nil'), row('all_nil'),
    }, {})
    local report = {id = 'maximum', dataset_name = template.name, columns = {'player'}, rows = {'group'},
        values = {{field_name = 'damage', type = 'max', label = 'Damage', visible = true, format = 'number'}}}
    local data = generate_report(archive, report, false)
    assert(data.child_columns.player.values[1] == '-4')
    assert(data.child_rows.early_nil.child_columns.player.values[1] == '-4')
    assert(data.child_rows.late_nil.child_columns.player.values[1] == '-6')
    assert(data.child_rows.all_nil.child_columns.player.values[1] == '—')
end

do
    local function curio(name)
        return {__master_item = {item_type = 'GADGET', display_name = name, perks = {{id = 'known'}}}}
    end
    local function buff(slot, id)
        return {unit_uuid = 'p', event = 'add_buff', buff_template_id = id or 1, optional_item_slot_id = slot}
    end
    local events = {buff(2), buff(3), buff(2, 3), buff(), buff(4), buff(99), buff(1)}
    local archive = {
        info = {session_id = 'buff-slots', game_version = APPLICATION_SETTINGS.game_version},
        datasources = {
            PlayerProfiles = {p = {name = 'Player', character_id = 'id', loadout = {
                slot_attachment_1 = curio('First curio'), slot_attachment_2 = curio('Second curio'),
            }}},
            PlayerBuffExtension = events,
        },
    }
    sources.add_datasources(archive)
    datasets.prepare_session(archive); reports.prepare_session(archive)
    local template = legacy_buff_report('buff-slots')
    template.rows = {'source_item_name'}
    local pivot = generate_report(archive, template, false)
    local rows = archive.datasets[template.dataset_name]
    for i, item in ipairs({'First curio', 'Second curio', 'First curio', 'Unknown', 'Unknown', 'Unknown', 'Unknown'}) do
        assert(rows[i].source_item_name == item, 'buff source at row '..i)
    end
    assert(pivot.child_columns.id.values[1] == '7')
    assert(pivot.child_rows['First curio'].child_columns.id.values[1] == '2')
    assert(pivot.child_rows['Second curio'].child_columns.id.values[1] == '1')
    assert(pivot.child_rows.Unknown.child_columns.id.values[1] == '4')
    assert(events[1].optional_item_slot_id == 2 and events[2].optional_item_slot_id == 3)
    generate_report(archive, template, true)

    -- Do not decode a saved slot index against a different game build.
    local old = {info = {session_id = 'buff-old-slots', game_version = 'different-build'}, datasources = archive.datasources}
    datasets.prepare_session(old); reports.prepare_session(old)
    local old_pivot = generate_report(old, template, false)
    assert(old_pivot.child_rows.Unknown.child_columns.id.values[1] == '7')
end

do
    local version = APPLICATION_SETTINGS.game_version
    local events = {
        {unit_uuid = 'p', event = 'add_buff', buff_template_id = 1, optional_parent_buff_id = 3},
        {unit_uuid = 'p', event = 'add_buff', buff_template_id = 1, optional_parent_buff_id = 3,
            buff_template_name = 'child_buff', parent_buff_template_name = 'known_buff'},
        {unit_uuid = 'p', event = 'remove_buff', buff_template_id = 1, optional_parent_buff_id = 3,
            buff_template_name = 'retired_buff', parent_buff_template_name = 'retired_parent'},
        {unit_uuid = 'p', event = 'add_buff', buff_template_id = 99},
    }
    local archive = {
        info = {session_id = 'buff-identity', game_version = version},
        datasources = {PlayerProfiles = enriched.datasources.PlayerProfiles, PlayerBuffExtension = events},
    }
    sources.add_datasources(archive)
    datasets.prepare_session(archive); reports.prepare_session(archive)
    local template = legacy_buff_report('buff-identity')
    template.rows = {'template_name', 'parent_template_name'}
    local initial = generate_report(archive, template, false)
    local rows = archive.datasets[template.dataset_name]
    assert(rows[1].template_name == 'known_buff' and rows[1].parent_template_name == 'child_buff')
    assert(rows[2].template_name == 'child_buff' and rows[2].parent_template_name == 'known_buff'
        and rows[2].parent_buff_category == 'talents')
    assert(rows[3].template_name == 'retired_buff' and rows[3].parent_template_name == 'retired_parent'
        and not rows[3].buff_category and not rows[3].parent_buff_category)
    assert(rows[4].template_name == 'Unknown' and not rows[4].parent_template_name)
    assert(initial.child_columns.id.values[1] == '4')
    generate_report(archive, template, true)

    -- The same archive must not reuse a cache generated with another build's lookup.
    APPLICATION_SETTINGS.game_version = 'different-build'
    local pivot = generate_report(archive, template, false)
    local rebuilt = archive.datasets[template.dataset_name]
    assert(rebuilt ~= rows and rebuilt[1].template_name == 'Unknown' and rebuilt[1].parent_template_name == 'Unknown'
        and rebuilt[1].source_name == 'Unknown')
    assert(rebuilt[2].template_name == 'child_buff' and rebuilt[2].parent_template_name == 'known_buff')
    assert(rebuilt[3].template_name == 'retired_buff' and rebuilt[3].parent_template_name == 'retired_parent')
    assert(pivot.child_columns.id.values[1] == '4' and pivot.child_rows.Unknown.child_columns.id.values[1] == '2')
    assert(pivot.child_rows.retired_buff.child_rows.retired_parent.child_columns.id.values[1] == '1')
    assert(events[1].buff_template_id == 1 and events[2].buff_template_name == 'child_buff'
        and not rebuilt[2].buff_template_name and not rebuilt[2].parent_buff_template_name)
    generate_report(archive, template, true)
    APPLICATION_SETTINGS.game_version = version
end

do
    local function event(id, name)
        return {unit_uuid = 'p', event = 'add_buff', buff_template_name = 'known_buff',
            from_talent_id = id, from_talent_name = name}
    end
    local events = {
        event(3), event(2, 'recorded_talent'), event(1), event(), event(999),
        event(2, 'retired_talent'), event(2, 'shared_talent'),
    }
    local version = APPLICATION_SETTINGS.game_version
    local archive = {
        info = {session_id = 'buff-talent', game_version = version},
        datasources = {PlayerProfiles = enriched.datasources.PlayerProfiles, PlayerBuffExtension = events},
    }
    sources.add_datasources(archive)
    datasets.prepare_session(archive); reports.prepare_session(archive)
    local template = legacy_buff_report('buff-talent')
    local pivot = generate_report(archive, template, false)
    local rows = archive.datasets[template.dataset_name]
    for i, expected in ipairs({'Recorded talent', 'Recorded talent', 'perk', 'perk',
        'Unknown', 'retired_talent', 'shared_talent'}) do
        assert(rows[i].source_name == expected, 'buff talent source at row '..i)
    end
    assert(rows[1].source_category == 'Talent' and rows[1].source_icon == 'recorded_icon')
    assert(pivot.child_columns.id.values[1] == '7')
    assert(pivot.child_rows.Talent.child_rows['Recorded talent'].child_columns.id.values[1] == '2')

    APPLICATION_SETTINGS.game_version = 'different-build'
    pivot = generate_report(archive, template, false)
    rows = archive.datasets[template.dataset_name]
    assert(rows[1].source_category == 'Talent' and rows[1].source_name == 'Unknown')
    assert(rows[2].source_name == 'Recorded talent' and pivot.child_columns.id.values[1] == '7')
    assert(pivot.child_rows.Talent.child_rows.Unknown.child_columns.id.values[1] == '2')
    APPLICATION_SETTINGS.game_version = version
end

local attack_template = stock_report('mloc_attack_report', 'attacks')
local tag_template = stock_report('mloc_player_tagging_report', 'tags')
local block_template = stock_report('mloc_player_blocked_report', 'blocks')
local stock_templates = {attack_template, tag_template, block_template}

local function melee_rows(report_data)
    return report_data.child_rows.mloc_1_melee_weapon_damage.child_rows
end

local function rager_damage(rows)
    return rows.mloc_elite.child_rows.mloc_rager.child_columns.id.values[1]
end

local initial_attacks = melee_rows(generate_report(enriched, attack_template, false))
assert(rager_damage(initial_attacks) == '7' and not initial_attacks.mloc_specialist)
local initial_tags = generate_report(enriched, tag_template, false)
assert(initial_tags.child_columns.id.values[1] == '1')
assert(enriched.datasets[tag_template.dataset_name][1].target_name == 'frontier bile spitter')
local initial_blocks = generate_report(enriched, block_template, false)
assert(initial_blocks.child_columns.id.values[1] == '1')
assert(enriched.datasets[block_template.dataset_name][1].enemy_name == 'frontier_bile_spitter')
assert(initial_blocks.child_rows.unknown.child_columns.id.values[1] == '1')
for _, template in ipairs(stock_templates) do generate_report(enriched, template, true) end
generate_report(s, report, true)

do
    local buff_report = legacy_buff_report('buff-item-refresh')
    buff_report.rows = {'source_name'}
    local before = generate_report(enriched, buff_report, false)
    assert(before.child_rows.perk.child_columns.id.values[1] == '1')
    generate_report(enriched, buff_report, true)

    cached_items = utilities.safe_clone(items)
    cached_items.known.fixture_display = 'Updated perk'
    item_version = 'updated'
    pdi.lookup_manager.add_master_item_lookup_table()
    local after = generate_report(enriched, buff_report, false)
    assert(not after.child_rows.perk and after.child_rows['Updated perk'].child_columns.id.values[1] == '1')
    assert(after.child_columns.id.values[1] == before.child_columns.id.values[1])
    generate_report(enriched, buff_report, true)
    generate_report(enriched, tag_template, true)
    generate_report(enriched, attack_template, true)

    cached_items, item_version = items, 'initial'
    pdi.lookup_manager.add_master_item_lookup_table()
end

local updated_breeds = utilities.safe_clone(breeds)
updated_breeds.frontier_bile_spitter = {
    breed_type = 'minion', tags = {special = true, scrambler = true}, faction_name = 'chaos',
    sub_faction_name = 'cultist', game_object_type = 'minion_special_ranged',
    armor_type = 'berserker', display_name = 'loc_breed_fixture_spitter',
}
start_lookups(updated_breeds)

local attacks = melee_rows(generate_report(enriched, attack_template, false))
local spitter_hits = attacks.mloc_specialist.child_rows.loc_breed_fixture_spitter.child_columns.id.values
assert(spitter_hits[1] == '25' and spitter_hits[2] == '1' and rager_damage(attacks) == '7')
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
assert(tags.child_columns.id.values[1] == '1')
assert(spitter_values(tags.child_rows.mloc_tag_known_target.child_rows.enemy)[1] == '1')
assert(spitter_values(generate_report(enriched, block_template, false).child_rows.unknown.child_rows['~missing'])[1] == '1')
generate_report(s, report, true)

start_lookups(utilities.safe_clone(updated_breeds))
for _, template in ipairs(stock_templates) do generate_report(enriched, template, true) end

do
    local archive = session('block-outcomes')
    archive.datasources.PlayerProfiles = enriched.datasources.PlayerProfiles
    archive.datasources.UnitSpawnerManager = enriched.datasources.UnitSpawnerManager
    archive.datasources.PlayerBlockedAttacks = {
        {player_unit_uuid = 'p', attacking_unit_uuid = 'e', attack_type = 'ranged', block_broken = false},
        {player_unit_uuid = 'p', attacking_unit_uuid = 'e', attack_type = 'melee', block_broken = true},
        {player_unit_uuid = 'p', attacking_unit_uuid = 'e', attack_type = 'melee'},
        {player_unit_uuid = 'unresolved', attacking_unit_uuid = 'e', attack_type = 'melee', block_broken = false},
    }
    sources.add_datasources(archive)
    local grouped = generate_report(archive, block_template, false)
    local outcomes = grouped.child_rows
    assert(grouped.child_columns.id.values[1] == '3')
    assert(outcomes.held.child_rows.ranged.child_columns.id.values[1] == '1')
    assert(outcomes.broken.child_rows.melee.child_columns.id.values[1] == '1')
    assert(outcomes.unknown.child_rows.melee.child_columns.id.values[1] == '1')
    assert(not outcomes.broken.child_rows.ranged)
    -- The attack was melee even though the enemy is classified as a ranged specialist.
    assert(spitter_values(outcomes.broken.child_rows.melee)[1] == '1')
    local held_only = utilities.safe_clone(block_template)
    held_only.id, held_only.filters[2] = 'held-only', 'arg1.block_outcome = "held"'
    assert(generate_report(archive, held_only, false).child_columns.id.values[1] == '1')
end

do
    local archive = session('state-intervals')
    archive.datasources.PlayerProfiles = {
        first = {character_id = 'p'}, respawn = {character_id = 'p'}, second = {character_id = 'q'},
    }
    local function state(unit, time, name, previous)
        return {player_unit_uuid = unit, time = time, state_name = name, previous_state_name = previous}
    end
    local events = {
        state('first', 10, 'walking'),
        state('second', 20, 'pounced'),
        state('first', 12, 'knocked_down', 'walking'),
        state('second', 79.99, 'falling', 'pounced'),
        state('first', 17.25, 'dodging', 'knocked_down'),
        state('first', 17.25, 'stunned', 'dodging'),
        state('first', 18, 'falling', 'stunned'),
        state('first', 100, 'walking'), -- No closing observation before the new baseline.
        state('first', 101, 'jumping', 'walking'),
        state('first', 5, 'stunned', 'jumping'), -- Clock reset.
        state('first', 6, 'sprinting', 'walking'), -- Discontinuous state chain.
        state('respawn', 110, 'knocked_down'),
        state('respawn', 111, 'dummy', 'knocked_down'),
        state('respawn', 112, 'walking', 'dummy'),
        state('respawn', 113, 'pounced', 'walking'),
    }
    archive.datasources.PlayerUnitStatus = events
    local template = stock_report('mloc_player_status_report', 'status-intervals')
    local pivot = generate_report(archive, template, false)
    local data = archive.datasets[template.dataset_name]
    assert(data[1].state_entries == 0 and data[1].observed_state_seconds == 2)
    assert(data[3].state_entries == 1 and data[3].observed_state_seconds == 5.25)
    assert(data[5].observed_state_seconds == 0 and data[6].observed_state_seconds == 0.75)
    for _, i in ipairs({4, 7, 9, 10, 11, 12, 13, 15}) do
        assert(data[i].observed_state_seconds == nil, 'unexpected interval at ' .. i)
    end
    assert(data[8].state_entries == 0 and data[10].state_entries == 0 and data[11].state_entries == 0)
    assert(events[1].state_entries == nil and events[3].state_name == 'knocked_down')
    assert(pivot.child_columns.p.values[1] == '0:10.0' and pivot.child_columns.p.values[2] == '6')
    assert(pivot.child_columns.q.values[1] == '1:00.0' and pivot.child_columns.q.values[2] == '1')
    local disabled = pivot.child_rows.mloc_disabled_player_state.child_rows
    assert(disabled['knocked down'].child_columns.p.values[1] == '0:05.3')
    assert(disabled.pounced.child_columns.p.values[1] == '—' and disabled.pounced.child_columns.p.values[2] == '1')
    assert(disabled.pounced.child_columns.q.values[1] == '1:00.0' and disabled.pounced.child_columns.q.values[2] == '0')
    assert(not pivot.child_rows.mloc_other)
    generate_report(archive, template, true)
end

do
    local archive = session('interaction-completions')
    archive.datasources.PlayerProfiles = {sam = {name = 'Sam', character_id = 'sam'}, alex = {name = 'Alex', character_id = 'alex'}}
    archive.datasources.UnitSpawnerManager = {panel = {unit_name = 'control_panel'}}
    local function event(kind, target, result, phase, actor)
        return {interaction_type = kind, interactee_unit_uuid = target, interactor_unit_uuid = actor or 'sam',
            result = result or 'success', event = phase or 'interaction_stopped'}
    end
    archive.datasources.InteracteeSystem = {
        event('revive', 'alex'), event('remove_net', 'alex'), event('rescue', 'missing'),
        event('decoding', 'panel'), event('setup_breach_charge', 'missing'),
        event('health_station', 'station'), event('revive', 'alex', 'failure'),
        event('revive', 'alex', nil, 'interaction_started'), event('default', 'panel'),
        event('revive', 'alex', nil, nil, 'missing'),
    }
    local template = stock_report('mloc_player_interactions_report', 'interactions-by-category')
    local pivot = generate_report(archive, template, false)
    local assistance = pivot.child_rows.mloc_interaction_assistance.child_rows
    local objectives = pivot.child_rows.mloc_interaction_objectives.child_rows
    assert(not pivot.child_columns.alex and pivot.child_columns.sam.values[1] == '6')
    assert(assistance.revive.child_rows.Alex.child_columns.sam.values[1] == '1')
    assert(assistance['remove net'].child_rows.Alex.child_columns.sam.values[1] == '1')
    assert(assistance.rescue.child_rows.mloc_interaction_unknown_teammate.child_columns.sam.values[1] == '1')
    assert(objectives.decoding.child_rows['control panel'].child_columns.sam.values[1] == '1')
    assert(objectives['setup breach charge'].child_rows.mloc_interaction_unknown_object.child_columns.sam.values[1] == '1')
    assert(pivot.child_rows.mloc_interaction_other.child_rows['health station'].child_columns.sam.values[1] == '1')
end

do
    local archive = session('tag-targets')
    archive.datasources.PlayerProfiles = {p = {character_id = 'tagger'}, q = {character_id = 'replier', name = 'Alex'}}
    archive.datasources.UnitSpawnerManager = enriched.datasources.UnitSpawnerManager
    local function tag(event, kind, target, replier, location)
        return {event = event, template_name = kind, tagger_unit_uuid = 'p', target_unit_uuid = target,
            replier_unit_uuid = replier, reply_name = replier and 'ok', target_location = location}
    end
    local events = {
        tag('set_smart_tag', 'enemy', 'e'),
        tag('set_smart_tag', 'location_ping', nil, nil, {1, 2, 3}),
        tag('set_smart_tag', 'enemy', 'missing', nil, {1, 2, 3}),
        tag('smart_tag_reply', 'enemy', 'e', 'q'),
        tag('smart_tag_reply', 'enemy', 'e', 'p'),
        tag('smart_tag_reply', 'enemy', 'e'),
        tag('set_smart_tag_hot_join', 'enemy', 'e'),
        tag('remove_smart_tag', 'enemy', 'e'),
    }
    events[7].replies = {q = 'ok'}
    archive.datasources.SmartTagSystem = events
    local pivot = generate_report(archive, tag_template, false)
    local totals = pivot.child_columns.tagger.values
    assert(totals[1] == '3' and totals[2] == '1' and not pivot.child_columns.replier)
    local groups = pivot.child_rows
    local known = groups.mloc_tag_known_target.child_rows.enemy.child_rows.mloc_specialist
        .child_rows.loc_breed_fixture_spitter.child_rows.loc_breed_fixture_spitter.child_columns.tagger.values
    assert(known[1] == '1' and known[2] == '1')
    assert(groups.mloc_tag_position.child_columns.tagger.values[1] == '1')
    assert(groups.mloc_tag_unresolved_target.child_columns.tagger.values[1] == '1')
    local reply = archive.datasets[tag_template.dataset_name][4]
    assert(reply.replier_player == 'replier' and reply.replier_name == 'Alex' and reply.reply_name == 'ok')
end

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

do
    local raw = {attacking_unit_uuid = 'p', attacked_unit_uuid = 'rager', damage = 10,
        damage_profile_name = 'fixture_blade', attack_type = 'melee', damage_efficiency = 'full',
        attacked_unit_damage_taken = 20, hit_world_position = {1, 2, 3}, retained_metadata = {source = 'fixture'}}
    local archive = damage_archive('attack-projected-prefix', {raw})
    local template = datasets.get_dataset_template(attack_template.dataset_name)
    local pending = fixture.observe(datasets.generate_dataset(archive, template, true))
    fixture.pump()
    coroutines.update()
    fixture.pump()
    assert(not pending.done, 'the first projection must still be in flight')
    archive.datasources.AttackReportManager[2] = {attacking_unit_uuid = 'p', attacked_unit_uuid = 'rager', damage = 5}
    pump(pending)
    assert(not pending.error and #pending.value[1] == 1)
    local row = pending.value[1][1]
    assert(row.attacker_player == 'id' and row.defender_class == 'mloc_rager' and row.damage == 10
        and row.attack_type == 'melee' and row.damage_efficiency == 'full' and row.attacked_unit_damage_taken == 20)
    assert(not row.hit_world_position and not row.attacked_unit_uuid and raw.hit_world_position[1] == 1)
    row.retained_metadata.source = 'changed'
    assert(raw.retained_metadata.source == 'fixture')
    local refreshed = fixture.observe(datasets.generate_dataset(archive, template, true))
    pump(refreshed)
    assert(not refreshed.error and #refreshed.value[1] == 2 and refreshed.value[1][2].damage == 5)
end

do
    local function render(session, template)
        local result = fixture.observe(reports.generate_report(session, template, true))
        pump(result)
        assert(not result.error, tostring(result.error and result.error.error))
        return result.value[1]
    end
    local function hits(damage, hp, result, attacker, defender)
        return {damage = damage, actual_health_damage = hp, attack_result = result,
            attacking_unit_uuid = attacker, attacked_unit_uuid = defender, damage_profile_name = 'fixture_blade'}
    end
    local zero_reported = damage_archive('attack-filter-hp', {
        hits(0, 30, 'damaged', 'p', 'rager'),
        hits(50, 0, 'damaged', 'p', 'rager'),
    })
    local stock_cell = render(zero_reported, attack_template).data.child_columns.id.values
    assert(stock_cell[1] == '30' and stock_cell[3] == 1)
    local estimate_filter = utilities.safe_clone(attack_template)
    estimate_filter.id, estimate_filter.filters = 'filter-by-estimate', {'estimated_health_damage >= 30'}
    local filtered_cell = render(zero_reported, estimate_filter).data.child_columns.id.values
    assert(filtered_cell[1] == '30' and filtered_cell[3] == 0)

    local own = damage_archive('attack-filter-local-player', {
        hits(10, nil, 'damaged', 'p', 'rager'),
        hits(20, nil, 'damaged', 'respawn', 'rager'),
        hits(40, nil, 'damaged', 'other', 'rager'),
        hits(80, nil, 'damaged', 'rager', 'p'),
        hits(160, nil, 'damaged', nil, 'rager'),
    })
    local own_filter = utilities.safe_clone(attack_template)
    own_filter.id, own_filter.filters = 'filter-by-local-attacker', {'attacker_is_local_player == 1'}
    render(own, own_filter)
    assert(own.datasets[attack_template.dataset_name][1].attacker_is_local_player == 0)
    own.info.local_player_character_id = 'id'
    local profiles = own.datasources.PlayerProfiles
    profiles.respawn = profiles.p
    profiles.other = {character_id = 'other-id', name = profiles.p.name}
    local own_pivot = render(own, own_filter)
    assert(own_pivot.data.child_columns.id.values[1] == '30')
    local rows = own.datasets[attack_template.dataset_name]
    assert(rows[4].defender_is_local_player == 1 and rows[4].attacker_is_local_player == 0
        and rows[3].attacker_is_local_player == 0 and rows[5].attacker_is_local_player == 0)

    local unknown = 'mloc_unknown_combatant'
    local hp, reported = 'mloc_confirmed_hp_loss', 'mloc_reported_damage'
    local detailed_attack = utilities.safe_clone(attack_template)
    detailed_attack.id = 'detailed-attack'
    for _, spec in ipairs({{'damage', reported}, {'health_damage', hp}, {'reported_only_kill', 'mloc_reported_only_kills'}}) do
        detailed_attack.values[#detailed_attack.values + 1] = {
            field_name = spec[1], label = spec[2], type = 'sum', visible = true, format = 'number',
        }
    end
    local reported_index, confirmed_index, fallback_index = #detailed_attack.values - 2, #detailed_attack.values - 1, #detailed_attack.values
    local lethal = hits(50, 30, 'died', 'p')
    lethal.attacked_unit_damage_taken, lethal.is_critical_strike, lethal.hit_weakspot = 120, true, true
    local health_case = damage_archive('hp', {lethal})
    health_case.datasources.UnitSpawnerManager.p = nil
    local pivot = render(health_case, attack_template)
    local total = pivot.data.child_columns.id.values
    assert(total[1] == '30' and total[2] == '1')
    local labels = {'mloc_damage', 'mloc_kills', 'mloc_crit_percent', 'mloc_weakspot_percent'}
    assert(#pivot.values_as_rows == #labels)
    for i, expected in ipairs({'30', '1', '100.0%', '100.0%'}) do
        local measure = pivot.values_as_rows[i]
        assert(measure.name == labels[i] and measure.values[1] == expected)
        assert(measure.children[1].children[1].name == unknown)
        assert(measure.children[1].children[1].children[1].values[1] == expected)
    end
    local dataset_row = health_case.datasets[attack_template.dataset_name][1]
    assert(dataset_row.attacker_player == 'id' and dataset_row.attacker_name == 'Player'
        and dataset_row.defender_type == nil and dataset_row.actual_health_damage == nil)
    local name = attack_template.dataset_name
    local legacy_template = datasets.get_dataset_template(name)
    legacy_template.hash = nil
    legacy_template.hp_estimation_revision = nil
    legacy_template.legend.estimated_health_damage = nil
    legacy_template.legend.estimated_health_damage_source = nil
    legacy_template.legend.reported_only_kill = nil
    table.remove(legacy_template.required_datasources, 2)
    local obsolete = health_case.datasets[name]
    health_case.dataset_template_hash_lookup[name] = 'pdi-audit-1:' .. utilities.hash(legacy_template)
        .. ':' .. pdi.lookup_manager.get_minion_categories_revision() .. ':' .. pdi.lookup_manager.get_damage_categories_revision()
    health_case.report_template_hash_lookup[attack_template.id] = 'pdi-audit-1:'
        .. health_case.dataset_revision_lookup[name] .. ':' .. utilities.hash(attack_template)
    local updated = fixture.observe(reports.generate_report(health_case, attack_template, false))
    pump(updated)
    assert(updated.value[2] == false and health_case.datasets[name] ~= obsolete)
    local warm = fixture.observe(reports.generate_report(health_case, attack_template, false))
    pump(warm)
    assert(warm.value[2] == true and warm.value[1] == updated.value[1])

    local zero_kill = hits(0, 0, 'died', 'p', 'rager')
    local legacy = hits(9, nil, 'died', 'anonymous', 'rager')
    lethal.actual_health_damage = nil
    health_case.datasources.AttackReportManager = {lethal, zero_kill, legacy}
    health_case.datasources.PlayerProfiles.anonymous = {name = 'No character ID'}
    pivot = render(health_case, detailed_attack)
    total = pivot.data.child_columns.id.values
    assert(#pivot.columns == 1 and total[reported_index] == '50' and total[confirmed_index] == '—' and total[2] == '2')
    assert(total[1] == '50' and total[fallback_index] == '1')
    assert(total[6] == '100.0%' and total[7] == '100.0%')
    local branches = pivot.data.child_rows[MELEE].child_rows
    assert(branches[unknown].child_columns.id.values[confirmed_index] == '—')
    assert(branches.mloc_elite.child_columns.id.values[confirmed_index] == '0')

    local client_hits, wounds, expected = {}, {}, {}
    local function expect(row, amount, source)
        client_hits[#client_hits + 1] = row
        expected[#expected + 1] = {amount, source}
        return row
    end
    local function client(uuid, damage, result, attacker, amount, source)
        local row = hits(damage, nil, result, attacker, uuid)
        row.client_minion_attack_id, row.client_minion_max_health = #client_hits + 1, 100
        return expect(row, amount, source)
    end
    local function evidence(row, fraction, uuid)
        wounds[#wounds + 1] = {attacked_unit_uuid = uuid or row.attacked_unit_uuid,
            client_minion_attack_id = row.client_minion_attack_id, health_fraction_lost = fraction, max_health = 100}
    end
    local confirmed = client('rager', 50, 'died', 'p', 30, 'confirmed')
    confirmed.actual_health_damage = 30
    evidence(confirmed, 0.1)
    local wound_hit = client('rager', 50, 'died', 'p', 30, 'wounds')
    wound_hit.is_critical_strike, wound_hit.attacked_unit_damage_taken, wound_hit.client_cached_hp = true, 80, 40
    evidence(wound_hit, 0.3)
    local mixed = damage_archive('mixed-hp', client_hits)
    mixed.datasources.ClientAttackWounds = wounds
    pivot = render(mixed, detailed_attack)
    total = pivot.data.child_columns.id.values
    assert(total[reported_index] == '100' and total[confirmed_index] == '—' and total[2] == '2'
        and total[6] == '50.0%' and total[7] == '0.0%')
    assert(total[1] == '60' and total[fallback_index] == '0')
    local expanded = pivot.values_as_rows[1]
    assert(expanded.name == 'mloc_damage'
        and expanded.children[1].children[1].children[1].values[1] == '60')
    assert(mixed.datasets[name][2].estimated_health_damage == 30 and mixed.datasets[name][2].health_damage == nil)
    assert(wound_hit.damage == 50 and wound_hit.attacked_unit_damage_taken == 80
        and wound_hit.client_minion_attack_id == 2 and not wound_hit.actual_health_damage)

    client('ledger', 20, 'damaged', nil, 20, 'reported').client_ledger_start_hp = 100
    evidence(client('ledger', 50, 'damaged', 'p', 40, 'wounds'), 0.4)
    client('ledger', 80, 'died', 'p', 30, 'ledger')
    client('ledger', 80, 'died', 'p', 80, 'reported').client_ledger_start_hp = 100
    client('exhausted', 100, 'damaged', nil, 100, 'reported').client_ledger_start_hp = 100
    client('exhausted', 80, 'died', 'p', 80, 'reported')
    client('oversized', 10, 'damaged', nil, 10, 'reported').client_ledger_start_hp = 100
    client('oversized', 80, 'died', 'p', 80, 'reported')
    for _, uuid in ipairs({'heal', 'max', 'missing', 'invalid'}) do
        client(uuid, 20, 'damaged', nil, 20, 'reported').client_ledger_start_hp = 100
        if uuid == 'heal' then
            client(uuid, 0, 'damaged', nil, 0, 'reported').client_ledger_invalid = true
        elseif uuid == 'max' then
            client(uuid, 0, 'damaged', nil, 0, 'reported').client_minion_max_health = 110
        elseif uuid == 'invalid' then
            client(uuid, -1, 'damaged', nil, -1, 'reported')
        else
            expect(hits(0, nil, 'damaged', nil, uuid), 0, 'reported')
        end
        client(uuid, 80, 'died', 'p', 80, 'reported')
    end
    local callback = client('callback', 50, 'died', 'p', 20, 'callback_snapshot')
    callback.attacked_unit_damage_taken, callback.client_cached_hp = 80, 30
    local cached = client('cached', 50, 'died', 'p', 30, 'cached_snapshot')
    cached.attacked_unit_damage_taken, cached.client_cached_hp = 100, 30
    local over_callback = client('over-callback', 50, 'died', 'p', 50, 'reported')
    over_callback.attacked_unit_damage_taken, over_callback.client_cached_hp = 20, 30
    client('over-cached', 50, 'died', 'p', 50, 'reported').client_cached_hp = 51
    local duplicate = client('duplicate', 50, 'died', 'p', 50, 'reported')
    evidence(duplicate, 0.3); evidence(duplicate, nil)
    local orphan = client('orphan', 50, 'died', 'p', 50, 'reported')
    evidence(orphan, 0.3, 'absent')
    evidence(client('cap', 50, 'died', 'p', 50, 'wounds'), 0.522)
    evidence(client('over', 50, 'died', 'p', 50, 'reported'), 0.531)
    evidence(client('zero-wound', 50, 'died', 'p', 50, 'reported'), 0)
    evidence(client('zero-reported', 0, 'died', 'p', 0, 'reported'), 0.3)
    local legacy_hit = expect(hits(50, nil, 'died', 'p', 'rager'), 50, 'reported')
    legacy_hit.attacked_unit_damage_taken = 80
    local estimated = fixture.observe(datasets.generate_dataset(mixed, datasets.get_dataset_template(name), true))
    pump(estimated, 1500)
    assert(estimated.done and not estimated.error and #mixed.datasets[name] == #expected)
    for i, row in ipairs(mixed.datasets[name]) do
        local amount, source = unpack(expected[i])
        assert(row.estimated_health_damage == amount and row.estimated_health_damage_source == source, 'HP source at row '..i)
        assert(row.reported_only_kill == (row.attack_result == 'died' and source == 'reported' and 1 or 0))
        assert(not row.client_minion_attack_id and not row.client_minion_max_health and not row.client_cached_hp
            and not row.client_ledger_start_hp and not row.client_ledger_invalid)
    end

    local function snapshot_archive(id, version, scenarios)
        local raw = {}
        for i, scenario in ipairs(scenarios) do
            local row = hits(50, scenario.confirmed, scenario.result or 'died', 'p', scenario.target or 'rager')
            row.attacked_unit_damage_taken = scenario.taken
            raw[i] = row
        end
        local archive = damage_archive(id, raw)
        archive.info.power_di_version = version
        archive.datasources.ClientAttackWounds = nil
        archive.datasources.UnitSpawnerManager.rager = {unit_name = 'renegade_executor', max_health = 100}
        local result = render(archive, detailed_attack)
        for i, scenario in ipairs(scenarios) do
            local row = archive.datasets[name][i]
            local source = scenario.source or 'reported'
            assert(row.estimated_health_damage == (scenario.amount or 50) and row.estimated_health_damage_source == source)
            assert(row.health_damage == scenario.confirmed and row.reported_only_kill ==
                (source == 'reported' and row.killed or 0))
        end
        return result.data.child_columns.id.values
    end
    local old_totals = snapshot_archive('old-match', '1.2.0', {
        {taken = 70, amount = 30, source = 'legacy_snapshot'},
        {taken = 100}, {taken = 20}, {taken = -1}, {},
        {taken = 70, target = 'missing-spawn'},
        {taken = 70, result = 'damaged'},
        {taken = 70, confirmed = 0, amount = 0, source = 'confirmed'},
    })
    assert(old_totals[1] == '330' and old_totals[reported_index] == '400'
        and old_totals[confirmed_index] == '—' and old_totals[fallback_index] == '5')
    for patch = 16, 21 do
        local version = '1.1.' .. patch
        local totals = snapshot_archive(version, version, {{taken = 70, amount = 30, source = 'legacy_snapshot'}})
        assert(totals[1] == '30' and totals[reported_index] == '50' and totals[confirmed_index] == '—')
    end
    local local_totals = snapshot_archive('local', '1.2.0', {
        {taken = 120, amount = 30, source = 'legacy_snapshot'},
        {taken = 70}, {taken = 150},
    })
    assert(local_totals[1] == '130' and local_totals[confirmed_index] == '—')
    local current_totals = snapshot_archive('new-match', '1.2.1', {{taken = 70}})
    assert(current_totals[1] == '50' and current_totals[fallback_index] == '1')

    local defense = stock_report('mloc_defense_report', 'defense')
    local fall, enemy, no_breed = hits(12, 12, 'damaged', nil, 'p'), hits(8, 8, 'damaged', 'rager', 'p'),
        hits(5, 5, 'damaged', 'unclassified', 'p')
    local defense_case = damage_archive('defense', {fall, enemy, no_breed})
    defense_case.datasources.UnitSpawnerManager.unclassified = {unit_name = 'unknown_breed'}
    pivot = render(defense_case, defense)
    total = pivot.data.child_columns.id.values
    assert(total[1] == '25' and #pivot.values_as_rows == 1)
    fall.actual_health_damage = nil
    local historical = pivot.data.child_rows.mloc_defender_state_unknown.child_rows.unknown.child_rows
    assert(historical[unknown].child_columns.id.values[1] == '17')
    assert(historical.mloc_elite.child_columns.id.values[1] == '8')

    local driving_hit = hits(12, 12, 'knock_down', 'rager', 'p')
    driving_hit.defender_state, driving_hit.defender_state_source = 'sprinting', 'before_damage'
    local downed_hit = hits(8, 8, 'damaged', 'rager', 'p')
    downed_hit.defender_state, downed_hit.defender_state_source = 'knocked_down', 'before_damage'
    local received_hit = hits(3, nil, 'damaged', 'rager', 'p')
    received_hit.defender_state, received_hit.defender_state_source = 'knocked_down', 'observed'
    local with_states = damage_archive('defender-state', {driving_hit, downed_hit, received_hit})
    pivot = render(with_states, defense)
    local groups = pivot.data.child_rows
    assert(groups.mloc_movement_player_state.child_rows.sprinting.child_columns.id.values[1] == '12')
    assert(groups.mloc_disabled_player_state.child_rows.knocked_down.child_columns.id.values[1] == '11')
    local state_rows = with_states.datasets[defense.dataset_name]
    assert(state_rows[1].defender_state_category == 'mloc_movement_player_state'
        and state_rows[2].defender_state_category == 'mloc_disabled_player_state'
        and state_rows[2].health_damage == 8 and state_rows[3].defender_state_source == 'observed')
    local focused = utilities.safe_clone(defense)
    focused.id, focused.filters[2] = 'downed-only', 'arg1.defender_state = "knocked_down"'
    assert(render(with_states, focused).data.child_columns.id.values[1] == '11')

    local custom = utilities.safe_clone(defense)
    custom.id = 'custom-defense'
    custom.values = {
        {field_name = 'damage', type = 'sum', label = 'reported', format = 'number', visible = true},
        {field_name = 'health_damage', type = 'sum', label = 'confirmed', format = 'number', visible = true},
        {type = 'calculated_field', label = 'bare', function_string = 'confirmed / reported', format = 'percentage', visible = true},
        {type = 'calculated_field', label = 'indexed', function_string = 'arg1.confirmed / reported', visible = true},
        {type = 'calculated_field', label = 'conditional', function_string = 'reported > 9 and 2 or confirmed', visible = true},
    }
    pivot = render(defense_case, custom)
    total = pivot.data.child_columns.id.values
    assert(total[2] == '—' and total[3] == '—' and total[4] == '—' and total[5] == 2)
    assert(pivot.values_as_rows[3].values[1] == '—' and pivot.values_as_rows[4].values[1] == '—')
    custom.values[5].function_string = 'reported + absent'
    local bad_formula = fixture.observe(reports.generate_report(defense_case, custom, true))
    pump(bad_formula)
    assert(bad_formula.error and tostring(bad_formula.error.error):find('arithmetic', 1, true))
end

do
    local function contact(attacker, defender, kind, result, damage)
        return {attacking_unit_uuid = attacker, attacked_unit_uuid = defender, attack_type = kind,
            attack_result = result or 'friendly_fire', damage = damage or 0}
    end
    local archive = damage_archive('body-blocked-shots', {
        contact('p', 'ally', 'ranged'),
        contact('p', 'ally', 'melee'),
        contact('p', 'ally'),
        contact('p', 'ally', 'ranged', 'blocked'),
        contact('p', 'ally', 'ranged', 'friendly_fire', 1),
        contact('ally', 'ally', 'ranged'),
        contact('rager', 'ally', 'ranged'),
        contact('p', 'rager', 'ranged'),
    })
    archive.datasources.PlayerProfiles.ally = {character_id = 'ally-id', name = 'Ally'}
    local template = stock_report('mloc_player_shots_blocked_report', 'body-blocked-shots')
    local data = generate_report(archive, template, false)
    assert(table.size(data.child_columns) == 1 and data.child_columns['ally-id'].values[1] == '1')
    assert(data.child_rows.Player.child_columns['ally-id'].values[1] == '1')
end

do
    local legacy_attack = 'attacker_type = "Player" and damage > 0 and attacker_player ~ nil and defender_type ~ nil'
    local legacy_defense = 'defender_type = "玩家" and damage>0 and attacker_class ~ nil and defender_player ~ nil'
    local function old(name, dataset, predicate, values)
        return {template_name = name, dataset_name = dataset, filters = {predicate}, values = values}
    end
    local function measure(field, kind, label, visible, format, expression)
        return {field_name = field, type = kind, label = label, visible = visible, format = format,
            function_string = expression}
    end
    local function attack(values, filter)
        return old('mloc_attack_report', 'mloc_dataset_attack_reports', filter or legacy_attack, values)
    end
    local function ability(label)
        local report = old('mloc_player_abilities_report', 'mloc_dataset_player_abilities',
            label and ('event_type = "' .. label .. '" and player ~ nil')
                or 'arg1.event_type = "mloc_ability_charge_used" and arg1.player ~ nil',
            {measure('player', 'count', 'Player abilities', true, 'number')})
        report.report_type, report.columns, report.rows = 'pivot_table', {'player'}, {'ability_type'}
        return report
    end
    local old_values = {
        measure('health_damage', 'sum', 'Damage', true, 'number'),
        measure('killed', 'sum', 'Kills', true, 'number'),
        measure('damage_profile_name', 'count', 'hit_count', false, 'none'),
        measure('critical_hit', 'sum', 'critical_hit_sum', false, 'none'),
        measure('weakspot_hit', 'sum', 'weakspot_hit_sum', false, 'none'),
        measure(nil, 'calculated_field', 'Crit percent', true, 'percentage', 'critical_hit_sum/hit_count'),
        measure(nil, 'calculated_field', 'Weakspot percent', true, 'percentage', 'weakspot_hit_sum/hit_count'),
    }
    local custom_values = utilities.safe_clone(old_values)
    custom_values[6].function_string = '100*critical_hit_sum/hit_count'
    local saved = {
        attack = attack(old_values),
        defense = old('mloc_defense_report', 'mloc_dataset_attack_reports', legacy_defense,
            {measure('health_damage', 'sum', '受到伤害', true, 'number')}),
        en = ability('Charge used'), cn = ability('消耗使用次数'), tw = ability('使用技能次數'),
        custom = attack(custom_values), edited = attack(old_values, legacy_attack..' '),
        override = attack(old_values), manual = attack(old_values), sparse = attack(old_values),
    }
    saved.attack.name, saved.attack.id = 'My renamed report', 'attack'
    saved.attack.rows = {'defender_type', 'damage_category'}
    saved.override.filter_function_string = 'return false'
    saved.manual.stock_filter_migration = 1
    saved.sparse.filters[3] = 'true'
    pdi.data.save_data.report_templates = saved
    local original_save_manager, saves = pdi.save_manager, 0
    pdi.save_manager = {save_user_data = function() saves = saves + 1; return Promise.resolved() end}
    local builtin = reports.get_report_template('mloc_attack_report')
    local previous_attack_filter = 'arg1.attacker_player ~ nil and (arg1.damage > 0 or arg1.killed = 1 or (arg1.health_damage ~ nil and arg1.health_damage > 0))'
    saved.current_attack = attack(builtin.values, previous_attack_filter)
    saved.current_attack.report_type, saved.current_attack.stock_hp_loss_migration = builtin.report_type, 1
    local defense_builtin = reports.get_report_template('mloc_defense_report')
    saved.state_layout = stock_report('mloc_defense_report', 'state_layout')
    saved.state_layout.template_name, saved.state_layout.name = saved.state_layout.name, 'My defense'
    saved.state_layout.rows = {'attacker_type', 'attacker_class'}
    saved.state_layout.values[2] = measure('health_damage', 'sum', 'mloc_confirmed_hp_loss', true, 'number')
    saved.recent_state_layout = utilities.safe_clone(saved.state_layout)
    saved.recent_state_layout.rows = {'defender_state_source', 'defender_state', 'attacker_type', 'attacker_class'}
    saved.state_layout_custom = utilities.safe_clone(saved.state_layout)
    saved.state_layout_custom.values[2].visible = false
    local previous_defense_filter = 'arg1.defender_player ~ nil and (arg1.damage > 0 or arg1.killed = 1 or (arg1.health_damage ~ nil and arg1.health_damage > 0))'
    local defense_custom_values = {measure('health_damage', 'sum', 'My HP loss', true, 'number')}
    saved.current_defense = old(defense_builtin.name, defense_builtin.dataset_name, previous_defense_filter, defense_custom_values)
    saved.current_defense.report_type, saved.current_defense.stock_filter_migration = defense_builtin.report_type, 1
    saved.defense_override = utilities.safe_clone(saved.current_defense)
    saved.defense_override.filter_function_string = 'return false'
    saved.defense_custom = utilities.safe_clone(saved.current_defense)
    saved.defense_custom.filters[2] = 'damage > 10'
    local function p1(kills, crit, weakspot)
        local report = attack({
            measure('damage', 'sum', 'mloc_reported_damage', true, 'number'),
            measure('health_damage', 'sum', 'mloc_confirmed_hp_loss', true, 'number'),
            measure('killed', 'sum', kills, true, 'number'),
            measure('reported_hit', 'sum', 'hit_count', false, 'none'),
            measure('reported_critical_hit', 'sum', 'critical_hit_sum', false, 'none'),
            measure('reported_weakspot_hit', 'sum', 'weakspot_hit_sum', false, 'none'),
            measure(nil, 'calculated_field', crit, true, 'percentage', 'critical_hit_sum/hit_count'),
            measure(nil, 'calculated_field', weakspot, true, 'percentage', 'weakspot_hit_sum/hit_count'),
        }, previous_attack_filter)
        report.report_type, report.stock_filter_migration = 'pivot_table', 1
        return report
    end
    saved.p1_en = p1('Kills', 'Crit percent', 'Weakspot percent')
    saved.p1_cn = p1('击杀', '暴击百分比', '弱点百分比')
    saved.p1_tw = p1('擊殺', '暴擊百分比', '弱點百分比')
    for _, key in ipairs({'value', 'filter', 'override', 'marked', 'mixed', 'type'}) do
        saved['p1_' .. key] = p1('Kills', 'Crit percent', 'Weakspot percent')
    end
    saved.p1_value.values[1].visible = false
    saved.p1_filter.filters[1] = previous_attack_filter .. ' '
    saved.p1_override.filter_function_string = 'return false'
    saved.p1_marked.stock_hp_loss_migration = 1
    saved.p1_mixed.values[3].label = '击杀'
    saved.p1_type.report_type = 'table'
    saved.p1_en.id, saved.p1_en.name, saved.p1_en.rows = 'p1_en', 'Renamed P1', {'defender_type'}
    saved.previous_uptime = stock_report('mloc_player_buffs_report', 'previous_uptime')
    saved.previous_uptime.template_name = saved.previous_uptime.name
    saved.previous_uptime.name, saved.previous_uptime.rows = 'Previously saved', {'template_name', 'stack_level'}
    saved.categorized_uptime = utilities.safe_clone(saved.previous_uptime)
    saved.categorized_uptime.id = 'categorized_uptime'
    table.insert(saved.categorized_uptime.rows, 1, 'source_category')
    saved.custom_uptime = utilities.safe_clone(saved.previous_uptime)
    saved.custom_uptime.filters[2] = 'uptime > 0.1'
    local buff_labels = {'Buff events', '状态效果事件', '狀態效果事件', 'mloc_buff_events'}
    for i, label in ipairs(buff_labels) do
        local id = 'buff_' .. i
        local entry = legacy_buff_report(id)
        entry.template_name, entry.name, entry.note = entry.name, 'Renamed ' .. i, 'kept'
        entry.values[1].label = label
        if i % 2 == 0 then entry.stock_filter_migration = 1 end
        saved[id] = entry
    end
    local custom_buffs = {
        rows = function(t) t.rows[1], t.rows[2] = t.rows[2], t.rows[1] end,
        sparse = function(t) t.rows[5], t.rows[4] = t.rows[4], nil end,
        columns = function(t) t.columns[2] = 'event' end,
        filter = function(t) t.filters[1] = 'player ~ nil and true' end,
        measure = function(t) t.values[1].visible = false end,
        override = function(t) t.filter_function_string = 'return false' end,
        name = function(t) t.template_name = 'custom_template' end,
        type = function(t) t.report_type = 'table' end,
    }
    for key, edit in pairs(custom_buffs) do
        local entry = utilities.safe_clone(saved.buff_1)
        edit(entry)
        saved['buff_' .. key] = entry
        custom_buffs[key] = utilities.hash(entry)
    end
    local shots = reports.get_report_template('mloc_player_shots_blocked_report')
    local old_shots_filter = 'attack_result = "friendly_fire" and damage = 0 and defender_name ~ nil'
    saved.shots = old(shots.name, shots.dataset_name, old_shots_filter, shots.values)
    saved.shots.report_type, saved.shots.stock_filter_migration = shots.report_type, 1
    saved.shots_override = utilities.safe_clone(saved.shots)
    saved.shots_override.filter_function_string = 'return false'
    saved.shots_custom = utilities.safe_clone(saved.shots)
    saved.shots_custom.filters[2] = 'true'
    saved.shots_named = utilities.safe_clone(saved.shots)
    saved.shots_named.name = 'Player shots blocked report'
    saved.shots_named.values[1].label = 'Player shots blocked'
    for i, label in ipairs({'Blocked attacks', '格挡攻击', '格擋攻擊', 'mloc_blocked_attacks'}) do
        local entry = utilities.safe_clone(block_template)
        entry.template_name, entry.id, entry.name = entry.name, 'block_' .. i, label
        entry.rows = {'enemy_type', 'enemy_class', 'enemy_name'}
        entry.values[1].label = label
        saved[entry.id] = entry
    end
    saved.block_custom = utilities.safe_clone(saved.block_1)
    saved.block_custom.filters[2] = 'true'
    local status_template = reports.get_report_template('mloc_player_status_report')
    local state_labels = {'States', '状态', '狀態', 'mloc_states'}
    for i, label in ipairs(state_labels) do
        local entry = utilities.safe_clone(status_template)
        entry.template_name, entry.id, entry.name = entry.name, 'status_' .. i, label
        entry.filters = {'player ~ nil'}
        entry.values = {measure('state_name', 'count', label, true, 'number')}
        saved[entry.id] = entry
    end
    saved.status_custom = utilities.safe_clone(saved.status_1)
    saved.status_custom.values[1].label = 'My entry count'
    local interactions = reports.get_report_template('mloc_player_interactions_report')
    local interaction_labels = {'Interactions', '交互', '互動', 'mloc_interactions'}
    for i, label in ipairs(interaction_labels) do
        local entry = utilities.safe_clone(interactions)
        entry.template_name, entry.id, entry.name = entry.name, 'interactions_' .. i, label
        entry.rows = {'interaction_type', 'interactee_name'}
        entry.values[1].label = label
        saved[entry.id] = entry
    end
    saved.interactions_custom = utilities.safe_clone(saved.interactions_1)
    saved.interactions_custom.filters[2] = 'true'
    local tag_labels = {'Total tags', '总标记', '總標記次數', 'mloc_total_tags'}
    for i, label in ipairs(tag_labels) do
        local entry = utilities.safe_clone(tag_template)
        entry.template_name, entry.id, entry.name = entry.name, 'legacy_tag_' .. i, label
        entry.rows = {'tag_type', 'target_type', 'target_class', 'target_name'}
        entry.filters = {'event = "set smart tag" and player ~ nil'}
        entry.values = {measure('target_name', 'count', label, true, 'number')}
        saved[entry.id] = entry
    end
    saved.tag_custom = utilities.safe_clone(saved.legacy_tag_1)
    saved.tag_custom.rows[4] = 'reason'
    local suppression = stock_report('mloc_player_suppression_report', 'legacy-suppression')
    suppression.template_name, suppression.name = suppression.name, 'My suppression'
    suppression.rows = {'suppression_type'}
    suppression.values = {measure('player', 'count', 'Suppression', true, 'number')}
    saved.suppression, saved.suppression_custom = suppression, utilities.safe_clone(suppression)
    saved.suppression_custom.filters[2] = 'true'
    saved.suppression_grouped = stock_report('mloc_player_suppression_report', 'grouped-suppression')
    saved.suppression_grouped.template_name = saved.suppression_grouped.name
    saved.suppression_grouped.rows[2] = 'suppression_source'
    saved.suppression_grouped_custom = utilities.safe_clone(saved.suppression_grouped)
    saved.suppression_grouped_custom.values[1].label = 'My count'
    local old_slots = stock_report('mloc_player_slots_report', 'legacy-slots')
    old_slots.template_name = old_slots.name
    old_slots.rows, old_slots.filters = {'slot_name', 'event'}, {'player ~ nil'}
    old_slots.values = {measure('player', 'count', 'Slot changes', true, 'number')}
    saved.slots, saved.slots_custom = old_slots, utilities.safe_clone(old_slots)
    saved.slots_custom.filters[2] = 'true'
    local experimental = stock_report('mloc_player_abilities_report', 'experimental-abilities')
    experimental.template_name, experimental.name = experimental.name, 'Abilities'
    experimental.dataset_name = 'mloc_dataset_player_abilities'
    experimental.rows = {'ability_type', 'ability_name'}
    experimental.filters = {'arg1.player ~ nil and (arg1.observed_casts ~ nil or arg1.observed_charge_drops ~ nil or arg1.legacy_ability_events ~ nil)'}
    experimental.values = {}
    for i, field in ipairs({'observed_casts', 'charges_spent', 'observed_charge_drops', 'legacy_ability_events'}) do
        experimental.values[i] = measure(field, 'sum', field, true, 'number')
        if i >= 3 then experimental.values[i].omit_when_unavailable = true end
    end
    saved.experimental, saved.custom_experimental = experimental, utilities.safe_clone(experimental)
    saved.custom_experimental.values[1].visible = false
    local saved_preview = stock_report('mloc_player_abilities_report', 'saved-preview')
    saved_preview.template_name, saved_preview.name = 'mloc_player_abilities_preview', 'Player Abilities (Preview)'
    table.insert(saved_preview.values, 2, measure('charges_spent', 'sum', 'mloc_ability_charges_spent', false, 'number'))
    local existing_abilities = utilities.safe_clone(saved_preview)
    existing_abilities.id, existing_abilities.template_name = 'existing-abilities', 'mloc_player_abilities_report'
    saved[existing_abilities.id] = existing_abilities
    saved[saved_preview.id] = saved_preview
    local edited_preview = utilities.safe_clone(saved_preview)
    edited_preview.id, edited_preview.name = 'edited-preview', 'My abilities'
    edited_preview.values[2].visible = true
    saved[edited_preview.id] = edited_preview
    saved.abilities_default = ability()
    saved.abilities_default.name = 'Player abilities report'
    saved.abilities_custom = utilities.safe_clone(saved.abilities_default)
    saved.abilities_custom.filters[2] = 'true'
    reports.register_report({name = builtin.name, filters = {'false'}})
    assert(reports.get_user_reports() == saved and saves == 1)
    reports.register_report(builtin)
    assert(not saved[saved_preview.id] and not reports.get_report_template('mloc_player_abilities_preview'))
    assert(edited_preview.template_name == 'mloc_player_abilities_report' and edited_preview.name == 'My abilities'
        and edited_preview.values[2].visible)
    assert(saved.abilities_custom.dataset_name == 'mloc_dataset_player_abilities'
        and saved.abilities_custom.values[1].type == 'count')
    assert(saved.experimental and reports.get_report_template('mloc_player_abilities_report'))
    assert(saved.attack.id == 'attack' and saved.attack.name == 'My renamed report'
        and table.concat(saved.attack.rows, ',') == 'defender_type,damage_category'
        and saved.attack.values[1].field_name == 'estimated_health_damage' and saved.attack.stock_hp_loss_migration == 1
        and #saved.defense.values == 1 and saved.defense.values[1].label == 'mloc_reported_damage')
    assert(saved.current_attack.filters[1] == builtin.filters[1] and saved.current_attack.values == builtin.values)
    assert(saved.state_layout.id == 'state_layout' and saved.state_layout.name == 'My defense'
        and table.concat(saved.state_layout.rows, ',') == table.concat(defense_builtin.rows, ',')
        and #saved.state_layout.values == 1)
    assert(table.concat(saved.recent_state_layout.rows, ',') == table.concat(defense_builtin.rows, ',')
        and #saved.recent_state_layout.values == 1)
    assert(table.concat(saved.state_layout_custom.rows, ',') == 'attacker_type,attacker_class')
    assert(saved.defense.filters[1] == defense_builtin.filters[1]
        and saved.current_defense.filters[1] == defense_builtin.filters[1]
        and saved.current_defense.values == defense_custom_values)
    assert(saved.defense_override.filters[1] == previous_defense_filter
        and saved.defense_custom.filters[1] == previous_defense_filter
        and saved.defense_custom.filters[2] == 'damage > 10')
    assert(saved.p1_filter.filters[1] == previous_attack_filter .. ' ' and saved.p1_override.filters[1] == previous_attack_filter)
    assert(saved.p1_en.id == 'p1_en' and saved.p1_en.name == 'Renamed P1' and saved.p1_en.rows[1] == 'defender_type')
    for _, key in ipairs({'p1_en', 'p1_cn', 'p1_tw'}) do
        assert(saved[key].stock_hp_loss_migration == 1 and saved[key].stock_filter_migration == 1
            and saved[key].filters[1] == builtin.filters[1]
            and utilities.hash(saved[key].values) == utilities.hash(builtin.values))
    end
    for _, key in ipairs({'value', 'filter', 'override', 'marked', 'mixed', 'type'}) do
        assert(saved['p1_' .. key].values[1].field_name == 'damage')
    end
    assert(saved.attack.filters[1] == builtin.filters[1] and saved.custom.filters[1] == builtin.filters[1]
        and saved.custom.values == custom_values and saved.custom.stock_filter_migration == 1)
    assert(saved.edited.filters[1] == legacy_attack..' ' and saved.override.filters[1] == legacy_attack
        and saved.override.filter_function_string == 'return false' and saved.manual.filters[1] == legacy_attack
        and saved.sparse.filters[1] == legacy_attack and saved.sparse.filters[3] == 'true')
    assert(saved.shots.filters[1] == shots.filters[1] and saved.shots.values == shots.values)
    assert(saved.shots_named.name == mod:localize(shots.name)
        and saved.shots_named.values[1].label == shots.values[1].label)
    assert(saved.shots_override.filters[1] == old_shots_filter and saved.shots_custom.filters[1] == old_shots_filter)
    assert(saved.suppression.name == 'My suppression' and saved.suppression.rows[1] == 'suppression_severity'
        and #saved.suppression.rows == 1
        and saved.suppression.values[1].label == 'mloc_observed_suppression')
    assert(saved.suppression_custom.rows[1] == 'suppression_type')
    assert(#saved.suppression_grouped.rows == 1 and saved.suppression_grouped.rows[1] == 'suppression_severity')
    assert(saved.suppression_grouped_custom.rows[2] == 'suppression_source')
    assert(#saved.slots.rows == 1 and saved.slots.values[1].field_name == 'slot_changes'
        and saved.slots.values[2].field_name == 'observed_slot_seconds')
    assert(saved.slots_custom.rows[2] == 'event' and saved.slots_custom.values[1].type == 'count')
    local ability_template = stock_report('mloc_player_abilities_report', 'charges')
    assert(saved.experimental.name == 'Abilities' and #saved.experimental.rows == 3
        and saved.experimental.filters[1] == ability_template.filters[1]
        and saved.experimental.values[1].field_name == 'observed_uses')
    assert(saved.custom_experimental.rows[2] == 'ability_name' and not saved.custom_experimental.values[1].visible)
    for _, key in ipairs({'en', 'cn', 'tw'}) do
        assert(saved[key].filters[1] == ability_template.filters[1] and saved[key].dataset_name == ability_template.dataset_name)
    end
    for i, label in ipairs({'Blocked attacks', '格挡攻击', '格擋攻擊', 'mloc_blocked_attacks'}) do
        local entry = saved['block_' .. i]
        assert(entry.id == 'block_' .. i and entry.name == label
            and table.concat(entry.rows, ',') == table.concat(block_template.rows, ',')
            and entry.values[1].label == 'mloc_blocked_attacks')
    end
    assert(saved.block_custom.rows[1] == 'enemy_type' and saved.block_custom.filters[2] == 'true')
    for i, label in ipairs(state_labels) do
        local entry = saved['status_' .. i]
        assert(entry.id == 'status_' .. i and entry.name == label
            and entry.filters[1] == status_template.filters[1]
            and utilities.hash(entry.values) == utilities.hash(status_template.values))
    end
    assert(saved.status_custom.values[1].label == 'My entry count' and #saved.status_custom.values == 1
        and saved.status_custom.filters[1] == 'player ~ nil')
    for i, label in ipairs(interaction_labels) do
        local entry = saved['interactions_' .. i]
        assert(entry.id == 'interactions_' .. i and entry.name == label
            and table.concat(entry.rows, ',') == table.concat(interactions.rows, ',')
            and entry.values[1].label == 'mloc_successful_interactions')
    end
    assert(saved.interactions_custom.rows[1] == 'interaction_type'
        and saved.interactions_custom.values[1].label == 'Interactions')
    for i, label in ipairs(tag_labels) do
        local entry = saved['legacy_tag_' .. i]
        assert(entry.id == 'legacy_tag_' .. i and entry.name == label
            and entry.rows[1] == 'target_kind' and entry.filters[1] == tag_template.filters[1]
            and entry.values[2].field_name == 'tag_replies_received')
    end
    assert(saved.tag_custom.rows[4] == 'reason' and saved.tag_custom.values[1].type == 'count')
    local uptime_template = reports.get_report_template('mloc_player_buffs_report')
    for _, key in ipairs({'previous_uptime', 'categorized_uptime'}) do
        assert(saved[key].id == key and saved[key].name == 'Previously saved'
            and table.concat(saved[key].rows, ',') == 'source_category,buff_activity_type,template_name,stack_level')
    end
    assert(saved.custom_uptime.rows[1] == 'template_name' and saved.custom_uptime.filters[2] == 'uptime > 0.1')
    for i in ipairs(buff_labels) do
        local id = 'buff_' .. i
        local entry = saved[id]
        assert(entry.id == id and entry.name == 'Renamed ' .. i and entry.note == 'kept')
        assert(entry.dataset_name == uptime_template.dataset_name)
        for _, field in ipairs({'columns', 'rows', 'filters', 'values'}) do
            assert(utilities.hash(entry[field]) == utilities.hash(uptime_template[field])
                and entry[field] ~= saved['buff_' .. (i % #buff_labels + 1)][field])
        end
    end
    for key, expected in pairs(custom_buffs) do
        assert(utilities.hash(saved['buff_' .. key]) == expected)
    end
    local reopened = fixture.load('modules/report_manager.lua')
    pdi.report_manager = reopened
    reopened.init(pdi)
    assert(reopened.get_user_reports() == saved and saves == 1)
    assert(not saved[saved_preview.id] and edited_preview.values[2].visible)
    pdi.report_manager, pdi.save_manager = reports, original_save_manager

    assert(saved.abilities_default.dataset_name == ability_template.dataset_name
        and saved.abilities_default.values[2].field_name == 'legacy_ability_events')
    assert(existing_abilities.values[2].field_name == 'legacy_ability_events' and #existing_abilities.values == 2)
    ability_template = ability()
    ability_template.id = 'charges'
    local archive = damage_archive('charges', {})
    archive.datasources.PlayerAbilities = {
        {player_unit_uuid = 'p', charge_delta = -2, ability_type = 'combat_ability'},
        {player_unit_uuid = 'p', charge_delta = 1, ability_type = 'combat_ability'},
        {player_unit_uuid = 'p', event_kind = 'cast', ability_name = 'psyker_smite', ability_type = 'grenade_ability'},
    }
    local pivot = generate_report(archive, ability_template, false)
    assert(pivot.child_columns.id.values[1] == '1')
    local events = archive.datasets[ability_template.dataset_name]
    assert(events[1].event_type == 'mloc_ability_charge_used' and events[2].event_type == 'mloc_ability_charge_gained')
    assert(events[3].event_type == nil)

    local original_localize = mod.localize
    local dictionaries = fixture.load('Power_DI_localization.lua')
    local dmf_language, game_language, ready = 'en', 'en', true
    local gain_lookups = 0
    function mod:localize(key)
        if key == 'mloc_ability_charge_gained' then gain_lookups = gain_lookups + 1 end
        local labels = dictionaries[key]
        return labels and labels[dmf_language] or original_localize(self, key)
    end
    Managers.localization = {language = function() return game_language end, is_ready = function() return ready end}
    local function calls(template, force, source)
        local result = fixture.observe(reports.generate_report(source or archive, template, force))
        pump(result)
        assert(not result.error and not result.value.stale)
        return result.value
    end
    local custom = utilities.safe_clone(ability_template)
    custom.id, custom.filters = 'localized-custom', {'event_type = "Charge used"'}
    local initial = calls(ability_template)
    assert(not initial[2] and initial[1].data.child_columns.id.values[1] == '1')
    assert(calls(ability_template)[2] and calls(custom)[1].data.child_columns.id)
    assert(archive.datasets[ability_template.dataset_name] == events)
    local combat = damage_archive('locale-combat', {
        {attacking_unit_uuid = 'p', attacked_unit_uuid = 'rager', damage = 50, attack_result = 'died',
            actual_health_damage = 30, damage_profile_name = 'fixture_blade'},
        {attacked_unit_uuid = 'p', damage = 12, damage_profile_name = 'fixture_blade'},
    })
    local defense = stock_report('mloc_defense_report', 'locale-defense')
    local function combat_values()
        local attack = calls(attack_template, false, combat)
        local defended = calls(defense, false, combat)
        local values = attack[1].data.child_columns.id.values
        assert(not attack[2] and values[1] == '30')
        assert(attack[1].values_as_rows[1].name == 'mloc_damage'
            and attack[1].values_as_rows[2].name == 'mloc_kills' and #attack[1].values_as_rows == 4)
        assert(not defended[2] and defended[1].data.child_columns.id.values[1] == '12')
    end
    combat_values()
    local warm_combat = combat.datasets[attack_template.dataset_name]
    for _, language in ipairs({'zh-cn', 'zh-tw'}) do
        dmf_language = language -- No corresponding engine settings change.
        local translated = calls(ability_template)
        assert(not translated[2] and translated.locale_fingerprint ~= initial.locale_fingerprint)
        assert(translated[1].data.child_columns.id.values[1] == '1')
        assert(not calls(custom)[1].data.child_columns)
        assert(archive.datasets[ability_template.dataset_name] == events and calls(ability_template)[2])
        combat_values()
        assert(combat.datasets[attack_template.dataset_name] == warm_combat)
    end
    local previous = reports.locale_fingerprint()
    game_language = 'zh-cn'
    assert(reports.locale_fingerprint() ~= previous and not calls(ability_template)[2])
    previous = reports.locale_fingerprint()
    ready = false
    assert(reports.locale_fingerprint() ~= previous and not calls(ability_template)[2])
    previous = reports.locale_fingerprint()
    Managers.localization = nil
    assert(reports.locale_fingerprint() ~= previous and not calls(ability_template)[2])
    archive.report_template_hash_lookup[ability_template.id] = 'pdi-audit-1:'
        .. archive.dataset_revision_lookup[ability_template.dataset_name] .. ':' .. utilities.hash(ability_template)
    assert(not calls(ability_template)[2] and archive.datasets[ability_template.dataset_name] == events)
    local forced = calls(ability_template, true)
    assert(not forced[2] and not archive.report_template_hash_lookup[ability_template.id]
        and forced[1].data.child_columns.id.values[1] == '1')
    calls(ability_template)

    custom.id = 'locale-while-filtering'
    fixture.set_query_step_ms(0.5)
    dmf_language, gain_lookups = 'en', 0
    local delayed = fixture.observe(reports.generate_report(archive, custom, false))
    fixture.pump(); coroutines.update(); fixture.pump()
    assert(not delayed.done and gain_lookups == 0)
    dmf_language = 'zh-cn'
    pump(delayed)
    assert(delayed.value.stale and not delayed.value[1] and not archive.reports[custom.id] and gain_lookups == 0)
    fixture.set_query_step_ms(1)

    custom.id = 'superseded'
    local older = fixture.observe(reports.generate_report(archive, custom, false))
    local newer = fixture.observe(reports.generate_report(archive, custom, false))
    pump(older); pump(newer)
    assert(not older.value.stale and older.value[1] and older.value[3] == false
        and older.value.source_generation == newer.value.source_generation and newer.value[3])
    mod.localize = original_localize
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
    and old_item_hit.damage_category == RANGED and old_item_hit.damage == 17 and old_item_hit.health_damage == nil)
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
