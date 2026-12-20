local mod = get_mod("Power_DI")
local time_since_launch = Application.time_since_launch
local PDI
local session_manager = {}
local recording, recent
local view_tokens, deletion_tokens, storage_tails, stopped = {}, {}, {}, {}
local deletions = {}
local runs = setmetatable({}, {__mode = "k"})
local archive_tokens = setmetatable({}, {__mode = "k"})
local report_cache_batches = {}
local REPORT_CACHE_IDLE_SECONDS, REPORT_CACHE_BATCH_LIMIT = 3, 3
local run_order, next_order = {}, 0
local initial_history
local archive_job, archive_window, archive_attempts

local function session_id()
    return Managers.connection:session_id() or "local"
end

local function enqueue(id, action)
    local previous = storage_tails[id]
    local operation = previous and previous:next(action, action) or PDI.promise:new()
    storage_tails[id] = operation
    local function retire()
        if storage_tails[id] == operation then storage_tails[id] = nil end
    end
    operation:next(retire, retire)
    if not previous then
        local ok, result = pcall(action)
        if not ok then
            operation:reject(result)
        elseif type(result) == "table" and result.is_promise then
            result:next(function(value) operation:resolve(value) end, function(err) operation:reject(err) end)
        else
            operation:resolve(result)
        end
    end
    return operation
end

local function log_failure(action, id, err)
    local message = type(err) == "table" and err.message or err
    mod:error("Power DI could not %s session %s: %s", action, id, tostring(message))
end

local function header_for(id)
    return PDI.data.save_data.sessions[id]
end

local function live_id(id)
    return recording and recording.info.session_id == id
end

local function view_token(id) return view_tokens[id] or 0 end
local function next_view(id) view_tokens[id] = view_token(id) + 1 end
local function deletion_token(id) return deletion_tokens[id] or 0 end
local function not_deleted(run) return run.fence == deletion_token(run.id) end

local function archive_is_current(id, stamp, header)
    return stamp and stamp.end_time and stamp.view == view_token(id) and stamp.fence == deletion_token(id)
        and not live_id(id) and header and header.end_time == stamp.end_time and header.checkpoint_id == stamp.owner
        and header.status == stamp.status and header.outcome == stamp.outcome
end

session_manager.prepare_session = function(session)
    PDI.datasource_manager.add_datasources(session)
    PDI.dataset_manager.prepare_session(session)
    PDI.report_manager.prepare_session(session)
end
session_manager.init = function(input_table) PDI = input_table end
session_manager.get_recording_or_recent = function() return recording or recent end
session_manager.is_recording = function(session) return session ~= nil and recording == session end
session_manager.get_loaded_session_id = function()
    local session = PDI.data.session_data
    return session and session.info and session.info.session_id
end
session_manager.await_recovery = function(session)
    local run = runs[session]
    return run and run.readiness or PDI.promise.resolved(true)
end

local function insert_ordered(draft, id)
    for _, existing in ipairs(draft.sessions_index) do if existing == id then return end end
    local order = run_order[id]
    local position = #draft.sessions_index + 1
    if not initial_history then
        initial_history = {}
        for _, existing in ipairs(draft.sessions_index) do initial_history[existing] = true end
    end
    if order then
        for i, existing in ipairs(draft.sessions_index) do
            if not initial_history[existing] and run_order[existing] and run_order[existing] > order then
                position = i
                break
            end
        end
    end
    table.insert(draft.sessions_index, position, id)
end

local function publish_header(id, info, previous_owner, next_owner, allowed, scan_allowed)
    return PDI.save_manager.update_index(function(draft)
        local header = draft.sessions[id]
        if not allowed() or (header and header.checkpoint_id) ~= previous_owner then
            error("Power DI session ownership changed before publication")
        end
        if previous_owner ~= next_owner then PDI.checkpoint_manager.release(draft, previous_owner) end
        local next_header = PDI.utilities.safe_clone(info)
        if not next_header.mission_data and header then next_header.mission_data = header.mission_data end
        next_header.checkpoint_id = next_owner
        draft.sessions[id] = next_header
        insert_ordered(draft, id)
    end, scan_allowed)
