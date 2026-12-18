local mod = get_mod("Power_DI")
local PDI
local coroutine_manager = {cancelled = {}}

local queue = {}
local start_counter = Application.query_performance_counter
local counter_ms = Application.time_since_query
local time_since_launch = Application.time_since_launch
local DEFAULT_FRAME_MS = 1000 / 60
local AUTO_FRACTION, AUTO_MAX_MS = 0.05, 1
local HEADROOM_FRACTION, MIN_TARGET_MS, MAX_TARGET_MS = 0.5, 0.25, 4
local frame_counter, budget_ms, target_frame_ms

coroutine_manager.set_target_fps = function(fps)
    target_frame_ms = type(fps) == "number" and fps > 0 and fps < math.huge and 1000 / fps or nil
end

coroutine_manager.update = function(dt)
    local item = queue[1]
    -- Retire obsolete jobs without spending a frame's turn on each one.
    while item and item.request_current and not item.request_current() do
        table.remove(queue, 1)
        item.promise:reject(coroutine_manager.cancelled)
        item = queue[1]
    end
    if item then
        local valid_dt = type(dt) == "number" and dt > 0 and dt < math.huge
        local frame_ms = valid_dt and dt * 1000 or DEFAULT_FRAME_MS
        if target_frame_ms and valid_dt then
            -- Reserve half the measured headroom and keep work moving even below target.
            local headroom_ms = (target_frame_ms - frame_ms) * HEADROOM_FRACTION
            budget_ms = math.min(MAX_TARGET_MS, math.max(MIN_TARGET_MS, headroom_ms))
        else
            budget_ms = math.min(frame_ms * AUTO_FRACTION, AUTO_MAX_MS)
        end
        local timing = item.timing
        if timing and item.queued_at then
            timing.queue_ms = (timing.queue_ms or 0) + (time_since_launch() - item.queued_at) * 1000
            item.queued_at = nil
        end
        frame_counter = start_counter()
        local status, output = coroutine.resume(item.co)
        if timing then
            local elapsed = counter_ms(frame_counter)
            timing.work_ms = (timing.work_ms or 0) + elapsed
            timing.peak_ms = math.max(timing.peak_ms or 0, elapsed)
            timing.slices = (timing.slices or 0) + 1
        end
        frame_counter = nil
        if status == true then
            if coroutine.status(item.co) == "dead" then
                table.remove(queue, 1)
                item.promise:resolve(output)
            end
        elseif status == false then
            table.remove(queue, 1)
            local error_table = {
                error = output,
                stacktrace = debug.traceback(item.co)
            }
            PDI.debug("Coroutine", error_table)
            item.promise:reject(error_table)
        end
    end
end

--Initializing module--
coroutine_manager.init = function (input_table)
    PDI = input_table
    coroutine_manager.set_target_fps(mod:get("coroutine_target_fps"))
end


--Function to create a new coroutine, returns a promise--
coroutine_manager.new = function(fn, timing, request_current, ...)
    local coroutine_function = callback(fn,...)
    local co = coroutine.create(coroutine_function)
    local promise = PDI.promise:new()
    queue[#queue + 1] = {
        co = co,
        promise = promise,
        timing = timing,
        request_current = request_current,
        queued_at = timing and time_since_launch(),
    }
    return promise
end

--Function to check if the coroutine must yield--
coroutine_manager.must_yield = function()
    return frame_counter ~= nil and counter_ms(frame_counter) >= budget_ms
end
return coroutine_manager