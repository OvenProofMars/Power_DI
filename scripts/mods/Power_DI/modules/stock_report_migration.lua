local mod = get_mod("Power_DI")
local stock_buff_report = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\modules\stock_buff_report]])

-- Legacy predicates and measures are saved as display strings, not localization keys.
local labels = {
    {player = "Player", charge = "Charge used", damage = "Damage", received = "Damage received",
        kills = "Kills", crit = "Crit percent", weakspot = "Weakspot percent", blocks = "Blocked attacks", states = "States"},
    {player = "玩家", charge = "消耗使用次数", damage = "伤害", received = "受到伤害",
        kills = "击杀", crit = "暴击百分比", weakspot = "弱点百分比", blocks = "格挡攻击", states = "状态"},
    {player = "玩家", charge = "使用技能次數", damage = "傷害", received = "受到的傷害",
        kills = "擊殺", crit = "暴擊百分比", weakspot = "弱點百分比", blocks = "格擋攻擊", states = "狀態"},
}

local attack_values = {
    {field_name = "health_damage", type = "sum", label_key = "damage", visible = true, format = "number"},
    {field_name = "killed", type = "sum", label_key = "kills", visible = true, format = "number"},
    {field_name = "damage_profile_name", type = "count", label = "hit_count", visible = false, format = "none"},
    {field_name = "critical_hit", type = "sum", label = "critical_hit_sum", visible = false, format = "none"},
    {field_name = "weakspot_hit", type = "sum", label = "weakspot_hit_sum", visible = false, format = "none"},
    {type = "calculated_field", label_key = "crit", visible = true, format = "percentage", function_string = "critical_hit_sum/hit_count"},
    {type = "calculated_field", label_key = "weakspot", visible = true, format = "percentage", function_string = "weakspot_hit_sum/hit_count"},
}
-- P1 already used raw-key predicates and separate reported / confirmed values.
local p1_attack_values = {
    {field_name = "damage", type = "sum", label = "mloc_reported_damage", visible = true, format = "number"},
    {field_name = "health_damage", type = "sum", label = "mloc_confirmed_hp_loss", visible = true, format = "number"},
    {field_name = "killed", type = "sum", label_key = "kills", visible = true, format = "number"},
    {field_name = "reported_hit", type = "sum", label = "hit_count", visible = false, format = "none"},
    {field_name = "reported_critical_hit", type = "sum", label = "critical_hit_sum", visible = false, format = "none"},
    {field_name = "reported_weakspot_hit", type = "sum", label = "weakspot_hit_sum", visible = false, format = "none"},
    {type = "calculated_field", label_key = "crit", visible = true, format = "percentage", function_string = "critical_hit_sum/hit_count"},
    {type = "calculated_field", label_key = "weakspot", visible = true, format = "percentage", function_string = "weakspot_hit_sum/hit_count"},
}
local previous_attack_filter = "arg1.attacker_player ~ nil and (arg1.damage > 0 or arg1.killed = 1"
    .. " or (arg1.health_damage ~ nil and arg1.health_damage > 0))"
local previous_defense_filter = "arg1.defender_player ~ nil and (arg1.damage > 0 or arg1.killed = 1"
    .. " or (arg1.health_damage ~ nil and arg1.health_damage > 0))"
local defense_values = {
    {field_name = "health_damage", type = "sum", label_key = "received", visible = true, format = "number"},
}
local legacy = {
    mloc_attack_report = {key = "player_attack_report", label = "player", values = attack_values,
        predicate = 'attacker_type = "%s" and damage > 0 and attacker_player ~ nil and defender_type ~ nil'},
    mloc_defense_report = {key = "player_defense_report", label = "player", values = defense_values,
        predicate = 'defender_type = "%s" and damage>0 and attacker_class ~ nil and defender_player ~ nil'},
}

