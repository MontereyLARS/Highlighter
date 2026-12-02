--!strict
--!optimize 2

--[[
	Everything Instance-facing in the highlighter lives here. This module owns
	the per TextObject state, builds and positions the line labels, wires up
	the connections that keep highlights in sync, and tears it all down when a
	TextObject goes away.
]]

const types = require(script.Parent.types)
const Theme = require(script.Parent.theme)
const RichText = require(script.Parent.richtext)

const defaultLexer = require(script.Parent.lexer) :: types.Lexer

const textObjectData: { [types.TextObject]: types.ObjectData } = {}
const cleanups: { [types.TextObject]: () -> () } = {}

const Labels = {}

-- The probe lays out two lines, so the line height it reports is the
-- distance from one line's top to the next rather than one line's extent.
const PROBE_NAME = "LineHeightProbe"
const PROBE_TEXT = "M\nM"
const PROBE_LINES = 2

-- Assigned below, once the probe measurement it depends on exists, since
-- the probe's bounds connection realigns through it.
local alignLabels: (textObject: types.TextObject) -> ()

--[[
	Measures the height one line of the textObject's text takes, so the
	labels can stack at exactly the textObject's own line pitch. The textObject's
	own bounds cannot give this for large sources, because the engine caps
	TextBounds and a capped height divided by the line count shrinks every
	line, and reading them right after a Text write also forces a full
	synchronous layout. A hidden probe label in the label folder lays out two
	lines in the same font, size, and line height instead, and the result is
	cached until one of those settings changes. The engine computes bounds
	asynchronously, so they can briefly read as zero or NaN. Rather than
	yielding, an invalid measurement falls back to an estimate from TextSize
	without caching it, and the probe's bounds connection realigns the labels
	once the engine reports real values. Never yielding also keeps label
	population atomic, so rapid text changes cannot interleave their writes.
]]
const function measureLineHeight(textObject: types.TextObject, data: types.ObjectData): number
	const font = textObject.FontFace
	const textSize = textObject.TextSize
	const lineHeight = textObject.LineHeight
	const metrics = data.LineMetrics
	if
		metrics ~= nil
		and metrics.font == font
		and metrics.textSize == textSize
		and metrics.lineHeight == lineHeight
	then
		return metrics.height
	end

	const estimate = textSize * lineHeight
	const lineFolder = textObject:FindFirstChild("SyntaxHighlights")
	if lineFolder == nil then
		return estimate
	end

	-- The annotation widens the field back to optional for the check, and
	-- a probe destroyed along with an old folder counts as missing.
	local probe: TextLabel? = data.Probe
	if probe == nil or probe.Parent ~= lineFolder then
		const newProbe = Instance.new("TextLabel")
		newProbe.Name = PROBE_NAME
		newProbe.AutoLocalize = false
		newProbe.RichText = false
		newProbe.BackgroundTransparency = 1
		newProbe.TextTransparency = 1
		newProbe.Size = UDim2.fromScale(1, 0)
		newProbe.Text = PROBE_TEXT
		newProbe.FontFace = font
		newProbe.TextSize = textSize
		newProbe.LineHeight = lineHeight
		-- Bounds that arrive late, like when the font finishes loading,
		-- invalidate the measurement and realign against the real one.
		newProbe:GetPropertyChangedSignal("TextBounds"):Connect(function()
			data.LineMetrics = nil
			alignLabels(textObject)
		end)
		newProbe.Parent = lineFolder
		data.Probe = newProbe
		probe = newProbe
	end
	-- The rebind narrows the probe, which the solvers do not track through
	-- the branch above.
	const measuring = probe :: TextLabel
	measuring.FontFace = font
	measuring.TextSize = textSize
	measuring.LineHeight = lineHeight

	const bounds = measuring.TextBounds
	if bounds.Y ~= bounds.Y or bounds.Y < 1 then
		return estimate
	end
	const height = bounds.Y / PROBE_LINES
	data.LineMetrics = {
		font = font,
		textSize = textSize,
		lineHeight = lineHeight,
		height = height,
	}
	return height
end

--[[
	Gathers the info that is needed in order to set up a line label. Line
	geometry depends only on the line height, never on how many lines the
	source holds or how big the textObject is, so labels keep their
	positions when lines come and go above or below them.
]]
const function getLabelingInfo(textObject: types.TextObject, data: types.ObjectData): types.LabelingInfo
	const textHeight = measureLineHeight(textObject, data)

	return {
		textHeight = textHeight,
		textColor = Theme.getColor("iden"),
		textFont = textObject.FontFace,
		textSize = textObject.TextSize,
		labelSize = UDim2.new(1, 0, 0, math.ceil(textHeight)),
	}
