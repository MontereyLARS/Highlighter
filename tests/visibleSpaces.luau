--!optimize 2
--[[
	Test lexers that wrap the default lexer and draw every space as a glyph,
	the way an editor's visible whitespace mode does. The glyph can take more
	bytes than the space it stands for, so these lexers hand out token text
	that differs in length from the source, which is what the navigator's
	spans exist for. Options pick the wrapper's shape, so one module covers
	a wrapper built like a real one, one that breaks the rules on purpose to
	show the tests catch it, and the shapes in between. The scripted edits
	the suites replay through them live here too, so every suite walks the
	same sources.
]]

const ReplicatedStorage = game:GetService("ReplicatedStorage")
const Packages = ReplicatedStorage:WaitForChild("Packages")

const Lexer = require(Packages:WaitForChild("Highlighter"):WaitForChild("lexer"))

export type Options = {
	-- The text drawn once per space.
	glyph: string,
	-- Whether Next reports each token's span as a third value.
	spans: boolean,
	-- Whether runs of spaces split out into tokens of their own. A wrapper
	-- that does not split turns whole tokens, line feeds included, into
	-- text of a different length.
	split: boolean,
	-- Whether SeekToByte trims the head off the first token itself and
	-- returns zero, rather than returning the trim for the caller to apply.
	-- A splitting wrapper has to, since the trim counts bytes of the whole
	-- underlying token and its first piece can be shorter than that.
	selfTrim: boolean,
	-- Whether the navigator forwards the wrapped navigator's RejoinTail.
	rejoin: boolean,
}

type Piece = {
	kind: string,
	content: string,
	span: number,
}

const VisibleSpaces = {}

