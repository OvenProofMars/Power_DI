local mod = get_mod("Power_DI")
local codec = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\modules\checkpoint_codec]])
local manager = {}
local PDI
local active
local states = setmetatable({}, {__mode = "k"})
local submissions = {}
local recovered = setmetatable({}, {__mode = "k"})
local readers = {}
local BANK_COUNT = 8
local JOURNAL_LIMIT, SNAPSHOT_LIMIT = 8192, 1024

local function path(id, section, index, bank)
    if bank then return "pdi_checkpoint_pool_"..bank.."_"..section.."_"..index end
    return "pdi_checkpoint_"..id.."_"..section.."_"..index
end

local function find_bank(banks, id)
    if not banks then return end
    for bank, owner in pairs(banks) do
        if owner == id then return bank end
    end
end

manager.owns_bank = function(id)
    return find_bank(PDI.data.save_data.checkpoint_banks, id) ~= nil
end

manager.valid_pool = function(banks)
    if banks == nil then return true end
    if type(banks) ~= "table" then return false end
    local seen = {}
    for bank, id in pairs(banks) do
        local number = tonumber(bank)
        if not number or number < 1 or number > BANK_COUNT or number % 1 ~= 0 or tostring(number) ~= bank
            or type(id) ~= "string" or id == "" or seen[id] then return false end
        seen[id] = true
    end
    return true
end

manager.release = function(draft, id)
    local bank = find_bank(draft.checkpoint_banks, id)
    if not bank then return end
    local banks = table.clone(draft.checkpoint_banks)
    banks[bank] = nil
    draft.checkpoint_banks = banks
end

local function has_indexed_owner(data, session_id, owner)
    local header = data.sessions[session_id]
    if not header or header.checkpoint_id ~= owner then return false end
    for _, indexed in ipairs(data.sessions_index) do
        if indexed == session_id then return true end
    end
    return false
end

local function track_submission(job, promise, success, failure)
    local session = job.session
    submissions[session] = promise
    job.waiting = true
    promise:next(function(value)
        submissions[session] = nil
        if active == job then success(value) end
    end, function(err)
        submissions[session] = nil
        if active == job then failure(err) end
    end)
end

local function reserve(job)
    local id = job.session.checkpoint_id
    local session_id = job.session.info.session_id
    local bank = find_bank(PDI.data.save_data.checkpoint_banks, id)
    if bank then job.bank = bank; return end
    local reservation = PDI.save_manager.update_index(function(draft)
        if active ~= job or not job.current() then return end
        if not has_indexed_owner(draft, session_id, id) then
            error("Cannot reserve checkpoint storage without an indexed session")
        end
        bank = find_bank(draft.checkpoint_banks, id)
        if bank then return end
        local banks = table.clone(draft.checkpoint_banks or {})
        for i = 1, BANK_COUNT do
            local slot = tostring(i)
            if not banks[slot] and not readers[slot] then
                bank = slot
                banks[bank] = id
                draft.checkpoint_banks = banks
                return
            end
        end
        error("All Power DI checkpoint banks are occupied")
    end)
    track_submission(job, reservation, function()
        job.bank = bank
        job.waiting = false
    end, function(err)
        job.reservation_error = err
        job.waiting = false
    end)
end

local function slot_for(generation)
    return generation % 2 + 1
end

local function snapshot_section(slot)
    return "snapshot"..slot
end

local function state_for(session)
    local state = states[session]
    if not state then
        state = {generation = 0, journal_pages = 0, lengths = {}}
        states[session] = state
    end
    return state
end

manager.init = function(pdi) PDI = pdi end