end

--[[
	Computes a line label's position from the labeling info. The offset is
	in the same units as the measured line height, so it never depends on
	the textObject's size. A position scaled by that size would feed back
	into it whenever the size follows the labels, as with AutomaticSize,
	where every realignment resized the textObject and fired its size
	change again without ever settling.
]]
const function getLabelPosition(labelingInfo: types.LabelingInfo, lineNumber: number): UDim2
	return UDim2.fromOffset(0, labelingInfo.textHeight * (lineNumber - 1))
end

--[[
	Records that a label was just placed with the given labeling info. When
	the info differs from what the labels were last aligned to, the labels
	no longer all agree, so the next alignment pass has to write every one.
]]
const function notePlacement(data: types.ObjectData, labelingInfo: types.LabelingInfo)
	if data.AlignedTextHeight ~= labelingInfo.textHeight then
		data.AlignedTextHeight = nil
	end
end

--[[
	Sizes and positions the line labels at the measured line height. Style
	properties stay untouched here because geometry events fire far more
	often than the font, size, or theme actually changes. Bounds change on
	most keystrokes that touch the longest line or the line count, so a pass
	whose line height matches what every label already has skips its writes.
]]
alignLabels = function(textObject: types.TextObject)
	const data = textObjectData[textObject]
	if data == nil or next(data.Labels) == nil then
		return
	end

	const labelingInfo = getLabelingInfo(textObject, data)
	if data.AlignedTextHeight == labelingInfo.textHeight then
		return
	end
	for lineNumber, lineLabel in data.Labels do
		lineLabel.Size = labelingInfo.labelSize
		lineLabel.Position = getLabelPosition(labelingInfo, lineNumber)
	end
	data.AlignedTextHeight = labelingInfo.textHeight
end

--[[
	Matches the line labels' font and text size to the textObject. Label
	creation writes the same properties, so this only needs to run when the
	font or text size changes, while theme refreshes recolor the labels in
	Labels.refresh instead.
]]
const function restyleLabels(textObject: types.TextObject)
	const data = textObjectData[textObject]
	if data == nil then
		return
	end

	const textFont = textObject.FontFace
	const textSize = textObject.TextSize
	for _, lineLabel in data.Labels do
		lineLabel.FontFace = textFont
		lineLabel.TextSize = textSize
	end
end

--[[
	Hides and blanks the labels from firstLine through lastLine and drops
	their cached rich lines. The labels stay in the folder as spares the
	source can grow back into, and a regrown line always rebuilds instead of
	trusting a stale cache entry. A blank label still has its full size and
	position, so it would stretch an automatically sized textObject down to
	the old last line, while a hidden one stops counting toward the size and
	stops rendering. Every label past the line count is already hidden, so
	callers only pass labels that were showing, which keeps an edit's cost
	independent of how many spares a once larger source left behind.
]]
const function hideLabels(data: types.ObjectData, firstLine: number, lastLine: number)
	const lineLabels = data.Labels
	const richLines = data.RichLines
	for l = firstLine, lastLine do
		richLines[l] = nil
		-- A folder heal clears the labels, so the range can hold no label.
		-- The array's indexer claims every read succeeds, so the annotation
		-- widens the result back to optional for the check.
		const lineLabel: TextLabel? = lineLabels[l]
		if lineLabel ~= nil then
			lineLabel.Visible = false
			lineLabel.Text = ""
		end
	end
end

--[[
	Shows the hidden spare labels from firstLine through lastLine once the
	source grows back into them. Labels built fresh start out visible, so a
	missing label in the range needs nothing.
]]
const function showLabels(data: types.ObjectData, firstLine: number, lastLine: number)
	const lineLabels = data.Labels
	for l = firstLine, lastLine do
		const lineLabel: TextLabel? = lineLabels[l]
		if lineLabel ~= nil then
			lineLabel.Visible = true
		end
	end
end

