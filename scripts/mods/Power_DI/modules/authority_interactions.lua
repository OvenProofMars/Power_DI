return function(record_interaction)
    local attempts = setmetatable({}, {__mode = "k"})

    local function started(session, extension, interactor)
        local interaction_type = extension:interaction_type()
        record_interaction(session.datasources.InteracteeSystem, "interaction_started", interaction_type,
            extension._unit, extension._is_level_unit == true, interactor, nil, "authority")
        attempts[extension] = {interactor = interactor, interaction_type = interaction_type}
    end

    local function stopped(session, extension, result, interactor)
        local attempt = attempts[extension]
        attempts[extension] = nil
        local interaction_type = interactor and attempt and attempt.interactor == interactor and attempt.interaction_type
            or extension:interaction_type()
        record_interaction(session.datasources.InteracteeSystem, "interaction_stopped", interaction_type,
            extension._unit, extension._is_level_unit == true, interactor, result, "authority")
    end

    local methods = {started = started, stopped = stopped}
    return {InteracteeExtension = methods, PlayerInteracteeExtension = methods}, attempts
end
