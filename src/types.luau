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
-- build instead of rebuilding it.
export type TokenNavigator = {
	SetSource: (self: TokenNavigator, sourceString: string) -> (),
	HotswapSource: (self: TokenNavigator, sourceString: string) -> number,
	SeekToByte: (self: TokenNavigator, position: number) -> number,
	Next: (self: TokenNavigator) -> (string?, string),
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