--[[
	Builds a navigator from the lexer's factory when the result carries the
	full TokenNavigator contract populate resumes through. A factory whose
	navigator lacks any of the required methods yields nil instead, which
	keeps lexers built against a looser navigator shape rendering through
	the plain scanning path rather than crashing mid populate.
]]
const function buildNavigator(lexer: types.Lexer): types.TokenNavigator?
	const navigatorFactory = lexer.navigator
	if navigatorFactory == nil then
		return nil
	end
	const candidate: any = navigatorFactory()
	if
		type(candidate) ~= "table"
		or type(candidate.SetSource) ~= "function"
		or type(candidate.HotswapSource) ~= "function"
		or type(candidate.SeekToByte) ~= "function"
		or type(candidate.Next) ~= "function"
		or type(candidate.Destroy) ~= "function"
	then
		return nil
	end
	return candidate
end

--[[
	Creates and populates the line labels with the appropriate rich text.
]]
const function populateLabels(props: types.HighlightProps)
	const textObject = props.textObject

	-- Untracked textObjects have nothing to populate.
	const data = textObjectData[textObject]
	if data == nil then
		return
	end

	const src = RichText.normalize(props.src or textObject.Text)
	const lexer = props.lexer or defaultLexer
	const customLang = props.customLang

	-- When nothing changed at all, the update skips entirely unless the
	-- caller forces one. Everything else rebuilds every line, and the per
	-- line cache below decides which labels actually need a write. The
	-- cached source only counts as unchanged while the Instance side still
	-- matches it, since a raw Text write can normalize back to the cached
	-- string and the label folder can be deleted out from under us. Empty
	-- sources deliberately have no folder, so they skip that check.
	const forceUpdate = props.forceUpdate == true or lexer ~= data.Lexer or customLang ~= data.CustomLang
	if data.Text == src and not forceUpdate and textObject.Text == src then
		if src == "" or textObject:FindFirstChild("SyntaxHighlights") ~= nil then
			return
		end
	end

	const lineLabels = data.Labels
	const richLines = data.RichLines

	-- The previous build's source and line count, which tell how the edit
	-- moved the lines the existing labels show.
	const previousSrc = data.Text
	const previousLineCount = data.LineCount

	data.Text = src

	-- The navigator's token cache belongs to the lexer that filled it, so a
	-- lexer change tears the navigator down and builds a fresh one from the
	-- new lexer's factory before anything reads stale tokens.
	if lexer ~= data.Lexer then
		if data.Navigator ~= nil then
			data.Navigator:Destroy()
		end
		data.Navigator = buildNavigator(lexer)
	end

	data.Lexer = lexer
	data.CustomLang = customLang

	-- Luau cannot assign properties through a union of instance types, so writes
	-- go through this narrowed alias. TextBox shares every property written here.
	-- The textObject text always matches the normalized source, and each exit
	-- below writes it as its very last step. The write only goes through when
	-- the text differs, since an identical write fires no change signals and
	-- leaves a TextBox cursor and selection alone, yet still pays to hand the
	-- whole source back to the engine, which costs more than reading it. Under
	-- immediate signal behavior that write runs the Text handler, and with it
	-- a nested populate, before it returns. Only a finished build, with the
	-- folder healed, the labels moved, and every cache current, lets the
	-- nested call take its early return. A write any earlier let a nested call
	-- rebuild a healed folder from scratch, after which this call moved the
	-- fresh labels a second time from its stale idea of the previous source.
	const writableTextObject = textObject :: TextLabel

	-- Empty sources hide the existing labels and skip the lexer entirely.
	-- The navigator resets too, since the hidden labels no longer reflect
	-- its cached tokens and a later edit must not skip lines on their word.
	if src == "" then
		if data.Navigator ~= nil then
			data.Navigator:SetSource("")
		end
		hideLabels(data, 1, previousLineCount)
		data.LineCount = 0
		if textObject.Text ~= src then
			writableTextObject.Text = src
		end
		return
	end

	-- Skipping clean line rebuilds is only sound while the existing labels
	-- are trusted, so force updates rebuild every line and a healed folder
	-- does too, since its labels start out blank.
	local canSkipLines = not forceUpdate

	-- The folder holding the line labels resolves once per populate rather
	-- than once per label. When something outside the highlighter deleted it,
	-- the old labels died with it and destroyed instances can never be
	-- reparented, so the caches clear and every label rebuilds into a fresh
	-- folder here.
	local lineFolder = textObject:FindFirstChild("SyntaxHighlights")
	if lineFolder == nil then
		const newFolder = Instance.new("Folder")
		newFolder.Name = "SyntaxHighlights"
		newFolder.Parent = textObject
		lineFolder = newFolder
		table.clear(lineLabels)
		table.clear(richLines)
		canSkipLines = false
	end

	-- A force update distrusts every cached line, and clearing the cache is
	-- what makes the diff below write each one.
	if forceUpdate then
		table.clear(richLines)
	end

	-- The labeling info only feeds labels that get placed, which most
	-- keystrokes never do, so it gathers on first use.
	local labelingInfo: types.LabelingInfo? = nil
	const function getPlacementInfo(): types.LabelingInfo
		const cached = labelingInfo
		if cached ~= nil then
			return cached
		end
		const info = getLabelingInfo(textObject, data)
		notePlacement(data, info)
		labelingInfo = info
		return info
	end

	--[[
		Grabs the label for the given line, building and positioning a new one
		when the line has never had a label before.
	]]
	const function getOrCreateLabel(lineNumber: number): TextLabel
		-- The cached label only counts while it still sits in the folder.
		-- Writes to a destroyed instance succeed silently, so without the
		-- liveness check a label deleted from outside would eat every future
		-- write for its line. The dead label's cached rich line clears too,
		-- so the replacement always receives the text it missed. The array's
		-- indexer claims every read succeeds, so the annotation widens the
		-- result back to optional for the check.
		const lineLabel: TextLabel? = lineLabels[lineNumber]
		if lineLabel ~= nil and lineLabel.Parent == lineFolder then
			return lineLabel
		end
		richLines[lineNumber] = nil

		const info = getPlacementInfo()
		const newLabel = Instance.new("TextLabel")
		newLabel.Name = "Line_" .. lineNumber
		newLabel.AutoLocalize = false
		newLabel.RichText = true
		newLabel.BackgroundTransparency = 1
		newLabel.Text = ""
		newLabel.TextXAlignment = Enum.TextXAlignment.Left
		newLabel.TextYAlignment = Enum.TextYAlignment.Top
		newLabel.TextColor3 = info.textColor
		newLabel.FontFace = info.textFont
		newLabel.TextSize = info.textSize
		newLabel.Size = info.labelSize
		newLabel.Position = getLabelPosition(info, lineNumber)

		newLabel.Parent = lineFolder
		lineLabels[lineNumber] = newLabel
		return newLabel
	end

	-- An edit that adds or removes lines moves every line after it, and the
	-- labels move with their lines, renamed and repositioned, so a moved
	-- line keeps its rich text instead of rewriting it into the label that
	-- now sits where it lands. The rebuild below still checks every line it
	-- builds against the moved cache, so a moved line whose tokens the edit
	-- did change still gets written. The shift is only worked out while the
	-- existing labels are trusted.
	local lineShift: RichText.LineShift? = nil
	if canSkipLines and previousSrc ~= "" then
		lineShift = RichText.lineShift(previousSrc, src, previousLineCount)
	end
	local lineCount = previousLineCount
	-- Labels up to this line are visible and every one after it is hidden,
	-- which the end of the build reconciles against the new last line.
	local shownCount = previousLineCount
	if lineShift ~= nil then
		const lineDelta = lineShift.lineDelta
		lineCount = previousLineCount + lineDelta
		if lineDelta ~= 0 then
			const firstNew = lineShift.firstLine
			const firstOld = firstNew - lineDelta
			local moveFrom, moveTo
			if lineDelta > 0 then
				-- Spare labels past the old end, hidden and blank from an
				-- earlier shrink, fill the gap the moved lines open up and
				-- show again there, so every label up to the new end is
				-- visible. Missing spares leave holes there, which the
				-- rebuild fills, since the gap holds the lines the edit
				-- inserted.
				const spares = table.move(lineLabels, previousLineCount + 1, previousLineCount + lineDelta, 1, {})
				table.move(lineLabels, firstOld, previousLineCount, firstNew)
				table.move(richLines, firstOld, previousLineCount, firstNew)
				table.move(spares, 1, lineDelta, firstOld, lineLabels)
				for lineNumber = firstOld, firstNew - 1 do
					richLines[lineNumber] = nil
				end
				showLabels(data, firstOld, firstNew - 1)
				shownCount = lineCount
				moveFrom, moveTo = firstOld, lineCount
			else
				-- The labels of the removed lines go past the new end, still
				-- visible, where the hiding below empties them for reuse.
				const removed = -lineDelta
				const displacedLabels = table.move(lineLabels, firstNew, firstOld - 1, 1, {})
				const displacedLines = table.move(richLines, firstNew, firstOld - 1, 1, {})
				table.move(lineLabels, firstOld, previousLineCount, firstNew)
				table.move(richLines, firstOld, previousLineCount, firstNew)
				table.move(displacedLabels, 1, removed, lineCount + 1, lineLabels)
				table.move(displacedLines, 1, removed, lineCount + 1, richLines)
				moveFrom, moveTo = firstNew, previousLineCount
			end
			const info = getPlacementInfo()
			for lineNumber = moveFrom, moveTo do
				const lineLabel: TextLabel? = lineLabels[lineNumber]
				if lineLabel ~= nil then
					lineLabel.Name = "Line_" .. lineNumber
					lineLabel.Position = getLabelPosition(info, lineNumber)
				end
			end
		end
	end

	-- Reading tokens through the navigator lets an edit reuse every cached
	-- token the scanner proves untouched, so a keystroke near the end of the
	-- source only pays to rescan and rebuild the tail lines. Past the edit,
	-- the navigator rejoins the previous scan's tokens, and the lines from
	-- the rejoin on carry over from the moved cache without rebuilding.
	-- Hotswapping an unchanged source keeps the whole cache, which is what
	-- force updates from theme and customLang changes drain.
	-- The line count is only exact once the shift has measured the edit, so
	-- it is only handed on then.
	const tokens, startLine, carriedLine = RichText.resumeTokens(
		data.Navigator,
		src,
		canSkipLines,
		if lineShift ~= nil then lineShift.firstByte else nil,
		if lineShift ~= nil then lineCount else nil
	)

	local lastLine = RichText.buildLines({
		src = src,
		lexer = lexer,
		tokens = tokens,
		startLine = startLine,
		customLang = customLang,
		alwaysTagText = false,
		onLine = function(lineNumber: number, richText: string)
			-- Labels exist for every line, while text only writes when the
			-- built output differs from the cached rich line. The comparison
			-- is against built output rather than raw source lines because
			-- an edit on an earlier line can change a later line's tokens
			-- without touching its text. Force updates clear the cache up
			-- front, which makes this comparison write every line and is
			-- what lets refresh repair externally clobbered label text.
			const lineLabel = getOrCreateLabel(lineNumber)
			if richLines[lineNumber] ~= richText then
				richLines[lineNumber] = richText
				lineLabel.Text = richText
			end
		end,
	})

	-- Carried lines already hold their rich text, so they only need a label
	-- that is still alive. A label deleted from outside comes back holding
	-- the cached text it missed.
	if carriedLine ~= nil then
		for lineNumber = carriedLine, lineCount do
			const cachedText = richLines[lineNumber]
			const lineLabel = getOrCreateLabel(lineNumber)
			if richLines[lineNumber] == nil then
				richLines[lineNumber] = cachedText
				lineLabel.Text = cachedText
			end
		end
		lastLine = lineCount
	end
	data.LineCount = lastLine

	-- Labels beyond the last source line are hidden rather than destroyed,
	-- so they can be reused when the source grows again, and spares the
	-- source grew back into show again. Only labels whose side of the last
	-- line changed get a write. Line geometry never depends on the line
	-- count, so nothing needs realigning here.
	hideLabels(data, lastLine + 1, shownCount)
	showLabels(data, shownCount + 1, lastLine)

	if textObject.Text ~= src then
		writableTextObject.Text = src
	end
