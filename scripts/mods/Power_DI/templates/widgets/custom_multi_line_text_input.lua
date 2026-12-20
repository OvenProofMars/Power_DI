local UIRenderer = require("scripts/managers/ui/ui_renderer")
local _math_max = math.max
local _math_min = math.min
local _math_clamp = math.clamp
local _ui_renderer_styled_text_size = UIRenderer.styled_text_size
local _ui_renderer_word_wrap = UIRenderer.word_wrap
local _utf8_string_length = Utf8.string_length
local _utf8_sub_string = Utf8.sub_string

local input_service = Managers.input:get_input_service("View")

local font_color = Color.terminal_text_body(200, true)
local INPUT_PADDING = 4

local function _find_next_word(text, caret_position)
	caret_position = Utf8.find(text, "%s", caret_position)
	caret_position = caret_position or _utf8_string_length(text)

	return caret_position + 1
end

local function _find_prev_word(text, caret_position)
	local pos = 0
	local result = 1
	local text_length = _utf8_string_length(text)

	if text_length < caret_position then
		caret_position = text_length
	end

	while pos and pos < caret_position - 1 do
		pos = pos + 1
		result = pos
		pos = Utf8.find(text, "%s", pos)
	end

	return result
end

local function _insert_text(target, caret_position, text_to_insert, max_length)
	local text_length = _utf8_string_length(text_to_insert)

	if max_length then
		local target_length = _utf8_string_length(target)

		if max_length < target_length + text_length then
			text_length = max_length - target_length
			text_to_insert = Utf8.sub_string(text_to_insert, 1, _math_max(text_length, 0))
		end
	end

	if text_length > 0 then
		target = Utf8.string_insert(target, caret_position, text_to_insert)
		caret_position = caret_position + text_length
	end

	return target, caret_position
end

local function _remove_text(input_text, selection_start, selection_end, caret_position)
	local selection_length = selection_end - selection_start
	input_text = Utf8.string_remove(input_text, selection_start, selection_length)

	if caret_position then
		if selection_end <= caret_position then
			caret_position = caret_position - selection_length
		elseif selection_start <= caret_position then
			caret_position = selection_start
		end
	end

	return input_text, caret_position
end

local function _layout_text(renderer, text, style, width, scale)
	local font = {
		font_type = style.font_type,
		font_size = _math_max(style.font_size * scale, 1),
		line_spacing = style.line_spacing,
		text_vertical_alignment = "top",
		text_horizontal_alignment = "left",
	}
	local _, one_line = _ui_renderer_styled_text_size(renderer, "M", font)
	local _, two_lines = _ui_renderer_styled_text_size(renderer, "M\nM", font)
	local step = (two_lines - one_line) / scale
	local rows, displayed = {}, {}
	local source_start = 1

	local function add_row(row, start)
		local index = #rows + 1
		local length = _utf8_string_length(row)
		rows[index] = {text = row, start = start, length = length}
		displayed[index] = row
		return length
	end

	for logical_line in (text .. "\n"):gmatch("(.-)\n") do
		local line = logical_line:gsub("\r$", "")
		local wrapped = line ~= "" and _ui_renderer_word_wrap(renderer, line, font.font_type, font.font_size, width)
		local first_row = #rows + 1
		local byte, position = 1, source_start
		if wrapped then
			for _, row in ipairs(wrapped) do
				-- Soft wraps can omit separators. Map back to the original insertion positions.
				local from, to = line:find(row, byte, true)
				if not from then
					for i = #rows, first_row, -1 do rows[i], displayed[i] = nil, nil end
					break
				end
				position = position + _utf8_string_length(line:sub(byte, from - 1))
				position = position + add_row(row, position)
				byte = to + 1
			end
		end
		if #rows < first_row then add_row(line, source_start) end
		source_start = source_start + _utf8_string_length(logical_line) + 1
	end

	return {
		rows = rows, display = table.concat(displayed, "\n"), font = font, scale = scale,
		width = width, step = step > 0 and step or style.font_size,
		length = source_start - 2,
	}
end

local function _row_for_position(rows, position)
	for i = 2, #rows do
		if position < rows[i].start then return i - 1 end
	end
	return #rows
end