--[[
	Turns one underlying token into the pieces the wrapper hands out, each
	with the number of source bytes it covers.
]]
const function toPieces(options: Options, kind: string, content: string): { Piece }
	if not options.split then
		return { { kind = kind, content = (string.gsub(content, " ", options.glyph)), span = #content } }
	end
	const pieces: { Piece } = {}
	local at = 1
	while at <= #content do
		const runStart, runEnd = string.find(content, " +", at)
		if runStart == nil or runEnd == nil then
			table.insert(pieces, { kind = kind, content = string.sub(content, at), span = #content - at + 1 })
			break
		end
		if runStart > at then
			table.insert(pieces, { kind = kind, content = string.sub(content, at, runStart - 1), span = runStart - at })
		end
		const runLength = runEnd - runStart + 1
		table.insert(pieces, { kind = kind, content = string.rep(options.glyph, runLength), span = runLength })
		at = runEnd + 1
	end
	return pieces
end

--[[
	Builds a lexer wrapping the default one with the given options. Its scan
	feeds full builds and its navigator feeds label population, and both
	hand out the same pieces, so a full build is the ground truth an
	incremental one has to match.
]]
function VisibleSpaces.lexer(options: Options): any
	assert(options.selfTrim or not options.split, "a splitting wrapper has to trim its first token itself")

	const function scan(src: string)
		const iterate = Lexer.scan(src)
		const queue: { Piece } = {}
		local read = 0
		return function(): (string?, string)
			if read >= #queue then
				const kind, content = iterate()
				if kind == nil then
					return nil, ""
				end
				table.clear(queue)
				read = 0
				for _, piece in toPieces(options, kind, content) do
					table.insert(queue, piece)
				end
			end
			read += 1
			const piece = queue[read]
			return piece.kind, piece.content
		end
	end

	const function navigator()
		const base = Lexer.navigator()
		local queue: { Piece } = {}
		local read = 0
		local headTrim = 0

		const nav = {}

		function nav.SetSource(_self: any, sourceString: string)
			queue, read, headTrim = {}, 0, 0
			base:SetSource(sourceString)
		end

		function nav.HotswapSource(_self: any, sourceString: string): number
			queue, read, headTrim = {}, 0, 0
			return base:HotswapSource(sourceString)
		end

		function nav.SeekToByte(_self: any, position: number): number
			queue, read, headTrim = {}, 0, 0
			const trim = base:SeekToByte(position)
			if options.selfTrim then
				headTrim = trim
				return 0
			end
			return trim
		end

		function nav.Next(_self: any): (string?, string, number?)
			if read >= #queue then
				local kind, content = base:Next()
				if kind == nil then
					return nil, ""
				end
				if headTrim > 0 then
					content = string.sub(content, headTrim + 1)
					headTrim = 0
				end
				queue = toPieces(options, kind, content)
				read = 0
			end
			read += 1
			const piece = queue[read]
			if options.spans then
				return piece.kind, piece.content, piece.span
			end
			return piece.kind, piece.content
		end

		function nav.Destroy(_self: any)
			base:Destroy()
		end

		if options.rejoin then
			function nav.RejoinTail(_self: any): number?
				return base:RejoinTail()
			end
		end

		return nav
	end

	return {
		scan = scan,
		navigator = navigator,
	}
end

-- A wrapper built like a real visible whitespace mode: spaces split out
-- into their own tokens and drawn as a middle dot, which takes two bytes.
VisibleSpaces.DOT = table.freeze({ glyph = "·", spans = true, split = true, selfTrim = true, rejoin = true })

-- A wrapper that draws spaces inside whole tokens, so its transformed
-- tokens hold line feeds, and leaves the head trim to the caller.
VisibleSpaces.WHOLE_TOKENS =
	table.freeze({ glyph = "·", spans = true, split = false, selfTrim = false, rejoin = true })

-- The real wrapper's shape without spans, which carries lines over from
-- the wrong place. Tests use it to show that they catch the bug.
VisibleSpaces.NO_SPANS = table.freeze({ glyph = "·", spans = false, split = true, selfTrim = true, rejoin = true })

-- A one byte glyph keeps every token its source's length, so it needs no
-- spans at all.
VisibleSpaces.ONE_BYTE = table.freeze({ glyph = ".", spans = false, split = true, selfTrim = true, rejoin = true })

-- The one byte glyph again, reporting spans that always equal the content's
-- length, which has to change nothing.
VisibleSpaces.ONE_BYTE_SPANS = table.freeze({ glyph = ".", spans = true, split = true, selfTrim = true, rejoin = true })

-- The source the scripted edits start from. It indents with spaces, holds
-- runs of spaces inside strings and comments, and ends in a long tail of
-- lines an edit near the top leaves alone.
const function startingSource(): string
	const lines = {
		'local Players = game:GetService("Players")',
		"",
		"local function greet(player: Player, greeting: string?)",
		"    local name = player.DisplayName",
		"    if greeting ~= nil then",
		"        print(`{greeting},  {name}!`)",
		"    else",
		'        print("Hello,  " .. name .. "!")',
		"    end",
		"end",
		"",
		"for _, player in Players:GetPlayers() do",
		'    greet(player, "Welcome  back")',
		"end",
		"",
		"local config = {",
		"    speed = 16,",
		"    jumpPower = 50,",
		'    label = "fast  runner",',
		"}",
		"",
		"do",
	}
	for n = 1, 40 do
		table.insert(lines, `    local value{n} = math.floor({n} * 2)  -- note  {n}`)
	end
	table.insert(lines, "end")
	table.insert(lines, "return config")
	return table.concat(lines, "\n")
end

--[[
	Replaces the one occurrence of old in the source with new, failing when
	the scripted edits drift out of step with the source.
]]
const function replaceOnce(source: string, old: string, new: string): string
	const first, last = string.find(source, old, 1, true)
	assert(first ~= nil and last ~= nil, `scripted edit cannot find {old}`)
	assert(string.find(source, old, last + 1, true) == nil, `scripted edit finds {old} twice`)
	return string.sub(source, 1, first - 1) .. new .. string.sub(source, last + 1)
end

--[[
	Returns the sources a scripted run of edits walks through, starting with
	the source it first highlights. The edits insert and delete lines, edit
	inside lines, add and remove trailing spaces, change indentation, open
	and close a long comment and a long string, join lines, and edit both
	ends of the source.
]]
function VisibleSpaces.scriptedSources(): { string }
	const sources = { startingSource() }
	const function step(old: string, new: string)
		table.insert(sources, replaceOnce(sources[#sources], old, new))
	end
	step("local name = player.DisplayName", "local name = player.Name")
	step('("Players")\n', '("Players")\nlocal RunService = game:GetService("RunService")\n')
	step("    speed = 16,\n    jumpPower = 50,\n", "")
	step('game:GetService("Players")', 'game:GetService("Players")   ')
	step('    greet(player, "Welcome  back")', '    greet(player, "Welcome  back")    ')
	step('"Welcome  back")    ', '"Welcome  back")')
	step("\nfor _, player", "\n--[[ for _, player")
	step("Players:GetPlayers() do", "Players:GetPlayers() do  ]]")
	step("--[[ for _, player", "for _, player")
	step('label = "fast  runner",', "label = [[fast  runner")
	step("label = [[fast  runner", "label = [[fast  runner  ]],")
	step("label = [[fast  runner  ]],", 'label = "fast  runner",')
	step('    greet(player, "Welcome  back")', '        greet(player,   "Welcome  back")')
	step("local function greet", "local  function  greet")
	step("    local value7 = math.floor(7 * 2)  -- note  7\n", "")
	step(
		"    local value3 = math.floor(3 * 2)  -- note  3\n",
		"    local value3 = math.floor(3 * 2)  -- note  3\n    local extra = 3\n"
	)
	step("-- note  20\n    local value21", "-- note  20    local value21")
	step('local Players = game:GetService("Players")   ', '  local Players = game:GetService("Players")')
	step("return config", "return config  \n  -- done  ")
	step("\n\nlocal config", "\n\nlocal  config")
	return sources
end

return VisibleSpaces
