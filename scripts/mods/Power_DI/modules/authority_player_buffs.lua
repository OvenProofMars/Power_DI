return function(utilities)
    local function record(session, extension, buff, event, previous_stack_count, slot_name, arguments)
        local unit_uuid = utilities.get_unit_uuid(extension._unit)
        if not unit_uuid then return end

        local output = session.datasources.AuthorityPlayerBuffEvents
        output[#output + 1] = {
            time = utilities.get_gameplay_time(),
            unit_uuid = unit_uuid,
            event = event,
            template_name = buff:template_name(),
            instance_id = buff:instance_id(),
            stack_count = buff:stack_count(),
            previous_stack_count = previous_stack_count,
            slot_name = slot_name,
            talent_name = arguments and arguments.from_talent,
        }
    end

    return {
        _on_add_buff = function(session, extension, buff)
            record(session, extension, buff, "add_buff", nil, buff:item_slot_name(), buff:additional_arguments())
        end,
        _on_add_buff_stack = function(session, extension, buff, previous_stack_count, context, arguments)
            record(session, extension, buff, "add_buff_stack", previous_stack_count, context.item_slot_name, arguments)
        end,
        _on_remove_buff = function(session, extension, buff)
            record(session, extension, buff, "remove_buff")
        end,
    }
end
