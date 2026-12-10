local mod = get_mod("Power_DI")
local PDI
local session_manager = {}
local recording, recent
local publication_tokens = {}
local run_order, next_order = {}, 0
local recoveries = setmetatable({}, {__mode = "k"})
local publications = setmetatable({}, {__mode = "k"})
local live_tokens = setmetatable({}, {__mode = "k"})
local archive_tokens = setmetatable({}, {__mode = "k"})
local retired_checkpoints = setmetatable({}, {__mode = "k"})
local recoverable_bases = setmetatable({}, {__mode = "k"})
local archive_job, archive_window, archive_attempts
local initial_history

local function session_id()
    return Managers.connection:session_id() or "local"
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

local function token(id) return publication_tokens[id] or 0 end
local function invalidate(id) publication_tokens[id] = token(id) + 1 end

session_manager.new = function()
    local id = session_id()
    local state = Managers.state
    local difficulty = state and state.difficulty
    local mechanism = Managers.mechanism
    local session = {info = {
        session_id = id, game_version = APPLICATION_SETTINGS.game_version,
        power_di_version = mod.version,
        mission = state and state.mission and state.mission:mission(),
        difficulty = difficulty and difficulty:get_initial_challenge(),
        resistance = difficulty and difficulty:get_initial_resistance(),
        start_time = os.time(), resumed = false
    }, datasources = {}}
    if id ~= "local" then session.checkpoint_id = Application.guid() end
    invalidate(id)
    live_tokens[session] = token(id)
    if id ~= "local" and not run_order[id] then
        next_order = next_order + 1
        run_order[id] = next_order
    end
    PDI.datasource_manager.clear_cache()
    PDI.utilities.reset_unit_ids(session.checkpoint_id)
    session_manager.prepare_session(session)
    local backend_id = mechanism and mechanism:backend_mission_id()
    local data_service = Managers.data_service
    if backend_id and data_service and data_service.mission_board then
        local captured_token = token(id)
        data_service.mission_board:fetch_mission(backend_id):next(function(data)
            if token(id) ~= captured_token then return end
            session.info.mission_data = data.mission
            local function publish_metadata()
                if token(id) ~= captured_token or PDI.storage_state ~= "ready"
                    or not PDI.data.save_data.sessions[id] then return end
                return PDI.save_manager.update_index(function(draft)
                    if token(id) == captured_token and draft.sessions[id] then
                        draft.sessions[id].mission_data = PDI.utilities.safe_clone(session.info.mission_data)
                    end
                end)
            end
            if publications[session] then
                publications[session]:next(publish_metadata, publish_metadata)
            else
                publish_metadata()
            end
        end)
    end
    return session
end

session_manager.load_session = function(id, allowed)
    local captured_token = token(id)
    local header = PDI.data.save_data.sessions[id]
    local checkpoint_id = header and header.checkpoint_id
    return PDI.save_manager.load(id):next(function(session)
        if allowed and not allowed() then return false end
        if type(session) ~= "table" or type(session.info) ~= "table"
            or session.info.session_id ~= id or type(session.datasources) ~= "table" then
            error("Invalid Power DI session: "..tostring(id))
        end
        if (session.info.end_time or session.checkpoint_archived)
            and (not checkpoint_id or checkpoint_id == session.checkpoint_id) then
            if session.info.end_time then PDI.checkpoint_manager.reclaim(session.checkpoint_id) end
            return session
        end
        local active_id = checkpoint_id or session.checkpoint_id
        if active_id then return PDI.checkpoint_manager.load(active_id, id, session, allowed) end
        return session
    end, function(err)
        if allowed and not allowed() then return false end
        if checkpoint_id and PDI.save_manager.is_missing(err) then
            return PDI.checkpoint_manager.load(checkpoint_id, id, nil, allowed)
        end
        return PDI.promise.rejected(err)
    end):next(function(session)
        if not session or (allowed and not allowed()) then return false end
        session_manager.prepare_session(session)
        archive_tokens[session] = captured_token
        return session
    end)
end

local function archive_failed(job, err)
    archive_job = nil
    if job.allowed() then
        local message = type(err) == "table" and err.message or err
        mod:error("Power DI could not archive unfinished session %s: %s", job.id, tostring(message))
    end
end