end

local function new_session(id)
    local state = Managers.state
    local difficulty = state and state.difficulty
    local session = {info = {
        session_id = id, game_version = APPLICATION_SETTINGS.game_version,
        power_di_version = mod.version,
        mission = state and state.mission and state.mission:mission(),
        difficulty = difficulty and difficulty:get_initial_challenge(),
        resistance = difficulty and difficulty:get_initial_resistance(),
        start_time = os.time(), resumed = false,
    }, datasources = {}}
    if id ~= "local" then session.checkpoint_id = Application.guid() end
    next_view(id)
    if id ~= "local" and not run_order[id] then
        next_order = next_order + 1
        run_order[id] = next_order
    end
    PDI.datasource_manager.clear_cache()
    PDI.utilities.reset_unit_ids(session.checkpoint_id)
    session_manager.prepare_session(session)
    return session
end

-- Only used within the ID tail. The bootstrap history read is already gated by the index load.
local function load_raw(id, header, allowed)
    local checkpoint_id = header.checkpoint_id
    return PDI.save_manager.load(id):next(function(session)
        if not allowed() then return false end
        if type(session) ~= "table" or type(session.info) ~= "table"
            or session.info.session_id ~= id or type(session.datasources) ~= "table" then
            error("Invalid Power DI session: "..tostring(id))
        end
        if session.info.end_time or (session.checkpoint_archived
            and (not checkpoint_id or checkpoint_id == session.checkpoint_id)) then
            return session
        end
        local owner = checkpoint_id or session.checkpoint_id
        if owner then return PDI.checkpoint_manager.load(owner, id, session, allowed) end
        return session
    end, function(err)
        if not allowed() then return false end
        if checkpoint_id and PDI.save_manager.is_missing(err) then
            return PDI.checkpoint_manager.load(checkpoint_id, id, nil, allowed)
        end
        return PDI.promise.rejected(err)
    end):next(function(archive)
        if not archive or not allowed() then return false end
        if header.mission_data then archive.info.mission_data = header.mission_data end
        return archive
    end)
end

local function repair_header(id, owner, archive, allowed)
    return publish_header(id, archive.info, owner, nil, allowed, allowed):next(function()
        local session = stopped[id]
        local run = session and runs[session]
        if run and run.full_phase and run.full_phase.status == archive.info.status
            and session.info.end_time == archive.info.end_time and session.info.outcome == archive.info.outcome then
            stopped[id] = nil
        end
    end)
end

session_manager.load_session = function(id, allowed)
    local requested_at = mod:get("report_timing") and time_since_launch()
    local token, fence = view_token(id), deletion_token(id)
    local function current()
        return token == view_token(id) and fence == deletion_token(id) and (not allowed or allowed())
    end
    local batch = report_cache_batches[id]
    if batch and not deletions[id] and current()
        and archive_is_current(id, archive_tokens[batch.session], header_for(id)) then
        return PDI.promise.resolved(batch.session)
    end
    return enqueue(id, function()
        if not current() then return false end
        local header = header_for(id)
        if not header then return PDI.promise.rejected("Power DI session is not indexed: "..id) end
        local loading_at = requested_at and time_since_launch()
        return load_raw(id, header, current):next(function(archive)
            if not archive or not current() then return false end
            local owner = header.checkpoint_id
            if owner and PDI.checkpoint_manager.owns_bank(owner) and archive.checkpoint_id == owner
                and (archive.checkpoint_archived or archive.info.end_time) then
                local function can_repair() return current() and not live_id(id) end
                if can_repair() then
                    enqueue(id, function()
                        local indexed = header_for(id)
                        if can_repair() and indexed and indexed.checkpoint_id == owner then
                            return repair_header(id, owner, archive, can_repair)
                        end
                    end):catch(function(err) log_failure("repair", id, err) end)
                end
            end
            if header.end_time then
                archive.info.end_time = archive.info.end_time or header.end_time
                archive.info.outcome = archive.info.outcome or header.outcome
                archive.info.status = archive.info.status or header.status
            end
            session_manager.prepare_session(archive)
            archive_tokens[archive] = {view = token, fence = fence, owner = owner,
                end_time = header.end_time, status = header.status, outcome = header.outcome}
            if requested_at then
                Log.info("Power_DI", "Report archive timing [%s] (ms): wall=%.2f session_queue=%.2f",
                    id, (time_since_launch() - requested_at) * 1000, (loading_at - requested_at) * 1000)
            end
            return archive
        end)
    end)
