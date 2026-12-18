local PDI
local coroutine_manager = {}

local queue = {}
local start_counter = Application.query_performance_counter
local counter_ms = Application.time_since_query
local time_since_launch = Application.time_since_launch
local DEFAULT_DT = 1 / 60
local FRAME_FRACTION, MAX_BUDGET_MS = 0.05, 1
local frame_counter, budget_ms

coroutine_manager.update = function(dt)
    local item = queue[1]
    if item then
        if type(dt) ~= "number" or not (dt > 0 and dt < math.huge) then dt = DEFAULT_DT end
        -- Use only a small share of the last frame; a hitch never raises the cap.
        budget_ms = math.min(dt * (1000 * FRAME_FRACTION), MAX_BUDGET_MS)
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
end


--Function to create a new coroutine, returns a promise--
coroutine_manager.new = function(fn, timing, ...)
    local coroutine_function = callback(fn,...)
    local co = coroutine.create(coroutine_function)
    local promise = PDI.promise:new()
    queue[#queue + 1] = {
        co = co,
        promise = promise,
        timing = timing,
        queued_at = timing and time_since_launch(),
    }
    return promise
end

--Function to check if the coroutine must yield--
coroutine_manager.must_yield = function()
    return frame_counter ~= nil and counter_ms(frame_counter) >= budget_ms
end
return coroutine_manager