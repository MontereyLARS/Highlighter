--!optimize 2
const ReplicatedStorage = game:GetService("ReplicatedStorage")
const StarterGui = game:GetService("StarterGui")

const Packages = ReplicatedStorage:WaitForChild("Packages")
const DevPackages = ReplicatedStorage:WaitForChild("DevPackages")

const JestGlobals = require(DevPackages:WaitForChild("JestGlobals"))

const describe = JestGlobals.describe
const it = JestGlobals.it
const expect = JestGlobals.expect
const afterEach = JestGlobals.afterEach

const Highlighter = require(Packages:WaitForChild("Highlighter"))
const Spies = require(script.Parent:WaitForChild("spies"))

const createdGuis: { ScreenGui } = {}

--[[
	Builds a TextLabel or TextBox inside a fresh ScreenGui under StarterGui so
	the engine computes real text bounds for it. The gui is tracked for
	teardown after each test.
]]
const function makeTextObject(text: string, className: string?)
	const screenGui = Instance.new("ScreenGui")
	screenGui.Name = "HighlighterLabelsTest"

	const textObject = Instance.new(className or "TextLabel") :: TextLabel
	textObject.Size = UDim2.fromOffset(400, 300)
	textObject.TextSize = 16
	textObject.Text = text
	textObject.Parent = screenGui

	screenGui.Parent = StarterGui
	table.insert(createdGuis, screenGui)

	return textObject
end

--[[
	Collects the line labels under the given textObject keyed by line number.
]]
const function getLineLabels(textObject: Instance): { TextLabel }
	const folder = textObject:FindFirstChild("SyntaxHighlights")
	if folder == nil then
		return {}
	end

	const labels: { TextLabel } = {}
	for _, child in folder:GetChildren() do
		const lineNumber = tonumber(string.match(child.Name, "^Line_(%d+)$"))
		if lineNumber then
			labels[lineNumber] = child :: TextLabel
		end
	end
	return labels
end

--[[
	Looks up one line's label, typed optional because the line may have no
	label yet, so callers can test it against nil.
]]
const function getLineLabel(textObject: Instance, lineNumber: number): TextLabel?
	return getLineLabels(textObject)[lineNumber]
end

--[[
	Reports whether the given line's label exists and its rich text carries
	the given color as a hex string.
]]
const function lineHasColor(textObject: Instance, lineNumber: number, color: Color3): boolean
	const lineLabel = getLineLabel(textObject, lineNumber)
	return lineLabel ~= nil and string.find(lineLabel.Text, color:ToHex(), 1, true) ~= nil
end

--[[
	Polls the given predicate until it returns true or the timeout passes,
	returning whether it ever succeeded.
]]
const function waitUntil(predicate: () -> boolean, timeout: number?): boolean
	const deadline = os.clock() + (timeout or 3)
	while os.clock() < deadline do
		if predicate() then
			return true
		end
		task.wait()
	end
	return predicate()
end

afterEach(function()
	for _, screenGui in createdGuis do
		screenGui:Destroy()
	end
	table.clear(createdGuis)
end)

