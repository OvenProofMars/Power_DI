local mod = get_mod("Power_DI")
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
    local fields, functions = {}, {}
    for _, value in ipairs(template.values) do
        if value.type ~= "calculated_field" then fields[value.label] = true end
    end
    for _, value in ipairs(template.values) do
        if value.type == "calculated_field" then
            functions[value.label] = compile_expression(value.function_string, fields, false, value.label)
        end
    end
    return functions
end

--Generate the functions that get used to format the final values--
local function generate_field_format_functions (template)
    PDI.debug("generate_field_format_functions", "start")

    local field_format_functions = {}
    --local registered_dataset = PDI.dataset_manager.get_dataset_template(template.dataset_name)
    local value_templates = template.values

    for _, value_template in ipairs(value_templates) do
        if value_template.format == "number" then
            local function number_format(input)
               local value = input[value_template.label]
               return tostring(math.floor(value)):reverse():gsub("(%d%d%d)","%1,"):gsub(",(%-?)$","%1"):reverse()
            end
            field_format_functions[value_template.label] = number_format
        elseif value_template.format == "percentage" then
            local function percent_format(input)
                local value = input[value_template.label]
                if value ~= value or value == math.huge or value == -math.huge then value = 0 end
                local output = string.format("%.1f", value * 100)
                output = output.."%"
                
                return output
            end
            field_format_functions[value_template.label] = percent_format
        end
    end
    PDI.debug("generate_field_format_functions", "end")
    return field_format_functions
end


