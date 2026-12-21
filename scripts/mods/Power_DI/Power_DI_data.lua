local mod = get_mod("Power_DI")

local dev_mode = false

local mod_settings_data = {
	name = "Power DI",
	description = mod:localize("mod_description"),
	is_togglable = false,
    allow_rehooking = true,
	options = {
        widgets = {
            {
                setting_id = "open_pdi_view",
                title = "open_pdi_view_title",
                tooltip = "open_pdi_view_tooltip",
                type = "keybind",
                default_value = {},
                keybind_trigger = "pressed",
                keybind_type = "function_call",
                function_name = "open_pdi_view"
            },
            {
                setting_id = "debug_dump",
                title = "debug_dump_title",
                tooltip = "debug_dump_tooltip",
                type = "keybind",
                default_value = {},
                keybind_trigger = "pressed",
                keybind_type = "function_call",
                function_name = "debug_dump"
            },
            {
                setting_id = "toggle_force_report_generation",
                title = "toggle_force_report_generation_title",
                tooltip = "toggle_force_report_generation_tooltip",
                type = "keybind",
                default_value = {},
                keybind_trigger = "pressed",
                keybind_type = "function_call",
                function_name = "toggle_force_report_generation"
            },
            {
                setting_id = "clear_user_reports",
                title = "clear_user_reports_title",
                tooltip = "clear_user_reports_tooltip",
                type = "keybind",
                default_value = {},
                keybind_trigger = "pressed",
                keybind_type = "function_call",
                function_name = "clear_user_reports"
            },
            {
                setting_id = "open_ui_on_end_screen",
                title = "open_ui_on_end_screen_title",
                tooltip = "open_ui_on_end_screen_tooltip",
                type = "checkbox",
                default_value = true,
            },
            {
                setting_id = "auto_expand_report",
                title = "auto_expand_report_title",
                tooltip = "auto_expand_report_tooltip",
                type = "dropdown",
                options = {
                    {text = "mloc_disabled", value = "disabled"},
                    {text = "auto_expand_report_single", value = "single"},
                    {text = "auto_expand_report_all", value = "all"},
                },
                default_value = "single",
            },
            {
                setting_id = "auto_save",
                title = "auto_save_title",
                tooltip = "auto_save_tooltip",
                type = "checkbox",
                default_value = true,
                sub_widgets = 
                {
                    {
                        setting_id = "auto_save_interval",
                        title = "auto_save_interval_title",
                        tooltip = "auto_save_interval_tooltip",
                        type = "numeric",
                        default_value = 60,
                        range = {10, 120},
                        unit_text = "seconds",
                        decimals_number = 0
                    }
                }
            },
            {
                setting_id = "coroutine_target_fps",
                title = "coroutine_target_fps_title",
                tooltip = "coroutine_target_fps_tooltip",
                type = "numeric",
                default_value = 0,
                range = {0, 240},
                unit_text = "FPS",
                decimals_number = 0,
            },
            {
                setting_id = "save_timing",
                title = "save_timing_title",
                tooltip = "save_timing_tooltip",
                type = "checkbox",
                default_value = false,
            },
            {
                setting_id = "report_timing",
                title = "report_timing_title",
                tooltip = "report_timing_tooltip",
                type = "checkbox",
                default_value = false,
            },
            {
                setting_id = "date_format",
                title = "date_format_title",
                tooltip = "date_format_tooltip",
                type = "dropdown",
                options = {
                    {text = "DD_MM_YYYY",   value = "%d/%m/%Y"},
                    {text = "MM_DD_YYYY",   value = "%m/%d/%Y"},
                    {text = "YYYY_MM_DD",   value = "%Y/%m/%d"},
                  },
                default_value = "%d/%m/%Y",
            },
            {
                setting_id = "debug_mode",
                title = "debug_mode_title",
                tooltip = "debug_mode_tooltip",
                type = "checkbox",
                default_value = false,
            },
            {
                setting_id = "client_health_diagnostic",
                title = "client_health_diagnostic_title",
                tooltip = "client_health_diagnostic_tooltip",
                type = "checkbox",
                default_value = false,
            },
		}
	}
}

local test_functions_keybind_widget_definitions = {
    {
        setting_id = "testing",
        title = "testing_title",
        tooltip = "testing_tooltip",
        type = "keybind",
        default_value = {},
        keybind_trigger = "pressed",
        keybind_type = "function_call",
        function_name = "testing"
    },
    {
        setting_id = "testing2",
        title = "testing_title",
        tooltip = "testing_tooltip",
        type = "keybind",
        default_value = {},
        keybind_trigger = "pressed",
        keybind_type = "function_call",
        function_name = "testing2"
    }
}

if dev_mode then
    local widget_definitions = mod_settings_data.options.widgets
    for _, widget_definition in ipairs(test_functions_keybind_widget_definitions) do
        widget_definitions[#widget_definitions+1] = widget_definition
    end
    
end

return mod_settings_data