describe("highlight", function()
	it("creates one line label per source line", function()
		const textObject = makeTextObject("local a = 1\nlocal b = 2\nlocal c = 3")
		Highlighter.highlight({ textObject = textObject })

		const labels = getLineLabels(textObject)
		expect(#labels).toBe(3)
		expect(labels[1].Name).toBe("Line_1")
		expect(labels[3].Name).toBe("Line_3")
	end)

	it("configures line labels for rich text rendering", function()
		const textObject = makeTextObject("local x = 1")
		Highlighter.highlight({ textObject = textObject })

		const lineLabel = getLineLabels(textObject)[1]
		expect(lineLabel.RichText).toBe(true)
		expect(lineLabel.BackgroundTransparency).toBe(1)
		expect(lineLabel.AutoLocalize).toBe(false)
		expect(lineLabel.TextXAlignment).toEqual(Enum.TextXAlignment.Left)
		expect(lineLabel.TextSize).toBe(textObject.TextSize)
	end)

	it("stacks line labels down the textObject", function()
		const textObject = makeTextObject("local a = 1\nlocal b = 2")
		Highlighter.highlight({ textObject = textObject })

		const labels = getLineLabels(textObject)
		expect(labels[1].Position.Y.Offset).toBe(0)
		expect(labels[2].Position.Y.Offset > 0).toBe(true)
		-- Positions are pure offsets, so they never depend on the
		-- textObject's size.
		expect(labels[2].Position.Y.Scale).toBe(0)
		expect(labels[1].Size.X.Scale).toBe(1)
		expect(labels[1].Size.Y.Offset > 0).toBe(true)
	end)

	--[[
		Reads the textObject's own line pitch from the bounds of a two line
		text in the same font and size, which stays well under the engine's
		bounds cap.
	]]
	const function linePitch(textSize: number?): number
		const sample = makeTextObject("local a = 1\nlocal b = 2")
		sample.TextSize = textSize or sample.TextSize
		return sample.TextBounds.Y / 2
	end

	it("stacks labels at the text's own line pitch", function()
		const textObject = makeTextObject("local a = 1\nlocal b = 2\nlocal c = 3")
		Highlighter.highlight({ textObject = textObject })

		const pitch = linePitch()
		const labels = getLineLabels(textObject)
		expect(math.abs(labels[3].Position.Y.Offset - 2 * pitch) < 0.01).toBe(true)
		expect(labels[1].Size.Y.Offset).toBe(math.ceil(pitch))
	end)

	it("keeps the line pitch on sources taller than the engine's bounds cap", function()
		-- The engine stops growing TextBounds somewhere under thirty thousand
		-- pixels, so dividing the bounds by the line count would squash the
		-- labels of a source this tall.
		const textObject = makeTextObject(string.rep("local x = 1\n", 1999) .. "local x = 1")
		Highlighter.highlight({ textObject = textObject })

		const pitch = linePitch()
		const lastLabel = getLineLabels(textObject)[2000]
		expect(math.abs(lastLabel.Position.Y.Offset - 1999 * pitch) < 0.5).toBe(true)
	end)

	it("keeps label geometry when the line count changes", function()
		const textObject = makeTextObject("local a = 1\nlocal b = 2")
		Highlighter.highlight({ textObject = textObject })
		const secondPosition = getLineLabels(textObject)[2].Position

		textObject.Text = "local a = 1\nlocal b = 2\nlocal c = 3\nlocal d = 4"
		const grown = waitUntil(function()
			return getLineLabel(textObject, 4) ~= nil
		end)
		expect(grown).toBe(true)
		expect(getLineLabels(textObject)[2].Position).toEqual(secondPosition)
	end)

	it("resizes labels to a new text size", function()
		const textObject = makeTextObject("local a = 1\nlocal b = 2")
		Highlighter.highlight({ textObject = textObject })
		const smallSize = getLineLabels(textObject)[1].Size.Y.Offset

		textObject.TextSize = 32
		const resized = waitUntil(function()
			return getLineLabels(textObject)[1].Size.Y.Offset > smallSize
		end)
		expect(resized).toBe(true)
		const pitch = linePitch(32)
		const secondTop = getLineLabels(textObject)[2].Position.Y.Offset
		expect(math.abs(secondTop - pitch) < 0.01).toBe(true)
	end)

	-- An automatically sized textObject grows to fit the labels, so label
	-- positions scaled by its size fed back into that size and every
	-- realignment fired another size change. Removing lines left the blank
	-- spare labels deciding the size, which never settled and hit the
	-- engine's event re-entrancy limit.
	it("settles on an automatically sized textObject when lines are removed", function()
		const LogService = game:GetService("LogService")
		const textObject = makeTextObject(string.rep("local x = 1\n", 30) .. "local x = 1", "TextBox")
		textObject.AutomaticSize = Enum.AutomaticSize.Y
		textObject.Size = UDim2.fromOffset(400, 0)
		Highlighter.highlight({ textObject = textObject })
		task.wait()

		const reentrancyErrors: { string } = {}
		const logConnection = LogService.MessageOut:Connect(function(message: string)
			if string.find(message, "re-entrancy", 1, true) ~= nil then
				table.insert(reentrancyErrors, message)
			end
		end)
		local sizeChanges = 0
		const sizeConnection = textObject:GetPropertyChangedSignal("AbsoluteSize"):Connect(function()
			sizeChanges += 1
		end)

		-- Remove lines a few times so each edit leaves more hidden spares.
		for remaining = 20, 5, -5 do
			textObject.Text = string.rep("local x = 1\n", remaining) .. "local x = 1"
			task.wait()
		end
		task.wait()
		task.wait()
		logConnection:Disconnect()
		sizeConnection:Disconnect()

		expect(reentrancyErrors).toEqual({})
		-- A settled resize fires a handful of times per edit, while the
		-- runaway loop fires until the engine cuts it off.
		expect(sizeChanges < 20).toBe(true)

		const pitch = linePitch()
		const labels = getLineLabels(textObject)
		expect(math.abs(labels[6].Position.Y.Offset - 5 * pitch) < 0.01).toBe(true)
	end)

	-- Spare labels used to stay full size after a shrink with only their
	-- text blanked, so an automatically sized textObject kept the height of
	-- the largest source it had ever held.
	it("shrinks an automatically sized textObject when lines are removed", function()
		const pitch = linePitch()
		const textObject = makeTextObject(string.rep("local x = 1\n", 39) .. "local x = 1", "TextBox")
		textObject.AutomaticSize = Enum.AutomaticSize.Y
		textObject.Size = UDim2.fromOffset(400, 0)
		Highlighter.highlight({ textObject = textObject })
		const grown = waitUntil(function()
			return textObject.AbsoluteSize.Y > 30 * pitch
		end)
		expect(grown).toBe(true)

		textObject.Text = "local x = 1\nlocal x = 1"
		const shrunk = waitUntil(function()
			return textObject.AbsoluteSize.Y < 3 * pitch
		end)
		expect(shrunk).toBe(true)

		-- Inserting lines in the middle pulls hidden spares into the gap,
		-- and those have to count toward the size again.
		textObject.Text = "local x = 1\n" .. string.rep("print(1)\n", 9) .. "local x = 1"
		const regrown = waitUntil(function()
			return textObject.AbsoluteSize.Y > 10 * pitch and textObject.AbsoluteSize.Y < 12 * pitch
		end)
		expect(regrown).toBe(true)
	end)

	it("shrinks an automatically sized textObject when every line is deleted", function()
		const pitch = linePitch()
		const textObject = makeTextObject(string.rep("local x = 1\n", 39) .. "local x = 1", "TextBox")
		textObject.AutomaticSize = Enum.AutomaticSize.Y
		textObject.Size = UDim2.fromOffset(400, 0)
		Highlighter.highlight({ textObject = textObject })
		const grown = waitUntil(function()
			return textObject.AbsoluteSize.Y > 30 * pitch
		end)
		expect(grown).toBe(true)

		textObject.Text = ""
		const shrunk = waitUntil(function()
			return textObject.AbsoluteSize.Y < 2 * pitch
		end)
		expect(shrunk).toBe(true)
		for _, lineLabel in getLineLabels(textObject) do
			expect(lineLabel.Visible).toBe(false)
		end
	end)

	it("writes colored rich text into the line labels", function()
		const textObject = makeTextObject("local x = 1")
		Highlighter.highlight({ textObject = textObject })

		expect(lineHasColor(textObject, 1, Highlighter.getTokenColor("keyword"))).toBe(true)
	end)

	it("leaves text in the default color untagged", function()
		const textObject = makeTextObject("identifier")
		Highlighter.highlight({ textObject = textObject })

		const lineLabel = getLineLabels(textObject)[1]
		expect(lineLabel.Text).toBe("identifier")
	end)

	it("normalizes tabs in the textObject text", function()
		const textObject = makeTextObject("a\tb")
		Highlighter.highlight({ textObject = textObject })

		expect(textObject.Text).toBe("a    b")
	end)

	it("prepares the textObject to sit behind the labels", function()
		const textObject = makeTextObject("local x = 1")
		Highlighter.highlight({ textObject = textObject })

		expect(textObject.RichText).toBe(false)
		expect(textObject.TextTransparency).toBe(0.5)
		expect(textObject.BackgroundColor3).toEqual(Highlighter.getTokenColor("background"))
	end)

	it("uses the src prop over the current text", function()
		const textObject = makeTextObject("old text")
		Highlighter.highlight({ textObject = textObject, src = "print(1)" })

		expect(textObject.Text).toBe("print(1)")

		expect(lineHasColor(textObject, 1, Highlighter.getTokenColor("builtin"))).toBe(true)
	end)

	it("clears the displayed text when first highlighted with an empty source", function()
		const textObject = makeTextObject("print(1)")
		Highlighter.highlight({ textObject = textObject, src = "" })

		expect(textObject.Text).toBe("")
		expect(#getLineLabels(textObject)).toBe(0)
	end)

	it("highlights TextBoxes", function()
		const textObject = makeTextObject("local x = 1", "TextBox")
		Highlighter.highlight({ textObject = textObject })

		expect(lineHasColor(textObject, 1, Highlighter.getTokenColor("keyword"))).toBe(true)
	end)

	it("returns the existing cleanup when highlighting twice", function()
		const textObject = makeTextObject("local x = 1")
		const firstCleanup = Highlighter.highlight({ textObject = textObject })
		const secondCleanup = Highlighter.highlight({ textObject = textObject })

		expect(secondCleanup).toBe(firstCleanup)

		local folderCount = 0
		for _, child in textObject:GetChildren() do
			if child.Name == "SyntaxHighlights" then
				folderCount += 1
			end
		end
		expect(folderCount).toBe(1)
	end)
end)

describe("automatic updates", function()
	it("rebuilds labels when the text changes", function()
		const textObject = makeTextObject("local x = 1")
		Highlighter.highlight({ textObject = textObject })

		textObject.Text = "print(1)"

		const updated = waitUntil(function()
			return lineHasColor(textObject, 1, Highlighter.getTokenColor("builtin"))
		end)
		expect(updated).toBe(true)
	end)

	it("recolors unchanged lines when an earlier edit changes their context", function()
		const textObject = makeTextObject("local a = 1\nprint(2)")
		Highlighter.highlight({ textObject = textObject })

		-- Opening a block comment on line 1 leaves line 2's text identical
		-- while changing every token on it.
		textObject.Text = "--[[ a = 1\nprint(2)"

		const updated = waitUntil(function()
			return lineHasColor(textObject, 2, Highlighter.getTokenColor("comment"))
		end)
		expect(updated).toBe(true)
	end)

	it("creates labels for added lines", function()
		const textObject = makeTextObject("local a = 1")
		Highlighter.highlight({ textObject = textObject })

		textObject.Text = "local a = 1\nlocal b = 2\nlocal c = 3"

		const grown = waitUntil(function()
			return getLineLabel(textObject, 3) ~= nil
		end)
		expect(grown).toBe(true)
	end)

	it("lays out labels an edit adds the same as a fresh highlight", function()
		const grownText = "local a = 1\nlocal b = 2\nlocal c = 3"
		const edited = makeTextObject("local a = 1")
		Highlighter.highlight({ textObject = edited })
		edited.Text = grownText
		const grown = waitUntil(function()
			return getLineLabel(edited, 3) ~= nil
		end)
		expect(grown).toBe(true)

		const fresh = makeTextObject(grownText)
		Highlighter.highlight({ textObject = fresh })
		task.wait()

		const editedLabels = getLineLabels(edited)
		const freshLabels = getLineLabels(fresh)
		for lineNumber = 1, 3 do
			expect(editedLabels[lineNumber].Size).toEqual(freshLabels[lineNumber].Size)
			expect(editedLabels[lineNumber].Position).toEqual(freshLabels[lineNumber].Position)
			expect(editedLabels[lineNumber].FontFace).toEqual(freshLabels[lineNumber].FontFace)
			expect(editedLabels[lineNumber].TextSize).toBe(freshLabels[lineNumber].TextSize)
		end
	end)

	it("hides trailing labels for reuse instead of destroying them", function()
		const textObject = makeTextObject("local a = 1\nlocal b = 2\nlocal c = 3")
		Highlighter.highlight({ textObject = textObject })

		const thirdLabel = getLineLabels(textObject)[3]

		textObject.Text = "local a = 1"
		const blanked = waitUntil(function()
			return thirdLabel.Text == ""
		end)
		expect(blanked).toBe(true)
		expect(thirdLabel.Visible).toBe(false)
		expect(thirdLabel.Parent).never.toBe(nil)

		textObject.Text = "local a = 1\nlocal b = 2\nprint(3)"
		const refilled = waitUntil(function()
			return thirdLabel.Text ~= ""
		end)
		expect(refilled).toBe(true)
		expect(thirdLabel.Visible).toBe(true)
		expect(getLineLabels(textObject)[3]).toBe(thirdLabel)
	end)

	it("rebuilds from the current text after highlighting with a src prop", function()
		const textObject = makeTextObject("ignored")
		Highlighter.highlight({ textObject = textObject, src = "local x = 1" })

		textObject.Text = "print(1)"

		const updated = waitUntil(function()
			return lineHasColor(textObject, 1, Highlighter.getTokenColor("builtin"))
		end)
		expect(updated).toBe(true)
	end)

	it("applies a new customLang on a repeated highlight call", function()
		const textObject = makeTextObject("myFunc(a)")
		Highlighter.highlight({ textObject = textObject })

		const customColor = Highlighter.getTokenColor("custom")
		expect(lineHasColor(textObject, 1, customColor)).toBe(false)

		Highlighter.highlight({ textObject = textObject, customLang = { myFunc = "custom" } })

		expect(lineHasColor(textObject, 1, customColor)).toBe(true)
	end)

	it("applies textObject font and size changes to the labels", function()
		const textObject = makeTextObject("local x = 1")
		Highlighter.highlight({ textObject = textObject })

		textObject.TextSize = 24
		const resized = waitUntil(function()
			const lineLabel = getLineLabel(textObject, 1)
			return lineLabel ~= nil and lineLabel.TextSize == 24
		end)
		expect(resized).toBe(true)

		const newFont = Font.fromEnum(Enum.Font.Code)
		textObject.FontFace = newFont
		const refonted = waitUntil(function()
			const lineLabel = getLineLabel(textObject, 1)
			return lineLabel ~= nil and lineLabel.FontFace == newFont
		end)
		expect(refonted).toBe(true)
	end)

	it("recreates the label folder when it goes missing", function()
		const textObject = makeTextObject("local x = 1")
		const cleanup = Highlighter.highlight({ textObject = textObject })

		-- Destroying the folder takes every label with it, and destroyed
		-- instances can never be reparented, so the highlighter has to
		-- rebuild from scratch on the next update.
		const folder = textObject:FindFirstChild("SyntaxHighlights") :: Instance
		folder:Destroy()

		textObject.Text = "print(1)"

		const healed = waitUntil(function()
			return lineHasColor(textObject, 1, Highlighter.getTokenColor("builtin"))
		end)
		expect(healed).toBe(true)

		-- Cleanup removes the recreated folder rather than the stale original.
		cleanup()
		expect(textObject:FindFirstChild("SyntaxHighlights")).toBe(nil)
	end)

	it("heals a missing folder on a repeated highlight call", function()
		const textObject = makeTextObject("local x = 1")
		Highlighter.highlight({ textObject = textObject })

		-- Nothing about the text changes here, so the repeated call has to
		-- notice the missing folder on its own rather than ride a text diff.
		const folder = textObject:FindFirstChild("SyntaxHighlights") :: Instance
		folder:Destroy()

		Highlighter.highlight({ textObject = textObject })

		expect(lineHasColor(textObject, 1, Highlighter.getTokenColor("keyword"))).toBe(true)
	end)

	it("renormalizes text that collapses to the cached source", function()
		const textObject = makeTextObject("a    b")
		Highlighter.highlight({ textObject = textObject })

		-- The tab normalizes back to the cached four spaces, but the raw
		-- text on the object still has to be rewritten or it renders a
		-- literal tab under labels built for spaces.
		textObject.Text = "a\tb"

		const renormalized = waitUntil(function()
			return textObject.Text == "a    b"
		end)
		expect(renormalized).toBe(true)
	end)

	it("recreates an individually destroyed line label", function()
		const textObject = makeTextObject("local a = 1\nprint(1)\nreturn a")
		Highlighter.highlight({ textObject = textObject })

		-- An edit on the destroyed label's own line rebuilds that line, and
		-- the rebuild has to notice the dead label instead of writing into
		-- it silently.
		const secondLabel = getLineLabels(textObject)[2] :: Instance
		secondLabel:Destroy()
		textObject.Text = "local a = 1\nprint(2)\nreturn a"

		const healed = waitUntil(function()
			const lineLabel = getLineLabel(textObject, 2)
			return lineLabel ~= nil and string.find(lineLabel.Text, ">2<", 1, true) ~= nil
		end)
		expect(healed).toBe(true)

		-- Refresh emits every line, so it repairs a dead label even when no
		-- edit touches its line.
		const firstLabel = getLineLabels(textObject)[1] :: Instance
		firstLabel:Destroy()
		Highlighter.refresh()

		const repaired = waitUntil(function()
			return lineHasColor(textObject, 1, Highlighter.getTokenColor("keyword"))
		end)
		expect(repaired).toBe(true)
	end)

	it("starts an empty source with no labels and fills in once text arrives", function()
		const textObject = makeTextObject("")
		Highlighter.highlight({ textObject = textObject })

		expect(#getLineLabels(textObject)).toBe(0)

		textObject.Text = "local x = 1"
		const appeared = waitUntil(function()
			return getLineLabel(textObject, 1) ~= nil
		end)
		expect(appeared).toBe(true)
	end)
end)

describe("incremental rescans", function()
	const HighlighterPackage = Packages:WaitForChild("Highlighter")
	const RichTextModule = require(HighlighterPackage:WaitForChild("richtext"))

	--[[
		Wraps RichText.sanitize to record every token content the builder
		passes through it for the duration of a callback, returning the list.
		buildLines reads sanitize through the module table on every call,
		which is what makes the spy visible, and the pcall puts the real
		function back even when the callback fails.
	]]
	const function recordSanitizedContents(callback: () -> ...any): { string }
		const realSanitize = RichTextModule.sanitize
		const sanitized: { string } = {}
		RichTextModule.sanitize = function(text: string): string
			table.insert(sanitized, text)
			return realSanitize(text)
		end
		const ok, err = pcall(callback)
		RichTextModule.sanitize = realSanitize
		if not ok then
			error(err)
		end
		return sanitized
	end

	--[[
		Highlights oldSource, edits it to newSource, and asserts the
		incremental rebuild's labels match a second object highlighted from
		newSource through a lexer with no navigator factory, which keeps the
		full-rescan path and makes it the ground truth.
	]]
	const function expectMatchesFullRescan(oldSource: string, newSource: string)
		const textObject = makeTextObject(oldSource)
		Highlighter.highlight({ textObject = textObject })
		textObject.Text = newSource

		const reference = makeTextObject(newSource)
		Highlighter.highlight({
			textObject = reference,
			lexer = { scan = Highlighter.defaultLexer.scan, scanEach = Highlighter.defaultLexer.scanEach },
		})
		const referenceLabels = getLineLabels(reference)

		const matched = waitUntil(function()
			const labels = getLineLabels(textObject)
			for lineNumber, referenceLabel in referenceLabels do
				const lineLabel: TextLabel? = labels[lineNumber]
				if lineLabel == nil or lineLabel.Text ~= referenceLabel.Text then
					return false
				end
			end
			return true
		end)
		expect(matched).toBe(true)
	end

	--[[
		Compares every line label of textObject against a reference object
		showing the same text, returning a description of the first
		difference or nil when they agree. Labels past the reference's last
		line must be blank and hidden, labels up to it must be visible, and
		every label's name must match its slot.
	]]
	const function labelMismatch(textObject: Instance, reference: Instance): string?
		const labels = getLineLabels(textObject)
		const referenceLabels = getLineLabels(reference)
		for lineNumber, referenceLabel in referenceLabels do
			const lineLabel: TextLabel? = labels[lineNumber]
			if lineLabel == nil then
				return `line {lineNumber} has no label`
			elseif lineLabel.Text ~= referenceLabel.Text then
				return `line {lineNumber} reads {lineLabel.Text} instead of {referenceLabel.Text}`
			elseif lineLabel.Position ~= referenceLabel.Position or lineLabel.Size ~= referenceLabel.Size then
				return `line {lineNumber} sits at {lineLabel.Position} instead of {referenceLabel.Position}`
			elseif not lineLabel.Visible then
				return `line {lineNumber} is hidden`
			end
		end
		const folder = textObject:FindFirstChild("SyntaxHighlights") :: Instance
		local named = 0
		for _, child in folder:GetChildren() do
			if string.match(child.Name, "^Line_%d+$") then
				named += 1
			end
		end
		if named ~= #labels then
			return "two labels share a line name"
		end
		for lineNumber, lineLabel in labels do
			const referenceLabel: TextLabel? = referenceLabels[lineNumber]
			if referenceLabel == nil and lineLabel.Text ~= "" then
				return `line {lineNumber} past the end still reads {lineLabel.Text}`
			elseif referenceLabel == nil and lineLabel.Visible then
				return `line {lineNumber} past the end is still visible`
			end
		end
		return nil
	end

	--[[
		Edits textObject to newSource and waits for its labels to match a
		fresh full rescan of newSource, failing with the first difference.
	]]
	const function expectEditMatchesFullRescan(textObject: TextLabel, newSource: string)
		textObject.Text = newSource
		const reference = makeTextObject(newSource)
		Highlighter.highlight({
			textObject = reference,
			lexer = { scan = Highlighter.defaultLexer.scan, scanEach = Highlighter.defaultLexer.scanEach },
		})
		local mismatch: string? = nil
		waitUntil(function()
			mismatch = labelMismatch(textObject, reference)
			return mismatch == nil
		end, 1)
		if mismatch ~= nil then
			mismatch ..= ` after editing to:\n{newSource}`
		end
		expect(mismatch).toBe(nil)
		const referenceGui = reference.Parent :: Instance
		referenceGui:Destroy()
	end

	it("moves labels with their lines when an edit adds or removes lines", function()
		const lines = {}
		for lineNumber = 1, 12 do
			lines[lineNumber] = `local v{lineNumber} = {lineNumber}`
		end
		const textObject = makeTextObject(table.concat(lines, "\n"))
		Highlighter.highlight({ textObject = textObject })
		const before = getLineLabels(textObject)
		const tenth = before[10]
		const tenthText = tenth.Text
		local writes = 0
		tenth:GetPropertyChangedSignal("Text"):Connect(function()
			writes += 1
		end)

		table.insert(lines, 3, "print(1)")
		table.insert(lines, 3, "print(2)")
		expectEditMatchesFullRescan(textObject, table.concat(lines, "\n"))

		-- The tenth line's label followed it to line twelve with its text
		-- untouched rather than being rewritten with another line's text.
		const after = getLineLabels(textObject)
		expect(after[12]).toBe(tenth)
		expect(tenth.Text).toBe(tenthText)
		expect(writes).toBe(0)

		table.remove(lines, 1)
		table.remove(lines, 1)
		table.remove(lines, 1)
		expectEditMatchesFullRescan(textObject, table.concat(lines, "\n"))
		expect(getLineLabels(textObject)[9]).toBe(tenth)
		expect(writes).toBe(0)
	end)

	it("carries lines past the edit over without rebuilding them", function()
		const body = {}
		for lineNumber = 1, 30 do
			body[lineNumber] = `local name{lineNumber} = math.floor({lineNumber} * 2)`
		end
		const tail = table.concat(body, "\n")
		const textObject = makeTextObject("local head = 1\n" .. tail)
		Highlighter.highlight({ textObject = textObject })

		const newSource = "local head = 2\nlocal more = 3\n" .. tail
		const sanitized = recordSanitizedContents(function()
			textObject.Text = newSource
			task.wait()
		end)

		-- Only the lines around the edit pass through the builder, never the
		-- carried lines far below it.
		local sawCarriedLine = false
		for _, text in sanitized do
			if string.find(text, "name20", 1, true) ~= nil then
				sawCarriedLine = true
			end
		end
		expect(#sanitized > 0).toBe(true)
		expect(sawCarriedLine).toBe(false)
		expectEditMatchesFullRescan(textObject, newSource)
	end)

	it("heals a destroyed label among the carried lines", function()
		const body = string.rep("local x = math.floor(1)\n", 20)
		const textObject = makeTextObject("local head = 1\n" .. body)
		Highlighter.highlight({ textObject = textObject })
		const expected = getLineLabels(textObject)[15].Text
		getLineLabels(textObject)[15]:Destroy()

		expectEditMatchesFullRescan(textObject, "local head = 2\n" .. body)
		expect(getLineLabels(textObject)[15].Text).toBe(expected)
	end)

	it("matches a full rescan across a long run of random edits", function()
		const random = Random.new(4242)
		const pieces = {
			"\n",
			"\n\n",
			"x",
			"local extra = 1\n",
			"print(`{value}`)\n",
			"--[[",
			"]]",
			"--",
			'"',
			"`",
			"{",
			"}",
			"function f(a: number)\n",
			"end\n",
			"type T = { a: number }\n",
			"[[",
			"local multi = [[\nline\n]]\n",
		}
		local source = string.rep(
			"local value = math.floor(input * 2) -- note\n"
				.. "export type Entry = { name: string, score: number? }\n"
				.. "local message = `{value} at {os.clock()}`\n"
				.. "local function scoreFor(entry: Entry): number\n"
				.. "    return entry.score or 0\n"
				.. "end\n",
			4
		)
		const textObject = makeTextObject(source)
		Highlighter.highlight({ textObject = textObject })
		for _ = 1, 40 do
			const at = random:NextInteger(1, #source + 1)
			const roll = random:NextNumber()
			if roll < 0.5 then
				const piece = pieces[random:NextInteger(1, #pieces)]
				source = string.sub(source, 1, at - 1) .. piece .. string.sub(source, at)
			elseif roll < 0.8 then
				const finish = math.min(#source, at + random:NextInteger(0, 30))
				source = string.sub(source, 1, at - 1) .. string.sub(source, finish + 1)
			else
				-- Duplicating a run of whole lines shifts many lines at once.
				const lineStart = string.find(source, "\n", at, true)
				if lineStart ~= nil then
					const lineEnd = string.find(source, "\n", lineStart + 1, true) or #source
					source = string.sub(source, 1, lineEnd)
						.. string.sub(source, lineStart + 1, lineEnd)
						.. string.sub(source, lineEnd + 1)
				end
			end
			expectEditMatchesFullRescan(textObject, source)
		end
	end)

	it("resumes the scan mid source when text is edited at the end", function()
		const body = "local a = 1\nlocal b = 2\nlocal c = 3\n"
		const textObject = makeTextObject(body .. "print(1)")
		const spyLexer, scanStarts = Spies.lexerWithScanSpy()
		Highlighter.highlight({ textObject = textObject, lexer = spyLexer })

		expect(#scanStarts).toBe(1)
		expect(scanStarts[1]).toBe(1)

		textObject.Text = body .. "print(2)"

		-- The changed digit sits alone between its font tags, so ">2<" only
		-- appears once the last line rebuilds from the new source.
		const updated = waitUntil(function()
			const lineLabel = getLineLabel(textObject, 4)
			return lineLabel ~= nil and string.find(lineLabel.Text, ">2<", 1, true) ~= nil
		end)
		expect(updated).toBe(true)

		expect(#scanStarts).toBe(2)
		expect(scanStarts[2] > 1).toBe(true)
	end)

	it("drains cached tokens with no rescan when only customLang changes", function()
		const textObject = makeTextObject("myFunc(a)")
		const spyLexer, scanStarts = Spies.lexerWithScanSpy()
		Highlighter.highlight({ textObject = textObject, lexer = spyLexer })

		expect(#scanStarts).toBe(1)

		Highlighter.highlight({
			textObject = textObject,
			lexer = spyLexer,
			customLang = { myFunc = "custom" },
		})

		expect(lineHasColor(textObject, 1, Highlighter.getTokenColor("custom"))).toBe(true)
		expect(#scanStarts).toBe(1)
	end)

	it("falls back to a full scan for a navigator missing the resume contract", function()
		-- This navigator mirrors the shape the library shipped before the
		-- resume contract existed: HotswapSource returns nothing and there
		-- is no SeekToByte. A custom lexer carrying one must render through
		-- the plain scanning path instead of crashing.
		const oldShapeNavigator = {
			SetSource = function() end,
			HotswapSource = function() end,
			Next = function() end,
			Peek = function() end,
			Destroy = function() end,
		}
		const oldShapeLexer = {
			scan = Highlighter.defaultLexer.scan,
			scanEach = Highlighter.defaultLexer.scanEach,
			navigator = function()
				return oldShapeNavigator :: any
			end,
		}
		const textObject = makeTextObject("local a = 1\nprint(1)")
		Highlighter.highlight({ textObject = textObject, lexer = oldShapeLexer })

		expect(lineHasColor(textObject, 1, Highlighter.getTokenColor("keyword"))).toBe(true)

		textObject.Text = "local a = 1\nprint(2)"
		const updated = waitUntil(function()
			const lastLabel = getLineLabel(textObject, 2)
			return lastLabel ~= nil and string.find(lastLabel.Text, ">2<", 1, true) ~= nil
		end)
		expect(updated).toBe(true)
	end)

	it("skips rebuilding lines the edit provably left alone", function()
		const body = "local alpha = 1\nlocal beta = 2\nlocal gamma = 3\n"
		const textObject = makeTextObject(body .. "print(1)")
		Highlighter.highlight({ textObject = textObject })

		local updated = false
		const sanitized = recordSanitizedContents(function()
			textObject.Text = body .. "print(2)"
			updated = waitUntil(function()
				const lineLabel = getLineLabel(textObject, 4)
				return lineLabel ~= nil and string.find(lineLabel.Text, ">2<", 1, true) ~= nil
			end)
		end)
		expect(updated).toBe(true)

		-- The rebuild reaches back at most into the edited line, so the
		-- early lines' contents never pass through the builder again.
		local sawEarlyLine = false
		for _, text in sanitized do
			if string.find(text, "alpha", 1, true) or string.find(text, "beta", 1, true) then
				sawEarlyLine = true
			end
		end
		expect(sawEarlyLine).toBe(false)
	end)

	it("recolors every line on refresh after a skipped rebuild", function()
		const savedKeyword = Highlighter.getTokenColor("keyword")
		const textObject = makeTextObject("local a = 1\nprint(1)")
		Highlighter.highlight({ textObject = textObject })

		-- The tail edit rebuilds only the last line, and the theme change
		-- afterward has to reach the skipped first line anyway.
		textObject.Text = "local a = 1\nprint(2)"
		const edited = waitUntil(function()
			const lineLabel = getLineLabel(textObject, 2)
			return lineLabel ~= nil and string.find(lineLabel.Text, ">2<", 1, true) ~= nil
		end)
		expect(edited).toBe(true)

		const newColor = Color3.fromRGB(210, 20, 20)
		Highlighter.setTokenColors({ keyword = newColor })
		const recolored = waitUntil(function()
			return lineHasColor(textObject, 1, newColor)
		end)
		Highlighter.setTokenColors({ keyword = savedKeyword })
		expect(recolored).toBe(true)
	end)

	it("rebuilds skipped lines into a healed folder", function()
		const textObject = makeTextObject("local a = 1\nprint(1)")
		Highlighter.highlight({ textObject = textObject })

		const folder = textObject:FindFirstChild("SyntaxHighlights") :: Instance
		folder:Destroy()

		-- The tail edit alone would leave line one untouched, but the folder
		-- loss means every label has to rebuild from scratch.
		textObject.Text = "local a = 1\nprint(2)"

		const healed = waitUntil(function()
			return lineHasColor(textObject, 1, Highlighter.getTokenColor("keyword"))
		end)
		expect(healed).toBe(true)
	end)

	-- Populate writes the normalized source back to the textObject, and under
	-- immediate signal behavior that write runs the Text handler before it
	-- returns. These three only fail there, which is why the suite also runs
	-- in an immediate signal place.
	it("moves lines into a healed folder once when normalizing rewrites the text", function()
		const textObject = makeTextObject("a\nb", "TextBox")
		Highlighter.highlight({ textObject = textObject })

		const folder = textObject:FindFirstChild("SyntaxHighlights") :: Instance
		folder:Destroy()

		-- The tab normalizes away, so the Text write fires while the folder
		-- is still missing, and the added line moves the lines after it.
		expectEditMatchesFullRescan(textObject, "x\t\na\nb")
	end)

	it("moves lines into a healed folder once when a src prop rewrites the text", function()
		const textObject = makeTextObject("")
		Highlighter.highlight({ textObject = textObject, src = "a\nb" })

		const folder = textObject:FindFirstChild("SyntaxHighlights") :: Instance
		folder:Destroy()

		-- No normalization here, since the src prop alone differs from the
		-- text the object holds.
		Highlighter.highlight({ textObject = textObject, src = "x\na\nb" })

		const reference = makeTextObject("x\na\nb")
		Highlighter.highlight({
			textObject = reference,
			lexer = { scan = Highlighter.defaultLexer.scan, scanEach = Highlighter.defaultLexer.scanEach },
		})
		local mismatch: string? = nil
		waitUntil(function()
			mismatch = labelMismatch(textObject, reference)
			return mismatch == nil
		end, 1)
		expect(mismatch).toBe(nil)
	end)

	it("keeps every cached line through later edits after healing a folder", function()
		const LogService = game:GetService("LogService")
		const handlerErrors: { string } = {}
		const logConnection = LogService.MessageOut:Connect(function(message: string, messageType: Enum.MessageType)
			if messageType == Enum.MessageType.MessageError then
				table.insert(handlerErrors, message)
			end
		end)

		const blankLines = string.rep("\n", 10)
		const textObject = makeTextObject(blankLines .. "l\n", "TextBox")
		Highlighter.highlight({ textObject = textObject })

		const folder = textObject:FindFirstChild("SyntaxHighlights") :: Instance
		folder:Destroy()

		-- The carriage return normalizes away into a healed folder, which used
		-- to leave a hole in the line cache. The next edit carries the line
		-- past it over, and carrying the hole wrote nil into a label.
		expectEditMatchesFullRescan(textObject, blankLines .. "(a, b)\n\r\n")
		expectEditMatchesFullRescan(textObject, "(a, b)\n\n")

		task.wait()
		logConnection:Disconnect()
		expect(handlerErrors).toEqual({})
	end)

	it("refills lines blanked by an empty source", function()
		const textObject = makeTextObject("local a = 1\nprint(1)")
		Highlighter.highlight({ textObject = textObject })

		const firstLabel = getLineLabels(textObject)[1]
		textObject.Text = ""
		const blanked = waitUntil(function()
			return firstLabel.Text == ""
		end)
		expect(blanked).toBe(true)
		expect(firstLabel.Visible).toBe(false)

		-- Text sharing a prefix with the pre blank source must not let the
		-- navigator's stale cache vouch for labels that are now empty.
		textObject.Text = "local a = 1\nprint(3)"
		const refilled = waitUntil(function()
			return firstLabel.Text ~= ""
		end)
		expect(refilled).toBe(true)
		expect(firstLabel.Visible).toBe(true)
	end)

	it("matches a full rescan when the dirty line starts inside a token", function()
		-- The long string's token carries the following line's indentation,
		-- so the edited line starts partway through a kept token and the
		-- rebuild has to trim the head off it.
		const head = "do\n    local a = [[one\ntwo]]\n"
		expectMatchesFullRescan(head .. "    print(1)\nend", head .. "    print(2)\nend")
	end)

	it("produces the same labels as a full rescan after an end edit", function()
		const oldSource = "local a = 1\nprint(`{a} items`)\nreturn a"
		expectMatchesFullRescan(oldSource, oldSource .. " + 1")
	end)
end)

describe("incremental rescans through a lexer whose tokens differ from the source", function()
	const RichTextModule = require(Packages:WaitForChild("Highlighter"):WaitForChild("richtext"))
	const VisibleSpaces = require(script.Parent:WaitForChild("visibleSpaces"))

	--[[
		Highlights a reference object showing source through a full scan of
		the given lexer, leaving its navigator behind.
	]]
	const function makeReference(source: string, lexer: any): TextLabel
		const reference = makeTextObject(source)
		Highlighter.highlight({ textObject = reference, lexer = { scan = lexer.scan } })
		return reference
	end

	--[[
		Returns a description of the first line whose label text differs
		between the two objects, or nil when every line agrees and the edited
		object shows no more lines than the reference.
	]]
	const function textMismatch(textObject: Instance, reference: Instance): string?
		const labels = getLineLabels(textObject)
		const referenceLabels = getLineLabels(reference)
		for lineNumber, referenceLabel in referenceLabels do
			const lineLabel: TextLabel? = labels[lineNumber]
			if lineLabel == nil or not lineLabel.Visible then
				return `line {lineNumber} is missing`
			elseif lineLabel.Text ~= referenceLabel.Text then
				return `line {lineNumber} reads {lineLabel.Text} instead of {referenceLabel.Text}`
			end
		end
		for lineNumber, lineLabel in labels do
			if referenceLabels[lineNumber] == nil and lineLabel.Visible then
				return `line {lineNumber} past the end is still visible`
			end
		end
		return nil
	end

	--[[
		Highlights the first source through the lexer, edits through the rest,
		and returns the first difference from a fresh full scan of the edited
		source, or nil when every edit matched.
	]]
	const function firstMismatch(lexer: any, sources: { string }): string?
		const textObject = makeTextObject(sources[1])
		Highlighter.highlight({ textObject = textObject, lexer = lexer })
		for step = 2, #sources do
			textObject.Text = sources[step]
			const reference = makeReference(sources[step], lexer)
			local mismatch: string? = nil
			waitUntil(function()
				mismatch = textMismatch(textObject, reference)
				return mismatch == nil
			end, 0.5)
			const referenceGui = reference.Parent :: Instance
			referenceGui:Destroy()
			if mismatch ~= nil then
				return `{mismatch} after editing to source {step}`
			end
		end
		return nil
	end

	it("matches a full rescan through scripted edits when spans are reported", function()
		expect(firstMismatch(VisibleSpaces.lexer(VisibleSpaces.DOT), VisibleSpaces.scriptedSources())).toBe(nil)
	end)

	it("matches a full rescan through scripted edits when transformed tokens hold line feeds", function()
		const lexer = VisibleSpaces.lexer(VisibleSpaces.WHOLE_TOKENS)
		expect(firstMismatch(lexer, VisibleSpaces.scriptedSources())).toBe(nil)
	end)

	it("matches a full rescan through scripted edits with a glyph that keeps token lengths", function()
		expect(firstMismatch(VisibleSpaces.lexer(VisibleSpaces.ONE_BYTE), VisibleSpaces.scriptedSources())).toBe(nil)
	end)

	it("shows wrong lines without spans, which shows the comparison catches the bug", function()
		expect(firstMismatch(VisibleSpaces.lexer(VisibleSpaces.NO_SPANS), VisibleSpaces.scriptedSources())).never.toBe(
			nil
		)
	end)

	it("carries lines past the edit over without rebuilding them when spans are reported", function()
		const lexer = VisibleSpaces.lexer(VisibleSpaces.DOT)
		const source = VisibleSpaces.scriptedSources()[1]
		const textObject = makeTextObject(source)
		Highlighter.highlight({ textObject = textObject, lexer = lexer })

		-- buildLines reads sanitize through the module table, so swapping it
		-- records every content the rebuild passes through.
		const newSource = string.gsub(source, "player.DisplayName", "player.Name", 1)
		const realSanitize = RichTextModule.sanitize
		const sanitized: { string } = {}
		RichTextModule.sanitize = function(text: string): string
			table.insert(sanitized, text)
			return realSanitize(text)
		end
		const ok, err = pcall(function()
			textObject.Text = newSource
			task.wait()
		end)
		RichTextModule.sanitize = realSanitize
		if not ok then
			error(err)
		end

		-- The rebuild reaches the edited line but none of the lines far
		-- below it, which carry over.
		local sawEditedLine, sawCarriedLine = false, false
		for _, text in sanitized do
			if string.find(text, "Name", 1, true) ~= nil then
				sawEditedLine = true
			elseif string.find(text, "value20", 1, true) ~= nil then
				sawCarriedLine = true
			end
		end
		expect(sawEditedLine).toBe(true)
		expect(sawCarriedLine).toBe(false)

		const reference = makeReference(newSource, lexer)
		expect(textMismatch(textObject, reference)).toBe(nil)
	end)
end)

describe("cleanup", function()
	it("removes labels and stops updating", function()
		const textObject = makeTextObject("local x = 1")
		const cleanup = Highlighter.highlight({ textObject = textObject })

		cleanup()
		expect(textObject:FindFirstChild("SyntaxHighlights")).toBe(nil)

		textObject.Text = "print(1)"
		task.wait()
		expect(textObject:FindFirstChild("SyntaxHighlights")).toBe(nil)
	end)

	it("ignores a repeat call once a newer highlight tracks the textObject", function()
		const textObject = makeTextObject("local x = 1")
		const staleCleanup = Highlighter.highlight({ textObject = textObject })
		staleCleanup()
		Highlighter.highlight({ textObject = textObject })

		-- A second call to the first highlight's cleanup, like a janitor
		-- running after a manual cleanup, must leave the newer highlight's
		-- labels and connections alone.
		staleCleanup()
		expect(textObject:FindFirstChild("SyntaxHighlights") ~= nil).toBe(true)

		textObject.Text = "print(1)"
		const updated = waitUntil(function()
			return lineHasColor(textObject, 1, Highlighter.getTokenColor("builtin"))
		end)
		expect(updated).toBe(true)
	end)

	it("cleans up when the textObject leaves the tree", function()
		const textObject = makeTextObject("local x = 1")
		Highlighter.highlight({ textObject = textObject })

		textObject.Parent = nil

		const cleaned = waitUntil(function()
			return textObject:FindFirstChild("SyntaxHighlights") == nil
		end)
		expect(cleaned).toBe(true)
	end)

	it("releases tracking when an ancestor is destroyed", function()
		const textObject = makeTextObject("local x = 1")
		Highlighter.highlight({ textObject = textObject })

		const screenGui = textObject.Parent :: Instance
		screenGui:Destroy()
		task.wait()

		-- The label folder died with the ancestor, and refresh force rebuilds
		-- every tracked entry, so a leaked entry would build a fresh folder
		-- on the destroyed textObject or error trying, while a released one
		-- leaves it alone.
		textObject.Text = "tampered"
		Highlighter.refresh()
		task.wait()
		expect(textObject:FindFirstChild("SyntaxHighlights")).toBe(nil)
		expect(textObject.Text).toBe("tampered")
	end)
end)

describe("redundant work", function()
	const RichTextModule = require(Packages:WaitForChild("Highlighter"):WaitForChild("richtext"))

	--[[
		Wraps RichText.normalize with a counter for the duration of a callback
		and returns how many times it ran. The labels module reads normalize
		through the module table on every call, which is what makes the spy
		visible to it.
	]]
	const function countNormalizeCalls(callback: () -> ...any): number
		const realNormalize = RichTextModule.normalize
		local calls = 0
		RichTextModule.normalize = function(src: string): string
			calls += 1
			return realNormalize(src)
		end
		const ok, err = pcall(callback)
		RichTextModule.normalize = realNormalize
		if not ok then
			error(err)
		end
		return calls
	end

	it("does not renormalize the source when only geometry changes", function()
		const textObject = makeTextObject("local x = 1\nprint(2)")
		Highlighter.highlight({ textObject = textObject })

		const calls = countNormalizeCalls(function()
			textObject.Size = UDim2.fromOffset(500, 400)
			task.wait()
			task.wait()
		end)
		expect(calls).toBe(0)
	end)

	it("normalizes once per repeated highlight call", function()
		const textObject = makeTextObject("local x = 1")
		Highlighter.highlight({ textObject = textObject })

		const calls = countNormalizeCalls(function()
			Highlighter.highlight({ textObject = textObject })
		end)
		expect(calls).toBe(1)
	end)
end)

describe("refresh", function()
	it("rebuilds every tracked label when called directly", function()
		const textObject = makeTextObject("local x = 1")
		Highlighter.highlight({ textObject = textObject })

		const lineLabel = getLineLabels(textObject)[1]
		lineLabel.Text = "tampered"

		Highlighter.refresh()

		const rebuilt = waitUntil(function()
			return lineHasColor(textObject, 1, Highlighter.getTokenColor("keyword"))
		end)
		expect(rebuilt).toBe(true)
	end)

	it("applies new background and base text colors to the textObject", function()
		const savedBackground = Highlighter.getTokenColor("background")
		const savedIden = Highlighter.getTokenColor("iden")
		const textObject = makeTextObject("local x = 1")
		Highlighter.highlight({ textObject = textObject })

		const newBackground = Color3.fromRGB(1, 2, 3)
		const newIden = Color3.fromRGB(4, 5, 6)
		Highlighter.setTokenColors({ background = newBackground, iden = newIden })

		expect(textObject.BackgroundColor3:ToHex()).toBe(newBackground:ToHex())
		expect(textObject.TextColor3:ToHex()).toBe(newIden:ToHex())

		Highlighter.setTokenColors({ background = savedBackground, iden = savedIden })
	end)

	it("applies a new iden color to the labels themselves", function()
		const savedIden = Highlighter.getTokenColor("iden")
		const textObject = makeTextObject("identifier")
		Highlighter.highlight({ textObject = textObject })

		-- Untagged text renders in the label's own color, so the theme
		-- change has to reach TextColor3 and not just the font tags.
		const newIden = Color3.fromRGB(7, 8, 9)
		Highlighter.setTokenColors({ iden = newIden })

		const lineLabel = getLineLabels(textObject)[1]
		const recolored = waitUntil(function()
			return lineLabel.TextColor3:ToHex() == newIden:ToHex()
		end)
		Highlighter.setTokenColors({ iden = savedIden })
		expect(recolored).toBe(true)
	end)

	it("applies new token colors to existing labels", function()
		const savedKeyword = Highlighter.getTokenColor("keyword")
		const textObject = makeTextObject("local x = 1")
		Highlighter.highlight({ textObject = textObject })

		const newColor = Color3.fromRGB(200, 10, 10)
		Highlighter.setTokenColors({ keyword = newColor })

		const recolored = waitUntil(function()
			return lineHasColor(textObject, 1, newColor)
		end)
		Highlighter.setTokenColors({ keyword = savedKeyword })

		expect(recolored).toBe(true)
	end)

	-- Under deferred signals the Text handler that would record a new source
	-- has not run yet when refresh is called in the same thread, so a refresh
	-- that rebuilds from the cached source writes the old text back.
	it("keeps text written just before a refresh in the same thread", function()
		const textObject = makeTextObject("local x = 1", "TextBox")
		Highlighter.highlight({ textObject = textObject })

		-- No yield between these two lines, so the Text handler is still queued.
		textObject.Text = "local y = 2"
		Highlighter.refresh()

		task.wait()
		task.wait()

		expect(textObject.Text).toBe("local y = 2")
		const labelShowsNewText = waitUntil(function()
			const lineLabel = getLineLabel(textObject, 1)
			return lineLabel ~= nil and string.find(lineLabel.Text, "y", 1, true) ~= nil
		end)
		expect(labelShowsNewText).toBe(true)
	end)

	it("keeps text written just before setTokenColors in the same thread", function()
		const savedKeyword = Highlighter.getTokenColor("keyword")
		const textObject = makeTextObject("local x = 1", "TextBox")
		Highlighter.highlight({ textObject = textObject })

		textObject.Text = "local y = 2"
		Highlighter.setTokenColors({ keyword = Color3.fromRGB(200, 10, 10) })

		task.wait()
		task.wait()
		Highlighter.setTokenColors({ keyword = savedKeyword })

		expect(textObject.Text).toBe("local y = 2")
	end)

	-- Control: the same sequence with a yield in between lets the Text
	-- handler update the cache first, so this passes with or without the fix.
	-- If this one fails too, the problem is somewhere else.
	it("keeps text written before a refresh when the handler ran first", function()
		const textObject = makeTextObject("local x = 1", "TextBox")
		Highlighter.highlight({ textObject = textObject })

		textObject.Text = "local y = 2"
		task.wait()
		Highlighter.refresh()
		task.wait()

		expect(textObject.Text).toBe("local y = 2")
	end)
end)
