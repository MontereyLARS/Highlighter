--!strict
--!optimize 2

--[[
	Pure text work for the highlighter. This module normalizes and escapes
	source strings, wraps text in rich text color tags, and turns lexer token
	streams into rich text lines. Nothing in here touches Instances.
]]

const types = require(script.Parent.types)
const Theme = require(script.Parent.theme)

const defaultLexer = require(script.Parent.lexer) :: types.Lexer
const Navigator = require(script.Parent.lexer.navigator)

const BYTE_NEWLINE = string.byte("\n")

-- Control characters that normalize strips, including delete at 127. Newlines
-- and tabs are excluded because newlines delimit lines and tabs convert to
-- spaces instead. Carriage returns are included, which is what turns CRLF
-- line endings into plain LF. The set is spelled as the complement of
-- non-control bytes, tab, and newline because a bracket class checks its
-- members one by one for every byte of the source, and three members match
-- the same bytes as listing all thirty-two in about a third of the time.
const CONTROL_CHARACTERS = "[^%C\t\n]+"

-- Every byte the control class matches, as one character strings. A clean
-- source is by far the common case, since the highlighter writes normalized
-- text back, and proving it clean with the class pattern runs the matcher
-- at every byte. A plain find for one byte runs a memchr instead, so testing
-- each of these bytes in turn answers the same question many times faster.
-- The set comes from the pattern itself, so the two can never disagree.
-- The carriage return goes first since CRLF line endings are the dirty
-- input seen most, which lets that case stop at its first find.
const CONTROL_BYTES: { string } = { "\r" }
for byteValue = 0, 255 do
	const char = string.char(byteValue)
	if char ~= "\r" and string.find(char, CONTROL_CHARACTERS) ~= nil then
		table.insert(CONTROL_BYTES, char)
	end
end
assert(string.find("\r", CONTROL_CHARACTERS) ~= nil, "the control class must match carriage returns")

const RichText = {}

-- How an edit moved the lines after it. Every line from firstLine on, which
-- starts at firstByte of the new source, matches the old source's line
-- lineDelta lines earlier byte for byte, and so does everything after it.
export type LineShift = {
	firstLine: number,
	firstByte: number,
	lineDelta: number,
}

export type BuildLinesOptions = {
	src: string,
	lexer: types.Lexer,
	-- An optional token iterator that stands in for scanning src, following
	-- the same contract as the lexer's scan iterator. Label population feeds
	-- one backed by its navigator cache so an edit skips rescanning tokens
	-- the edit left untouched. The iterator must cover the lines of src
	-- exactly, from the first byte of startLine when one is given, through
	-- the end of src or through the end of the line before the first carried
	-- line. Its contents may differ from the text of src, as with a lexer
	-- that draws spaces as visible glyphs, so long as their line feeds are
	-- the line feeds of src.
	tokens: (() -> (string?, string))?,
	-- The line number the first emitted line takes, defaulting to one.
	-- Callers that skip rebuilding a clean prefix pass the first dirty line
	-- here along with a tokens iterator starting at that line's first byte.
	startLine: number?,
	customLang: { [string]: string }?,
	alwaysTagText: boolean,
	onLine: (lineNumber: number, richText: string) -> (),
}

--[[
	Prepares raw source for highlighting by stripping control characters and
	replacing tabs with four spaces. The highlighter writes normalized text
	back to the textObject, so every keystroke after the first hands in text
	that is already clean, and gsub would still build a byte identical copy
	of the whole source. Plain finds gate each pass to text that needs it.
]]
function RichText.normalize(src: string): string
	for _, controlByte in CONTROL_BYTES do
		if string.find(src, controlByte, 1, true) ~= nil then
			src = string.gsub(src, CONTROL_CHARACTERS, "")
			break
		end
	end
	if string.find(src, "\t", 1, true) ~= nil then
		src = string.gsub(src, "\t", "    ")
	end
	return src
end

-- Replacements for the characters rich text parses as markup. gsub applies
-- them in a single pass over the text, so replacement text is never
-- rescanned and the ampersand inside an inserted escape stays as it is.
const RICH_TEXT_ESCAPES = table.freeze({
	["&"] = "&amp;",
	["<"] = "&lt;",
	[">"] = "&gt;",
	['"'] = "&quot;",
	["'"] = "&apos;",
} :: { [string]: string })
const RICH_TEXT_UNSAFE = "[&<>\"']"

