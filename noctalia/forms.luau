--!nonstrict
-- The settings forms (global defaults, one wallpaper), from W-Engine 1.4.0 (TadomiKa-Ari, MIT).
-- panel.luau passes `ctx`: render(), send(request), status(), back().

local ctx = nil

local configId, configName = nil, ""
local configProps = {}
local engineDraft, propsDraft, defaultsDraft = {}, {}, {}
local clearOverrides, showUnlabeled = false, false

local function tr(key, subst)
	if subst then
		return noctalia.tr(key, subst)
	end
	return noctalia.tr(key)
end

local function asTable(value)
	return type(value) == "table" and value or {}
end

-- ── Wallpaper properties ─────────────────────────────────────────────────────
--
-- Every Workshop item declares its own settings in project.json under
-- general.properties: a name -> { type, text, value, ... } map. `type` selects
-- the control and `condition` gates its visibility, so the form differs per
-- wallpaper.

-- Types whose value is a path into the wallpaper's own asset tree. These are
-- left at their defaults.
local PROPERTY_SKIP = { file = true, directory = true, scenetexture = true }

local HTML_ENTITIES = {
	["&nbsp;"] = " ",
	["&amp;"] = "&",
	["&lt;"] = "<",
	["&gt;"] = ">",
	["&quot;"] = '"',
	["&apos;"] = "'",
	["&#39;"] = "'",
}

