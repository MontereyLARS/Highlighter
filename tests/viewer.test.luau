--!optimize 2
const ReplicatedStorage = game:GetService("ReplicatedStorage")
const Packages = ReplicatedStorage:WaitForChild("Packages")
const DevPackages = ReplicatedStorage:WaitForChild("DevPackages")

const JestGlobals = require(DevPackages:WaitForChild("JestGlobals"))

const describe = JestGlobals.describe
const it = JestGlobals.it
const expect = JestGlobals.expect

const Highlighter = require(Packages:WaitForChild("Highlighter"))
const ScriptViewerModule = ReplicatedStorage:WaitForChild("ScriptViewer")
const ScriptViewer = require(ScriptViewerModule)

const presets = ScriptViewer.loadPresets()

-- run-in-roblox runs the suite as a plugin, which may read Source. The same
-- suite also runs at game security when the test place is played, where the
-- Source comparisons skip rather than fail.
const canReadSource = #presets > 0 and pcall(function()
	return presets[1].module.Source
end)
const itReadingSource = if canReadSource then it else it.skip

--[[
	Counts the descendants of the given root that are of the given class.
]]
const function countDescendants(root: Instance, className: string): number
	local count = 0
	for _, descendant in root:GetDescendants() do
		if descendant.ClassName == className then
			count += 1
		end
	end
	return count
end

--[[
	Counts the visible line labels the highlighter placed on the given TextBox.
]]
const function countVisibleLines(textBox: TextBox): number
	const lineFolder = textBox:FindFirstChild("SyntaxHighlights")
	if lineFolder == nil then
		return 0
	end
	local count = 0
	for _, child in lineFolder:GetChildren() do
		if child:IsA("TextLabel") and child.Visible and string.match(child.Name, "^Line_%d+$") ~= nil then
			count += 1
		end
	end
	return count
end

describe("script viewer presets", function()
	it("finds presets", function()
		expect(#presets > 0).toBe(true)
	end)

	it("pairs every preset ModuleScript with exactly one built source", function()
		const presetFolder = ScriptViewerModule:WaitForChild("presets")
		const sourceFolder = ScriptViewerModule:WaitForChild("sources")
		expect(countDescendants(presetFolder, "ModuleScript")).toBe(#presets)
		expect(countDescendants(sourceFolder, "StringValue")).toBe(#presets)
	end)

	for _, preset in presets do
		itReadingSource(`shows the ModuleScript source of {preset.path} verbatim`, function()
			expect(#preset.source > 0).toBe(true)
			expect(preset.source).toBe(preset.module.Source)
		end)
	end
end)

describe("script viewer", function()
	it("opens every preset in one shared TextBox", function()
		const screenGui = Instance.new("ScreenGui")
		const viewer = ScriptViewer.mount(screenGui)

		expect(viewer.getSelected()).toBe(presets[1])
		for _, preset in viewer.presets do
			viewer.select(preset)
			expect(viewer.getSelected()).toBe(preset)
			-- The highlighter normalizes what it writes, so a mismatch here
			-- means a preset holds tabs or control characters it rewrote.
			expect(viewer.textBox.Text).toBe(preset.source)
			expect(countVisibleLines(viewer.textBox)).toBe(#Highlighter.buildRichTextLines({ src = preset.source }))
		end

		expect(countDescendants(screenGui, "TextBox")).toBe(1)
		expect(viewer.textBox:FindFirstAncestorWhichIsA("ScrollingFrame")).never.toBeNil()
		expect(countDescendants(screenGui, "TextButton")).toBe(#presets)

		viewer.destroy()
		screenGui:Destroy()
	end)

	it("restores a preset after its text was edited", function()
		const screenGui = Instance.new("ScreenGui")
		const viewer = ScriptViewer.mount(screenGui)
		const preset = presets[1]

		viewer.textBox.Text = "local edited = true"
		viewer.select(preset)
		expect(viewer.textBox.Text).toBe(preset.source)

		viewer.destroy()
		screenGui:Destroy()
	end)
end)