session_manager.archive_abandoned_checkpoints = function(destination_for)
    local destination = not recording and destination_for()
    if not destination or destination == "local" then
        archive_window = nil
        return
    end
    if not PDI.bootstrap_complete or PDI.storage_state ~= "ready" then return end
    if archive_window ~= destination then
        archive_window = destination
        archive_attempts = {}
    end
    if not PDI.save_manager.is_idle() then return end

    local job = archive_job
    if job then
        if job.waiting then return end
        if not job.allowed() then archive_job = nil; return end
        job.waiting = true
        if job.written then
            PDI.save_manager.update_index(function(draft)
                local header = draft.sessions[job.id]
                if header and header.checkpoint_id == job.owner then
                    header.checkpoint_id = nil
                    PDI.checkpoint_manager.release(draft, job.owner)
                end
            end, job.allowed):next(function() archive_job = nil end, function(err) archive_failed(job, err) end)
        else
            -- The loader owns this reconstruction. Nothing visible to capture or reports is submitted.
            local archive = job.archive
            job.archive = nil
            local header = PDI.data.save_data.sessions[job.id]
            if header.mission_data then archive.info.mission_data = PDI.utilities.safe_clone(header.mission_data) end
            PDI.save_manager.save_snapshot(job.id, {
                info = archive.info, datasources = archive.datasources,
                checkpoint_id = job.owner, checkpoint_archived = true,
            }, "checkpoint_archive", nil, job.allowed):next(function()
                job.written, job.waiting = true, false
            end, function(err) archive_failed(job, err) end)
        end
        return
    end

    if not archive_attempts then return end
    local data = PDI.data.save_data
    local banks = data.checkpoint_banks
    if not banks or not next(banks) then return end
    for _, id in ipairs(data.sessions_index) do
        local header = data.sessions[id]
        local owner = header.checkpoint_id
        if id ~= destination and owner and not archive_attempts[owner] then
            archive_attempts[owner] = true
            if PDI.checkpoint_manager.owns_bank(owner) then
                local captured_token = token(id)
                job = {id = id, owner = owner, waiting = true, allowed = function()
                    local incoming = destination_for()
                    local current = PDI.data.save_data.sessions[id]
                    return not recording and incoming and incoming ~= "local" and incoming ~= id
                        and token(id) == captured_token and current and current.checkpoint_id == owner
                end}
                archive_job = job
                session_manager.load_session(id, job.allowed):next(function(archive)
                    if not archive or not job.allowed() then archive_job = nil; return end
                    if archive.checkpoint_id ~= owner then
                        archive_failed(job, "archive belongs to a different checkpoint")
                        return
                    end
                    job.written = archive.checkpoint_archived or archive.info.end_time ~= nil
                    if not job.written then job.archive = archive end
                    job.waiting = false
                end, function(err) archive_failed(job, err) end)
                return
            end
        end
    end
    archive_attempts = nil
end

local function merge_sources(current, previous)
    for name, old in pairs(previous) do
        local new = current[name]
        if type(old) == "table" and type(new) == "table" then
            if PDI.utilities.is_array(old) then
                if not next(new) or PDI.utilities.is_array(new) then
                    local merged = PDI.utilities.safe_clone(old)
                    for i = 1, #new do merged[#merged + 1] = new[i] end
                    current[name] = merged
                end
            else
                for key, value in pairs(old) do
                    if new[key] == nil then new[key] = PDI.utilities.safe_clone(value) end
                end
            end
        elseif new == nil then
            current[name] = PDI.utilities.safe_clone(old)
        end
    end
end
local function reconcile_session(session, archive)
    if archive.info.end_time then
        return PDI.promise.rejected("The existing session is already finalized")
    end
    merge_sources(session.datasources, archive.datasources)
    for key, value in pairs(archive.info) do
        if session.info[key] == nil then session.info[key] = value end
    end
    session.info.start_time = archive.info.start_time or session.info.start_time
    session.info.resumed = true
    PDI.dataset_manager.invalidate_session(session)
    if archive.checkpoint_archived then retired_checkpoints[session] = archive.checkpoint_id end
    session.resumed_checkpoint = PDI.checkpoint_manager.resume(session, archive)
    recoverable_bases[session] = true
    local header = PDI.data.save_data.sessions[session.info.session_id]
    local owner = header and header.checkpoint_id
    if not session.resumed_checkpoint and owner
        and (not archive.checkpoint_archived or owner ~= archive.checkpoint_id)
        and PDI.checkpoint_manager.owns_bank(owner) then
        -- A crash before the first manifest must not strand the existing indexed lease.
        session.checkpoint_id = owner
    end
end

local function insert_ordered(draft, id)
    for _, existing in ipairs(draft.sessions_index) do if existing == id then return end end
    local order = run_order[id]
    local position = #draft.sessions_index + 1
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