--Coroutine that generates a pivot table from a dataset--
local function generate_pivot_table_report_coroutine(template, dataset)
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

    local output_data =  report_output.data

    PDI.debug("generate_pivot_table_report_coroutine", "group data start")
    for _, item in ipairs(dataset) do
        if PDI.coroutine_manager.must_yield() then
            coroutine:yield()
        end
        if filter_function(item) then

            local current_totals_output = output_data

            for _, column_name in ipairs(template.columns) do
                local column_value = item[column_name] or "nil"
                current_totals_output["child_columns"] = current_totals_output["child_columns"] or {}
                current_totals_output = current_totals_output["child_columns"]
                current_totals_output[column_value] = current_totals_output[column_value]  or {}
                current_totals_output = current_totals_output[column_value]

                for _, value_template in ipairs(template.values) do
                    local current_value_ouput = current_totals_output
                    local value_type = value_template.type
                    local value_label = value_template.label
                    local field_name = value_template.field_name
                    current_value_ouput["values"] = current_value_ouput["values"] or {}
                    current_value_ouput = current_value_ouput["values"]
                    if value_type == "sum" then
                        current_value_ouput[value_label] = (current_value_ouput[value_label] or 0) + (item[field_name] or 0)
                    elseif value_type == "count" then
                        current_value_ouput[value_label] = (current_value_ouput[value_label] or 0) + 1
                    end                
                end
            end

            local current_row_output = output_data

            for _, row_name in ipairs(template.rows) do
                local row_value = item[row_name] or "nil"
                current_row_output["child_rows"] = current_row_output["child_rows"] or {}
                current_row_output = current_row_output["child_rows"]
                current_row_output[row_value] = current_row_output[row_value] or {}
                current_row_output = current_row_output[row_value]

                local current_column_output = current_row_output

                for _, column_name in ipairs(template.columns) do
                    local column_value = item[column_name] or "nil"
                    current_column_output["child_columns"] = current_column_output["child_columns"] or {}
                    current_column_output = current_column_output["child_columns"]
                    current_column_output[column_value] = current_column_output[column_value]  or {}
                    current_column_output = current_column_output[column_value]

                    for _, value_template in ipairs(template.values) do
                        local current_value_ouput = current_column_output
                        local value_type = value_template.type
                        local value_label = value_template.label
                        local field_name = value_template.field_name
                        current_value_ouput["values"] = current_value_ouput["values"] or {}
                        current_value_ouput = current_value_ouput["values"]
                        if value_type == "sum" then
                            current_value_ouput[value_label] = (current_value_ouput[value_label] or 0) + (item[field_name] or 0)
                        elseif value_type == "count" then
                            current_value_ouput[value_label] = (current_value_ouput[value_label] or 0) + 1
                        end                
                    end
                end
            end
        end
    end
    PDI.debug("generate_pivot_table_report_coroutine", "group data end")

    local function add_calculated_fields(input_table, functions_table)
        local columns_table = input_table.child_columns
        if columns_table then
            for _, column_table in pairs(columns_table) do

                if PDI.coroutine_manager.must_yield() then
                    coroutine:yield()
                end

                local values_table = column_table.values
                for value_name, calculated_field_function in pairs(functions_table) do
                    local calculated_value = calculated_field_function(values_table)
                    if calculated_value ~= calculated_value or calculated_value == math.huge or calculated_value == -math.huge then
                        calculated_value = 0
                    end
                    values_table[value_name] = calculated_value
                end
                local child_columns_table = column_table.child_columns
                if child_columns_table then
                    for _, column_table in pairs(child_columns_table) do
                        add_calculated_fields(column_table, functions_table)
                    end   
                end
            end
        end
        local rows_table = input_table.child_rows
        if rows_table then
            for _, row_table in pairs(rows_table) do

                if PDI.coroutine_manager.must_yield() then
                    coroutine:yield()
                end

                add_calculated_fields(row_table,functions_table)
            end   
        end
    end

    local calculated_field_functions = generate_calculated_field_functions(template)
    local field_format_functions = generate_field_format_functions(template)

    PDI.debug("generate_pivot_table_report_coroutine", "calculated fields start")
    add_calculated_fields(report_output.data, calculated_field_functions)
    PDI.debug("generate_pivot_table_report_coroutine", "calculated fields end")
    PDI.debug("generate_pivot_table_report_coroutine", "format fields start")
    add_calculated_fields(report_output.data, field_format_functions)
    PDI.debug("generate_pivot_table_report_coroutine", "format fields end")

    local function generate_rows_structure(input_table, output_table)
        local rows_table = input_table.child_rows
        if rows_table then
            for row_name, row_table in pairs(rows_table) do

                if PDI.coroutine_manager.must_yield() then
                    coroutine:yield()
                end

                local index = #output_table+1
                output_table[index] = {}
                local output_row_table = output_table[index]
                output_row_table.name = row_name

                if row_table.child_rows then
                    output_row_table.children = {}
                    generate_rows_structure(row_table, output_row_table.children)
                end
            end
            table.sort(output_table, function(a,b) return a.name < b.name end)
        end
    end

    PDI.debug("generate_pivot_table_report_coroutine", "row structure start")
    generate_rows_structure(report_output.data, report_output.rows)
    PDI.debug("generate_pivot_table_report_coroutine", "row structure end")

    local function generate_columns_structure(input_table, output_table)
        local columns_table = input_table.child_columns
        if columns_table then
            for column_name, column_table in pairs(columns_table) do

                if PDI.coroutine_manager.must_yield() then
                    coroutine:yield()
                end

                local index = #output_table+1
                output_table[index] = {}
                local output_column_table = output_table[index]
                
                output_column_table.name = column_name
                output_column_table.type = column_type

                if column_table.child_columns then
                    output_column_table.children = {}
                    generate_columns_structure(column_table, output_column_table.children)
                end
            end
            table.sort(output_table, function(a,b) return a.name < b.name end)
        end
    end
    
    PDI.debug("generate_pivot_table_report_coroutine", "column structure start")
    generate_columns_structure(report_output.data, report_output.columns)
    PDI.debug("generate_pivot_table_report_coroutine", "column structure end")

    local function generate_values_structure_columns(source_table, output_table, columns_array, value_name)
        
        local source_columns_table = source_table.child_columns
        if source_columns_table then
            for k, v in ipairs(columns_array) do

                if PDI.coroutine_manager.must_yield() then
                    coroutine:yield()
                end

                local source_column_table = source_columns_table and source_columns_table[v.name]
                local value = source_column_table and source_column_table.values and source_column_table.values[value_name] or 0
                table.insert(output_table, value)
                for k2, v2 in ipairs(source_columns_table) do
                    generate_values_structure_columns(v2, output_table, columns_array, value_name)
                end
            end
        end
    end
    local function generate_values_structure(source_table, indexed_array, indexed_columns_array, value_name)

        indexed_array.values = {}
        local values_array = indexed_array.values

        generate_values_structure_columns(source_table, values_array, indexed_columns_array, value_name)
        
        local indexed_child_rows = indexed_array.children
        if indexed_child_rows then
            for _, indexed_child_row in pairs(indexed_child_rows) do
                local source_child_row = source_table.child_rows[indexed_child_row.name]
                generate_values_structure(source_child_row, indexed_child_row, indexed_columns_array, value_name)
            end
        end
    end

    local visible_fields = {}

    for _, value_template in ipairs(template.values) do
        if value_template.visible then
            table.insert(visible_fields, value_template.label)
        end
    end

    PDI.debug("generate_pivot_table_report_coroutine", "values structure start")
    for _, field_name in ipairs(visible_fields) do
        local output_table = report_output.values_as_rows
        local index = #output_table+1
        output_table[index] = {}
        output_table = output_table[index]
        output_table.name = field_name
        output_table.children = table.clone(report_output.rows)
        generate_values_structure(report_output.data, output_table, report_output.columns, field_name)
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
    user_reports[uuid] = report_template
    PDI.save_manager.save_user_data()
    return uuid