local function _caret_x(renderer, layout, row, position)
	local length = _math_clamp(position - row.start, 0, row.length)
	if length == 0 then return 0 end
	local _, _, _, caret = _ui_renderer_styled_text_size(renderer, _utf8_sub_string(row.text, 1, length), layout.font)
	return caret[1] / layout.scale
end

local function _set_rect(style, x, y, width, height)
	style.offset[1], style.offset[2] = x, y
	style.size[1], style.size[2] = width, height
end

local function _update_selection_geometry(renderer, styles, layout, first, last)
	local a, b, c = styles.selection_1, styles.selection_2, styles.selection_3
	a.size[1], b.size[1], c.size[1] = 0, 0, 0
	if not first or not last or first >= last then return end

	local rows = layout.rows
	local from, to = _row_for_position(rows, first), _row_for_position(rows, last)
	local x, y = styles.display_text.offset[1], styles.display_text.offset[2]
	local step = layout.step
	local start_x = _caret_x(renderer, layout, rows[from], first)
	local end_x = _caret_x(renderer, layout, rows[to], last)
	local start_y, end_y = y + (from - 1) * step, y + (to - 1) * step
	if from == to then
		_set_rect(a, x + start_x, start_y, end_x - start_x, step)
	else
		local row_end = rows[from].start + rows[from].length
		_set_rect(a, x + start_x, start_y, _caret_x(renderer, layout, rows[from], row_end) - start_x, step)
		if to > from + 1 then
			_set_rect(b, x, start_y + step, layout.width, (to - from - 1) * step)
			_set_rect(c, x, end_y, end_x, step)
		else
			_set_rect(b, x, end_y, end_x, step)
		end
	end
end

local function _input_active_visibility_function(content, style)
	return content.is_writing
end

local function _selection_visibility_function(content, style)
	local selected_text = content.selected_text

	return selected_text and selected_text ~= ""
end

