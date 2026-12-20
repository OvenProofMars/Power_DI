-- Dumb game-side view, input and rendering boundary. Widget passes and callbacks come from PDI.
local function init(fixture)
    local engine = {input = {}, renderer_count = 0, opens = 0, closes = 0, visible = {}, drawn = {}}
    local widgets, grids = {}, {}
    local function noop() end
    local function clone(value) return get_mod("DMF").deepcopy(value) end
    local function provide(name, implementation) package.loaded[name] = implementation end
    local function style(extra)
        local result = {size = {100, 25}, size_addition = {0, 0}, offset = {0, 0, 0},
            color = {255, 255, 255, 255}, text_color = {255, 255, 255, 255}, font_size = 16}
        for k, v in pairs(extra or {}) do result[k] = clone(v) end
        return result
    end
    local function content_for(widget, pass)
        local content = pass.content_id and widget.content[pass.content_id] or widget.content
        if content ~= widget.content then content.parent = widget.content end
        local pass_style = widget.style[pass.style_id]
        pass_style.parent = widget.style
        return content, pass_style
    end
    local UIWidget = {}
    function UIWidget.create_definition(passes, scenegraph_id, overrides, size)
        local result = {passes = {}, content = clone(overrides or {}), style = {}, scenegraph_id = scenegraph_id, size = size}
        for index, template in ipairs(passes) do
            local pass = table.clone(template)
            if pass.content and not pass.content_id then pass.content_id = "content_id_" .. index end
            pass.style_id = pass.style_id or "style_id_" .. index
            result.style[pass.style_id] = style(pass.style)
            local pass_content = result.content
            if pass.content_id then
                pass_content = clone(pass.content or pass_content[pass.content_id] or {})
                result.content[pass.content_id] = pass_content
            end
            if pass.value ~= nil then
                pass.value_id = pass.value_id or "value_id_" .. index
                pass_content[pass.value_id] = clone(pass.value)
            end
            result.passes[index] = pass
        end
        return result
    end
    function UIWidget.init(name, definition)
        local widget = {name = name, visible = true, content = definition.content, style = definition.style,
            passes = definition.passes, offset = {0, 0, 0}, scenegraph_id = definition.scenegraph_id}
        widget.content.size = definition.size
        widgets[name] = widget
        return widget
    end
    function UIWidget.draw(widget)
        if widget.content.visible == false then return end
        engine.visible[widget.name] = widget
        engine.drawn[widget] = true
        for _, pass in ipairs(widget.passes) do
            local content, pass_style = content_for(widget, pass)
            if pass.pass_type == "text" and pass.change_function
                and (not pass.visibility_function or pass.visibility_function(content, pass_style)) then
                pass.change_function(content, pass_style)
            end
        end
    end
    provide("scripts/managers/ui/ui_widget", UIWidget)

    local grid = {}
    function grid:assign_scrollbar(widget) self._scrollbar_widget = widget end
    function grid:update() end
    function grid:force_update_list_size() end
    function grid:is_widget_visible(widget) return widget.name ~= engine.hidden_widget end
    function grid:get_scrollbar_percentage_by_index() return 0 end
    function grid:selected_grid_index() return self.index end
    function grid:set_scrollbar_progress(value) self.scroll_progress = value end
    function grid:scrollbar_progress() return self.scroll_progress or 0 end
    function grid:select_grid_index(index)
        local previous = self._widgets[self.index]
        if previous and previous.content.hotspot then previous.content.hotspot.is_selected = false end
        self.index = index
        local widget = self._widgets[index]
        local hotspot = widget and widget.content.hotspot
        if hotspot then
            hotspot.is_selected = true
            if hotspot.selected_callback then hotspot.selected_callback() end
        end
    end
    local UIWidgetGrid = {}
    function UIWidgetGrid:new(items, _, scenegraph, id)
        local area = scenegraph[id].size
        local result = setmetatable({_widgets = items, _scenegraph = scenegraph,
            _area_size = area, _total_grid_length = area[1]}, {__index = grid})
        grids[id] = result
        return result
    end
    provide("scripts/ui/widget_logic/ui_widget_grid", UIWidgetGrid)
    provide("scripts/managers/ui/ui_scenegraph", {init_scenegraph = function(definition)
        local scenegraph = clone(definition)
        for _, node in pairs(scenegraph) do
            node.position = node.position or {0, 0, 0}
            node.position[3] = node.position[3] or 0
            node.world_position = clone(node.position)
        end
        return scenegraph
    end, update_scenegraph = noop})

    local function text_size(_, text, _, font_size)
        local length = 0
        for line in (text or ""):gmatch("[^\n]+") do length = math.max(length, #line) end
        local width = length * (font_size or 16) / 2
        return width, font_size or 16, 0, {width, 0}
    end
    provide("scripts/managers/ui/ui_renderer", {begin_pass = noop, end_pass = noop, text_size = text_size,
        text_height = function() return 16 end, word_wrap = function(_, text) return {text} end})
    provide("scripts/managers/ui/ui_animation", {init = function() return {} end})
    provide("scripts/settings/ui/ui_sound_events", {})
    provide("scripts/utilities/world_render", {enable_world_fullscreen_blur = noop, disable_world_fullscreen_blur = noop})
    provide("scripts/foundation/utilities/script_world", {destroy_viewport = noop})
    provide("scripts/managers/data_service/services/social/player_info", {})
    provide("scripts/settings/circumstance/circumstance_templates", {})
    provide("scripts/settings/archetype/archetypes/broker_archetype", {})
    provide("scripts/settings/wwise_game_sync/wwise_game_sync_settings", {state_groups = {options = {ingame_menu = "ingame_menu"}}})
    local scrollbar = {}
    for i = 1, 8 do scrollbar[i] = {pass_type = "rect", style = {}} end
    scrollbar[2] = {pass_type = "hotspot", content_id = "hotspot", style_id = "hotspot"}
    scrollbar[3].style_id = "mouse_scroll"
    provide("scripts/ui/pass_templates/scrollbar_pass_templates", {terminal_scrollbar = scrollbar})
    provide("scripts/ui/pass_templates/dropdown_pass_templates", {settings_dropdown = function(width, height, _, count)
        local passes = {{pass_type = "hotspot", content_id = "hotspot", style_id = "hotspot"},
            {pass_type = "text", style_id = "text", value_id = "value_text", style = {size = {width, height}}}}
        for i = 1, count do
            passes[#passes + 1] = {pass_type = "rect", style_id = "outline_" .. i, style = {size = {width, height}}}
            passes[#passes + 1] = {pass_type = "text", style_id = "option_text_" .. i, value_id = "option_text_" .. i,
                style = {size = {width, height}}}
            passes[#passes + 1] = {pass_type = "hotspot", content_id = "option_hotspot_" .. i}
        end
        return passes
    end})
    local text_input = {}
    for i = 1, 11 do text_input[i] = {pass_type = "rect", style = {color = {255, 255, 255, 255}}} end
    text_input[1] = {pass_type = "hotspot", content_id = "hotspot", style_id = "hotspot"}
    text_input[10].pass_type, text_input[10].style_id, text_input[10].value_id = "text", "text", "input_text"
    provide("scripts/ui/pass_templates/text_input_pass_templates", {terminal_input_field = text_input})

    Color = setmetatable({}, {__index = function() return function(alpha) return {alpha, 255, 255, 255} end end})
    Utf8 = {string_length = string.len, sub_string = string.sub, find = string.find}
    Localize = function(key) return key end
    Vector3 = {to_array = table.clone}
    RESOLUTION_LOOKUP = {scale = 1, inverse_scale = 1}
    math.clamp = function(value, min, max) return math.max(min, math.min(value, max)) end
    math.clamp01 = function(value) return math.clamp(value, 0, 1) end
    math.auto_lerp = function(a, b, c, d, x) return c + (d - c) * (x - a) / (b - a) end
    fixture.mod.add_require_path = noop

    local view_manager = {}
    local input_service = {get = function(_, name) return engine.input[name] end}
    Managers = Managers or {}
    Managers.input = {get_input_service = function() return input_service end}
    Managers.package = {load = noop, has_loaded = function() return true end}
    Managers.ui = view_manager
    function view_manager:view_instance() return engine.instance end
    function view_manager:view_active(name) return engine.restricted_view == name end
    function view_manager:chat_using_input() return engine.chat_active end
    function view_manager:open_view() engine.opens = engine.opens + 1 end
    function view_manager:close_view() engine.closes = engine.closes + 1 end
    function view_manager:active_top_view() return engine.instance and "pdi_main_view" end
    function view_manager:create_world() return {} end
    function view_manager:create_viewport() return {} end
    function view_manager:create_renderer()
        engine.renderer_count = engine.renderer_count + 1
        return {}
    end
    function view_manager:destroy_renderer() engine.renderer_count = engine.renderer_count - 1 end
    view_manager.destroy_world = noop
    function view_manager:ui_constant_elements() return {ui_renderer = function() return {} end} end
    local base = class("BaseView")
    base.init, base.on_enter, base.on_exit, base.draw, base._draw_widgets = noop, noop, noop, noop, noop
    base.update = function() return "base update" end

    function engine.widget(name) return widgets[name] end
    function engine.grid(id) return assert(grids[id], tostring(id)) end
    function engine.select(id, index) engine.grid(id):select_grid_index(index) end
    function engine.draw(view)
        engine.visible, engine.drawn = {}, {}
        view:draw(0, 0, input_service, 0)
        return engine.visible
    end
    function engine.click(name, content_id)
        local widget = type(name) == "table" and name or assert(widgets[name], tostring(name))
        for _, pass in ipairs(widget.passes) do
            if pass.pass_type == "hotspot" and pass.content_id == (content_id or "hotspot") then
                local content, pass_style = content_for(widget, pass)
                content.is_hover, content.on_pressed = true, true
                engine.input.left_released = false
                if pass.change_function then pass.change_function(content, pass_style) end
                engine.input.left_released = true
                if pass.change_function then pass.change_function(content, pass_style) end
                if content.pressed_callback then content.pressed_callback() end
                engine.input.left_released = nil
                content.on_pressed, content.on_release, content.is_hover = nil, nil, nil
                return
            end
        end
        error("missing hotspot on " .. tostring(name))
    end
    function engine.logic(name)
        local widget = assert(widgets[name], tostring(name))
        for _, pass in ipairs(widget.passes) do
            if pass.pass_type == "logic" then
                local content, pass_style = content_for(widget, pass)
                local callback = content[pass.value_id]
                if type(callback) == "function" then callback(pass, {}, pass_style, content, {}, content.size or pass_style.size) end
            end
        end
    end
    return engine
end

return {init = init}
