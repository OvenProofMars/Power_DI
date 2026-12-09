-- Flat scalar tokens keep each page suitable for the native save system.
local codec = {
    MAX_PAGE_TOKENS = 4096,
    MAX_PAGE_BYTES = 96 * 1024,
}

local STRING_CHUNK_BYTES = 8192
local TOKEN_OVERHEAD = 16
local SOURCE, ASSIGN = 1, 2
local NIL, FALSE, TRUE, NUMBER, STRING, TABLE, END_TABLE, END_STREAM = 3, 4, 5, 6, 7, 8, 9, 10

local function valid_number(value)
    return value == value and value ~= math.huge and value ~= -math.huge
end

local function valid_key(key)
    local kind = type(key)
    return kind == "string" or kind == "boolean" or (kind == "number" and valid_number(key))
end

function codec.encode(produce)
    local page, bytes = {}, 0
    local current_source
    local stack, active, depth = {}, {}, 0

    local function token(value)
        local size = TOKEN_OVERHEAD + (type(value) == "string" and #value or 8)
        if #page == codec.MAX_PAGE_TOKENS or bytes + size > codec.MAX_PAGE_BYTES then
            coroutine.yield(page)
            page, bytes = {}, 0
        end
        page[#page + 1] = value
        bytes = bytes + size
    end

    local function scalar(value)
        local kind = type(value)
        if kind == "nil" then
            token(NIL)
        elseif kind == "boolean" then
            token(value and TRUE or FALSE)
        elseif kind == "number" and valid_number(value) then
            token(NUMBER)
            token(value)
        elseif kind == "string" then
            token(STRING)
            token(#value)
            for offset = 1, #value, STRING_CHUNK_BYTES do
                token(string.sub(value, offset, offset + STRING_CHUNK_BYTES - 1))
            end
        else
            error("checkpoint contains an unsupported scalar: " .. kind)
        end
    end

    local function start(item)
        if type(item) ~= "table" then
            scalar(item)
            return
        end
        if active[item] then error("checkpoint contains a cyclic table") end
        active[item] = true
        token(TABLE)
        depth = depth + 1
        local frame = stack[depth]
        if not frame then frame = {}; stack[depth] = frame end
        frame.value = item
    end

    local function emit(source, key, value)
        if type(source) ~= "string" then
            error("checkpoint source must be a string")
        end
        if not valid_key(key) then
            error("checkpoint contains an unsupported key")
        end
        if source ~= current_source then
            token(SOURCE)
            scalar(source)
            current_source = source
        end
        token(ASSIGN)
        scalar(key)

        -- Traverse incrementally: even one very large row can span many pages.
        start(value)
        while depth > 0 do
            local frame = stack[depth]
            local next_key, next_value = next(frame.value, frame.key)
            if next_key == nil then
                token(END_TABLE)
                active[frame.value] = nil
                frame.value, frame.key = nil, nil
                depth = depth - 1
            else
                if not valid_key(next_key) then
                    error("checkpoint contains an unsupported key")
                end
                frame.key = next_key
                scalar(next_key)
                start(next_value)
            end
        end
    end

    produce(emit)
    if current_source then
        token(END_STREAM)
        coroutine.yield(page)
    end
end

function codec.new_decoder(sources)
    assert(type(sources) == "table", "checkpoint sources must be a table")
    return { sources = sources, state = "record", stack = {} }
end

local function malformed()
    error("malformed checkpoint stream")
end

local function deliver(decoder, value)
    local stack = decoder.stack
    local frame = stack[#stack]
    if frame then
        if frame.key == nil then
            if not valid_key(value) then malformed() end
            frame.key = value
        else
            if value == nil then malformed() end
            frame.value[frame.key] = value
            frame.key = nil
        end
    elseif decoder.state == "source" then
        if type(value) ~= "string" then malformed() end
        local source = decoder.sources[value]
        if source == nil then
            source = {}
            decoder.sources[value] = source
        elseif type(source) ~= "table" then
            malformed()
        end
        decoder.source = source
        decoder.state = "record"
        decoder.source_pending = true
    elseif decoder.state == "key" then
        if not valid_key(value) then malformed() end
        decoder.key = value
        decoder.state = "value"
    elseif decoder.state == "value" then
        decoder.source[decoder.key] = value
        decoder.key = nil
        decoder.state = "record"
        decoder.source_pending = false
    else
        malformed()
    end
end

function codec.decode(decoder, page)
    if decoder.finished or type(page) ~= "table" then malformed() end
    local count, bytes = 0, 0
    for key, value in pairs(page) do
        if type(key) ~= "number" or key < 1 or key % 1 ~= 0 then malformed() end
        local kind = type(value)
        if kind ~= "number" and kind ~= "string" then malformed() end
        count = count + 1
        bytes = bytes + TOKEN_OVERHEAD + (kind == "string" and #value or 8)
        if count > codec.MAX_PAGE_TOKENS or bytes > codec.MAX_PAGE_BYTES then malformed() end
    end
    if count == 0 then malformed() end

    for index = 1, count do
        local token = page[index]
        if token == nil or decoder.ended then malformed() end
        if decoder.scalar_state == "number" then
            if type(token) ~= "number" or not valid_number(token) then malformed() end
            decoder.scalar_state = nil
            deliver(decoder, token)
        elseif decoder.scalar_state == "length" then
            if type(token) ~= "number" or not valid_number(token) or token < 0 or token % 1 ~= 0 then malformed() end
            if token == 0 then
                decoder.scalar_state = nil
                deliver(decoder, "")
            else
                decoder.remaining = token
                decoder.parts = {}
                decoder.scalar_state = "string"
            end
        elseif decoder.scalar_state == "string" then
            if type(token) ~= "string" or #token == 0 or #token > STRING_CHUNK_BYTES or #token > decoder.remaining then malformed() end
            local parts = decoder.parts
            parts[#parts + 1] = token
            decoder.remaining = decoder.remaining - #token
            if decoder.remaining == 0 then
                decoder.scalar_state = nil
                decoder.parts = nil
                deliver(decoder, #parts == 1 and parts[1] or table.concat(parts))
            end
        elseif decoder.state == "record" and #decoder.stack == 0 then
            if token == END_STREAM and not decoder.source_pending then
                decoder.ended = true
            elseif token == SOURCE and not decoder.source_pending then
                decoder.state = "source"
            elseif token == ASSIGN and decoder.source then
                decoder.state = "key"
            else
                malformed()
            end
        elseif token == NIL then
            deliver(decoder, nil)
        elseif token == FALSE then
            deliver(decoder, false)
        elseif token == TRUE then
            deliver(decoder, true)
        elseif token == NUMBER then
            decoder.scalar_state = "number"
        elseif token == STRING then
            decoder.scalar_state = "length"
        elseif token == TABLE then
            local frame = decoder.stack[#decoder.stack]
            if (frame and frame.key == nil) or (not frame and decoder.state ~= "value") then malformed() end
            decoder.stack[#decoder.stack + 1] = { value = {} }
        elseif token == END_TABLE then
            local stack = decoder.stack
            local frame = stack[#stack]
            if not frame or frame.key ~= nil then malformed() end
            stack[#stack] = nil
            deliver(decoder, frame.value)
        else
            malformed()
        end
    end
end

function codec.finish(decoder)
    if decoder.finished or not decoder.ended or decoder.state ~= "record" or decoder.scalar_state or #decoder.stack ~= 0 or decoder.source_pending then
        malformed()
    end
    decoder.finished = true
end

return codec