local function save_recording(session, checkpoint)
    if session.info.session_id == "local" then return PDI.promise.resolved(true) end
    local id, captured_token = session.info.session_id, live_tokens[session]
    local recovery = recoveries[session] or PDI.save_manager.bootstrap
    local function persist()
        if PDI.storage_state ~= "ready" then error("Persistence is unavailable") end
        local function current()
            return token(id) == captured_token and (not checkpoint or recording == session)
        end
        if not current() then return false end
        if not checkpoint and session.resumed_checkpoint and not session.info.end_time then return true end
        local header = PDI.data.save_data.sessions[id]
        local publish = not checkpoint or not header or header.checkpoint_id ~= session.checkpoint_id
        if publish and not initial_history then
            initial_history = {}
            for _, existing in ipairs(PDI.data.save_data.sessions_index) do
                initial_history[existing] = true
            end
        end
        if not publish then return PDI.checkpoint_manager.save(session, current) end
        local info = PDI.utilities.safe_clone(session.info)
        local function publish_header(success)
            if not success or not current() then return false end
            return PDI.save_manager.update_index(function(draft)
                if not current() then return end
                info.mission_data = PDI.utilities.safe_clone(session.info.mission_data)
                PDI.checkpoint_manager.release(draft, retired_checkpoints[session])
                if info.end_time then
                    PDI.checkpoint_manager.release(draft, session.checkpoint_id)
                else
                    info.checkpoint_id = session.checkpoint_id
                end
                draft.sessions[id] = info
                insert_ordered(draft, id)
            end)
        end
        if not checkpoint then
            return PDI.save_manager.save(id, session, "session"):next(function(success)
                if success then recoverable_bases[session] = true end
                return publish_header(success)
            end)
        end
        -- Normally the entry save has already supplied a base. If it failed, seed a small
        -- valid archive rather than copying all captured events on a gameplay frame.
        local base = recoverable_bases[session] and PDI.promise.resolved(true)
            or PDI.save_manager.save(id, {info = info, datasources = {}, checkpoint_id = session.checkpoint_id}, "checkpoint_base")
        return base:next(function(success)
            if success then recoverable_bases[session] = true end
            return publish_header(success)
        end):next(function(published)
            if not published or not current() then return false end
            return PDI.checkpoint_manager.save(session, current)
        end)
    end
    local previous = publications[session]
    local publication
    if checkpoint and previous then
        -- Wait for the entry's header write before reserving any checkpoint storage.
        publication = recovery:next(function()
            return previous:next(persist, persist)
        end)
    else
        publication = recovery:next(persist)
    end
    publications[session] = publication
    return publication
end

session_manager.checkpoint = function(session)
    return save_recording(session, true)
end
session_manager.save_session = function(session)
    if session.info.session_id == "local" then return PDI.promise.resolved(false) end
    local id = session.info.session_id
    if archive_tokens[session] ~= token(id) or not PDI.data.save_data.sessions[id]
        or (session.checkpoint_id and not session.info.end_time)
        or (recording and recording.info.session_id == id) then
        return PDI.promise.resolved(false)
    end
    return PDI.save_manager.save(id, session)
end
session_manager.delete_session = function(id)
    invalidate(id)
    return PDI.save_manager.update_index(function(draft)
        local header = draft.sessions[id]
        if header then PDI.checkpoint_manager.release(draft, header.checkpoint_id) end
        draft.sessions[id] = nil
        for i = #draft.sessions_index, 1, -1 do
            if draft.sessions_index[i] == id then table.remove(draft.sessions_index, i) end
        end
    end)
end

session_manager.resume_or_create_session = function()
    local id = session_id()
    local existing = PDI.data.session_data
    local previous_token = token(id)
    local session = session_manager.new()
    recording, recent = session, session
    PDI.data.session_data = session
    if id ~= "local" then
        if PDI.bootstrap_complete and existing and existing.info.session_id == id
            and archive_tokens[existing] == previous_token and PDI.data.save_data.sessions[id] then
            recoveries[session] = reconcile_session(session, existing)
        else
            recoveries[session] = PDI.save_manager.bootstrap:next(function()
                if PDI.storage_state ~= "ready" then error("Persistence is unavailable") end
                if PDI.data.save_data.sessions[id] then
                    return session_manager.load_session(id):next(function(archive)
                        return reconcile_session(session, archive)
                    end, function(err)
                        return PDI.promise.rejected(err)
                    end)
                end
            end)
        end
    end
    PDI.save_manager.start_checkpoints(session)
    if id == "local" then
        local player = Managers.player and Managers.player:local_player(1)
        local unit = player and player.player_unit
        local profile = player and player:profile()
        local uuid = unit and PDI.utilities.get_unit_uuid(unit)
        if profile and uuid then
            session.datasources.PlayerProfiles[uuid] = PDI.utilities.copy(profile)
            session.datasources.UnitSpawnerManager[uuid] = {unit_template_name = "player_character", unit_name = player:name(), time = 0}
        end
    end
    save_recording(session)
    return session
end
session_manager.finish_recording = function(status)
    local session = recording
    if not session then return end
    recording = nil
    recent = session
    PDI.save_manager.stop_checkpoints(session)
    session.resumed_checkpoint = nil
    session.info.status = status or session.info.status
    session.info.end_time = session.info.end_time or os.time()
    save_recording(session)
    return session
end
session_manager.record_outcome = function(outcome)
    local session = recording
    if session and not session.info.outcome then session.info.outcome = outcome end
end
session_manager.finalize_score = function(outcome)
    local session = recording or recent
    if not session then return end
    local changed = not session.info.outcome and outcome
    if changed then session.info.outcome = outcome end
    if recording then return session_manager.finish_recording(session.info.status or outcome or "ended") end
    if not session.info.end_time then session.info.end_time = os.time(); changed = true end
    if changed then
        if session.info.status == "ended" and outcome then session.info.status = outcome end
        save_recording(session)
    end
end
return session_manager