local CustomMultiLineTextInput = {
	{
		pass_type = "hotspot",
		content_id = "hotspot",
		change_function = function (hotspot_content, style)
			local content = hotspot_content.parent

			if content.last_frame_left_pressed and hotspot_content.on_pressed then
				content.is_writing = true
			elseif content.last_frame_left_pressed then
				content.is_writing = false
			end

			content.last_frame_left_pressed = input_service:get("left_pressed")
		end
	},
	{
		pass_type = "logic",
		value = function (pass, ui_renderer, ui_style, content, position, size)
			if not content.is_writing then
				return
			end

			local input_service = ui_renderer.input_service
			local updated_input_text = content.input_text or ""
			local caret_position = _math_clamp(content.caret_position or 1, 1, _utf8_string_length(updated_input_text) + 1)
			local is_selecting = input_service:get("select_text")
			local last_input = nil

			if input_service:get("navigate_left_continuous") then
				if input_service:get("navigate_text_modifier") then
					caret_position = _find_prev_word(updated_input_text, caret_position)
				else
					caret_position = caret_position - 1
				end
			elseif input_service:get("navigate_right_continuous") then
				if input_service:get("navigate_text_modifier") then
					caret_position = _find_next_word(updated_input_text, caret_position)
				else
					caret_position = caret_position + 1
				end
			elseif input_service:get("navigate_beginning") then
				caret_position = 1
			elseif input_service:get("navigate_end") then
				caret_position = _utf8_string_length(updated_input_text) + 1
			elseif input_service:get("clipboard_paste") then
				local clipboard_text = Clipboard.get()

				if clipboard_text then
					local max_length = content.max_length
					updated_input_text, caret_position = _insert_text(updated_input_text, caret_position, clipboard_text, max_length)
					last_input = clipboard_text
				end
			elseif input_service:get("select_all_text") then
				content.selected_text = updated_input_text
				content._selection_start = 1
				local text_length = _utf8_string_length(updated_input_text)+1
				content._selection_end = text_length
				content._selection_changed = true
				content.force_caret_update = true
				is_selecting = true
				caret_position = text_length
				content._caret_position = text_length
				--updated_input_text = ""
			elseif not input_service:is_null_service() then
				local keystrokes = Keyboard.keystrokes()

				for _, keystroke in ipairs(keystrokes) do
					is_selecting = false

					if type(keystroke) == "string" then
						updated_input_text, caret_position = _insert_text(updated_input_text, caret_position, keystroke, content.max_length)
						last_input = last_input and last_input .. keystroke or keystroke
					elseif type(keystroke) == "number" then
						if keystroke == Keyboard.BACKSPACE then
							if #updated_input_text == 0 and content.close_on_backspace then
								content.is_writing = false
							elseif caret_position > 1 then
								caret_position = _math_max(caret_position - 1, 1)
								updated_input_text = Utf8.string_remove(updated_input_text, caret_position)
							end

							last_input = ""
						elseif keystroke == Keyboard.DELETE then
							if caret_position <= Utf8.string_length(updated_input_text) then
								updated_input_text = Utf8.string_remove(updated_input_text, caret_position)
							end

							last_input = ""
						end
					end
				end
			end

			caret_position = _math_clamp(caret_position, 1, _utf8_string_length(updated_input_text) + 1)

			if caret_position ~= content.caret_position then
				content._blink_time = 0
			end

			content.input_text = updated_input_text
			content.caret_position = caret_position
			content.last_input = last_input
			content._is_selecting = is_selecting
		end
	},
	{
		pass_type = "logic",
		value = function (pass, ui_renderer, ui_style, content, position, size)
			if not content.is_writing then
				return
			end

			local input_service = ui_renderer.input_service
			local input_text = content.input_text or ""
			local old_input_text = content._input_text or input_text
			local selected_text = content.selected_text
			local caret_position = content.caret_position or 1
			local old_caret_position = content._caret_position or caret_position
			local selection_start = content._selection_start
			local selection_end = content._selection_end
			local is_selecting = content._is_selecting
			local has_selection = selection_start and selection_end

			if has_selection and not is_selecting then
				local last_input = content.last_input
				content.last_input = nil
				local deselect = false

				if input_service:get("clipboard_copy") then
					Clipboard.put(selected_text)
				elseif input_service:get("clipboard_cut") then
					if Clipboard.put(selected_text) then
						input_text, caret_position = _remove_text(input_text, selection_start, selection_end, caret_position)
						deselect = true
					end
				elseif last_input and selection_start ~= selection_end then
					input_text, caret_position = _remove_text(old_input_text, selection_start, selection_end, old_caret_position)
					input_text, caret_position = _insert_text(input_text, caret_position, last_input, content.max_length)
					deselect = true
				elseif caret_position ~= old_caret_position then
					deselect = true
				end

				if deselect then
					content.input_text = input_text
					content.caret_position = caret_position
					content.selected_text = nil
					content._selection_start = nil
					content._selection_end = nil
					has_selection = false
					selected_text = nil
				end
			end

			if not has_selection and not is_selecting and not selected_text then
				return
			end

			if not has_selection then
				selection_start = caret_position
				selection_end = caret_position

				if selected_text then
					local input_text_original_length = _utf8_string_length(input_text)

					if caret_position > input_text_original_length + 1 then
						caret_position = input_text_original_length + 1
						selection_start = caret_position
					end

					input_text, caret_position = _insert_text(input_text, caret_position, selected_text)
					content.input_text = input_text
					content.caret_position = caret_position
					selection_end = caret_position
				end
			elseif selection_start == selection_end and input_text ~= old_input_text then
				content.selected_text = nil
				content._selection_start = nil
				content._selection_end = nil

				return
			elseif caret_position == old_caret_position then
				return
			elseif caret_position < selection_start or caret_position <= selection_end and old_caret_position < caret_position then
				selection_start = _math_max(caret_position, 1)
			elseif selection_start < caret_position or caret_position == selection_start and caret_position < old_caret_position then
				selection_end = _math_min(caret_position, _utf8_string_length(input_text) + 1)
			end

			selected_text = _utf8_sub_string(input_text, selection_start, selection_end - 1)
			content.selected_text = selected_text
			content._selection_start = selection_start
			content._selection_end = selection_end
			content._selection_changed = true
		end
	},
	{
		pass_type = "logic",
		value = function (pass, ui_renderer, ui_style, content, position, size)
			local text = content.input_text or ""
			local styles = ui_style.parent
			local style = styles.display_text
			local scale = ui_renderer.scale or 1
			local width = _math_max(size[1] + style.size_addition[1], 1)
			local layout = content._layout
			local layout_changed = not layout or text ~= content._input_text or width ~= layout.width or scale ~= layout.scale
				or style.font_type ~= layout.font.font_type or _math_max(style.font_size * scale, 1) ~= layout.font.font_size
				or style.line_spacing ~= layout.font.line_spacing

			if not layout_changed and content.caret_position == content._caret_position
				and not content.force_caret_update and not content._selection_changed then return end

			if layout_changed then
				layout = _layout_text(ui_renderer, text, style, width, scale)
				content._layout = layout
				content.display_text = layout.display
			end

			local caret = _math_clamp(content.caret_position or 1, 1, layout.length + 1)
			local row_index = _row_for_position(layout.rows, caret)
			local x = _caret_x(ui_renderer, layout, layout.rows[row_index], caret)
			_set_rect(styles.input_caret, style.offset[1] + x, style.offset[2] + (row_index - 1) * layout.step, 2, style.font_size)
			content.caret_position, content._caret_position, content._input_text = caret, caret, text
			content.force_caret_update = nil

			if layout_changed or content._selection_changed then
				_update_selection_geometry(ui_renderer, styles, layout, content._selection_start, content._selection_end)
				content._selection_changed = nil
			end
		end
	},
	{
		style_id = "focused",
		pass_type = "rect",
		style = {
			vertical_alignment = "center",
			horizontal_alignment = "center",
			color = Color.ui_terminal(255, true),
			size_addition = {
				4,
				4
			},
			offset = {
				0,
				0,
				-1
			}
		},
		visibility_function = function (content, style)
			local hotspot = content.hotspot

			return hotspot.use_is_focused and hotspot.is_focused or hotspot.is_selected
		end
	},
	{
		style_id = "background",
		pass_type = "rect",
		style = {
			color = Color.terminal_grid_background(50, true)
		}
	},
	{
		value_id = "display_text",
		style_id = "display_text",
		pass_type = "text",
		value = "",
		style = {
			font_type= "proxima_nova_bold" ,
			line_spacing= 1.2,
			text_color= font_color,
			offset = {INPUT_PADDING, INPUT_PADDING, 1},
			size_addition = {-2 * INPUT_PADDING, -2 * INPUT_PADDING},
			text_vertical_alignment = "top",
			text_horizontal_alignment = "left",
			font_size = 20,
			disabled_text_color= {255,60,60,60},
			default_text_color= {255,255,255,255},
		  }
	},
	{
		style_id = "input_caret",
		pass_type = "rect",
		style = {

			color = font_color,
			offset = {0,0,2},
			size = {2, 0},
			size_addition = {0,0}
		},
		visibility_function = _input_active_visibility_function,
		change_function = function (pass_content, style_data, animations, dt)
			local blink_time = (pass_content._blink_time or 0) + dt

			while blink_time > 1 do
				blink_time = blink_time - 1
			end

			style_data.color[1] = blink_time < 0.5 and 255 or 0
			pass_content._blink_time = blink_time
		end
	},
	{
		style_id = "selection_1",
		pass_type = "rect",
		style = {
			vertical_alignment = "top",
			horizontal_alignment = "left",
			offset = {
				0,
				0,
				0
			},
			size = {0, 0},
			color = Color.terminal_frame_hover(255, true)
		},
		visibility_function = _selection_visibility_function
	},
	{
		style_id = "selection_2",
		pass_type = "rect",
		style = {
			vertical_alignment = "top",
			horizontal_alignment = "left",
			offset = {
				0,
				0,
				0
			},
			size = {0, 0},
			color = Color.terminal_frame_hover(255, true)
		},
		visibility_function = _selection_visibility_function
	},
	{
		style_id = "selection_3",
		pass_type = "rect",
		style = {
			vertical_alignment = "top",
			horizontal_alignment = "left",
			offset = {
				0,
				0,
				0
			},
			size = {0, 0},
			color = Color.terminal_frame_hover(255, true)
		},
		visibility_function = _selection_visibility_function
	},
}

return CustomMultiLineTextInput