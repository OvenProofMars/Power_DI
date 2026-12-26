local mod = get_mod("Power_DI")
local stock_buff_report = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\modules\stock_buff_report]])

local report_templates

--Report templates--
report_templates = {
    player_attack_report = {
        name = "mloc_attack_report",
        dataset_name = "mloc_dataset_attack_reports",
        report_type = "pivot_table",
        columns = {"attacker_player"},
        rows = {"damage_category", "defender_type", "defender_class"},
        values = {
            {
                field_name = "estimated_health_damage",
                type = "sum",
                label = "mloc_damage",
                visible = true,
                format = "number"
            },
            {
                field_name = "killed",
                type = "sum",
                label = mod:localize("mloc_kills"),
                visible = true,
                format = "number"
            },
            {
                field_name = "reported_hit",
                type = "sum",
                label = "hit_count",
                visible = false,
                format = "none"
            },
            {
                field_name = "reported_critical_hit",
                type = "sum",
                label = "critical_hit_sum",
                visible = false,
                format = "none"
            },
            {
                field_name = "reported_weakspot_hit",
                type = "sum",
                label = "weakspot_hit_sum",
                visible = false,
                format = "none"
            },
            {
                type = "calculated_field",
                label = mod:localize("mloc_crit_percent"),
                visible = true,
                format = "percentage",
                function_string = "critical_hit_sum/hit_count"
            },
            {
                type = "calculated_field",
                label = mod:localize("mloc_weakspot_percent"),
                visible = true,
                format = "percentage",
                function_string = "weakspot_hit_sum/hit_count"
            },
        },
        filters = {
            "arg1.attacker_player ~ nil and (arg1.damage > 0 or arg1.killed = 1"
                .. " or (arg1.estimated_health_damage ~ nil and arg1.estimated_health_damage > 0))"
        },
    },
    player_defense_report = {
        name = "mloc_defense_report",
        dataset_name = "mloc_dataset_attack_reports",
        report_type = "pivot_table",
        columns = {"defender_player"},
        rows = {"defender_state_category", "defender_state", "attacker_type", "attacker_class"},
        values = {
            {
                field_name = "damage",
                type = "sum",
                label = "mloc_reported_damage",
                visible = true,
                format = "number"
            },
        },
        filters = {
            "arg1.defender_player ~ nil and (arg1.damage > 0 or arg1.killed = 1 or (arg1.estimated_health_damage ~ nil and arg1.estimated_health_damage > 0))"
        },
    },
    player_shots_blocked_report = {
        name = "mloc_player_shots_blocked_report",
        dataset_name = "mloc_dataset_attack_reports",
        report_type = "pivot_table",
        columns = {"defender_player"},
        rows = {"attacker_name"},
        values = {
            {
                field_name = "defender_name",
                type = "count",
                label = "mloc_player_shots_blocked",
                visible = true,
                format = "number"
            },
        },
        filters = {
            "arg1.attack_result = \"friendly_fire\" and arg1.damage = 0 and arg1.attack_type = \"ranged\""
                .. " and arg1.defender_name ~ nil and arg1.defender_player ~ nil"
                .. " and arg1.attacker_player ~ nil and arg1.attacker_player ~ arg1.defender_player"
        },
    },
    player_status_report = {
        name = "mloc_player_status_report",
        dataset_name = "mloc_dataset_player_status", 
        report_type = "pivot_table",
        columns = {"player"},
        rows = {"state_category", "state_name"},
        values = {
            {field_name = "observed_state_seconds", type = "sum", label = "mloc_observed_state_time",
                visible = true, format = "duration"},
            {field_name = "state_entries", type = "sum", label = "state_entries", visible = true, format = "number"},
        },
        filters = {'arg1.player ~ nil and arg1.state_name ~ nil and arg1.state_name ~ "" and arg1.state_name ~ "dummy"'},
    },
    player_interactions_report = {
        name = "mloc_player_interactions_report",
        dataset_name = "mloc_dataset_player_interactions",
        report_type = "pivot_table",
        columns = {"interactor_player"},
        rows = {"interaction_category", "interaction_type", "interactee_name"},
        values = {
            {
                field_name = "interaction_type",
                type = "count",
                label = "mloc_successful_interactions",
                visible = true,
                format = "number"
            },
        },
        filters = {
            "event = \"interaction_stopped\" and result = \"success\" and interaction_type ~ \"default\" and interactor_player ~ nil"
        },
    },
    player_tagging_report = {
        name = "mloc_player_tagging_report",
        dataset_name = "mloc_dataset_tagging",
        report_type = "pivot_table",
        columns = {"player"},
        rows = {"target_kind", "tag_type", "target_type", "target_class", "target_name"},
        values = {
            {field_name = "tags_placed", type = "sum", label = "tags_placed", visible = true, format = "number"},
            {field_name = "tag_replies_received", type = "sum", label = "tag_replies_received", visible = true, format = "number"},
        },
        filters = {"arg1.player ~ nil and (arg1.tags_placed = 1 or arg1.tag_replies_received = 1)"},
    },
    player_suppression_report = {
        name = "mloc_player_suppression_report",
        dataset_name = "mloc_dataset_player_supression",
        report_type = "pivot_table",
        columns = {"player"},
        rows = {"suppression_severity"},
        values = {
            {
                field_name = "player",
                type = "count",
                label = "mloc_observed_suppression",
                visible = true,
                format = "number"
            },
        },
        filters = {"player ~ nil"},
    },
    player_blocked_report = {
        name = "mloc_player_blocked_report",
        dataset_name = "mloc_dataset_blocked_attacks",
        report_type = "pivot_table",
        columns = {"player"},
        rows = {"block_outcome", "attack_type", "enemy_type", "enemy_class", "enemy_name"},
        values = {
            {
                field_name = "player",
                type = "count",
                label = "mloc_blocked_attacks",
                visible = true,
                format = "number"
            },
        },
        filters = {"player ~ nil"},
    },
    player_slots_report = {
        name = "mloc_player_slots_report",
        dataset_name = "mloc_dataset_slot_events",
        report_type = "pivot_table",
        columns = {"player"},
        rows = {"slot_name"},
        values = {
            {field_name = "slot_changes", type = "sum", label = "mloc_slot_changes", visible = true, format = "number"},
            {field_name = "observed_slot_seconds", type = "sum", label = "mloc_observed_slot_time",
                visible = true, format = "duration"},
        },
        filters = {"arg1.player ~ nil and arg1.slot_changes ~ nil"},
    },
    player_abilities_report = {
        name = "mloc_player_abilities_report",
        dataset_name = "mloc_dataset_player_ability_preview",
        report_type = "pivot_table",
        columns = {"player"},
        rows = {"ability_type", "ability_name", "use_variant"},
        values = {
            {field_name = "observed_uses", type = "sum", label = "mloc_ability_observed_uses", visible = true, format = "number"},
            {field_name = "legacy_ability_events", type = "sum", label = "mloc_ability_legacy_events", visible = true, format = "number"},
        },
        filters = {"arg1.player ~ nil"},
    },
    player_buffs_report = stock_buff_report.uptime,
}

return report_templates