end

--[[
	Highlights the given textObject with the given props and returns a cleanup function.
	Highlighting will automatically update when needed, so the cleanup function will disconnect
	those connections and remove all labels.
]]
function Labels.highlight(props: types.HighlightProps): () -> ()
	const textObject = props.textObject

	-- A tracked textObject only needs its labels repopulated and realigned.
	if cleanups[textObject] then
		populateLabels(props)
		alignLabels(textObject)
		return cleanups[textObject]
	end

	-- Luau cannot assign properties through a union of instance types, so writes
	-- go through this narrowed alias. TextBox shares every property written here.
	-- The normalized source itself writes inside populateLabels, which is the
	-- one place that computes it.
	const writableTextObject = textObject :: TextLabel
	writableTextObject.RichText = false
	writableTextObject.TextXAlignment = Enum.TextXAlignment.Left
	writableTextObject.TextYAlignment = Enum.TextYAlignment.Top
	writableTextObject.BackgroundColor3 = Theme.getColor("background")
	writableTextObject.TextColor3 = Theme.getColor("iden")
	writableTextObject.TextTransparency = 0.5

	-- The lexer starts nil so the first populate takes its lexer change
	-- branch, which is the one place navigators get built and torn down.
	const data: types.ObjectData = {
		Text = "",
		Labels = {},
		RichLines = {},
		Lexer = nil,
		CustomLang = props.customLang,
		Navigator = nil,
		LineCount = 0,
		LineMetrics = nil,
		Probe = nil,
		AlignedTextHeight = nil,
	}
	textObjectData[textObject] = data

	-- The cleanup handler releases everything this highlight created. The
	-- label folder resolves here rather than capturing one, since populate
	-- rebuilds the folder whenever it goes missing. Only the first call does
	-- anything. A repeat call, like a janitor running after a manual cleanup,
	-- would otherwise find a newer highlight of the same textObject under the
	-- shared keys and tear down its labels and state while its connections
	-- lived on.
	const connections: { [string]: RBXScriptConnection } = {}
	local cleanedUp = false
	const function cleanup()
		if cleanedUp then
			return
		end
		cleanedUp = true

		const lineFolder = textObject:FindFirstChild("SyntaxHighlights")
		if lineFolder ~= nil then
			lineFolder:Destroy()
		end

		-- The navigator reads back through data since populate rebuilds it
		-- whenever the lexer changes.
		if data.Navigator ~= nil then
			data.Navigator:Destroy()
			data.Navigator = nil
		end

		textObjectData[textObject] = nil
		cleanups[textObject] = nil

		for _key, connection in connections do
			connection:Disconnect()
		end
		table.clear(connections)
	end
	cleanups[textObject] = cleanup

	connections["AncestryChanged"] = textObject.AncestryChanged:Connect(function()
		if textObject.Parent then
			return
		end

		cleanup()
	end)
	connections["TextChanged"] = textObject:GetPropertyChangedSignal("Text"):Connect(function()
		-- The rebuild reads the live text with the latest stored lexer and
		-- customLang, so a src prop from the original call never pins text
		-- changes to a stale source.
		populateLabels({
			textObject = textObject,
			lexer = data.Lexer,
			customLang = data.CustomLang,
		})
	end)
	-- Label geometry never depends on the textObject's size, so a resize
	-- needs no realignment, while a bounds change can come from a new line
	-- height that the cached measurement has not seen yet.
	connections["TextBoundsChanged"] = textObject:GetPropertyChangedSignal("TextBounds"):Connect(function()
		alignLabels(textObject)
	end)
	-- A font or text size change restyles the labels and realigns them right
	-- away with whatever bounds the engine currently reports. The bounds
	-- recompute asynchronously, and their own connection realigns again once
	-- the real values arrive.
	connections["FontFaceChanged"] = textObject:GetPropertyChangedSignal("FontFace"):Connect(function()
		restyleLabels(textObject)
		alignLabels(textObject)
	end)
	connections["TextSizeChanged"] = textObject:GetPropertyChangedSignal("TextSize"):Connect(function()
		restyleLabels(textObject)
		alignLabels(textObject)
	end)

	populateLabels(props)
	alignLabels(textObject)

	return cleanup