end

local function archive_failed(job, err)
    archive_job = nil
    if job.allowed() then log_failure("archive unfinished", job.id, err) end
end

session_manager.archive_abandoned_checkpoints = function(destination_for)
    local destination = not recording and destination_for()
    if not destination or destination == "local" then
        archive_window = nil
        return
    end
    if not PDI.bootstrap_complete or PDI.storage_state ~= "ready" then return end
    if archive_window ~= destination then
        archive_window, archive_attempts = destination, {}
    end
    if not PDI.save_manager.is_idle() then return end

    local job = archive_job
    if job then
        if job.waiting then return end
        if not job.allowed() then archive_job = nil; return end
        job.waiting = true
        enqueue(job.id, function()
            if not job.allowed() then return end
            local archive = job.archive
            local written = archive.checkpoint_archived or archive.info.end_time
            local function publish()
                if job.allowed() then return repair_header(job.id, job.owner, archive, job.allowed) end
            end
            if written then return publish() end
            return PDI.save_manager.save_snapshot(job.id, {
                info = archive.info, datasources = archive.datasources,
                checkpoint_id = job.owner, checkpoint_archived = true,
            }, "checkpoint_archive", nil, job.allowed):next(publish)
        end):next(function() archive_job = nil end, function(err) archive_failed(job, err) end)
        return
    end

    if not archive_attempts then return end
    local data = PDI.data.save_data
    if not data.checkpoint_banks or not next(data.checkpoint_banks) then return end
    for _, id in ipairs(data.sessions_index) do
        local owner = data.sessions[id].checkpoint_id
        if id ~= destination and owner and not stopped[id] and not archive_attempts[owner] then
            archive_attempts[owner] = true
            if PDI.checkpoint_manager.owns_bank(owner) then
                local token, fence = view_token(id), deletion_token(id)
                job = {id = id, owner = owner, waiting = true, allowed = function()
                    local header = header_for(id)
                    return not recording and not stopped[id] and destination_for() == destination
                        and view_token(id) == token and deletion_token(id) == fence
                        and header and header.checkpoint_id == owner
                end}
                archive_job = job
                enqueue(id, function()
                    if job.allowed() then return load_raw(id, header_for(id), job.allowed) end
                end):next(function(archive)
                    if not archive or not job.allowed() then archive_job = nil; return end
                    if archive.checkpoint_id ~= owner then
                        archive_failed(job, "archive belongs to a different checkpoint")
                        return
                    end
                    job.archive, job.waiting = archive, false
                end, function(err) archive_failed(job, err) end)
                return
            end
        end
    end
    archive_attempts = nil
end

local function merge_sources(current, previous, changes)
    local manager = PDI.datasource_manager
    local copy = PDI.utilities.safe_clone
    for name, old in pairs(previous) do
        local new, mode = current[name], manager.checkpoint_modes[name]
        if mode == "append" then
            local merged = {}
            for i = 1, #old do merged[i] = old[i] end
            if new then for i = 1, #new do merged[#old + i] = new[i] end end
            current[name] = merged
        elseif mode == "keyed" then
            new = new or {}
            local changed = changes and changes[name]
            for key, value in pairs(old) do
                if new[key] == nil and (not changed or changed[key] ~= manager.checkpoint_deletion) then
                    new[key] = value
                end
            end
            current[name] = new
        elseif type(old) == "table" and type(new) == "table" then
            if PDI.utilities.is_array(old) then
                if not next(new) or PDI.utilities.is_array(new) then
                    local merged = copy(old)
                    for i = 1, #new do merged[#merged + 1] = new[i] end
                    current[name] = merged
                end
            else
                for key, value in pairs(old) do
                    if new[key] == nil then new[key] = copy(value) end
                end
            end
        elseif new == nil then
            current[name] = copy(old)
        end
    end