manager.resume = function(session, archive)
    local state = state_for(session)
    local manifest = archive and recovered[archive]
    if manifest then
        session.checkpoint_id = manifest.checkpoint_id
    end
    if manifest and manifest.bank then
        state.generation = manifest.generation
        state.journal_pages = manifest.journal_pages
        for name, source in pairs(archive.datasources) do
            if PDI.datasource_manager.checkpoint_modes[name] == "append" then
                state.lengths[name] = #source
            end
        end
        return true
    end
    -- A new owner writes a complete journal. Freeze the keyed baseline once
    -- when publishing the merged sources, before any checkpoint can encode it.
    local baseline = {}
    for name, source in pairs(session.datasources) do
        if PDI.datasource_manager.checkpoint_modes[name] == "keyed" then
            local keys = {}
            for key, row in pairs(source) do keys[key] = row end
            baseline[name] = keys
        end
    end
    state.baseline = baseline
    return manifest ~= nil
end

local function complete(job, success, result)
    if active ~= job then return end
    active = nil
    if success then job.promise:resolve(result) else job.promise:reject(result) end
end

manager.cancel = function(session)
    local job = active
    if job and job.session == session then
        complete(job, true, false)
        job.co, job.state, job.current = nil, nil, nil
    end
    states[session] = nil
    local flight = submissions[session]
    return flight and flight:next(function() end, function() end) or PDI.promise.resolved()
end

local function emit_sources(emit, sources)
    local deletion = PDI.datasource_manager.checkpoint_deletion
    for name, source in pairs(sources) do
        for key, row in pairs(source) do
            if row == deletion then emit(name, key, nil) else emit(name, key, row) end
        end
    end
end

manager.save = function(session, current)
    if active then return PDI.promise.rejected("A Power DI checkpoint is already encoding") end
    local state = state_for(session)
    local sources = session.datasources
    local modes = PDI.datasource_manager.checkpoint_modes
    local lengths, snapshots = {}, {}
    for name, source in pairs(sources) do
        if modes[name] == "append" then
            lengths[name] = #source
        elseif modes[name] ~= "keyed" then
            snapshots[name] = source
        end
    end
    local changes = PDI.datasource_manager.take_checkpoint_changes(sources)
    if changes then
        -- Keep detached changes in order until the manifest succeeds, including across retries.
        local batch = {changes = changes}
        if state.last then state.last.next = batch else state.first = batch end
        state.last = batch
    end
    local info = PDI.utilities.safe_clone(session.info)
    local generation = state.generation + 1
    local slot = slot_for(generation)
    local job = {
        session = session, current = current, state = state, info = info, lengths = lengths,
        promise = PDI.promise:new(), generation = generation, slot = slot,
        journal_pages = state.journal_pages, snapshot_pages = 0,
    }
    job.co = coroutine.create(function()
        job.section = "journal"
        codec.encode(function(emit)
            if state.baseline then
                emit_sources(emit, state.baseline)
            end
            local batch = state.first
            while batch do
                emit_sources(emit, batch.changes)
                batch = batch.next
            end
            for name, last in pairs(lengths) do
                local source = sources[name]
                for i = (state.lengths[name] or 0) + 1, last do emit(name, i, source[i]) end
            end
        end)
        job.section = snapshot_section(slot)
        codec.encode(function(emit)
            for name, source in pairs(snapshots) do
                -- The public datasource API returns mutable tables with no write notifications.
                -- Freeze a custom source before yielding inside its rows, without copying stock sources.
                local snapshot = PDI.utilities.safe_clone(source)
                for key, row in pairs(snapshot) do emit(name, key, row) end
            end
        end)
    end)
    active = job
    return job.promise
end