local function stock_values(values, expected, dictionary)
    if type(values) ~= "table" or table.size(values) ~= #expected then return false end
    for i, shape in ipairs(expected) do
        local value = values[i]
        if type(value) ~= "table" or table.size(value) ~= table.size(shape) then return false end
        for key, expected_value in pairs(shape) do
            if key == "label_key" then
                if value.label ~= dictionary[expected_value] then return false end
            elseif value[key] ~= expected_value then
                return false
            end
        end
    end
    return true
end

local previous_defense_values = {p1_attack_values[1], p1_attack_values[2]}

local function matches_old_defense_layout(report)
    local rows, columns = report.rows, report.columns
    if type(rows) ~= "table" or type(columns) ~= "table"
        or table.size(columns) ~= 1 or columns[1] ~= "defender_player" then return false end
    local old = table.size(rows) == 2 and rows[1] == "attacker_type" and rows[2] == "attacker_class"
    local state = table.size(rows) == 4 and rows[1] == "defender_state_source" and rows[2] == "defender_state"
        and rows[3] == "attacker_type" and rows[4] == "attacker_class"
    return (old or state) and stock_values(report.values, previous_defense_values)
end

local previous_block_values = {
    {field_name = "player", type = "count", label_key = "blocks", visible = true, format = "number"},
}

local function matches_old_block_layout(report, builtin)
    local columns, rows = report.columns, report.rows
    if type(columns) ~= "table" or table.size(columns) ~= 1 or columns[1] ~= "player"
        or type(rows) ~= "table" or table.size(rows) ~= 3
        or rows[1] ~= "enemy_type" or rows[2] ~= "enemy_class" or rows[3] ~= "enemy_name" then return false end
    if stock_values(report.values, builtin.values) then return true end
    for _, dictionary in ipairs(labels) do
        if stock_values(report.values, previous_block_values, dictionary) then return true end
    end
    return false
end

local previous_status_values = {
    {field_name = "state_name", type = "count", label_key = "states", visible = true, format = "number"},
}

local function matches_old_status_layout(report)
    local columns, rows = report.columns, report.rows
    if type(columns) ~= "table" or table.size(columns) ~= 1 or columns[1] ~= "player"
        or type(rows) ~= "table" or table.size(rows) ~= 2
        or rows[1] ~= "state_category" or rows[2] ~= "state_name" then return false end
    for _, dictionary in ipairs(labels) do
        if stock_values(report.values, previous_status_values, dictionary) then return true end
    end
    return stock_values(report.values, previous_status_values, {states = "mloc_states"})
end

local previous_interaction_values = {
    {field_name = "interaction_type", type = "count", label_key = "interactions", visible = true, format = "number"},
}
local interaction_labels = {"Interactions", "交互", "互動", "mloc_interactions"}

local function matches_old_interaction_layout(report)
    local columns, rows = report.columns, report.rows
    if type(columns) ~= "table" or table.size(columns) ~= 1 or columns[1] ~= "interactor_player"
        or type(rows) ~= "table" or table.size(rows) ~= 2
        or rows[1] ~= "interaction_type" or rows[2] ~= "interactee_name" then return false end
    for _, label in ipairs(interaction_labels) do
        if stock_values(report.values, previous_interaction_values, {interactions = label}) then return true end
    end
    return false
end

local previous_tag_values = {
    {field_name = "target_name", type = "count", label_key = "tags", visible = true, format = "number"},
}
local tag_labels = {"Total tags", "总标记", "總標記次數", "mloc_total_tags"}

local function matches_old_tag_layout(report)
    local columns, rows = report.columns, report.rows
    if type(columns) ~= "table" or table.size(columns) ~= 1 or columns[1] ~= "player"
        or type(rows) ~= "table" or table.size(rows) ~= 4
        or rows[1] ~= "tag_type" or rows[2] ~= "target_type"
        or rows[3] ~= "target_class" or rows[4] ~= "target_name" then return false end
    for _, label in ipairs(tag_labels) do
        if stock_values(report.values, previous_tag_values, {tags = label}) then return true end
    end
    return false
