--!optimize 2
const ReplicatedStorage = game:GetService("ReplicatedStorage")
const Packages = ReplicatedStorage:WaitForChild("Packages")
const DevPackages = ReplicatedStorage:WaitForChild("DevPackages")

const JestGlobals = require(DevPackages:WaitForChild("JestGlobals"))

const describe = JestGlobals.describe
const it = JestGlobals.it
const expect = JestGlobals.expect

const Highlighter = require(Packages:WaitForChild("Highlighter"))
const ThemeModule = require(Packages:WaitForChild("Highlighter"):WaitForChild("theme"))
const Types = require(Packages:WaitForChild("Highlighter"):WaitForChild("types"))

-- The theme owns the canonical token name list, so the tests iterate it
-- rather than maintaining a copy that could drift.
const ALL_TOKEN_KINDS: { Types.TokenName } = ThemeModule.tokenNames

--[[
	Grabs the hex string for a token color so tests can look for it inside
	built rich text.
]]
const function hexFor(tokenName: Types.TokenName): string
	return Highlighter.getTokenColor(tokenName):ToHex()
end

--[[
	Removes font tags and unescapes rich text entities, giving back the plain
	text that a rich text line renders.
]]
const function stripRichText(line: string): string
	local text = string.gsub(line, '<font color="#%x+">', "")
	text = string.gsub(text, "</font>", "")
	text = string.gsub(text, "&lt;", "<")
	text = string.gsub(text, "&gt;", ">")
	text = string.gsub(text, "&quot;", '"')
	text = string.gsub(text, "&apos;", "'")
	text = string.gsub(text, "&amp;", "&")
	return text
end

--[[
	Takes a snapshot of every token color so tests that change colors can put
	them back afterward.
]]
const function saveColors(): Types.TokenColors
	const saved: Types.TokenColors = {}
	for _, kind: Types.TokenName in ALL_TOKEN_KINDS do
		saved[kind] = Highlighter.getTokenColor(kind)
	end
	return saved
end

-- Sources with no tabs or control characters, so the plain text recovered
-- from their rich text lines must match them exactly.
const RECONSTRUCTION_SOURCES = table.freeze({
	"local x: number? = nil",
	'local s = "say \\"hi\\"" .. `sum {math.max(1, 2)} done`',
	"local s = [[\nraw text\n]]\nprint(s)",
	"--[[ multi\nline\ncomment ]]\nlocal done = true",
	"local html = \"<b>bold & 'quoted'</b>\"",
	")(*&^ garbage $$ ## !!",
	'local emoji = "🍕" .. `{"🎲"}`',
	"",
	"\n",
	"a\n\nb",
})