end

--[[
	Refreshes all highlighted textObjects. Used when the theme changes.
]]
function Labels.refresh(): ()
	const backgroundColor = Theme.getColor("background")
	const idenColor = Theme.getColor("iden")

	for textObject, data in textObjectData do
		-- The base object colors only write on the first highlight call, so
		-- a theme change reapplies them here, along with each label's own
		-- color since untagged text renders in it. The writes go through a
		-- narrowed alias because Luau cannot assign through a union of
		-- instance types. Geometry stays untouched because a color change
		-- cannot move it, which is why this calls populate directly rather
		-- than paying highlight's realignment pass. The source comes from the
		-- live Text rather than the cached copy, because under deferred
		-- signals a Text write earlier in the same thread has not reached
		-- the cache yet, and rebuilding from the cache would write the old
		-- source back over it. The queued Text handler then finds the cache
		-- current and returns early.
		const writableTextObject = textObject :: TextLabel
		writableTextObject.BackgroundColor3 = backgroundColor
		writableTextObject.TextColor3 = idenColor
		for _, lineLabel in data.Labels do
			lineLabel.TextColor3 = idenColor
		end

		populateLabels({
			textObject = textObject,
			forceUpdate = true,
			lexer = data.Lexer,
			customLang = data.CustomLang,
		})
	end
end

return Labels
