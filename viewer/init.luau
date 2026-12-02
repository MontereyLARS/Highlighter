--!strict

--[[
	An in-game viewer for the syntax highlighting presets. Each preset is a
	small Luau file under presets, grouped into one folder per category, that
	isolates a single highlighting behavior. Rojo builds every preset twice
	from that one file, once as a ModuleScript under presets and once as a
	StringValue holding the file's text under sources, through the sync rule
	in sources.project.json. Game scripts cannot read a ModuleScript's
	Source, so the StringValue is what the viewer shows, and the test suite
	checks the two against each other where Source is readable.

	The viewer lists the presets by category and shows the selected one in a
	single highlighted TextBox inside a ScrollingFrame. The TextBox stays
	editable so a preset can be tweaked in place, and selecting the preset
	again restores it. The up and down arrow keys step through the list while
	the TextBox is not focused.
]]

const ReplicatedStorage = game:GetService("ReplicatedStorage")
const UserInputService = game:GetService("UserInputService")

const HighlighterModule = ReplicatedStorage:WaitForChild("Packages"):WaitForChild("Highlighter")
const Highlighter = require(HighlighterModule)
const Types = require(HighlighterModule:WaitForChild("types"))
-- The theme owns the canonical token name list, which the legend walks.
const Theme = require(HighlighterModule:WaitForChild("theme"))

export type Preset = {
	-- The preset's path below the presets folder, like "strings/escapes".
	path: string,
	-- The folder path the preset sits in, or "" for a preset at the top.
	category: string,
	title: string,
	module: ModuleScript,
	source: string,
}

export type Viewer = {
	presets: { Preset },
	textBox: TextBox,
	select: (preset: Preset) -> (),
	getSelected: () -> Preset?,
	destroy: () -> (),
}

-- Where the presets live in the repository, shown above the source so a
-- preset is easy to find on disk.
const REPOSITORY_FOLDER = "viewer/presets"

-- Background and custom never come out of the built-in lexer, so the
-- legend leaves them out.
const UNLEXED_TOKENS: { [string]: boolean } = {
	background = true,
	custom = true,
}

const SIDEBAR_WIDTH = 260
const HEADER_HEIGHT = 56
const ROW_HEIGHT = 26
const CATEGORY_HEIGHT = 30
const PADDING = 12
const CODE_TEXT_SIZE = 18
const UI_TEXT_SIZE = 16

const CODE_FONT = Font.fromEnum(Enum.Font.RobotoMono)
const UI_FONT = Font.fromEnum(Enum.Font.BuilderSans)
const UI_BOLD_FONT = Font.fromEnum(Enum.Font.BuilderSansBold)

const ScriptViewer = {}

-- The presets are built into the place and never change at runtime, so they
-- load once and every caller shares the same Preset tables.
local loadedPresets: { Preset }? = nil

--[[
	Turns a file name like "library-members" into a title like "Library members".
]]
const function titleFor(name: string): string
	const spaced = string.gsub(name, "-", " ")
	return (string.gsub(spaced, "^%l", string.upper))
end

--[[
	Collects every preset in path order, pairing each ModuleScript with the
	StringValue Rojo built from the same file. A ModuleScript without one
	means the two trees drifted, which errors rather than showing a preset
	that has no source.
]]
function ScriptViewer.loadPresets(): { Preset }
	if loadedPresets ~= nil then
		return loadedPresets
	end
	const presets: { Preset } = {}

	const function visit(presetParent: Instance, sourceParent: Instance, folderPath: string)
		const children = presetParent:GetChildren()
		table.sort(children, function(a: Instance, b: Instance)
			return a.Name < b.Name
		end)

		for _, child in children do
			const path = if folderPath == "" then child.Name else `{folderPath}/{child.Name}`
			const sourceChild = sourceParent:FindFirstChild(child.Name)
			if child:IsA("Folder") then
				assert(sourceChild ~= nil and sourceChild:IsA("Folder"), `no source folder for presets/{path}`)
				visit(child, sourceChild, path)
			elseif child:IsA("ModuleScript") then
				assert(sourceChild ~= nil and sourceChild:IsA("StringValue"), `no source for preset {path}`)
				table.insert(presets, {
					path = path,
					category = folderPath,
					title = titleFor(child.Name),
					module = child,
					source = (sourceChild :: StringValue).Value,
				})
			end
		end
	end

	visit(script:WaitForChild("presets"), script:WaitForChild("sources"), "")
	loadedPresets = table.freeze(presets)
	return presets