-- Property labels are authored as HTML: <br> separates a translated label from
-- its English counterpart, and some carry <img>, <a> or <center> blocks for
-- decoration. Reduce all of it to plain text.
local function cleanLabel(text)
	local label = tostring(text or "")
	label = label:gsub("<%s*[Bb][Rr]%s*/?%s*>", " ")
	label = label:gsub("<[^>]*>", "")
	for entity, character in pairs(HTML_ENTITIES) do
		label = label:gsub(entity, character)
	end
	label = label:gsub("\\[nrt]", " ") -- literal escape sequences, not whitespace
	label = label:gsub("%s+", " ")
	local own = label:match("^ui_%w+_properties_(.+)$") -- a name Wallpaper Engine translates in its own editor
	if own then
		label = own:gsub("_", " "):gsub("^%l", string.upper)
	end
	label = label:gsub("^%-+", "") -- authors prefix dashes to fake indentation
	return (label:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function loadProperties(dir)
	local raw = noctalia.readFile(dir .. "/project.json")
	if not raw then
		return {}
	end
	local decoded = noctalia.json.decode(raw)
	if type(decoded) ~= "table" then
		return {}
	end
	local props = asTable(asTable(decoded.general).properties)

	local list = {}
	for name, def in pairs(props) do
		if type(def) == "table" and type(def.type) == "string" and def.type ~= "" then
			table.insert(list, {
				name = name,
				kind = def.type,
				label = cleanLabel(def.text),
				default = def.value,
				min = tonumber(def.min),
				max = tonumber(def.max),
				step = tonumber(def.step),
				fraction = def.fraction == true,
				options = def.options,
				condition = def.condition,
				order = tonumber(def.order) or 0,
			})
		end
	end
	table.sort(list, function(a, b)
		if a.order ~= b.order then
			return a.order < b.order
		end
		return a.name < b.name
	end)
	return list
end

-- Conditions look like "audiobar.value == true" or
-- "a.value && (b.value == 2 || c.value > 3)". Some wallpapers instead use
-- JavaScript ternaries that rewrite label text rather than gate visibility, so
-- anything that fails to tokenize or parse is treated as visible.
local function tokenize(expr)
	local tokens, i, n = {}, 1, #expr
	while i <= n do
		local two = expr:sub(i, i + 1)
		local c = expr:sub(i, i)
		if c:match("%s") then
			i += 1
		elseif two == "&&" or two == "||" or two == "==" or two == "!=" or two == ">=" or two == "<=" then
			table.insert(tokens, { kind = "op", value = two })
			i += 2
		elseif c == "(" or c == ")" then
			table.insert(tokens, { kind = c })
			i += 1
		elseif c == "!" or c == ">" or c == "<" then
			table.insert(tokens, { kind = "op", value = c })
			i += 1
		elseif c == "'" or c == '"' then
			local close = expr:find(c, i + 1, true)
			if not close then
				return nil
			end
			table.insert(tokens, { kind = "lit", value = expr:sub(i + 1, close - 1) })
			i = close + 1
		elseif c:match("%d") then
			local s, e = expr:find("^%d+%.?%d*", i)
			table.insert(tokens, { kind = "lit", value = tonumber(expr:sub(s, e)) })
			i = e + 1
		elseif c:match("[%a_]") then
			local s, e = expr:find("^[%w_%.]+", i)
			local word = expr:sub(s, e)
			if word == "true" then
				table.insert(tokens, { kind = "lit", value = true })
			elseif word == "false" then
				table.insert(tokens, { kind = "lit", value = false })
			else
				table.insert(tokens, { kind = "ref", value = word })
			end
			i = e + 1
		else
			return nil -- ternary, assignment, or anything else we do not model
		end
	end
	return tokens
end

local function truthy(value)
	if value == nil or value == false or value == 0 or value == "" then
		return false
	end
	return true
end

local function compareValues(a, b, op)
	-- JavaScript-ish coercion: these expressions freely compare a boolean
	-- property against 1 or 0.
	if type(a) == "boolean" and type(b) == "number" then
		a = a and 1 or 0
	end
	if type(b) == "boolean" and type(a) == "number" then
		b = b and 1 or 0
	end
	if op == "==" then
		return a == b
	elseif op == "!=" then
		return a ~= b
	end
	local x, y = tonumber(a), tonumber(b)
	if x == nil or y == nil then
		return false
	end
	if op == ">" then
		return x > y
	elseif op == "<" then
		return x < y
	elseif op == ">=" then
		return x >= y
	end
	return x <= y
end

local function evaluate(tokens, valueOf)
	local pos = 1
	local parseOr

	local function peek()
		return tokens[pos]
	end
	local function take()
		local token = tokens[pos]
		pos += 1
		return token
	end

	local function parsePrimary()
		local token = take()
		if not token then
			return nil, false
		end
		if token.kind == "(" then
			local value, ok = parseOr()
			if not ok then
				return nil, false
			end
			local closing = take()
			if not closing or closing.kind ~= ")" then
				return nil, false
			end
			return value, true
		elseif token.kind == "op" and token.value == "!" then
			local value, ok = parsePrimary()
			if not ok then
				return nil, false
			end
			return not truthy(value), true
		elseif token.kind == "lit" then
			return token.value, true
		elseif token.kind == "ref" then
			return valueOf(token.value), true
		end
		return nil, false
	end

	local function parseComparison()
		local left, ok = parsePrimary()
		if not ok then
			return nil, false
		end
		local token = peek()
		while token and token.kind == "op" and token.value ~= "&&" and token.value ~= "||" and token.value ~= "!" do
			take()
			local right, rightOk = parsePrimary()
			if not rightOk then
				return nil, false
			end
			left = compareValues(left, right, token.value)
			token = peek()
		end
		return left, true
	end

	local function parseAnd()
		local left, ok = parseComparison()
		if not ok then
			return nil, false
		end
		local token = peek()
		while token and token.kind == "op" and token.value == "&&" do
			take()
			local right, rightOk = parseComparison()
			if not rightOk then
				return nil, false
			end
			left = truthy(left) and truthy(right)
			token = peek()
		end
		return left, true
	end

	parseOr = function()
		local left, ok = parseAnd()
		if not ok then
			return nil, false
		end
		local token = peek()
		while token and token.kind == "op" and token.value == "||" do
			take()
			local right, rightOk = parseAnd()
			if not rightOk then
				return nil, false
			end
			left = truthy(left) or truthy(right)
			token = peek()
		end
		return left, true
	end

	local value, ok = parseOr()
	if not ok or pos <= #tokens then
		return nil
	end
	return truthy(value)
end

-- project.json stores colors as space-separated floats ("0 0.92 1"); the shell's
-- color picker speaks #RRGGBB.
local function colorToHex(value)
	local parts = {}
	for chunk in tostring(value or ""):gmatch("[^%s,]+") do
		table.insert(parts, tonumber(chunk) or 0)
	end
	local function channel(index)
		local scaled = math.floor((parts[index] or 0) * 255 + 0.5)
		return math.max(0, math.min(255, scaled))
	end
	return string.format("#%02x%02x%02x", channel(1), channel(2), channel(3))
end

local function hexToColor(hex)
	local clean = tostring(hex or ""):gsub("^#", "")
	if #clean < 6 then
		return "0 0 0"
	end
	local r = tonumber(clean:sub(1, 2), 16) or 0
	local g = tonumber(clean:sub(3, 4), 16) or 0
	local b = tonumber(clean:sub(5, 6), 16) or 0
	return string.format("%.6f %.6f %.6f", r / 255, g / 255, b / 255)
end

-- ── Engine options ───────────────────────────────────────────────────────────

-- "" is the unset entry: no flag is emitted and linux-wallpaperengine's own
-- default applies. A nil element would truncate the array, so the sentinel is a
-- string.
local SCALING_VALUES = { "", "default", "stretch", "fit", "fill" }
local CLAMP_VALUES = { "", "clamp", "border", "repeat" }
-- "top" and "overlay" are also accepted, but render the wallpaper above every
-- window.
local LAYER_VALUES = { "", "background", "bottom" }
-- lwe: "auto" gives items that never use now-playing/album art a private, empty
-- D-Bus (works around LWE r627 polling MPRIS every frame).
local MEDIA_VALUES = { "", "auto", "on", "off" }

local ENGINE_TOGGLES = {
	{ key = "silent", label = "silent" },
	{ key = "noautomute", label = "noautomute" },
	{ key = "no_audio_processing", label = "no_audio_processing" },
	{ key = "disable_particles", label = "disable_particles" },
	{ key = "disable_mouse", label = "disable_mouse" },
	{ key = "disable_parallax", label = "disable_parallax" },
	{ key = "no_fullscreen_pause", label = "no_fullscreen_pause" },
	{ key = "fullscreen_pause_only_active", label = "fullscreen_pause_only_active" },
}

-- A labelled row wrapping one control, so the form reads as a single column.
local function settingRow(label, control)
	return ui.row({ align = "center", gap = 10 }, {
		ui.label({ text = label, fontSize = 12, color = "on_surface", flexGrow = 1, maxLines = 2 }),
		control,
	})
end

local function selectRow(label, values, current, unsetLabel, onPick)
	local options, selectedIndex = {}, 0
	for index, value in ipairs(values) do
		table.insert(options, value == "" and unsetLabel or value)
		if value == (current or "") then
			selectedIndex = index - 1
		end
	end
	return settingRow(
		label,
		ui.select({
			options = options,
			selectedIndex = selectedIndex,
			controlSize = "sm",
			onChange = function(index)
				local picked = values[(math.floor(tonumber(index) or 0)) + 1]
				onPick(picked ~= "" and picked or nil)
			end,
		})
	)
end

local function sliderRow(label, value, min, max, step, display, onSlide, onCommit)
	return ui.row({ align = "center", gap = 10 }, {
		ui.label({ text = label, fontSize = 12, color = "on_surface", flexGrow = 1, maxLines = 2 }),
		ui.slider({
			min = min,
			max = max,
			step = step,
			value = value,
			flexGrow = 1,
			onChange = onSlide,
			onDragEnd = onCommit,
		}),
		ui.label({ text = display, fontSize = 11, color = "on_surface_variant", maxWidth = 52 }),
	})
end

-- One control for one wallpaper property, chosen by its declared type.
-- One builder per declared property type. Each takes the property and its
-- current value and returns a control, or nil when there is nothing to draw.
-- Adding support for a new type means adding an entry here and nothing else.
local PROPERTY_CONTROLS = {}

PROPERTY_CONTROLS.bool = function(prop, label, value)
	return settingRow(
		label,
		ui.toggle({
			checked = value == true,
			onChange = function()
				propsDraft[prop.name] = not (value == true)
				ctx.render()
			end,
		})
	)
end

PROPERTY_CONTROLS.slider = function(prop, label, value)
	local min = prop.min or 0
	local max = prop.max or 1
	local step = prop.step or (prop.fraction and (max - min) / 100 or 1)
	local number = tonumber(value) or min
	local display = prop.fraction and string.format("%.2f", number) or tostring(math.floor(number))
	return sliderRow(label, number, min, max, step, display, function(dragged)
		propsDraft[prop.name] = tonumber(dragged) or number
	end, function()
		ctx.render() -- re-render once on release: other controls may be conditional on this
	end)
end

PROPERTY_CONTROLS.color = function(prop, label, value)
	local hex = colorToHex(value)
	return settingRow(
		label,
		ui.row({ gap = 6, align = "center" }, {
			ui.label({ text = hex, fontSize = 11, color = "on_surface_variant" }),
			ui.box({
				width = 30,
				height = 20,
				radius = 6,
				fill = hex,
				border = "outline_variant",
				borderWidth = 1,
				onClick = function()
					noctalia.openColorPicker(hex, function(picked)
						if picked then
							propsDraft[prop.name] = hexToColor(picked)
							ctx.render()
						end
					end)
				end,
			}),
		})
	)
end

PROPERTY_CONTROLS.combo = function(prop, label, value)
	local options, values, selectedIndex = {}, {}, 0
	for index, option in ipairs(asTable(prop.options)) do
		if type(option) == "table" then
			table.insert(options, cleanLabel(option.label))
			table.insert(values, option.value)
			if tostring(option.value) == tostring(value) then -- lwe hands back "1" for 1
				selectedIndex = index - 1
			end
		end
	end
	if #options == 0 then
		return nil
	end
	return settingRow(
		label,
		ui.select({
			options = options,
			selectedIndex = selectedIndex,
			controlSize = "sm",
			onChange = function(index)
				local picked = values[(math.floor(tonumber(index) or 0)) + 1]
				if picked ~= nil then
					propsDraft[prop.name] = picked
					ctx.render()
				end
			end,
		})
	)
end

PROPERTY_CONTROLS.textinput = function(prop, label, value)
	return settingRow(
		label,
		ui.input({
			key = "prop-" .. prop.name,
			value = tostring(value or ""),
			width = 260,
			controlSize = "sm",
			onChange = function(typed)
				propsDraft[prop.name] = tostring(typed or "")
			end,
		})
	)
end

-- Not inputs: wallpaper authors use these purely as section headings.
PROPERTY_CONTROLS.text = function(_prop, label)
	return ui.label({ text = label, fontSize = 12, fontWeight = "bold", color = "primary" })
end
PROPERTY_CONTROLS.group = PROPERTY_CONTROLS.text

local function propertyRow(prop, currentValue)
	local build = PROPERTY_CONTROLS[prop.kind]
	if not build then
		return nil
	end
	-- A heading whose text was entirely markup is decoration, such as a banner
	-- image or a donation link, rather than a setting. Its generated name is not
	-- worth showing in its place.
	if prop.label == "" and (prop.kind == "text" or prop.kind == "group") then
		return nil
	end
	return build(prop, prop.label ~= "" and prop.label or prop.name, currentValue)
end

-- Draws the engine switches for either the global defaults or one wallpaper.
-- `fallback` holds the values a control falls back to when the draft has no entry
-- of its own, so a wallpaper's controls show what it currently inherits. Editing
-- a control writes into the draft, which is what makes it an override.
local function engineSection(draft, fallback, unsetLabel)
	local function effective(key, default)
		local value = draft[key]
		if value == nil then
			value = fallback[key]
		end
		if value == nil then
			return default
		end
		return value
	end

	local fps = math.floor(tonumber(effective("fps", 30)) or 30)
	local volume = math.floor(tonumber(effective("volume", 15)) or 15)

	local children = {
		ui.label({ text = tr("panel.playback"), fontSize = 13, fontWeight = "bold", color = "on_surface" }),
		selectRow(tr("panel.engine.scaling"), SCALING_VALUES, effective("scaling"), unsetLabel, function(value)
			draft.scaling = value
			ctx.render()
		end),
		selectRow(tr("panel.engine.clamp"), CLAMP_VALUES, effective("clamp"), unsetLabel, function(value)
			draft.clamp = value
			ctx.render()
		end),
		selectRow(tr("panel.engine.layer"), LAYER_VALUES, effective("layer"), unsetLabel, function(value)
			draft.layer = value
			ctx.render()
		end),
		selectRow(tr("panel.engine.media"), MEDIA_VALUES, effective("media"), unsetLabel, function(value)
			draft.media = value
			ctx.render()
		end),
		-- Only record a value that differs from what the control already shows.
		-- Writing on every change would turn an untouched slider into an explicit
		-- override the moment the form is submitted.
		sliderRow(tr("panel.engine.fps"), fps, 5, 240, 1, tostring(fps), function(value)
			local picked = math.floor(tonumber(value) or fps)
			if picked ~= fps then
				draft.fps = picked
			end
		end, function()
			ctx.render()
		end),
		sliderRow(tr("panel.engine.volume"), volume, 0, 100, 1, tostring(volume), function(value)
			local picked = math.floor(tonumber(value) or volume)
			if picked ~= volume then
				draft.volume = picked
			end
		end, function()
			ctx.render()
		end),
	}
	local ignored = effective("fullscreen_pause_ignore_appid", "")
	if type(ignored) == "table" then
		ignored = table.concat(ignored, ", ")
	end
	table.insert(
		children,
		settingRow(
			tr("panel.engine.fullscreen_pause_ignore_appid"),
			ui.input({
				key = "engine-ignore-appid",
				value = tostring(ignored or ""),
				placeholder = "steam_app_, mpv",
				width = 260,
				controlSize = "sm",
				onChange = function(typed)
					draft.fullscreen_pause_ignore_appid = tostring(typed or "")
				end,
			})
		)
	)
	for _, toggle in ipairs(ENGINE_TOGGLES) do
		local key = toggle.key
		local checked = effective(key) == true
		table.insert(
			children,
			settingRow(
				tr("panel.engine." .. toggle.label),
				ui.toggle({
					checked = checked,
					onChange = function()
						draft[key] = not checked
						ctx.render()
					end,
				})
			)
		)
	end
	return children
end

-- The value a property currently holds: the user's edit if there is one, else
-- the default the wallpaper ships with.
local function currentOf(prop)
	local value = propsDraft[prop.name]
	if value ~= nil then
		return value
	end
	return prop.default
end

-- Resolves "somename.value" for the condition evaluator.
local function propertyResolver()
	local byName = {}
	for _, prop in ipairs(configProps) do
		byName[prop.name] = prop
	end
	return function(reference)
		local prop = byName[(reference:gsub("%.value$", ""))]
		return prop and currentOf(prop) or nil
	end
end

local function propertyVisible(prop, valueOf)
	local condition = prop.condition
	if type(condition) ~= "string" or condition:gsub("%s", "") == "" then
		return true
	end
	local tokens = tokenize(condition)
	if not tokens then
		return true
	end
	local result = evaluate(tokens, valueOf)
	if result == nil then
		return true
	end
	return result
end

-- Wallpaper Engine names new properties "newpropertyN" and authors do not always
-- relabel them. Unlabelled properties go behind a disclosure.
local function propertySection()
	local valueOf = propertyResolver()
	local rows, unlabeled = {}, {}

	for _, prop in ipairs(configProps) do
		if not PROPERTY_SKIP[prop.kind] and propertyVisible(prop, valueOf) then
			local control = propertyRow(prop, currentOf(prop))
			if control then
				table.insert(prop.label == "" and unlabeled or rows, control)
			end
		end
	end

	if #rows == 0 and #unlabeled == 0 then
		table.insert(rows, ui.label({ text = tr("panel.no_properties"), fontSize = 12, color = "on_surface_variant" }))
		return rows
	end

	if #unlabeled > 0 then
		table.insert(
			rows,
			ui.row({ align = "center", gap = 10 }, {
				ui.label({
					text = tr("panel.unlabeled", { count = #unlabeled }),
					fontSize = 12,
					color = "on_surface_variant",
					flexGrow = 1,
					maxLines = 2,
				}),
				ui.toggle({
					checked = showUnlabeled,
					onChange = function()
						showUnlabeled = not showUnlabeled
						ctx.render()
					end,
				}),
			})
		)
		if showUnlabeled then
			for _, control in ipairs(unlabeled) do
				table.insert(rows, control)
			end
		end
	end
	return rows
end

local function submitConfig()
	ctx.send({ action = "options", id = configId, engine = engineDraft, properties = propsDraft })
end

local function submitDefaults()
	ctx.send({ action = "defaults", engine = defaultsDraft, clear_overrides = clearOverrides })
end

local function configHeader()
	return ui.row({ align = "center", gap = 8 }, {
		ui.button({ glyph = "close", variant = "ghost", tooltip = tr("panel.back"), onClick = function()
			ctx.back()
		end }),
		ui.label({
			text = configName,
			fontSize = 15,
			fontWeight = "bold",
			color = "on_surface",
			flexGrow = 1,
			maxLines = 1,
		}),
		ui.button({ glyph = "restore", variant = "ghost", tooltip = tr("panel.reset"), onClick = function()
			engineDraft = {}
			propsDraft = {}
			ctx.send({ action = "options", id = configId, engine = {}, properties = {} })
			ctx.render()
		end }),
		ui.button({ glyph = "check", text = tr("panel.apply_options"), variant = "primary", onClick = submitConfig }),
	})
end

-- Global defaults. Every wallpaper resolves these unless it overrides the key
-- itself, so this is the place to mute everything at once.
local function defaultsView()
	local rows = engineSection(defaultsDraft, asTable(ctx.status().base), tr("panel.engine.unset"))

	table.insert(rows, ui.separator({}))
	table.insert(
		rows,
		ui.row({ align = "center", gap = 10 }, {
			ui.label({
				text = tr("panel.clear_overrides"),
				fontSize = 12,
				color = "on_surface",
				flexGrow = 1,
				maxLines = 3,
			}),
			ui.toggle({
				checked = clearOverrides,
				onChange = function()
					clearOverrides = not clearOverrides
					ctx.render()
				end,
			}),
		})
	)

	return ui.column({ flexGrow = 1, gap = 12 }, {
		ui.row({ align = "center", gap = 8 }, {
			ui.button({ glyph = "close", variant = "ghost", tooltip = tr("panel.back"), onClick = function()
				ctx.back()
			end }),
			ui.label({
				text = tr("panel.defaults"),
				fontSize = 15,
				fontWeight = "bold",
				color = "on_surface",
				flexGrow = 1,
				maxLines = 1,
			}),
			ui.button({ glyph = "restore", variant = "ghost", tooltip = tr("panel.reset"), onClick = function()
				defaultsDraft = {}
				ctx.send({ action = "defaults", engine = {}, clear_overrides = clearOverrides })
				ctx.render()
			end }),
			ui.button({ glyph = "check", text = tr("panel.apply_options"), variant = "primary", onClick = submitDefaults }),
		}),
		ui.scroll({ key = "defaults-scroll", gap = 10, align = "stretch", flexGrow = 1 }, rows),
	})
end

local function configView()
	local rows = engineSection(engineDraft, asTable(ctx.status().inherited), tr("panel.engine.inherit"))
	table.insert(rows, ui.separator({}))
	table.insert(
		rows,
		ui.label({ text = tr("panel.properties"), fontSize = 13, fontWeight = "bold", color = "on_surface" })
	)
	for _, row in ipairs(propertySection()) do
		table.insert(rows, row)
	end

	return ui.column({ flexGrow = 1, gap = 12 }, {
		configHeader(),
		-- A distinct key from the grid's scroll, so the form opens at the top.
		ui.scroll({ key = "config-scroll", gap = 10, align = "stretch", flexGrow = 1 }, rows),
	})
end

local M = { config = configView, defaults = defaultsView, submitConfig = submitConfig, submitDefaults = submitDefaults }

function M.init(context)
	ctx = context
end

-- Seeds the form from the settings the service holds for this wallpaper.
function M.openConfig(id, name, dir)
	configId, configName = id, name
	configProps = loadProperties(dir)
	engineDraft, propsDraft = {}, {}
	local stored = asTable(asTable(ctx.status().options)[id])
	for key, value in pairs(asTable(stored.engine)) do
		engineDraft[key] = value
	end
	for key, value in pairs(asTable(stored.properties)) do
		propsDraft[key] = value
	end
end

function M.openDefaults()
	defaultsDraft = {}
	for key, value in pairs(asTable(asTable(ctx.status().defaults).engine)) do
		defaultsDraft[key] = value
	end
end

return M
