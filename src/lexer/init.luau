--!strict
--!optimize 2

--[[
	Lexical scanner producing a stream of tokens from Luau source code.
	Built as a single-pass byte scanner so it can handle Luau syntax that
	pattern matching could not. It understands string escapes, interpolated
	strings with nested holes, type annotation operators, and contextual type positions.

	Lexer.scan(source) yields (kind, content) pairs whose contents
	concatenate back to the exact source, so consumers can walk token lengths
	to find positions. Whitespace merges into the preceding token's content.

	The possible token kinds are iden, keyword, builtin, type, string,
	number, comment, operator, bool, nil, functionName, method, and property.
]]

const Language = require(script.language)
const Constants = require(script.constants)
const Navigator = require(script.navigator)

const keywords = Language.keyword
const builtins = Language.builtin
const libraries = Language.libraries

const Lexer = {}
Lexer.language = Language

-- The constant tables rebind as locals so the scanner's hot loops read
-- upvalues instead of chasing module fields.
const BYTE_NEWLINE = Constants.BYTE_NEWLINE
const BYTE_RETURN = Constants.BYTE_RETURN
const BYTE_QUOTE = Constants.BYTE_QUOTE
const BYTE_APOSTROPHE = Constants.BYTE_APOSTROPHE
const BYTE_BACKTICK = Constants.BYTE_BACKTICK
const BYTE_BACKSLASH = Constants.BYTE_BACKSLASH
const BYTE_DASH = Constants.BYTE_DASH
const BYTE_PLUS = Constants.BYTE_PLUS
const BYTE_STAR = Constants.BYTE_STAR
const BYTE_SLASH = Constants.BYTE_SLASH
const BYTE_PERCENT = Constants.BYTE_PERCENT
const BYTE_CARET = Constants.BYTE_CARET
const BYTE_HASH = Constants.BYTE_HASH
const BYTE_TILDE = Constants.BYTE_TILDE
const BYTE_DOT = Constants.BYTE_DOT
const BYTE_COMMA = Constants.BYTE_COMMA
const BYTE_COLON = Constants.BYTE_COLON
const BYTE_SEMICOLON = Constants.BYTE_SEMICOLON
const BYTE_QUESTION = Constants.BYTE_QUESTION
const BYTE_PIPE = Constants.BYTE_PIPE
const BYTE_AMPERSAND = Constants.BYTE_AMPERSAND
const BYTE_UNDERSCORE = Constants.BYTE_UNDERSCORE
const BYTE_EQUALS = Constants.BYTE_EQUALS
const BYTE_OPEN_PAREN = Constants.BYTE_OPEN_PAREN
const BYTE_CLOSE_PAREN = Constants.BYTE_CLOSE_PAREN
const BYTE_OPEN_BRACE = Constants.BYTE_OPEN_BRACE
const BYTE_CLOSE_BRACE = Constants.BYTE_CLOSE_BRACE
const BYTE_OPEN_BRACKET = Constants.BYTE_OPEN_BRACKET
const BYTE_CLOSE_BRACKET = Constants.BYTE_CLOSE_BRACKET
const BYTE_LESS_THAN = Constants.BYTE_LESS_THAN
const BYTE_GREATER_THAN = Constants.BYTE_GREATER_THAN
const BYTE_AT = Constants.BYTE_AT
const BYTE_LOWER_E = Constants.BYTE_LOWER_E
const BYTE_UPPER_E = Constants.BYTE_UPPER_E
const BYTE_LOWER_U = Constants.BYTE_LOWER_U
const BYTE_LOWER_Z = Constants.BYTE_LOWER_Z
const BLOCK_MARKER = Constants.BLOCK_MARKER
const BYTE_BLOCK_MARKER = Constants.BYTE_BLOCK_MARKER
const IS_SPACE = Constants.IS_SPACE
const IS_DIGIT = Constants.IS_DIGIT
const IS_IDEN_START = Constants.IS_IDEN_START
const IS_IDEN_CHAR = Constants.IS_IDEN_CHAR
const IS_NUMBER_TAIL = Constants.IS_NUMBER_TAIL
const EXPECTS_OPERAND = Constants.EXPECTS_OPERAND
const STATEMENT_KEYWORDS = Constants.STATEMENT_KEYWORDS
const CONTEXTUAL_KEYWORDS = Constants.CONTEXTUAL_KEYWORDS

-- How many bytes past a token's start the restart watermark reserves for
-- the fixed peeks that never fold into maxRead, which are the one and two
-- byte reads in scanOperator and the dispatcher. The deepest of those
-- reaches one byte past the next token's start, from the third byte read of
-- a lone dot operator, and the second byte keeps a margin over it. A new
-- peek reaching deeper than this must fold its position into maxRead the
-- way the long lookahead helpers and checkTypeNewline do, or hotswap reuse
-- will silently trust tokens whose lookahead crossed an edit.
const FIXED_PEEK_SLACK = 2

