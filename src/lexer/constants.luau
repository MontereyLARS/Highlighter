--!strict
--!optimize 2

--[[
	Static classification tables the scanner dispatches on. The language module
	holds the word tables, while this module holds raw byte values, byte class
	lookups, the lexemes that leave the scanner expecting an operand, and the
	keywords whose meaning depends on where they sit.
	Operator lexemes and the type context words live inline in the scanner's
	comparison chains since nothing else reads them.
]]

-- Byte class lookups, indexed by byte value. Bytes at 128 and above are
-- treated as identifier characters so multibyte text lexes as idens.
const IS_SPACE: { [number]: boolean } = {}
const IS_DIGIT: { [number]: boolean } = {}
const IS_IDEN_START: { [number]: boolean } = {}
const IS_IDEN_CHAR: { [number]: boolean } = {}
const IS_NUMBER_TAIL: { [number]: boolean } = {}
for byteValue = 0, 255 do
	const char = string.char(byteValue)
	IS_SPACE[byteValue] = string.find(char, "[%c%s]") ~= nil
	IS_DIGIT[byteValue] = string.find(char, "%d") ~= nil
	IS_IDEN_START[byteValue] = string.find(char, "[%a_]") ~= nil or byteValue >= 128
	IS_IDEN_CHAR[byteValue] = string.find(char, "[%w_]") ~= nil or byteValue >= 128
	-- Number tails follow Luau's lexer, which greedily consumes trailing
	-- ASCII alphanumerics so malformed literals like 3px stay one token.
	IS_NUMBER_TAIL[byteValue] = string.find(char, "[%w_]") ~= nil
end

-- The lexemes after which the next word has to be an operand or a name
-- being bound, so it can never start a statement. Every operator qualifies
-- except the closing brackets and the vararg, which end an expression, and
-- the semicolon, which ends a statement. The keywords are the ones that take
-- an expression or a binding name next. The contextual keyword check reads
-- this to tell a bare type at the start of a statement from a reference to
-- the global type function, like the one in {type}.
const EXPECTS_OPERAND: { [string]: boolean } = {}
for _, lexeme in
	{
		"=",
		"==",
		"~=",
		"<",
		"<=",
		">",
		">=",
		"+",
		"-",
		"*",
		"/",
		"//",
		"%",
		"^",
		"..",
		"#",
		"~",
		"(",
		"{",
		"[",
		",",
		".",
		":",
		"::",
		"->",
		"?",
		"|",
		"&",
		"@",
		"+=",
		"-=",
		"*=",
		"/=",
		"//=",
		"%=",
		"^=",
		"..=",
		"and",
		"or",
		"not",
		"return",
		"if",
		"elseif",
		"while",
		"until",
		"in",
		"for",
		"local",
		"const",
		"function",
	}
do
	EXPECTS_OPERAND[lexeme] = true
end

-- Keywords that only ever appear in statements, never inside an expression.
-- The if-expression tracking resets on them, so an unfinished if-expression
-- cannot make later then and else keywords read as expression branches.
const STATEMENT_KEYWORDS: { [string]: boolean } = {
	["const"] = true,
	["do"] = true,
	["end"] = true,
	["for"] = true,
	["local"] = true,
	["repeat"] = true,
	["until"] = true,
	["while"] = true,
}

-- The keywords Luau's lexer emits as plain names, which its parser only
-- promotes to keywords at the start of a statement whose primary expression
-- is the bare name alone. Anywhere else, as in {type}, continue = 1, or the
-- second word of const const, they are ordinary names. typeof is only ever a
-- keyword inside a type expression, so outside one it always reads as the
-- global function, even alone at the start of a statement.
const CONTEXTUAL_KEYWORDS: { [string]: boolean } = {
	["const"] = true,
	["continue"] = true,
	["export"] = true,
	["type"] = true,
	["typeof"] = true,
}

return table.freeze({
	-- Byte values the dispatcher compares against directly.
	BYTE_NEWLINE = string.byte("\n"),
	BYTE_RETURN = string.byte("\r"),
	BYTE_QUOTE = string.byte('"'),
	BYTE_APOSTROPHE = string.byte("'"),
	BYTE_BACKTICK = string.byte("`"),
	BYTE_BACKSLASH = string.byte("\\"),
	BYTE_DASH = string.byte("-"),
	BYTE_PLUS = string.byte("+"),
	BYTE_STAR = string.byte("*"),
	BYTE_SLASH = string.byte("/"),
	BYTE_PERCENT = string.byte("%"),
	BYTE_CARET = string.byte("^"),
	BYTE_HASH = string.byte("#"),
	BYTE_TILDE = string.byte("~"),
	BYTE_DOT = string.byte("."),
	BYTE_COMMA = string.byte(","),
	BYTE_COLON = string.byte(":"),
	BYTE_SEMICOLON = string.byte(";"),
	BYTE_QUESTION = string.byte("?"),
	BYTE_PIPE = string.byte("|"),
	BYTE_AMPERSAND = string.byte("&"),
	BYTE_UNDERSCORE = string.byte("_"),
	BYTE_EQUALS = string.byte("="),
	BYTE_OPEN_PAREN = string.byte("("),
	BYTE_CLOSE_PAREN = string.byte(")"),
	BYTE_OPEN_BRACE = string.byte("{"),
	BYTE_CLOSE_BRACE = string.byte("}"),
	BYTE_OPEN_BRACKET = string.byte("["),
	BYTE_CLOSE_BRACKET = string.byte("]"),
	BYTE_LESS_THAN = string.byte("<"),
	BYTE_GREATER_THAN = string.byte(">"),
	BYTE_AT = string.byte("@"),
	BYTE_LOWER_E = string.byte("e"),
	BYTE_UPPER_E = string.byte("E"),
	BYTE_LOWER_U = string.byte("u"),
	BYTE_LOWER_Z = string.byte("z"),

	-- The entry the scanner's open bracket path records for a statement
	-- block, like a function body, opened inside a table constructor. It is
	-- a byte no bracket uses, so the path stays a plain string that restart
	-- snapshots carry and seeds restore without any translation.
	BLOCK_MARKER = "b",
	BYTE_BLOCK_MARKER = string.byte("b"),

	IS_SPACE = table.freeze(IS_SPACE),
	IS_DIGIT = table.freeze(IS_DIGIT),
	IS_IDEN_START = table.freeze(IS_IDEN_START),
	IS_IDEN_CHAR = table.freeze(IS_IDEN_CHAR),
	IS_NUMBER_TAIL = table.freeze(IS_NUMBER_TAIL),

	EXPECTS_OPERAND = table.freeze(EXPECTS_OPERAND),
	STATEMENT_KEYWORDS = table.freeze(STATEMENT_KEYWORDS),
	CONTEXTUAL_KEYWORDS = table.freeze(CONTEXTUAL_KEYWORDS),
})
