local function nonnegative(value)
    return type(value) == "number" and value >= 0 and value < math.huge
end

local function positive(value)
    return nonnegative(value) and value > 0
end

local function valid_identity(uuid, id)
    return type(uuid) == "string" and uuid ~= "" and positive(id) and id == math.floor(id)
end

local function bounded(value, reported)
    return positive(value) and value <= reported
end

return function(is_local_session)
    local wounds, ledgers = {}, {}

    local function observe_wound(_, record)
        if type(record) ~= "table" then return end
        local uuid, id = record.attacked_unit_uuid, record.client_minion_attack_id
        if not valid_identity(uuid, id) then return end
        local hits = wounds[uuid]
        if not hits then
            hits = {}
            wounds[uuid] = hits
        end
        -- Even a malformed magnitude makes a second record for this identity ambiguous.
        if hits[id] == nil then hits[id] = record else hits[id] = false end
    end

    local function advance_ledger(row, uuid, tagged, health, reported, lethal)
        local ledger = ledgers[uuid]
        if ledger == nil then
            if tagged then
                if positive(health) and row.client_ledger_start_hp == health and not row.client_ledger_invalid then
                    ledger = {health = health, remaining = health}
                    ledgers[uuid] = ledger
                else
                    ledgers[uuid] = false
                end
            elseif lethal and uuid then
                ledgers[uuid] = false
            end
        end
        if not ledger then return end
        if not tagged or row.client_ledger_invalid or health ~= ledger.health or not nonnegative(reported) then
            ledgers[uuid] = false
        elseif lethal then
            ledgers[uuid] = false
            return ledger.remaining
        else
            ledger.remaining = ledger.remaining - reported
        end
    end

    local function estimate(row, legacy_max_health)
        local uuid, id = row.attacked_unit_uuid, row.client_minion_attack_id
        local tagged = valid_identity(uuid, id)
        local health, reported = row.client_minion_max_health, row.damage
        local lethal = row.attack_result == "died"
        -- Advance on every chronological row before choosing its displayed value.
        local remainder = advance_ledger(row, uuid, tagged, health, reported, lethal)
        local confirmed = row.actual_health_damage
        if nonnegative(confirmed) then return confirmed, "confirmed" end
        if tagged and positive(reported) then
            local hits = wounds[uuid]
            local wound = hits and hits[id]
            if wound and positive(health) and wound.max_health == health then
                local fraction = wound.health_fraction_lost
                if positive(fraction) and fraction <= 1 then
                    local amount = fraction * health
                    if amount > 0 and amount <= reported + 3 then return math.min(amount, reported), "wounds" end
                end
            end
            if lethal then
                local damage_taken = row.attacked_unit_damage_taken
                local callback_hp = positive(health) and nonnegative(damage_taken) and health - damage_taken
                if bounded(callback_hp, reported) then return callback_hp, "callback_snapshot" end
                local cached = row.client_cached_hp
                if (not callback_hp or callback_hp <= 0) and bounded(cached, reported) then
                    return cached, "cached_snapshot"
                end
                if bounded(remainder, reported) then return remainder, "ledger" end
            end
        elseif id == nil and lethal and positive(reported) and positive(legacy_max_health) then
            local damage_taken = row.attacked_unit_damage_taken
            if nonnegative(damage_taken) then
                -- Preserve the legacy local formula for post-hit samples.
                local amount = legacy_max_health - damage_taken
                if is_local_session then amount = amount + reported end
                if bounded(amount, reported) then return amount, "legacy_snapshot" end
            end
        end
        return reported, "reported"
    end

    return {observe_wound = observe_wound, estimate = estimate}
end
