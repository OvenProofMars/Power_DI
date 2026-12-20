local mod = get_mod("Power_DI")
local DMF = get_mod("DMF")
local PDI = {}
mod.version = "1.2.3"
mod.cache = {}
PDI.promise = require("scripts/foundation/utilities/promise")
PDI.utilities = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\modules\utilities]])
PDI.save_manager = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\modules\save_manager]])
PDI.coroutine_manager = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\modules\coroutine_manager]])
PDI.api_manager = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\modules\api_manager]])
PDI.session_manager = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\modules\session_manager]])
PDI.datasource_manager = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\modules\datasource_manager]])
PDI.dataset_manager = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\modules\dataset_manager]])
PDI.report_manager = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\modules\report_manager]])
PDI.lookup_manager = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\modules\lookup_manager]])
local ui_manager
if not DEDICATED_SERVER then
    ui_manager = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\modules\ui_manager]])
    PDI.ui_manager = ui_manager
end

local debug = mod:get("debug_mode")
--Function to set debug mode--
PDI.set_debug_mode = function(value)
    debug = value
end
--Function to print certain steps for debugging--
PDI.debug = function(function_name, context)
    if not debug then
       return 
    end
    if type(context) == "table" then
        print("Debug: "..function_name)
        print("----------")
        DMF:dump(context)
        print("----------")
    else
        print("Debug: "..function_name.." ("..tostring(context)..")")
    end
end

local open_ui_on_end_screen = mod:get("open_ui_on_end_screen")
--Function to set the open_ui_on_end_screen settings
PDI.set_open_ui_on_end_screen = function(value)
    open_ui_on_end_screen = value
end

--Setting functions table--
local setting_functions = {
    debug_mode = PDI.set_debug_mode,
    auto_save =  PDI.save_manager.set_auto_save,
    auto_save_interval =  PDI.save_manager.set_auto_save_interval,
    save_timing = PDI.save_manager.set_save_timing,
    coroutine_target_fps = PDI.coroutine_manager.set_target_fps,
    date_format = ui_manager and ui_manager.set_date_format,
    open_ui_on_end_screen = PDI.set_open_ui_on_end_screen
}

--Create main data table--
PDI.data = {}

--Initialize components--
PDI.utilities.init(PDI)
PDI.storage_state = "pending"
PDI.bootstrap_complete = false
PDI.api_manager.init(PDI)
PDI.coroutine_manager.init(PDI)
PDI.datasource_manager.init(PDI)
PDI.dataset_manager.init(PDI)
PDI.report_manager.init(PDI)
PDI.session_manager.init(PDI)
if ui_manager then ui_manager.init(PDI) end
PDI.data.session_data = {info = {session_id = "local"}, datasources = {}}
PDI.session_manager.prepare_session(PDI.data.session_data)
PDI.save_manager.init(PDI):next(function(state)
    if state == "ready" and ui_manager then
        mod:notify(mod:localize("mloc_notification_save_files_loaded"))
    end
end)
PDI.lookup_manager.init(PDI)

mod.get_loaded_session_id = PDI.session_manager.get_loaded_session_id

local archive_windows = {
    GameplayStateInit = true, StateGameScore = true, StateExitToMainMenu = true, StateMainMenu = true,
}
local archive_state, last_mission_id
local function archive_destination()
    if archive_state == "GameplayStateInit" then
        -- Wait for the incoming connection and mission mode, not the outgoing hub connection.
        return PDI.utilities.in_game() and Managers.connection:session_id() or nil
    end
    return archive_state and last_mission_id
end

local function can_save_report_cache()
    return archive_state ~= "GameplayStateInit" and not PDI.utilities.in_game()
        and (not ui_manager or not ui_manager.report_requests_pending())
end

--Main update loop--
function mod.update(dt)
    PDI.datasource_manager.player_buff_uptime_capture.update()
    PDI.save_manager.update(dt)
    PDI.session_manager.archive_abandoned_checkpoints(archive_destination)
    PDI.coroutine_manager.update(dt)
    PDI.session_manager.flush_report_cache(can_save_report_cache)
end