end

local function inherit_info(info, previous)
    for key, value in pairs(previous) do
        if info[key] == nil and key ~= "status" and key ~= "outcome" and key ~= "end_time" and key ~= "checkpoint_id" then
            info[key] = value
        end
    end
    info.start_time = previous.start_time or info.start_time
    info.resumed = true
end

local function stopped_prefix(prefix, segments)
    local copy = PDI.utilities.safe_clone
    local changes = PDI.datasource_manager.peek_checkpoint_changes
    for i = #segments, 1, -1 do
        local session = segments[i]
        local sources = copy(session.datasources)
        local info = copy(session.info)
        if prefix then
            merge_sources(sources, prefix.datasources, changes(session.datasources))
            inherit_info(info, prefix.info)
        end
        prefix = {info = info, datasources = sources}
    end
    return prefix
end

local function recover(session, run, predecessor)
    local id = run.id
    local function current() return not_deleted(run) end
    local function check_fence()
        if not current() then error("Power DI session was deleted during recovery") end
    end
    -- A pending deletion is the only storage operation that can revoke a
    -- stopped prefix. Do not expose it while that deletion is undecided.
    local prior_ready = predecessor and runs[predecessor].readiness or PDI.promise.resolved()
    local deletion = deletions[id]
    if deletion then
        local predecessor_ready = prior_ready
        local function wait_for_prefix() return predecessor_ready end
        prior_ready = deletion:next(wait_for_prefix, wait_for_prefix)
    end
    local ram = prior_ready:next(function() end, function() end):next(function()
        check_fence()
        local segments = {}
        local prior = predecessor
        while prior do
            local prior_run = runs[prior]
            if prior.info.end_time then error("The existing session is already finalized") end
            if prior_run.ready then return {prefix = prior, segments = segments} end
            segments[#segments + 1] = prior
            prior = prior_run.predecessor
        end
        return {segments = segments}
    end)
    -- Reserve this read before entry is queued. A successful RAM handoff skips I/O.
    local disk = enqueue(id, function()
        return ram:next(function(path)
            if path.prefix then return false end
            return PDI.save_manager.bootstrap:next(function()
                check_fence()
                if PDI.storage_state ~= "ready" then error("Persistence is unavailable") end
                local header = header_for(id)
                if not header then return false end
                if header.end_time then error("The existing session is already finalized") end
                return load_raw(id, header, current):next(function(archive)
                    check_fence()
                    if archive.info.end_time then error("The existing session is already finalized") end
                    return {archive = archive, owner = header.checkpoint_id}
                end)
            end)
        end)
    end)
    return ram:next(function(path)
        local function publish(restored)
            check_fence()
            local previous = path.prefix or restored and restored.archive
            local prefix = stopped_prefix(previous, path.segments)
            if prefix then
                merge_sources(session.datasources, prefix.datasources,
                    PDI.datasource_manager.peek_checkpoint_changes(session.datasources))
                inherit_info(session.info, prefix.info)
                PDI.dataset_manager.invalidate_session(session)
                if not run.stop_time then
                    if path.prefix or #path.segments > 0 then
                        run.prefix, run.prefix_run = prefix, #path.segments == 0 and runs[path.prefix] or nil
                        PDI.checkpoint_manager.resume(session)
                    else
                        local manifest = PDI.checkpoint_manager.resume(session, previous)
                        if not manifest and not previous.checkpoint_archived and restored.owner then
                            session.checkpoint_id = restored.owner
                        elseif not manifest and previous.checkpoint_archived and restored.owner ~= previous.checkpoint_id
                            and restored.owner and PDI.checkpoint_manager.owns_bank(restored.owner) then
                            -- Fresh pooled owner committed before its first manifest; its base is already durable.
                            session.checkpoint_id = restored.owner
                        end
                    end
                end
            end
            if stopped[id] == predecessor then stopped[id] = nil end
            run.predecessor, run.ready = nil, true
            return true
        end
        if path.prefix then return publish() end
        return disk:next(publish)
    end)
end

local function persist_entry(session, run)
    local id = run.id
    if not not_deleted(run) or run.stop_time then return false end
    if run.entry_committed then return true end
    local header = header_for(id)
    local old_owner = header and header.checkpoint_id
    local info = PDI.utilities.safe_clone(session.info)
    info.status, info.outcome, info.end_time = nil, nil, nil
    local function publish()
        if not not_deleted(run) or run.stop_time then return false end
        if header and old_owner == session.checkpoint_id and not run.prefix then
            run.entry_committed = true
            return true
        end
        return publish_header(id, info, old_owner, session.checkpoint_id, function() return not_deleted(run) end):next(function()
            run.entry_committed, run.prefix, run.prefix_run, run.fallback = true, nil, nil, nil
            return true
        end)
    end
    local function write_base(snapshot, label)
        return PDI.save_manager.save_snapshot(id, snapshot, label):next(function()
            run.base_written = true
            return publish()
        end)
    end
    if not run.base_written and run.prefix and not (run.prefix_run and run.prefix_run.full_phase) then
        if not run.fallback then
            local prefix = run.prefix
            local stopped_info = PDI.utilities.safe_clone(prefix.info)
            stopped_info.status, stopped_info.outcome, stopped_info.end_time = "suspended", nil, nil
            run.fallback = {info = stopped_info, datasources = PDI.utilities.safe_clone(prefix.datasources),
                checkpoint_id = old_owner, checkpoint_archived = true}
        end
        return write_base(run.fallback, "session_fallback")
    end
    if not header and not run.base_written and not run.prefix then
        local sources = {}
        local uptime = session.datasources.PlayerBuffUptime
        -- The base may be read if the game stops before a first checkpoint commits.
        if uptime and uptime[1] then sources.PlayerBuffUptime = {uptime[1]} end
        return write_base({info = info, datasources = sources, checkpoint_id = session.checkpoint_id}, "checkpoint_base")
    end
    return publish()
end

local function load_mission_metadata(session, run)
    local mechanism, data_service = Managers.mechanism, Managers.data_service
    local backend_id = mechanism and mechanism:backend_mission_id()
    if not backend_id or not data_service or not data_service.mission_board then return end
    local id, view = run.id, view_token(run.id)
    local function current() return not_deleted(run) and view == view_token(id) end
    data_service.mission_board:fetch_mission(backend_id):next(function(data)
        if not current() or not data.mission then return end
        session.info.mission_data = data.mission
        return enqueue(id, function()
            if not current() or not header_for(id) then return end
            return PDI.save_manager.update_index(function(draft)
                local header = draft.sessions[id]
                if current() and header then
                    header.mission_data = PDI.utilities.safe_clone(session.info.mission_data)
                end
            end)
        end)
    end):catch(function(err) log_failure("update metadata for", id, err) end)
end

session_manager.checkpoint = function(session)
    local run = runs[session]
    if not run or run.id == "local" or recording ~= session then return PDI.promise.resolved(false) end
    local function current() return not_deleted(run) and recording == session end
    return enqueue(run.id, function()
        if not current() then return false end
        return run.readiness:next(function() return persist_entry(session, run) end, function() return false end):next(function(published)
            if not published or not current() then return false end
            return PDI.checkpoint_manager.save(session, current):next(function(saved)
                if run.drain then return run.drain:next(function() return saved end) end
                return saved
            end)
        end)
    end)
end

session_manager.queue_report_cache_save = function(session, report_id, valid)
    local id = session.info.session_id
    if id == "local" or deletions[id] or not archive_is_current(id, archive_tokens[session], header_for(id)) then return false end
    local batch = report_cache_batches[id]
    if not batch then
        -- Reports are disposable. Bound how many full archives a browsing streak can retain.
        local count, oldest_id, oldest = 0, nil, nil
        for key, pending in pairs(report_cache_batches) do
            count = count + 1
            if not pending.saving and (not oldest or pending.deadline < oldest.deadline) then
                oldest_id, oldest = key, pending
            end
        end
        if count == REPORT_CACHE_BATCH_LIMIT then
            if not oldest_id then return false end
            report_cache_batches[oldest_id] = nil
        end
    end
    if not batch or batch.session ~= session or batch.saving then
        batch = {session = session, reports = {}}
        report_cache_batches[id] = batch
    end
    batch.reports[report_id] = valid
    batch.deadline = time_since_launch() + REPORT_CACHE_IDLE_SECONDS
    return true
end

session_manager.flush_report_cache = function(allowed)
    if not next(report_cache_batches) or recording or PDI.storage_state ~= "ready" then return end
    local now = time_since_launch()
    local id, batch
    for key, pending in pairs(report_cache_batches) do
        if not archive_is_current(key, archive_tokens[pending.session], header_for(key)) then
            report_cache_batches[key] = nil
        elseif not pending.saving and not storage_tails[key] and pending.deadline <= now
            and (not batch or pending.deadline < batch.deadline) then
            id, batch = key, pending
        end
    end
    if not batch or not allowed() or not PDI.save_manager.is_idle() then return end
    batch.saving = true
    local function retire()
        if report_cache_batches[id] == batch then report_cache_batches[id] = nil end
    end
    enqueue(id, function()
        for _, valid in pairs(batch.reports) do
            if valid() then return PDI.save_manager.save(id, batch.session, "report_cache") end
        end
    end):next(retire, function(err)
        retire()
        log_failure("save report cache for", id, err)
    end)
end

session_manager.delete_session = function(id)
    local function deny_live() return PDI.promise.rejected("Cannot delete a recording session") end
    if live_id(id) then return deny_live() end
    local deletion = enqueue(id, function()
        if live_id(id) then return deny_live() end
        return PDI.save_manager.update_index(function(draft)
            if live_id(id) then error("Cannot delete a recording session") end
            local header = draft.sessions[id]
            if header then PDI.checkpoint_manager.release(draft, header.checkpoint_id) end
            draft.sessions[id] = nil
            for i = #draft.sessions_index, 1, -1 do
                if draft.sessions_index[i] == id then table.remove(draft.sessions_index, i) end
            end
        end):next(function(success)
            deletion_tokens[id] = deletion_token(id) + 1
            next_view(id)
            report_cache_batches[id] = nil
            stopped[id], run_order[id] = nil, nil
            if initial_history then initial_history[id] = nil end
            if recent and recent ~= recording and recent.info.session_id == id then recent = nil end
            local displayed = PDI.data.session_data
            if displayed and displayed.info.session_id == id and displayed ~= recording then PDI.data.session_data = nil end
            return success
        end)
    end)
    deletions[id] = deletion
    local function clear_deletion()
        if deletions[id] == deletion then deletions[id] = nil end
    end
    deletion:next(clear_deletion, clear_deletion)
    return deletion
end

session_manager.resume_or_create_session = function()
    local id = session_id()
    local session = new_session(id)
    local run = {id = id, fence = deletion_token(id)}
    runs[session] = run
    local player = Managers.player and Managers.player:local_player(1)
    local profile = player and player:profile()
    local character_id = profile and profile.character_id
    if type(character_id) == "string" and character_id ~= "" then
        session.info.local_player_character_id = character_id
    end
    if id == "local" then
        local unit = player and player.player_unit
        local uuid = unit and PDI.utilities.get_unit_uuid(unit)
        if profile and uuid then
            session.datasources.PlayerProfiles[uuid] = PDI.utilities.copy(profile)
            session.datasources.UnitSpawnerManager[uuid] = {unit_template_name = "player_character", unit_name = player:name(), time = 0}
        end
    else
        run.predecessor = stopped[id]
        run.readiness = recover(session, run, run.predecessor)
    end
    recording, recent = session, session
    PDI.data.session_data = session
    if id ~= "local" then
        enqueue(id, function()
            return run.readiness:next(function() return persist_entry(session, run) end, function(err)
                log_failure("recover", id, err)
                return false
            end)
        end):catch(function(err) log_failure("publish", id, err) end)
        PDI.save_manager.start_checkpoints(session)
        load_mission_metadata(session, run)
    end
    return session
end

local function stop_run(session, run)
    if run.stop_time then return end
    recording = nil
    run.stop_time = os.time()
    if run.id ~= "local" then
        if not_deleted(run) then stopped[run.id] = session end
        run.drain = PDI.save_manager.stop_checkpoints(session)
    end
end

local function write_close(session, run, phase)
    local id = run.id
    return enqueue(id, function()
        return run.readiness:next(function() return run.drain end):next(function()
            if not not_deleted(run) or (not phase.end_time and session.info.end_time) then return false end
            local header = header_for(id)
            local owner = header and header.checkpoint_id
            local info = PDI.utilities.safe_clone(session.info)
            info.status, info.outcome, info.end_time = phase.status, phase.outcome, phase.end_time
            local snapshot = {info = info, datasources = PDI.utilities.safe_clone(session.datasources),
                checkpoint_id = owner, checkpoint_archived = true}
            return PDI.save_manager.save_snapshot(id, snapshot, "session"):next(function()
                run.full_phase = phase
                return publish_header(id, info, owner, nil, function() return not_deleted(run) end)
            end):next(function()
                if stopped[id] == session and phase.end_time == session.info.end_time
                    and phase.outcome == session.info.outcome then
                    stopped[id] = nil
                end
                run.prefix, run.prefix_run, run.fallback = nil, nil, nil
                return true
            end)
        end)
    end)
end

local queue_terminal
queue_terminal = function(session, run)
    if run.id == "local" or not not_deleted(run) or run.terminal_pending then return end
    local info = session.info
    local phase = {status = info.status, end_time = info.end_time, outcome = info.outcome}
    if run.close_committed and run.close_committed.outcome == phase.outcome then return end
    if not stopped[run.id] then stopped[run.id] = session end
    run.terminal_pending = true
    local function settled(success)
        run.terminal_pending = false
        if success then run.close_committed = phase end
        if info.outcome ~= phase.outcome then queue_terminal(session, run) end
    end
    write_close(session, run, phase):next(settled, function(err)
        log_failure("finish", run.id, err)
        settled(false)
    end)
end

session_manager.suspend_recording = function()
    local session = recording
    if not session then return end
    local run = runs[session]
    stop_run(session, run)
    session.info.status = "suspended"
    if run.id ~= "local" and not_deleted(run) then
        write_close(session, run, {status = "suspended"}):catch(function(err) log_failure("suspend", run.id, err) end)
    end
    return session
end

local function finalize(session, run, status, outcome)
    stop_run(session, run)
    local info = session.info
    if not info.outcome then info.outcome = outcome end
    info.end_time = info.end_time or run.stop_time
    info.status = info.outcome or status or "ended"
    queue_terminal(session, run)
    return session
end

session_manager.finish_recording = function(status)
    if recording then return finalize(recording, runs[recording], status) end
end
session_manager.record_outcome = function(outcome)
    local session = recording
    if session and not session.info.outcome then session.info.outcome = outcome end
end
session_manager.finalize_score = function(outcome, session)
    local run = session and runs[session]
    if run and (recording == session or recent == session) and not_deleted(run) then return finalize(session, run, nil, outcome) end
end

return session_manager
