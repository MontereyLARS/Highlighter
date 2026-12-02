--!strict
--!optimize 2

--[[
	Shared type definitions used across the highlighter's modules. This module
	only exports types, so it returns nil.
]]

export type TextObject = TextLabel | TextBox

export type TokenName =
	"background"
	| "iden"
	| "keyword"
	| "builtin"
	| "type"
	| "string"
	| "number"
	| "comment"
	| "operator"
	| "bool"
	| "nil"
	| "functionName"
	| "method"
	| "property"
	| "custom"

export type TokenColors = {
	[TokenName]: Color3?,
}

export type HighlightProps = {
	textObject: TextObject,
	src: string?,
	forceUpdate: boolean?,
	lexer: Lexer?,
	customLang: { [string]: string }?,
}

export type BuildRichTextLinesProps = {
	src: string,
	lexer: Lexer?,
	customLang: { [string]: string }?,
}

-- The navigator contract label population resumes through. Next follows the
-- scan iterator's convention where the second value only matters while the
-- first is non-nil. A lexer may return a richer navigator (the built-in one
-- also carries Peek), but populate only requires these five methods and
-- falls back to plain scanning when any of them is missing. RejoinTail is
-- optional. When present, it scans ahead until the latest hotswap's scan
-- rejoins the previous source's tokens past the edit, and returns the byte
-- of the current source where they begin, or nil when it never rejoins.
-- Populate then carries every line from there on over from the previous
-- build instead of rebuilding it, so every token from that byte on has to
-- come out exactly as the previous build's tokens did from the matching
-- byte. A wrapper that forwards another navigator's RejoinTail keeps that
-- true as long as it turns equal tokens into equal tokens.
--
-- Every byte position the methods take or return counts source bytes, not
-- content bytes. Next may return a third value, the span, which is how many
-- source bytes the token covers. Without one, the token covers exactly its
-- content's length, which holds for any navigator that hands out source
-- text unchanged. A navigator whose contents differ from the source, like a
-- wrapper that draws spaces as visible glyphs, returns spans so populate
-- can tell where in the source each token ends. Spans follow these rules.
--   * The spans of consecutive tokens add up to exactly the source they
--     cover, starting at the byte handed to SeekToByte.
--   * A span that differs from its content's length is at least one. The
--     rebuild before carried lines stops at the first token starting past
--     the last rebuilt line, so a token covering no source at the end of
--     that line would go missing.
--   * The line feeds in a content stand for the line feeds of the source
--     its token covers, one to one and in order, since lines split on them.
-- Resuming at a line start trims the source bytes SeekToByte reports off the
-- token it seeks to, and stopping before carried lines cuts the last token
-- off at the line feed that ends the last rebuilt line. When a token's span
-- equals its content's length, both cuts count bytes of the content, as
-- they always have, so its bytes must stand for the source bytes at the
-- same places. Otherwise both cuts fall on the content's matching line
-- feed, which the trim always ends in and the cut always starts at, so a
-- transformed content is never split by byte counts. A navigator may also
-- trim the token itself and have SeekToByte return zero.
export type TokenNavigator = {
	SetSource: (self: TokenNavigator, sourceString: string) -> (),
	HotswapSource: (self: TokenNavigator, sourceString: string) -> number,
	SeekToByte: (self: TokenNavigator, position: number) -> number,
	Next: (self: TokenNavigator) -> (string?, string, number?),
	Destroy: (self: TokenNavigator) -> (),
	RejoinTail: ((self: TokenNavigator) -> number?)?,
}

export type Lexer = {
	scan: (src: string, startIndex: number?) -> () -> (TokenName?, string),
	scanEach: ((src: string, onToken: (TokenName, string) -> ()) -> ())?,
	navigator: (() -> TokenNavigator)?,
}

export type LabelingInfo = {
	-- The height of one line of text, which is also the distance from one
	-- line's top to the next.
	textHeight: number,
	textColor: Color3,
	textFont: Font,
	textSize: number,
	labelSize: UDim2,
}

export type ObjectData = {
	Text: string,
	Labels: { TextLabel },
	RichLines: { string },
	Lexer: Lexer?,
	CustomLang: { [string]: string }?,
	-- The token navigator serving this textObject's rebuilds, present when
	-- the lexer offers a navigator factory whose result carries the full
	-- TokenNavigator contract.
	Navigator: TokenNavigator?,
	-- How many lines Text holds, which is how many rich lines the latest
	-- build left in RichLines. An empty source counts zero, since it has no
	-- labels for an edit to move. Labels up to LineCount are visible, and
	-- every label past it is a hidden, blank spare.
	LineCount: number,
	-- The measured line height and the text settings it was measured for,
	-- or nil until a measurement succeeds.
	LineMetrics: LineMetrics?,
	-- The hidden label the line height is measured through, which lives in
	-- the label folder.
	Probe: TextLabel?,
	-- The line height every label was last aligned to, so an alignment pass
	-- with nothing new to apply can skip its writes. Nil means the labels
	-- may not all agree and the next pass writes them all.
	AlignedTextHeight: number?,
}

export type LineMetrics = {
	font: Font,
	textSize: number,
	lineHeight: number,
	height: number,
}

return nil
