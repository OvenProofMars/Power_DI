return function(t)
    local engine, View, pdi = t.engine, t.View, t.pdi
    local fixture, reports, datasets, sessions = t.fixture, t.pdi.report_manager, t.pdi.dataset_manager, t.pdi.session_manager
    local disk, gates = t.disk, t.gates
    local Promise = fixture.Promise
    local pump, finish = t.pump, t.finish
    local current_id = 'delivery'
    Managers.connection.session_id = function() return current_id end
    Managers.time = {has_timer = function() return false end}
    pdi.save_manager.set_auto_save(false)

    local function row(amount)
        return {group = 'same-profile-id', kind = 'row', amount = amount}
    end
    local function set_rows(session, ...)
        local events = {}
        for i = 1, select('#', ...) do events[i] = row(select(i, ...)) end
        session.datasources.Events = events
        datasets.invalidate_session(session)
    end
    local function open()
        local view = View:new({}, pdi)
        engine.instance = view
        view:on_enter()
        engine.click('r')
        view:update(0, 0)
        pump()
        return view
    end
    local function close(view)
        view:on_exit()
        engine.instance = nil
    end
    local function total(view)
        if not engine.draw(view).columns_frame then return end
        local widget = assert(engine.grid('values_grid')._widgets[1])
        return widget.content[widget.passes[2].value_id]
    end
    local function error_text(view)
        return engine.draw(view).error_message.content.text
    end
    local function resolve(id)
        assert(gates[id]):resolve(true)
        pump()
    end
    local function index(id, terminal)
        pdi.save_manager.update_index(function(draft)
            draft.sessions[id] = {session_id = id, start_time = 1, end_time = terminal and 2 or nil,
                mission = {texture_big = '', mission_name = 'mission'}}
            draft.sessions_index[#draft.sessions_index + 1] = id
        end)
        finish(disk.active.power_di)
    end

    -- Knowledge of B's raw 7 is not enough to start report work before the indexed read.
    index('delivery')
    local b = sessions.resume_or_create_session()
    set_rows(b, 7)
    pump()
    local live = open()
    assert(not gates.delivery and not total(live) and disk.active.delivery.kind == 'load')
    local archive = t.session('delivery')
    archive.datasources.Events = {row(10), row(6)}
    finish(disk.active.delivery, archive)
    resolve('delivery')
    assert(total(live) == '23' and not disk.active.delivery and disk.active.power_di)
    finish(disk.active.power_di)
    close(live)
    sessions.suspend_recording()
    pump()
    finish(disk.active.delivery)
    finish(disk.active.power_di)

    index('read-failure')
    current_id = 'read-failure'
    local unreadable = sessions.resume_or_create_session()
    set_rows(unreadable, 7)
    pump()
    local failed_view = open()
    finish(disk.active.read_failure, nil, 'recovery read failed')
    assert(not total(failed_view) and error_text(failed_view):find('recovery read failed', 1, true))
    assert(not gates['read-failure'] and not disk.active.read_failure)
    close(failed_view)
    sessions.suspend_recording()
    pump()

    -- Exercise invalidation of the exact same object at each delivery boundary.
    local live_source = t.session('same-object')
    sessions.prepare_session(live_source)
    pdi.data.session_data = live_source
    local generate = reports.generate_report
    for _, stage in ipairs({'dataset', 'dataset-error', 'pivot', 'settled', 'displayed'}) do
        set_rows(live_source, 7)
        local requests, started_pivot, held = 0, false, nil
        local hold = Promise:new()
        pdi.debug = function(name, message)
            if name == 'generate_pivot_table_report_coroutine' and message == 'group data start' then started_pivot = true end
        end
        reports.generate_report = function(...)
            requests = requests + 1
            local request = generate(...)
            if stage == 'settled' and requests == 1 then
                return request:next(function(result) held = result; return hold end)
            end
            return request
        end
        if stage == 'pivot' then fixture.set_query_step_ms(1) end
        local view = open()
        local old_gate = assert(gates['same-object'])
        if stage == 'pivot' then
            old_gate:resolve(true)
            for _ = 1, 25 do
                fixture.pump(); t.coroutines.update(); fixture.pump()
                if started_pivot then break end
            end
            assert(started_pivot and not total(view), 'pivot did not suspend during filtering')
            fixture.set_query_step_ms(0)
        elseif stage == 'settled' or stage == 'displayed' then
            resolve('same-object')
            if stage == 'settled' then
                assert(held and live_source.reports.r == held[1] and not total(view))
            else
                assert(total(view) == '7')
            end
        end
        set_rows(live_source, 10, 6, 7)
        if stage == 'dataset' then old_gate:resolve(true) end
        if stage == 'dataset-error' then old_gate:reject('stale generation error') end
        if stage == 'settled' then hold:resolve(held) end
        pump()
        if stage == 'displayed' then view:update(0, 0) end
        assert(not total(view) and error_text(view) == '' and requests == 1, stage)
        view:update(0, 0)
        pump()
        assert(gates['same-object'] ~= old_gate and requests == 2, stage)
        resolve('same-object')
        assert(total(view) == '23' and not disk.active['same_object'], stage)
        view:update(0, 0)
        pump()
        assert(requests == 2)
        close(view)
    end
    pdi.debug = function() end

    reports.generate_report = generate
    local library = pdi.data.save_data.report_templates
    local other = pdi.utilities.safe_clone(library.r)
    other.id, other.name = 'other-report', 'Other report'
    other.values[1].type = 'count'
    library[other.id] = other
    set_rows(live_source, 10, 6, 7)
    local clone_started, clone_finished = false, false
    pdi.debug = function(name, message)
        if name == 'clone_datasource_coroutine' then
            if message == 'start' then clone_started = true end
            if message == 'end' then clone_finished = true end
        end
    end
    fixture.set_query_step_ms(1)
    local switched = open()
    local superseded = gates['same-object']
    superseded:resolve(true)
    fixture.pump(); t.coroutines.update(); fixture.pump()
    assert(clone_started and not clone_finished and not total(switched))
    engine.click(other.id)
    switched:update(0, 0)
    pump()
    assert(gates['same-object'] ~= superseded)
    assert(not clone_finished and not live_source.reports.r and error_text(switched) == '')
    pdi.debug = function() end
    fixture.set_query_step_ms(0)
    resolve('same-object')
    assert(total(switched) == '3', 'the replacement must render without finishing the obsolete clone')
    close(switched)

    -- The pivot has already settled, but the Reports consumer has not accepted it.
    -- An old locale may neither render nor write the terminal report cache.
    index('locale-archive', true)
    pdi.data.session_data = nil
    local language = 'en'
    Managers.localization = {language = function() return language end, is_ready = function() return true end}
    local requests, held, archive_session = 0, nil, nil
    local hold = Promise:new()
    reports.generate_report = function(session, ...)
        archive_session = session
        requests = requests + 1
        local request = generate(session, ...)
        if requests == 1 then return request:next(function(result) held = result; return hold end) end
        return request
    end
    local locale_view = open()
    local old = t.session('locale-archive')
    old.datasources.Events = {row(23)}
    finish(disk.active.locale_archive, old)
    locale_view:update(0, 0)
    pump()
    resolve('locale-archive')
    local warm_events = archive_session.datasets.events
    assert(held and held[1] and not total(locale_view))
    language = 'zh-cn'
    hold:resolve(held)
    pump()
    assert(not total(locale_view) and not disk.active.locale_archive and error_text(locale_view) == '')
    locale_view:update(0, 0)
    pump()
    assert(total(locale_view) == '23' and requests == 2 and archive_session.datasets.events == warm_events)
    assert(not disk.active.locale_archive)
    fixture.advance_wall_ms(3000)
    pump()
    local in_flight = assert(disk.active.locale_archive)
    language = 'zh-tw'
    finish(in_flight, nil, 'stale cache save error')
    assert(error_text(locale_view) == '')
    locale_view:update(0, 0)
    assert(not total(locale_view))
    locale_view:update(0, 0)
    pump()
    assert(total(locale_view) == '23' and requests == 3)
    fixture.advance_wall_ms(3000)
    pump()
    finish(assert(disk.active.locale_archive))

    -- A coherent warm hit with delayed delivery is still subject to the live locale.
    local pending = Promise:new()
    reports.generate_report = function(...)
        return generate(...):next(function(result)
            assert(result[2], 'expected a warm cache result before delivery')
            held = result
            return pending
        end)
    end
    t.manager.setup_reports()
    locale_view:update(0, 0)
    pump()
    assert(held[2] and not total(locale_view))
    engine.click('sessions_tab')
    language = 'en'
    pending:resolve(held)
    pump()
    local session_widgets = engine.draw(locale_view)
    assert(session_widgets.sessions_tab and not session_widgets.columns_frame and not disk.active.locale_archive)
    assert(not session_widgets.create_report and not session_widgets.r, 'replaced Reports widgets leaked into Sessions')
    close(locale_view)

    -- An in-flight report does not come back after the view is destroyed.
    reports.generate_report = generate
    pdi.data.session_data = live_source
    set_rows(live_source, 7)
    local closed = open()
    local pending_dataset = gates['same-object']
    close(closed)
    pending_dataset:resolve(true)
    pump()
    assert(engine.renderer_count == 0 and not disk.active['same_object'])

    -- Enter Edit after report generation settles, but before its result is delivered.
    set_rows(live_source, 11)
    local edit_delivery = Promise:new()
    local edit_result
    reports.generate_report = function(...)
        return generate(...):next(function(result)
            edit_result = result
            return edit_delivery
        end)
    end
    local editing = open()
    resolve('same-object')
    assert(edit_result and edit_result[1] and not total(editing))
    engine.click('report_edit')
    editing:update(0, 0)
    assert(engine.draw(editing).name_input)
    edit_delivery:resolve(edit_result)
    pump()
    local edit_widgets = engine.draw(editing)
    assert(edit_widgets.name_input and not edit_widgets.columns_frame, 'pending pivot drew over the editor')

    reports.generate_report = generate
    engine.click('exit_button')
    editing:update(0, 0)
    editing:update(0, 0)
    pump()
    assert(total(editing) == '11' and not engine.draw(editing).name_input)
    close(editing)

    do
        local log_info = Log.info
        local lines = {}
        Log.info = function(category, format, ...)
            if category == 'Power_DI' then lines[#lines + 1] = string.format(format, ...) end
        end
        fixture.mod.settings.report_timing = true
        fixture.set_query_step_ms(0.125)
        pdi.data.session_data = nil
        index('timed-archive', true)
        local timed = open()
        fixture.advance_wall_ms(40)
        local recorded = t.session('timed-archive')
        recorded.datasources.Events = {row(12)}
        finish(assert(disk.active.timed_archive), recorded)
        assert(#lines == 1 and lines[1]:find('Report archive timing [timed-archive] (ms): wall=40.00', 1, true))
        timed:update(0, 0)
        pump()
        fixture.advance_wall_ms(20)
        resolve('timed-archive')
        assert(total(timed) == '12' and #lines == 2)
        assert(lines[2]:find('dataset[cache=miss', 1, true) and lines[2]:find('pivot[cache=miss', 1, true))
        local dataset_work = tonumber(lines[2]:match('dataset%[.- work=([%d%.]+)'))
        local pivot_work = tonumber(lines[2]:match('pivot%[.- work=([%d%.]+)'))
        assert(dataset_work > 0 and pivot_work > 0 and tonumber(lines[2]:match('widgets=([%d%.]+)')) > 0)
        assert(not disk.active.timed_archive)

        -- A second request is still in flight when the first cache reaches its deadline.
        local delivery = Promise:new()
        local prepared
        reports.generate_report = function(...)
            return generate(...):next(function(result) prepared = result; return delivery end)
        end
        engine.click(other.id)
        timed:update(0, 0)
        pump()
        assert(prepared and not total(timed))
        fixture.advance_wall_ms(4000)
        pump()
        assert(not disk.active.timed_archive, 'cache write started while a report was loading')
        reports.generate_report = generate
        delivery:resolve(prepared)
        pump()
        assert(total(timed) == '1' and #lines == 3 and not disk.active.timed_archive)

        close(timed)
        timed = open()
        timed:update(0, 0)
        pump()
        assert(total(timed) == '12' and #lines == 4 and not disk.active.timed_archive)
        local warm = 'cache=hit wall=0.00 queue=0.00 work=0.00 peak_slice=0.00 slices=0'
        assert(lines[4]:find('dataset[' .. warm .. ']', 1, true) and lines[4]:find('pivot[' .. warm .. ']', 1, true))

        fixture.mod.settings.report_timing = false
        fixture.set_query_step_ms(0)
        t.manager.setup_reports()
        timed:update(0, 0)
        pump()
        assert(total(timed) == '12' and #lines == 4)
        close(timed)
        fixture.advance_wall_ms(3000)
        pump()
        local write = assert(disk.active.timed_archive)
        assert(write.kind == 'save' and write.data.reports.r and write.data.reports[other.id]
            and write.data.datasources.Events[1].amount == 12)
        finish(write)
        local function write_count()
            local count = 0
            for _, token in ipairs(disk.started) do
                if token.filename == 'timed_archive' and token.kind == 'save' then count = count + 1 end
            end
            return count
        end
        assert(write_count() == 1, 'both reports must share one archive write')

        assert(sessions.queue_report_cache_save(recorded, 'r', function() return true end))
        local deleted = fixture.observe(sessions.delete_session('timed-archive'))
        finish(assert(disk.active.power_di))
        fixture.advance_wall_ms(3000)
        pump()
        assert(deleted.value and write_count() == 1 and not disk.active.timed_archive)
        pdi.data.session_data = live_source
        Log.info = log_info
    end

    Managers.localization = nil
    Managers.state.game_mode = {game_mode_name = function() return 'mission' end}
    reports.register_report({name = 'audit_override', dataset_name = 'events', report_type = 'pivot_table',
        columns = {'group'}, rows = {'kind'}, values = {{field_name = 'amount', type = 'sum', visible = true, format = 'number', label = 'Amount'}},
        filters = {'amount < 0', 'true'}, filter_function_string = 'return select(1, ...).amount > 0'})
    local new_view = open()
    local function choose(widget, id)
        local content = assert(engine.widget(widget)).content
        local idx = assert(content.options_by_id[id]).index
        content.start_index = math.min(idx, #content.options - content.num_visible_options + 1)
        assert(content.start_index >= 1)
        local hotspot = content['option_hotspot_' .. (idx - content.start_index + 1)]
        hotspot.on_pressed = true
        engine.logic(widget)
        hotspot.on_pressed = nil
    end
    local function new_from(template, name, changed_text, inspect)
        engine.click('create_report')
        new_view:update(0, 0)
        new_view:update(0, 0)
        choose('template_input', template)
        new_view:update(0, 0)
        engine.widget('name_input').content.input_text = name
        if changed_text then engine.widget('data_filter_input').content.input_text = changed_text end
        new_view:update(0, 0)
        if inspect then inspect() end
        engine.logic('save_button')
        engine.click('save_button')
        new_view:update(0, 0)
        finish(assert(disk.active.power_di))
        for _, saved in pairs(pdi.data.save_data.report_templates) do
            if saved.name == name then return saved end
        end
        error('new report was not saved')
    end
    local copied = new_from('audit_override', 'Untouched override copy')
    assert(copied.stock_filter_migration == 1 and #copied.filters == 2 and copied.filters[1] == 'amount < 0'
        and copied.filters[2] == 'true' and copied.filter_function_string == 'return select(1, ...).amount > 0')
    local historical = 'event_type = "Charge used" and player ~ nil'
    local manual = new_from('mloc_player_abilities_report', 'Intentional legacy filter', historical)
    assert(manual.stock_filter_migration == 1 and manual.filters[1] == historical and manual.filter_function_string == nil)
    local mod = fixture.mod
    local original_localize = mod.localize
    local strings = fixture.load('Power_DI_localization.lua')
    local translated = {mloc_estimated_hp_loss = true, mloc_reported_only_kills = true, mloc_confirmed_hp_loss = true}
    function mod:localize(key)
        if translated[key] then return strings[key]['zh-cn'] end
        return original_localize(self, key)
    end
    local attack = new_from('mloc_attack_report', 'Intentional P1 Attack', nil, function()
        local fields = {}
        for _, widget in ipairs(engine.grid('dataset_fields_grid')._widgets) do fields[widget.name] = widget end
        for _, name in ipairs({'estimated_health_damage', 'reported_only_kill', 'health_damage'}) do
            assert(fields[name].content.title.text == name)
        end
        assert(fields.estimated_health_damage_source.content.title.text == 'estimated_health_damage_source')
        assert(engine.widget('estimated_health_damage').content.field_input.text == 'estimated_health_damage')
        local filter = engine.widget('data_filter_input').content.input_text
        assert(filter:find('arg1.estimated_health_damage', 1, true) and not filter:find('arg1.health_damage', 1, true))
    end)
    mod.localize = original_localize
    assert(attack.stock_hp_loss_migration == 1 and attack.values[1].field_name == 'estimated_health_damage'
        and attack.values[2].field_name == 'killed' and #attack.values == 7)
    table.remove(attack.values, 1)
    table.insert(attack.values, 1, {
        field_name = 'damage', type = 'sum', label = 'mloc_reported_damage', visible = true, format = 'number',
    })
    table.insert(attack.values, 2, {
        field_name = 'health_damage', type = 'sum', label = 'mloc_confirmed_hp_loss', visible = true, format = 'number',
    })
    attack.values[3].label, attack.values[7].label, attack.values[8].label = 'Kills', 'Crit percent', 'Weakspot percent'
    attack.stock_hp_loss_migration = nil
    local p1_hash = pdi.utilities.hash(attack.values)
    new_view:update(0, 0)
    engine.click('report_edit')
    new_view:update(0, 0)
    engine.logic('save_button')
    engine.click('save_button')
    new_view:update(0, 0)
    finish(assert(disk.active.power_di))
    close(new_view)
    local new_library = fixture.load('modules/report_manager.lua')
    pdi.report_manager = new_library
    new_library.init(pdi)
    assert(new_library.get_user_reports()[manual.id].filters[1] == historical and not disk.active.power_di)
    local edited_attack = new_library.get_user_reports()[attack.id]
    assert(edited_attack.stock_hp_loss_migration == 1 and pdi.utilities.hash(edited_attack.values) == p1_hash
        and not disk.active.power_di)
end