end

report_manager.delete_user_report = function(report_id)
    user_reports[report_id] = nil
    PDI.save_manager.save_user_data()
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
    if not next(user_reports) then
        for _, report_template in pairs(report_manager.registered_reports) do
            local uuid = PDI.utilities.uuid()
            local user_report_template = PDI.utilities.safe_clone(report_template)
            if string.sub(report_template.name,1,5) == "mloc_" then
                user_report_template.name = mod:localize(user_report_template.name)
            end
            user_report_template.id = uuid
            user_report_template.template_name = report_template.name
            user_reports[uuid] = user_report_template
        end
        PDI.save_manager.save_user_data()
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

report_manager.check_report_template_hash = function(session, template)
    local revision = session.dataset_revision_lookup[template.dataset_name]
    return revision ~= nil and session.reports[template.id] ~= nil
        and session.report_template_hash_lookup[template.id]
            == "pdi-audit-1:" .. revision .. ":" .. PDI.utilities.hash(template)
end

report_manager.generate_report = function(session, template, force)
    local manager = PDI.dataset_manager
    local state = manager.publication_state(session)
    local token = {}
    state.reports[template.id] = token
    local dataset, revision
    return PDI.promise.resolved():next(function()
        local dataset_template = manager.get_dataset_template(template.dataset_name)
        if not dataset_template then
            return PDI.promise.rejected("Unknown dataset: " .. tostring(template.dataset_name))
        end
        if not force and manager.check_dataset_template_hash(session, dataset_template)
            and report_manager.check_report_template_hash(session, template) then
            return {session.reports[template.id], true}
        end
        return manager.generate_dataset(session, dataset_template, force):next(function(result)
            dataset = result[1]
            if session.datasets[template.dataset_name] == dataset then
                revision = session.dataset_revision_lookup[template.dataset_name]
            end
            return PDI.coroutine_manager.new(generate_pivot_table_report_coroutine, template, dataset)
        end):next(function(report)
            local published = manager.publication_state(session) == state
                and state.reports[template.id] == token
                and session.datasets[template.dataset_name] == dataset
                and session.dataset_revision_lookup[template.dataset_name] == revision
                and revision ~= nil
            if published then
                local hash = not force
                    and ("pdi-audit-1:" .. revision .. ":" .. PDI.utilities.hash(template)) or nil
                session.reports[template.id] = report
                session.report_template_hash_lookup[template.id] = hash
            end
            return {report, false, published}
        end)
    end)
end



return report_manager