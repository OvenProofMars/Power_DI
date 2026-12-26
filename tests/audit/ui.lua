local fixture = dofile('tests/audit/fixture.lua')
local engine = dofile('tests/audit/ui_engine.lua').init(fixture)
fixture.parse('modules/ui_manager.lua', 'views/pdi_main_view.lua', 'modules/save_manager.lua',
    'modules/session_manager.lua', 'modules/dataset_manager.lua', 'modules/report_manager.lua')
local mod, Promise = fixture.mod, fixture.Promise
local disk = fixture.install_save_system()
mod.settings.date_format = '%Y-%m-%d'
package.loaded['scripts/utilities/items'] = {trait_description = function() return 'perk' end, display_name = function() return 'trait' end}
local frag_ability = {name = 'veteran_frag_grenade', usage_cost_type = 'charges'}
package.loaded['scripts/settings/ability/player_abilities/player_abilities'] = {veteran_frag_grenade = frag_ability}
package.loaded['scripts/settings/ability/archetype_talents/archetype_talents'] = {
    veteran = {frag = {display_name = 'Frag Grenade', player_ability = {ability = frag_ability}}},
}
mod.utilities = {get_gameplay_time = function() return 0 end}
Managers.connection = {session_id = function() return 'local' end}
Managers.state = {}
Managers.mechanism = {backend_mission_id = function() end}
Managers.player = {local_player = function() end}
fixture.install_capture_receivers()
local utilities = fixture.load('modules/utilities.lua')
local coroutines = fixture.load('modules/coroutine_manager.lua')
local datasets = fixture.load('modules/dataset_manager.lua')
local reports = fixture.load('modules/report_manager.lua')
local sessions = fixture.load('modules/session_manager.lua')
local save = fixture.load('modules/save_manager.lua')
local manager = fixture.load('modules/ui_manager.lua')
local pdi = {promise = Promise, utilities = utilities, coroutine_manager = coroutines, dataset_manager = datasets,
    report_manager = reports, session_manager = sessions, save_manager = save, ui_manager = manager,
    datasource_manager = fixture.load('modules/datasource_manager.lua'),
    lookup_manager = fixture.load('modules/lookup_manager.lua'), debug = function() end, data = {}}
fixture.load('modules/api_manager.lua').init(pdi)
utilities.init(pdi); coroutines.init(pdi); pdi.datasource_manager.init(pdi)
mod.datasources.register_datasource({name = 'Events'})
datasets.init(pdi); reports.init(pdi); sessions.init(pdi)
local gates = {}
datasets.register_dataset({name = 'events', required_datasources = {'Events'},
    legend = {group = 'player', amount = 'number', kind = 'string'}, dataset_function = function(data)
        local gate = Promise:new()
        gates[data.session_id] = gate
        return gate:next(function() return data:append_dataset('Events') end):next(function() data:complete_dataset() end)
    end})
local report = {id = 'r', name = 'Report', dataset_name = 'events',
    columns = {'group'}, rows = {'kind'}, filters = {'damage > 0', 'player ~ nil'},
    filter_function_string = 'return select(1, ...).amount > 0',
    values = {{type = 'sum', label = 'Amount', field_name = 'amount', format = 'number', visible = true}}}
local function pump()
    for _ = 1, 15 do
        save.update(); coroutines.update(); fixture.pump()
        pdi.session_manager.flush_report_cache(function() return not manager.report_requests_pending() end)
        fixture.pump()
    end
end
local function finish(token, data, err)
    disk:finish(token, data, err)
    pump()
end
save.init(pdi)
manager.init(pdi)
manager.open_view()
assert(engine.renderer_count == 0, 'pending bootstrap must not create renderers')
finish(disk.active.power_di, nil, 'STINGRAY_SAVEDATA_ERROR_MISSING')
local function session(id)
    return {info = {session_id = id}, datasources = {
        Events = {{group = 'same-profile-id', kind = 'row', amount = 1}},
        PlayerProfiles = {unit = {character_id = 'same-profile-id', name = 'Profile ' .. id,
            archetype = {archetype_icon_large = 'icon'}}},
    }}
end
local function header(id)
    return {session_id = id, mission = {texture_big = '', mission_name = 'mission'}, difficulty = 1}