-- The token kinds whose contents can equal a bare customLang word. Strings
-- carry their quotes and comments their dashes, so only the word kinds can
-- ever match, and gating on them keeps the trim allocation off every other
-- token.
const WORD_KINDS = table.freeze({
	iden = true,
	keyword = true,
	builtin = true,
	type = true,
	bool = true,
	["nil"] = true,
	functionName = true,
	method = true,
	property = true,
} :: { [string]: boolean })

--[[
	Escapes characters that rich text would otherwise parse as markup. Most
	tokens carry no markup characters, and gsub would still build and rehash
	a byte identical copy for them, so a find gates the gsub to text that
	actually needs escaping.
]]
function RichText.sanitize(text: string): string
	if string.find(text, RICH_TEXT_UNSAFE) == nil then
		return text
	end
	return (string.gsub(text, RICH_TEXT_UNSAFE, RICH_TEXT_ESCAPES))
end

--[[
	Counts the line feeds in the given byte range of the text.
]]
const function countNewlines(text: string, first: number, last: number): number
	local count = 0
	local newlineAt = string.find(text, "\n", first, true)
	while newlineAt ~= nil and newlineAt <= last do
		count += 1
		newlineAt = string.find(text, "\n", newlineAt + 1, true)
	end
	return count
end

--[[
	Finds the byte holding the count-th line feed of the text, or returns nil
	when the text holds fewer line feeds than that.
]]
const function nthNewline(text: string, count: number): number?
	local newlineAt = 0
	for _ = 1, count do
		const found = string.find(text, "\n", newlineAt + 1, true)
		if found == nil then
			return nil
		end
		newlineAt = found
	end
	return newlineAt
end

-- How many bytes back from the end of the reused bytes the line start
-- search looks before it gives up and counts lines from the top instead,
-- which bounds the cost of a source with very long lines.
const LINE_START_SEARCH = 512

