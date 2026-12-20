local name = "mloc_player_buffs_report"
local uptime = {
    name = name,
    report_type = "pivot_table",
    dataset_name = "mloc_dataset_player_buff_uptime",
    columns = {"player"},
    rows = {"source_category", "buff_activity_type", "template_name", "stack_level"},
    filters = {"player ~ nil"},
    values = {{field_name = "uptime", type = "max", label = "mloc_buff_observed_uptime",
        visible = true, format = "percentage"}},
}
local legacy = {
    name = name,
    report_type = "pivot_table",
    dataset_name = "mloc_dataset_player_buffs",
    columns = {"player"},
    rows = {"source_category", "source_name", "event", "template_name"},
    filters = {"player ~ nil"},
    values = {{field_name = "player", type = "count", label = "mloc_buff_events",
        visible = true, format = "number"}},
}
local legacy_labels = {
    ["mloc_buff_events"] = true, ["Buff events"] = true,
    ["状态效果事件"] = true, ["狀態效果事件"] = true,
}

local function same_array(actual, expected)
    if type(actual) ~= "table" or table.size(actual) ~= #expected then return false end
    for i, value in ipairs(expected) do
        if actual[i] ~= value then return false end
    end
    return true
end

local function matches(template, shape, labels, rows)
    local stock_name = template.template_name
    if stock_name == nil then stock_name = template.name end
    if stock_name ~= name or template.filter_function_string ~= nil
        or template.report_type ~= shape.report_type or template.dataset_name ~= shape.dataset_name
        or not same_array(template.columns, shape.columns) or not same_array(template.rows, rows or shape.rows)
        or not same_array(template.filters, shape.filters) then
        return false
    end
    local values = template.values
    if type(values) ~= "table" or table.size(values) ~= 1 then return false end
    local value, expected = values[1], shape.values[1]
    if type(value) ~= "table" or table.size(value) ~= table.size(expected) then return false end
    return value.field_name == expected.field_name and value.type == expected.type
        and value.visible == expected.visible and value.format == expected.format
        and (value.label == expected.label or (labels ~= nil and labels[value.label] == true))
end

local previous_rows = {"template_name", "stack_level"}
local previous_categorized_rows = {"source_category", "template_name", "stack_level"}

return {
    uptime = uptime,
    matches_previous_uptime = function(template)
        return matches(template, uptime, nil, previous_categorized_rows) or matches(template, uptime, nil, previous_rows)
    end,
    legacy = legacy,
    matches_uptime = function(template) return matches(template, uptime) end,
    matches_legacy = function(template) return matches(template, legacy, legacy_labels) end,
}