end
pdi.data.session_data = session('local')
pdi.data.save_data.sessions = {A = header('A'), B = header('B')}
local start = os.time({year = 2025, month = 12, day = 10, hour = 11, min = 30, sec = 47})
local first_header, recent_header = pdi.data.save_data.sessions.A, pdi.data.save_data.sessions.B
first_header.difficulty = 6 -- More tiers than the card has bars must not change its text pass.
first_header.start_time, first_header.end_time = start, start + 25 * 3600 + 62
first_header.outcome, first_header.resumed = 'won', true
first_header.mission_data = {category = 'common', challenge = 5, resistance = 4}
recent_header.difficulty, recent_header.resistance = 5, 5
recent_header.start_time, recent_header.end_time = start, start - 1
pdi.data.save_data.sessions_index = {'A', 'B'}
pdi.data.save_data.report_templates = {r = report}
manager.open_view()
assert(engine.opens == 1)
local View = fixture.load('views/pdi_main_view.lua')
local view = View:new({}, pdi)
engine.instance = view
manager.open_view()
assert(engine.opens == 1 and engine.closes == 0)
view:on_enter()
assert(engine.widget('main_window'), 'history load must install the shell first')
view:update(0, 0)
assert(disk.active.b and disk.active.b.kind == 'load', 'most recent session loads first')
engine.click('sessions_tab')
local function card_text(id)
    local card = assert(engine.draw(view)[id], id)
    for _, pass in ipairs(card.passes) do
        if pass.content_id == 'session_info' and pass.pass_type == 'text' then
            return card.content.session_info.text
        end
    end
    error('session details did not render as text for ' .. id)
end
local function assert_difficulty_bars(card, expected)
    local count = 0
    for _, pass in ipairs(card.passes) do
        local bar = pass.content_id and pass.content_id:match('^difficulty_bar_(%d+)$')
        if bar then
            local fill = tonumber(bar) <= expected and 'rect' or 'texture'
            assert(pass.pass_type == fill, card.name .. ': expected ' .. expected .. ' filled bars')
            count = count + 1
        end
    end
    assert(count == 5, card.name .. ': missing difficulty bars')
end
local first_cards = engine.draw(view)
assert_difficulty_bars(first_cards.A, 4)
assert_difficulty_bars(first_cards.B, 5)
local first_text = card_text('A')
assert(first_text:find('mloc_session_categorymloc_session_standard', 1, true))
assert(first_text:find('mloc_session_date2025-12-10', 1, true))
assert(first_text:find('mloc_session_start_time' .. os.date('%X', start), 1, true))
assert(first_text:find('mloc_session_duration25:01:02', 1, true))
assert(first_text:find('mloc_session_outcomemloc_session_won', 1, true))
assert(first_text:find('mloc_session_resumedmloc_true', 1, true))
local recent_text = card_text('B')
assert(recent_text:find('mloc_session_categorymloc_session_auric', 1, true))
assert(recent_text:find('mloc_session_durationmloc_n_a', 1, true))
assert(recent_text:find('mloc_session_outcomemloc_n_a', 1, true))

save.update_index(function(draft)
    draft.sessions.B.end_time = start + 61
    draft.sessions.B.outcome = 'lost'
    draft.sessions.B.mission_data = {category = 'maelstrom'}
end)
finish(disk.active.power_di)
view:update(0, 0)
local refreshed_text = card_text('B')
assert(refreshed_text:find('loc_mission_board_maelstrom_header', 1, true))
assert(refreshed_text:find('mloc_session_duration00:01:01', 1, true))
assert(refreshed_text:find('mloc_session_outcomemloc_session_lost', 1, true))
manager.set_date_format('%m/%d/%Y')
view:update(0, 0)
assert(card_text('B'):find('mloc_session_date12/10/2025', 1, true))
engine.select('workspace_inner', 2)
view:update(0, 0)
assert(disk.active.a and disk.active.a.kind == 'load', 'selecting an older session loads it')
finish(disk.active.a, session('A'))
view:update(0, 0)
pump()
assert(gates.A, 'selected session must start its report')
finish(disk.active.b, session('B'))
assert(not gates.B, 'stale B completion must not start a report')
gates.A:resolve(true)
pump()
assert(not disk.active.a, 'report delivery must not submit an archive write')
fixture.advance_wall_ms(3000)
pump()
assert(disk.active.a and disk.active.a.kind == 'save',
    'cache save missing: ' .. tostring(engine.draw(view).error_message.content.text))
finish(disk.active.a, nil, 'cache save failed')
local pivot = engine.draw(view)
assert(pivot.columns_frame, 'cache save failure must not discard the pivot')
assert(pivot['pivot_column_same-profile-id'].content.column_title.text == 'Profile A',
    'player header must use the displayed archive')

