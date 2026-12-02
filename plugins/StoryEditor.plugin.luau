-- Story Editor (Roblox Studio plugin)
-- Install: run plugins/install.ps1 (it copies this into Studio's local
-- Plugins folder). Or paste it into a Script, right-click the Script and pick
-- "Save as Local Plugin...".
--
-- Write the stories that play before each stage without touching Luau.
-- Open it from the Plugins tab: DreamWeaver > Story Editor. It edits
-- ReplicatedStorage.StoryData:
--   * pick a stage along the top, or add one with "+ Stage"
--   * pick a section on the left and edit it in the middle
--   * the preview shows the section the way players see it; "Play from here"
--     types it out, and clicking the picture works like the NEXT button
--   * press Save to write everything back into StoryData
--
-- Saving rewrites StoryData in its usual layout and keeps the comments at the
-- top of the file. Fields the editor doesn't know about are kept as they are.

local ChangeHistoryService = game:GetService("ChangeHistoryService")
local LogService = game:GetService("LogService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local ScriptEditorService = game:GetService("ScriptEditorService")
local Selection = game:GetService("Selection")
local TextService = game:GetService("TextService")
local TweenService = game:GetService("TweenService")

-- Plugins also start inside play tests; the editor only belongs in Edit.
if not RunService:IsEdit() then
	return
end

---------------------------------------------------------------------------
-- Constants
---------------------------------------------------------------------------
local MODULE_NAME = "StoryData"

-- The game's story screen measured on a 1280x720 screen (see StoryPlayer).
-- The preview is built at this size and scaled down, so it looks the same.
local REF_W, REF_H = 1280, 720
local REF_TEXT_SIZE = 24 -- math.floor(720 * 0.034)
local REF_TEXT_WIDTH = 1152 -- dialog panel minus 5% padding on each side
local REF_TEXT_HEIGHT_SPEAKER = 96 -- 50% of the 192 px text area
local REF_TEXT_HEIGHT_NARRATION = 145.92 -- 76% of it

local GAME_TEXT_FONT = Enum.Font.GothamMedium
local SPEAKER_COLOR = Color3.fromRGB(255, 214, 102)
local PANEL_COLOR = Color3.fromRGB(16, 16, 24)

local DEFAULT_SETTINGS = {
	CharactersPerSecond = 38,
	PunctuationPause = 0.18,
	NextButtonText = "NEXT",
	LastButtonText = "START",
	AllowSkip = true,
}
local SETTINGS_ORDER = { "CharactersPerSecond", "PunctuationPause", "NextButtonText", "LastButtonText", "AllowSkip" }
local SETTINGS_COMMENTS = {
	CharactersPerSecond = "typewriter speed",
	PunctuationPause = "extra pause after . , ! ? …",
	AllowSkip = 'show a small "Skip" button',
}
local SECTION_ORDER = { "Title", "Speaker", "Image", "Text" }

local EDITOR_TIP = "-- Tip: the Story Editor plugin (Plugins tab > DreamWeaver > Story Editor)\n"
	.. "-- edits this file for you and previews every section."

local DEFAULT_HEADER = [[
-- StoryData (ModuleScript)
-- Place in: ReplicatedStorage
--
-- Every story that plays before a stage lives here.
--
-- To add a story before another stage, copy the Stages[1] block, change the
-- number to the stage it should play before (Stages[2], Stages[3], ...), and
-- write its sections.
--
-- A section can have:
--   Text    = "What appears in the dialog box" (required)
--   Speaker = "Name shown above the text"     (optional, leave out for narration)
--   Image   = "rbxassetid://123456" or 123456 (optional, the picture on the top 2/3)
--   Title   = "Big words over the picture"    (optional, e.g. "STAGE 1")
--
-- Sections without an Image use the stage's DefaultImage. If that is empty
-- too, a simple night-sky radio tower scene is drawn instead.
--
-- Long text is fine: anything that doesn't fit in the dialog box is split
-- onto extra pages automatically, so nothing is ever cut off.
--
]] .. EDITOR_TIP

---------------------------------------------------------------------------
-- Small helpers
---------------------------------------------------------------------------
local function trim(s: string): string
	return (string.match(s, "^%s*(.-)%s*$")) or ""
end

local function textOf(value: any): string
	if value == nil then
		return ""
	end
	return tostring(value)
end

local function hasText(value: any): boolean
	return typeof(value) == "string" and value ~= ""
end

local function deepCopy(value: any, seen: any?): any
	if typeof(value) ~= "table" then
		return value
	end
	local visited = seen or {}
	if visited[value] then
		return visited[value]
	end
	local copy = {}
	visited[value] = copy
	for k, v in next, value do
		copy[deepCopy(k, visited)] = deepCopy(v, visited)
	end
	return copy
end

-- Same rules as StoryPlayer: numbers and digit strings become asset ids.
local function resolveImage(value: any): string?
	if typeof(value) == "number" then
		return "rbxassetid://" .. tostring(value)
	elseif typeof(value) == "string" and value ~= "" then
		if string.match(value, "^%d+$") then
			return "rbxassetid://" .. value
		end
		return value
	end
	return nil
end

---------------------------------------------------------------------------
-- Writing StoryData back out as Luau
---------------------------------------------------------------------------
local LUA_KEYWORDS = {}
for _, word in
	{ "and", "break", "do", "else", "elseif", "end", "false", "for", "function", "if", "in", "local", "nil", "not", "or", "repeat", "return", "then", "true", "until", "while" }
do
	LUA_KEYWORDS[word] = true
end

local function quote(s: string): string
	local escaped = string.gsub(s, '[%c"\\]', function(c: string): string
		if c == "\n" then
			return "\\n"
		elseif c == "\t" then
			return "\\t"
		elseif c == "\r" then
			return "\\r"
		elseif c == '"' then
			return '\\"'
		elseif c == "\\" then
			return "\\\\"
		end
		return string.format("\\%03d", string.byte(c))
	end)
	return '"' .. escaped .. '"'
end

local function formatNumber(n: number): string
	if n ~= n then
		return "0 / 0"
	elseif n == math.huge then
		return "math.huge"
	elseif n == -math.huge then
		return "-math.huge"
	elseif n == math.floor(n) and math.abs(n) < 1e15 then
		return string.format("%d", n)
	end
	for digits = 1, 17 do
		local s = string.format("%." .. digits .. "g", n)
		if tonumber(s) == n then
			return s
		end
	end
	return tostring(n)
end

-- Numbers sort before strings, so stages come out in order.
local function keyLess(a: any, b: any): boolean
	local ta, tb = typeof(a), typeof(b)
	if ta ~= tb then
		if ta == "number" then
			return true
		elseif tb == "number" then
			return false
		end
		return ta < tb
	end
	if ta == "number" or ta == "string" then
		return a < b
	end
	return tostring(a) < tostring(b)
end

local function keyString(k: any): string?
	if typeof(k) == "string" then
		if string.match(k, "^[%a_][%w_]*$") and not LUA_KEYWORDS[k] then
			return k
		end
		return "[" .. quote(k) .. "]"
	elseif typeof(k) == "number" then
		return "[" .. formatNumber(k) .. "]"
	elseif typeof(k) == "boolean" then
		return "[" .. tostring(k) .. "]"
	end
	return nil
end

local function serializeValue(v: any, indent: string): string?
	local t = typeof(v)
	if t == "string" then
		return quote(v)
	elseif t == "number" then
		return formatNumber(v)
	elseif t == "boolean" or t == "EnumItem" then
		return tostring(v)
	elseif t == "Color3" then
		return string.format(
			"Color3.fromRGB(%d, %d, %d)",
			math.round(v.R * 255),
			math.round(v.G * 255),
			math.round(v.B * 255)
		)
	elseif t == "Vector2" then
		return string.format("Vector2.new(%s, %s)", formatNumber(v.X), formatNumber(v.Y))
	elseif t == "Vector3" then
		return string.format("Vector3.new(%s, %s, %s)", formatNumber(v.X), formatNumber(v.Y), formatNumber(v.Z))
	elseif t == "UDim2" then
		return string.format(
			"UDim2.new(%s, %s, %s, %s)",
			formatNumber(v.X.Scale),
			formatNumber(v.X.Offset),
			formatNumber(v.Y.Scale),
			formatNumber(v.Y.Offset)
		)
	elseif t == "table" then
		local inner = indent .. "\t"
		local lines = {}
		local count = #v
		for i = 1, count do
			table.insert(lines, inner .. (serializeValue(v[i], inner) or "nil") .. ",")
		end
		local keys = {}
		for k in next, v do
			local isListIndex = typeof(k) == "number" and k >= 1 and k <= count and k == math.floor(k)
			if not isListIndex then
				table.insert(keys, k)
			end
		end
		table.sort(keys, keyLess)
		for _, k in keys do
			local ks, vs = keyString(k), serializeValue(v[k], inner)
			if ks and vs then
				table.insert(lines, inner .. ks .. " = " .. vs .. ",")
			end
		end
		if #lines == 0 then
			return "{}"
		end
		return "{\n" .. table.concat(lines, "\n") .. "\n" .. indent .. "}"
	end
	return nil -- functions, Instances and the like can't be written back
end

-- Writes the known keys in `order` first (with their comments), then any
-- other keys the table has, so nothing hand-added gets lost.
local function emitFields(
	lines: { string },
	tbl: { [any]: any },
	order: { string },
	indent: string,
	comments: { [string]: string }?,
	skip: { [any]: boolean }?
)
	local done = {}
	for _, key in order do
		done[key] = true
		local value = tbl[key]
		local text = if value ~= nil then serializeValue(value, indent) else nil
		if text then
			local comment = comments and comments[key]
			table.insert(lines, indent .. key .. " = " .. text .. "," .. (if comment then " -- " .. comment else ""))
		end
	end
	local extra = {}
	for key in next, tbl do
		if not done[key] and not (skip and skip[key]) then
			table.insert(extra, key)
		end
	end
	table.sort(extra, keyLess)
	for _, key in extra do
		local ks, vs = keyString(key), serializeValue(tbl[key], indent)
		if ks and vs then
			table.insert(lines, indent .. ks .. " = " .. vs .. ",")
		end
	end
end

local function buildSource(data: any, header: string): string
	local lines = { header, "", "return {", "\tSettings = {" }
	emitFields(lines, data.Settings, SETTINGS_ORDER, "\t\t", SETTINGS_COMMENTS)
	table.insert(lines, "\t},")
	table.insert(lines, "")
	table.insert(lines, "\tStages = {")

	local keys = {}
	for key in next, data.Stages do
		table.insert(keys, key)
	end
	table.sort(keys, keyLess)

	local highest = 0
	for _, key in keys do
		local stage = data.Stages[key]
		local ks = keyString(key)
		if ks then
			if typeof(key) == "number" then
				highest = math.max(highest, key)
			end
			if typeof(stage) == "table" then
				table.insert(lines, "\t\t" .. ks .. " = {")
				if stage.Name ~= nil then
					table.insert(lines, "\t\t\tName = " .. (serializeValue(stage.Name, "\t\t\t") or "nil") .. ",")
				end
				if stage.DefaultImage ~= nil then
					table.insert(
						lines,
						"\t\t\tDefaultImage = " .. (serializeValue(stage.DefaultImage, "\t\t\t") or "nil") .. ","
					)
				else
					table.insert(lines, '\t\t\tDefaultImage = nil, -- e.g. "rbxassetid://123456789"')
				end
				emitFields(lines, stage, {}, "\t\t\t", nil, { Name = true, DefaultImage = true, Sections = true })
				table.insert(lines, "\t\t\tSections = {")
				for _, section in ipairs(stage.Sections) do
					if typeof(section) == "table" then
						table.insert(lines, "\t\t\t\t{")
						emitFields(lines, section, SECTION_ORDER, "\t\t\t\t\t")
						table.insert(lines, "\t\t\t\t},")
					end
				end
				table.insert(lines, "\t\t\t},")
				table.insert(lines, "\t\t},")
			else
				local vs = serializeValue(stage, "\t\t")
				if vs then
					table.insert(lines, "\t\t" .. ks .. " = " .. vs .. ",")
				end
			end
			table.insert(lines, "")
		end
	end

	-- A worked example for people editing the file by hand
	local n = highest + 1
	table.insert(lines, string.format("\t\t-- Example: a story that plays before stage %d", n))
	table.insert(lines, string.format("\t\t-- [%d] = {", n))
	table.insert(lines, string.format('\t\t-- \tName = "Stage %d title",', n))
	table.insert(lines, '\t\t-- \tDefaultImage = "rbxassetid://123456789",')
	table.insert(lines, "\t\t-- \tSections = {")
	table.insert(lines, string.format('\t\t-- \t\t{ Text = "First line of the stage %d story." },', n))
	table.insert(lines, '\t\t-- \t\t{ Speaker = "Milo", Text = "Something Milo says.", Image = 123456789 },')
	table.insert(lines, "\t\t-- \t},")
	table.insert(lines, "\t\t-- },")
	table.insert(lines, "\t},")

	emitFields(lines, data, {}, "\t", nil, { Settings = true, Stages = true })
	table.insert(lines, "}")
	return table.concat(lines, "\n") .. "\n"
end

-- The comment block at the top of StoryData, kept as-is when saving.
local function extractHeader(source: string): string
	local lines = string.split((string.gsub(source, "\r\n", "\n")), "\n")
	local kept = {}
	local i = 1
	while i <= #lines do
		local line = lines[i]
		local trimmed = trim(line)
		if trimmed == "" then
			table.insert(kept, "")
		elseif string.sub(trimmed, 1, 2) == "--" then
			table.insert(kept, line)
			local eq = string.match(trimmed, "^%-%-%[(=*)%[")
			if eq then
				-- A --[[ block comment ]] can run over several lines
				local close = "]" .. eq .. "]"
				if not string.find(string.sub(trimmed, #eq + 5), close, 1, true) then
					i += 1
					while i <= #lines do
						table.insert(kept, lines[i])
						if string.find(lines[i], close, 1, true) then
							break
						end
						i += 1
					end
				end
			end
		else
			break
		end
		i += 1
	end
	while #kept > 0 and kept[#kept] == "" do
		table.remove(kept)
	end
	while #kept > 0 and kept[1] == "" do
		table.remove(kept, 1)
	end
	if #kept == 0 then
		return DEFAULT_HEADER
	end
	local header = table.concat(kept, "\n")
	if not string.find(header, "Story Editor", 1, true) then
		header ..= "\n--\n" .. EDITOR_TIP
	end
	return header
end

---------------------------------------------------------------------------
-- Reading StoryData
---------------------------------------------------------------------------
local function findModule(): ModuleScript?
	local module = ReplicatedStorage:FindFirstChild(MODULE_NAME)
	if module and module:IsA("ModuleScript") then
		return module
	end
	return nil
end

-- What the script editor shows, including edits that aren't committed yet.
local function readSource(module: ModuleScript): string
	local ok, source = pcall(function()
		return ScriptEditorService:GetEditorSource(module)
	end)
	if ok and typeof(source) == "string" then
		return source
	end
	return module.Source
end

-- require() caches by instance, so run the text in a fresh throwaway copy.
-- When it fails, require() only says "Requested module experienced an error
-- while loading". The real mistake (with its line number) goes to the Output,
-- so catch it there.
local function runModuleSource(source: string): (boolean, any)
	local copy = Instance.new("ModuleScript")
	copy.Name = MODULE_NAME
	copy.Source = source
	local logged: string? = nil
	local prefix = MODULE_NAME .. ":"
	local connection = LogService.MessageOut:Connect(function(message, messageType)
		if logged == nil and messageType == Enum.MessageType.MessageError and string.sub(message, 1, #prefix) == prefix then
			logged = message
		end
	end)
	local ok, result = pcall(require, copy)
	if not ok and logged == nil then
		task.wait() -- the Output line can arrive a moment after require() gives up
	end
	connection:Disconnect()
	copy:Destroy()
	if not ok then
		if logged then
			local line, problem = string.match(logged, "^" .. MODULE_NAME .. ":(%d+): (.*)$")
			result = if line then "Line " .. line .. ": " .. problem else logged
		else
			result = "There's a mistake in the script."
		end
	end
	return ok, result
end

local function normalize(raw: any): any
	if typeof(raw) ~= "table" then
		error("StoryData should return a table, but it returned " .. typeof(raw), 0)
	end
	local data = deepCopy(raw)
	if typeof(data.Settings) ~= "table" then
		data.Settings = {}
	end
	if typeof(data.Stages) ~= "table" then
		data.Stages = {}
	end
	for _, stage in next, data.Stages do
		if typeof(stage) == "table" and typeof(stage.Sections) ~= "table" then
			stage.Sections = {}
		end
	end
	return data
end

local function writeSource(module: ModuleScript, source: string): (boolean, string?)
	local ok, err = pcall(function()
		ScriptEditorService:UpdateSourceAsync(module, function()
			return source
		end)
	end)
	if ok then
		return true, nil
	end
	local ok2, err2 = pcall(function()
		module.Source = source
	end)
	if ok2 then
		return true, nil
	end
	return false, tostring(err2 or err)
end

local function beginRecording(name: string): string?
	local ok, id = pcall(function()
		return ChangeHistoryService:TryBeginRecording(name, name)
	end)
	return if ok then id else nil
end

local function endRecording(id: string?)
	if id then
		pcall(function()
			ChangeHistoryService:FinishRecording(id, Enum.FinishRecordingOperation.Commit)
		end)
	else
		pcall(function()
			ChangeHistoryService:SetWaypoint("Story Editor")
		end)
	end
end

---------------------------------------------------------------------------
-- Text fitting: the same page splitting StoryPlayer does, at 1280x720
---------------------------------------------------------------------------
local function paginate(text: string, hasSpeaker: boolean): { string }
	local width = REF_TEXT_WIDTH
	local height = if hasSpeaker then REF_TEXT_HEIGHT_SPEAKER else REF_TEXT_HEIGHT_NARRATION
	local function fits(s: string): boolean
		return TextService:GetTextSize(s, REF_TEXT_SIZE, GAME_TEXT_FONT, Vector2.new(width, 100000)).Y <= height
	end
	if fits(text) then
		return { text }
	end
	local pages = {}
	local current = ""
	for _, word in string.split(text, " ") do
		local candidate = if current == "" then word else current .. " " .. word
		if current == "" or fits(candidate) then
			current = candidate
		else
			table.insert(pages, current)
			current = word
		end
	end
	if current ~= "" then
		table.insert(pages, current)
	end
	return pages
end

---------------------------------------------------------------------------
-- Studio theme
---------------------------------------------------------------------------
local studioSettings = settings().Studio

local function color(name: string, modifier: string?): Color3
	local ok, result = pcall(function()
		return studioSettings.Theme:GetColor(
			(Enum.StudioStyleGuideColor :: any)[name],
			(Enum.StudioStyleGuideModifier :: any)[modifier or "Default"]
		)
	end)
	return if ok then result else Color3.fromRGB(128, 128, 128)
end

local themeHooks: { { inst: Instance, apply: () -> () } } = {}

local function onTheme(inst: Instance, apply: () -> ())
	table.insert(themeHooks, { inst = inst, apply = apply })
	apply()
end

local function pruneTheme()
	for i = #themeHooks, 1, -1 do
		if themeHooks[i].inst.Parent == nil then
			table.remove(themeHooks, i)
		end
	end
end

studioSettings.ThemeChanged:Connect(function()
	pruneTheme()
	for _, hook in themeHooks do
		hook.apply()
	end
end)

local function paint(inst: Instance, prop: string, colorName: string, modifier: string?)
	onTheme(inst, function()
		(inst :: any)[prop] = color(colorName, modifier)
	end)
end

local UI_FONT, UI_FONT_SEMI, UI_FONT_BOLD = Enum.Font.SourceSans, Enum.Font.SourceSansSemibold, Enum.Font.SourceSansBold
pcall(function()
	local regular, medium, bold = Enum.Font.BuilderSans, Enum.Font.BuilderSansMedium, Enum.Font.BuilderSansBold
	UI_FONT, UI_FONT_SEMI, UI_FONT_BOLD = regular, medium, bold
end)

---------------------------------------------------------------------------
-- UI building blocks
---------------------------------------------------------------------------
local function make(className: string, props: { [string]: any }, parent: Instance?): any
	local obj = Instance.new(className)
	for k, v in props do
		(obj :: any)[k] = v
	end
	if parent then
		obj.Parent = parent
	end
	return obj
end

local function corner(parent: Instance, radius: number)
	make("UICorner", { CornerRadius = UDim.new(0, radius) }, parent)
end

local function onClick(button: GuiButton, fn: () -> ())
	button.Activated:Connect(function()
		if button.Active then
			fn()
		end
	end)
end

local function makeLabel(parent: Instance, text: string, props: { [string]: any }, colorName: string?): TextLabel
	local label = make("TextLabel", {
		BackgroundTransparency = 1,
		Font = UI_FONT,
		TextSize = 14,
		Text = text,
		TextXAlignment = Enum.TextXAlignment.Left,
		TextYAlignment = Enum.TextYAlignment.Center,
	}, parent)
	for k, v in props do
		(label :: any)[k] = v
	end
	paint(label, "TextColor3", colorName or "MainText")
	return label
end

-- kind: nil for a normal button, "primary" (blue) or "danger" (red text)
local function makeButton(parent: Instance, text: string, width: number, kind: string?): TextButton
	local button = make("TextButton", {
		AutoButtonColor = false,
		BorderSizePixel = 0,
		Size = UDim2.fromOffset(width, 26),
		Font = UI_FONT_SEMI,
		TextSize = 14,
		Text = text,
	}, parent)
	corner(button, 4)
	local stroke = make("UIStroke", { ApplyStrokeMode = Enum.ApplyStrokeMode.Border, Thickness = 1 }, button)
	local hovered, pressed = false, false
	local function refresh()
		local enabled = button.Active
		local mod = if not enabled then "Disabled" elseif pressed then "Pressed" elseif hovered then "Hover" else "Default"
		if kind == "primary" then
			button.BackgroundColor3 = color("MainButton", mod)
			button.TextColor3 = Color3.new(1, 1, 1)
			stroke.Color = color("MainButton", mod)
		else
			button.BackgroundColor3 = color("Button", mod)
			button.TextColor3 = if kind == "danger" then color("ErrorText") else color("ButtonText", mod)
			stroke.Color = color("ButtonBorder", mod)
		end
		button.TextTransparency = if enabled then 0 else 0.5
	end
	button.MouseEnter:Connect(function()
		hovered = true
		refresh()
	end)
	button.MouseLeave:Connect(function()
		hovered, pressed = false, false
		refresh()
	end)
	button.MouseButton1Down:Connect(function()
		pressed = true
		refresh()
	end)
	button.MouseButton1Up:Connect(function()
		pressed = false
		refresh()
	end)
	button:GetPropertyChangedSignal("Active"):Connect(refresh)
	onTheme(button, refresh)
	return button
end

-- A button that asks "are you sure?" by changing its text for 3 seconds.
local function confirmClick(button: TextButton, normalText: string, confirmText: string, action: () -> ())
	local armedAt = -math.huge
	onClick(button, function()
		if os.clock() - armedAt > 3 then
			armedAt = os.clock()
			button.Text = confirmText
			local myArm = armedAt
			task.delay(3, function()
				if armedAt == myArm then
					button.Text = normalText
				end
			end)
			return
		end
		armedAt = -math.huge
		button.Text = normalText
		action()
	end)
end

local function makeTextBox(parent: Instance, props: { [string]: any }?): TextBox
	local box = make("TextBox", {
		BorderSizePixel = 0,
		ClearTextOnFocus = false,
		ClipsDescendants = true,
		Font = UI_FONT,
		TextSize = 15,
		Text = "",
		PlaceholderText = "",
		TextXAlignment = Enum.TextXAlignment.Left,
		Size = UDim2.fromScale(1, 1),
	}, parent)
	if props then
		for k, v in props do
			(box :: any)[k] = v
		end
	end
	corner(box, 4)
	local vertical = if box.MultiLine then 6 else 0
	make("UIPadding", {
		PaddingLeft = UDim.new(0, 8),
		PaddingRight = UDim.new(0, 8),
		PaddingTop = UDim.new(0, vertical),
		PaddingBottom = UDim.new(0, vertical),
	}, box)
	local stroke = make("UIStroke", { ApplyStrokeMode = Enum.ApplyStrokeMode.Border, Thickness = 1 }, box)
	local focused = false
	local function refresh()
		box.BackgroundColor3 = color("InputFieldBackground")
		box.TextColor3 = color("MainText")
		box.PlaceholderColor3 = color("DimmedText")
		stroke.Color = if focused then color("MainButton") else color("InputFieldBorder")
	end
	box.Focused:Connect(function()
		focused = true
		refresh()
	end)
	box.FocusLost:Connect(function()
		focused = false
		refresh()
	end)
	onTheme(box, refresh)
	return box
end

local function makeGroup(parent: Instance, order: number, title: string): (Frame, TextLabel)
	local group = make("Frame", {
		BackgroundTransparency = 1,
		Size = UDim2.fromScale(1, 0),
		AutomaticSize = Enum.AutomaticSize.Y,
		LayoutOrder = order,
	}, parent)
	make("UIListLayout", { SortOrder = Enum.SortOrder.LayoutOrder, Padding = UDim.new(0, 10) }, group)
	local header = makeLabel(group, title, {
		Size = UDim2.new(1, 0, 0, 18),
		Font = UI_FONT_BOLD,
		TextSize = 13,
		LayoutOrder = 0,
	}, "SubText")
	return group, header
end

-- A label, a holder for the input (returned), and an optional hint under it.
local function makeField(group: Instance, order: number, labelText: string, hintText: string?, height: number?): (Frame, TextLabel?)
	local field = make("Frame", {
		BackgroundTransparency = 1,
		Size = UDim2.fromScale(1, 0),
		AutomaticSize = Enum.AutomaticSize.Y,
		LayoutOrder = order,
	}, group)
	make("UIListLayout", { SortOrder = Enum.SortOrder.LayoutOrder, Padding = UDim.new(0, 4) }, field)
	makeLabel(field, labelText, {
		Size = UDim2.new(1, 0, 0, 16),
		Font = UI_FONT_SEMI,
		TextSize = 14,
		LayoutOrder = 1,
	}, "MainText")
	local holder = make("Frame", {
		BackgroundTransparency = 1,
		Size = UDim2.new(1, 0, 0, height or 28),
		LayoutOrder = 2,
	}, field)
	local hint = nil
	if hintText then
		hint = makeLabel(field, hintText, {
			Size = UDim2.fromScale(1, 0),
			AutomaticSize = Enum.AutomaticSize.Y,
			TextWrapped = true,
			TextSize = 13,
			LayoutOrder = 3,
		}, "DimmedText")
	end
	return holder, hint
end

-- An image id box with "Pick..." and "Use selected" buttons beside it.
local function makeImageField(group: Instance, order: number, labelText: string, hintText: string): (TextBox, TextButton, TextButton)
	local holder = makeField(group, order, labelText, hintText)
	local box = makeTextBox(holder, {
		Size = UDim2.new(1, -166, 1, 0),
		PlaceholderText = "e.g. 123456789",
	})
	local buttons = make("Frame", {
		AnchorPoint = Vector2.new(1, 0),
		Position = UDim2.fromScale(1, 0),
		Size = UDim2.new(0, 158, 1, 0),
		BackgroundTransparency = 1,
	}, holder)
	make("UIListLayout", {
		FillDirection = Enum.FillDirection.Horizontal,
		HorizontalAlignment = Enum.HorizontalAlignment.Right,
		VerticalAlignment = Enum.VerticalAlignment.Center,
		SortOrder = Enum.SortOrder.LayoutOrder,
		Padding = UDim.new(0, 6),
	}, buttons)
	local pick = makeButton(buttons, "Pick...", 56)
	pick.LayoutOrder = 1
	local fromSelection = makeButton(buttons, "Use selected", 96)
	fromSelection.LayoutOrder = 2
	return box, pick, fromSelection
end

local function makeScroller(parent: Instance, props: { [string]: any }): ScrollingFrame
	local scroller = make("ScrollingFrame", {
		BackgroundTransparency = 1,
		BorderSizePixel = 0,
		CanvasSize = UDim2.new(),
		AutomaticCanvasSize = Enum.AutomaticSize.Y,
		ScrollingDirection = Enum.ScrollingDirection.Y,
		ScrollBarThickness = 6,
		VerticalScrollBarInset = Enum.ScrollBarInset.ScrollBar,
	}, parent)
	for k, v in props do
		(scroller :: any)[k] = v
	end
	paint(scroller, "ScrollBarImageColor3", "ScrollBar")
	return scroller
end

local function rule(parent: Instance, props: { [string]: any }): Frame
	local line = make("Frame", { BorderSizePixel = 0 }, parent)
	for k, v in props do
		(line :: any)[k] = v
	end
	paint(line, "BackgroundColor3", "Border")
	return line
end

---------------------------------------------------------------------------
-- Toolbar button and window
---------------------------------------------------------------------------
local toolbar = plugin:CreateToolbar("DreamWeaver")
local toggleButton = toolbar:CreateButton(
	"DreamWeaverStoryEditor",
	"Write and preview the stories that play before each stage",
	"",
	"Story Editor"
)
toggleButton.ClickableWhenViewportHidden = true

local widget = plugin:CreateDockWidgetPluginGui(
	"DreamWeaverStoryEditor",
	DockWidgetPluginGuiInfo.new(Enum.InitialDockState.Float, false, false, 1080, 680, 720, 460)
)
widget.Name = "DreamWeaverStoryEditor"
widget.Title = "Story Editor"
widget.ZIndexBehavior = Enum.ZIndexBehavior.Sibling

local TOP_H, BANNER_H, STATUS_H, LIST_W = 40, 30, 24, 262

local root = make("Frame", { Name = "Root", Size = UDim2.fromScale(1, 1), BorderSizePixel = 0 }, widget)
paint(root, "BackgroundColor3", "MainBackground")

-- Top bar: stage tabs on the left, file actions on the right
local topBar = make("Frame", { Name = "TopBar", Size = UDim2.new(1, 0, 0, TOP_H), BorderSizePixel = 0 }, root)
paint(topBar, "BackgroundColor3", "Titlebar")
rule(topBar, { Position = UDim2.new(0, 0, 1, -1), Size = UDim2.new(1, 0, 0, 1) })

local stageTabs = make("ScrollingFrame", {
	Name = "StageTabs",
	Position = UDim2.fromOffset(8, 6),
	Size = UDim2.new(1, -310, 0, 28),
	BackgroundTransparency = 1,
	BorderSizePixel = 0,
	CanvasSize = UDim2.new(),
	AutomaticCanvasSize = Enum.AutomaticSize.X,
	ScrollingDirection = Enum.ScrollingDirection.X,
	ScrollBarThickness = 0,
}, topBar)
make("UIListLayout", {
	FillDirection = Enum.FillDirection.Horizontal,
	SortOrder = Enum.SortOrder.LayoutOrder,
	VerticalAlignment = Enum.VerticalAlignment.Center,
	Padding = UDim.new(0, 4),
}, stageTabs)
local addStageButton = makeButton(stageTabs, "+ Stage", 70)
addStageButton.LayoutOrder = 100000

local topActions = make("Frame", {
	AnchorPoint = Vector2.new(1, 0),
	Position = UDim2.new(1, -8, 0, 6),
	Size = UDim2.fromOffset(296, 28),
	BackgroundTransparency = 1,
}, topBar)
make("UIListLayout", {
	FillDirection = Enum.FillDirection.Horizontal,
	HorizontalAlignment = Enum.HorizontalAlignment.Right,
	VerticalAlignment = Enum.VerticalAlignment.Center,
	SortOrder = Enum.SortOrder.LayoutOrder,
	Padding = UDim.new(0, 6),
}, topActions)
local openButton = makeButton(topActions, "Open script", 92)
openButton.LayoutOrder = 1
local reloadButton = makeButton(topActions, "Reload", 92)
reloadButton.LayoutOrder = 2
local saveButton = makeButton(topActions, "Save", 92, "primary")
saveButton.LayoutOrder = 3

-- Banner for "StoryData changed somewhere else" and similar
local banner = make("Frame", {
	Name = "Banner",
	Position = UDim2.fromOffset(0, TOP_H),
	Size = UDim2.new(1, 0, 0, BANNER_H),
	BackgroundColor3 = Color3.fromRGB(255, 205, 77),
	BorderSizePixel = 0,
	Visible = false,
}, root)
local bannerText = make("TextLabel", {
	Position = UDim2.fromOffset(12, 0),
	Size = UDim2.new(1, -132, 1, 0),
	BackgroundTransparency = 1,
	Font = UI_FONT_SEMI,
	TextSize = 14,
	TextColor3 = Color3.fromRGB(45, 32, 0),
	TextXAlignment = Enum.TextXAlignment.Left,
	TextTruncate = Enum.TextTruncate.AtEnd,
	Text = "",
}, banner)
local bannerButton = make("TextButton", {
	AnchorPoint = Vector2.new(1, 0.5),
	Position = UDim2.new(1, -8, 0.5, 0),
	Size = UDim2.fromOffset(110, 22),
	BackgroundColor3 = Color3.fromRGB(45, 32, 0),
	BorderSizePixel = 0,
	Font = UI_FONT_SEMI,
	TextSize = 13,
	TextColor3 = Color3.new(1, 1, 1),
	Text = "Reload",
}, banner)
corner(bannerButton, 4)
local bannerAction: (() -> ())? = nil
bannerButton.Activated:Connect(function()
	if bannerAction then
		bannerAction()
	end
end)

-- Status bar along the bottom
local statusBar = make("Frame", {
	Name = "StatusBar",
	AnchorPoint = Vector2.new(0, 1),
	Position = UDim2.fromScale(0, 1),
	Size = UDim2.new(1, 0, 0, STATUS_H),
	BorderSizePixel = 0,
}, root)
paint(statusBar, "BackgroundColor3", "Titlebar")
rule(statusBar, { Size = UDim2.new(1, 0, 0, 1) })
local statusLabel = make("TextLabel", {
	Position = UDim2.fromOffset(10, 0),
	Size = UDim2.new(1, -20, 1, 0),
	BackgroundTransparency = 1,
	Font = UI_FONT,
	TextSize = 13,
	TextXAlignment = Enum.TextXAlignment.Left,
	TextTruncate = Enum.TextTruncate.AtEnd,
	Text = "",
}, statusBar)
local statusKind = "info"
onTheme(statusLabel, function()
	statusLabel.TextColor3 = if statusKind == "error"
		then color("ErrorText")
		elseif statusKind == "warn" then color("WarningText")
		elseif statusKind == "ok" then Color3.fromRGB(64, 170, 90)
		else color("SubText")
end)
local function setStatus(text: string, kind: string?)
	statusKind = kind or "info"
	statusLabel.Text = text
	statusLabel.TextColor3 = if statusKind == "error"
		then color("ErrorText")
		elseif statusKind == "warn" then color("WarningText")
		elseif statusKind == "ok" then Color3.fromRGB(64, 170, 90)
		else color("SubText")
end

-- Body: section list | editor | preview
local body = make("Frame", { Name = "Body", BackgroundTransparency = 1, Size = UDim2.fromScale(1, 1) }, root)

local listCol = make("Frame", { Name = "Sections", Size = UDim2.new(0, LIST_W, 1, 0), BorderSizePixel = 0 }, body)
paint(listCol, "BackgroundColor3", "MainBackground")
rule(listCol, { AnchorPoint = Vector2.new(1, 0), Position = UDim2.fromScale(1, 0), Size = UDim2.new(0, 1, 1, 0) })
local listHeader = makeLabel(listCol, "SECTIONS", {
	Position = UDim2.fromOffset(12, 10),
	Size = UDim2.new(1, -24, 0, 16),
	Font = UI_FONT_BOLD,
	TextSize = 13,
}, "SubText")
local rowsScroll = makeScroller(listCol, {
	Name = "Rows",
	Position = UDim2.fromOffset(0, 32),
	Size = UDim2.new(1, -1, 1, -(32 + 44)),
})
make("UIListLayout", { SortOrder = Enum.SortOrder.LayoutOrder, Padding = UDim.new(0, 2) }, rowsScroll)
make("UIPadding", {
	PaddingLeft = UDim.new(0, 6),
	PaddingRight = UDim.new(0, 4),
	PaddingTop = UDim.new(0, 2),
	PaddingBottom = UDim.new(0, 8),
}, rowsScroll)
local listButtons = make("Frame", {
	AnchorPoint = Vector2.new(0, 1),
	Position = UDim2.fromScale(0, 1),
	Size = UDim2.new(1, -1, 0, 44),
	BackgroundTransparency = 1,
}, listCol)
rule(listButtons, { Size = UDim2.new(1, 0, 0, 1) })
make("UIListLayout", {
	FillDirection = Enum.FillDirection.Horizontal,
	HorizontalAlignment = Enum.HorizontalAlignment.Center,
	VerticalAlignment = Enum.VerticalAlignment.Center,
	SortOrder = Enum.SortOrder.LayoutOrder,
	Padding = UDim.new(0, 4),
}, listButtons)
local addButton = makeButton(listButtons, "+ Add", 56)
addButton.LayoutOrder = 1
local copyButton = makeButton(listButtons, "Copy", 46)
copyButton.LayoutOrder = 2
local upButton = makeButton(listButtons, "Up", 36)
upButton.LayoutOrder = 3
local downButton = makeButton(listButtons, "Down", 46)
downButton.LayoutOrder = 4
local deleteButton = makeButton(listButtons, "Delete", 54, "danger")
deleteButton.LayoutOrder = 5

local editorCol = makeScroller(body, { Name = "Editor", Position = UDim2.fromOffset(LIST_W, 0) })
make("UIListLayout", { SortOrder = Enum.SortOrder.LayoutOrder, Padding = UDim.new(0, 22) }, editorCol)
make("UIPadding", {
	PaddingLeft = UDim.new(0, 16),
	PaddingRight = UDim.new(0, 16),
	PaddingTop = UDim.new(0, 14),
	PaddingBottom = UDim.new(0, 24),
}, editorCol)

local previewCol = make("Frame", { Name = "Preview", BorderSizePixel = 0 }, body)
paint(previewCol, "BackgroundColor3", "MainBackground")
make("UIPadding", {
	PaddingLeft = UDim.new(0, 16),
	PaddingRight = UDim.new(0, 16),
	PaddingTop = UDim.new(0, 14),
}, previewCol)
local previewEdge = rule(body, { Size = UDim2.new(0, 1, 1, 0) })

-- Shown instead of the body when there's no StoryData (or it has an error)
local emptyState = make("Frame", { Name = "Empty", BackgroundTransparency = 1, Visible = false }, root)
local emptyTitle = makeLabel(emptyState, "", {
	AnchorPoint = Vector2.new(0.5, 1),
	Position = UDim2.new(0.5, 0, 0.5, -30),
	Size = UDim2.new(1, -80, 0, 26),
	Font = UI_FONT_BOLD,
	TextSize = 20,
	TextXAlignment = Enum.TextXAlignment.Center,
}, "MainText")
local emptyText = makeLabel(emptyState, "", {
	AnchorPoint = Vector2.new(0.5, 0),
	Position = UDim2.new(0.5, 0, 0.5, -22),
	Size = UDim2.new(1, -80, 0, 0),
	AutomaticSize = Enum.AutomaticSize.Y,
	TextWrapped = true,
	TextSize = 15,
	TextXAlignment = Enum.TextXAlignment.Center,
}, "SubText")
local emptyButton = makeButton(emptyState, "Create StoryData", 160, "primary")
emptyButton.AnchorPoint = Vector2.new(0.5, 0)
emptyButton.Position = UDim2.new(0.5, 0, 0.5, 40)
emptyButton.Size = UDim2.fromOffset(160, 30)

---------------------------------------------------------------------------
-- Editor column: section, stage and settings fields
---------------------------------------------------------------------------
local noStagesNote = makeLabel(editorCol, 'No stories yet. Press "+ Stage" at the top to write the story that plays before stage 1.', {
	Size = UDim2.fromScale(1, 0),
	AutomaticSize = Enum.AutomaticSize.Y,
	TextWrapped = true,
	TextSize = 15,
	LayoutOrder = 1,
	Visible = false,
}, "SubText")
local noSectionsNote = makeLabel(editorCol, 'This story has no sections yet, so nothing plays before this stage. Press "+ Add" under the list to write the first one.', {
	Size = UDim2.fromScale(1, 0),
	AutomaticSize = Enum.AutomaticSize.Y,
	TextWrapped = true,
	TextSize = 15,
	LayoutOrder = 1,
	Visible = false,
}, "SubText")

local sectionGroup, sectionHeader = makeGroup(editorCol, 2, "SECTION")
local speakerHolder = makeField(sectionGroup, 1, "Speaker", "Leave empty for narration.")
local speakerBox = makeTextBox(speakerHolder, { PlaceholderText = "Narration" })

local textHolder, textHint = makeField(sectionGroup, 2, "Text", " ", 96)
local textBox = makeTextBox(textHolder, {
	MultiLine = true,
	TextWrapped = true,
	TextYAlignment = Enum.TextYAlignment.Top,
	PlaceholderText = "What appears in the dialog box",
})

local imageBox, imagePickButton, imageUseSelectedButton = makeImageField(
	sectionGroup,
	3,
	"Picture",
	"An image asset id. Leave empty to use the stage's default picture."
)
local titleHolder = makeField(sectionGroup, 4, "Title", 'Big words over the picture, e.g. "STAGE 1". Usually empty.')
local titleBox = makeTextBox(titleHolder, { PlaceholderText = "(none)" })

local stageGroup, stageHeader = makeGroup(editorCol, 3, "STAGE")
local stageNumberHolder = makeField(stageGroup, 1, "Plays before stage", "Change the number to move this story to another stage.")
local stageNumberBox = makeTextBox(stageNumberHolder, { Size = UDim2.new(0, 90, 1, 0) })
local stageNameHolder = makeField(stageGroup, 2, "Story name", "Only shown here in the editor.")
local stageNameBox = makeTextBox(stageNameHolder, { PlaceholderText = "e.g. The Radio Tower" })
local defaultImageBox, defaultImagePickButton, defaultImageUseSelectedButton = makeImageField(
	stageGroup,
	3,
	"Default picture",
	"Used by sections that have no picture. Leave empty for the night-sky radio tower scene."
)
local deleteStageHolder = make("Frame", { BackgroundTransparency = 1, Size = UDim2.new(1, 0, 0, 26), LayoutOrder = 4 }, stageGroup)
local deleteStageButton = makeButton(deleteStageHolder, "Delete this story", 130, "danger")

local settingsGroup = makeGroup(editorCol, 4, "PLAYBACK (ALL STAGES)")
local cpsHolder = makeField(settingsGroup, 1, "Typing speed (letters per second)")
local cpsBox = makeTextBox(cpsHolder, { Size = UDim2.new(0, 90, 1, 0), PlaceholderText = tostring(DEFAULT_SETTINGS.CharactersPerSecond) })
local pauseHolder = makeField(settingsGroup, 2, "Pause after . , ! ? : ; (seconds)")
local pauseBox = makeTextBox(pauseHolder, { Size = UDim2.new(0, 90, 1, 0), PlaceholderText = tostring(DEFAULT_SETTINGS.PunctuationPause) })
local nextTextHolder = makeField(settingsGroup, 3, "Button text")
local nextTextBox = makeTextBox(nextTextHolder, { Size = UDim2.new(0, 160, 1, 0), PlaceholderText = DEFAULT_SETTINGS.NextButtonText })
local lastTextHolder = makeField(settingsGroup, 4, "Button text on the very last page")
local lastTextBox = makeTextBox(lastTextHolder, { Size = UDim2.new(0, 160, 1, 0), PlaceholderText = DEFAULT_SETTINGS.LastButtonText })

local skipRow = make("TextButton", {
	AutoButtonColor = false,
	BackgroundTransparency = 1,
	Size = UDim2.new(1, 0, 0, 22),
	Text = "",
	LayoutOrder = 5,
}, settingsGroup)
local skipCheck = make("Frame", { Position = UDim2.fromOffset(0, 2), Size = UDim2.fromOffset(18, 18), BorderSizePixel = 0 }, skipRow)
corner(skipCheck, 3)
local skipCheckStroke = make("UIStroke", { ApplyStrokeMode = Enum.ApplyStrokeMode.Border, Thickness = 1 }, skipCheck)
local skipMark = make("Frame", {
	AnchorPoint = Vector2.new(0.5, 0.5),
	Position = UDim2.fromScale(0.5, 0.5),
	Size = UDim2.fromOffset(10, 10),
	BorderSizePixel = 0,
}, skipCheck)
corner(skipMark, 2)
onTheme(skipCheck, function()
	skipCheck.BackgroundColor3 = color("InputFieldBackground")
	skipCheckStroke.Color = color("InputFieldBorder")
	skipMark.BackgroundColor3 = color("MainButton")
end)
makeLabel(skipRow, 'Show a "Skip" button so players can skip the whole story', {
	Position = UDim2.fromOffset(28, 0),
	Size = UDim2.new(1, -28, 1, 0),
	TextSize = 14,
}, "MainText")

---------------------------------------------------------------------------
-- Preview: the game's story screen at 1280x720, scaled to fit
---------------------------------------------------------------------------
local previewBlock = make("Frame", {
	Name = "PreviewBlock",
	BackgroundTransparency = 1,
	Size = UDim2.fromScale(1, 0),
	AutomaticSize = Enum.AutomaticSize.Y,
}, previewCol)
make("UIListLayout", { SortOrder = Enum.SortOrder.LayoutOrder, Padding = UDim.new(0, 8) }, previewBlock)
makeLabel(previewBlock, "PREVIEW", { Size = UDim2.new(1, 0, 0, 18), Font = UI_FONT_BOLD, TextSize = 13, LayoutOrder = 1 }, "SubText")

local screen = make("Frame", {
	Name = "Screen",
	Size = UDim2.fromOffset(320, 180),
	BackgroundColor3 = Color3.new(0, 0, 0),
	BorderSizePixel = 0,
	ClipsDescendants = true,
	LayoutOrder = 2,
}, previewBlock)
local canvas = make("Frame", {
	Name = "Canvas",
	Size = UDim2.fromOffset(REF_W, REF_H),
	BackgroundColor3 = Color3.new(0, 0, 0),
	BorderSizePixel = 0,
}, screen)
local canvasScale = make("UIScale", { Scale = 0.25 }, canvas)

local imageArea = make("Frame", {
	Name = "ImageArea",
	Size = UDim2.fromScale(1, 2 / 3),
	BackgroundColor3 = Color3.new(0, 0, 0),
	BorderSizePixel = 0,
	ClipsDescendants = true,
}, canvas)

-- The night sky with the radio tower StoryPlayer draws when there's no image
local function buildPlaceholder(parent: Instance): Frame
	local scene = make("Frame", {
		Name = "PlaceholderScene",
		Size = UDim2.fromScale(1, 1),
		BackgroundColor3 = Color3.new(1, 1, 1),
		BorderSizePixel = 0,
	}, parent)
	make("UIGradient", {
		Rotation = 90,
		Color = ColorSequence.new({
			ColorSequenceKeypoint.new(0, Color3.fromRGB(6, 8, 28)),
			ColorSequenceKeypoint.new(0.6, Color3.fromRGB(34, 26, 72)),
			ColorSequenceKeypoint.new(1, Color3.fromRGB(86, 48, 92)),
		}),
	}, scene)

	local rng = Random.new(7)
	for _ = 1, 45 do
		local s = rng:NextInteger(2, 4)
		local star = make("Frame", {
			Name = "Star",
			Position = UDim2.fromScale(rng:NextNumber(), rng:NextNumber() * 0.7),
			Size = UDim2.fromOffset(s, s),
			BackgroundColor3 = Color3.new(1, 1, 1),
			BackgroundTransparency = rng:NextNumber(0, 0.4),
			BorderSizePixel = 0,
		}, scene)
		make("UICorner", { CornerRadius = UDim.new(1, 0) }, star)
		local info = TweenInfo.new(
			rng:NextNumber(0.8, 2),
			Enum.EasingStyle.Sine,
			Enum.EasingDirection.InOut,
			-1,
			true,
			rng:NextNumber(0, 2)
		)
		TweenService:Create(star, info, { BackgroundTransparency = 0.85 }):Play()
	end

	local moon = make("Frame", {
		Name = "Moon",
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromScale(0.2, 0.22),
		Size = UDim2.fromScale(0.12, 0.12),
		BackgroundColor3 = Color3.fromRGB(245, 240, 220),
		BorderSizePixel = 0,
	}, scene)
	make("UIAspectRatioConstraint", { AspectRatio = 1, DominantAxis = Enum.DominantAxis.Height }, moon)
	make("UICorner", { CornerRadius = UDim.new(1, 0) }, moon)

	local silhouette = Color3.fromRGB(5, 5, 12)
	make("Frame", {
		Name = "Ground",
		Position = UDim2.fromScale(0, 0.86),
		Size = UDim2.fromScale(1, 0.14),
		BackgroundColor3 = silhouette,
		BorderSizePixel = 0,
	}, scene)

	local towerX, towerTop, towerBottom = 0.64, 0.12, 0.87
	local height = towerBottom - towerTop
	for _, side in { -1, 1 } do
		make("Frame", {
			Name = "TowerLeg",
			AnchorPoint = Vector2.new(0.5, 0.5),
			Position = UDim2.fromScale(towerX + side * 0.028, towerTop + height / 2),
			Size = UDim2.new(0, 5, height, 0),
			Rotation = -side * 3.2,
			BackgroundColor3 = silhouette,
			BorderSizePixel = 0,
		}, scene)
	end
	for i = 1, 8 do
		make("Frame", {
			Name = "TowerBar",
			AnchorPoint = Vector2.new(0.5, 0.5),
			Position = UDim2.fromScale(towerX, towerTop + height * (i / 9)),
			Size = UDim2.new(0.012 + 0.06 * (i / 9), 0, 0, 3),
			BackgroundColor3 = silhouette,
			BorderSizePixel = 0,
		}, scene)
	end
	local light = make("Frame", {
		Name = "TowerLight",
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromScale(towerX, towerTop - 0.01),
		Size = UDim2.fromOffset(9, 9),
		BackgroundColor3 = Color3.fromRGB(255, 60, 60),
		BorderSizePixel = 0,
	}, scene)
	make("UICorner", { CornerRadius = UDim.new(1, 0) }, light)
	TweenService:Create(
		light,
		TweenInfo.new(0.7, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut, -1, true),
		{ BackgroundTransparency = 0.9 }
	):Play()
	return scene
end

local placeholder = buildPlaceholder(imageArea)

local sceneImage = make("ImageLabel", {
	Name = "SectionImage",
	Size = UDim2.fromScale(1, 1),
	BackgroundTransparency = 1,
	ScaleType = Enum.ScaleType.Crop,
	Visible = false,
}, imageArea)

local sceneTitle = make("TextLabel", {
	Name = "Title",
	AnchorPoint = Vector2.new(0.5, 0.5),
	Position = UDim2.fromScale(0.5, 0.45),
	Size = UDim2.fromScale(0.9, 0.22),
	BackgroundTransparency = 1,
	Font = Enum.Font.GothamBlack,
	TextScaled = true,
	TextColor3 = Color3.new(1, 1, 1),
	TextStrokeTransparency = 0.3,
	Text = "",
	Visible = false,
	ZIndex = 3,
}, imageArea)
make("UITextSizeConstraint", { MaxTextSize = 110 }, sceneTitle)

local sceneSkip = make("TextLabel", {
	Name = "Skip",
	AnchorPoint = Vector2.new(1, 0),
	Position = UDim2.new(1, -16, 0, 16),
	Size = UDim2.fromOffset(84, 34),
	BackgroundColor3 = Color3.new(0, 0, 0),
	BackgroundTransparency = 0.5,
	Font = Enum.Font.GothamBold,
	TextSize = 16,
	TextColor3 = Color3.new(1, 1, 1),
	Text = "Skip",
	ZIndex = 4,
}, imageArea)
make("UICorner", { CornerRadius = UDim.new(0, 8) }, sceneSkip)

local scenePanel = make("Frame", {
	Name = "DialogPanel",
	Position = UDim2.fromScale(0, 2 / 3),
	Size = UDim2.fromScale(1, 1 / 3),
	BackgroundColor3 = PANEL_COLOR,
	BorderSizePixel = 0,
}, canvas)
make("Frame", {
	Name = "TopEdge",
	Size = UDim2.new(1, 0, 0, 3),
	BackgroundColor3 = Color3.new(1, 1, 1),
	BackgroundTransparency = 0.75,
	BorderSizePixel = 0,
}, scenePanel)
local sceneContent = make("Frame", { Name = "Content", Size = UDim2.fromScale(1, 1), BackgroundTransparency = 1 }, scenePanel)
make("UIPadding", {
	PaddingTop = UDim.new(0.1, 0),
	PaddingBottom = UDim.new(0.1, 0),
	PaddingLeft = UDim.new(0.05, 0),
	PaddingRight = UDim.new(0.05, 0),
}, sceneContent)

local sceneSpeaker = make("TextLabel", {
	Name = "Speaker",
	Size = UDim2.fromScale(0.6, 0.2),
	BackgroundTransparency = 1,
	Font = Enum.Font.GothamBold,
	TextScaled = true,
	TextXAlignment = Enum.TextXAlignment.Left,
	TextColor3 = SPEAKER_COLOR,
	Text = "",
}, sceneContent)
make("UITextSizeConstraint", { MaxTextSize = 30 }, sceneSpeaker)

local sceneText = make("TextLabel", {
	Name = "Dialog",
	BackgroundTransparency = 1,
	Font = GAME_TEXT_FONT,
	TextSize = REF_TEXT_SIZE,
	TextWrapped = true,
	TextXAlignment = Enum.TextXAlignment.Left,
	TextYAlignment = Enum.TextYAlignment.Top,
	TextColor3 = Color3.new(1, 1, 1),
	Text = "",
}, sceneContent)

local sceneNext = make("TextLabel", {
	Name = "Next",
	AnchorPoint = Vector2.new(1, 1),
	Position = UDim2.fromScale(1, 1),
	Size = UDim2.fromScale(0.16, 0.2),
	BackgroundColor3 = Color3.new(1, 1, 1),
	Font = Enum.Font.GothamBold,
	TextScaled = true,
	TextColor3 = PANEL_COLOR,
	Text = DEFAULT_SETTINGS.NextButtonText,
}, sceneContent)
make("UICorner", { CornerRadius = UDim.new(0.25, 0) }, sceneNext)
make("UITextSizeConstraint", { MaxTextSize = 24 }, sceneNext)
make("UIPadding", { PaddingTop = UDim.new(0.18, 0), PaddingBottom = UDim.new(0.18, 0) }, sceneNext)

-- Clicking anywhere on the screen works like the game's NEXT button
local sceneClick = make("TextButton", {
	Name = "ClickToAdvance",
	Size = UDim2.fromScale(1, 1),
	BackgroundTransparency = 1,
	Text = "",
	ZIndex = 20,
}, canvas)

local previewInfo = makeLabel(previewBlock, "", {
	Size = UDim2.fromScale(1, 0),
	AutomaticSize = Enum.AutomaticSize.Y,
	TextWrapped = true,
	TextSize = 13,
	LayoutOrder = 3,
}, "SubText")

local playRow = make("Frame", { BackgroundTransparency = 1, Size = UDim2.new(1, 0, 0, 26), LayoutOrder = 4 }, previewBlock)
make("UIListLayout", {
	FillDirection = Enum.FillDirection.Horizontal,
	SortOrder = Enum.SortOrder.LayoutOrder,
	Padding = UDim.new(0, 6),
}, playRow)
local playSectionButton = makeButton(playRow, "Play section", 110, "primary")
playSectionButton.LayoutOrder = 1
local playAllButton = makeButton(playRow, "Play from here", 124)
playAllButton.LayoutOrder = 2

makeLabel(previewBlock, "While it plays, click the picture to finish the typing or go on, like pressing NEXT in the game.", {
	Size = UDim2.fromScale(1, 0),
	AutomaticSize = Enum.AutomaticSize.Y,
	TextWrapped = true,
	TextSize = 13,
	LayoutOrder = 5,
}, "DimmedText")

---------------------------------------------------------------------------
-- State
---------------------------------------------------------------------------
local state = {
	data = nil :: any,
	header = DEFAULT_HEADER,
	loadedSource = nil :: string?,
	stageKey = nil :: number?,
	sectionIndex = 1,
	dirty = false,
	stale = false,
}

local function stageNumbers(): { number }
	local list = {}
	if state.data then
		for key, stage in next, state.data.Stages do
			if typeof(key) == "number" and typeof(stage) == "table" then
				table.insert(list, key)
			end
		end
	end
	table.sort(list)
	return list
end

local function currentStage(): any
	local data = state.data
	if not data or state.stageKey == nil then
		return nil
	end
	local stage = data.Stages[state.stageKey]
	return if typeof(stage) == "table" then stage else nil
end

local function currentSections(): { any }
	local stage = currentStage()
	return if stage then stage.Sections else {}
end

local function currentSection(): any
	local section = currentSections()[state.sectionIndex]
	return if typeof(section) == "table" then section else nil
end

local function storySettings(): any
	return if state.data then state.data.Settings else {}
end

local function imageToText(value: any): string
	if typeof(value) == "number" then
		return formatNumber(value)
	end
	return textOf(value)
end

-- Digits become a number (Image = 123456), anything else stays as typed.
local function parseImage(text: string): any
	local trimmed = trim(text)
	if trimmed == "" then
		return nil
	end
	if string.match(trimmed, "^%d+$") then
		local n = tonumber(trimmed)
		if n and n < 2 ^ 53 then
			return n
		end
	end
	return text
end

---------------------------------------------------------------------------
-- Layout
---------------------------------------------------------------------------
local function fitTextBox()
	local width = textBox.AbsoluteSize.X - 16
	if width <= 0 then
		return
	end
	local measured = TextService:GetTextSize(textBox.Text .. "\n", textBox.TextSize, textBox.Font, Vector2.new(width, 100000))
	textHolder.Size = UDim2.new(1, 0, 0, math.max(96, measured.Y + 16))
end

local function layout()
	local size = root.AbsoluteSize
	local top = TOP_H + (if banner.Visible then BANNER_H else 0)
	body.Position = UDim2.fromOffset(0, top)
	body.Size = UDim2.new(1, 0, 1, -(top + STATUS_H))
	emptyState.Position = body.Position
	emptyState.Size = body.Size

	local rest = math.max(0, size.X - LIST_W)
	local previewWidth
	if rest >= 680 then
		local previewW = math.clamp(math.floor(rest * 0.46), 320, 640)
		local editorW = rest - previewW
		editorCol.Size = UDim2.new(0, editorW, 1, 0)
		previewCol.Visible = true
		previewCol.Position = UDim2.fromOffset(LIST_W + editorW, 0)
		previewCol.Size = UDim2.new(0, previewW, 1, 0)
		previewEdge.Visible = true
		previewEdge.Position = UDim2.fromOffset(LIST_W + editorW, 0)
		previewBlock.Parent = previewCol
		previewWidth = previewW - 32
	else
		-- Narrow window: the preview goes on top of the fields instead
		editorCol.Size = UDim2.new(0, rest, 1, 0)
		previewCol.Visible = false
		previewEdge.Visible = false
		previewBlock.Parent = editorCol
		previewBlock.LayoutOrder = 0
		previewWidth = math.min(rest - 40, 480)
	end
	previewWidth = math.max(previewWidth, 160)
	screen.Size = UDim2.fromOffset(previewWidth, math.floor(previewWidth * REF_H / REF_W))
	canvasScale.Scale = previewWidth / REF_W
	task.defer(fitTextBox)
end

root:GetPropertyChangedSignal("AbsoluteSize"):Connect(layout)

local function showBanner(text: string, buttonText: string, action: () -> ())
	bannerText.Text = text
	bannerButton.Text = buttonText
	bannerAction = action
	banner.Visible = true
	layout()
end

local function hideBanner()
	if banner.Visible then
		banner.Visible = false
		bannerAction = nil
		layout()
	end
end

---------------------------------------------------------------------------
-- Preview rendering and playback
---------------------------------------------------------------------------
local playing = false
local typing = false
local skipTyping = false
local playToken = 0
local clicks = 0

local function refreshPlayButtons()
	local has = currentSection() ~= nil
	playSectionButton.Text = if playing then "Stop" else "Play section"
	playSectionButton.Active = has or playing
	playAllButton.Active = has
end

local function renderScene(section: any, page: string, isLastPage: boolean)
	local stage = currentStage()
	local s = storySettings()

	local id = resolveImage(section and section.Image) or resolveImage(stage and stage.DefaultImage)
	if id then
		sceneImage.Image = id
		sceneImage.Visible = true
		placeholder.Visible = false
	else
		sceneImage.Visible = false
		placeholder.Visible = true
	end

	local speaker = section and section.Speaker
	local hasSpeaker = hasText(speaker)
	sceneSpeaker.Visible = hasSpeaker
	sceneSpeaker.Text = if hasSpeaker then speaker else ""
	if hasSpeaker then
		sceneText.Position = UDim2.fromScale(0, 0.26)
		sceneText.Size = UDim2.fromScale(1, 0.5)
	else
		sceneText.Position = UDim2.fromScale(0, 0)
		sceneText.Size = UDim2.fromScale(1, 0.76)
	end

	local title = section and section.Title
	sceneTitle.Visible = hasText(title)
	sceneTitle.Text = if hasText(title) then title else ""

	sceneSkip.Visible = s.AllowSkip ~= false
	sceneNext.Text = if isLastPage
		then textOf(s.LastButtonText or DEFAULT_SETTINGS.LastButtonText)
		else textOf(s.NextButtonText or DEFAULT_SETTINGS.NextButtonText)
	sceneNext.BackgroundTransparency = 0
	sceneText.Text = page
	sceneText.MaxVisibleGraphemes = -1
end

local function pageNote(pageCount: number): string
	if pageCount > 1 then
		return string.format(
			"Too long for one dialog box, so players see this as %d pages and press NEXT between them.",
			pageCount
		)
	end
	return "Fits in one dialog box."
end

local function renderStatic()
	local section = currentSection()
	if not section then
		renderScene(nil, "", false)
		previewInfo.Text = if currentStage() then "This story has no sections yet." else ""
		return
	end
	local pages = paginate(textOf(section.Text), hasText(section.Speaker))
	local isLast = state.sectionIndex == #currentSections() and #pages == 1
	renderScene(section, pages[1] or "", isLast)
	previewInfo.Text = pageNote(#pages) .. " Shown at 1280 x 720, scaled down."
end

local function stopPlayback()
	playToken += 1
	playing = false
	typing = false
	refreshPlayButtons()
	renderStatic()
end

-- Ends playback but leaves the last page on screen
local function finishPlayback()
	playToken += 1
	playing = false
	typing = false
	refreshPlayButtons()
	previewInfo.Text = "Done. Click the picture to play this section again."
end

local function isPause(ch: string): boolean
	return ch == "." or ch == "," or ch == "!" or ch == "?" or ch == ";" or ch == ":"
end

-- The same typewriter as StoryPlayer, using the speed settings being edited
local function typeOut(page: string, token: number)
	local s = storySettings()
	local cps = tonumber(s.CharactersPerSecond) or DEFAULT_SETTINGS.CharactersPerSecond
	local pause = tonumber(s.PunctuationPause) or DEFAULT_SETTINGS.PunctuationPause
	if cps <= 0 then
		cps = DEFAULT_SETTINGS.CharactersPerSecond
	end

	sceneText.Text = page
	sceneText.MaxVisibleGraphemes = 0
	sceneNext.BackgroundTransparency = 0.45
	local total = utf8.len(page) or #page
	local shown, carry, lastPaused = 0, 0, 0
	typing = true
	skipTyping = false

	while shown < total and not skipTyping and token == playToken do
		carry += RunService.Heartbeat:Wait() * cps
		if token ~= playToken then
			return -- stopped while waiting; the preview has already been redrawn
		end
		while carry >= 1 and shown < total do
			carry -= 1
			shown += 1
		end
		sceneText.MaxVisibleGraphemes = shown

		local offset = utf8.offset(page, shown)
		local ch = if offset then string.sub(page, offset, offset) else ""
		if shown > lastPaused and shown < total and isPause(ch) then
			lastPaused = shown
			local waited = 0
			while waited < pause and not skipTyping and token == playToken do
				waited += RunService.Heartbeat:Wait()
			end
			if token ~= playToken then
				return
			end
			carry = 0
		end
	end

	if token == playToken then
		sceneText.MaxVisibleGraphemes = -1
		sceneNext.BackgroundTransparency = 0
		typing = false
	end
end

local function waitForClick(token: number)
	local start = clicks
	while clicks == start and token == playToken do
		task.wait()
	end
end

local selectSection -- defined below

local function play(fromIndex: number, onlyThis: boolean)
	stopPlayback()
	local sections = currentSections()
	if typeof(sections[fromIndex]) ~= "table" then
		return
	end
	playing = true
	local token = playToken
	refreshPlayButtons()

	task.spawn(function()
		local last = if onlyThis then fromIndex else #sections
		for i = fromIndex, last do
			local section = sections[i]
			if token ~= playToken then
				return
			end
			if typeof(section) ~= "table" then
				continue
			end
			if i ~= state.sectionIndex then
				selectSection(i, true)
			end
			local pages = paginate(textOf(section.Text), hasText(section.Speaker))
			for p, page in pages do
				if token ~= playToken then
					return
				end
				renderScene(section, page, i == #sections and p == #pages)
				previewInfo.Text = string.format("Playing section %d of %d", i, #sections)
					.. (if #pages > 1 then string.format(", page %d of %d", p, #pages) else "")
				typeOut(page, token)
				if token ~= playToken then
					return
				end
				if not (onlyThis and p == #pages) then
					waitForClick(token)
				end
			end
		end
		if token == playToken then
			finishPlayback()
		end
	end)
end

sceneClick.Activated:Connect(function()
	if playing then
		if typing then
			skipTyping = true
		else
			clicks += 1
		end
	elseif currentSection() then
		play(state.sectionIndex, true)
	end
end)

onClick(playSectionButton, function()
	if playing then
		stopPlayback()
	else
		play(state.sectionIndex, true)
	end
end)

onClick(playAllButton, function()
	play(state.sectionIndex, false)
end)

---------------------------------------------------------------------------
-- Section list and stage tabs
---------------------------------------------------------------------------
type Row = { button: TextButton, num: TextLabel, who: TextLabel, snippet: TextLabel, hovered: boolean }
local rows: { Row } = {}

local function paintRow(i: number)
	local row = rows[i]
	if not row then
		return
	end
	local selected = i == state.sectionIndex
	local mod = if selected then "Selected" elseif row.hovered then "Hover" else "Default"
	row.button.BackgroundColor3 = color("Item", mod)
	row.button.BackgroundTransparency = if selected or row.hovered then 0 else 1
	local textMod = if selected then "Selected" else "Default"
	row.who.TextColor3 = color("MainText", textMod)
	row.snippet.TextColor3 = color(if selected then "MainText" else "SubText", textMod)
	row.num.TextColor3 = color(if selected then "MainText" else "DimmedText", textMod)
end

local function updateRow(i: number)
	local row = rows[i]
	local section = currentSections()[i]
	if not row or typeof(section) ~= "table" then
		return
	end
	local who = if hasText(section.Speaker) then section.Speaker else "Narration"
	if hasText(section.Title) then
		who ..= "   [" .. section.Title .. "]"
	end
	local snippet = string.gsub(textOf(section.Text), "%s+", " ")
	row.who.Text = who
	row.snippet.Text = if snippet == "" then "(no text yet)" else snippet
	row.who.Font = if hasText(section.Speaker) then UI_FONT_BOLD else UI_FONT_SEMI
end

local function scrollRowIntoView(i: number)
	task.defer(function()
		local row = rows[i]
		if not row then
			return
		end
		local top = row.button.AbsolutePosition.Y - rowsScroll.AbsolutePosition.Y + rowsScroll.CanvasPosition.Y
		local bottom = top + row.button.AbsoluteSize.Y
		local view = rowsScroll.AbsoluteWindowSize.Y
		if top < rowsScroll.CanvasPosition.Y then
			rowsScroll.CanvasPosition = Vector2.new(0, math.max(0, top - 4))
		elseif bottom > rowsScroll.CanvasPosition.Y + view then
			rowsScroll.CanvasPosition = Vector2.new(0, bottom - view + 8)
		end
	end)
end

local function rebuildRows()
	for _, row in rows do
		row.button:Destroy()
	end
	table.clear(rows)
	pruneTheme()

	for i, section in ipairs(currentSections()) do
		if typeof(section) ~= "table" then
			continue
		end
		local button = make("TextButton", {
			Name = "Section" .. i,
			AutoButtonColor = false,
			BorderSizePixel = 0,
			Text = "",
			Size = UDim2.new(1, 0, 0, 46),
			LayoutOrder = i,
		}, rowsScroll)
		corner(button, 4)
		local row: Row = {
			button = button,
			num = make("TextLabel", {
				BackgroundTransparency = 1,
				Position = UDim2.fromOffset(6, 0),
				Size = UDim2.new(0, 24, 1, 0),
				Font = UI_FONT_SEMI,
				TextSize = 13,
				TextXAlignment = Enum.TextXAlignment.Right,
				Text = tostring(i),
			}, button),
			who = make("TextLabel", {
				BackgroundTransparency = 1,
				Position = UDim2.fromOffset(38, 5),
				Size = UDim2.new(1, -44, 0, 18),
				Font = UI_FONT_BOLD,
				TextSize = 14,
				TextXAlignment = Enum.TextXAlignment.Left,
				TextTruncate = Enum.TextTruncate.AtEnd,
				Text = "",
			}, button),
			snippet = make("TextLabel", {
				BackgroundTransparency = 1,
				Position = UDim2.fromOffset(38, 23),
				Size = UDim2.new(1, -44, 0, 18),
				Font = UI_FONT,
				TextSize = 13,
				TextXAlignment = Enum.TextXAlignment.Left,
				TextTruncate = Enum.TextTruncate.AtEnd,
				Text = "",
			}, button),
			hovered = false,
		}
		rows[i] = row
		button.MouseEnter:Connect(function()
			row.hovered = true
			paintRow(i)
		end)
		button.MouseLeave:Connect(function()
			row.hovered = false
			paintRow(i)
		end)
		button.Activated:Connect(function()
			selectSection(i)
		end)
		onTheme(button, function()
			paintRow(i)
		end)
		updateRow(i)
	end
	listHeader.Text = if currentStage() then string.format("SECTIONS  (%d)", #rows) else "SECTIONS"
end

local tabButtons: { TextButton } = {}
local selectStage -- defined below

local function stageLabel(key: number): string
	local stage = state.data and state.data.Stages[key]
	local name = stage and stage.Name
	if hasText(name) then
		return string.format("Stage %d  ·  %s", key, name)
	end
	return "Stage " .. key
end

local function rebuildStageTabs()
	for _, tab in tabButtons do
		tab:Destroy()
	end
	table.clear(tabButtons)
	pruneTheme()

	for order, key in stageNumbers() do
		local tab = make("TextButton", {
			AutoButtonColor = false,
			BorderSizePixel = 0,
			AutomaticSize = Enum.AutomaticSize.X,
			Size = UDim2.fromOffset(0, 26),
			Font = UI_FONT_SEMI,
			TextSize = 14,
			Text = stageLabel(key),
			LayoutOrder = order,
		}, stageTabs)
		corner(tab, 4)
		make("UIPadding", { PaddingLeft = UDim.new(0, 12), PaddingRight = UDim.new(0, 12) }, tab)
		local hovered = false
		local function paintTab()
			local selected = key == state.stageKey
			if selected then
				tab.BackgroundColor3 = color("MainButton")
				tab.TextColor3 = Color3.new(1, 1, 1)
			else
				tab.BackgroundColor3 = color("Button", if hovered then "Hover" else "Default")
				tab.TextColor3 = color("ButtonText")
			end
		end
		tab.MouseEnter:Connect(function()
			hovered = true
			paintTab()
		end)
		tab.MouseLeave:Connect(function()
			hovered = false
			paintTab()
		end)
		tab.Activated:Connect(function()
			selectStage(key)
		end)
		tab:SetAttribute("StageKey", key)
		onTheme(tab, paintTab)
		table.insert(tabButtons, tab)
	end
	addStageButton.Active = state.data ~= nil
end

local function updateStageTabText()
	for _, tab in tabButtons do
		local key = tab:GetAttribute("StageKey")
		if typeof(key) == "number" then
			tab.Text = stageLabel(key)
		end
	end
end

---------------------------------------------------------------------------
-- Form
---------------------------------------------------------------------------
local function refreshListButtons()
	local count = #currentSections()
	local hasSection = currentSection() ~= nil
	addButton.Active = currentStage() ~= nil
	copyButton.Active = hasSection
	deleteButton.Active = hasSection
	upButton.Active = hasSection and state.sectionIndex > 1
	downButton.Active = hasSection and state.sectionIndex < count
end

local function updateTextHint()
	local section = currentSection()
	if not (section and textHint) then
		return
	end
	local text = textOf(section.Text)
	local letters = utf8.len(text) or #text
	local pages = #paginate(text, hasText(section.Speaker))
	textHint.Text = string.format("%d letters · ", letters)
		.. (if pages > 1 then string.format("shows as %d pages", pages) else "fits on one page")
		.. ". Long text is split onto extra pages automatically."
end

local function refreshSkipCheck()
	skipMark.Visible = storySettings().AllowSkip ~= false
end

local function numberSettingText(key: string): string
	local value = storySettings()[key]
	if typeof(value) == "number" then
		return formatNumber(value)
	end
	return textOf(value)
end

local function refreshForm()
	local data = state.data
	local stage = currentStage()
	local section = currentSection()
	local sections = currentSections()

	noStagesNote.Visible = data ~= nil and stage == nil
	noSectionsNote.Visible = stage ~= nil and #sections == 0
	sectionGroup.Visible = section ~= nil
	stageGroup.Visible = stage ~= nil

	if section then
		sectionHeader.Text = string.format("SECTION %d OF %d", state.sectionIndex, #sections)
		speakerBox.Text = textOf(section.Speaker)
		textBox.Text = textOf(section.Text)
		imageBox.Text = imageToText(section.Image)
		titleBox.Text = textOf(section.Title)
	end
	if stage then
		stageHeader.Text = string.format("STAGE %d STORY", state.stageKey :: number)
		stageNumberBox.Text = tostring(state.stageKey)
		stageNameBox.Text = textOf(stage.Name)
		defaultImageBox.Text = imageToText(stage.DefaultImage)
	end
	local s = storySettings()
	cpsBox.Text = numberSettingText("CharactersPerSecond")
	pauseBox.Text = numberSettingText("PunctuationPause")
	nextTextBox.Text = textOf(s.NextButtonText)
	lastTextBox.Text = textOf(s.LastButtonText)
	refreshSkipCheck()
	updateTextHint()
	refreshListButtons()
	refreshPlayButtons()
	task.defer(fitTextBox)
end

local function refreshChrome()
	saveButton.Active = state.data ~= nil and state.dirty
	reloadButton.Active = true
	openButton.Active = findModule() ~= nil
	widget.Title = if state.dirty then "Story Editor  -  unsaved changes" else "Story Editor"
end

local function markDirty()
	state.dirty = true
	refreshChrome()
	setStatus("Unsaved changes. Press Save to write them into StoryData.", "warn")
end

-- Called after any edit to the current section
local function sectionEdited()
	if playing then
		stopPlayback()
	else
		renderStatic()
	end
	markDirty()
	updateRow(state.sectionIndex)
	updateTextHint()
end

function selectSection(i: number, fromPlayback: boolean?)
	local count = #currentSections()
	local previous = state.sectionIndex
	state.sectionIndex = math.clamp(i, 1, math.max(count, 1))
	paintRow(previous)
	paintRow(state.sectionIndex)
	refreshForm()
	scrollRowIntoView(state.sectionIndex)
	if not fromPlayback then
		stopPlayback()
	end
end

function selectStage(key: number?)
	state.stageKey = key
	state.sectionIndex = 1
	rebuildStageTabs()
	rebuildRows()
	refreshForm()
	stopPlayback()
	rowsScroll.CanvasPosition = Vector2.zero
	editorCol.CanvasPosition = Vector2.zero
end

-- Text boxes write straight into the data as you type. The check against
-- the current value means setting a box from code never counts as an edit.
local function bindSectionText(box: TextBox, key: string, emptyMeansNil: boolean, parse: ((string) -> any)?, show: ((any) -> string)?)
	local shown = show or textOf
	box:GetPropertyChangedSignal("Text"):Connect(function()
		local section = currentSection()
		if not section or box.Text == shown(section[key]) then
			return
		end
		local value: any = if parse then parse(box.Text) else box.Text
		if emptyMeansNil and (value == nil or (typeof(value) == "string" and trim(value) == "")) then
			value = nil
		end
		if section[key] == value then
			return
		end
		section[key] = value
		sectionEdited()
	end)
end

bindSectionText(speakerBox, "Speaker", true)
bindSectionText(textBox, "Text", false)
bindSectionText(imageBox, "Image", true, parseImage, imageToText)
bindSectionText(titleBox, "Title", true)

textBox:GetPropertyChangedSignal("Text"):Connect(fitTextBox)
textBox:GetPropertyChangedSignal("AbsoluteSize"):Connect(fitTextBox)

stageNameBox:GetPropertyChangedSignal("Text"):Connect(function()
	local stage = currentStage()
	if not stage or stageNameBox.Text == textOf(stage.Name) then
		return
	end
	local value = if trim(stageNameBox.Text) == "" then nil else stageNameBox.Text
	if stage.Name == value then
		return
	end
	stage.Name = value
	markDirty()
	updateStageTabText()
end)

defaultImageBox:GetPropertyChangedSignal("Text"):Connect(function()
	local stage = currentStage()
	if not stage or defaultImageBox.Text == imageToText(stage.DefaultImage) then
		return
	end
	local value = parseImage(defaultImageBox.Text)
	if stage.DefaultImage == value then
		return
	end
	stage.DefaultImage = value
	markDirty()
	if playing then
		stopPlayback()
	else
		renderStatic()
	end
end)

stageNumberBox.FocusLost:Connect(function()
	local data = state.data
	local oldKey = state.stageKey
	if not data or oldKey == nil then
		return
	end
	local n = tonumber(trim(stageNumberBox.Text))
	if n == oldKey then
		stageNumberBox.Text = tostring(oldKey)
		return
	end
	if not n or n < 1 or n ~= math.floor(n) then
		setStatus("The stage number has to be a whole number, 1 or more.", "error")
		stageNumberBox.Text = tostring(oldKey)
		return
	end
	if data.Stages[n] ~= nil then
		setStatus(string.format("Stage %d already has a story. Delete or move that one first.", n), "error")
		stageNumberBox.Text = tostring(oldKey)
		return
	end
	data.Stages[n] = data.Stages[oldKey]
	data.Stages[oldKey] = nil
	state.stageKey = n
	markDirty()
	rebuildStageTabs()
	refreshForm()
	setStatus(string.format("Moved the story to stage %d. Press Save to keep it.", n), "warn")
end)

local function setSetting(key: string, value: any)
	local data = state.data
	if not data or data.Settings[key] == value then
		return
	end
	data.Settings[key] = value
	markDirty()
	if playing then
		stopPlayback()
	else
		renderStatic()
	end
end

local function bindNumberSetting(box: TextBox, key: string, minimum: number, problem: string)
	box.FocusLost:Connect(function()
		if not state.data then
			return
		end
		local text = trim(box.Text)
		if text == "" then
			setSetting(key, nil)
			return
		end
		local n = tonumber(text)
		if not n or n < minimum or (minimum > 0 and n == 0) then
			setStatus(problem, "error")
			box.Text = numberSettingText(key)
			return
		end
		setSetting(key, n)
		box.Text = numberSettingText(key)
	end)
end

bindNumberSetting(cpsBox, "CharactersPerSecond", 1, "Typing speed has to be a number, 1 or more.")
bindNumberSetting(pauseBox, "PunctuationPause", 0, "The pause has to be a number of seconds, 0 or more.")

local function bindTextSetting(box: TextBox, key: string)
	box:GetPropertyChangedSignal("Text"):Connect(function()
		if not state.data or box.Text == textOf(storySettings()[key]) then
			return
		end
		setSetting(key, if box.Text == "" then nil else box.Text)
	end)
end

bindTextSetting(nextTextBox, "NextButtonText")
bindTextSetting(lastTextBox, "LastButtonText")

onClick(skipRow, function()
	if not state.data then
		return
	end
	local allow = storySettings().AllowSkip ~= false
	setSetting("AllowSkip", not allow)
	refreshSkipCheck()
end)

-- Pictures
local function imageFromStudioSelection(): (any, string?)
	local selected = Selection:Get()[1]
	if not selected then
		return nil, "Select a Decal, Texture, ImageLabel or ImageButton in the Explorer first."
	end
	local value: any = nil
	pcall(function()
		if selected:IsA("Decal") then -- Texture is a kind of Decal
			value = (selected :: any).Texture
		elseif selected:IsA("ImageLabel") or selected:IsA("ImageButton") then
			value = (selected :: any).Image
		elseif selected:IsA("MeshPart") then
			value = (selected :: any).TextureID
		end
	end)
	if typeof(value) ~= "string" or value == "" then
		return nil, selected.Name .. " doesn't have an image to use."
	end
	local id = string.match(value, "^rbxassetid://(%d+)$") or string.match(value, "[?&][iI][dD]=(%d+)")
	if id then
		return tonumber(id), nil
	end
	return value, nil
end

local function promptImage(): any
	local ok, id = pcall(function()
		return plugin:PromptForExistingAssetId("Image")
	end)
	if not ok then
		setStatus("Couldn't open the image picker: " .. tostring(id), "error")
		return nil
	end
	if typeof(id) == "number" and id > 0 then
		return id
	end
	return nil
end

local function wireImageButtons(box: TextBox, pick: TextButton, fromSelection: TextButton)
	onClick(pick, function()
		local id = promptImage()
		if id then
			box.Text = imageToText(id)
		end
	end)
	onClick(fromSelection, function()
		local value, problem = imageFromStudioSelection()
		if value == nil then
			setStatus(problem or "Nothing to use.", "error")
			return
		end
		box.Text = imageToText(value)
		setStatus("Picture set from " .. Selection:Get()[1].Name .. ".", "ok")
	end)
end

wireImageButtons(imageBox, imagePickButton, imageUseSelectedButton)
wireImageButtons(defaultImageBox, defaultImagePickButton, defaultImageUseSelectedButton)

---------------------------------------------------------------------------
-- Section and stage actions
---------------------------------------------------------------------------
local function insertSection(at: number, section: any)
	local sections = currentSections()
	at = math.clamp(at, 1, #sections + 1)
	table.insert(sections, at, section)
	markDirty()
	rebuildRows()
	selectSection(at)
end

onClick(addButton, function()
	if not currentStage() then
		return
	end
	local at = if currentSection() then state.sectionIndex + 1 else #currentSections() + 1
	insertSection(at, { Text = "" })
	textBox:CaptureFocus()
end)

onClick(copyButton, function()
	local section = currentSection()
	if section then
		insertSection(state.sectionIndex + 1, deepCopy(section))
		setStatus("Copied the section. The copy is selected.", "warn")
	end
end)

local function moveSection(delta: number)
	local sections = currentSections()
	local i = state.sectionIndex
	local j = i + delta
	if not sections[i] or not sections[j] then
		return
	end
	sections[i], sections[j] = sections[j], sections[i]
	markDirty()
	rebuildRows()
	selectSection(j)
end

onClick(upButton, function()
	moveSection(-1)
end)
onClick(downButton, function()
	moveSection(1)
end)

confirmClick(deleteButton, "Delete", "Sure?", function()
	local sections = currentSections()
	if not currentSection() then
		return
	end
	table.remove(sections, state.sectionIndex)
	markDirty()
	rebuildRows()
	selectSection(math.min(state.sectionIndex, #sections))
end)

onClick(addStageButton, function()
	local data = state.data
	if not data then
		return
	end
	local numbers = stageNumbers()
	local n = (numbers[#numbers] or 0) + 1
	data.Stages[n] = { Sections = { { Text = "" } } }
	markDirty()
	selectStage(n)
	stageNameBox:CaptureFocus()
	setStatus(string.format("Added a story for stage %d. Give it a name and write its first section.", n), "warn")
end)

confirmClick(deleteStageButton, "Delete this story", "Really delete it?", function()
	local data = state.data
	if not data or state.stageKey == nil then
		return
	end
	local removed = state.stageKey
	data.Stages[removed] = nil
	markDirty()
	selectStage(stageNumbers()[1])
	setStatus(string.format("Deleted the stage %d story. Save to make it stick, or Reload to get it back.", removed), "warn")
end)

---------------------------------------------------------------------------
-- Loading, saving and watching StoryData
---------------------------------------------------------------------------
local load -- defined below

local function openScript()
	local module = findModule()
	if module then
		plugin:OpenScript(module)
	end
end

local emptyAction: () -> () = function() end
emptyButton.Activated:Connect(function()
	emptyAction()
end)

local function createModule()
	if findModule() then
		load()
		return
	end
	local data = {
		Settings = deepCopy(DEFAULT_SETTINGS),
		Stages = {
			[1] = { Name = "Stage 1", Sections = { { Text = "The first line of the story." } } },
		},
	}
	local recording = beginRecording("Create StoryData")
	local module = Instance.new("ModuleScript")
	module.Name = MODULE_NAME
	module.Source = buildSource(data, DEFAULT_HEADER)
	module.Parent = ReplicatedStorage
	endRecording(recording)
	load()
	setStatus("Created ReplicatedStorage.StoryData with a first story to start from.", "ok")
end

local function showEmpty(kind: string, message: string?)
	body.Visible = false
	emptyState.Visible = true
	stageTabs.Visible = false
	if kind == "missing" then
		emptyTitle.Text = "No StoryData yet"
		emptyText.Text = "The Story Editor works on a ModuleScript called StoryData in ReplicatedStorage. "
			.. "Create one to start writing, or Reload once it's there."
		emptyButton.Text = "Create StoryData"
		emptyAction = createModule
	else
		emptyTitle.Text = "StoryData has an error"
		emptyText.Text = (message or "It didn't load.")
			.. "\n\nFix it in the script (the Output window has the details), then press Reload."
		emptyButton.Text = "Open script"
		emptyAction = openScript
	end
	refreshChrome()
end

local function showEditor()
	body.Visible = true
	emptyState.Visible = false
	stageTabs.Visible = true
end

local function save()
	local data = state.data
	if not data then
		return
	end
	local module = findModule()
	if not module then
		setStatus("ReplicatedStorage.StoryData is gone, so there is nowhere to save. Press Reload.", "error")
		return
	end
	local source = buildSource(data, state.header)
	local ok, result = runModuleSource(source)
	if not ok or typeof(result) ~= "table" then
		setStatus("Didn't save: the new StoryData wouldn't load (" .. tostring(result) .. ").", "error")
		return
	end
	local recording = beginRecording("Save story")
	state.loadedSource = source
	local wrote, problem = writeSource(module, source)
	endRecording(recording)
	if not wrote then
		setStatus("Couldn't save: " .. tostring(problem), "error")
		return
	end
	state.dirty = false
	hideBanner()
	refreshChrome()
	setStatus("Saved into ReplicatedStorage.StoryData at " .. os.date("%H:%M") .. ".", "ok")
end

-- Watch StoryData for edits made somewhere else (the script editor, a
-- Team Create collaborator) and pick them up.
local watched: ModuleScript? = nil
local watchConnection: RBXScriptConnection? = nil
local checkQueued = false

local function checkForOutsideChange()
	checkQueued = false
	local module = watched
	if not module or not module.Parent then
		return
	end
	local source = readSource(module)
	if source == state.loadedSource then
		-- Back to the version shown here (say, a typo was fixed), so a
		-- warning about it is out of date
		if banner.Visible then
			hideBanner()
			setStatus("StoryData matches the editor again.", "info")
		end
		return
	end
	if state.dirty then
		showBanner("StoryData was changed outside the editor. Reload to get that version (your unsaved edits here will be lost).", "Reload", function()
			load()
		end)
	elseif widget.Enabled then
		load(true)
	else
		state.stale = true
	end
end

local function queueCheck()
	if not checkQueued then
		checkQueued = true
		task.delay(0.8, checkForOutsideChange)
	end
end

local function watch(module: ModuleScript?)
	if watched == module then
		return
	end
	if watchConnection then
		watchConnection:Disconnect()
		watchConnection = nil
	end
	watched = module
	if module then
		watchConnection = module:GetPropertyChangedSignal("Source"):Connect(queueCheck)
	end
end

pcall(function()
	ScriptEditorService.TextDocumentDidChange:Connect(function(document)
		local ok, script = pcall(function()
			return document:GetScript()
		end)
		if ok and script ~= nil and script == watched then
			queueCheck()
		end
	end)
end)

-- quiet: a background reload; if StoryData is mid-edit and broken, keep
-- showing the last good version instead of an error page.
function load(quiet: boolean?)
	hideBanner()
	state.stale = false
	local module = findModule()
	watch(module)
	if not module then
		state.data = nil
		state.dirty = false
		state.loadedSource = nil
		stopPlayback()
		showEmpty("missing")
		setStatus("There's no StoryData in ReplicatedStorage.")
		return
	end

	local source = readSource(module)
	local ok, result = runModuleSource(source)
	if ok then
		ok, result = pcall(normalize, result)
	end
	if not ok then
		local message = tostring(result)
		if quiet and state.data then
			showBanner("StoryData has an error right now, so this shows the last version that worked.", "Open script", openScript)
			setStatus(message, "error")
		else
			state.data = nil
			state.dirty = false
			state.loadedSource = nil
			stopPlayback()
			showEmpty("error", message)
			setStatus(message, "error")
		end
		return
	end

	state.data = result
	state.header = extractHeader(source)
	state.loadedSource = source
	state.dirty = false

	local numbers = stageNumbers()
	if state.stageKey == nil or typeof(result.Stages[state.stageKey]) ~= "table" then
		state.stageKey = numbers[1]
		state.sectionIndex = 1
	end
	state.sectionIndex = math.clamp(state.sectionIndex, 1, math.max(#currentSections(), 1))

	showEditor()
	rebuildStageTabs()
	rebuildRows()
	refreshForm()
	refreshChrome()
	stopPlayback()
	scrollRowIntoView(state.sectionIndex)
	setStatus(
		string.format(
			"%s ReplicatedStorage.StoryData: %d %s.",
			if quiet then "Picked up changes to" else "Loaded",
			#numbers,
			if #numbers == 1 then "story" else "stories"
		),
		"info"
	)
end

onClick(saveButton, save)
onClick(openButton, openScript)

-- Reload asks first when it would throw away edits
local reloadArmedAt = -math.huge
onClick(reloadButton, function()
	if state.dirty and os.clock() - reloadArmedAt > 3 then
		reloadArmedAt = os.clock()
		reloadButton.Text = "Discard edits?"
		local myArm = reloadArmedAt
		task.delay(3, function()
			if reloadArmedAt == myArm then
				reloadButton.Text = "Reload"
			end
		end)
		return
	end
	reloadArmedAt = -math.huge
	reloadButton.Text = "Reload"
	load()
end)

ReplicatedStorage.ChildAdded:Connect(function(child)
	if child.Name == MODULE_NAME and child:IsA("ModuleScript") and state.data == nil and widget.Enabled then
		task.defer(load)
	end
end)
ReplicatedStorage.ChildRemoved:Connect(function(child)
	if child ~= watched then
		return
	end
	if state.dirty then
		showBanner("StoryData was removed from ReplicatedStorage. Saving needs it back.", "Reload", function()
			load()
		end)
	elseif widget.Enabled then
		task.defer(load)
	else
		state.stale = true
	end
	refreshChrome()
end)

---------------------------------------------------------------------------
-- Opening and closing
---------------------------------------------------------------------------
toggleButton.Click:Connect(function()
	widget.Enabled = not widget.Enabled
end)

widget:GetPropertyChangedSignal("Enabled"):Connect(function()
	toggleButton:SetActive(widget.Enabled)
	if widget.Enabled then
		if state.data == nil or (state.stale and not state.dirty) then
			load()
		end
	elseif playing then
		stopPlayback()
	end
end)

plugin.Unloading:Connect(function()
	playToken += 1
	if watchConnection then
		watchConnection:Disconnect()
	end
end)

toggleButton:SetActive(widget.Enabled)
setStatus("Open a stage's story to start editing.")
refreshChrome()
layout()
if widget.Enabled then
	task.defer(load)
end