end

local previous_suppression_values = {
    {field_name = "player", type = "count", label_key = "suppression", visible = true, format = "number"},
}
local suppression_labels = {"Suppression", "压制", "壓制", "mloc_suppression"}

local function matches_old_suppression_layout(report)
    local columns, rows = report.columns, report.rows
    if type(columns) ~= "table" or table.size(columns) ~= 1 or columns[1] ~= "player"
        or type(rows) ~= "table" then return false end
    if table.size(rows) == 2 and rows[1] == "suppression_severity" and rows[2] == "suppression_source" then
        return stock_values(report.values, previous_suppression_values, {suppression = "mloc_observed_suppression"})
    end
    if table.size(rows) ~= 1 or rows[1] ~= "suppression_type" then return false end
    for _, label in ipairs(suppression_labels) do
        if stock_values(report.values, previous_suppression_values, {suppression = label}) then return true end
    end
    return false
end

local previous_slot_values = {
    {field_name = "player", type = "count", label_key = "changes", visible = true, format = "number"},
}
local slot_labels = {"Slot changes", "装备栏切换", "裝備欄切換", "mloc_slot_changes"}

local function matches_old_slot_layout(report)
    local columns, rows = report.columns, report.rows
    if type(columns) ~= "table" or table.size(columns) ~= 1 or columns[1] ~= "player"
        or type(rows) ~= "table" or table.size(rows) ~= 2
        or rows[1] ~= "slot_name" or rows[2] ~= "event" then return false end
    for _, label in ipairs(slot_labels) do
        if stock_values(report.values, previous_slot_values, {changes = label}) then return true end
    end
    return false
end

local experimental_ability_filter = "arg1.player ~ nil and (arg1.observed_casts ~ nil or arg1.observed_charge_drops ~ nil or arg1.legacy_ability_events ~ nil)"
local experimental_ability_values = {
    {field_name = "observed_casts", type = "sum", label = "observed_casts", visible = true, format = "number"},
    {field_name = "charges_spent", type = "sum", label = "charges_spent", visible = true, format = "number"},
    {field_name = "observed_charge_drops", type = "sum", label = "observed_charge_drops", visible = true,
        format = "number", omit_when_unavailable = true},
    {field_name = "legacy_ability_events", type = "sum", label = "legacy_ability_events", visible = true,
        format = "number", omit_when_unavailable = true},
}

local function matches_experimental_ability_layout(report)
    local columns, rows = report.columns, report.rows
    return type(columns) == "table" and table.size(columns) == 1 and columns[1] == "player"
        and type(rows) == "table" and table.size(rows) == 2 and rows[1] == "ability_type" and rows[2] == "ability_name"
        and stock_values(report.values, experimental_ability_values)
end

local previous_shot_titles = {
    ["Player shots blocked report"] = true, ["玩家射击受阻报告"] = true, ["玩家射擊阻擋報告"] = true,
}
local previous_shot_labels = {"Player shots blocked", "玩家射击受阻", "玩家射擊受阻"}
local previous_shot_values = {
    {field_name = "defender_name", type = "count", label_key = "contacts", visible = true, format = "number"},
}

local function matches_stock_filter(report, builtin, expected)
    local filters = report.filters
    return report.template_name == builtin.name and report.filter_function_string == nil
        and report.report_type == builtin.report_type and report.dataset_name == builtin.dataset_name
        and type(filters) == "table" and table.size(filters) == 1 and filters[1] == expected
end

local legacy_abilities = {
    name = "mloc_player_abilities_report", dataset_name = "mloc_dataset_player_abilities", report_type = "pivot_table",
}
local previous_ability_values = {
    {field_name = "player", type = "count", label_key = "uses", visible = true, format = "number"},
}
local previous_ability_predicate = 'arg1.event_type = "mloc_ability_charge_used" and arg1.player ~ nil'
local ability_labels = {"Player abilities", "玩家技能", "mloc_player_abilities"}
local default_ability_titles = {
    ["Player abilities report"] = true, ["玩家技能报告"] = true, ["玩家技能報告"] = true,
    mloc_player_abilities_report = true,
}
local default_preview_titles = {
    ["Player Abilities (Preview)"] = true, ["玩家技能（预览）"] = true, ["玩家技能（預覽）"] = true,
    mloc_player_abilities_preview = true,
}

