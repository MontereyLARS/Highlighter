--[[
	Performance benchmarks for the highlighter, run through run-in-roblox by
	scripts/bench.sh against the same place the tests build. Each benchmark
	times a whole operation with os.clock across several runs and prints the
	best and mean, since the best run is the one least disturbed by the
	garbage collector and the scheduler.
]]

const ReplicatedStorage = game:GetService("ReplicatedStorage")
const Packages = ReplicatedStorage:WaitForChild("Packages")

const HighlighterModule = Packages:WaitForChild("Highlighter")
const Highlighter = require(HighlighterModule)
const RichText = require(HighlighterModule:WaitForChild("richtext"))
-- The lexer module itself rather than Highlighter.defaultLexer, whose public
-- Lexer type marks scanEach and navigator optional and hides the navigator's
-- internals the hotswap probe reads.
const Lexer = require(HighlighterModule:WaitForChild("lexer"))

const RUNS = 10

-- The sample chunk exercises a bit of everything the scanner handles, so a
-- source built from repeated copies of it approximates real module code.
const SAMPLE_CHUNK = [==[
--!strict
-- A sample chunk with strings, types, numbers, comments, and interpolation.
local Players = game:GetService("Players")

export type Entry = {
	name: string,
	score: number?,
	tags: { string },
}

local function scoreFor(entry: Entry): number
	local base = entry.score or 0
	local bonus = math.floor(base * 1.5) + 0xFF - 1_000
	return math.max(base, bonus)
end

local greeting = "hello \"world\"" .. 'and \'more\''
local message = `greeting {greeting} at {os.clock()}`
local block = [[raw
text]]
--[[ a long
comment ]]
local caster = (scoreFor :: any) :: (Entry) -> number
]==]

--[[
	Builds a benchmark source by repeating the sample chunk.
]]
const function buildSource(chunkCount: number): string
	return table.concat(table.create(chunkCount, SAMPLE_CHUNK), "\n")
end

--[[
	Drains a scan of the given source and returns how many tokens it produced.
]]
const function drainScan(source: string): number
	local count = 0
	for _ in Lexer.scan(source) do
		count += 1
	end
	return count
end

--[[
	Drains a navigator with Next and returns how many tokens it produced.
]]
const function drainNavigator(nav): number
	local count = 0
	while nav:Next() ~= nil do
		count += 1
	end
	return count
end

--[[
	Runs work RUNS times after two untimed warmups and returns the elapsed
	seconds of each run, sorted fastest first. The setup callback runs before
	every attempt outside the timed window, and whatever it returns is handed
	to work, which is how the hotswap benchmarks get a freshly scanned
	navigator without paying for it inside the measurement.
]]
const function measure(setup: () -> any, work: (any) -> ()): { number }
	for _ = 1, 2 do
		work(setup())
	end
	const times = table.create(RUNS, 0)
	for runIndex = 1, RUNS do
		const state = setup()
		const startTime = os.clock()
		work(state)
		times[runIndex] = os.clock() - startTime
	end
	table.sort(times)
	return times
end

