local SAMPLE_INTERVAL = 0.25
local MAX_SAMPLE_GAP = 0.5
local BLOCK_INTERVAL = 5

local function count_active_stacks(extension, counts)
    table.clear(counts)
    local buffs = extension:buffs()
    for i = 1, #buffs do
        local buff = buffs[i]
        if not buff:finished() then
            local stacks = buff:stack_count()
            -- Proc HUD state can mean ready or cooling down rather than active.
            local is_active = buff.is_proc_active or buff._is_hud_active
            if stacks > 0 and is_active(buff) then
                local name = buff:template_name()
                counts[name] = (counts[name] or 0) + stacks
            end
        end
    end
end

return function(PDI)
    local capture = {}
    local utilities = PDI.utilities
    local owner, last_clock, last_sample, block_start
    local states, candidates = {}, {}

    local function append(row)
        -- Recovery can replace the source array while this run records.
        local source = owner.datasources.PlayerBuffUptime
        source[#source + 1] = row
    end

    local function flush_player(id, state)
        if not state.observed then return end
        append({kind = "block", player = id, player_name = state.name,
            observed_seconds = state.observed, buffs = state.histogram})
        state.observed, state.histogram = nil, nil
    end

    local function credit(state, elapsed)
        state.observed = (state.observed or 0) + elapsed
        local histogram = state.histogram
        if not histogram then
            histogram = {}
            state.histogram = histogram
        end
        for name, count in pairs(state.previous) do
            local bins = histogram[name]
            if not bins then
                bins = {}
                histogram[name] = bins
            end
            local key = tostring(count)
            bins[key] = (bins[key] or 0) + elapsed
        end
    end

    capture.is_active = function(session)
        return owner ~= nil and owner == session and PDI.session_manager.is_recording(session)
    end

    capture.flush = function(session)
        if not owner or session ~= owner then return end
        for id, state in pairs(states) do flush_player(id, state) end
        block_start = last_clock
    end

    capture.stop = function(session)
        if not owner or session ~= owner then return end
        capture.flush(session)
        table.clear(states)
        owner, last_clock, last_sample, block_start = nil, nil, nil, nil
    end

    capture.start = function(session)
        if owner == session or not PDI.session_manager.is_recording(session) then return end
        capture.stop(owner)
        owner = session
        append({kind = "capture_start"})
    end

    capture.update = function()
        if not owner or not capture.is_active(owner) then return end
        if not utilities.has_gameplay_timer() then
            if last_sample then
                last_sample = nil
                for _, state in pairs(states) do state.unit, state.player = nil, nil end
            end
            return
        end

        local now = utilities.get_gameplay_time()
        if last_clock and now < last_clock then
            capture.flush(owner)
            last_sample, block_start = nil, nil
        end
        last_clock = now
        local elapsed = last_sample and now - last_sample
        if elapsed and elapsed < SAMPLE_INTERVAL then return end
        last_sample = now
        block_start = block_start or now

        local manager = Managers.player
        if manager then
            for _, player in pairs(manager:human_players()) do
                local profile = player:profile()
                local id = profile and profile.character_id
                if type(id) == "string" and id ~= "" then
                    if candidates[id] == nil then candidates[id] = player else candidates[id] = false end
                end
            end
        end
        for id, player in pairs(candidates) do
            local unit = player and player.player_unit
            local extension = unit and Unit.alive(unit) and ScriptUnit.has_extension(unit, "buff_system")
            if extension and extension.__class_name == "PlayerUnitBuffExtension" then
                local state = states[id]
                if not state then
                    state = {previous = {}, scratch = {}}
                    states[id] = state
                elseif elapsed and elapsed <= MAX_SAMPLE_GAP and state.unit == unit and state.player == player then
                    credit(state, elapsed)
                end
                local name = player:profile().name
                if type(name) == "string" and name ~= "" then state.name = name end
                count_active_stacks(extension, state.scratch)
                state.previous, state.scratch = state.scratch, state.previous
                state.unit, state.player, state.seen = unit, player, true
            end
        end
        table.clear(candidates)
        for id, state in pairs(states) do
            if state.seen then
                state.seen = nil
            else
                flush_player(id, state)
                states[id] = nil
            end
        end
        if now - block_start >= BLOCK_INTERVAL then capture.flush(owner) end
    end

    return capture
end
