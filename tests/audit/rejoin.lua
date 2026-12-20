return function(fixture, utilities, shared)
    local Promise, mod = fixture.Promise, fixture.mod
    local current_id = 'resume'
    Managers = {
        state = {}, connection = {session_id = function() return current_id end},
        mechanism = {backend_mission_id = function() end},
    }
    mod.utilities = {get_gameplay_time = function() return 0 end}

    local function system(files)
        local disk = fixture.install_save_system()
        disk.files = files or {}
        local pdi = {promise = Promise, utilities = utilities, data = {},
            datasource_manager = shared.datasource_manager, dataset_manager = shared.dataset_manager,
            report_manager = shared.report_manager}
        local sessions = fixture.load('modules/session_manager.lua')
        local save = fixture.load('modules/save_manager.lua')
        pdi.session_manager, pdi.save_manager = sessions, save
        sessions.init(pdi)
        save.set_auto_save(false)
        local boot = fixture.observe(save.init(pdi))
        local env = {disk = disk, pdi = pdi, sessions = sessions, boot = boot}
        function env:tick() save.update(); fixture.pump() end
        function env:write(name, err)
            local token = assert(disk.active[name], name)
            assert(token.kind == 'save', name)
            disk:finish(token, nil, err)
            self:tick()
            return token.data
        end
        function env:read(name, err)
            local token = assert(disk.active[name], name)
            assert(token.kind == 'load', name)
            if err then disk:finish(token, nil, err) else disk:complete(token) end
            self:tick()
        end
        function env:until_settled(predicate)
            for _ = 1, 150 do
                if predicate() then return end
                for _, token in pairs(disk.active) do disk:complete(token) end
                self:tick()
            end
            error('rejoin fixture did not settle')
        end
        function env:enter(id, amount)
            current_id = id
            local session = sessions.resume_or_create_session()
            if amount then session.datasources.Events[1] = {amount = amount} end
            local ready = fixture.observe(sessions.await_recovery(session))
            fixture.pump()
            return session, ready
        end
        function env:park()
            local owner = assert(sessions.get_recording_or_recent())
            sessions.suspend_recording()
            fixture.pump()
            assert(owner.info.status == 'suspended' and not owner.info.end_time)
        end
        function env:checkpoint(owner)
            local result = fixture.observe(sessions.checkpoint(owner))
            self:until_settled(function() return result.done end)
            assert(result.value, result.error)
        end
        return env
    end

    local function capture_is(session, ...)
        local events = session.datasources.Events
        assert(#events == select('#', ...), 'unexpected capture length: '..#events)
        for i = 1, #events do assert(events[i].amount == select(i, ...), 'wrong event at '..i) end
    end
    local function restart_capture(env, ...)
        local previous = SaveSystem
        local reload = system(utilities.safe_clone(env.disk.files))
        reload:until_settled(function() return reload.boot.done and not next(reload.disk.active) end)
        capture_is(assert(reload.pdi.data.session_data), ...)
        SaveSystem = previous
    end
    local function committed_entry(env, id)
        env:write(id)
        env:write('power_di')
    end

    for _, ordering in ipairs({'committed', 'payload_pending', 'index_pending', 'payload_failed', 'index_failed'}) do
        local env = system()
        env:read('power_di')
        Managers.player = {local_player = function()
            return {profile = function() return {character_id = 'recording-character'} end}
        end}
        local a = env:enter('resume', 10)
        Managers.player = nil
        assert(a.info.local_player_character_id == 'recording-character')
        a.info.start_time, a.info.mission_data = 123, {category = 'auric'}
        shared.datasource_manager.record_keyed(a.datasources, 'UnitSpawnerManager', 'gone', {name = 'old'})
        shared.datasource_manager.record_keyed(a.datasources, 'UnitSpawnerManager', 'kept', {name = 'keep'})
        committed_entry(env, 'resume')
        env:checkpoint(a)
        a.datasources.Events[2] = {amount = 6}
        env:park()
        if ordering == 'committed' or ordering == 'index_pending' or ordering == 'index_failed' then env:write('resume') end
        if ordering == 'committed' then env:write('power_di') end
        local b, ready = env:enter('resume', 7)
        shared.datasource_manager.record_keyed(b.datasources, 'UnitSpawnerManager', 'gone', nil)
        assert(b.checkpoint_id ~= a.checkpoint_id)
        if ordering == 'committed' then
            assert(not ready.done and env.disk.active.resume.kind == 'load')
            env:read('resume')
        else
            assert(ready.value and b.info.resumed, 'RAM recovery waited for persistence: '..ordering)
            if ordering == 'payload_pending' or ordering == 'payload_failed' then
                env:write('resume', ordering == 'payload_failed' and 'suspended payload failed' or nil)
            end
            if ordering == 'index_failed' then
                env:write('power_di', 'suspended index failed')
                assert(env.pdi.data.save_data.checkpoint_banks['1'] == a.checkpoint_id)
                restart_capture(env, 10, 6)
            elseif ordering ~= 'payload_failed' then
                env:write('power_di')
            end
        end
        assert(ready.value and b.info.start_time == 123 and b.info.mission_data.category == 'auric')
        assert(not b.info.end_time and not b.info.status and not b.info.outcome)
        capture_is(b, 10, 6, 7)
        if ordering == 'payload_failed' then
            restart_capture(env, 10)
            local fallback = env:write('resume')
            capture_is(fallback, 10, 6)
            assert(fallback.checkpoint_id == a.checkpoint_id)
            restart_capture(env, 10, 6)
        end
        env:write('power_di')
        assert(table.concat(env.pdi.data.save_data.sessions_index, ',') == 'resume')
        assert(env.pdi.data.save_data.sessions.resume.checkpoint_id == b.checkpoint_id)
        restart_capture(env, 10, 6)
        env:checkpoint(b)
        restart_capture(env, 10, 6, 7)
        if ordering ~= 'committed' then
            -- Deletion applied before the first full checkpoint must not import a deleted key.
            assert(not b.datasources.UnitSpawnerManager.gone and b.datasources.UnitSpawnerManager.kept.name == 'keep')
        end
    end

    do
        local function segment(owner, uuid, fraction)
            local sources = owner.datasources
            sources.AttackReportManager[1] = {attacked_unit_uuid = uuid, client_minion_attack_id = 1, damage = 50}
            sources.ClientAttackWounds[1] = {attacked_unit_uuid = uuid, client_minion_attack_id = 1,
                health_fraction_lost = fraction, max_health = 100}
        end
        local function verify(recording, ...)
            local attacks, wounds = recording.datasources.AttackReportManager, recording.datasources.ClientAttackWounds
            assert(#attacks == select('#', ...) and #wounds == #attacks and not recording.client_health_diagnostic)
            for i, attack in ipairs(attacks) do
                local wound, uuid = wounds[i], select(i, ...)
                assert(attack.attacked_unit_uuid == uuid and wound.attacked_unit_uuid == uuid
                    and attack.client_minion_attack_id == 1 and wound.client_minion_attack_id == 1
                    and attack.damage == 50 and wound.health_fraction_lost == i / 10 and wound.max_health == 100
                    and table.size(attack) == 3 and table.size(wound) == 4)
            end
        end
        local function reload(env)
            local next_env = system(utilities.safe_clone(env.disk.files))
            next_env:until_settled(function() return next_env.boot.done and not next(next_env.disk.active) end)
            return next_env
        end
        local env = system()
        env:read('power_di')
        local a = env:enter('resume')
        committed_entry(env, 'resume')
        segment(a, 'first-run-unit', 0.1)
        env.pdi.data.client_health_diagnostic = {transient = true}
        env:checkpoint(a)
        local restored = reload(env)
        verify(assert(restored.pdi.data.session_data), 'first-run-unit')
        local b, ready = restored:enter('resume')
        segment(b, 'second-run-unit', 0.2)
        restored:until_settled(function() return ready.done and not next(restored.disk.active) end)
        assert(ready.value)
        restored:park()
        committed_entry(restored, 'resume')
        verify(assert(reload(restored).pdi.data.session_data), 'first-run-unit', 'second-run-unit')
    end

    -- The predecessor may have no index at all, including after both close writes fail.
    for _, failed in ipairs({'base', 'header', 'close_index'}) do
        local env = system()
        env:read('power_di')
        local a = env:enter('resume', 10)
        a.datasources.Events[2] = {amount = 6}
        if failed ~= 'base' then env:write('resume') end
        env:park()
        local b, ready = env:enter('resume', 7)
        assert(ready.value and not env.pdi.data.save_data.sessions.resume)
        capture_is(b, 10, 6, 7)
        if failed == 'base' then env:write('resume', 'base failure') else env:write('power_di', 'header failure') end
        env:write('resume', failed ~= 'close_index' and 'close failure' or nil)
        if failed == 'close_index' then
            env:write('power_di', 'close index failure')
        else
            local fallback = env:write('resume', 'rebase fallback failure')
            capture_is(fallback, 10, 6)
            assert(not env.disk.active.power_di)
            -- A stop still persists the full capture when entry could not write a fallback.
            env:park()
            capture_is(env:write('resume'), 10, 6, 7)
        end
        env:write('power_di')
        assert(table.concat(env.pdi.data.save_data.sessions_index, ',') == 'resume')
    end

    -- The bank reservation and manifest must not be released before their native settlement.
    for _, stage in ipairs({'reservation', 'page', 'manifest'}) do
        local env = system()
        env:read('power_di')
        local a = env:enter('resume', 10)
        committed_entry(env, 'resume')
        local saving = fixture.observe(env.sessions.checkpoint(a))
        env:tick()
        env:tick()
        local filename = 'power_di'
        if stage ~= 'reservation' then
            env:write('power_di')
            env:tick()
            filename = 'pdi_checkpoint_pool_1_journal_1'
            if stage == 'manifest' then
                while env.disk.active[filename] do
                    env:write(filename)
                    env:tick()
                    filename = next(env.disk.active)
                    if filename and filename:find('manifest', 1, true) then break end
                end
            end
        end
        local flight = assert(env.disk.active[filename], stage..': missing pending checkpoint submission')
        env:park()
        local b, ready = env:enter('resume', 7)
        assert(ready.value and not env.disk.active.resume and env.disk.active[filename] == flight)
        assert(env.pdi.data.save_data.sessions.resume.checkpoint_id == a.checkpoint_id)
        capture_is(b, 10, 7)
        env:write(filename)
        assert(saving.done and not saving.value)
        assert(env.disk.active.resume and not env.disk.active.power_di)
        assert(env.pdi.data.save_data.checkpoint_banks['1'] == a.checkpoint_id)
        env:write('resume')
        env:write('power_di')
        env:write('power_di')
        assert(not env.pdi.data.save_data.checkpoint_banks['1'])
    end

    do
        local env = system({power_di = {sessions = {resume = {session_id = 'resume'}}, sessions_index = {'resume'}},
            resume = {info = {session_id = 'resume', start_time = 17}, datasources = {Events = {{amount = 1}}}}})
        local _, ar = env:enter('resume', 10)
        env:read('power_di')
        assert(not ar.done)
        env:park()
        local _, br = env:enter('resume', 6)
        env:park()
        local c, cr = env:enter('resume', 7)
        assert(not br.done and not cr.done)
        env:read('resume', 'first history read failed')
        assert(ar.error and not br.done)
        env:read('resume', 'second history read failed')
        assert(br.error and not cr.done)
        env:read('resume')
        assert(cr.value and c.info.start_time == 17)
        capture_is(c, 1, 10, 6, 7)
        capture_is(env:write('resume'), 1, 10, 6)
        env:write('power_di')
    end

    do
        local env = system()
        env:read('power_di')
        local a = env:enter('resume', 10)
        committed_entry(env, 'resume')
        a.datasources.Events[2] = {amount = 6}
        env:park()
        env:write('resume', 'suspend failed')
        env:enter('unrelated', 1234)
        committed_entry(env, 'unrelated')
        env:park()
        committed_entry(env, 'unrelated')
        local b, ready = env:enter('resume', 7)
        assert(ready.value)
        capture_is(b, 10, 6, 7)
        env:write('resume')
        env:write('power_di')
        env:park()
        local suspended = assert(env.disk.active.resume).data
        env.sessions.finalize_score(nil, b)
        env.sessions.finalize_score(nil, b)
        env:write('resume')
        local suspended_header = env:write('power_di').sessions.resume
        assert(suspended.info.status == 'suspended' and not suspended.info.end_time and not suspended_header.end_time)
        local terminal = assert(env.disk.active.resume).data
        assert(terminal.info.end_time and terminal.info.status == 'ended')
        env.sessions.finalize_score('won', b)
        env.sessions.finalize_score('lost', b)
        env:write('resume')
        env:write('power_di', 'terminal index failed')
        assert(env.disk.active.resume.data.info.end_time == terminal.info.end_time)
        assert(env.disk.active.resume.data.info.outcome == 'won')
        env:write('resume', 'terminal correction failed')
        env.sessions.finalize_score('lost', b)
        fixture.pump()
        assert(env.disk.active.resume.data.info.outcome == 'won', 'duplicate score must retry an undurable terminal')
        env:write('resume', 'terminal retry failed')
        local rejoin, denied = env:enter('resume', 99)
        assert(denied.error and not env.disk.active.resume)
        capture_is(rejoin, 99)
        env:park()
        local deleted = fixture.observe(env.sessions.delete_session('resume'))
        env:until_settled(function() return deleted.done end)
        assert(deleted.value and not env.pdi.data.save_data.sessions.resume)
        local fresh = env:enter('resume', 23)
        committed_entry(env, 'resume')
        capture_is(fresh, 23)
        assert(not env.pdi.data.save_data.sessions.resume.end_time)
    end

    -- If a delete is already in native I/O, a newly opened capture must not
    -- report the parked prefix before the deletion outcome is known.
    for _, committed in ipairs({true, false}) do
        local env = system()
        env:read('power_di')
        env:enter('resume', 10)
        committed_entry(env, 'resume')
        env:park()
        env:write('resume', 'suspended close failed')
        local deletion = fixture.observe(env.sessions.delete_session('resume'))
        assert(env.disk.active.power_di)
        local b, ready = env:enter('resume', 7)
        assert(not ready.done)
        env:write('power_di', not committed and 'delete failed' or nil)
        if committed then
            assert(deletion.value and ready.error and not env.disk.active.resume)
            capture_is(b, 7)
        else
            assert(deletion.error and ready.value)
            capture_is(b, 10, 7)
            committed_entry(env, 'resume')
        end
    end

    do
        local env = system()
        env:read('power_di')
        local local_session, ready = env:enter('local', 12)
        env:park()
        env.sessions.finalize_score(nil, local_session)
        env:tick()
        assert(ready.value and local_session.info.end_time and not next(env.disk.active))
        assert(#env.disk.started == 1 and not next(env.pdi.data.save_data.sessions))
    end
end