manager.update = function()
    local job = active
    if not job then return end
    if not job.current() then complete(job, true, false); return end
    if job.waiting then return end
    if job.reservation_error then complete(job, false, job.reservation_error); return end
    if not job.bank then
        reserve(job)
        if not job.bank then return end
    end
    local counter = mod:get("save_timing") and Application.query_performance_counter()
    local ok, page = coroutine.resume(job.co)
    local prepare_ms = counter and Application.time_since_query(counter)
    if not ok then complete(job, false, page); return end
    local id = job.session.checkpoint_id
    local filename, payload, label
    if page then
        local field = job.section == "journal" and "journal_pages" or "snapshot_pages"
        local index = job[field] + 1
        local limit = field == "journal_pages" and JOURNAL_LIMIT or SNAPSHOT_LIMIT
        if index > limit then
            complete(job, false, "Power DI checkpoint bank is full; kept the last committed checkpoint")
            return
        end
        job[field] = index
        filename = path(id, job.section, index, job.bank)
        payload = {checkpoint_id = id, index = index, generation = job.generation, page = page}
        label = "checkpoint_chunk"
    else
        filename = path(id, "manifest", job.slot, job.bank)
        payload = {
            version = 2, checkpoint_id = id, bank = job.bank, generation = job.generation, info = job.info,
            journal_pages = job.journal_pages, snapshot_pages = job.snapshot_pages,
        }
        label = "checkpoint_manifest"
    end
    local flight = PDI.save_manager.save_snapshot(filename, payload, label, prepare_ms)
    track_submission(job, flight, function()
        if page then
            job.waiting = false
        else
            local state = job.state
            state.generation, state.journal_pages, state.lengths = job.generation, job.journal_pages, job.lengths
            state.first, state.last, state.baseline = nil, nil, nil
            complete(job, true, true)
        end
    end, function(err) complete(job, false, err) end)
end

local function nonnegative_integer(value)
    return type(value) == "number" and value >= 0 and value % 1 == 0
end

local function read_manifest(id, session_id, slot, bank)
    return PDI.save_manager.load(path(id, "manifest", slot, bank)):next(function(data)
        -- Reused filenames can still contain the former owner's last manifest.
        if bank and type(data) == "table" and type(data.checkpoint_id) == "string" and data.checkpoint_id ~= id then
            return {}
        end
        if type(data) ~= "table" or data.version ~= (bank and 2 or 1) or data.checkpoint_id ~= id or data.bank ~= bank
            or not nonnegative_integer(data.generation) or data.generation == 0 or slot_for(data.generation) ~= slot
            or not nonnegative_integer(data.journal_pages) or not nonnegative_integer(data.snapshot_pages)
            or (bank and (data.journal_pages > JOURNAL_LIMIT or data.snapshot_pages > SNAPSHOT_LIMIT))
            or type(data.info) ~= "table" or type(data.info.session_id) ~= "string" or data.info.session_id == ""
            or (session_id and data.info.session_id ~= session_id) or data.info.end_time then
            return {error = "Invalid Power DI checkpoint manifest"}
        end
        return {manifest = data}
    end, function(err)
        if PDI.save_manager.is_missing(err) then return {} end
        return {error = err}
    end)
end

local function newest_manifests(results)
    local first, second = results[1].manifest, results[2].manifest
    if not first or (second and second.generation > first.generation) then first, second = second, first end
    return first, second
end