describe("buildRichTextLines", function()
	it("produces one rich text line per source line", function()
		const lines = Highlighter.buildRichTextLines({
			src = "local x = 1\nprint(x)\n-- done",
		})
		expect(#lines).toBe(3)
	end)

	it("wraps keywords in font tags", function()
		const lines = Highlighter.buildRichTextLines({
			src = "local x = 1",
		})
		expect(string.find(lines[1], hexFor("keyword"), 1, true) ~= nil).toBe(true)
	end)

	it("colors type annotations with the type token color", function()
		const lines = Highlighter.buildRichTextLines({
			src = "local x: number = 1",
		})
		expect(string.find(lines[1], hexFor("type"), 1, true) ~= nil).toBe(true)
	end)

	it("wraps identifiers in the iden color", function()
		const lines = Highlighter.buildRichTextLines({
			src = "identifier",
		})
		expect(lines[1]).toBe(`<font color="#{hexFor("iden")}">identifier</font>`)
	end)

	it("returns a single empty line for an empty source", function()
		const lines = Highlighter.buildRichTextLines({
			src = "",
		})
		expect(#lines).toBe(1)
		expect(lines[1]).toBe("")
	end)

	it("keeps a trailing newline as a final empty line", function()
		const lines = Highlighter.buildRichTextLines({
			src = "print(1)\n",
		})
		expect(#lines).toBe(2)
		expect(lines[2]).toBe("")
	end)

	it("keeps blank interior lines empty", function()
		const lines = Highlighter.buildRichTextLines({
			src = "local a = 1\n\nlocal b = 2",
		})
		expect(#lines).toBe(3)
		expect(lines[2]).toBe("")
	end)

	it("escapes rich text markup in source text", function()
		const lines = Highlighter.buildRichTextLines({
			src = "local s = \"<b>&</b>\" .. 'x'",
		})
		expect(string.find(lines[1], "<b>", 1, true)).toBe(nil)
		expect(string.find(lines[1], "&lt;b&gt;", 1, true) ~= nil).toBe(true)
		expect(string.find(lines[1], "&amp;", 1, true) ~= nil).toBe(true)
		expect(string.find(lines[1], "&quot;", 1, true) ~= nil).toBe(true)
		expect(string.find(lines[1], "&apos;", 1, true) ~= nil).toBe(true)
	end)

	it("converts tabs to four spaces", function()
		const lines = Highlighter.buildRichTextLines({
			src = "\tprint(1)",
		})
		expect(string.find(lines[1], "\t", 1, true)).toBe(nil)
		expect(stripRichText(lines[1])).toBe("    print(1)")
	end)

	it("strips control characters", function()
		const lines = Highlighter.buildRichTextLines({
			src = "local a\7 = 1",
		})
		expect(stripRichText(lines[1])).toBe("local a = 1")
	end)

	it("treats CRLF line endings like LF", function()
		const lines = Highlighter.buildRichTextLines({
			src = "local a = 1\r\nlocal b = 2",
		})
		expect(#lines).toBe(2)
		expect(stripRichText(lines[1])).toBe("local a = 1")
		expect(stripRichText(lines[2])).toBe("local b = 2")
	end)

	it("strips control characters and expands tabs together or apart", function()
		const cases = {
			{ "local a = 1", "local a = 1" },
			{ "\tlocal a = 1", "    local a = 1" },
			{ "local a\0\31 = 1\127\r\n", "local a = 1\n" },
			{ "\t\1local a\r\n\t= 1", "    local a\n    = 1" },
		}
		for _, case in cases do
			const lines = Highlighter.buildRichTextLines({ src = case[1] })
			expect(stripRichText(table.concat(lines, "\n"))).toBe(case[2])
		end
	end)

	it("reconstructs the plain text of every source", function()
		for _, source in RECONSTRUCTION_SOURCES do
			const lines = Highlighter.buildRichTextLines({
				src = source,
			})
			const rebuilt = table.create(#lines)
			for lineNumber, line in lines do
				rebuilt[lineNumber] = stripRichText(line)
			end
			expect(table.concat(rebuilt, "\n")).toBe(source)
		end
	end)

	it("emits balanced font tags on every line", function()
		for _, source in RECONSTRUCTION_SOURCES do
			const lines = Highlighter.buildRichTextLines({
				src = source,
			})
			for _, line in lines do
				const _, openCount = string.gsub(line, "<font", "")
				const _, closeCount = string.gsub(line, "</font>", "")
				expect(openCount).toBe(closeCount)
			end
		end
	end)

	it("tags each line of a multiline token separately", function()
		const lines = Highlighter.buildRichTextLines({
			src = "local s = [[\nraw\n]]",
		})
		expect(#lines).toBe(3)
		expect(lines[2]).toBe(`<font color="#{hexFor("string")}">raw</font>`)
	end)

	it("colors customLang words with the custom color", function()
		const lines = Highlighter.buildRichTextLines({
			src = "myFunc(a)",
			customLang = { myFunc = "custom" },
		})
		expect(string.find(lines[1], hexFor("custom"), 1, true) ~= nil).toBe(true)
	end)

	it("colors customLang words even when whitespace merges into their token", function()
		-- The lexer folds trailing whitespace into token contents, so the word
		-- arrives as "myFunc\n" on line one and "myFunc " on line two.
		const lines = Highlighter.buildRichTextLines({
			src = "myFunc\nmyFunc (a)",
			customLang = { myFunc = "custom" },
		})
		expect(string.find(lines[1], hexFor("custom"), 1, true) ~= nil).toBe(true)
		expect(string.find(lines[2], hexFor("custom"), 1, true) ~= nil).toBe(true)
	end)

	it("colors booleans and nil with their own token colors", function()
		const lines = Highlighter.buildRichTextLines({
			src = "true\nfalse\nnil",
		})
		expect(lines[1]).toBe(`<font color="#{hexFor("bool")}">true</font>`)
		expect(lines[2]).toBe(`<font color="#{hexFor("bool")}">false</font>`)
		expect(lines[3]).toBe(`<font color="#{hexFor("nil")}">nil</font>`)
		expect(hexFor("bool")).never.toBe(hexFor("keyword"))
	end)

	it("colors enum items with the property color", function()
		const lines = Highlighter.buildRichTextLines({
			src = "Enum.KeyCode.Clear",
		})
		const builtinTag = `<font color="#{hexFor("builtin")}">`
		const dot = `<font color="#{hexFor("operator")}">.</font>`
		const propertyTag = `<font color="#{hexFor("property")}">`
		expect(lines[1]).toBe(`{builtinTag}Enum</font>{dot}{builtinTag}KeyCode</font>{dot}{propertyTag}Clear</font>`)
	end)

	it("colors declared and called function names with the function name color", function()
		const lines = Highlighter.buildRichTextLines({
			src = "local function test() end\ncall()",
		})
		const functionTag = `<font color="#{hexFor("functionName")}">`
		expect(string.find(lines[1], functionTag .. "test</font>", 1, true) ~= nil).toBe(true)
		expect(string.find(lines[2], functionTag .. "call</font>", 1, true) ~= nil).toBe(true)
	end)

	it("uses the provided lexer", function()
		const stubLexer: Types.Lexer = {
			scan = function(src: string)
				local emitted = false
				return function(): (Types.TokenName?, string)
					if emitted then
						return nil, ""
					end
					emitted = true
					return "comment", src
				end
			end,
		}
		const lines = Highlighter.buildRichTextLines({
			src = "local x = 1",
			lexer = stubLexer,
		})
		expect(lines[1]).toBe(`<font color="#{hexFor("comment")}">local x = 1</font>`)
	end)
end)

describe("token colors", function()
	it("exposes the canonical token name list with a color for each", function()
		expect(#ThemeModule.tokenNames).toBe(15)
		-- The color map reads directly because getTokenColor falls back to
		-- iden, which would hide a missing entry.
		for _, kind in ThemeModule.tokenNames do
			expect(ThemeModule.tokenColors[kind]).toEqual(expect.any("Color3"))
		end
	end)

	it("defines a color for every token kind", function()
		for _, kind: Types.TokenName in ALL_TOKEN_KINDS do
			expect(Highlighter.getTokenColor(kind)).toEqual(expect.any("Color3"))
		end
	end)

	it("falls back to the identifier color for unknown token names", function()
		-- Custom lexers can emit kinds outside the built in set, and their
		-- color reads land here through the same widened string cast the rich
		-- text builder uses.
		const color = Highlighter.getTokenColor("unknownKind" :: any)
		expect(color).toEqual(Highlighter.getTokenColor("iden"))
	end)

	it("returns colors assigned through setTokenColors", function()
		const saved = saveColors()
		const newKeyword = Color3.fromRGB(255, 0, 0)

		Highlighter.setTokenColors({ keyword = newKeyword })
		const applied = Highlighter.getTokenColor("keyword")
		Highlighter.setTokenColors(saved)

		expect(applied).toEqual(newKeyword)
	end)

	it("merges given colors without touching the rest", function()
		const saved = saveColors()
		const originalIden = Highlighter.getTokenColor("iden")

		Highlighter.setTokenColors({ keyword = Color3.fromRGB(255, 0, 0) })
		const untouched = Highlighter.getTokenColor("iden")
		Highlighter.setTokenColors(saved)

		expect(untouched).toEqual(originalIden)
	end)

	it("applies updated colors to newly built lines", function()
		const saved = saveColors()
		const newKeyword = Color3.fromRGB(1, 2, 3)

		Highlighter.setTokenColors({ keyword = newKeyword })
		const lines = Highlighter.buildRichTextLines({
			src = "local x = 1",
		})
		Highlighter.setTokenColors(saved)

		expect(string.find(lines[1], newKeyword:ToHex(), 1, true) ~= nil).toBe(true)
	end)
end)

describe("matchStudioSettings", function()
	it("runs without error and tolerates repeated calls", function()
		const saved = saveColors()

		expect(function()
			Highlighter.matchStudioSettings()
			Highlighter.matchStudioSettings()
		end).never.toThrow()

		Highlighter.setTokenColors(saved)
	end)

	it("invokes the callback once when the initial apply succeeds", function()
		const saved = saveColors()

		local calls = 0
		const applied = ThemeModule.matchStudioSettings(function()
			calls += 1
		end)

		Highlighter.setTokenColors(saved)

		-- Outside a Studio plugin the settings are unreachable, nothing
		-- applies, and a silent callback is correct. The test place runs at
		-- plugin security, so the applied branch is the one that exercises.
		if applied then
			expect(calls).toBe(1)
		else
			expect(calls).toBe(0)
		end
	end)

	it("maps the literal, function, and property kinds to their Studio colors", function()
		const saved = saveColors()

		const applied = ThemeModule.matchStudioSettings(function() end)
		const matched: Types.TokenColors = {}
		for _, kind: Types.TokenName in ALL_TOKEN_KINDS do
			matched[kind] = Highlighter.getTokenColor(kind)
		end

		Highlighter.setTokenColors(saved)

		-- Outside a Studio plugin there is nothing to compare against.
		if not applied then
			return
		end
		const studioTheme = settings().Studio.Theme
		const expected: { [string]: Enum.StudioStyleGuideColor } = {
			bool = Enum.StudioStyleGuideColor.ScriptBool,
			["nil"] = Enum.StudioStyleGuideColor.ScriptNil,
			functionName = Enum.StudioStyleGuideColor.ScriptFunctionName,
			method = Enum.StudioStyleGuideColor.ScriptMethod,
			property = Enum.StudioStyleGuideColor.ScriptProperty,
		}
		for kind, styleColor in expected do
			expect(matched[kind :: Types.TokenName]).toEqual(studioTheme:GetColor(styleColor))
		end
	end)
end)

describe("normalize", function()
	const RichText = require(Packages:WaitForChild("Highlighter"):WaitForChild("richtext"))

	--[[
		The normalization rule spelled out with gsub passes, which strip every
		control character but tab and newline and expand each tab to four
		spaces. RichText.normalize must agree with it on every input.
	]]
	const function reference(src: string): string
		const stripped = string.gsub(src, "[^%C\t\n]+", "")
		return (string.gsub(stripped, "\t", "    "))
	end

	it("agrees with the reference on every single byte value", function()
		for byteValue = 0, 255 do
			const src = "local a" .. string.char(byteValue) .. "= 1\n"
			expect(RichText.normalize(src)).toBe(reference(src))
		end
	end)

	it("strips control characters but keeps tabs as spaces and newlines", function()
		expect(RichText.normalize("a\0b\1c\8d\11e\12f\13g\31h\127i")).toBe("abcdefghi")
		expect(RichText.normalize("a\r\nb")).toBe("a\nb")
		expect(RichText.normalize("\ta\t")).toBe("    a    ")
		expect(RichText.normalize("\t\r\t")).toBe("        ")
		expect(RichText.normalize("é🍕\128\255")).toBe("é🍕\128\255")
	end)

	it("returns clean and empty sources unchanged", function()
		expect(RichText.normalize("")).toBe("")
		const clean = "local x = 1\nprint(x)\n"
		expect(RichText.normalize(clean)).toBe(clean)
	end)

	it("agrees with the reference on a source holding every byte value", function()
		const bytes = table.create(256)
		for byteValue = 0, 255 do
			bytes[byteValue + 1] = string.char(byteValue)
		end
		const everyByte = table.concat(bytes)
		expect(RichText.normalize(everyByte)).toBe(reference(everyByte))
		expect(RichText.normalize(string.rep(everyByte, 3))).toBe(reference(string.rep(everyByte, 3)))
	end)

	it("agrees with the reference on random mixes of clean and control bytes", function()
		const random = Random.new(20261130)
		const alphabet = { "a", " ", "\n", "\t", "\r", "\0", "\127", "\31", "\11", "é", "<", "-" }
		for _ = 1, 300 do
			const length = random:NextInteger(0, 80)
			const pieces = table.create(length)
			for index = 1, length do
				-- Mostly clean bytes, so many sources need no stripping at all.
				if random:NextNumber() < 0.85 then
					pieces[index] = alphabet[random:NextInteger(1, 3)]
				else
					pieces[index] = alphabet[random:NextInteger(1, #alphabet)]
				end
			end
			const src = table.concat(pieces)
			expect(RichText.normalize(src)).toBe(reference(src))
		end
	end)
end)

describe("resumeTokens", function()
	const RichText = require(Packages:WaitForChild("Highlighter"):WaitForChild("richtext"))
	const Lexer = require(Packages:WaitForChild("Highlighter"):WaitForChild("lexer"))

	--[[
		Hotswaps a navigator that fully scanned oldSrc over to newSrc through
		resumeTokens and returns the start line along with every delivered
		token joined, so two resumes can be compared whole.
	]]
	const function resume(oldSrc: string, newSrc: string, lineCount: number?): (number, string)
		const navigator = Lexer.navigator()
		navigator:SetSource(oldSrc)
		local drained = 0
		while navigator:Next() ~= nil do
			drained += 1
		end
		const tokens, startLine = RichText.resumeTokens(navigator, newSrc, true, nil, lineCount)
		const pieces = {}
		if tokens ~= nil then
			for kind, content in tokens do
				table.insert(pieces, kind .. ":" .. content)
			end
		end
		return startLine, table.concat(pieces, "|")
	end

	--[[
		Asserts that handing resumeTokens the exact line count changes nothing
		about where the rebuild starts or what it delivers.
	]]
	const function expectSameWithLineCount(oldSrc: string, newSrc: string)
		const lineCount = select(2, string.gsub(newSrc, "\n", "")) + 1
		const plainLine, plainTokens = resume(oldSrc, newSrc, nil)
		const countedLine, countedTokens = resume(oldSrc, newSrc, lineCount)
		expect(countedLine).toBe(plainLine)
		expect(countedTokens).toBe(plainTokens)
	end

	const LINES = string.rep("local value = math.floor(input * 2)\nprint(value)\n\n", 30)

	it("starts at the same line when told the line count", function()
		expectSameWithLineCount(LINES .. "local tail = 1\n", LINES .. "local tail = 2\n")
		expectSameWithLineCount(LINES, LINES .. "\n")
		expectSameWithLineCount(LINES, LINES .. "x")
		expectSameWithLineCount(LINES .. "x", LINES)
		expectSameWithLineCount("local head = 1\n" .. LINES, "local head = 2\n" .. LINES)
		expectSameWithLineCount(LINES, LINES)
	end)

	it("starts at the same line when the edited line is very long", function()
		const longLine = "local long = " .. string.rep("1 + ", 300) .. "1"
		expectSameWithLineCount(LINES .. longLine .. " -- a", LINES .. longLine .. " -- b")
		expectSameWithLineCount(LINES .. longLine, LINES .. longLine .. "\n")
		expectSameWithLineCount(longLine .. "\n" .. longLine .. " x", longLine .. "\n" .. longLine .. " y")
	end)

	it("starts at the same line in a source with no line feeds", function()
		const oneLine = "local a = 1 " .. string.rep("local b = 2 ", 20)
		expectSameWithLineCount(oneLine .. "x", oneLine .. "y")
		const longOneLine = string.rep("local b = 2 ", 100)
		expectSameWithLineCount(longOneLine .. "x", longOneLine .. "y")
	end)

	it("starts at the same line across random edits near the end", function()
		const random = Random.new(512)
		for _ = 1, 100 do
			local source = string.sub(LINES, 1, random:NextInteger(1, #LINES))
			if random:NextNumber() < 0.3 then
				source ..= string.rep("z", random:NextInteger(400, 700))
			end
			const at = random:NextInteger(math.max(1, #source - 80), #source + 1)
			const insert = ({ "x", "\n", "\n\n", " ", "--", '"' })[random:NextInteger(1, 6)]
			const edited = string.sub(source, 1, at - 1) .. insert .. string.sub(source, at)
			expectSameWithLineCount(source, edited)
		end
	end)
end)

describe("lineShift", function()
	const RichText = require(Packages:WaitForChild("Highlighter"):WaitForChild("richtext"))

	--[[
		Counts the lines a source holds the way the label builder does, one
		more than its line feeds.
	]]
	const function lineCount(source: string): number
		return select(2, string.gsub(source, "\n", "")) + 1
	end

	--[[
		Asserts the shift from oldSrc to newSrc and that the line it names
		really does start the matching tail of both sources.
	]]
	const function expectShift(oldSrc: string, newSrc: string, firstLine: number, lineDelta: number)
		const shift = RichText.lineShift(oldSrc, newSrc, lineCount(oldSrc))
		expect(shift).never.toBe(nil)
		if shift == nil then
			return
		end
		expect(shift.firstLine).toBe(firstLine)
		expect(shift.lineDelta).toBe(lineDelta)
		const newTail = string.sub(newSrc, shift.firstByte)
		expect(string.sub(oldSrc, -#newTail)).toBe(newTail)
		const newLines = string.split(newSrc, "\n")
		const oldLines = string.split(oldSrc, "\n")
		expect(newLines[firstLine]).toBe(oldLines[firstLine - lineDelta])
	end

	it("follows lines an insertion pushes down", function()
		expectShift("a\nb\nc\nd", "a\nb\nX\nc\nd", 4, 1)
	end)

	it("follows lines a deletion at the head pulls up", function()
		expectShift("x\ny\na\nb", "a\nb", 1, -2)
	end)

	it("keeps lines in place after an edit inside a line", function()
		expectShift("a = 1\nb", "a = 2\nb", 2, 0)
	end)

	it("aligns a whole inserted line between unchanged ones", function()
		expectShift("A\nB\n", "A\nx = 1\nB\n", 3, 1)
	end)

	it("counts from the end when the shifted lines are the shorter side", function()
		const lines = {}
		for lineNumber = 1, 40 do
			lines[lineNumber] = `line {lineNumber}`
		end
		const oldSrc = table.concat(lines, "\n")
		table.insert(lines, 35, "new one")
		table.insert(lines, 35, "new two")
		expectShift(oldSrc, table.concat(lines, "\n"), 37, 2)
	end)

	it("reports nothing when no whole line survives at the end", function()
		expect(RichText.lineShift("a\nb", "a\nc", 2)).toBe(nil)
		expect(RichText.lineShift("a", "b", 1)).toBe(nil)
	end)
end)
