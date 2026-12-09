local mod = get_mod("Power_DI")
local PDI
local auto_save_setting = mod:get("auto_save")
local auto_save_interval = mod:get("auto_save_interval")
local save_manager = {queue = {}}
local lanes = {}
local index_queue = {}
local index_busy = false
local checkpoint_owner, checkpoint_deadline, checkpoint_pending

save_manager.filenames = {
    save_data = "power_di",
    lookup_data = "lookup_tables_"..mod.version.."_v"..APPLICATION_SETTINGS.game_version,
    game_lookup_tables = "game_lookup_tables_v"..APPLICATION_SETTINGS.game_version
}

save_manager.set_auto_save = function(value) auto_save_setting = value end
save_manager.set_auto_save_interval = function(value) auto_save_interval = value end

local function filename_for(name)
    local filename = save_manager.filenames[name] or name
    if type(filename) == "function" then filename = filename() end
    return filename:lower():gsub("[%p%c%s]", "_")
end

local function start_native(request)
    if request.kind == "load" then
        return pcall(SaveSystem.auto_load, request.filename)
    end
    if PDI.storage_state ~= "ready" then
        return false, "Persistence is unavailable"
    end
    return pcall(SaveSystem.auto_save, request.filename, request.data)
end

local function start_lane(filename)
    local lane = lanes[filename]
    while lane and not lane.active and #lane > 0 do
        local request = lane[1]
        if request.kind == "save" and PDI.storage_state == "pending" then return end
        local ok, token, native_error = start_native(request)
        if ok and token then
            request.token = token
            lane.active = request
            save_manager.queue[#save_manager.queue + 1] = request
        else
            table.remove(lane, 1)
            request.promise:reject(ok and (native_error or "SaveSystem returned no token") or token)
        end
    end
    if lane and #lane == 0 then lanes[filename] = nil end
end

local function set_storage_state(state)
    PDI.storage_state = state
    for filename in pairs(lanes) do start_lane(filename) end
end

local function submit(filename, kind, data)
    local request = {filename = filename, kind = kind, data = data, promise = PDI.promise:new()}
    local lane = lanes[filename]
    if not lane then lane = {}; lanes[filename] = lane end
    lane[#lane + 1] = request
    start_lane(filename)
    return request.promise
end

save_manager.save = function(name, data)
    if PDI.storage_state == "read_only" then
        return PDI.promise.rejected("Persistence is unavailable")
    end
    return submit(filename_for(name), "save", PDI.utilities.safe_clone(data))
end
save_manager.load = function(name) return submit(filename_for(name), "load") end

local function handle_queue()
    local i = 1
    while i <= #save_manager.queue do
        local request = save_manager.queue[i]
        local progress = SaveSystem.progress(request.token)
        if progress and progress.done then
            table.remove(save_manager.queue, i)
            local lane = lanes[request.filename]
            lane.active = nil
            table.remove(lane, 1)
            SaveSystem.close(request.token)
            if progress.error then
                request.promise:reject(progress.error)
            elseif request.kind == "load" and progress.data == nil then
                request.promise:reject("SaveSystem completed load without data")
            elseif request.kind == "load" then
                request.promise:resolve(progress.data)
            else
                request.promise:resolve(true)
            end
            start_lane(request.filename)
        else
            i = i + 1
        end
    end
end

local function pump_index()
    if index_busy or #index_queue == 0 then return end
    index_busy = true
    local operation = index_queue[1]
    local draft = {}
    for key, value in pairs(PDI.data.save_data) do draft[key] = value end
    if operation.mutate then
        draft.sessions = PDI.utilities.safe_clone(draft.sessions)
        draft.sessions_index = PDI.utilities.safe_clone(draft.sessions_index)
    end
    local ok, err = pcall(function() if operation.mutate then operation.mutate(draft) end end)
    local function finish(success, result)
        table.remove(index_queue, 1)
        index_busy = false
        if success then
            if operation.mutate then
                PDI.data.save_data.sessions = draft.sessions
                PDI.data.save_data.sessions_index = draft.sessions_index
            end
            operation.promise:resolve(result)
        else
            operation.promise:reject(result)
        end
        pump_index()
    end
    if not ok then finish(false, err); return end
    save_manager.save("save_data", draft):next(function(value) finish(true, value) end,
        function(reason) finish(false, reason) end)
end

save_manager.update_index = function(mutate_history)
    local promise = PDI.promise:new()
    if PDI.storage_state ~= "ready" then
        promise:reject("Persistence is unavailable")
    else
        index_queue[#index_queue + 1] = {mutate = mutate_history, promise = promise}
        pump_index()
    end
    return promise
end
save_manager.save_user_data = function() return save_manager.update_index() end

local function normalize_index(data)
    if type(data) ~= "table" or type(data.sessions) ~= "table"
        or type(data.sessions_index) ~= "table"
        or (data.report_templates ~= nil and type(data.report_templates) ~= "table") then
        return false
    end
    local index = data.sessions_index
    local last_position = {}
    local count, max_position, changed = 0, 0, false
    for position, id in pairs(index) do
        if type(position) ~= "number" or position < 1 or position % 1 ~= 0
            or type(id) ~= "string" or id == "" then return false end
        local header = data.sessions[id]
        if type(header) ~= "table" or header.session_id ~= id then return false end
        local previous = last_position[id]
        if previous then changed = true end
        if not previous or position > previous then last_position[id] = position end
        count = count + 1
        if position > max_position then max_position = position end
    end
    if max_position ~= count then return false end

    -- Older versions appended reused IDs but only kept one header and archive per ID.
    if changed then
        local next_position = 1
        for position = 1, count do
            local id = index[position]
            if last_position[id] == position then
                index[next_position] = id
                next_position = next_position + 1
            end
        end
        for position = next_position, count do index[position] = nil end
    end
    return true, changed
end

save_manager.init = function(input_table)
    PDI = input_table
    PDI.storage_state = "pending"
    PDI.bootstrap_complete = false
    PDI.data.save_data = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\templates\save_data_template]])
    local completion = PDI.promise:new()
    save_manager.bootstrap = completion
    local function finish()
        PDI.bootstrap_complete = true
        completion:resolve(PDI.storage_state)
    end
    local function load_archive()
        if PDI.session_manager.get_recording_or_recent() then finish(); return end
        local index = PDI.data.save_data.sessions_index
        local id = index[#index]
        if not id then finish(); return end
        PDI.session_manager.load_session(id):next(function(archive)
            if not PDI.session_manager.get_recording_or_recent() then
                PDI.data.session_data = archive
            end
            finish()
        end, function(err)
            mod:error("Power DI could not load session %s: %s", tostring(id), tostring(err))
            finish()
        end)
    end
    save_manager.load("save_data"):next(function(data)
        local valid, migrated = normalize_index(data)
        if not valid then
            set_storage_state("read_only")
            mod:error("Power DI save index is malformed; persistence is disabled")
            finish()
            return
        end
        PDI.data.save_data = data
        set_storage_state("ready")
        if migrated then
            save_manager.save_user_data():catch(function(err)
                mod:error("Power DI could not save migrated session index: %s", tostring(err))
            end)
        end
        load_archive()
    end, function(err)
        if err == "STINGRAY_SAVEDATA_ERROR_MISSING" or err == "NOT_FOUND"
            or (SaveSystem.NOT_FOUND ~= nil and err == SaveSystem.NOT_FOUND) then
            set_storage_state("ready")
            finish()
        else
            set_storage_state("read_only")
            mod:error("Power DI could not load save index; persistence is disabled: %s", tostring(err))
            finish()
        end
    end)
    return completion
end

save_manager.start_checkpoints = function(session)
    checkpoint_owner = session
    checkpoint_pending = false
    local now = mod.utilities.get_gameplay_time()
    checkpoint_deadline = now + (auto_save_interval or 0)
end
save_manager.stop_checkpoints = function(session)
    if checkpoint_owner == session then checkpoint_owner = nil; checkpoint_deadline = nil end
end
local function auto_save()
    if not checkpoint_owner or not auto_save_setting or not PDI.bootstrap_complete or PDI.storage_state ~= "ready" then return end
    local now = mod.utilities.get_gameplay_time()
    if not checkpoint_deadline then checkpoint_deadline = now + auto_save_interval end
    if now < checkpoint_deadline or checkpoint_pending then return end
    local owner = checkpoint_owner
    checkpoint_deadline = now + math.max(auto_save_interval or 0, 1)
    checkpoint_pending = true
    PDI.session_manager.save_all_data(owner):next(function()
        if checkpoint_owner == owner then checkpoint_pending = false end
    end, function(err)
        if checkpoint_owner == owner then checkpoint_pending = false end
        mod:error("Power DI checkpoint failed: %s", tostring(err))
    end)
end
save_manager.update = function() handle_queue(); auto_save() end
save_manager.register_filename = function(name, filename) save_manager.filenames[name] = filename end
return save_manager
