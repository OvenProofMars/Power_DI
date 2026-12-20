local fixture = dofile('tests/audit/fixture.lua')
local mod, Promise = fixture.mod, fixture.Promise
fixture.parse('modules/save_manager.lua', 'modules/checkpoint_manager.lua', 'modules/checkpoint_codec.lua',
    'modules/session_manager.lua', 'Power_DI.lua')
local disk = fixture.install_save_system()
mod.settings.auto_save = true
mod.settings.auto_save_interval = 30
local timing_lines, clock_reads, frame, launch_ms = {}, 0, 0, 0
local function advance_frame(dt)
    frame = frame + 1
    launch_ms = launch_ms + 1000 * (dt or 0.016)
end
Application.query_performance_counter = function()
    clock_reads = clock_reads + 1
    return frame
end
Application.time_since_query = function(stamp)
    clock_reads = clock_reads + 1
    return stamp == frame and 0.25 or -1
end
Application.time_since_launch = function()
    clock_reads = clock_reads + 1
    return launch_ms / 1000
end
Log.info = function(category, format, ...)
    if category == 'Power_DI' then timing_lines[#timing_lines + 1] = string.format(format, ...) end
end
local now, current_id = 0, 'A'
mod.utilities = {get_gameplay_time = function() return now end}
Managers = {
    connection = {session_id = function() return current_id end},
    state = {}, player = {local_player = function() end},
    mechanism = {backend_mission_id = function() end}
}
local utilities = fixture.load('modules/utilities.lua')
local PDI = {promise = Promise, utilities = utilities, data = {}}
utilities.init(PDI)
PDI.datasource_manager = fixture.load('modules/datasource_manager.lua')
PDI.datasource_manager.registered_datasources = {
    Events = {}, PlayerProfiles = {}, UnitSpawnerManager = {}, AttackReportManager = {}, ClientAttackWounds = {},
    PlayerBuffUptime = {},
}
PDI.datasource_manager.checkpoint_modes = {
    Events = 'append', UnitSpawnerManager = 'keyed', AttackReportManager = 'append', ClientAttackWounds = 'append',
    PlayerBuffUptime = 'append',
}
PDI.dataset_manager = fixture.load('modules/dataset_manager.lua')
PDI.report_manager = fixture.load('modules/report_manager.lua')
PDI.session_manager = fixture.load('modules/session_manager.lua')
PDI.session_manager.init(PDI)
PDI.save_manager = fixture.load('modules/save_manager.lua')
local save, sessions = PDI.save_manager, PDI.session_manager
local boot = fixture.observe(save.init(PDI))
local function pump() advance_frame(); save.update(); fixture.pump() end
local function complete(token, data, err) disk:finish(token, data, err); pump() end
-- Accept the PC missing-file error even without an exported NOT_FOUND constant.
SaveSystem.NOT_FOUND = nil
local errors_before_boot = #mod.errors
complete(disk.started[1], nil, 'STINGRAY_SAVEDATA_ERROR_MISSING')
assert(boot.done and boot.value == 'ready' and PDI.bootstrap_complete)
assert(#mod.errors == errors_before_boot)

-- Aliases serialize, capture an immutable submission, and load after both writes.
local value = {n = 1}
local first = fixture.observe(save.save('A-B', value))
value.n = 2
local second = fixture.observe(save.save('a_b', value))
value.n = 3
local read = fixture.observe(save.load('A-B'))
local t1 = disk.active.a_b
assert(t1.data.n == 1)
complete(t1)
local t2 = disk.active.a_b
assert(t1.closed and t2.kind == 'save' and t2.data.n == 2)
complete(t2)
local t3 = disk.active.a_b
assert(t3.kind == 'load')
complete(t3, {n = 2})
assert(first.value == true and second.value == true and read.value.n == 2)

-- Neighboring completed tokens both settle; absent load data rejects.
local false_load = fixture.observe(save.load('false_value'))
complete(disk.active.false_value, false)
assert(false_load.done and false_load.value == false)
local x = fixture.observe(save.save('x', {}))
local y = fixture.observe(save.load('y'))
disk:finish(disk.active.x)
disk:finish(disk.active.y)
pump()
assert(x.done and x.value and y.done and y.error)

-- Native start errors do not poison a lane.
disk.fail_start = function(name) if name == 'bad' then return 'start failure' end end
local failed = fixture.observe(save.save('bad', {}))
disk.fail_start = nil
local succeeding = fixture.observe(save.save('bad', {}))
complete(disk.active.bad)
assert(failed.done and tostring(failed.error):find('start failure') and succeeding.value)
local busy = fixture.observe(save.save('retry', {n = 1}))
local fail_next = fixture.observe(save.save('retry', {n = 2}))
local after_failure = fixture.observe(save.save('retry', {n = 3}))
local fail_once = true
disk.fail_start = function(name)
    if name == 'retry' and fail_once then fail_once = false; return 'queued start failure' end
end
complete(disk.active.retry)
disk.fail_start = nil
assert(fail_next.done and fail_next.error and disk.active.retry.data.n == 3)
complete(disk.active.retry)
assert(busy.done and after_failure.value)

-- Count the actual snapshot, including nested values and keyed records, without serializing it.
save.set_save_timing(true)
local counted_payload = {records = {[2] = 'xy', stable = {active = true}}, sample = 4}
save.save('timing_sample', counted_payload)
counted_payload.records[4] = 'after submission'
save.save('timing_sample', {})
complete(disk.active.timing_sample)
complete(disk.active.timing_sample)
save.set_save_timing(false)
assert(#timing_lines == 2 and timing_lines[1]:find('payload_entries=5 payload_scalar_bytes=44', 1, true))
assert(timing_lines[1]:find('size_scan=0.25', 1, true))
assert(timing_lines[2]:find('queue=16.00 native_start=0.25', 1, true))
table.clear(timing_lines)

-- Publish the payload before its header, and keep historical reads unbound.
local owner = sessions.resume_or_create_session()
fixture.pump()
local payload = disk.active.a
assert(payload and not PDI.data.save_data.sessions.A)
complete(payload)
local index = disk.active.power_di
assert(index and index.data.sessions.A and not PDI.data.save_data.sessions.A)
complete(index)
assert(PDI.data.save_data.sessions.A and PDI.data.save_data.sessions_index[1] == 'A')
save.update_index(function(draft)
    draft.sessions.old = {session_id = 'old'}
    table.insert(draft.sessions_index, 1, 'old')
end)
complete(assert(disk.active.power_di))
local loaded = fixture.observe(sessions.load_session('old'))
complete(disk.active.old, {info = {session_id = 'old'}, datasources = {Events = {{id = 'past'}}}})
assert(loaded.done and loaded.value.info.session_id == 'old' and PDI.data.session_data == owner)

-- Serve the fake disk one update at a time, independently of native write completion.
local prefix = 'pdi_checkpoint_pool_1_'
local codec = fixture.load('modules/checkpoint_codec.lua')
local function writes_until_manifest(expected, err)
    local pages = 0
    for _ = 1, 150 do
        local before = #disk.started
        pump()
        assert(#disk.started - before <= 1, 'checkpoint started multiple native saves in one update')
        local name, token = next(disk.active)
        if token then
            assert(not next(disk.active, name) and token.kind == 'save' and name:find(prefix, 1, true) == 1)
            if name == prefix .. 'manifest_' .. (expected % 2 + 1) then
                assert(token.data.generation == expected)
                complete(token, nil, err)
                return token.data, pages
            end
            local page = assert(token.data.page)
            local bytes = 0
            for _, value in ipairs(page) do bytes = bytes + 16 + (type(value) == 'string' and #value or 8) end
            assert(#page <= codec.MAX_PAGE_TOKENS and bytes <= codec.MAX_PAGE_BYTES)
            pages = pages + 1
            complete(token)
            assert(not next(disk.active), 'completion must not submit another chunk in the same update')
        end
    end
    error('checkpoint did not commit')
end
local function settle_read(result)
    for _ = 1, 150 do
        if result.done then return assert(result.value, result.error) end
        for _, token in pairs(disk.active) do assert(token.kind == 'load'); disk:complete(token) end
        pump()
    end
    error('checkpoint did not load')
end

local sources = owner.datasources
local function uptime_block(observed, count, duration)
    return {kind = 'block', player = 'character', player_name = 'Tess', observed_seconds = observed,
        buffs = {test_buff = {[tostring(count)] = duration}}}
end
sources.PlayerBuffUptime[1] = {kind = 'capture_start'}
sources.PlayerBuffUptime[2] = uptime_block(40, 2, 20)
sources.PlayerBuffUptime[3] = uptime_block(25, 1, 15)
local function assert_uptime_prefix(archive, expected_count)
    local uptime = archive.datasources.PlayerBuffUptime
    assert(#uptime == expected_count and uptime[1].kind == 'capture_start')
    assert(uptime[2].observed_seconds == 40 and uptime[2].buffs.test_buff['2'] == 20
        and not uptime[2].buffs.test_buff[2])
    assert(uptime[3].observed_seconds == 25 and uptime[3].buffs.test_buff['1'] == 15)
    return uptime
end
local record_keyed = PDI.datasource_manager.record_keyed
local large_string = string.rep('chunked ', 20000)
sources.Events[1] = {id = 'before deadline', message = large_string, data = {[7] = true, empty = {}}}
for i = 2, 700 do sources.Events[i] = {id = i, amount = i / 2} end
record_keyed(sources, 'UnitSpawnerManager', 'unit', {type = 'first'})
local recycled_unit = {}
local original_unit_id = utilities.register_unit(recycled_unit)
record_keyed(sources, 'UnitSpawnerManager', original_unit_id, {type = 'before restart'})
sources.PlayerProfiles.player = {name = 'old profile'}
sources.AttackReportManager[1] = {damage = 15, defender_state = 'knocked_down', defender_state_source = 'before_damage'}
owner.datasets.derived = {{id = 'cached'}}
now = 29.9
pump()
assert(not next(disk.active))
now = 31.1
pump()
pump()
local reservation = assert(disk.active.power_di)
assert(reservation.data.checkpoint_banks['1'] == owner.checkpoint_id and not disk.active[prefix .. 'journal_1'])
complete(reservation)
pump()
local first_page = assert(disk.active[prefix .. 'journal_1'])
assert(not disk.files[prefix .. 'manifest_2'], 'must write the chunks before the manifest')
sources.Events[701] = {id = 'after cutoff'}
record_keyed(sources, 'UnitSpawnerManager', 'unit', {type = 'second'})
now = 62
local started = #disk.started
pump()
assert(#disk.started == started and disk.active[first_page.filename] == first_page)
save.set_auto_save(false)
local first_manifest, first_pages = writes_until_manifest(1)
assert(first_pages > 2 and not disk.active.power_di)
local crashed_files = utilities.safe_clone(disk.files)
local first_archive = settle_read(fixture.observe(sessions.load_session('A')))
assert_uptime_prefix(first_archive, 3)
assert(#first_archive.datasources.Events == 700 and first_archive.datasources.Events[1].message == large_string)
assert(first_archive.datasources.Events[1].data[7] and next(first_archive.datasources.Events[1].data.empty) == nil)
assert(first_archive.datasources.UnitSpawnerManager.unit.type == 'first')
assert(first_archive.datasources.PlayerProfiles.player.name == 'old profile' and not next(first_archive.datasets))
local base_file = disk.files.a
disk.files.a = nil
assert(#settle_read(fixture.observe(sessions.load_session('A'))).datasources.Events == 700)
disk.files.a = base_file

-- A failed manifest must not hide the prior generation. Retrying includes newer changes.
sources.PlayerProfiles.player = nil
sources.PlayerProfiles.other = {name = 'new profile'}
save.set_auto_save(true)
now = 63
local next_page_name = prefix .. 'journal_' .. (first_manifest.journal_pages + 1)
pump()
pump()
complete(assert(disk.active[next_page_name]), nil, 'chunk write failed')
assert(mod.errors[#mod.errors]:find('chunk write failed', 1, true) and not disk.active[prefix .. 'manifest_1'])
assert(#settle_read(fixture.observe(sessions.load_session('A'))).datasources.Events == 700)
now = 94
local failed_manifest, failed_pages = writes_until_manifest(2, 'manifest write failed')
assert(failed_pages < first_pages and not disk.files[prefix .. 'manifest_1'])
assert(failed_manifest.journal_pages > first_manifest.journal_pages)
local prior = settle_read(fixture.observe(sessions.load_session('A')))
assert(#prior.datasources.Events == 700 and prior.datasources.UnitSpawnerManager.unit.type == 'first')
assert(prior.datasources.PlayerProfiles.player and not prior.datasources.PlayerProfiles.other)

record_keyed(sources, 'UnitSpawnerManager', 'unit', {type = 'latest'})
sources.Events[702] = {id = 'after failure'}
now = 125
local second_manifest, second_pages = writes_until_manifest(2)
assert(second_pages < first_pages and disk.files[first_page.filename] == first_page.data)
local second_archive = settle_read(fixture.observe(sessions.load_session('A')))
assert(#second_archive.datasources.Events == 702 and second_archive.datasources.Events[702].id == 'after failure')
assert(second_archive.datasources.UnitSpawnerManager.unit.type == 'latest')
assert(not second_archive.datasources.PlayerProfiles.player and second_archive.datasources.PlayerProfiles.other.name == 'new profile')

-- Corrupt only the newest generation, then simulate a restart with the valid files restored.
local snapshot_name = prefix .. 'snapshot1_' .. second_manifest.snapshot_pages
local good_snapshot = assert(disk.files[snapshot_name])
disk.files[snapshot_name] = nil
local fallback = settle_read(fixture.observe(sessions.load_session('A')))
assert(#fallback.datasources.Events == 700 and fallback.datasources.PlayerProfiles.player)
disk.files[snapshot_name] = good_snapshot
PDI.data = {}
sessions = fixture.load('modules/session_manager.lua')
PDI.session_manager = sessions
sessions.init(PDI)
save = fixture.load('modules/save_manager.lua')
PDI.save_manager = save
assert(settle_read(fixture.observe(save.init(PDI))) == 'ready')
owner = sessions.resume_or_create_session()
assert(settle_read(fixture.observe(sessions.await_recovery(owner))))
assert(owner.info.resumed and #owner.datasources.Events == 702 and not disk.active.a)
local resumed_uptime = assert_uptime_prefix(owner, 3)
resumed_uptime[4] = uptime_block(5, 3, 4)
local resumed_unit_id = utilities.register_unit(recycled_unit)
assert(resumed_unit_id ~= original_unit_id and owner.datasources.UnitSpawnerManager[original_unit_id].type == 'before restart')
record_keyed(owner.datasources, 'UnitSpawnerManager', resumed_unit_id, {type = 'after restart'})
owner.datasources.Events[703] = {id = 'after resume'}
record_keyed(owner.datasources, 'UnitSpawnerManager', 'unit', nil)
now = 156
local resumed_manifest = writes_until_manifest(3)
assert(resumed_manifest.journal_pages == second_manifest.journal_pages + 1)
local resumed_archive = settle_read(fixture.observe(sessions.load_session('A')))
local restored_uptime = assert_uptime_prefix(resumed_archive, 4)
local restored_attack = resumed_archive.datasources.AttackReportManager[1]
assert(restored_attack.damage == 15 and restored_attack.defender_state == 'knocked_down'
    and restored_attack.defender_state_source == 'before_damage')
assert(restored_uptime[4].observed_seconds == 5 and restored_uptime[4].buffs.test_buff['3'] == 4)
assert(#resumed_archive.datasources.Events == 703 and resumed_archive.datasources.Events[703].id == 'after resume')
assert(not resumed_archive.datasources.UnitSpawnerManager.unit)

-- Exit cancels a staged checkpoint without overwriting the final full archive.
owner.datasources.Events[704] = {id = 'final event'}
now = 187
pump()
pump()
local unfinished_page = assert(disk.active[prefix .. 'journal_' .. (resumed_manifest.journal_pages + 1)])
sessions.finish_recording('ended')
fixture.pump()
assert(not disk.active.a, 'the stopped checkpoint must drain before the snapshot')
complete(unfinished_page)
local final = assert(disk.active.a)
assert(final.data.info.end_time and #final.data.datasources.Events == 704)
assert(PDI.data.save_data.checkpoint_banks['1'] == owner.checkpoint_id)
complete(final, nil, 'final archive write failed')
assert(not disk.active.power_di and PDI.data.save_data.checkpoint_banks['1'] == owner.checkpoint_id)
assert(#settle_read(fixture.observe(sessions.load_session('A'))).datasources.Events == 703)
sessions.finalize_score('won', owner)
fixture.pump()
final = assert(disk.active.a)
complete(final)
local release = assert(disk.active.power_di)
assert(not release.data.checkpoint_banks['1'] and PDI.data.save_data.checkpoint_banks['1'] == owner.checkpoint_id)
complete(release, nil, 'final index write failed')
assert(PDI.data.save_data.checkpoint_banks['1'] == owner.checkpoint_id)
assert(disk.files[prefix .. 'manifest_1'].generation == 2, 'exit must not commit the staged generation')
local finished_archive = settle_read(fixture.observe(sessions.load_session('A')))
assert(#finished_archive.datasources.Events == 704 and finished_archive.info.end_time)
-- Reading the successfully saved final archive can recover an interrupted release.
complete(assert(disk.active.power_di))
assert(not PDI.data.save_data.checkpoint_banks['1'])

current_id = 'pool_reuse'
local reused = sessions.resume_or_create_session()
fixture.pump()
complete(assert(disk.active.pool_reuse))
complete(assert(disk.active.power_di))
reused.datasources.Events[1] = {id = 'reused bank'}
now = 218
pump()
pump()
complete(assert(disk.active.power_di))
local reused_manifest = writes_until_manifest(1)
assert(reused_manifest.bank == '1' and reused_manifest.checkpoint_id == reused.checkpoint_id)
assert(disk.files[first_page.filename].checkpoint_id == reused.checkpoint_id)
local reused_archive = settle_read(fixture.observe(sessions.load_session('pool_reuse')))
assert(#reused_archive.datasources.Events == 1 and reused_archive.datasources.Events[1].id == 'reused bank')
local old_archive = settle_read(fixture.observe(sessions.load_session('A')))
assert(#old_archive.datasources.Events == 704 and old_archive.info.outcome == 'won')
local refused = fixture.observe(sessions.delete_session('pool_reuse'))
fixture.pump()
assert(refused.error and PDI.data.save_data.sessions.pool_reuse)
sessions.suspend_recording()
fixture.pump()
complete(assert(disk.active.pool_reuse), nil, 'suspended payload failed')
local discard = fixture.observe(sessions.delete_session('pool_reuse'))
complete(assert(disk.active.power_di))
assert(discard.value and not PDI.data.save_data.checkpoint_banks['1'])

-- A legacy unfinished archive still reads its old files and migrates on its next checkpoint.
local legacy_id = 'legacy-checkpoint'
local legacy_prefix = 'pdi_checkpoint_legacy_checkpoint_'
local legacy_info = {session_id = 'legacy_run'}
disk.files.legacy_run = {info = legacy_info, datasources = {}, checkpoint_id = legacy_id}
disk.files[legacy_prefix .. 'manifest_2'] = {version = 1, checkpoint_id = legacy_id,
    generation = 1, info = legacy_info, journal_pages = 1, snapshot_pages = 0}
disk.files[legacy_prefix .. 'journal_1'] = {checkpoint_id = legacy_id, index = 1,
    generation = 1, page = disk.files[first_page.filename].page}
local legacy_header = fixture.observe(save.update_index(function(draft)
    draft.sessions.legacy_run = {session_id = 'legacy_run', checkpoint_id = legacy_id}
    draft.sessions_index[#draft.sessions_index + 1] = 'legacy_run'
end))
complete(assert(disk.active.power_di))
assert(legacy_header.value)
current_id = 'legacy_run'
local legacy_run = sessions.resume_or_create_session()
fixture.pump()
local legacy_archive = settle_read(fixture.observe(sessions.load_session('legacy_run')))
assert(legacy_archive.datasources.Events[1].id == 'reused bank' and legacy_run.info.resumed)
legacy_run.datasources.Events[2] = {id = 'after legacy resume'}
now = 249
pump()
pump()
complete(assert(disk.active.power_di))
local adopted = writes_until_manifest(1)
assert(adopted.version == 2 and adopted.bank == '1' and adopted.checkpoint_id == legacy_id)
local adopted_archive = settle_read(fixture.observe(sessions.load_session('legacy_run')))
assert(#adopted_archive.datasources.Events == 2 and disk.files[legacy_prefix .. 'manifest_2'].version == 1)
sessions.finish_recording('ended')
fixture.pump()
complete(assert(disk.active.legacy_run))
complete(assert(disk.active.power_di))
assert(not next(PDI.data.save_data.checkpoint_banks))

-- Exhaustion prevents new writes; it does not evict an unfinished mission.
save.update_index(function(draft)
    local occupied = {}
    for i = 1, 8 do occupied[tostring(i)] = 'protected-' .. i end
    draft.checkpoint_banks = occupied
end)
complete(assert(disk.active.power_di))
current_id = 'pool_full'
sessions.resume_or_create_session()
fixture.pump()
complete(assert(disk.active.pool_full))
complete(assert(disk.active.power_di))
now = 280
local before_exhaustion = #disk.started
pump()
pump()
pump()
assert(#disk.started == before_exhaustion and mod.errors[#mod.errors]:find('checkpoint banks are occupied', 1, true))
assert(PDI.data.save_data.checkpoint_banks['1'] == 'protected-1')

-- A rejected deletion leaves visible history intact.
local deletion = fixture.observe(sessions.delete_session('A'))
local delete_token = disk.active.power_di
assert(PDI.data.save_data.sessions.A)
complete(delete_token, nil, 'index error')
assert(deletion.done and deletion.error and PDI.data.save_data.sessions.A)

-- Corrupt index is read-only and never triggers writes, including lookup saves.
local function reject_index(data)
    local native = fixture.install_save_system()
    local other = {promise = Promise, utilities = utilities, data = {}, session_manager = sessions}
    local other_save = fixture.load('modules/save_manager.lua')
    local boot = fixture.observe(other_save.init(other))
    native:finish(native.started[1], data)
    other_save.update(); fixture.pump()
    assert(boot.done and boot.value == 'read_only' and other.bootstrap_complete)
    local denied = fixture.observe(other_save.save('game_lookup_tables', {}))
    fixture.pump()
    assert(denied.done and denied.error and #native.started == 1)
end
reject_index({sessions = 'bad', sessions_index = {}})
local legacy_headers = {good = {session_id = 'good'}, wrong = {session_id = 'different'}}
reject_index({sessions = legacy_headers, sessions_index = {'good', 'good', 'missing'}})
reject_index({sessions = legacy_headers, sessions_index = {'good', 'good', 'wrong'}})
reject_index({sessions = legacy_headers, sessions_index = {'good', [3] = 'good'}})
reject_index({sessions = {}, sessions_index = {}, checkpoint_banks = {['1'] = 'same', ['2'] = 'same'}})
reject_index({sessions = {}, sessions_index = {}, checkpoint_banks = {['9'] = 'out of range'}})

-- A write queued during bootstrap stays ahead of a later read of its filename.
local pending_disk = fixture.install_save_system()
local pending = {promise = Promise, utilities = utilities, data = {}, session_manager = sessions}
local pending_save = fixture.load('modules/save_manager.lua')
pending_save.init(pending)
local submitted = {n = 1}
local boot_write = fixture.observe(pending_save.save('Alias-File', submitted))
local boot_read = fixture.observe(pending_save.load('alias_file'))
submitted.n = 2
assert(not pending_disk.active.alias_file)
pending_disk:finish(pending_disk.active.power_di, nil, 'NOT_FOUND')
pending_save.update(); fixture.pump()
assert(pending_disk.active.alias_file.kind == 'save' and pending_disk.active.alias_file.data.n == 1)
pending_disk:finish(pending_disk.active.alias_file)
pending_save.update(); fixture.pump()
pending_disk:finish(pending_disk.active.alias_file, {n = 1})
pending_save.update(); fixture.pump()
assert(boot_write.value and boot_read.value.n == 1)

local failed_disk = fixture.install_save_system()
local failed_boot = {promise = Promise, utilities = utilities, data = {}, session_manager = sessions}
local failed_save = fixture.load('modules/save_manager.lua')
failed_save.init(failed_boot)
local waiting = fixture.observe(failed_save.save('game_lookup_tables', {}))
failed_disk:finish(failed_disk.active.power_di, nil, 'STINGRAY_SAVEDATA_ERROR_MISSING: native unknown')
failed_save.update(); fixture.pump()
assert(failed_boot.storage_state == 'read_only' and waiting.error and #failed_disk.started == 1)

-- A run that starts during index loading rebases the matching unfinished archive.
local early_disk = fixture.install_save_system()
local early = {promise = Promise, utilities = utilities, data = {},
    datasource_manager = PDI.datasource_manager, dataset_manager = PDI.dataset_manager,
    report_manager = PDI.report_manager}
early.session_manager = fixture.load('modules/session_manager.lua')
early.session_manager.init(early)
early.save_manager = fixture.load('modules/save_manager.lua')
early.save_manager.init(early)
current_id, now = 'resume', 0
local live = early.session_manager.resume_or_create_session()
live.datasources.Events[1] = {id = 'new'}
live.datasets.derived = {{id = 'stale'}}
early_disk:finish(early_disk.started[1], {sessions = {resume = {session_id = 'resume'}}, sessions_index = {'resume', 'resume'}})
early.save_manager.update(); fixture.pump()
assert(early_disk.active.resume and early_disk.active.resume.kind == 'load')
local migration = assert(early_disk.active.power_di)
assert(migration.kind == 'save' and table.concat(migration.data.sessions_index, ',') == 'resume')
early_disk:finish(migration, nil, 'migration write failed')
early.save_manager.update(); fixture.pump()
assert(mod.errors[#mod.errors]:find('migration write failed', 1, true))
early_disk:finish(early_disk.active.resume, {info = {session_id = 'resume'}, datasources = {Events = {{id = 'old'}}}})
early.save_manager.update(); fixture.pump()
assert(not early_disk.active.resume and not live.datasets.derived)
assert(live.datasources.Events[1].id == 'old' and live.datasources.Events[2].id == 'new')
assert(live.info.resumed and early.data.session_data == live)
local next_index = assert(early_disk.active.power_di)
assert(table.concat(next_index.data.sessions_index, ',') == 'resume')
early_disk:finish(next_index)
early.save_manager.update(); fixture.pump()

-- Distinct run payloads may finish in reverse; index order follows run entry.
local ordered_disk = fixture.install_save_system()
local ordered = {promise = Promise, utilities = utilities, data = {},
    datasource_manager = PDI.datasource_manager, dataset_manager = PDI.dataset_manager,
    report_manager = PDI.report_manager}
ordered.session_manager = fixture.load('modules/session_manager.lua')
ordered.session_manager.init(ordered)
ordered.save_manager = fixture.load('modules/save_manager.lua')
ordered.save_manager.init(ordered)
local late_mission = Promise:new()
Managers.mechanism.backend_mission_id = function() return current_id == 'first' and 'first' or nil end
Managers.data_service = {mission_board = {fetch_mission = function() return late_mission end}}
current_id = 'first'
ordered.session_manager.resume_or_create_session()
current_id = 'second'
ordered.session_manager.resume_or_create_session()
ordered_disk:finish(ordered_disk.started[1], nil, SaveSystem.NOT_FOUND)
ordered.save_manager.update(); fixture.pump()
assert(ordered_disk.active.first and ordered_disk.active.second)
ordered_disk:finish(ordered_disk.active.second)
ordered.save_manager.update(); fixture.pump()
ordered_disk:finish(ordered_disk.active.power_di)
ordered.save_manager.update(); fixture.pump()
ordered_disk:finish(ordered_disk.active.first)
ordered.save_manager.update(); fixture.pump()
ordered_disk:finish(ordered_disk.active.power_di)
ordered.save_manager.update(); fixture.pump()
assert(ordered.data.save_data.sessions_index[1] == 'first')
assert(ordered.data.save_data.sessions_index[2] == 'second')

-- User edits made during an index mutation survive promotion and the next save.
ordered.data.save_data.report_templates = {r = {name = 'before'}}
local history = fixture.observe(ordered.save_manager.update_index(function(draft)
    draft.sessions.first.note = 'updated'
end))
ordered.data.save_data.report_templates.r.name = 'after'
local reports = fixture.observe(ordered.save_manager.save_user_data())
ordered_disk:finish(ordered_disk.active.power_di)
ordered.save_manager.update(); fixture.pump()
assert(history.done and ordered.data.save_data.report_templates.r.name == 'after')
assert(ordered_disk.active.power_di.data.report_templates.r.name == 'after')
ordered_disk:finish(ordered_disk.active.power_di)
ordered.save_manager.update(); fixture.pump()
assert(reports.done and reports.value)

local historical = fixture.observe(ordered.session_manager.load_session('first'))
ordered_disk:finish(ordered_disk.active.first, {
    info = {session_id = 'first', end_time = 1}, datasources = {},
    checkpoint_id = ordered.data.save_data.sessions.first.checkpoint_id,
})
ordered.save_manager.update(); fixture.pump()
local delete_first = fixture.observe(ordered.session_manager.delete_session('first'))
ordered_disk:finish(ordered_disk.active.power_di)
ordered.save_manager.update(); fixture.pump()
late_mission:resolve({mission = {category = 'auric'}})
assert(delete_first.value and not ordered.session_manager.queue_report_cache_save(historical.value, 'r', function() return true end))
assert(not ordered_disk.active.first and not ordered_disk.active.power_di)
assert(not ordered.data.save_data.sessions.first and not ordered.data.save_data.sessions.second.mission_data)
Managers.mechanism.backend_mission_id = function() end

-- A finalized or mismatched archive is never merged or overwritten.
local function unusable_archive(info)
    local native = fixture.install_save_system()
    local pdi = {promise = Promise, utilities = utilities, data = {},
        datasource_manager = PDI.datasource_manager, dataset_manager = PDI.dataset_manager,
        report_manager = PDI.report_manager}
    pdi.session_manager = fixture.load('modules/session_manager.lua')
    pdi.session_manager.init(pdi)
    pdi.save_manager = fixture.load('modules/save_manager.lua')
    pdi.save_manager.init(pdi)
    current_id = 'protected'
    local session = pdi.session_manager.resume_or_create_session()
    session.datasources.Events[1] = {id = 'live'}
    native:finish(native.started[1], {sessions = {protected = {session_id = 'protected'}}, sessions_index = {'protected'}})
    pdi.save_manager.update(); fixture.pump()
    native:finish(native.active.protected, {info = info, datasources = {Events = {{id = 'archive'}}}})
    pdi.save_manager.update(); fixture.pump()
    assert(not native.active.protected and session.datasources.Events[1].id == 'live')
    assert(not session.info.resumed)
end
unusable_archive({session_id = 'protected', end_time = 1})
unusable_archive({session_id = 'different'})

-- Drive DMF lifecycle entrypoints with real managers and the headless game view boundary.
local engine = dofile('tests/audit/ui_engine.lua').init(fixture)
local app_disk = fixture.install_save_system()
mod.settings.open_ui_on_end_screen = false
local function noop() end
CLASS = setmetatable({}, {__index = function(t, name)
    local receiver = setmetatable({}, {__index = function() return noop end})
    t[name] = receiver
    return receiver
end})
function CLASS.GameModeManager:_set_end_conditions_met(outcome) self.outcome = outcome end
function CLASS.GameModeManager:rpc_game_mode_end_conditions_met(_, outcome_id)
    self:_set_end_conditions_met(NetworkLookup.game_mode_outcomes[outcome_id])
end
NetworkLookup = {game_mode_outcomes = {'won', 'lost'}, material_type_lookup = {'plasteel'}, material_size_lookup = {'small'}}
package.loaded['scripts/utilities/attack/block'] = {player_blocked_attack = noop}
package.loaded['scripts/utilities/items'] = {}
package.loaded['scripts/settings/buff/buff_templates'] = {}
package.loaded['scripts/settings/ability/archetype_talents/archetype_talents'] = {}
package.loaded['scripts/settings/equipment/weapon_traits/weapon_trait_templates'] = {}
package.loaded['scripts/settings/breed/breeds'] = {}
fixture.install_enums()
fixture.install_damage_category_registries()
local mission_promises = {}
local outcome
Managers.mechanism = {
    backend_mission_id = function() return current_id end,
    end_result = function() return outcome end,
}
Managers.data_service = {mission_board = {fetch_mission = function(_, id)
    local promise = Promise:new()
    mission_promises[id] = promise
    return promise
end}}
Managers.backend = {interfaces = {master_data = {items_cache = function()
    return {get_cached = function() return nil end}
end}}}
Managers.time = {has_timer = function() return true end, time = function() return now end}
Managers.player.player = function() return nil end
local humans = {}
Managers.player.human_players = function() return humans end
local game_mode = {game_mode_name = function() return 'coop' end}
local function app_pump(dt) advance_frame(dt); mod.update(dt or 0); fixture.pump() end
local function app_complete(name, data, err)
    local token = assert(app_disk.active[name], name)
    app_disk:finish(token, data, err)
    app_pump()
    return token
end
local function indexed(id)
    return {session_id = id, start_time = 1}
end
local clock_reads_before_app = clock_reads
fixture.load('Power_DI.lua')
app_complete('power_di', {sessions = {oldA = indexed('oldA'), oldB = indexed('oldB'), ['local'] = indexed('local')},
    sessions_index = {'oldB', 'oldA', 'oldB', 'oldA', 'oldB'}, report_templates = {custom = {name = 'Custom'}}})
local upgraded = app_complete('power_di')
assert(upgraded.kind == 'save' and table.concat(upgraded.data.sessions_index, ',') == 'oldA,oldB')
assert(upgraded.data.sessions.oldA.start_time == 1 and upgraded.data.sessions.oldB.start_time == 1)
assert(upgraded.data.sessions['local'].session_id == 'local')
assert(upgraded.data.report_templates.custom.name == 'Custom')
app_complete('oldb', nil, 'STINGRAY_SAVEDATA_ERROR_MISSING')
assert(mod.get_loaded_session_id() == 'local')
assert(not app_disk.active.power_di, 'unreadable latest archive must not rewrite history')

local function enter(id)
    current_id = id
    Managers.state.game_mode = game_mode
    mod.on_game_state_changed('enter', 'GameplayStateRun')
    app_pump()
end
local function exit()
    Managers.state.game_mode = nil
    mod.on_game_state_changed('exit', 'GameplayStateRun')
    app_pump()
end
enter('C')
app_complete('c', nil, 'payload write failed')
local c_prefix = 'pdi_checkpoint_pool_1_'
assert(not app_disk.active.power_di, 'failed mission payload cannot publish a header')
assert(clock_reads == clock_reads_before_app and #timing_lines == 0, 'disabled timing must not read the clock or write logs')

-- If the entry archive failed, a small base and an indexed header must precede any lease.
now = now + 31
app_pump()
app_pump()
local checkpoint_base = app_complete('c')
local base_sources = checkpoint_base.data.datasources
assert(table.size(base_sources) == 1 and #base_sources.PlayerBuffUptime == 1
    and base_sources.PlayerBuffUptime[1].kind == 'capture_start')
local failed_header = app_complete('power_di', nil, 'first header write failed')
assert(failed_header.data.sessions.C and not next(failed_header.data.checkpoint_banks or {}))
assert(not app_disk.files.power_di.sessions.C)
now = now + 31
app_pump()
local indexed_checkpoint = app_complete('power_di')
assert(indexed_checkpoint.data.sessions.C.checkpoint_id == checkpoint_base.data.checkpoint_id)
assert(not next(indexed_checkpoint.data.checkpoint_banks or {}))
app_pump()
app_complete('power_di', nil, 'reservation write failed')
local after_failed_reservation = #app_disk.started
app_pump()
assert(#app_disk.started == after_failed_reservation, 'failed reservation must not start a checkpoint write')
assert(mod.errors[#mod.errors]:find('reservation write failed', 1, true), mod.errors[#mod.errors])
now = now + 31
app_pump()
app_pump()
local reserved = app_complete('power_di')
assert(reserved.data.checkpoint_banks['1'] == reserved.data.sessions.C.checkpoint_id)
local before_first_manifest = utilities.safe_clone(app_disk.files)
mod.settings.save_timing = true
mod.on_setting_changed('save_timing')
app_pump()
app_complete(c_prefix .. 'journal_1')
app_pump()
app_pump(0.048)
app_complete(c_prefix .. 'manifest_2')
local manifest_timing = timing_lines[2]
assert(#timing_lines == 2 and timing_lines[1]:find('[checkpoint_chunk] ok', 1, true)
    and manifest_timing:find('[checkpoint_manifest] ok', 1, true))
assert(manifest_timing:find('prepare=0.25 clone=0.00', 1, true)
    and manifest_timing:find('native_start=0.25', 1, true))
assert(manifest_timing:find('poll_peak=0.25', 1, true) and manifest_timing:find('native_close=0.25', 1, true))
assert(manifest_timing:find('token_wait=64.00', 1, true) and manifest_timing:find('update_dt_peak=48.00', 1, true))
mod.settings.save_timing = false
mod.on_setting_changed('save_timing')
local reads_when_disabled = clock_reads
assert(table.concat(app_disk.files.power_di.sessions_index, ',') == 'oldA,oldB,C')
assert(not app_disk.active.power_di)
exit()
app_complete('c')
app_complete('power_di')
assert(clock_reads == reads_when_disabled and #timing_lines == 2)

Managers.state.difficulty = {
    get_initial_challenge = function() return 5 end,
    get_initial_resistance = function() return 5 end,
}
local live_unit = {}
local profile = {character_id = 'measured', name = 'Measured'}
local player = {player_unit = live_unit, profile = function() return profile end}
local full_extension = {__class_name = 'PlayerUnitBuffExtension', buffs = function() return {} end}
Unit = {alive = function(unit) return unit == live_unit end}
ScriptUnit = {has_extension = function(unit, system)
    if unit == live_unit and system == 'buff_system' then return full_extension end
end}
local function sample_interval()
    now = now + 0.25
    app_pump()
end
local function assert_finished_uptime(token)
    local uptime = token.data.datasources.PlayerBuffUptime
    assert(#uptime == 2 and uptime[1].kind == 'capture_start')
    assert(uptime[2].player == 'measured' and uptime[2].observed_seconds == 0.25
        and not next(uptime[2].buffs))
end
humans.measured = player
enter('A')
app_complete('a')
local first_index = app_complete('power_di')
assert(table.concat(first_index.data.sessions_index, ',') == 'oldA,oldB,C,A')
assert(first_index.data.report_templates.custom.name == 'Custom')
assert(first_index.data.sessions.A.difficulty == 5 and first_index.data.sessions.A.resistance == 5)
sample_interval()
CLASS.GameModeManager:_set_end_conditions_met('won')
sample_interval()
exit()
local final_a = app_complete('a')
app_complete('power_di')
assert(final_a.data.info.status == 'won' and final_a.data.info.outcome == 'won' and final_a.data.info.end_time)
assert_finished_uptime(final_a)
humans.measured = nil
local before_score = #app_disk.started
outcome = 'lost'
mod.on_game_state_changed('enter', 'StateGameScore')
mod.on_game_state_changed('enter', 'StateGameScore')
app_pump()
assert(engine.opens == 0 and #app_disk.started == before_score)

enter('B')
app_complete('b')
app_complete('power_di')
mission_promises.A:resolve({mission = {category = 'auric'}})
app_pump()
local metadata = app_complete('power_di')
assert(metadata.data.sessions.A.mission_data.category == 'auric' and not metadata.data.sessions.B.mission_data)
CLASS.GameModeManager:rpc_game_mode_end_conditions_met('server', 2)
mod.settings.open_ui_on_end_screen = true
mod.on_setting_changed('open_ui_on_end_screen')
mod.on_game_state_changed('enter', 'StateGameScore')
app_pump()
local final_b = app_complete('b')
app_complete('power_di')
assert(final_b.data.info.outcome == 'lost' and final_b.data.info.end_time and engine.opens == 1)
engine.instance = {}
mod.on_game_state_changed('enter', 'StateGameScore')
mod.on_game_state_changed('exit', 'GameplayStateRun')
app_pump()
assert(engine.opens == 1 and engine.closes == 0 and not app_disk.active.b)

-- A checkpoint waiting for the initial index write must not run after the final archive has been queued.
humans.measured = player
enter('D')
app_complete('d')
sample_interval()
now = now + 31
app_pump()
assert(not app_disk.active.d)
exit()
assert(not app_disk.active.d, 'close waits for the entry index transaction')
app_complete('power_di')
local final_d = app_complete('d')
assert(final_d.data.info.status == 'suspended' and not final_d.data.info.end_time)
assert_finished_uptime(final_d)
humans.measured = nil
local final_index_d = app_complete('power_di')
assert(final_index_d.data.sessions.D.status == 'suspended' and not final_index_d.data.sessions.D.end_time)
for _, token in ipairs(app_disk.started) do assert(not token.filename:find('^auto_save_')) end

-- Restart after a committed checkpoint. A different mission may consolidate it, but only outside the run.
app_disk = fixture.install_save_system()
app_disk.files = utilities.safe_clone(crashed_files)
mod.settings.open_ui_on_end_screen = false
fixture.load('Power_DI.lua')
local function until_archive_io(ready)
    for _ = 1, 150 do
        if ready() then return end
        for name, token in pairs(app_disk.active) do
            assert(token.kind == 'load' or name:find('^game_lookup_tables'), name)
            app_disk:complete(token)
        end
        app_pump()
    end
    error(('archival I/O stalled: loaded=%s active=%s last_error=%s'):format(
        tostring(mod.get_loaded_session_id()), tostring(next(app_disk.active)), tostring(mod.errors[#mod.errors])))
end
until_archive_io(function() return mod.get_loaded_session_id() == 'A' and not next(app_disk.active) end)
local abandoned_owner = assert(app_disk.files.power_di.checkpoint_banks['1'])
local function init_mission(id)
    current_id = id
    Managers.state.game_mode = game_mode
    mod.on_game_state_changed('enter', 'GameplayStateInit')
    app_pump()
end
local function leave_init() mod.on_game_state_changed('exit', 'GameplayStateInit') end
local untouched = #app_disk.started
init_mission('A')
app_pump()
assert(#app_disk.started == untouched, 'rejoining the same mission must not consolidate it')
leave_init()
init_mission('different')
until_archive_io(function() return app_disk.active[prefix .. 'journal_1'] end)
local page_loading = app_disk.active[prefix .. 'journal_1']
leave_init()
enter('different')
local at_run = #app_disk.started
app_disk:complete(page_loading)
app_pump()
assert(#app_disk.started == at_run, 'an abandoned read must stop at the gameplay boundary')
assert(app_disk.files.power_di.checkpoint_banks['1'] == abandoned_owner)
app_complete('different')
app_complete('power_di')
exit()
app_complete('different')
app_complete('power_di')
outcome = nil
mod.on_game_state_changed('enter', 'StateGameScore')
app_pump()
local nil_score = app_complete('different')
assert(nil_score.data.info.end_time and nil_score.data.info.status == 'ended' and not nil_score.data.info.outcome)
app_complete('power_di')
local function compact_queued()
    return app_disk.active.a and app_disk.active.a.kind == 'save'
end
until_archive_io(compact_queued)
assert(#app_disk.active.a.data.datasources.Events == 700 and not app_disk.active.a.data.info.end_time)
app_complete('a', nil, 'archive write failed')
assert(app_disk.files.power_di.checkpoint_banks['1'] == abandoned_owner and not app_disk.active.power_di)

mod.on_game_state_changed('exit', 'StateGameScore')
app_pump()
mod.settings.save_timing = true
mod.on_setting_changed('save_timing')
mod.on_game_state_changed('enter', 'StateMainMenu')
app_pump()
until_archive_io(compact_queued)
mod.on_game_state_changed('exit', 'StateMainMenu')
enter('following')
app_complete('a') -- background native completion during gameplay
assert(timing_lines[#timing_lines]:find('[checkpoint_archive] ok', 1, true))
assert(timing_lines[#timing_lines]:find('size_scan=n/a', 1, true))
assert(not app_disk.active.power_di and app_disk.files.power_di.checkpoint_banks['1'] == abandoned_owner)
app_complete('following')
app_complete('power_di')
exit()
app_complete('following')
app_complete('power_di')
mod.on_game_state_changed('enter', 'StateGameScore')
app_pump()
app_complete('following')
app_complete('power_di')
until_archive_io(function() return app_disk.active.power_di end)
local releasing = assert(app_disk.active.power_di)
assert(not releasing.data.checkpoint_banks['1'] and not releasing.data.sessions.A.checkpoint_id)
app_complete('power_di', nil, 'release write failed')
assert(app_disk.files.power_di.checkpoint_banks['1'] == abandoned_owner)
mod.on_game_state_changed('exit', 'StateGameScore')
app_pump()
mod.on_game_state_changed('enter', 'StateMainMenu')
app_pump()
until_archive_io(function() return app_disk.active.power_di end)
app_complete('power_di')
assert(not app_disk.files.power_di.checkpoint_banks['1'])
assert(not app_disk.files.a.info.outcome and not app_disk.files.a.info.end_time)

mod.on_game_state_changed('exit', 'StateMainMenu')
enter('A')
local resume_reads = #app_disk.started
app_disk:complete(assert(app_disk.active.a))
app_pump()
assert(#app_disk.started == resume_reads + 1 and not app_disk.active.a and app_disk.active.power_di)
app_complete('power_di')
assert(#app_disk.files.a.datasources.Events == 700, 'entry must keep the suspended fallback')

-- A restart after leasing but before the first manifest must reuse the indexed lease.
app_disk = fixture.install_save_system()
app_disk.files = before_first_manifest
Managers.state.game_mode = nil
fixture.load('Power_DI.lua')
until_archive_io(function() return mod.get_loaded_session_id() == 'C' and not next(app_disk.active) end)
local original_lease = assert(app_disk.files.power_di.checkpoint_banks['1'])
enter('C')
until_archive_io(function() return not next(app_disk.active) end)
assert(app_disk.files.power_di.sessions.C.checkpoint_id == original_lease)
now = now + 31
app_pump()
app_pump()
app_complete(c_prefix .. 'journal_1')
app_pump()
local first_c = app_complete(c_prefix .. 'manifest_2')
assert(first_c.data.checkpoint_id == original_lease and not app_disk.active.power_di)

-- Upgrade old saves: reindex a committed orphan and release a staging-only one.
app_disk = fixture.install_save_system()
app_disk.files = utilities.safe_clone(crashed_files)
local old_pool = app_disk.files.power_di
old_pool.sessions.A = nil
old_pool.sessions_index = {}
app_disk.files.a = nil
old_pool.checkpoint_banks['2'] = 'staging-only'
old_pool.checkpoint_banks['3'] = 'unreadable'
app_disk.files.pdi_checkpoint_pool_2_manifest_2 = app_disk.files[prefix .. 'manifest_2']
Managers.state.game_mode = nil
fixture.load('Power_DI.lua')
app_disk:complete(assert(app_disk.active.power_di))
app_pump()
app_complete('pdi_checkpoint_pool_3_manifest_1', nil, 'manifest read failed')
until_archive_io(function() return app_disk.active.power_di and app_disk.active.power_di.kind == 'save' end)
local repaired = app_complete('power_di')
assert(repaired.data.sessions_index[1] == 'A' and repaired.data.sessions.A.checkpoint_id == abandoned_owner)
assert(repaired.data.checkpoint_banks['1'] == abandoned_owner and not repaired.data.checkpoint_banks['2'])
assert(repaired.data.checkpoint_banks['3'] == 'unreadable')
until_archive_io(function() return mod.get_loaded_session_id() == 'A' and not next(app_disk.active) end)

-- A dedicated authority can record and save without a UI service.
DEDICATED_SERVER = true
Managers.ui = nil
Managers.state.game_mode = nil
Managers.state.game_session = {is_server = function() return true end, is_host = function() return true end}
app_disk = fixture.install_save_system()
mod.settings.open_ui_on_end_screen = true
fixture.load('Power_DI.lua')
app_complete('power_di', nil, SaveSystem.NOT_FOUND)
humans.measured = player
enter('dedicated')
app_complete('dedicated')
app_complete('power_di')
sample_interval()
local extension = {_is_server = true, interaction_type = function() return 'rescue' end}
CLASS.InteracteeExtension.stopped(extension, 'success', nil)
outcome = 'won'
mod.on_game_state_changed('enter', 'StateGameScore')
app_pump()
CLASS.InteracteeExtension.stopped(extension, 'success', nil)
local archive = app_complete('dedicated')
local interactions = archive.data.datasources.InteracteeSystem
assert(#interactions == 1 and interactions[1].interaction_type == 'rescue'
    and interactions[1].result == 'success' and interactions[1].capture_scope == 'authority')
assert(archive.data.info.outcome == 'won')
assert_finished_uptime(archive)
humans.measured = nil
app_complete('power_di')
mod.open_pdi_view()
mod.toggle_force_report_generation()

dofile('tests/audit/rejoin.lua')(fixture, utilities, PDI)