--Trigger for updating settings--
function mod.on_setting_changed(setting_id)
    local new_value = mod:get(setting_id)
    local setting_function = setting_functions[setting_id]
    if setting_function then
        setting_function(new_value)
    end
end

local previous_state_name
local run_owner

-- Triggers for initializing and finalizing a session.
function mod.on_game_state_changed(status, state_name)
    if status == "exit" and state_name == archive_state then archive_state = nil end
    if status == "enter" then
        if archive_windows[state_name] then archive_state = state_name end
        if state_name == "GameplayStateRun" then archive_state, run_owner = nil, nil end
    end
    if state_name == "GameplayStateRun" and status == "enter" and PDI.utilities.in_game() then
        local session = PDI.session_manager.resume_or_create_session()
        run_owner = session
        if session.info.session_id ~= "local" then last_mission_id = session.info.session_id end
        PDI.datasource_manager.activate_hooks()
        mod:enable_all_hooks()
        PDI.datasource_manager.authority_capture.start(session)
        PDI.datasource_manager.client_health_capture.start(session)
        PDI.datasource_manager.player_buff_uptime_capture.start(session)
    elseif state_name == "GameplayStateRun" and status == "exit" then
        PDI.datasource_manager.player_buff_uptime_capture.stop(run_owner)
        PDI.datasource_manager.authority_capture.stop()
        PDI.datasource_manager.client_health_capture.stop()
        if PDI.session_manager.is_recording(run_owner) then
            mod:disable_all_hooks()
            local outcome = run_owner.info.outcome
            if outcome then
                PDI.session_manager.finish_recording(outcome)
            else
                PDI.session_manager.suspend_recording()
            end
        end
    elseif state_name == "StateGameScore" and status == "enter" then
        PDI.datasource_manager.player_buff_uptime_capture.stop(run_owner)
        PDI.datasource_manager.authority_capture.stop()
        PDI.datasource_manager.client_health_capture.stop()
        if PDI.session_manager.is_recording(run_owner) then mod:disable_all_hooks() end
        local mechanism = Managers.mechanism
        local outcome = mechanism and mechanism:end_result()
        PDI.session_manager.finalize_score(outcome, run_owner)
        if open_ui_on_end_screen and ui_manager then
            ui_manager.open_view()
        end
    end
    if previous_state_name == "StateTitle" and state_name == "StateMainMenu" then
        PDI.lookup_manager.add_master_item_lookup_table()
    end
    previous_state_name = state_name
end

mod:hook_safe(CLASS.GameModeManager, "_set_end_conditions_met", function(self, outcome)
    PDI.session_manager.record_outcome(outcome)
    if outcome ~= nil and PDI.session_manager.is_recording(run_owner) then
        PDI.datasource_manager.player_buff_uptime_capture.stop(run_owner)
    end
end)

--Toggle the PDI UI--
function mod.open_pdi_view()
    if ui_manager then ui_manager.toggle_view() end
end

--Dump data for debugging--
function mod.debug_dump()
    local datetime_string = os.date('%d_%m_%y_%H_%M_%S')
    local filename = "PDI_data_dump_"..datetime_string
    PDI.utilities.dump(PDI.data, filename)
    DMF:dtf(PDI.data, "PDI_data_dump_"..datetime_string, 20)
    mod:notify(mod:localize("mloc_notification_data_dup_successful"))
end
--Function to clear all user report templates--
function mod.clear_user_reports()
    if not PDI.bootstrap_complete then return end
    local user_reports = PDI.data.save_data.report_templates
    if user_reports then
        for key in pairs(user_reports) do user_reports[key] = nil end
    end
    PDI.save_manager.save_user_data()
    :next(
        function()
            mod:notify(mod:localize("mloc_notification_user_reports_cleared"))
        end
    )
end

--Function to toggle forcing report generation, avoiding cache
function mod.toggle_force_report_generation()
    if not ui_manager then return end
    local new_state = ui_manager.toggle_force_report_generation()
    local state_string = new_state and "mloc_enabled" or "mloc_disabled"
    mod:notify(mod:localize("mloc_notification_toggle_force_report_generation").." "..mod:localize(state_string))
end


--Testing functions--
function mod.testing()
end
function mod.testing2()
end