end

--[[
	Creates an Instance of the given class with the given properties, parented last.
]]
const function create(className: string, properties: { [string]: any }, parent: Instance?): any
	const instance: any = Instance.new(className)
	for key, value in properties do
		instance[key] = value
	end
	instance.Parent = parent
	return instance
end

--[[
	Builds the viewer inside the given parent, usually a ScreenGui, and shows
	the first preset.
]]
function ScriptViewer.mount(parent: Instance): Viewer
	const presets = ScriptViewer.loadPresets()

	const background = Highlighter.getTokenColor("background")
	const chromeColor = background:Lerp(Color3.new(0, 0, 0), 0.3)
	const selectedColor = background:Lerp(Color3.new(1, 1, 1), 0.08)
	const textColor = Highlighter.getTokenColor("iden")
	const mutedColor = Highlighter.getTokenColor("comment")
	const idleColor = Highlighter.getTokenColor("operator")

	const root: Frame = create("Frame", {
		Name = "ScriptViewer",
		Size = UDim2.fromScale(1, 1),
		BackgroundColor3 = chromeColor,
		BorderSizePixel = 0,
	}, parent)

	-- The sidebar lists every preset under its category's heading.
	const sidebar: Frame = create("Frame", {
		Name = "Sidebar",
		Size = UDim2.new(0, SIDEBAR_WIDTH, 1, 0),
		BackgroundTransparency = 1,
	}, root)

	const title: TextLabel = create("TextLabel", {
		Name = "Title",
		Size = UDim2.new(1, 0, 0, HEADER_HEIGHT),
		BackgroundTransparency = 1,
		FontFace = UI_BOLD_FONT,
		TextSize = 20,
		TextColor3 = textColor,
		TextXAlignment = Enum.TextXAlignment.Left,
		Text = `Highlighter presets ({#presets})`,
	}, sidebar)
	create("UIPadding", {
		PaddingLeft = UDim.new(0, PADDING),
		PaddingRight = UDim.new(0, PADDING),
	}, title)

	const list: ScrollingFrame = create("ScrollingFrame", {
		Name = "PresetList",
		Position = UDim2.fromOffset(0, HEADER_HEIGHT),
		Size = UDim2.new(1, 0, 1, -HEADER_HEIGHT),
		BackgroundTransparency = 1,
		BorderSizePixel = 0,
		CanvasSize = UDim2.new(),
		AutomaticCanvasSize = Enum.AutomaticSize.Y,
		ScrollingDirection = Enum.ScrollingDirection.Y,
		ScrollBarThickness = 6,
		ScrollBarImageColor3 = mutedColor,
	}, sidebar)
	create("UIListLayout", {
		SortOrder = Enum.SortOrder.LayoutOrder,
	}, list)
	create("UIPadding", {
		PaddingBottom = UDim.new(0, PADDING),
	}, list)

	-- The main panel stacks the header, the code, and the token legend, and
	-- the code takes whatever height the other two leave.
	const main: Frame = create("Frame", {
		Name = "Main",
		Position = UDim2.fromOffset(SIDEBAR_WIDTH, 0),
		Size = UDim2.new(1, -SIDEBAR_WIDTH, 1, 0),
		BackgroundColor3 = background,
		BorderSizePixel = 0,
	}, root)
	create("UIListLayout", {
		SortOrder = Enum.SortOrder.LayoutOrder,
	}, main)

	const header: Frame = create("Frame", {
		Name = "Header",
		LayoutOrder = 1,
		Size = UDim2.new(1, 0, 0, HEADER_HEIGHT),
		BackgroundColor3 = chromeColor,
		BorderSizePixel = 0,
	}, main)
	create("UIPadding", {
		PaddingLeft = UDim.new(0, PADDING),
		PaddingRight = UDim.new(0, PADDING),
		PaddingTop = UDim.new(0, 8),
		PaddingBottom = UDim.new(0, 8),
	}, header)
	const presetTitle: TextLabel = create("TextLabel", {
		Name = "PresetTitle",
		Size = UDim2.fromScale(1, 0.55),
		BackgroundTransparency = 1,
		FontFace = UI_BOLD_FONT,
		TextSize = 20,
		TextColor3 = textColor,
		TextXAlignment = Enum.TextXAlignment.Left,
		TextTruncate = Enum.TextTruncate.AtEnd,
	}, header)
	const presetPath: TextLabel = create("TextLabel", {
		Name = "PresetPath",
		Position = UDim2.fromScale(0, 0.55),
		Size = UDim2.fromScale(1, 0.45),
		BackgroundTransparency = 1,
		FontFace = CODE_FONT,
		TextSize = 14,
		TextColor3 = mutedColor,
		TextXAlignment = Enum.TextXAlignment.Left,
		TextTruncate = Enum.TextTruncate.AtEnd,
	}, header)

	const codeFrame: ScrollingFrame = create("ScrollingFrame", {
		Name = "Code",
		LayoutOrder = 2,
		Size = UDim2.fromScale(1, 0),
		BackgroundTransparency = 1,
		BorderSizePixel = 0,
		CanvasSize = UDim2.new(),
		AutomaticCanvasSize = Enum.AutomaticSize.XY,
		ScrollBarThickness = 8,
		ScrollBarImageColor3 = mutedColor,
	}, main)
	create("UIFlexItem", {
		FlexMode = Enum.UIFlexMode.Fill,
	}, codeFrame)
	create("UIPadding", {
		PaddingLeft = UDim.new(0, PADDING),
		PaddingRight = UDim.new(0, PADDING),
		PaddingTop = UDim.new(0, PADDING),
		PaddingBottom = UDim.new(0, PADDING),
	}, codeFrame)

	-- Every preset shares this one TextBox. It sizes itself to the source so
	-- the ScrollingFrame scrolls both ways, and it stays transparent so the
	-- panel behind it provides the code background.
	const textBox: TextBox = create("TextBox", {
		Name = "Source",
		Size = UDim2.new(),
		AutomaticSize = Enum.AutomaticSize.XY,
		BackgroundTransparency = 1,
		FontFace = CODE_FONT,
		TextSize = CODE_TEXT_SIZE,
		MultiLine = true,
		ClearTextOnFocus = false,
		TextWrapped = false,
		Text = "",
	}, codeFrame)

	-- The legend shows each token kind's name in its own color, so a color
	-- in the code can be matched to the kind the lexer gave it.
	const legend: Frame = create("Frame", {
		Name = "Legend",
		LayoutOrder = 3,
		Size = UDim2.fromScale(1, 0),
		AutomaticSize = Enum.AutomaticSize.Y,
		BackgroundColor3 = chromeColor,
		BorderSizePixel = 0,
	}, main)
	create("UIListLayout", {
		FillDirection = Enum.FillDirection.Horizontal,
		Wraps = true,
		Padding = UDim.new(0, 16),
		SortOrder = Enum.SortOrder.LayoutOrder,
	}, legend)
	create("UIPadding", {
		PaddingLeft = UDim.new(0, PADDING),
		PaddingRight = UDim.new(0, PADDING),
		PaddingTop = UDim.new(0, 8),
		PaddingBottom = UDim.new(0, 8),
	}, legend)
	for index, tokenName in Theme.tokenNames do
		if UNLEXED_TOKENS[tokenName] then
			continue
		end
		create("TextLabel", {
			Name = tokenName,
			LayoutOrder = index,
			AutomaticSize = Enum.AutomaticSize.XY,
			BackgroundTransparency = 1,
			FontFace = CODE_FONT,
			TextSize = 14,
			TextColor3 = Highlighter.getTokenColor(tokenName :: Types.TokenName),
			Text = tokenName,
		}, legend)
	end

	-- One row per preset, with a heading whenever the category changes.
	const rows: { [Preset]: TextButton } = {}
	local selected: Preset? = nil
	local cleanupHighlight: (() -> ())? = nil
	local layoutOrder = 0
	local currentCategory: string? = nil

	const function selectPreset(preset: Preset)
		-- The map's indexer claims every read succeeds, so the annotation
		-- widens the result back to optional for the check.
		const row: TextButton? = rows[preset]
		assert(row ~= nil, "selectPreset expects a preset from ScriptViewer.loadPresets")
		const previous = selected
		if previous ~= nil then
			rows[previous].BackgroundTransparency = 1
			rows[previous].TextColor3 = idleColor
		end
		selected = preset
		rows[preset].BackgroundTransparency = 0
		rows[preset].TextColor3 = textColor

		presetTitle.Text = preset.title
		presetPath.Text = `{REPOSITORY_FOLDER}/{preset.path}.luau`

		-- Passing src writes the source into the TextBox and rebuilds its
		-- labels in one step, and repeat calls reuse the same highlight.
		cleanupHighlight = Highlighter.highlight({
			textObject = textBox,
			src = preset.source,
		})
		codeFrame.CanvasPosition = Vector2.zero
	end

	for _, preset in presets do
		if preset.category ~= currentCategory then
			currentCategory = preset.category
			if preset.category ~= "" then
				layoutOrder += 1
				const heading: TextLabel = create("TextLabel", {
					Name = `Category_{preset.category}`,
					LayoutOrder = layoutOrder,
					Size = UDim2.new(1, 0, 0, CATEGORY_HEIGHT),
					BackgroundTransparency = 1,
					FontFace = UI_BOLD_FONT,
					TextSize = 13,
					TextColor3 = mutedColor,
					TextXAlignment = Enum.TextXAlignment.Left,
					TextYAlignment = Enum.TextYAlignment.Bottom,
					Text = string.upper((string.gsub(preset.category, "[-/]", " "))),
				}, list)
				create("UIPadding", {
					PaddingLeft = UDim.new(0, PADDING),
					PaddingBottom = UDim.new(0, 4),
				}, heading)
			end
		end

		layoutOrder += 1
		const row: TextButton = create("TextButton", {
			Name = preset.path,
			LayoutOrder = layoutOrder,
			Size = UDim2.new(1, 0, 0, ROW_HEIGHT),
			AutoButtonColor = false,
			BackgroundColor3 = selectedColor,
			BackgroundTransparency = 1,
			BorderSizePixel = 0,
			FontFace = UI_FONT,
			TextSize = UI_TEXT_SIZE,
			TextColor3 = idleColor,
			TextXAlignment = Enum.TextXAlignment.Left,
			TextTruncate = Enum.TextTruncate.AtEnd,
			Text = preset.title,
		}, list)
		create("UIPadding", {
			PaddingLeft = UDim.new(0, PADDING * 2),
			PaddingRight = UDim.new(0, PADDING),
		}, row)
		row.Activated:Connect(function()
			selectPreset(preset)
		end)
		rows[preset] = row
	end

	--[[
		Scrolls the preset list just enough to bring the given row into view.
	]]
	const function revealRow(row: TextButton)
		const top = row.AbsolutePosition.Y - list.AbsolutePosition.Y + list.CanvasPosition.Y
		const bottom = top + row.AbsoluteSize.Y
		const windowHeight = list.AbsoluteWindowSize.Y
		if top < list.CanvasPosition.Y then
			list.CanvasPosition = Vector2.new(0, top)
		elseif bottom > list.CanvasPosition.Y + windowHeight then
			list.CanvasPosition = Vector2.new(0, bottom - windowHeight)
		end
	end

	--[[
		Selects the preset the given number of places away from the current one, wrapping around.
	]]
	const function step(offset: number)
		const current = if selected ~= nil then table.find(presets, selected) else nil
		const index = ((current or 1) - 1 + offset) % #presets + 1
		selectPreset(presets[index])
		revealRow(rows[presets[index]])
	end

	-- Typing in the TextBox marks input as processed, so the arrow keys only
	-- step through the list while it is not focused.
	const inputConnection = UserInputService.InputBegan:Connect(function(input: InputObject, processed: boolean)
		if processed or #presets == 0 then
			return
		end
		if input.KeyCode == Enum.KeyCode.Down then
			step(1)
		elseif input.KeyCode == Enum.KeyCode.Up then
			step(-1)
		end
	end)

	if #presets > 0 then
		selectPreset(presets[1])
	end

	return {
		presets = presets,
		textBox = textBox,
		select = selectPreset,
		getSelected = function(): Preset?
			return selected
		end,
		destroy = function()
			inputConnection:Disconnect()
			if cleanupHighlight ~= nil then
				cleanupHighlight()
			end
			root:Destroy()
		end,
	}
end

return table.freeze(ScriptViewer)
