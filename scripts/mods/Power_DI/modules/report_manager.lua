local mod = get_mod("Power_DI")
local migrate_stock_reports = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\modules\stock_report_migration]])
local stock_buff_report = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\modules\stock_buff_report]])
local time_since_launch = Application.time_since_launch
local PDI, user_reports
local report_manager = {}
report_manager.registered_reports = {}

-- Normalize only operators in Lua code, not strings or comments.
local function normalize_expression(text)
    local out, i, n = {}, 1, #text
    while i <= n do
        local c, nextc = text:sub(i, i), text:sub(i + 1, i + 1)
        local start = i
        if c == "'" or c == '"' then
            i = i + 1
            while i <= n do
                local ch = text:sub(i, i)
                if ch == "\\" then i = i + 2
                elseif ch == c then i = i + 1; break
                else i = i + 1 end
            end
        else
            local comment = c == "-" and nextc == "-"
            local bracket_start = comment and i + 2 or i
            local eq = text:sub(bracket_start, bracket_start) == "["
                and text:match("^%[(=*)%[", bracket_start)
            if eq then
                local close = "]" .. eq .. "]"
                local at = text:find(close, bracket_start + #eq + 2, true)
                i = at and at + #close or n + 1
            elseif comment then
                local at = text:find("[\r\n]", i + 2)
                i = at or n + 1
            elseif (c == "=" or c == "~") and nextc ~= "="
                and (c ~= "=" or (text:sub(i - 1, i - 1) ~= ">"
                    and text:sub(i - 1, i - 1) ~= "<"
                    and text:sub(i - 1, i - 1) ~= "="
                    and text:sub(i - 1, i - 1) ~= "~")) then
                out[#out + 1] = c .. "="
                i = i + 1
                start = i
            else
                i = i + 1
            end
        end
        if i > start then out[#out + 1] = text:sub(start, i - 1) end
    end
    return table.concat(out)
end

local function compile_expression(expression, fields, localize, label)
    local row
    local env = setmetatable({select = select}, {__index = function(_, key)
        if fields[key] then
            local value = row[key]
            if localize then return PDI.utilities.localize(value) end
            return value
        end
    end})
    local fn, err = Mods.lua.loadstring("local arg1 = select(1, ...) return (\n" .. normalize_expression(expression) .. "\n)")
    if not fn then error((label and (label .. ": ") or "") .. tostring(err)) end
    setfenv(fn, env)
    return function(input)
        row = input
        return fn(input)
    end
end

local function generate_filter_function(template)
    if template.filter_function_string then
        local fn, err = Mods.lua.loadstring(template.filter_function_string)
        if not fn then error(err) end
        setfenv(fn, {select = select, localize = PDI.utilities.localize})
        return fn
    end
    local filters = {}
    for _, filter in ipairs(template.filters or {}) do
        if filter ~= "" then filters[#filters + 1] = "(\n" .. filter .. "\n)" end
    end
    if #filters == 0 then return function() return true end end
    local legend = PDI.dataset_manager.get_dataset_template(template.dataset_name).legend
    return compile_expression(table.concat(filters, " and "), legend, true)
end

local function generate_calculated_field_functions(template)
    local fields, positions, functions = {}, {}, {}
    for index, value in ipairs(template.values) do
        local label = value.label
        positions[label] = positions[label] == nil and index or false
        if value.type ~= "calculated_field" or positions[label] == false then fields[label] = true end
    end
    for index, value in ipairs(template.values) do
        if value.type == "calculated_field" then
            functions[#functions + 1] = {
                index = index,
                evaluate = compile_expression(value.function_string, fields, false, value.label),
            }
        end
    end
    return functions, positions
end

--Generate the functions that get used to format the final values--
local formatters = {
    number = function(value)
        return tostring(math.floor(value)):reverse():gsub("(%d%d%d)", "%1,"):gsub(",(%-?)$", "%1"):reverse()
    end,
    percentage = function(value)
        if value ~= value or value == math.huge or value == -math.huge then value = 0 end
        return string.format("%.1f%%", value * 100)
    end,
    duration = function(value)
        local magnitude = math.abs(value)
        if not (magnitude < math.huge) then return "—" end
        local tenths = math.floor(magnitude * 10 + 0.5)
        return string.format("%s%d:%02d.%d", value < 0 and "-" or "",
            math.floor(tenths / 600), math.floor(tenths / 10) % 60, tenths % 10)
    end,
}

local function generate_field_format_functions(template)
    local fields = {}
    for index, measure in ipairs(template.values) do
        fields[index] = formatters[measure.format]
    end
    return fields
end

local unknown_actor_fields = {
    attacker_type = true, attacker_class = true, defender_type = true, defender_class = true,
}
local unavailable_operand = {}
local missing_group = "~missing"
local unknown_combatant = "mloc_unknown_combatant"

-- String keys survive serialization without conflating numbers and strings.
local function group_key(value, unknown_actor)
    if value == nil then return unknown_actor and unknown_combatant or missing_group end
    local kind = type(value)
    if kind == "string" then
        if value:sub(1, 1) == "~" or value == unknown_combatant then return "~s" .. value end
        return value
    elseif kind == "number" then
        return "~n" .. string.format("%.17g", value == 0 and 0 or value)
    elseif kind == "boolean" then
        return value and "~btrue" or "~bfalse"
    end
    error("Cannot group a pivot by a " .. kind .. " value")
end

local function describe_group(key)
    if key == missing_group then return {key = key, name = "—"} end
    if key:sub(1, 1) ~= "~" then return {key = key, name = key} end
    local name = key:sub(3)
    local number = key:sub(1, 2) == "~n" and tonumber(name)
    if number and number == number then return {key = key, name = tostring(number), number = number} end
    return {key = key, name = name}
end

local function group_less(a, b)
    if a.key == missing_group then return false end
    if b.key == missing_group then return true end
    if a.number ~= nil then
        if b.number == nil then return true end
        if a.number ~= b.number then return a.number < b.number end
    elseif b.number ~= nil then
        return false
    end
    if a.name ~= b.name then return a.name < b.name end
    return a.key < b.key
end

local function mark_unavailable(column, index)
    local unavailable = column.unavailable
    if not unavailable then
        unavailable = {}
        column.unavailable = unavailable
    end
    unavailable[index] = true
end

local sum_availability = {
    mloc_dataset_attack_reports = {health_damage = "complete"},
    mloc_dataset_player_status = {observed_state_seconds = "observed"},
    mloc_dataset_slot_events = {observed_slot_seconds = "observed"},
    mloc_dataset_player_ability_preview = {
        observed_uses = "observed",
        charges_spent = "complete",
        legacy_ability_events = "observed",
    },
}

local function accumulate(column, measures, item, availability)
    local values = column.values
    if not values then
        values = {}
        column.values = values
    end
    for index, measure in ipairs(measures) do
        if measure.type == "sum" then
            local operand = item[measure.field_name]
            local policy = availability and availability[measure.field_name]
            if operand == nil and policy then
                if policy == "complete" or values[index] == nil then mark_unavailable(column, index) end
            else
                values[index] = (values[index] or 0) + (operand or 0)
                if policy == "observed" and column.unavailable then column.unavailable[index] = nil end
            end
        elseif measure.type == "count" then
            values[index] = (values[index] or 0) + 1
        elseif measure.type == "max" then
            local operand = item[measure.field_name]
            local maximum = values[index]
            if type(operand) == "number" and operand == operand then
                if maximum == nil or operand > maximum then values[index] = operand end
                if column.unavailable then column.unavailable[index] = nil end
            elseif maximum == nil then
                mark_unavailable(column, index)
            end
        end
    end
end


--Coroutine that generates a pivot table from a dataset--
local function generate_pivot_table_report_coroutine(template, dataset, current)
    if not current() then return end
    PDI.debug("generate_pivot_table_report_coroutine", "start")

    local filter_function = generate_filter_function(template)
    local dataset_template = PDI.dataset_manager.get_dataset_template(template.dataset_name)
    local column_type = dataset_template.legend[template.columns[1]]
    local report_output = {}
    report_output.data = {}
    report_output.values_as_rows = {}
    report_output.rows = {}
    report_output.columns = {}
    report_output.template = PDI.utilities.safe_clone(template)

    local output_data = report_output.data
    local combat = template.dataset_name == "mloc_dataset_attack_reports"
    local availability = sum_availability[template.dataset_name]
    local uptime = template.dataset_name == stock_buff_report.uptime.dataset_name
    local blocks = template.dataset_name == "mloc_dataset_blocked_attacks"
    local suppression = template.dataset_name == "mloc_dataset_player_supression"
    local ability_preview = template.dataset_name == "mloc_dataset_player_ability_preview"
    local has_legacy_abilities, has_observed_abilities
    local stock_uptime = uptime and stock_buff_report.matches_uptime(template)
    local first_stack = stock_uptime and group_key(1)
    local function group(item, field)
        if uptime and field == "template_name" then return item.template_name end
        return group_key(item[field], combat and unknown_actor_fields[field])
    end

    local function describe(field, key)
        local entry = describe_group(key)
        if uptime and field == "buff_activity_type" and key ~= missing_group then
            entry.name = mod:localize("mloc_buff_activity_" .. key)
        elseif blocks and key ~= missing_group then
            if field == "block_outcome" then
                entry.name = mod:localize("mloc_block_outcome_" .. key)
            elseif field == "attack_type" and (key == "melee" or key == "ranged") then
                entry.name = mod:localize("mloc_block_attack_" .. key)
            end
        elseif suppression and key ~= missing_group
            and (field == "suppression_severity" or field == "suppression_source") then
            entry.name = mod:localize("mloc_suppression_" .. key)
        elseif combat and key ~= missing_group then
            if field == "defender_state_source" then
                entry.name = mod:localize("mloc_defender_state_" .. entry.name)
            elseif field == "defender_state" then
                if key == "unknown" or key == "knocked_down" then
                    entry.name = mod:localize("mloc_defender_state_" .. key)
                else
                    entry.name = entry.name:gsub("_", " ")
                end
            end
        end
        return entry
    end

    PDI.debug("generate_pivot_table_report_coroutine", "group data start")
    for _, item in pairs(dataset) do
        if PDI.coroutine_manager.must_yield() then
            coroutine:yield()
            if not current() then return end
        end
        if filter_function(item) then
            if ability_preview then
                if item.legacy_ability_events ~= nil then
                    has_legacy_abilities = true
                elseif item.evidence_kind ~= "unavailable" then
                    has_observed_abilities = true
                end
            end

            local current_totals_output = output_data

            for _, column_name in ipairs(template.columns) do
                local column_value = group(item, column_name)
                current_totals_output["child_columns"] = current_totals_output["child_columns"] or {}
                current_totals_output = current_totals_output["child_columns"]
                current_totals_output[column_value] = current_totals_output[column_value]  or {}
                current_totals_output = current_totals_output[column_value]
                if (uptime or ability_preview) and column_name == "player" and not current_totals_output.player_name then
                    current_totals_output.player_name = item.player_name
                end

                accumulate(current_totals_output, template.values, item, availability)
            end

            local current_row_output = output_data

            for depth, row_name in ipairs(template.rows) do
                if ability_preview and row_name == "use_variant" and depth == #template.rows and item.use_variant == nil then
                    break
                end
                local row_value = group(item, row_name)
                current_row_output["child_rows"] = current_row_output["child_rows"] or {}
                current_row_output = current_row_output["child_rows"]
                current_row_output[row_value] = current_row_output[row_value] or {}
                current_row_output = current_row_output[row_value]
                if uptime and row_name == "template_name" and not current_row_output.buff_label then
                    current_row_output.buff_label = item.buff_label
                end
                if ability_preview and row_name == "ability_name" and not current_row_output.ability_label then
                    current_row_output.ability_label = item.ability_label
                end

                if not stock_uptime or row_name == "template_name" or row_name == "stack_level" then
                    for _, column_name in ipairs(template.columns) do
                        local column_value = group(item, column_name)
                        local columns = current_row_output.child_columns
                        if not columns then
                            columns = {}
                            current_row_output.child_columns = columns
                        end
                        local column = columns[column_value]
                        if not column then
                            column = {}
                            columns[column_value] = column
                        end
                        accumulate(column, template.values, item, availability)
                    end
                end
            end
        end
    end
    PDI.debug("generate_pivot_table_report_coroutine", "group data end")

    local calculated_fields, positions = generate_calculated_field_functions(template)
    local format_fields = generate_field_format_functions(template)
    local missing, operands
    local function read_operand(_, label)
        local index = positions[label]
        if index == false then
            error(("Ambiguous measure label %q in calculated field; rename the duplicate measures."):format(label), 0)
        end
        if missing and missing[index] then error(unavailable_operand, 0) end
        return operands[index]
    end
    local input = #calculated_fields > 0 and setmetatable({}, {__index = read_operand})

    local function finish_cell(column)
        local values, unavailable = column.values, column.unavailable
        missing, operands = unavailable, values
        for _, field in ipairs(calculated_fields) do
            local index, fn = field.index, field.evaluate
            local value
            if unavailable then
                local ok, result = pcall(fn, input)
                if ok then
                    value = result
                elseif result == unavailable_operand then
                    unavailable[index] = true
                else
                    error(result, 0)
                end
            else
                value = fn(input)
            end
            if value ~= value or value == math.huge or value == -math.huge then value = 0 end
            values[index] = value
        end
        for index, format in pairs(format_fields) do
            if not unavailable or not unavailable[index] then values[index] = format(values[index]) end
        end
        if unavailable then
            for index in pairs(unavailable) do values[index] = "—" end
            column.unavailable = nil
        end
    end

    local function finish_cells(node)
        if node.child_columns then
            for _, column in pairs(node.child_columns) do
                if PDI.coroutine_manager.must_yield() then coroutine:yield() end
                finish_cell(column)
                finish_cells(column)
            end
        end
        if node.child_rows then
            for _, row in pairs(node.child_rows) do
                if PDI.coroutine_manager.must_yield() then coroutine:yield() end
                finish_cells(row)
            end
        end
    end
    finish_cells(output_data)
    if stock_uptime and output_data.child_columns then
        for _, column in pairs(output_data.child_columns) do column.values[1] = nil end
    end

    local function generate_rows_structure(input_table, output_table, depth)
        local rows_table = input_table.child_rows
        if rows_table then
            for row_name, row_table in pairs(rows_table) do

                if PDI.coroutine_manager.must_yield() then
                    coroutine:yield()
                end

                local output_row_table
                if row_table.buff_label then
                    output_row_table = {key = row_name, name = row_table.buff_label}
                elseif row_table.ability_label then
                    output_row_table = {key = row_name, name = PDI.utilities.localize(row_table.ability_label)}
                else
                    output_row_table = describe(template.rows[depth], row_name)
                    if uptime and template.rows[depth] == "stack_level" and output_row_table.number then
                        output_row_table.name = mod:localize("mloc_buff_stack_threshold", output_row_table.number)
                    end
                end
                output_table[#output_table + 1] = output_row_table

                local children = row_table.child_rows
                if children then
                    local first_child = next(children)
                    if not (stock_uptime and first_child == first_stack and next(children, first_child) == nil) then
                        output_row_table.children = {}
                        generate_rows_structure(row_table, output_row_table.children, depth + 1)
                    end
                end
            end
            table.sort(output_table, group_less)
        end
    end

    PDI.debug("generate_pivot_table_report_coroutine", "row structure start")
    generate_rows_structure(output_data, report_output.rows, 1)
    PDI.debug("generate_pivot_table_report_coroutine", "row structure end")

    local function generate_columns_structure(input_table, output_table, depth)
        local columns_table = input_table.child_columns
        if columns_table then
            for column_name, column_table in pairs(columns_table) do

                if PDI.coroutine_manager.must_yield() then
                    coroutine:yield()
                end

                local output_column_table = describe(template.columns[depth], column_name)
                output_table[#output_table + 1] = output_column_table
                output_column_table.type = column_type
                output_column_table.player_name = column_table.player_name

                if column_table.child_columns then
                    output_column_table.children = {}
                    generate_columns_structure(column_table, output_column_table.children, depth + 1)
                end
            end
            table.sort(output_table, group_less)
        end
    end
    
    PDI.debug("generate_pivot_table_report_coroutine", "column structure start")
    generate_columns_structure(report_output.data, report_output.columns, 1)
    PDI.debug("generate_pivot_table_report_coroutine", "column structure end")

    local function generate_values_structure_columns(source_table, output_table, columns_array, measure_index)
        
        local source_columns_table = source_table.child_columns
        if source_columns_table then
            for k, v in ipairs(columns_array) do

                if PDI.coroutine_manager.must_yield() then
                    coroutine:yield()
                end

                local column = source_columns_table[v.key]
                local value = column and column.values and column.values[measure_index]
                table.insert(output_table, value == nil and "—" or value)
                for k2, v2 in ipairs(source_columns_table) do
                    generate_values_structure_columns(v2, output_table, columns_array, measure_index)
                end
            end
        end
    end
    local function generate_values_structure(source_table, indexed_array, indexed_columns_array, measure_index)

        indexed_array.values = {}
        local values_array = indexed_array.values

        if not stock_uptime or source_table ~= output_data then
            generate_values_structure_columns(source_table, values_array, indexed_columns_array, measure_index)
        end
        
        local indexed_child_rows = indexed_array.children
        if indexed_child_rows then
            for _, indexed_child_row in pairs(indexed_child_rows) do
                local source_child_row = source_table.child_rows[indexed_child_row.key]
                generate_values_structure(source_child_row, indexed_child_row, indexed_columns_array, measure_index)
            end
        end
    end

    PDI.debug("generate_pivot_table_report_coroutine", "values structure start")
    for index, measure in ipairs(template.values) do
        local visible = measure.visible
        if visible and ability_preview then
            local field = measure.field_name
            if field == "legacy_ability_events" then
                visible = has_legacy_abilities
            elseif field == "observed_uses" or field == "charges_spent" then
                visible = has_observed_abilities or not has_legacy_abilities
            end
        end
        if visible then
            local label = uptime and #report_output.rows == 0 and "mloc_buff_no_uptime" or measure.label
            local row = {name = label, children = table.clone(report_output.rows)}
            report_output.values_as_rows[#report_output.values_as_rows + 1] = row
            generate_values_structure(report_output.data, row, report_output.columns, index)
        end
    end
    PDI.debug("generate_pivot_table_report_coroutine", "values structure end")
    PDI.debug("generate_pivot_table_report_coroutine", "end")
    return report_output
end

--These function still need to be created--
local function generate_table_report_coroutine(template)
end
local function generate_graph_report_coroutine(template)
end
local function generate_timeline_report_coroutine(template)
end
--------------------------------------------

--Initialize the module, registers the report templates--
report_manager.init = function (input_table)
    PDI = input_table
    report_manager.report_templates = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\templates\report_templates]])
    for _, report_template in pairs(report_manager.report_templates) do
        mod.reports.register_report(report_template)      
    end
end

--Update function, currently not used--
report_manager.update = function()

end

--Function to register a report, accessible via the API--
report_manager.register_report = function(template)
    if not template or type(template) ~= "table" then
        error("required report template not supplied")
    elseif type(template.name) ~= "string" or template.name == "" then
        error("template does not contain a valid name")
    else
        report_manager.registered_reports[template.name] = template
        return true
    end
end

--Function to get a list of the available reports, accessible via the API--
report_manager.get_available_reports = function()
    local output = {}
    local registered_reports = report_manager.registered_reports
    for report_name, _ in pairs(registered_reports) do
        output[#output+1] = report_name
    end
    table.sort(output)
    return output
end

--Function to add a custom report to the user's save data--
report_manager.add_user_report = function(report_template)
    local uuid = PDI.utilities.uuid()
    report_template.id = uuid
    report_template.stock_filter_migration = 1
    if report_template.template_name == "mloc_attack_report" then
        report_template.stock_hp_loss_migration = 1
    end
    user_reports[uuid] = report_template
    PDI.save_manager.save_user_data()
    return uuid
end

report_manager.delete_user_report = function(report_id)
    user_reports[report_id] = nil
    PDI.save_manager.save_user_data()
end

local function seed_user_report(report_template)
    local uuid = PDI.utilities.uuid()
    local report = PDI.utilities.safe_clone(report_template)
    if string.sub(report_template.name, 1, 5) == "mloc_" then
        report.name = mod:localize(report_template.name)
    end
    report.id, report.template_name = uuid, report_template.name
    report.stock_filter_migration = 1
    if report.template_name == "mloc_attack_report" then
        report.stock_hp_loss_migration = 1
    end
    user_reports[uuid] = report
end

report_manager.get_user_reports = function()
    if user_reports then
        return user_reports
    end
    user_reports = PDI.data.save_data.report_templates
    if not user_reports then
        PDI.data.save_data.report_templates = {}
        user_reports = PDI.data.save_data.report_templates
    end
    local changed
    if not next(user_reports) then
        for _, report_template in pairs(report_manager.registered_reports) do seed_user_report(report_template) end
        changed = true
    else
        changed = migrate_stock_reports(user_reports, report_manager.report_templates, PDI.utilities.safe_clone)
    end
    if changed then
        PDI.save_manager.save_user_data():catch(function(err)
            mod:error("Could not save report library: %s", tostring(err))
        end)
    end
    return user_reports
end

--Function to get a report template by name--
report_manager.get_report_template = function(report_name)
    return PDI.utilities.safe_clone(report_manager.registered_reports[report_name])
end

--Function to prepare the session data for report data--
report_manager.prepare_session = function(session)
    session.report_template_hash_lookup = session.report_template_hash_lookup or {}
    session.reports = session.reports or {}
end

local previous_dictionary, previous_language, previous_readiness, previous_fingerprint
report_manager.locale_fingerprint = function()
    local localization = Managers and Managers.localization
    local dictionary = mod:localize("mloc_ability_charge_used") or "<missing-dictionary>"
    local language = localization and localization.language and localization:language() or "<missing-language>"
    local readiness = "<missing-localization>"
    if localization and localization.is_ready then
        readiness = localization:is_ready() and "ready" or "<unready>"
    end
    if dictionary ~= previous_dictionary or language ~= previous_language or readiness ~= previous_readiness then
        previous_fingerprint = PDI.utilities.hash({dictionary, language, readiness})
        previous_dictionary, previous_language, previous_readiness = dictionary, language, readiness
    end
    return previous_fingerprint
end

local function report_cache_key(revision, template, fingerprint)
    return "pdi-audit-6:" .. revision .. ":" .. PDI.utilities.hash(template) .. ":" .. fingerprint
end

report_manager.check_report_template_hash = function(session, template, fingerprint)
    local revision = session.dataset_revision_lookup[template.dataset_name]
    return revision ~= nil and session.reports[template.id] ~= nil
        and session.report_template_hash_lookup[template.id]
            == report_cache_key(revision, template, fingerprint or report_manager.locale_fingerprint())
end

report_manager.effective_template = function(session, template)
    if session and stock_buff_report.matches_uptime(template) then
        local source = session.datasources.PlayerBuffUptime
        if not source or #source == 0 then
            local legacy = PDI.utilities.safe_clone(stock_buff_report.legacy)
            legacy.id, legacy.name, legacy.template_name = template.id, template.name, template.template_name
            legacy.values[1].label = "mloc_buff_events_legacy"
            return legacy
        end
    end
    return template
end

report_manager.generate_report = function(session, template, force, timing, requested)
    template = report_manager.effective_template(session, template)
    if template.dataset_name == stock_buff_report.uptime.dataset_name then
        local capture = PDI.datasource_manager.player_buff_uptime_capture
        if capture.is_active(session) then
            capture.flush(session)
            force = true
        end
    end
    local manager = PDI.dataset_manager
    local state = manager.publication_state(session)
    local dataset_timing = timing and timing.dataset
    local pivot_timing = timing and timing.pivot
    local fingerprint = report_manager.locale_fingerprint()
    local function current()
        return (not requested or requested()) and manager.publication_state(session) == state
            and report_manager.locale_fingerprint() == fingerprint
    end
    local request_current = requested and current
    local function stale()
        return {stale = true, source_generation = state, locale_fingerprint = fingerprint}
    end
    local token = {}
    state.reports[template.id] = token
    local dataset, revision
    return PDI.promise.resolved():next(function()
        if not current() then return end
        local dataset_template = manager.get_dataset_template(template.dataset_name)
        if not dataset_template then
            return PDI.promise.rejected("Unknown dataset: " .. tostring(template.dataset_name))
        end
        if not force and manager.check_dataset_template_hash(session, dataset_template)
            and report_manager.check_report_template_hash(session, template, fingerprint) then
            if timing then
                dataset_timing.cache_hit, pivot_timing.cache_hit = true, true
            end
            return {session.reports[template.id], true}
        end
        local dataset_started = timing and time_since_launch()
        local pivot_started
        return manager.generate_dataset(session, dataset_template, force, dataset_timing, request_current):next(function(result)
            if not current() then return end
            if timing then
                dataset_timing.wall_ms = (time_since_launch() - dataset_started) * 1000
                dataset_timing.cache_hit = result[2]
                pivot_started = time_since_launch()
            end
            dataset = result[1]
            if session.datasets[template.dataset_name] == dataset then
                revision = session.dataset_revision_lookup[template.dataset_name]
            end
            return PDI.coroutine_manager.new(generate_pivot_table_report_coroutine, pivot_timing, request_current,
                template, dataset, current)
        end):next(function(pivot)
            if pivot_started then pivot_timing.wall_ms = (time_since_launch() - pivot_started) * 1000 end
            if pivot then return {pivot, false} end
        end)
    end):next(function(result)
        if not result or not current() then return stale() end
        if not result[2] then
            local published = state.reports[template.id] == token
                and session.datasets[template.dataset_name] == dataset
                and session.dataset_revision_lookup[template.dataset_name] == revision
                and revision ~= nil
            if published then
                session.reports[template.id] = result[1]
                session.report_template_hash_lookup[template.id] = not force
                    and report_cache_key(revision, template, fingerprint) or nil
            end
            result[3] = published
        end
        result.source_generation, result.locale_fingerprint = state, fingerprint
        return result
    end, function(err)
        if err == PDI.coroutine_manager.cancelled or not current() then return stale() end
        return PDI.promise.rejected(err)
    end)
end



return report_manager