local function same_fields(actual, expected)
    if type(actual) ~= "table" or table.size(actual) ~= #expected then return false end
    for i, field in ipairs(expected) do
        if actual[i] ~= field then return false end
    end
    return true
end

local function matches_old_abilities(report, builtin)
    if matches_stock_filter(report, legacy_abilities, experimental_ability_filter)
        and matches_experimental_ability_layout(report) then return true end
    if not same_fields(report.columns, builtin.columns) or not same_fields(report.rows, {"ability_type"}) then return false end
    local predicate = matches_stock_filter(report, legacy_abilities, previous_ability_predicate)
    if not predicate then
        for _, dictionary in ipairs(labels) do
            if matches_stock_filter(report, legacy_abilities, ('event_type = "%s" and player ~ nil'):format(dictionary.charge)) then
                predicate = true
                break
            end
        end
    end
    if not predicate then return false end
    for _, label in ipairs(ability_labels) do
        if stock_values(report.values, previous_ability_values, {uses = label}) then return true end
    end
    return false
end

local function migrate_abilities(saved, builtin, clone)
    local changed, has_default, redundant = false, false, {}
    local previous_values = {builtin.values[1],
        {field_name = "charges_spent", type = "sum", label = "mloc_ability_charges_spent", visible = false, format = "number"},
        builtin.values[2]}
    for id, report in pairs(saved) do
        local was_preview = report.template_name == "mloc_player_abilities_preview" and report.dataset_name == builtin.dataset_name
        if was_preview then report.template_name = builtin.name end
        if matches_stock_filter(report, builtin, builtin.filters[1])
            and same_fields(report.columns, builtin.columns) and same_fields(report.rows, builtin.rows)
            and stock_values(report.values, previous_values) then
            report.values = clone(builtin.values)
            changed = true
        end
        if was_preview then
            if default_preview_titles[report.name] then
                report.name = mod:localize(builtin.name)
                if matches_stock_filter(report, builtin, builtin.filters[1])
                    and same_fields(report.columns, builtin.columns) and same_fields(report.rows, builtin.rows)
                    and stock_values(report.values, builtin.values) then
                    redundant[#redundant + 1] = id
                end
            end
            changed = true
        elseif matches_old_abilities(report, builtin) then
            report.dataset_name = builtin.dataset_name
            report.rows, report.values, report.filters = clone(builtin.rows), clone(builtin.values), clone(builtin.filters)
            has_default = has_default or default_ability_titles[report.name]
            changed = true
        end
    end
    if has_default then
        for _, id in ipairs(redundant) do saved[id] = nil end
    end
    return changed
end

return function(saved, builtins, clone)
    local changed = migrate_abilities(saved, builtins.player_abilities_report, clone)
    local attack = builtins.player_attack_report
    local defense = builtins.player_defense_report
    local shots_blocked = builtins.player_shots_blocked_report
    local blocked = builtins.player_blocked_report
    local status = builtins.player_status_report
    local interactions = builtins.player_interactions_report
    local tagging = builtins.player_tagging_report
    local suppression = builtins.player_suppression_report
    local slots = builtins.player_slots_report
    for _, report in pairs(saved) do
        if stock_buff_report.matches_legacy(report) then
            local uptime = stock_buff_report.uptime
            report.dataset_name = uptime.dataset_name
            report.rows, report.columns = clone(uptime.rows), clone(uptime.columns)
            report.values, report.filters = clone(uptime.values), clone(uptime.filters)
            changed = true
        elseif stock_buff_report.matches_previous_uptime(report) then
            report.rows = clone(stock_buff_report.uptime.rows)
            changed = true
        end
        local spec = legacy[report.template_name]
        local filters = report.filters
        local is_attack = report.template_name == "mloc_attack_report"
        if matches_stock_filter(report, attack, previous_attack_filter) then
            report.filters = clone(attack.filters)
            changed = true
        end
        if matches_stock_filter(report, defense, previous_defense_filter) then
            report.filters = clone(defense.filters)
            changed = true
        end
        if report.stock_hp_loss_migration ~= 1 and matches_stock_filter(report, attack, attack.filters[1]) then
            for _, dictionary in ipairs(labels) do
                if stock_values(report.values, p1_attack_values, dictionary) then
                    report.values = clone(attack.values)
                    report.stock_hp_loss_migration = 1
                    changed = true
                    break
                end
            end
        end
        if matches_stock_filter(report, shots_blocked, 'attack_result = "friendly_fire" and damage = 0 and defender_name ~ nil') then
            report.filters = clone(shots_blocked.filters)
            changed = true
        end
        if report.template_name == shots_blocked.name and report.dataset_name == shots_blocked.dataset_name then
            if previous_shot_titles[report.name] then
                report.name = mod:localize(shots_blocked.name)
                changed = true
            end
            for _, label in ipairs(previous_shot_labels) do
                if stock_values(report.values, previous_shot_values, {contacts = label}) then
                    report.values = clone(shots_blocked.values)
                    changed = true
                    break
                end
            end
        end
        if spec and report.filter_function_string == nil and report.stock_filter_migration ~= 1
            and type(filters) == "table" and type(filters[1]) == "string" and table.size(filters) == 1 then
            local builtin = builtins[spec.key]
            if report.dataset_name == builtin.dataset_name then
                for _, dictionary in ipairs(labels) do
                    if filters[1] == spec.predicate:format(dictionary[spec.label]) then
                        report.filters = clone(builtin.filters)
                        report.stock_filter_migration = 1
                        changed = true
                        if spec.values and (not is_attack or report.stock_hp_loss_migration ~= 1) then
                            for _, value_dictionary in ipairs(labels) do
                                if stock_values(report.values, spec.values, value_dictionary) then
                                    report.values = clone(builtin.values)
                                    if is_attack then report.stock_hp_loss_migration = 1 end
                                    break
                                end
                            end
                        end
                        break
                    end
                end
            end
        end
        if matches_stock_filter(report, defense, defense.filters[1]) and matches_old_defense_layout(report) then
            report.rows, report.values = clone(defense.rows), clone(defense.values)
            changed = true
        end
        if matches_stock_filter(report, blocked, blocked.filters[1]) and matches_old_block_layout(report, blocked) then
            report.rows, report.values = clone(blocked.rows), clone(blocked.values)
            changed = true
        end
        if matches_stock_filter(report, status, "player ~ nil") and matches_old_status_layout(report) then
            report.values, report.filters = clone(status.values), clone(status.filters)
            changed = true
        end
        if matches_stock_filter(report, interactions, interactions.filters[1]) and matches_old_interaction_layout(report) then
            report.rows, report.values = clone(interactions.rows), clone(interactions.values)
            changed = true
        end
        if matches_stock_filter(report, tagging, 'event = "set smart tag" and player ~ nil') and matches_old_tag_layout(report) then
            report.rows, report.values, report.filters = clone(tagging.rows), clone(tagging.values), clone(tagging.filters)
            changed = true
        end
        if matches_stock_filter(report, suppression, suppression.filters[1]) and matches_old_suppression_layout(report) then
            report.rows, report.values = clone(suppression.rows), clone(suppression.values)
            changed = true
        end
        if matches_stock_filter(report, slots, "player ~ nil") and matches_old_slot_layout(report) then
            report.rows, report.values, report.filters = clone(slots.rows), clone(slots.values), clone(slots.filters)
            changed = true
        end
    end
    return changed
end