--[[
	Finds the first line that does not end inside the first reusedBytes bytes
	of src, returning its line number and the byte it starts on. Counting the
	line feeds before it from the top costs a find per line, so when
	lineCount gives how many lines src holds and more of src sits before the
	reused bytes' end than after it, the line start comes from stepping back
	to the nearest line feed and its number from counting the lines below.
]]
const function firstUnreusedLine(src: string, reusedBytes: number, lineCount: number?): (number, number)
	if lineCount ~= nil and reusedBytes > #src - reusedBytes then
		const searchFloor = math.max(reusedBytes - LINE_START_SEARCH, 0)
		for position = reusedBytes, searchFloor + 1, -1 do
			if string.byte(src, position) == BYTE_NEWLINE then
				const lineStart = position + 1
				return lineCount - countNewlines(src, lineStart, #src), lineStart
			end
		end
		if searchFloor == 0 then
			-- No line feed sits inside the reused bytes at all.
			return 1, 1
		end
	end
	local startLine, lineStart = 1, 1
	local newlineAt = string.find(src, "\n", 1, true)
	while newlineAt ~= nil and newlineAt <= reusedBytes do
		startLine += 1
		lineStart = newlineAt + 1
		newlineAt = string.find(src, "\n", newlineAt + 1, true)
	end
	return startLine, lineStart
end

--[[
	Works out how an edit from oldSrc to newSrc moved the lines after it, or
	returns nil when no whole line survives the edit unchanged at the end of
	both sources. The sources split into a shared prefix, changed middles,
	and a shared suffix, and the first line counts as surviving when it
	starts inside the shared suffix at a point that is a line start in both
	sources. oldLineCount is how many lines oldSrc holds, which lets the
	line number come from counting whichever side of the split is shorter.
]]
function RichText.lineShift(oldSrc: string, newSrc: string, oldLineCount: number): LineShift?
	const prefix = Navigator.commonPrefixLength(oldSrc, newSrc)
	const suffix = Navigator.commonSuffixLength(oldSrc, newSrc, prefix)
	const newSuffixStart = #newSrc - suffix + 1
	const oldSuffixStart = #oldSrc - suffix + 1

	local firstByte: number? = nil
	if
		(newSuffixStart == 1 or string.byte(newSrc, newSuffixStart - 1) == BYTE_NEWLINE)
		and (oldSuffixStart == 1 or string.byte(oldSrc, oldSuffixStart - 1) == BYTE_NEWLINE)
	then
		firstByte = newSuffixStart
	else
		-- Any later line start has its line feed inside the shared suffix,
		-- so it is a line start in both sources.
		const newlineAt = string.find(newSrc, "\n", newSuffixStart, true)
		if newlineAt ~= nil then
			firstByte = newlineAt + 1
		end
	end
	if firstByte == nil then
		return nil
	end

	const lineDelta = countNewlines(newSrc, prefix + 1, newSuffixStart - 1)
		- countNewlines(oldSrc, prefix + 1, oldSuffixStart - 1)
	local firstLine: number
	if firstByte - 1 <= #newSrc - firstByte then
		firstLine = 1 + countNewlines(newSrc, 1, firstByte - 1)
	else
		firstLine = oldLineCount + lineDelta - countNewlines(newSrc, firstByte, #newSrc)
	end
	return {
		firstLine = firstLine,
		firstByte = firstByte,
		lineDelta = lineDelta,
	}
end

--[[
	Builds the token iterator and start line that resume a rebuild through a
	navigator's cache. The navigator hotswaps to src, and when canSkip is
	true every line ending inside the reused bytes is skipped, so the
	iterator starts at the first line the edit could have changed with the
	head of its first token trimmed to that line's first byte. Callers hand
	both results to buildLines together, since the iterator only covers src
	from the returned line on. A nil navigator yields a nil iterator, which
	makes buildLines scan src itself from line one. The iterator tracks its
	place in src through the spans the navigator reports, as the
	TokenNavigator contract describes, and hands buildLines only each
	token's kind and content.

	When carryFromByte is given, the caller holds a previous build whose
	lines from that byte's line on survived the edit unchanged, just moved.
	The navigator then scans ahead to where it rejoins the previous source's
	tokens, and every line starting at or after both points holds exactly
	the tokens it held before, so it would rebuild byte identical to the
	line the caller already has. The iterator stops at the end of the line
	before the first such line, and that line's number comes back third so
	the caller can carry the rest over instead of rebuilding it.

	The optional lineCount is how many lines src holds. It only speeds up
	finding where the rebuild starts, so it must be exact when given.
]]
function RichText.resumeTokens(
	navigator: types.TokenNavigator?,
	src: string,
	canSkip: boolean,
	carryFromByte: number?,
	lineCount: number?
): ((() -> (string?, string))?, number, number?)
	if navigator == nil then
		return nil, 1, nil
	end

	const reusedBytes = navigator:HotswapSource(src)

	-- Every line that ends inside the reused bytes rebuilds byte identical
	-- to what its consumer already holds, so the walk finds the first line
	-- the edit could have changed and the byte it starts on.
	local startLine = 1
	local buildFromByte = 1
	if canSkip then
		startLine, buildFromByte = firstUnreusedLine(src, reusedBytes, lineCount)
	end

	-- The carried lines start at the first line start the rejoined tokens
	-- and the caller's surviving lines both cover. The rejoin scan reads
	-- ahead before the seek below, since it can only extend the cache.
	local carriedLine: number? = nil
	local lastByte = math.huge
	const rejoinTail = navigator.RejoinTail
	if canSkip and carryFromByte ~= nil and type(rejoinTail) == "function" then
		const rejoinStart = rejoinTail(navigator)
		if rejoinStart ~= nil then
			local carryStart: number? = math.max(rejoinStart, carryFromByte)
			if carryStart ~= nil and carryStart > 1 and string.byte(src, carryStart - 1) ~= BYTE_NEWLINE then
				const newlineAt = string.find(src, "\n", carryStart, true)
				carryStart = if newlineAt ~= nil then newlineAt + 1 else nil
			end
			if carryStart ~= nil and carryStart > buildFromByte then
				carriedLine = startLine + countNewlines(src, buildFromByte, carryStart - 1)
				-- The line feed ending the last rebuilt line belongs to the
				-- carried line's predecessor, and buildLines finishes the
				-- final line on its own, so delivery stops just before it.
				lastByte = carryStart - 2
			end
		end
	end

	-- The first read comes back from the cache as a whole token, so any
	-- head bytes belonging to already skipped lines trim off before the
	-- consumer sees them, and the tail of the last delivered token trims
	-- off when the iterator stops before the carried lines. Position counts
	-- source bytes, which a token covers as many of as its span says. A
	-- token whose span equals its content's length, as every token without
	-- a span does, stands for the source one byte for one, so both cuts
	-- count bytes of its content. A token whose span differs from its
	-- content's length may hold text the source does not, like a glyph
	-- drawn for a space, so counting its content's bytes would land in the
	-- wrong place and could split a character. Its cuts land on line feeds
	-- instead, which its content holds one for one with the source it
	-- covers. buildFromByte is a line start, so the trimmed head ends in a
	-- line feed, and lastByte sits right before one, so the cut tail starts
	-- with one. Should a navigator break that rule, a content holding too
	-- few line feeds for its head cut is dropped whole, and one holding too
	-- few for its tail cut is kept whole, since its line feeds then run out
	-- before they could reach a carried line.
	local trimHead = navigator:SeekToByte(buildFromByte)
	local position = buildFromByte
	return function(): (string?, string)
		if position > lastByte then
			return nil, ""
		end
		local kind, content, reportedSpan = navigator:Next()
		if kind == nil then
			return nil, ""
		end
		local span = if reportedSpan ~= nil then reportedSpan else #content
		const literal = span == #content
		if trimHead > 0 then
			if literal then
				content = string.sub(content, trimHead + 1)
			else
				const headBreak = nthNewline(content, countNewlines(src, buildFromByte - trimHead, buildFromByte - 1))
				content = if headBreak ~= nil then string.sub(content, headBreak + 1) else ""
			end
			span -= trimHead
			trimHead = 0
		end
		const finish = position + span - 1
		if finish > lastByte then
			if literal then
				content = string.sub(content, 1, lastByte - position + 1)
			else
				const tailBreak = nthNewline(content, countNewlines(src, position, lastByte) + 1)
				if tailBreak ~= nil then
					content = string.sub(content, 1, tailBreak - 1)
				end
			end
		end
		position = finish + 1
		return kind, content
	end,
		startLine,
		carriedLine
end

--[[
	Walks the source's tokens once and emits one rich text string per line
	through the onLine callback, beginning at startLine when the options
	carry one. A line's tokens can change from edits on earlier lines alone,
	so every line from the start line on builds, and callers that want to
	skip work compare the built text against what they already have. When
	alwaysTagText is false, text in the default identifier color skips its
	font tag since the consuming label already renders that color. Returns
	the last line number emitted.
]]
function RichText.buildLines(options: BuildLinesOptions): number
	const customLang = options.customLang
	const alwaysTagText = options.alwaysTagText
	const onLine = options.onLine
	-- Rebound as a local so the per token loop skips the module field read.
	const sanitize = RichText.sanitize

	const idenTag = Theme.getOpenTag("iden")

	-- The theme prebuilds the open font tags, so this call level cache only
	-- resolves each kind once against alwaysTagText. An empty string means
	-- pieces of that kind go into the line untagged.
	const openTags: { [string]: string } = {}

	--[[
		Resolves and caches the open font tag for a token kind, or an empty
		string when that kind's text should stay untagged because it renders
		in the default color the consuming label already has.
	]]
	const function resolveOpenTag(kind: string): string
		-- The kind is cast because it arrives widened to a plain string.
		local openTag = Theme.getOpenTag(kind :: types.TokenName)
		if not alwaysTagText and openTag == idenTag then
			openTag = ""
		end
		openTags[kind] = openTag
		return openTag
	end

	-- Escaping and splitting a token's text into line pieces depend on the
	-- text alone, and source code repeats the same texts constantly, from
	-- keywords to the line break and indentation merged onto the end of
	-- nearly every line. So each distinct text is prepared once per build,
	-- single line text as its escaped form and multiline text as its
	-- escaped line pieces, which the pieces loop only ever reads.
	const preparedTexts: { [string]: string | { string } } = {}

	local richTextBuffer, bufferIndex, lineNumber = table.create(16), 0, options.startLine or 1

	--[[
		Appends one line piece of a token onto the current line's buffer.
		Tagged pieces go in as three slots so the per line table.concat does
		the joining, which avoids allocating a wrapped string per piece.
		Empty pieces skip the tag so blank lines stay truly empty. Sources
		reach the builder normalized, so a nonempty piece always has
		something to render.
	]]
	const function appendPiece(piece: string, openTag: string)
		if openTag ~= "" and piece ~= "" then
			richTextBuffer[bufferIndex + 1] = openTag
			richTextBuffer[bufferIndex + 2] = piece
			richTextBuffer[bufferIndex + 3] = "</font>"
			bufferIndex += 3
		else
			bufferIndex += 1
			richTextBuffer[bufferIndex] = piece
		end
	end

	--[[
		Turns one token into line pieces on the current buffer, finishing and
		emitting lines as the token's newlines go by.
	]]
	const function handleToken(token: string, content: string)
		local openTag = openTags[token]
		if openTag == nil then
			openTag = resolveOpenTag(token)
		end
		if customLang ~= nil and WORD_KINDS[token] ~= nil then
			-- The lexer merges surrounding whitespace into token contents while
			-- customLang lists bare words, so the lookup trims the edges off.
			const word = string.match(content, "^%s*(.-)%s*$")
			if word ~= nil and customLang[word] ~= nil then
				openTag = openTags.custom
				if openTag == nil then
					openTag = resolveOpenTag("custom")
				end
			end
		end

		local prepared = preparedTexts[content]
		if prepared == nil then
			const sanitized = sanitize(content)
			-- Most tokens sit on a single line, so they skip the split and
			-- the table it allocates.
			prepared = if string.find(sanitized, "\n", 1, true) == nil then sanitized else string.split(sanitized, "\n")
			preparedTexts[content] = prepared
		end

		if type(prepared) == "string" then
			appendPiece(prepared, openTag)
		else
			for l, tokenLine in prepared do
				-- Every piece after the first sits on a new line, so the
				-- current line is finished and emitted before moving on.
				if l > 1 then
					onLine(lineNumber, table.concat(richTextBuffer))
					lineNumber += 1
					bufferIndex = 0
					table.clear(richTextBuffer)
				end

				appendPiece(tokenLine, openTag)
			end
		end
	end

	-- A caller-provided token iterator replaces scanning the source outright.
	-- Otherwise the direct callback walk skips the iterator's coroutine round
	-- trip per token, so it wins whenever the lexer offers it.
	const tokens = options.tokens
	const scanEach = options.lexer.scanEach
	if tokens ~= nil then
		for token, content in tokens do
			handleToken(token, content)
		end
	elseif scanEach ~= nil then
		scanEach(options.src, handleToken)
	else
		for token, content in options.lexer.scan(options.src) do
			handleToken(token, content)
		end
	end

	onLine(lineNumber, table.concat(richTextBuffer))

	return lineNumber
end

--[[
	Builds rich text lines from the given source code.
	Useful for cases where you want to render the labels yourself.
]]
function RichText.buildRichTextLines(props: types.BuildRichTextLinesProps): { string }
	const src = RichText.normalize(props.src)

	-- Counting newlines through plain finds sizes the array without gsub
	-- building a full copy of the source just to report its match count.
	local lineCount = 1
	local newlineAt = string.find(src, "\n", 1, true)
	while newlineAt ~= nil do
		lineCount += 1
		newlineAt = string.find(src, "\n", newlineAt + 1, true)
	end

	const richTextLines = table.create(lineCount) :: { string }

	RichText.buildLines({
		src = src,
		lexer = props.lexer or defaultLexer,
		customLang = props.customLang,
		alwaysTagText = true,
		onLine = function(lineNumber: number, richText: string)
			richTextLines[lineNumber] = richText
		end,
	})

	return richTextLines
end

return RichText
