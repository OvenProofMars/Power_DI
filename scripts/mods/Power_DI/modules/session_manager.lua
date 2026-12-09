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
    invalidate(id)
    live_tokens[session] = token(id)
    if id ~= "local" and not run_order[id] then
        next_order = next_order + 1
        run_order[id] = next_order
    end
    PDI.datasource_manager.clear_cache()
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

session_manager.load_session = function(id)
    local captured_token = token(id)
    return PDI.save_manager.load(id):next(function(session)
        if type(session) ~= "table" or type(session.info) ~= "table"
            or session.info.session_id ~= id or type(session.datasources) ~= "table" then
            error("Invalid Power DI session: "..tostring(id))
        end
        session_manager.prepare_session(session)
        archive_tokens[session] = captured_token
        return session
    end, function(err)
        return PDI.promise.rejected(err)
    end)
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
        if token(id) ~= captured_token or (checkpoint and recording ~= session) then return false end
        local publish = not checkpoint or not PDI.data.save_data.sessions[id]
        if publish and not initial_history then
            initial_history = {}
            for _, existing in ipairs(PDI.data.save_data.sessions_index) do
                initial_history[existing] = true
            end
        end
        local info = publish and PDI.utilities.safe_clone(session.info)
        local data = checkpoint and {info = session.info, datasources = session.datasources} or session
        local saved = PDI.save_manager.save(id, data, checkpoint and "checkpoint" or "session")
        if not publish then return saved end
        return saved:next(function()
            if token(id) ~= captured_token then return false end
            return PDI.save_manager.update_index(function(draft)
                if token(id) ~= captured_token then return end
                info.mission_data = PDI.utilities.safe_clone(session.info.mission_data)
                draft.sessions[id] = info
                insert_ordered(draft, id)
            end)
        end)
    end
    local previous = publications[session]
    local publication
    if checkpoint and previous and not PDI.data.save_data.sessions[id] then
        -- Wait for the first header write before deciding whether this checkpoint must publish it.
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
        or (recording and recording.info.session_id == id) then
        return PDI.promise.resolved(false)
    end
    return PDI.save_manager.save(id, session)
end
session_manager.delete_session = function(id)
    invalidate(id)
    return PDI.save_manager.update_index(function(draft)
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