--[[
	Scans one source string, calling yield(kind, content) for every token.
	All scanner state lives in locals here so concurrent scans of different
	sources never interfere. When a token ends at a safely resumable point,
	its yield also carries the open bracket path there and the furthest byte the
	scan has read, which is what lets the navigator resume a scan partway
	through an edited source. The optional seed restores the state such a
	resumed scan needs beyond its start position.
]]
const function scanSource(
	source: string,
	yield: (string, string, string?, number?) -> (),
	startIndex: number?,
	seed: Navigator.ScanSeed?
)
	const size = #source
	local index = startIndex or 1

	-- Tokens queue briefly before yielding so trailing whitespace can merge
	-- into them, and whitespace before the first token becomes its prefix.
	local queuedKind: string? = nil
	local queuedText = ""
	local pendingPrefix = ""

	-- The last three emitted token lexemes feed the library member heuristic,
	-- mirroring how members are detected for things like math.floor without
	-- misreading foo.floor. They hold exact lexemes with no whitespace, which
	-- lets the heuristic compare interned strings instead of running pattern
	-- matches on the identifier hot path.
	local previous1, previous2, previous3 = "", "", ""

	-- Bracket depth across parens, braces, and square brackets in code, and
	-- the depths at which interpolation holes opened. brackets spells out the
	-- open brackets themselves, innermost last, so depth always equals the
	-- number of brackets in it. Knowing which kind of bracket is innermost
	-- tells a table field separator from an argument or assignment comma.
	-- A statement block opened inside a table constructor, like the body of
	-- a function stored in one, pushes a block marker that its end or until
	-- pops, since a comma inside that block separates statement pieces
	-- rather than fields. Markers never count toward depth, and they only
	-- ever sit above an open brace, so an empty path never holds one.
	-- blockMarkers counts them, which lets the common path with none open
	-- skip every marker check.
	local depth = 0
	local brackets = ""
	local blockMarkers = 0
	const holeStack = {}

	-- A resumed scan restores the open brackets and previous token lexemes
	-- it would have had at this point in a full scan. Cached token contents
	-- carry merged whitespace, so they strip once here to restore the exact
	-- lexeme invariant the heuristic relies on.
	if seed ~= nil then
		brackets = seed.brackets
		const _, markerCount = string.gsub(brackets, BLOCK_MARKER, "")
		blockMarkers = markerCount
		depth = #brackets - markerCount
		previous1 = (string.gsub(seed.previous1, "[%c%s]+", ""))
		previous2 = (string.gsub(seed.previous2, "[%c%s]+", ""))
		previous3 = (string.gsub(seed.previous3, "[%c%s]+", ""))
	end

	-- The furthest byte position any lookahead has read. Restart snapshots
	-- report it so the navigator can prove that a cached token, and the
	-- scanner state after it, never depended on bytes that later changed.
	local maxRead = 0

	-- Snapshot of the resumable state at the start of the token currently
	-- being scanned. When restartable, the previous token's yield carries it,
	-- since the position right after that token is where a resume would begin.
	local snapBrackets = ""
	local snapWatermark = 0
	local snapRestartable = false

	-- Type context state. While typeMode is on, identifiers lex as type
	-- tokens until the context exits at its entry depth. typeAngle tracks
	-- generic argument brackets, typeofDepth suspends type classification
	-- inside typeof(...) since it takes a value expression, and the alias
	-- flags carry a "type Name = ..." statement through its equals sign.
	-- typeExpectsWord arms whenever the next identifier can extend the type
	-- expression, which is right after entering the context or a connector
	-- operator. An identifier arriving unarmed means a new value expression
	-- started on the same line, so the context exits instead of swallowing it.
	local typeMode = false
	local typeEntryDepth = 0
	local typeAngle = 0
	local typeContinues = false
	local typeExpectsWord = false
	local typeofDepth: number? = nil
	local typeofArmed = false
	local aliasNamePending = false
	local aliasAwaitEquals = false
	-- Set when a type keyword's alias head is still incomplete, like the
	-- first word of type type, where no equals sign follows yet. Luau's
	-- parser still reads the next name as the alias name, so it takes the
	-- identifier color without entering the type context. It only counts
	-- while the type keyword is the latest significant lexeme.
	local aliasNameNext = false
	-- Whether the latest > closed a type's angle bracket list, like the one
	-- ending keyof<Point>, rather than comparing. A closed list ends an
	-- operand instead of demanding one, so a statement can start after it.
	-- It only counts while that > is the latest significant lexeme.
	local typeArgsClosed = false

	-- Set while the scanner walks the name path of a function declaration,
	-- which Luau's grammar defines as a name, any number of dotted names, and
	-- at most one colon and method name. It starts at the function keyword,
	-- survives names, dots, and that colon, and any other token ends it. A
	-- colon inside the path is always a method colon, never an annotation.
	local inFunctionName = false
	-- Set along with inFunctionName when the declaration is a local or const
	-- function, whose grammar takes a single name rather than a path.
	local localFunctionName = false

	-- Set from a local, const, or for keyword through the names that
	-- statement declares, so builtin names it shadows, as in local print = 1,
	-- color as the plain identifiers they are there. A comma or an annotation
	-- keeps it alive, while an equals sign, the in keyword, or anything else
	-- outside the annotation ends it.
	local inDeclaredNames = false

	-- Function parameter tracking. paramsNext holds from the function keyword
	-- through the declaration's name path and generic parameter list, so the
	-- paren that follows opens the parameter list. paramDepth is the bracket
	-- depth inside that list, where a name right after the paren or a comma
	-- declares a parameter.
	local paramsNext = false
	local paramDepth: number? = nil

	-- Generic parameter tracking inside types, for alias heads like
	-- type Map<K, V = T> and generic function types like <T>(T) -> T.
	-- genericParamAngle is the angle level of the open parameter list, and
	-- genericParamNext arms right after its opening angle or a comma at its
	-- level, where the next word declares a parameter rather than naming a
	-- type. Both only ever hold inside a type context.
	local genericParamAngle: number? = nil
	local genericParamNext = false

	-- If-expression tracking. ifExprCount counts the if-expressions still
	-- waiting for their else, where an if is an expression when it sits in
	-- an operand position. branchTakesValue records whether the latest then
	-- or else belongs to one, since the word after it is then a value rather
	-- than the start of a statement. Statement keywords reset the count, so
	-- an unfinished if-expression cannot leak into the code after it.
	local ifExprCount = 0
	local branchTakesValue = false

	const function flushQueued()
		if queuedKind ~= nil then
			-- The snapshot rides along only when the position after this
			-- token is a safe place to resume a scan from.
			if snapRestartable then
				yield(queuedKind, queuedText, snapBrackets, snapWatermark)
			else
				yield(queuedKind, queuedText)
			end
			queuedKind, queuedText = nil, ""
		end
	end

	const function emit(kind: string, text: string)
		flushQueued()
		-- The lexeme records before the prefix joins it, so the previous
		-- token texts stay whitespace free even at the start of the source.
		-- Comments are invisible to the grammar, so they never enter the
		-- history and every rule reading it sees through them.
		if kind ~= "comment" then
			previous3, previous2, previous1 = previous2, previous1, text
		end
		if pendingPrefix ~= "" then
			text = pendingPrefix .. text
			pendingPrefix = ""
		end
		queuedKind, queuedText = kind, text
	end

	const function emitSuffix(text: string)
		if queuedKind ~= nil then
			queuedText ..= text
		else
			pendingPrefix ..= text
		end
	end

	const function enterTypeMode()
		typeMode = true
		typeEntryDepth = depth
		typeAngle = 0
		typeExpectsWord = true
		typeofDepth = nil
		genericParamAngle = nil
		genericParamNext = false
	end

	const function exitTypeMode()
		typeMode = false
		typeAngle = 0
		typeExpectsWord = false
		typeofDepth = nil
		aliasAwaitEquals = false
		genericParamAngle = nil
		genericParamNext = false
	end

	const function skipSpace(position: number): number
		while position <= size and IS_SPACE[string.byte(source, position)] do
			position += 1
		end
		if position > maxRead then
			maxRead = position
		end
		return position
	end

	--[[
		Records that a search read every remaining byte without finding what
		it looked for. Coming up empty depended on the source ending where it
		does, since text appended later could hold the missing closer, so the
		end counts as read too, one past the last byte, the same way skipSpace
		records stopping at the end. Recording only the last byte would let a
		restart snapshot vouch for the empty search after an append.
	]]
	const function readThroughEnd()
		if size + 1 > maxRead then
			maxRead = size + 1
		end
	end

	--[[
		Reads a dotted identifier chain starting at the given position and
		returns the position after it, or nil when no identifier starts
		there. Used only for lookahead, so it never consumes input.
	]]
	const function skipIdenChain(position: number): number?
		const byte = string.byte(source, position)
		if byte == nil or not IS_IDEN_START[byte] then
			return nil
		end
		while true do
			position += 1
			while position <= size and IS_IDEN_CHAR[string.byte(source, position)] do
				position += 1
			end
			if position > maxRead then
				maxRead = position
			end
			const afterSpace = skipSpace(position)
			if string.byte(source, afterSpace) ~= BYTE_DOT then
				return position
			end
			const nextIden = skipSpace(afterSpace + 1)
			if nextIden > size or not IS_IDEN_START[string.byte(source, nextIden)] then
				return position
			end
			position = nextIden - 1
		end
	end

	--[[
		Reads the level of a long bracket opener at the given position,
		returning the count of equals signs or nil when it is not one.
	]]
	const function matchLongOpen(position: number): number?
		if string.byte(source, position) ~= BYTE_OPEN_BRACKET then
			return nil
		end
		local level = 0
		local cursor = position + 1
		while string.byte(source, cursor) == BYTE_EQUALS do
			level += 1
			cursor += 1
		end
		-- The equals run can reach well past the byte the scanner ends up
		-- consuming, so a failed match still counts as lookahead.
		if cursor > maxRead then
			maxRead = cursor
		end
		if string.byte(source, cursor) == BYTE_OPEN_BRACKET then
			return level
		end
		return nil
	end

	--[[
		Steps over whitespace and comments starting at the given position and
		returns the position of the next significant byte, or nil when an
		unfinished comment hides the rest of the source. Used only for
		lookahead, so it never consumes input.
	]]
	const function skipInsignificant(position: number): number?
		position = skipSpace(position)
		while string.byte(source, position) == BYTE_DASH do
			-- Deciding whether the dash opens a comment reads the byte after
			-- it, so that peek folds into maxRead even when the dash turns
			-- out to be a lone operator and the walk stops here. Skipping the
			-- fold would let a restart snapshot vouch for a decision that
			-- depended on a byte the edit may have changed.
			if position + 1 > maxRead then
				maxRead = position + 1
			end
			if string.byte(source, position + 1) ~= BYTE_DASH then
				break
			end
			const level = matchLongOpen(position + 2)
			if level ~= nil then
				const closer = "]" .. string.rep("=", level) .. "]"
				const _, finish = string.find(source, closer, position + 2 + level + 2, true)
				if finish == nil then
					readThroughEnd()
					return nil
				end
				if finish > maxRead then
					maxRead = finish
				end
				position = skipSpace(finish + 1)
			else
				const newlineAt = string.find(source, "\n", position + 2, true)
				if newlineAt == nil then
					readThroughEnd()
					return nil
				end
				if newlineAt > maxRead then
					maxRead = newlineAt
				end
				position = skipSpace(newlineAt + 1)
			end
		end
		return position
	end

	--[[
		Ends the type context when a line break lands at its entry depth,
		unless the last significant token promised a continuation or the next
		significant byte is a union bar, an intersection ampersand, or a
		return arrow. No statement can start with those bytes, so a line
		leading with one can only be continuing the type expression. Comments
		stay transparent to the type context, so the lookahead walks past
		whitespace and whole comments, and every byte it reads folds into
		maxRead so restart snapshots stay honest about the peek.
	]]
	const function checkTypeNewline()
		if typeMode and depth <= typeEntryDepth and typeAngle == 0 and not typeContinues and not aliasAwaitEquals then
			const nextSignificant = skipInsignificant(index)
			if nextSignificant ~= nil then
				const nextByte = string.byte(source, nextSignificant)
				if nextByte == BYTE_PIPE or nextByte == BYTE_AMPERSAND then
					return
				end
				-- A dash here is never a comment opener, since the walk above
				-- stops only on significant bytes and already folded the byte
				-- after the dash into maxRead while ruling a comment out.
				if nextByte == BYTE_DASH and string.byte(source, nextSignificant + 1) == BYTE_GREATER_THAN then
					return
				end
			end
			exitTypeMode()
		end
	end

	--[[
		Decides whether a colon at the scanner's position starts a type
		annotation rather than a method access. A method name is followed
		immediately by call arguments, while an annotation's type is not.
		Comments may sit on either side of the name, so the lookahead steps
		over them the way the scanner itself will.
	]]
	const function isAnnotationColon(): boolean
		const position = skipInsignificant(index)
		if position == nil then
			return false
		end
		const byte = string.byte(source, position)
		if byte == nil then
			return false
		end
		if byte == BYTE_OPEN_PAREN or byte == BYTE_OPEN_BRACE then
			return true
		end
		const afterChain = skipIdenChain(position)
		if afterChain == nil then
			return false
		end
		-- A typeof query is a type of its own whose operand sits in parens,
		-- so its paren reads as part of the annotation rather than as call
		-- arguments marking a method access.
		if string.sub(source, position, afterChain - 1) == "typeof" then
			return true
		end
		const afterName = skipInsignificant(afterChain)
		if afterName == nil then
			-- A name followed by an unfinished comment shows no call
			-- arguments, so it reads as an annotation.
			return true
		end
		-- An open bracket after the name is a long bracket string argument,
		-- since no type syntax puts one directly after an identifier chain.
		const nextByte = string.byte(source, afterName)
		return nextByte ~= BYTE_OPEN_PAREN
			and nextByte ~= BYTE_OPEN_BRACE
			and nextByte ~= BYTE_QUOTE
			and nextByte ~= BYTE_APOSTROPHE
			and nextByte ~= BYTE_BACKTICK
			and nextByte ~= BYTE_OPEN_BRACKET
	end

	--[[
		Decides whether the source after a type keyword looks like an alias
		declaration, meaning a name, optional generic parameter list, and an
		equals sign. This keeps calls to a variable named type lexing as
		plain code. Comments may sit between the pieces, so the lookahead
		steps over them the way the scanner itself will.
	]]
	const function isAliasHead(): boolean
		local position = skipInsignificant(index)
		if position == nil then
			return false
		end
		const byte = string.byte(source, position)
		if byte == nil or not IS_IDEN_START[byte] then
			return false
		end
		while position <= size and IS_IDEN_CHAR[string.byte(source, position)] do
			position += 1
		end
		if position > maxRead then
			maxRead = position
		end
		const afterName = skipInsignificant(position)
		if afterName == nil then
			return false
		end
		position = afterName
		if string.byte(source, position) == BYTE_LESS_THAN then
			local angle = 0
			while position <= size do
				const angleByte = string.byte(source, position)
				if angleByte == BYTE_LESS_THAN then
					angle += 1
				elseif angleByte == BYTE_GREATER_THAN then
					angle -= 1
					if angle == 0 then
						position += 1
						break
					end
				end
				position += 1
			end
			const afterGenerics = skipInsignificant(position)
			if afterGenerics == nil then
				return false
			end
			position = afterGenerics
		end
		if position + 1 > maxRead then
			maxRead = position + 1
		end
		return string.byte(source, position) == BYTE_EQUALS and string.byte(source, position + 1) ~= BYTE_EQUALS
	end

	--[[
		Decides whether the significant byte at the given position opens call
		arguments. Luau takes a parenthesized list, a table constructor, or a
		single quoted or long bracket string as arguments, while interpolated
		strings are rejected there, so a backtick does not count. The byte at
		the position must already be folded into maxRead, which every caller
		gets from skipInsignificant.
	]]
	const function opensCallArgs(position: number): boolean
		const byte = string.byte(source, position)
		if byte == BYTE_OPEN_PAREN or byte == BYTE_OPEN_BRACE or byte == BYTE_QUOTE or byte == BYTE_APOSTROPHE then
			return true
		end
		return byte == BYTE_OPEN_BRACKET and matchLongOpen(position) ~= nil
	end

	--[[
		Decides whether the latest significant lexeme demands an operand or a
		binding name next. A > that closed a type's angle bracket list is the
		one operator in the set that can end an expression instead.
	]]
	const function expectsOperand(): boolean
		return EXPECTS_OPERAND[previous1] ~= nil and not (typeArgsClosed and previous1 == ">")
	end

	--[[
		Decides whether a contextual keyword, one of type, const, continue,
		and export, reads as the keyword where the scanner stands. Luau's own
		lexer emits these words as plain names, and its parser only promotes
		one to a keyword at the start of a statement whose primary expression
		is the bare name alone and is not the target of an assignment.
		Everywhere else the word is an ordinary name, which for type refers
		to the global function. The scanner mirrors that rule with one
		significant token of context on each side.
	]]
	const function readsAsContextualKeyword(): boolean
		-- After an operator or keyword that demands an operand, the word sits
		-- inside an expression or names a binding, so it cannot start a
		-- statement. The same holds for a word right after an interpolated
		-- string piece that opened a hole, which is the only string lexeme
		-- starting with a backtick or closing brace and ending with an open
		-- brace.
		if expectsOperand() then
			return false
		end
		if branchTakesValue and (previous1 == "then" or previous1 == "else") then
			return false
		end
		const lastByte = string.byte(previous1, #previous1)
		if lastByte == BYTE_OPEN_BRACE then
			const firstByte = string.byte(previous1, 1)
			if firstByte == BYTE_BACKTICK or firstByte == BYTE_CLOSE_BRACE then
				return false
			end
		end

		-- At the start of a statement, the word stays a keyword unless what
		-- follows extends the bare name into a longer primary expression,
		-- through an index, a method access, or call arguments, or makes it
		-- the target of an assignment. A missing next token extends nothing.
		const position = skipInsignificant(index)
		if position == nil then
			return true
		end
		const byte = string.byte(source, position)
		if byte == nil then
			return true
		end
		if opensCallArgs(position) or byte == BYTE_OPEN_BRACKET or byte == BYTE_COMMA then
			return false
		end
		-- The checks below tell operators apart by up to two bytes past the
		-- first, so those bytes count as lookahead.
		if position + 2 > maxRead then
			maxRead = position + 2
		end
		const secondByte = string.byte(source, position + 1)
		if byte == BYTE_DOT then
			-- An index extends the name and so does a concatenating
			-- assignment, while a plain concat or vararg does not.
			if secondByte ~= BYTE_DOT then
				return false
			end
			return string.byte(source, position + 2) ~= BYTE_EQUALS
		elseif byte == BYTE_COLON then
			-- A method access extends the name, while a cast does not.
			return secondByte == BYTE_COLON
		elseif byte == BYTE_EQUALS then
			-- An assignment extends the name, while an equality test does not.
			return secondByte == BYTE_EQUALS
		elseif byte == BYTE_SLASH then
			-- Both the divide and floor divide assignments extend the name.
			if secondByte == BYTE_SLASH then
				return string.byte(source, position + 2) ~= BYTE_EQUALS
			end
			return secondByte ~= BYTE_EQUALS
		elseif
			byte == BYTE_PLUS
			or byte == BYTE_DASH
			or byte == BYTE_STAR
			or byte == BYTE_PERCENT
			or byte == BYTE_CARET
		then
			-- Compound assignments extend the name, while the bare
			-- arithmetic operators and the return arrow do not.
			return secondByte ~= BYTE_EQUALS
		end
		return true
	end

	--[[
		Decides whether the type word just scanned labels an entry rather than
		naming a type. A word directly followed by a single colon is a table
		type field name or a function type parameter name, like key in
		{ key: K } or a in (a: number) -> (), and a word directly followed by
		a vararg is a generic type pack, like T in (T...) -> ().
	]]
	const function labelsTypeEntry(): boolean
		const position = skipInsignificant(index)
		if position == nil then
			return false
		end
		if position + 2 > maxRead then
			maxRead = position + 2
		end
		const byte = string.byte(source, position)
		const secondByte = string.byte(source, position + 1)
		if byte == BYTE_COLON then
			return secondByte ~= BYTE_COLON
		end
		return byte == BYTE_DOT and secondByte == BYTE_DOT and string.byte(source, position + 2) == BYTE_DOT
	end

	--[[
		Decides whether a table type field follows the word just scanned,
		meaning a name or an indexer bracket comes next. Luau reads read and
		write as property modifiers only there, as in { read x: number }.
	]]
	const function startsTableField(): boolean
		const position = skipInsignificant(index)
		if position == nil then
			return false
		end
		const byte = string.byte(source, position)
		return byte ~= nil and (IS_IDEN_START[byte] or byte == BYTE_OPEN_BRACKET)
	end

	--[[
		Decides whether the word just scanned is a record key in a table
		constructor, like type in { type = 1 }. The caller checks that the
		word opens a field, right after a brace or a field separator inside
		brackets, and this checks that an equals sign rather than an equality
		test follows it. A key names a field, so it never refers to a global.
	]]
	const function isRecordKey(): boolean
		const position = skipInsignificant(index)
		if position == nil then
			return false
		end
		if position + 1 > maxRead then
			maxRead = position + 1
		end
		return string.byte(source, position) == BYTE_EQUALS and string.byte(source, position + 1) ~= BYTE_EQUALS
	end

	--[[
		Decides whether the word just scanned names a function, either as a
		call target, meaning call arguments follow it, or as the name a
		function declaration introduces. A declaration name is the last word
		of the declaration's name path, so a word a dot or colon continues
		is not it. Checking the path rather than the parameter list keeps
		generic declarations like function Foo:bar<T>() colored, and also
		covers a declaration still being typed.
	]]
	const function namesFunction(): boolean
		const position = skipInsignificant(index)
		if position == nil then
			return inFunctionName
		end
		if opensCallArgs(position) then
			return true
		end
		if not inFunctionName then
			return false
		end
		const byte = string.byte(source, position)
		return byte ~= BYTE_DOT and byte ~= BYTE_COLON
	end

	--[[
		Scans an identifier and classifies it. Type contexts win over the
		word tables so annotations color consistently. Outside them, member
		names skip the global builtin table, the library heuristic recognizes
		things like math.floor, names that are called or declared as
		functions get their own kinds, and any other field name after a dot
		is a property.
	]]
	const function scanIden()
		typeofArmed = false
		const takesAliasName = aliasNameNext and previous1 == "type"
		aliasNameNext = false
		const start = index
		index += 1
		while index <= size and IS_IDEN_CHAR[string.byte(source, index)] do
			index += 1
		end
		const text = string.sub(source, start, index - 1)
		typeContinues = false

		-- The name an alias declares is a binding, like a local's name, so it
		-- takes the identifier color the way Studio shows it. The type context
		-- still starts here so generic parameters and the definition after
		-- the equals sign color as types.
		if aliasNamePending then
			aliasNamePending = false
			emit("iden", text)
			enterTypeMode()
			aliasAwaitEquals = true
			typeContinues = true
			return
		end

		const keywordKind = keywords[text]
		const builtinKind = builtins[text]

		-- The name after an incomplete alias head is still the alias name, so
		-- a word like the second type in type type takes the identifier color.
		-- Reserved words cannot be names, so one there keeps classifying as a
		-- keyword, which keeps a type typed above an existing local intact.
		if takesAliasName and (keywordKind == nil or CONTEXTUAL_KEYWORDS[text] ~= nil) then
			emit("iden", text)
			return
		end
		-- self is only special as a value, so where a type expression
		-- expects a word it is an ordinary name, like the label in
		-- (self: T) -> ().
		const selfInType = text == "self" and typeMode and typeofDepth == nil and typeExpectsWord
		if keywordKind ~= nil and CONTEXTUAL_KEYWORDS[text] == nil and not selfInType then
			if typeMode then
				-- nil, true, and false are singleton types, so they stay
				-- legal inside a type expression while any other keyword
				-- ends the context.
				if text ~= "nil" and text ~= "true" and text ~= "false" then
					exitTypeMode()
				else
					typeExpectsWord = false
				end
			end
			inFunctionName = text == "function"
			localFunctionName = inFunctionName and (previous1 == "local" or previous1 == "const")
			paramsNext = inFunctionName
			-- const is contextual, so its own branch below arms the names it
			-- declares.
			inDeclaredNames = text == "local" or text == "for"
			-- The while and for loops open their blocks at do, and an if
			-- opens one only as a statement, since an if-expression has no
			-- end to close it.
			local opensBlock = inFunctionName or text == "do" or text == "repeat"
			if text == "if" then
				if expectsOperand() or (branchTakesValue and (previous1 == "then" or previous1 == "else")) then
					ifExprCount += 1
				else
					opensBlock = true
				end
			elseif text == "then" or text == "else" then
				branchTakesValue = ifExprCount > 0
				if text == "else" and ifExprCount > 0 then
					ifExprCount -= 1
				end
			elseif STATEMENT_KEYWORDS[text] ~= nil then
				ifExprCount = 0
			end
			-- Blocks only need markers inside a table constructor, where a
			-- comma could otherwise read as a field separator. Every block
			-- nested in a marked one pushes too, so each end or until pops
			-- exactly its own block's marker. A block opened under a paren or
			-- square bracket is left unmarked, and its end, which then sees
			-- that bracket innermost, pops nothing.
			if opensBlock then
				if depth > 0 then
					const innermost = string.byte(brackets, #brackets)
					if innermost == BYTE_OPEN_BRACE or innermost == BYTE_BLOCK_MARKER then
						brackets ..= BLOCK_MARKER
						blockMarkers += 1
					end
				end
			elseif
				blockMarkers > 0
				and (text == "end" or text == "until")
				and string.byte(brackets, #brackets) == BYTE_BLOCK_MARKER
			then
				brackets = string.sub(brackets, 1, -2)
				blockMarkers -= 1
			end
			emit(keywordKind, text)
			return
		end

		-- Inside a live type expression, typeof opens a type query and the
		-- other contextual keywords are ordinary type words, like a table
		-- type field name. Elsewhere typeof is always the global function,
		-- and the other contextual keywords are keywords only where the
		-- statement rule says so. Otherwise they fall through to classify
		-- like any other name.
		if keywordKind ~= nil then
			if typeMode and typeofDepth == nil and text == "typeof" then
				emit("keyword", text)
				typeofArmed = true
				typeExpectsWord = false
				return
			end
			if not (typeMode and typeofDepth == nil and typeExpectsWord) then
				if typeMode and typeofDepth == nil then
					exitTypeMode()
				end
				if text ~= "typeof" and readsAsContextualKeyword() then
					if text == "type" then
						if isAliasHead() then
							aliasNamePending = true
						else
							aliasNameNext = true
						end
					end
					-- A const declaration names its bindings next, like local,
					-- and starts a fresh statement the way the reserved
					-- statement keywords do.
					inDeclaredNames = text == "const"
					if STATEMENT_KEYWORDS[text] ~= nil then
						inFunctionName = false
						paramsNext = false
						ifExprCount = 0
					end
					emit("keyword", text)
					return
				end
			end
		end

		if typeMode and typeofDepth == nil then
			if typeExpectsWord then
				typeExpectsWord = false
				-- Generic parameter declarations, field and parameter labels,
				-- and generic packs are names the type introduces rather than
				-- types it refers to, so they take the identifier color.
				if genericParamNext then
					genericParamNext = false
					emit("iden", text)
				elseif
					(text == "read" or text == "write")
					and (previous1 == "{" or previous1 == "," or previous1 == ";")
					and startsTableField()
				then
					-- A property modifier leaves the field it modifies still to
					-- come, so the next word stays expected.
					typeExpectsWord = true
					emit("iden", text)
				elseif labelsTypeEntry() then
					emit("iden", text)
				else
					emit("type", text)
				end
				return
			end
			-- The type expression cannot take another bare identifier, so
			-- this one starts a new value expression and classifies below.
			exitTypeMode()
		end

		-- A member name is a field of whatever sits before the accessor, so
		-- it never refers to a global, even when it shares a global's name.
		const isMember = previous1 == "." or previous1 == ":"

		-- A name a local or for statement declares, or a function parameter,
		-- is a plain identifier even when it shadows a builtin. Later
		-- references keep the builtin color, since telling a shadowed
		-- reference apart would take scope tracking that Studio does not do
		-- either.
		if inDeclaredNames and not typeMode then
			if previous1 == "local" or previous1 == "const" or previous1 == "for" or previous1 == "," then
				emit("iden", text)
				return
			end
			inDeclaredNames = false
		end
		if paramDepth == depth and not typeMode and (previous1 == "(" or previous1 == ",") then
			emit("iden", text)
			return
		end

		-- A local or const function declares exactly one name, which takes
		-- the function name color whatever follows it, even a dot, since Luau
		-- reads no path there. Anything a dot or colon chains onto that name,
		-- like floor in local function math.floor(), is not a name the
		-- declaration can introduce, so it stays a plain identifier.
		if inFunctionName and localFunctionName then
			emit(if previous1 == "function" then "functionName" else "iden", text)
			return
		end

		-- The name a function declaration introduces takes the function name
		-- color even when it shadows a global builtin, as in
		-- local function print(). A library member keeps its builtin color
		-- there, as in function math.floor(), so a dotted segment classifies
		-- like any other member below.
		if inFunctionName and previous1 ~= "." and namesFunction() then
			emit(if previous1 == ":" then "method" else "functionName", text)
			return
		end

		if builtinKind ~= nil and not isMember then
			-- A record key names a field, so a builtin name in that spot is
			-- a plain identifier. A comma or semicolon only separates fields
			-- when the innermost entry of the bracket path is a brace, which
			-- keeps multiple assignments like a, print = 1, 2 reading as
			-- references inside a function passed as an argument or stored
			-- in a table, whose body's block marker sits above the brace.
			if
				(previous1 == "{" or previous1 == "," or previous1 == ";")
				and string.byte(brackets, #brackets) == BYTE_OPEN_BRACE
				and isRecordKey()
			then
				emit("iden", text)
				return
			end
			emit("builtin", text)
			return
		end

		-- A library member sits directly after a member access dot whose left
		-- side is a known library that is not itself a member access, which
		-- keeps foo.math.floor plain. The previous lexemes are exact interned
		-- strings, so equality against the dot operator is all this costs.
		if previous1 == "." and previous3 ~= "." then
			const libraryMembers = libraries[previous2]
			if libraryMembers ~= nil and libraryMembers[text] ~= nil then
				emit("builtin", text)
				return
			end
		end

		if namesFunction() then
			emit(if previous1 == ":" then "method" else "functionName", text)
			return
		end

		-- Studio colors every other field read after a dot as a property,
		-- whatever sits on its left, so Enum.KeyCode.Clear, workspace.Gravity,
		-- and t.field all qualify without knowing what the left side is.
		emit(if previous1 == "." then "property" else "iden", text)
	end

	--[[
		Scans a numeric literal by skipping a number-like pattern exactly the
		way Luau's own lexer does. It greedily takes digits, dots, and
		underscores, then an exponent marker with an optional sign, then any
		trailing alphanumeric run. That trailing run is what keeps hex and
		binary notations whole and keeps malformed literals like 1.2.3 or 3px
		lexing as a single number token, matching how Luau reports them.
	]]
	const function scanNumber()
		typeofArmed = false
		typeContinues = false
		typeExpectsWord = false
		const start = index

		repeat
			index += 1
			const byte = string.byte(source, index)
		until byte == nil or not (IS_DIGIT[byte] or byte == BYTE_DOT or byte == BYTE_UNDERSCORE)

		const exponentByte = string.byte(source, index)
		if exponentByte == BYTE_LOWER_E or exponentByte == BYTE_UPPER_E then
			index += 1
			const signByte = string.byte(source, index)
			if signByte == BYTE_PLUS or signByte == BYTE_DASH then
				index += 1
			end
		end

		while index <= size and IS_NUMBER_TAIL[string.byte(source, index)] do
			index += 1
		end

		emit("number", string.sub(source, start, index - 1))
	end

	--[[
		Advances past a backslash escape inside a string, mirroring Luau's
		readBackslashInString, and returns whether it consumed a line feed so
		string scanners can track line breaks without rescanning their text.
		An escaped carriage return also takes the line feed after it, and a z
		escape swallows all following whitespace including line breaks so the
		string continues on the next line.
	]]
	const function skipEscape(): boolean
		const escapeByte = string.byte(source, index + 1)
		if escapeByte == nil then
			index += 1
			return false
		elseif escapeByte == BYTE_RETURN then
			index += 2
			if string.byte(source, index) == BYTE_NEWLINE then
				index += 1
				return true
			end
			return false
		elseif escapeByte == BYTE_LOWER_Z then
			index += 2
			local sawNewline = false
			while index <= size do
				const spaceByte = string.byte(source, index)
				if not IS_SPACE[spaceByte] then
					break
				end
				if spaceByte == BYTE_NEWLINE then
					sawNewline = true
				end
				index += 1
			end
			return sawNewline
		else
			index += 2
			return escapeByte == BYTE_NEWLINE
		end
	end

	--[[
		Scans a quoted string with real escape handling, so escaped quotes
		stay inside the string and an escaped backslash before the closing
		quote still closes it. An unfinished string runs through the end of
		its line.
	]]
	const function scanQuoted(quoteByte: number)
		typeofArmed = false
		typeContinues = false
		typeExpectsWord = false
		const start = index
		local sawNewline = false
		index += 1
		while index <= size do
			const byte = string.byte(source, index)
			if byte == BYTE_BACKSLASH then
				if skipEscape() then
					sawNewline = true
				end
			elseif byte == quoteByte or byte == BYTE_NEWLINE or byte == BYTE_RETURN then
				if byte == BYTE_NEWLINE then
					sawNewline = true
				end
				index += 1
				break
			else
				index += 1
			end
		end
		emit("string", string.sub(source, start, index - 1))
		if sawNewline then
			checkTypeNewline()
		end
	end

	--[[
		Scans from a long bracket opener through its matching closer, or to
		the end of the source when unfinished, emitting the given kind.
	]]
	const function scanLongBracket(kind: string, start: number, level: number, bodyStart: number)
		-- Comments stay transparent to the type context so an annotation can
		-- carry past one and typeof stays armed for its paren, while a long
		-- string ends any continuation the same way a quoted string does.
		if kind == "string" then
			typeofArmed = false
			typeContinues = false
			typeExpectsWord = false
		end
		const closer = "]" .. string.rep("=", level) .. "]"
		const _, finish = string.find(source, closer, bodyStart, true)
		if finish ~= nil then
			index = finish + 1
		else
			-- The failed search read every remaining byte looking for the
			-- closer, so the whole source counts as lookahead.
			index = size + 1
			readThroughEnd()
		end
		const text = string.sub(source, start, index - 1)
		emit(kind, text)
		if string.find(text, "\n", 1, true) ~= nil then
			checkTypeNewline()
		end
	end

	--[[
		Scans a comment, either a long bracket form or a line comment that
		runs through its newline.
	]]
	const function scanComment()
		const start = index
		const level = matchLongOpen(index + 2)
		if level ~= nil then
			scanLongBracket("comment", start, level, index + 2 + level + 2)
			return
		end
		const newlineAt = string.find(source, "\n", index + 2, true)
		if newlineAt ~= nil then
			index = newlineAt + 1
		else
			index = size + 1
		end
		emit("comment", string.sub(source, start, index - 1))
		-- The terminator search already answers whether the comment carried
		-- its newline, so no rescan of the text is needed.
		if newlineAt ~= nil then
			checkTypeNewline()
		end
	end

	--[[
		Emits one interpolated string piece running from start to the current
		index, ending the type context when the piece carried a line break the
		way every other string and comment scanner does. A piece can hold a
		line break as the bare one that terminated an unfinished string or
		through an escape like a backslash z, and the scanners that consume
		those bytes report the flag rather than rescanning the text.
	]]
	const function emitInterpPiece(start: number, sawNewline: boolean)
		emit("string", string.sub(source, start, index - 1))
		if sawNewline then
			checkTypeNewline()
		end
	end

	--[[
		Scans one string piece of an interpolated string, starting at the
		opening backtick or at the brace that just closed a hole. Returns
		"hole" when the piece ends by opening a hole, and nil when the
		string ends, hits a bare newline, or hits the end of the source.
	]]
	const function scanInterpPiece(): string?
		typeofArmed = false
		typeContinues = false
		const start = index
		local sawNewline = false
		index += 1
		while index <= size do
			const byte = string.byte(source, index)
			if byte == BYTE_BACKSLASH then
				-- A unicode escape's brace belongs to the string text, so it
				-- must not open an interpolation hole.
				if
					string.byte(source, index + 1) == BYTE_LOWER_U
					and string.byte(source, index + 2) == BYTE_OPEN_BRACE
				then
					index += 3
				elseif skipEscape() then
					sawNewline = true
				end
			elseif byte == BYTE_BACKTICK or byte == BYTE_NEWLINE or byte == BYTE_RETURN then
				if byte == BYTE_NEWLINE then
					sawNewline = true
				end
				index += 1
				emitInterpPiece(start, sawNewline)
				return nil
			elseif byte == BYTE_OPEN_BRACE then
				index += 1
				emitInterpPiece(start, sawNewline)
				return "hole"
			else
				index += 1
			end
		end
		emitInterpPiece(start, sawNewline)
		return nil
	end

	--[[
		Applies an operator's side effects: bracket depth, interpolation
		hole tracking, and the type context's entries and exits. Each branch
		also records whether the operator lets a type context survive a line
		break, like a trailing union bar before a wrapped union member, since
		the chain is already comparing against every lexeme that does.
	]]
	const function handleOperator(operator: string)
		const functionNameColon = inFunctionName and operator == ":"
		if operator ~= "." and not functionNameColon then
			inFunctionName = false
		end
		if inDeclaredNames and (operator == "=" or (not typeMode and operator ~= "," and operator ~= ":")) then
			inDeclaredNames = false
		end
		-- The name path and a generic list sit between the function keyword
		-- and its parameter list, so their punctuation keeps the paren armed.
		const opensParams = paramsNext and operator == "("
		if
			operator ~= "."
			and operator ~= ":"
			and operator ~= "<"
			and operator ~= ">"
			and operator ~= ","
			and operator ~= "..."
		then
			paramsNext = false
		end
		genericParamNext = false
		local continues = false
		if operator == "(" or operator == "{" or operator == "[" then
			depth += 1
			brackets ..= operator
			if operator == "(" and typeofArmed then
				typeofDepth = depth
			end
			if opensParams then
				paramDepth = depth
			end
			continues = true
		elseif operator == ")" or operator == "}" or operator == "]" then
			if typeMode and depth <= typeEntryDepth then
				exitTypeMode()
			end
			if depth > 0 then
				depth -= 1
				if blockMarkers == 0 then
					brackets = string.sub(brackets, 1, depth)
				else
					-- Markers still above the innermost bracket belong to
					-- blocks left unfinished inside it, like a function body
					-- still being typed, so they close along with the bracket
					-- instead of outliving it and misreading the fields of a
					-- later table.
					local cut = #brackets
					while string.byte(brackets, cut) == BYTE_BLOCK_MARKER do
						cut -= 1
						blockMarkers -= 1
					end
					brackets = string.sub(brackets, 1, cut - 1)
				end
			end
			if typeofDepth ~= nil and depth < typeofDepth then
				typeofDepth = nil
			end
			if paramDepth ~= nil and depth < paramDepth then
				paramDepth = nil
			end
		elseif operator == "::" then
			enterTypeMode()
			continues = true
		elseif operator == "->" then
			if not typeMode then
				enterTypeMode()
			end
			continues = true
		elseif operator == ":" then
			if not typeMode and not functionNameColon and isAnnotationColon() then
				enterTypeMode()
			end
			continues = true
		elseif operator == "=" then
			if typeMode and depth <= typeEntryDepth and typeAngle == 0 then
				if aliasAwaitEquals then
					aliasAwaitEquals = false
				else
					exitTypeMode()
				end
			end
			continues = true
		elseif operator == "," or operator == ";" then
			if typeMode and depth <= typeEntryDepth and typeAngle == 0 then
				exitTypeMode()
			elseif typeMode and typeAngle == genericParamAngle and operator == "," then
				genericParamNext = true
			end
			continues = operator == ","
		elseif operator == "<" then
			if typeMode then
				-- An angle bracket where a type is expected opens a generic
				-- parameter list, like the one after an alias name or the one
				-- starting <T>(T) -> T, while one right after a type opens
				-- that type's arguments, like Array<number>.
				typeAngle += 1
				if typeExpectsWord then
					genericParamAngle = typeAngle
					genericParamNext = true
				end
			end
			continues = true
		elseif operator == ">" then
			typeArgsClosed = typeMode and typeAngle > 0
			if typeArgsClosed then
				if typeAngle == genericParamAngle then
					genericParamAngle = nil
				end
				typeAngle -= 1
			end
		elseif operator == "|" or operator == "&" or operator == "." then
			continues = true
		end
		typeofArmed = false
		typeContinues = continues
		-- Continuing operators are exactly the ones a type word can follow,
		-- except the semicolon, which separates table type fields, and the
		-- vararg, which opens a variadic type pack like ...string. Neither
		-- carries a context past a line break.
		typeExpectsWord = continues or operator == ";" or operator == "..."
	end

	--[[
		Scans an at sign, taking the attribute name with it when one follows
		so @native lexes as a single token the way Luau's lexer reads it. A
		bare at sign, including the one that opens an @[...] attribute list,
		stays a lone operator.
	]]
	const function scanAttribute()
		typeofArmed = false
		typeContinues = false
		const start = index
		index += 1
		const nameByte = string.byte(source, index)
		if nameByte ~= nil and IS_IDEN_START[nameByte] then
			repeat
				index += 1
			until index > size or not IS_IDEN_CHAR[string.byte(source, index)]
			emit("keyword", string.sub(source, start, index - 1))
		else
			emit("operator", "@")
		end
	end

	--[[
		Scans an operator by dispatching on its first byte, checking longer
		lexemes before their prefixes so ..= wins over .. and a lone dot.
		Every emitted lexeme is an interned literal and the chain is ordered
		roughly by how often each family appears in real code, which keeps
		this path free of substring allocations and table lookups. Bytes that
		are not part of any operator become single-character iden tokens so
		the stream still covers them. The at sign never arrives here because
		the dispatcher sends it to the attribute path first, and neither do
		two dashes, which go to the comment scanner.
	]]
	const function scanOperator()
		const byte = string.byte(source, index)
		const nextByte = string.byte(source, index + 1)
		local operator: string? = nil

		if byte == BYTE_OPEN_PAREN then
			operator = "("
		elseif byte == BYTE_CLOSE_PAREN then
			operator = ")"
		elseif byte == BYTE_EQUALS then
			operator = if nextByte == BYTE_EQUALS then "==" else "="
		elseif byte == BYTE_DOT then
			if nextByte == BYTE_DOT then
				const thirdByte = string.byte(source, index + 2)
				operator = if thirdByte == BYTE_EQUALS then "..=" elseif thirdByte == BYTE_DOT then "..." else ".."
			else
				operator = "."
			end
		elseif byte == BYTE_COMMA then
			operator = ","
		elseif byte == BYTE_COLON then
			operator = if nextByte == BYTE_COLON then "::" else ":"
		elseif byte == BYTE_OPEN_BRACE then
			operator = "{"
		elseif byte == BYTE_CLOSE_BRACE then
			operator = "}"
		elseif byte == BYTE_OPEN_BRACKET then
			operator = "["
		elseif byte == BYTE_CLOSE_BRACKET then
			operator = "]"
		elseif byte == BYTE_DASH then
			operator = if nextByte == BYTE_GREATER_THAN then "->" elseif nextByte == BYTE_EQUALS then "-=" else "-"
		elseif byte == BYTE_PLUS then
			operator = if nextByte == BYTE_EQUALS then "+=" else "+"
		elseif byte == BYTE_STAR then
			operator = if nextByte == BYTE_EQUALS then "*=" else "*"
		elseif byte == BYTE_SLASH then
			if nextByte == BYTE_SLASH then
				operator = if string.byte(source, index + 2) == BYTE_EQUALS then "//=" else "//"
			else
				operator = if nextByte == BYTE_EQUALS then "/=" else "/"
			end
		elseif byte == BYTE_LESS_THAN then
			operator = if nextByte == BYTE_EQUALS then "<=" else "<"
		elseif byte == BYTE_GREATER_THAN then
			operator = if nextByte == BYTE_EQUALS then ">=" else ">"
		elseif byte == BYTE_TILDE then
			operator = if nextByte == BYTE_EQUALS then "~=" else "~"
		elseif byte == BYTE_PERCENT then
			operator = if nextByte == BYTE_EQUALS then "%=" else "%"
		elseif byte == BYTE_CARET then
			operator = if nextByte == BYTE_EQUALS then "^=" else "^"
		elseif byte == BYTE_SEMICOLON then
			operator = ";"
		elseif byte == BYTE_HASH then
			operator = "#"
		elseif byte == BYTE_QUESTION then
			operator = "?"
		elseif byte == BYTE_PIPE then
			operator = "|"
		elseif byte == BYTE_AMPERSAND then
			operator = "&"
		end

		if operator ~= nil then
			-- The rebind casts because the new solver leaves the nil check's
			-- intersection unsimplified instead of narrowing it to a string.
			const operatorText = operator :: string
			index += #operatorText
			emit("operator", operatorText)
			handleOperator(operatorText)
		else
			typeofArmed = false
			typeContinues = false
			emit("iden", string.sub(source, index, index))
			index += 1
		end
	end

	while index <= size do
		const byte = string.byte(source, index)
		if IS_SPACE[byte] then
			const start = index
			local sawNewline = byte == BYTE_NEWLINE
			while true do
				index += 1
				if index > size then
					break
				end
				const spaceByte = string.byte(source, index)
				if not IS_SPACE[spaceByte] then
					break
				end
				if spaceByte == BYTE_NEWLINE then
					sawNewline = true
				end
			end
			emitSuffix(string.sub(source, start, index - 1))
			if sawNewline then
				checkTypeNewline()
			end
		else
			-- This byte starts a token, so the state here is what a resumed
			-- scan would need. The point is restartable when every carried
			-- flag is in its ground state, since brackets are seedable and the
			-- previous token texts come back from the navigator's cache. The
			-- watermark reserves slack for the fixed peeks the scan functions
			-- make past their consumed bytes.
			snapBrackets = brackets
			snapWatermark = math.max(maxRead, index + FIXED_PEEK_SLACK)
			snapRestartable = not typeMode
				and holeStack[1] == nil
				and not aliasNamePending
				and not (aliasNameNext and previous1 == "type")
				and not (typeArgsClosed and previous1 == ">")
				and not typeofArmed
				and not inFunctionName
				and not inDeclaredNames
				and not paramsNext
				and paramDepth == nil
				and ifExprCount == 0
				and not (branchTakesValue and (previous1 == "then" or previous1 == "else"))
			if IS_IDEN_START[byte] then
				scanIden()
			elseif IS_DIGIT[byte] or (byte == BYTE_DOT and IS_DIGIT[string.byte(source, index + 1) or 0]) then
				scanNumber()
			elseif byte == BYTE_DASH and string.byte(source, index + 1) == BYTE_DASH then
				scanComment()
			elseif byte == BYTE_QUOTE or byte == BYTE_APOSTROPHE then
				scanQuoted(byte)
			elseif byte == BYTE_BACKTICK then
				if scanInterpPiece() == "hole" then
					table.insert(holeStack, depth)
				end
			elseif byte == BYTE_CLOSE_BRACE and holeStack[#holeStack] == depth then
				table.remove(holeStack)
				if typeMode and typeEntryDepth >= depth then
					exitTypeMode()
				end
				if scanInterpPiece() == "hole" then
					table.insert(holeStack, depth)
				end
			elseif byte == BYTE_OPEN_BRACKET then
				const level = matchLongOpen(index)
				if level ~= nil then
					scanLongBracket("string", index, level, index + level + 2)
				else
					scanOperator()
				end
			elseif byte == BYTE_AT then
				scanAttribute()
			else
				scanOperator()
			end
		end
	end

	-- The lingering snapshot belongs to the final token's own start, not to
	-- the position after it, so the final flush must not carry it. A restart
	-- at the very end of the source would have nothing to rescan anyway.
	snapRestartable = false
	flushQueued()
	if pendingPrefix ~= "" then
		yield("iden", pendingPrefix)
	end
end

--[[
	Creates a token iterator whose returns also carry restart snapshots, and
	which accepts a seed for resuming a scan partway through a source. The
	navigator reads through this richer form so HotswapSource can reuse
	cached tokens, and tests wrap it to observe where a resumed scan begins.
]]
function Lexer.scanRestartable(
	source: string,
	startIndex: number?,
	seed: Navigator.ScanSeed?
): () -> (string?, string, string?, number?)
	const thread = coroutine.create(function()
		scanSource(source, coroutine.yield, startIndex, seed)
	end)

	return function(): (string?, string, string?, number?)
		if coroutine.status(thread) ~= "dead" then
			-- The type checks narrow resume's untyped results. The first two
			-- always pass since the scanner only yields string pairs, while
			-- the snapshot values are missing on most tokens.
			const success, kind, content, restartBrackets, watermark = coroutine.resume(thread)
			if not success then
				-- A failed resume carries the scan's error in the kind slot,
				-- and it propagates rather than reading as a clean end of
				-- the source.
				error(kind, 0)
			end
			if type(kind) == "string" and type(content) == "string" then
				return kind,
					content,
					if type(restartBrackets) == "string" then restartBrackets else nil,
					if type(watermark) == "number" then watermark else nil
			end
		end
		return nil, "", nil, nil
	end
end

--[[
	Creates a token iterator over the given source. Each call to the
	returned function produces the next (kind, content) pair. When a
	startIndex is given, scanning begins at that byte with fresh context,
	so tokens whose meaning depends on what came earlier (type positions,
	interpolation holes, library members) may classify differently than
	they would in a full scan.
]]
function Lexer.scan(source: string, startIndex: number?): () -> (string?, string)
	const iterate = Lexer.scanRestartable(source, startIndex, nil)

	return function(): (string?, string)
		-- The wrapper drops the restart snapshot values so they never leak
		-- into callers reading extra returns.
		const kind, content = iterate()
		return kind, content
	end
end

--[[
	Calls onToken with every token of the source in order. This walks the
	same scanner as Lexer.scan without the iterator's coroutine, which makes
	it the cheapest way to read a whole source when tokens can be handled as
	they arrive. The extra optional parameters carry the restart snapshots
	the scanner attaches to some tokens, which callers are free to ignore.
]]
function Lexer.scanEach(source: string, onToken: (string, string, string?, number?) -> ())
	scanSource(source, onToken, nil, nil)
end

--[[
	Builds a token navigator supporting non-sequential reads over a source,
	caching scanned tokens so earlier ones can be revisited. The result
	erases to any here because the navigator table carries more members than
	the public TokenNavigator contract and the old solver has no width
	subtyping to bridge them.
]]
function Lexer.navigator(): any
	return Navigator.new(Lexer.scanRestartable)
end

return Lexer