engine.click('report_edit')
view:update(0, 0)
local filter = assert(engine.widget('data_filter_input')).content.input_text
assert(filter:find('damage > 0', 1, true) and filter:find('player ~ nil', 1, true))
engine.widget('name_input').content.input_text = 'Renamed'
view:update(0, 0)
engine.logic('save_button')
engine.click('save_button')
view:update(0, 0)
local saved = pdi.data.save_data.report_templates.r
assert(saved.name == 'Renamed' and saved.filters[1] == 'damage > 0' and saved.filters[2] == 'player ~ nil')
assert(saved.filter_function_string == report.filter_function_string)
finish(disk.active.power_di)
view:update(0, 0)
engine.click('report_edit')
view:update(0, 0)
engine.widget('data_filter_input').content.input_text = 'amount > 0'
view:update(0, 0)
engine.logic('save_button')
engine.click('save_button')
view:update(0, 0)
saved = pdi.data.save_data.report_templates.r
assert(saved.filters[1] == 'amount > 0' and #saved.filters == 1 and not saved.filter_function_string)
finish(disk.active.power_di)
view:update(0, 0)
pump()
fixture.advance_wall_ms(3000)
pump()
if disk.active.a then finish(disk.active.a) end

engine.click('sessions_tab')
engine.select('workspace_inner', 1)
view:update(0, 0)
local old_load = assert(disk.active.b)
view:on_exit()
engine.instance = nil
assert(engine.renderer_count == 0)
local reopened = View:new({}, pdi)
engine.instance = reopened
reopened:on_enter()
reopened:update(0, 0)
finish(old_load, session('B'))
assert(not engine.draw(reopened).columns_frame and disk.active.b and disk.active.b.kind == 'load')
finish(disk.active.b, nil, 'unreadable archive')
local failed_view = engine.draw(reopened)
assert(failed_view.main_window and failed_view.sessions_tab and not failed_view.columns_frame)
assert(failed_view.error_message.content.text:find('unreadable archive', 1, true))

engine.click('sessions_tab')
engine.select('workspace_inner', 2)
reopened:update(0, 0)
assert(disk.active.a and disk.active.a.kind == 'load', 'a completed batch must leave the archive reloadable')
finish(disk.active.a, session('A'))
reopened:update(0, 0)
pump()
gates.A:reject('report rejected')
pump()
local failed_report = engine.draw(reopened)
assert(not failed_report.columns_frame and failed_report.error_message.content.text:find('report rejected', 1, true))
local rejected_gate = gates.A
engine.click('r')
reopened:update(0, 0)
pump()
assert(gates.A ~= rejected_gate, 'same report must be retryable')

engine.click('sessions_tab')
save.update_index(function(draft)
    draft.sessions.C = header('C')
    draft.sessions_index[#draft.sessions_index + 1] = 'C'
end)
finish(disk.active.power_di)
reopened:update(0, 0)
assert(engine.widget('A').content.hotspot.is_selected)

local function session_frame(hovered_id, pressed, held, dt, outside)
    engine.input.hotkey_item_discard_pressed = pressed
    engine.input.hotkey_item_discard = held
    local grid = engine.grid('workspace_inner')
    for _, widget in ipairs(grid._widgets) do
        local hovered = widget.name == hovered_id
        local hotspot = widget.content.hotspot
        hotspot.is_hover, hotspot.cursor_hover = hovered, hovered
    end
    local viewport = grid._scenegraph.workspace_inner
    local origin, size = viewport.world_position, viewport.size
    engine.input.cursor = {origin[1] + (outside and size[1] + 1 or size[1] / 2), origin[2] + size[2] / 2}
    reopened:update(dt, 0)
    return engine.draw(reopened)
end

local function release_discard()
    engine.input.hotkey_item_discard_pressed = false
    engine.input.hotkey_item_discard = false
    reopened:update(0, 0)
end

local function assert_history_unchanged()
    local history = pdi.data.save_data
    assert(table.concat(history.sessions_index, ',') == 'A,B,C')
    assert(history.sessions.A and history.sessions.B and history.sessions.C)
end

local function assert_idle_discard(message)
    assert(not disk.active.power_di, message)
    assert_history_unchanged()
    for _, id in ipairs({'A', 'B', 'C'}) do
        local widget = engine.widget(id)
        assert(not widget.style.timer_background.visible and not widget.content.deleting_active, message)
    end
end

session_frame(nil, true, true, 0)
session_frame('C', false, true, 2)
release_discard()
assert_idle_discard('pressing outside a card must not arm a later hover')

local c_card = engine.widget('C')
local c_timer = c_card.style.timer_background
session_frame('C', true, true, 0)
assert(c_timer.visible)
session_frame('B', false, true, 2)
assert(not c_timer.visible, 'switching cards must cancel the original timer')
session_frame('B', false, true, 2)
release_discard()
assert_idle_discard('switching cards must not discard either card')

session_frame('C', true, true, 0)
assert(c_timer.visible)
session_frame('C', false, false, 0.5)
assert(not c_timer.visible, 'release must hide the timer')
session_frame('C', false, true, 2)
release_discard()
assert_idle_discard('release must require a fresh press')

session_frame('C', true, true, 0)
assert(c_timer.visible)
engine.hidden_widget = 'C'
assert(not session_frame('C', false, true, 2).C and not c_timer.visible, 'an offscreen card must cancel')
engine.hidden_widget = nil
session_frame('C', false, true, 2)
release_discard()
assert_idle_discard('scrolling offscreen must require a fresh press')

session_frame('C', true, true, 0, true)
assert(not c_timer.visible, 'a clipped hotspot must not arm outside the viewport')
session_frame('C', false, true, 2, true)
release_discard()
assert_idle_discard('a clipped hotspot must not discard outside the viewport')

session_frame('C', true, true, 0)
assert(c_timer.visible)
session_frame('C', false, true, 2, true)
release_discard()
assert_idle_discard('leaving the viewport must cancel even with stale card hover')

session_frame('C', true, true, 0)
assert(c_timer.visible and c_card.content.deleting_active)
assert(c_timer.size_addition[1] == c_timer.default_size_addition[1])
assert(not engine.widget('A').style.timer_background.visible and not engine.widget('B').style.timer_background.visible)
session_frame('C', false, true, 0.5)
assert(c_timer.visible and c_timer.size_addition[1] == c_timer.default_size_addition[1] * 0.5)
assert(not disk.active.power_di)
session_frame('C', false, true, 0.5)
assert(not c_timer.visible and not c_card.content.deleting_active)
release_discard()
local delete_c = assert(disk.active.power_di, 'holding over an unselected card must discard it')
assert_history_unchanged()
assert(not disk.active.a and not disk.active.b and not disk.active.c, 'discard must not load a card')
finish(delete_c)
local remaining = session_frame('B', false, true, 2)
release_discard()
assert(table.concat(pdi.data.save_data.sessions_index, ',') == 'A,B')
assert(not pdi.data.save_data.sessions.C and pdi.data.save_data.sessions.A and pdi.data.save_data.sessions.B)
assert(not remaining.C and remaining.A and remaining.B, 'only the hovered card should disappear')
assert(engine.widget('A').content.hotspot.is_selected, 'discard must not change the selection')
assert(not disk.active.a and not disk.active.b and not disk.active.c, 'discard must leave archives alone')
assert(not disk.active.power_di and not remaining.B.style.timer_background.visible, 'held discard must not repeat')

local function discard(id)
    session_frame(id, true, true, 0)
    session_frame(id, false, true, 2)
    release_discard()
end
discard('A')
assert(disk.active.power_di and pdi.data.save_data.sessions.A, 'deletion must not change history before save')
finish(disk.active.power_di, nil, 'index failed')
assert(pdi.data.save_data.sessions.A and engine.draw(reopened).A, 'failed deletion keeps the selected card')
discard('A')
finish(disk.active.power_di)
assert(not pdi.data.save_data.sessions.A and pdi.data.save_data.sessions.B)
reopened:update(0, 0)
assert(disk.active.b and disk.active.b.kind == 'load', 'deleting the selected card must load its replacement')
finish(disk.active.b, session('B'))
engine.click('sessions_tab')
discard('B')
finish(disk.active.power_di)
reopened:update(0, 0)
assert(#pdi.data.save_data.sessions_index == 0 and not disk.active.a and not disk.active.b)
assert(not engine.draw(reopened).columns_frame)

-- Draw all five tiers, including older archives that only stored the initial challenge.
local tiers = {
    {'uprising', 2, 2, 1},
    {'malice', 3, 3, 2},
    {'heresy', 4, 4, 3},
    {'damnation', 5, 4, 4},
    {'auric', 5, 5, 5},
    {'legacy_damnation', 5, nil, 4},
    {'unknown', nil, nil, 0},
}
save.update_index(function(draft)
    for _, tier in ipairs(tiers) do
        local id = tier[1]
        local item = header(id)
        item.difficulty, item.resistance = tier[2], tier[3]
        draft.sessions[id] = item
        draft.sessions_index[#draft.sessions_index + 1] = id
    end
end)
finish(disk.active.power_di)
reopened:update(0, 0)
local tier_cards = engine.draw(reopened)
for _, tier in ipairs(tiers) do
    assert_difficulty_bars(assert(tier_cards[tier[1]], tier[1]), tier[4])
end

save.update_index(function(draft)
    draft.sessions.legacy_damnation.mission_data = {category = 'auric'}
end)
finish(disk.active.power_di)
reopened:update(0, 0)
assert_difficulty_bars(engine.draw(reopened).legacy_damnation, 5)
reopened:on_exit()

dofile('tests/audit/report_delivery.lua')({
    fixture = fixture, engine = engine, View = View, pdi = pdi, manager = manager,
    disk = disk, gates = gates, pump = pump, finish = finish, session = session, coroutines = coroutines,
})

do
    local dictionary = fixture.load('Power_DI_localization.lua')
    local original_localize = mod.localize
    function mod:localize(key, ...)
        local entry = dictionary[key]
        return entry and string.format(entry.en, ...) or original_localize(self, key, ...)
    end
    Managers.state.game_mode = nil
    pdi.data.session_data = session('local')
    local stock = pdi.report_manager.get_report_template('mloc_player_buffs_report')
    stock.id, stock.template_name, stock.name = 'buff-report', stock.name, 'Player buffs'
    pdi.report_manager.get_user_reports()[stock.id] = stock
    local defense = pdi.report_manager.get_report_template('mloc_defense_report')
    defense.id, defense.template_name, defense.name = 'state-defense', defense.name, 'Defense'
    pdi.report_manager.get_user_reports()[defense.id] = defense
    local dual = utilities.safe_clone(defense)
    dual.id, dual.name = 'dual-defense', 'Defense with two values'
    dual.values[2] = {field_name = 'health_damage', type = 'sum', label = 'mloc_confirmed_hp_loss',
        visible = true, format = 'number'}
    pdi.report_manager.get_user_reports()[dual.id] = dual
    local blocks = pdi.report_manager.get_report_template('mloc_player_blocked_report')
    blocks.id, blocks.template_name, blocks.name = 'block-outcomes', blocks.name, 'Blocked attacks'
    pdi.report_manager.get_user_reports()[blocks.id] = blocks
    local status = pdi.report_manager.get_report_template('mloc_player_status_report')
    status.id, status.template_name, status.name = 'status-time', status.name, 'Player Status'
    pdi.report_manager.get_user_reports()[status.id] = status
    local interactions = pdi.report_manager.get_report_template('mloc_player_interactions_report')
    interactions.id, interactions.template_name, interactions.name = 'interaction-categories', interactions.name, 'Interactions'
    pdi.report_manager.get_user_reports()[interactions.id] = interactions
    local tagging = pdi.report_manager.get_report_template('mloc_player_tagging_report')
    tagging.id, tagging.template_name, tagging.name = 'tagging-targets', tagging.name, 'Tagging'
    pdi.report_manager.get_user_reports()[tagging.id] = tagging
    local preview = pdi.report_manager.get_report_template('mloc_player_abilities_report')
    preview.id, preview.template_name, preview.name = 'player-abilities', preview.name, 'Player abilities report'
    pdi.report_manager.get_user_reports()[preview.id] = preview
    assert(#preview.values == 2 and preview.values[2].field_name == 'legacy_ability_events')
    save.update_index(function(draft)
        for _, id in ipairs({'buff-legacy', 'buff-measured'}) do
            draft.sessions[id] = header(id)
            draft.sessions_index[#draft.sessions_index + 1] = id
        end
    end)
    finish(assert(disk.active.power_di))

    local measured, legacy = session('buff-measured'), session('buff-legacy')
    measured.datasources.AttackReportManager = {{attacked_unit_uuid = 'unit', damage = 17,
        defender_state = 'knocked_down', defender_state_source = 'observed'}}
    measured.datasources.PlayerBlockedAttacks = {
        {player_unit_uuid = 'unit', attack_type = 'ranged', block_broken = false},
        {player_unit_uuid = 'unit', attack_type = 'melee', block_broken = true},
    }
    measured.datasources.PlayerProfiles.teammate = {
        character_id = 'alex', name = 'Alex', archetype = {archetype_icon_large = 'icon'},
    }
    measured.datasources.PlayerProfiles.quiet = {
        character_id = 'quiet', name = 'Quiet', archetype = {archetype_icon_large = 'icon'},
    }
    measured.datasources.PlayerAbilityCoverage = {
        {player_unit_uuid = 'unit', ability_type = 'grenade_ability', equipped_ability = 'veteran_frag_grenade',
            detector_template = 'veteran_frag_grenade', detector_supported = true, time = 1},
        {player_unit_uuid = 'teammate', ability_type = 'grenade_ability', equipped_ability = 'adamant_whistle',
            detector_supported = false, time = 1},
        {player_unit_uuid = 'quiet', ability_type = 'grenade_ability', equipped_ability = 'veteran_frag_grenade',
            detector_template = 'frag_grenade', detector_supported = true, time = 1},
    }
    measured.datasources.PlayerAbilities = {
        {player_unit_uuid = 'unit', event_kind = 'native_use', ability_type = 'grenade_ability',
            ability_name = 'veteran_frag_grenade', action_name = 'action_throw_grenade',
            charges_spent = 0, capture_source = 'native_ability_use', time = 2},
        {player_unit_uuid = 'unit', event_kind = 'native_use', ability_type = 'grenade_ability',
            ability_name = 'veteran_frag_grenade', action_name = 'action_underhand_throw_grenade',
            charges_spent = 2, capture_source = 'native_ability_use', time = 3},
    }
    measured.datasources.InteracteeSystem = {
        {interaction_type = 'revive', interactor_unit_uuid = 'unit', interactee_unit_uuid = 'teammate',
            event = 'interaction_stopped', result = 'success'},
        {interaction_type = 'decoding', interactor_unit_uuid = 'unit',
            event = 'interaction_stopped', result = 'success'},
    }
    measured.datasources.SmartTagSystem = {
        {event = 'set_smart_tag', template_name = 'location_ping', tagger_unit_uuid = 'unit', target_location = {1, 2, 3}},
        {event = 'set_smart_tag', template_name = 'enemy', tagger_unit_uuid = 'unit'},
        {event = 'smart_tag_reply', template_name = 'location_ping', tagger_unit_uuid = 'unit',
            replier_unit_uuid = 'teammate', reply_name = 'follow_you', target_location = {1, 2, 3}},
    }
    measured.datasources.PlayerUnitStatus = {
        {player_unit_uuid = 'unit', state_name = 'walking', time = 2},
        {player_unit_uuid = 'unit', state_name = 'knocked_down', previous_state_name = 'walking', time = 4},
        {player_unit_uuid = 'unit', state_name = 'walking', previous_state_name = 'knocked_down', time = 10.5},
    }
    measured.datasources.PlayerBuffUptime = {
        {kind = 'capture_start'},
        {kind = 'block', player = 'same-profile-id', player_name = 'Captured instead of profile', observed_seconds = 100,
            buffs = {stacked_sample = {['1'] = 30, ['2'] = 20}}},
        {kind = 'block', player = 'zz-capture', player_name = 'Captured only', observed_seconds = 50,
            buffs = {stacked_sample = {['1'] = 5}}},
    }
    legacy.datasources.PlayerBuffExtension = {{unit_uuid = 'unit', event = 'add_buff'},
        {unit_uuid = 'unit', event = 'remove_buff'}}
    local report_view = View:new({}, pdi)
    engine.instance = report_view
    report_view:on_enter()
    report_view:update(0, 0)
    finish(assert(disk.active.buff_measured), measured)
    engine.click(stock.id)
    report_view:update(0, 0)
    pump()
    local function row_order()
        local order = {}
        for i, widget in ipairs(engine.grid('report_rows_inner')._widgets) do order[i] = widget.name end
        return table.concat(order, ',')
    end
    local function cell(widget, index)
        local pass = widget.passes[index + 1]
        return pass and widget.content[pass.value_id]
    end
    local function label(widget)
        return widget.content.row_title.text
    end

    local drawn = engine.draw(report_view)
    assert(drawn.columns_frame and row_order() == 'source_category,buff_activity_type,template_name,stack_level')
    assert(drawn['pivot_column_same-profile-id'].content.column_title.text == 'Profile buff-measured')
    assert(drawn['pivot_column_zz-capture'].content.column_title.text == 'Captured only')
    local rows, values = engine.grid('rows_grid')._widgets, engine.grid('values_grid')._widgets
    assert(label(rows[1]) == 'Buff uptime (% of observed gameplay)' and not cell(values[1], 1))
    assert(engine.drawn[rows[2]] and engine.drawn[values[2]])
    engine.click(rows[1])
    engine.draw(report_view)
    assert(not engine.drawn[rows[2]] and not engine.drawn[values[2]])
    engine.click(rows[1])
    engine.draw(report_view)
    assert(engine.drawn[rows[2]] and engine.drawn[values[2]])
    assert(label(rows[2]) == 'Generic' and not cell(values[2], 1))
    assert(not engine.drawn[rows[3]] and not engine.drawn[values[3]])
    engine.click(rows[2])
    engine.draw(report_view)
    assert(engine.drawn[rows[3]] and engine.drawn[values[3]])
    assert(label(rows[3]) == 'Unknown' and not cell(values[3], 1))
    assert(not engine.drawn[rows[4]] and not engine.drawn[values[4]])
    engine.click(rows[3])
    engine.draw(report_view)
    assert(engine.drawn[rows[4]] and engine.drawn[values[4]])
    assert(label(rows[4]) == 'stacked sample' and cell(values[4], 1) == '50.0%')
    engine.click(rows[4])
    engine.draw(report_view)
    assert(engine.drawn[rows[5]] and engine.drawn[rows[6]] and engine.drawn[values[5]] and engine.drawn[values[6]])
    assert(label(rows[5]) == 'Stack 1+' and cell(values[5], 1) == '50.0%')
    assert(label(rows[6]) == 'Stack 2+' and cell(values[6], 1) == '20.0%' and cell(values[6], 2) == '—')
    engine.click(rows[2])
    engine.draw(report_view)
    for i = 3, 6 do assert(not engine.drawn[rows[i]] and not engine.drawn[values[i]]) end

    local original_lookups = pdi.lookup_manager
    pdi.lookup_manager = {
        get_lookup_tables = function()
            return {minion_categories = {}, damage_categories = {},
                player_state_categories = fixture.load('templates/custom_lookup_table_templates/player_state_categories.lua')}
        end,
        get_minion_categories_revision = function() return 'fixture' end,
        get_damage_categories_revision = function() return 'fixture' end,
    }
    engine.click(defense.id)
    report_view:update(0, 0)
    pump()
    assert(engine.draw(report_view).columns_frame and row_order() == 'defender_state_category,defender_state,attacker_type,attacker_class')
    rows, values = engine.grid('rows_grid')._widgets, engine.grid('values_grid')._widgets
    assert(label(rows[1]) == 'Reported damage' and cell(values[1], 1) == '17')
    assert(engine.drawn[rows[2]] and label(rows[2]) == dictionary.mloc_disabled_player_state.en)
    engine.click(rows[2])
    engine.draw(report_view)
    assert(engine.drawn[rows[3]] and engine.drawn[values[3]] and label(rows[3]) == 'Downed' and cell(values[3], 1) == '17')
    engine.click(dual.id)
    report_view:update(0, 0)
    pump()
    local function visible_labels()
        engine.draw(report_view)
        local labels = {}
        for _, widget in ipairs(engine.grid('rows_grid')._widgets) do
            if engine.drawn[widget] then labels[#labels + 1] = label(widget) end
        end
        return table.concat(labels, ',')
    end
    assert(visible_labels() == 'Reported damage,Confirmed HP loss')

    mod.settings.auto_expand_report = 'disabled'
    engine.click(defense.id)
    report_view:update(0, 0)
    pump()
    assert(visible_labels() == 'Reported damage')

    mod.settings.auto_expand_report = 'all'
    report_view:update(0, 0)
    assert(visible_labels() == 'Reported damage', 'setting changes apply on the next load')
    engine.click(dual.id)
    report_view:update(0, 0)
    pump()
    local disabled = dictionary.mloc_disabled_player_state.en
    assert(visible_labels() == table.concat({'Reported damage', disabled, 'Confirmed HP loss', disabled}, ','))
    mod.settings.auto_expand_report = nil

    engine.click(blocks.id)
    report_view:update(0, 0)
    pump()
    assert(visible_labels() == 'Blocked attacks,Blocks held,Guard breaks')
    rows, values = engine.grid('rows_grid')._widgets, engine.grid('values_grid')._widgets
    assert(cell(values[1], 1) == '2' and cell(values[2], 1) == '1')
    engine.click(rows[2])
    assert(visible_labels() == 'Blocked attacks,Blocks held,Ranged,Guard breaks')
    assert(cell(values[3], 1) == '1')

    engine.click(status.id)
    report_view:update(0, 0)
    pump()
    assert(visible_labels() == 'Observed state time,State entries')
    rows, values = engine.grid('rows_grid')._widgets, engine.grid('values_grid')._widgets
    assert(cell(values[1], 1) == '0:08.5')
    engine.click(rows[1])
    engine.draw(report_view)
    assert(engine.drawn[rows[2]] and label(rows[2]) == disabled and cell(values[2], 1) == '0:06.5')
    engine.click(rows[2])
    engine.draw(report_view)
    assert(engine.drawn[rows[3]] and label(rows[3]) == 'knocked down' and cell(values[3], 1) == '0:06.5')

    engine.click('report_edit')
    report_view:update(0, 0)
    local duration = engine.grid('values_grid')._widgets[1].content
    assert(duration.child_widgets.format_input_widget.content.selected_id == 'duration')
    engine.logic('save_button')
    engine.click('save_button')
    report_view:update(0, 0)
    assert(pdi.report_manager.get_user_reports()[status.id].values[1].format == 'duration')
    finish(assert(disk.active.power_di))
    report_view:update(0, 0)
    pump()

    engine.click(interactions.id)
    report_view:update(0, 0)
    pump()
    assert(visible_labels() == 'Successful interactions,Teammate assistance,Mission objectives')
    rows, values = engine.grid('rows_grid')._widgets, engine.grid('values_grid')._widgets
    assert(cell(values[1], 1) == '2')
    engine.click(rows[2])
    engine.draw(report_view)
    engine.click(rows[3])
    assert(visible_labels() == 'Successful interactions,Teammate assistance,revive,Alex,Mission objectives')
    assert(cell(values[4], 1) == '1')

    engine.click(tagging.id)
    report_view:update(0, 0)
    pump()
    assert(visible_labels() == 'Tags placed,Replies received')
    rows, values = engine.grid('rows_grid')._widgets, engine.grid('values_grid')._widgets
    assert(cell(values[1], 1) == '2')
    for i, widget in ipairs(rows) do
        if label(widget) == 'Replies received' then
            assert(cell(values[i], 1) == '1')
            engine.click(widget)
            break
        end
    end
    assert(visible_labels() == 'Tags placed,Replies received,Position pings,Unresolved targets')

    mod.settings.auto_expand_report = 'disabled'
    engine.click(preview.id)
    report_view:update(0, 0)
    pump()
    assert(row_order() == 'ability_type,ability_name,use_variant')
    local preview_headings = visible_labels()
    local preview_drawn = engine.draw(report_view)
    assert(preview_headings == 'Observed uses',
        preview_headings .. ': ' .. tostring(preview_drawn.error_message and preview_drawn.error_message.content.text))
    rows, values = engine.grid('rows_grid')._widgets, engine.grid('values_grid')._widgets
    assert(cell(values[1], 1) == '—' and cell(values[1], 2) == '0' and cell(values[1], 3) == '2')
    engine.click(rows[1])
    local function visible_row(name)
        engine.draw(report_view)
        for i, widget in ipairs(rows) do
            if label(widget) == name and engine.drawn[widget] then return widget, values[i] end
        end
    end
    local blitz = visible_row(dictionary.mloc_blitz_ability.en)
    engine.click(assert(blitz))
    local frag, frag_values = visible_row('Frag Grenade')
    assert(frag and cell(frag_values, 2) == '0' and cell(frag_values, 3) == '2')
    engine.click(frag)
    local _, overhand = visible_row('Overhand')
    local _, underhand = visible_row('Underhand')
    assert(overhand and underhand and cell(overhand, 3) == '1' and cell(underhand, 3) == '1')

    mod.settings.auto_expand_report = nil
    pdi.lookup_manager = original_lookups
    engine.click(stock.id)
    report_view:update(0, 0)
    pump()

    engine.click('sessions_tab')
    engine.select('workspace_inner', 2)
    report_view:update(0, 0)
    finish(assert(disk.active.buff_legacy), legacy)
    report_view:update(0, 0)
    pump()
    local function assert_legacy()
        assert(engine.draw(report_view).columns_frame and row_order() == 'source_category,source_name,event,template_name')
        assert(label(engine.grid('rows_grid')._widgets[1]) == 'Buff events (legacy recording)')
        assert(cell(engine.grid('values_grid')._widgets[1], 1) == '2')
    end
    assert_legacy()

    engine.click('report_edit')
    report_view:update(0, 0)
    local measure = engine.grid('values_grid')._widgets[1]
    local type_options = measure.content.child_widgets.type_input_widget
    assert(measure.content.value_template.type == 'max' and type_options.content.selected_id == 'max')
    engine.click(measure, 'expand_hotspot')
    engine.logic(measure.name)
    engine.draw(report_view)
    assert(engine.drawn[type_options])
    engine.click(type_options, 'hotspot_count')
    assert(measure.content.value_template.type == 'count')
    engine.click(type_options, 'hotspot_max')
    report_view:update(0, 0)
    engine.logic('save_button')
    engine.click('save_button')
    report_view:update(0, 0)
    local saved = pdi.report_manager.get_user_reports()[stock.id]
    assert(saved.dataset_name == stock.dataset_name and saved.values[1].type == 'max'
        and saved.values[1].label == 'mloc_buff_observed_uptime' and saved.report_type == 'pivot_table')
    finish(assert(disk.active.power_di))
    report_view:update(0, 0)
    pump()
    assert_legacy()
    report_view:on_exit()
    mod.localize = original_localize
end