--[[
	Prints one benchmark's timings and returns the best run in seconds so
	callers can derive throughput and speedup figures from it.
]]
const function summarize(label: string, times: { number }): number
	local total = 0
	for _, elapsed in times do
		total += elapsed
	end
	const best = times[1]
	print(
		string.format(
			"%s: best %.2f ms, mean %.2f ms over %d runs",
			label,
			best * 1000,
			(total / #times) * 1000,
			#times
		)
	)
	return best
end

--[[
	Returns a setup callback producing a navigator that has fully scanned the
	given source, ready to be hotswapped.
]]
const function scannedNavigator(source: string): () -> any
	return function()
		const nav = Lexer.navigator()
		nav:SetSource(source)
		drainNavigator(nav)
		return nav
	end
end

--[[
	Stands in for a benchmark that needs nothing built before each run.
]]
const function noSetup(): any
	return nil
end

const source = buildSource(400)
const lineCount = select(2, string.gsub(source, "\n", "\n")) + 1
const tokenCount = drainScan(source)
print(string.format("Source under test: %d lines, %.1f KB, %d tokens", lineCount, #source / 1024, tokenCount))
print("")

const scanBest = summarize(
	"Lexer.scan full drain",
	measure(noSetup, function()
		drainScan(source)
	end)
)
print(
	string.format(
		"  reads %.1f MB per second, %.2f million tokens per second",
		#source / 1048576 / scanBest,
		tokenCount / scanBest / 1e6
	)
)

const scanEachBest = summarize(
	"Lexer.scanEach full walk",
	measure(noSetup, function()
		local count = 0
		Lexer.scanEach(source, function()
			count += 1
		end)
	end)
)
print(string.format("  %.1fx faster than draining the iterator", scanBest / scanEachBest))

summarize(
	"buildRichTextLines",
	measure(noSetup, function()
		Highlighter.buildRichTextLines({ src = source })
	end)
)

const tailOld = source .. "\nlocal tail = 1\n"
const tailNew = source .. "\nlocal tail = 2\n"

const fullRescanBest = summarize(
	"Navigator full rescan",
	measure(function()
		return Lexer.navigator()
	end, function(nav)
		nav:SetSource(tailNew)
		drainNavigator(nav)
	end)
)

const hotswapBest = summarize(
	"Navigator hotswap, tail edit",
	measure(scannedNavigator(tailOld), function(nav)
		nav:HotswapSource(tailNew)
		drainNavigator(nav)
	end)
)

-- One untimed probe shows how much of the cache the tail edit kept.
const probe = Lexer.navigator()
probe:SetSource(tailOld)
drainNavigator(probe)
const cachedTokens = probe.realIndex
probe:HotswapSource(tailNew)
print(string.format("  reused %d of %d cached tokens", probe.realIndex, cachedTokens))
print(string.format("  %.1fx faster than the full rescan", fullRescanBest / hotswapBest))

const headOld = "local head = 1\n" .. source
const headNew = "local head = 2\n" .. source

const headHotswapBest = summarize(
	"Navigator hotswap, head edit",
	measure(scannedNavigator(headOld), function(nav)
		nav:HotswapSource(headNew)
		drainNavigator(nav)
	end)
)
print(
	string.format(
		"  the edit lands before every restart point, so only the rejoin keeps this %.1fx faster than the full rescan",
		fullRescanBest / headHotswapBest
	)
)

--[[
	Discards built lines so the line building benchmarks measure only the
	token and string work.
]]
const function discardLine() end

const rescanBuildBest = summarize(
	"buildLines with a full rescan, tail edit",
	measure(noSetup, function()
		RichText.buildLines({
			src = tailNew,
			lexer = Highlighter.defaultLexer,
			alwaysTagText = false,
			onLine = discardLine,
		})
	end)
)

const hotswapBuildBest = summarize(
	"buildLines over a hotswapped navigator, tail edit",
	measure(scannedNavigator(tailOld), function(nav)
		nav:HotswapSource(tailNew)
		RichText.buildLines({
			src = tailNew,
			lexer = Highlighter.defaultLexer,
			tokens = function()
				return nav:Next()
			end,
			alwaysTagText = false,
			onLine = discardLine,
		})
	end)
)
print(string.format("  %.1fx faster than the full rescan build", rescanBuildBest / hotswapBuildBest))

const skipBuildBest = summarize(
	"buildLines skipping lines the hotswap kept, tail edit",
	measure(scannedNavigator(tailOld), function(nav)
		-- This times the exact resume helper label population calls per
		-- keystroke, so the benchmark cannot drift from the production path.
		const tokens, startLine = RichText.resumeTokens(nav, tailNew, true)
		RichText.buildLines({
			src = tailNew,
			lexer = Highlighter.defaultLexer,
			tokens = tokens,
			startLine = startLine,
			alwaysTagText = false,
			onLine = discardLine,
		})
	end)
)
print(
	string.format(
		"  this is label population's per keystroke path, %.1fx faster than the full rescan build",
		rescanBuildBest / skipBuildBest
	)
)

--[[
	Keystrokes through a highlighted TextLabel, which is what a user typing
	into a highlighted TextBox actually waits on. TextLabel text caps at
	200000 characters, so these use a source half the size of the one
	above, normalized up front the way the highlighter writes it back.
]]
print("")
const labelSource = RichText.normalize(buildSource(200))
const labelLineCount = select(2, string.gsub(labelSource, "\n", "\n")) + 1
print(string.format("Keystrokes on a highlighted TextLabel: %d lines, %.1f KB", labelLineCount, #labelSource / 1024))

const keystrokeGui = Instance.new("ScreenGui")
keystrokeGui.Name = "HighlighterBenchmarks"
keystrokeGui.Parent = game:GetService("StarterGui")

--[[
	Highlights a fresh TextLabel showing first, then alternates its text
	between second and first, timing the highlighter's Text handler on each
	change. Signals are deferred, so the handler cannot be timed around the
	Text write itself. Two handlers of our own, connected right before and
	right after highlighting, bracket the highlighter's handler between them
	whichever order the engine fires connections in, and the gap between
	their timestamps is the handler's run time.
]]
const function measureKeystrokes(label: string, first: string, second: string)
	const textObject = Instance.new("TextLabel")
	textObject.Size = UDim2.fromOffset(800, 600)
	textObject.TextSize = 14
	textObject.Parent = keystrokeGui

	local stamps: { number } = {}
	const function stamp()
		table.insert(stamps, os.clock())
	end
	const before = textObject:GetPropertyChangedSignal("Text"):Connect(stamp)
	const cleanup = Highlighter.highlight({ textObject = textObject, src = first })
	const after = textObject:GetPropertyChangedSignal("Text"):Connect(stamp)
	task.wait()

	const texts = { second, first }
	const times = table.create(RUNS, 0)
	for attempt = 1, RUNS + 2 do
		stamps = {}
		textObject.Text = texts[(attempt - 1) % 2 + 1]
		task.wait()
		-- The first two keystrokes are untimed warmups.
		if attempt > 2 then
			times[attempt - 2] = math.abs(stamps[2] - stamps[1])
		end
	end
	table.sort(times)
	summarize(label, times)

	before:Disconnect()
	after:Disconnect()
	cleanup()
	textObject:Destroy()
end

const labelHalf = math.floor(#labelSource / 2)
const labelMidLine = (string.find(labelSource, "\n", labelHalf, true) :: number) + 1
const labelHead = string.sub(labelSource, 1, labelMidLine - 1)
const labelRest = string.sub(labelSource, labelMidLine)

measureKeystrokes("Keystroke, tail edit", labelSource .. "\nlocal tail = 1\n", labelSource .. "\nlocal tail = 2\n")
measureKeystrokes("Keystroke, head edit", "local head = 1\n" .. labelSource, "local head = 2\n" .. labelSource)
measureKeystrokes(
	"Keystroke, mid edit",
	labelHead .. "local mid = 1\n" .. labelRest,
	labelHead .. "local mid = 2\n" .. labelRest
)
measureKeystrokes("Keystroke, mid newline", labelSource, labelHead .. "\n" .. labelRest)
measureKeystrokes("Keystroke, trailing newline", labelSource, labelSource .. "\n")
keystrokeGui:Destroy()

-- run-in-roblox can drop log output that is still queued when the place
-- closes, so give it a moment to drain before returning.
task.wait(2)

return nil