local function repair_orphan(draft, change)
    local manifest = change.manifest
    if not manifest then
        -- No matching committed manifest; any remaining pages are staging data.
        manager.release(draft, change.owner)
        return
    end
    local id = manifest.info.session_id
    local header = draft.sessions[id]
    if header and header.checkpoint_id ~= change.owner then
        mod:error("Power DI kept checkpoint bank %s: session %s already exists", manifest.bank, id)
        return
    end
    if has_indexed_owner(draft, id, change.owner) then return end
    if not header then
        header = table.clone(manifest.info)
        header.checkpoint_id = change.owner
        draft.sessions[id] = header
    end
    draft.sessions_index[#draft.sessions_index + 1] = id
end

manager.repair_unindexed_banks = function(data)
    local banks = data.checkpoint_banks
    if not banks or not next(banks) then return end
    local indexed = {}
    for _, id in ipairs(data.sessions_index) do
        local owner = data.sessions[id].checkpoint_id
        if type(owner) == "string" then indexed[owner] = true end
    end
    local probes = {}
    for i = 1, BANK_COUNT do
        local bank = tostring(i)
        local owner = banks[bank]
        if owner and not indexed[owner] then
            probes[#probes + 1] = PDI.promise.all(read_manifest(owner, nil, 1, bank),
                read_manifest(owner, nil, 2, bank)):next(function(results)
                local manifest = newest_manifests(results)
                if manifest then return {owner = owner, manifest = manifest} end
                local err = results[1].error or results[2].error
                if not err then return {owner = owner} end
                mod:error("Power DI kept unreadable checkpoint bank %s: %s", bank, tostring(err))
                return false
            end)
        end
    end
    if #probes == 0 then return end
    return PDI.promise.all(unpack(probes)):next(function(results)
        for _, repair in ipairs(results) do
            if repair then
                return PDI.save_manager.update_index(function(draft)
                    for _, change in ipairs(results) do
                        if change then repair_orphan(draft, change) end
                    end
                end)
            end
        end
    end)
end

local function read_stream(manifest, section, count, sources, allowed)
    if count == 0 then return PDI.promise.resolved(true) end
    local done = PDI.promise:new()
    local decoder = codec.new_decoder(sources)
    local i = 0
    local generation
    local function step()
        if allowed and not allowed() then done:resolve(false); return end
        i = i + 1
        local id = manifest.checkpoint_id
        PDI.save_manager.load(path(id, section, i, manifest.bank)):next(function(chunk)
            if allowed and not allowed() then done:resolve(false); return end
            if type(chunk) ~= "table" or chunk.checkpoint_id ~= id or chunk.index ~= i
                or not nonnegative_integer(chunk.generation) or chunk.generation == 0 or chunk.generation > manifest.generation
                or (section ~= "journal" and chunk.generation ~= manifest.generation) then
                error("Invalid Power DI checkpoint chunk")
            end
            if generation and chunk.generation ~= generation then
                if chunk.generation < generation then error("Out-of-order Power DI checkpoint chunk") end
                codec.finish(decoder)
                decoder = codec.new_decoder(sources)
            end
            generation = chunk.generation
            codec.decode(decoder, chunk.page)
            if i == count then codec.finish(decoder); done:resolve(true) else step() end
        end):catch(function(err) done:reject(err) end)
    end
    step()
    return done
end

local function restore(manifest, allowed)
    local archive = {info = manifest.info, datasources = {}, checkpoint_id = manifest.checkpoint_id}
    return read_stream(manifest, "journal", manifest.journal_pages, archive.datasources, allowed):next(function(ok)
        if not ok then return false end
        return read_stream(manifest, snapshot_section(slot_for(manifest.generation)), manifest.snapshot_pages, archive.datasources, allowed)
    end):next(function(ok)
        if not ok or (allowed and not allowed()) then return false end
        recovered[archive] = manifest
        return archive
    end)
end

local function load_checkpoint(id, session_id, bank, allowed)
    return PDI.promise.all(read_manifest(id, session_id, 1, bank), read_manifest(id, session_id, 2, bank)):next(function(results)
        if allowed and not allowed() then return false end
        local first, second = newest_manifests(results)
        if first then
            if not second then return restore(first, allowed) end
            return restore(first, allowed):catch(function() return restore(second, allowed) end)
        end
        local err = results[1].error or results[2].error
        if err then error(err) end
        return false
    end)
end

manager.load = function(id, session_id, base, allowed)
    local function load_legacy()
        if allowed and not allowed() then return PDI.promise.resolved(false) end
        return load_checkpoint(id, session_id, nil, allowed):next(function(archive)
            if allowed and not allowed() then return false end
            if archive then return archive end
            if not base then error("No committed Power DI checkpoint") end
            return base
        end)
    end
    local bank = find_bank(PDI.data.save_data.checkpoint_banks, id)
    if not bank then return load_legacy() end
    readers[bank] = (readers[bank] or 0) + 1
    local function unlock()
        local remaining = readers[bank] - 1
        readers[bank] = remaining > 0 and remaining or nil
    end
    return load_checkpoint(id, session_id, bank, allowed):next(function(archive)
        unlock()
        return archive or load_legacy()
    end, function(err)
        unlock()
        return PDI.promise.rejected(err)
    end)
end

return manager
