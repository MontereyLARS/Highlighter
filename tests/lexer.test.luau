--!optimize 2
const ReplicatedStorage = game:GetService("ReplicatedStorage")
const Packages = ReplicatedStorage:WaitForChild("Packages")
const DevPackages = ReplicatedStorage:WaitForChild("DevPackages")

const JestGlobals = require(DevPackages:WaitForChild("JestGlobals"))

const describe = JestGlobals.describe
const it = JestGlobals.it
const expect = JestGlobals.expect

const Lexer = require(Packages:WaitForChild("Highlighter"):WaitForChild("lexer"))
const Navigator = require(Packages:WaitForChild("Highlighter"):WaitForChild("lexer"):WaitForChild("navigator"))
const Spies = require(script.Parent:WaitForChild("spies"))

--[[
	Finds the "@@" caret marker in a snippet, removes it, scans the remaining
	source, and returns the kind and whitespace-trimmed text of the token that
	covers the marked character.
]]
const function tokenAt(snippet: string): (string?, string?)
	const markerStart = string.find(snippet, "@@", 1, true)
	assert(markerStart, "snippet has no @@ marker")
	const source = string.sub(snippet, 1, markerStart - 1) .. string.sub(snippet, markerStart + 2)
	local index = 1
	for kind, content in Lexer.scan(source) do
		const finish = index + #content - 1
		if markerStart <= finish then
			return kind, string.match(content, "^%s*(.-)%s*$")
		end
		index = finish + 1
	end
	return nil, nil
end

--[[
	Grabs just the kind of the token that covers the "@@" marker.
]]
const function kindAt(snippet: string): string?
	const kind = tokenAt(snippet)
	return kind
end

--[[
	Rebuilds a source from its scanned token contents. Consumers position text
	by walking token lengths, so every character must be covered exactly once
	and in order.
]]
const function rebuild(source: string): string
	const parts = {}
	for _, content in Lexer.scan(source) do
		table.insert(parts, content)
	end
	return table.concat(parts)
end

describe("keywords, identifiers, and builtins", function()
	it("classifies keywords", function()
		expect(kindAt("@@local x = 1")).toBe("keyword")
		expect(kindAt("while true do @@continue end")).toBe("keyword")
		expect(kindAt("@@export type T = number")).toBe("keyword")
		expect(kindAt("function Foo:bar() return @@self end")).toBe("keyword")
	end)

	it("classifies identifiers", function()
		expect(kindAt("local @@x = 1")).toBe("iden")
	end)

	it("treats keyword prefixes as plain identifiers", function()
		expect(kindAt("@@localizer = 1")).toBe("iden")
		expect(kindAt("local @@truthy = 1")).toBe("iden")
		expect(kindAt("local @@ending = 1")).toBe("iden")
	end)

	it("classifies builtins", function()
		expect(kindAt("@@print(1)")).toBe("builtin")
		expect(kindAt("local ok = @@pcall(f)")).toBe("builtin")
		expect(kindAt("@@math.floor(1)")).toBe("builtin")
		expect(kindAt("math.@@floor(1)")).toBe("builtin")
	end)

	it("only counts library members indexed directly off their library", function()
		-- These are still calls, so they take the function name color rather
		-- than the builtin one.
		expect(kindAt("foo.@@floor(1)")).toBe("functionName")
		expect(kindAt("a.b.@@max(1)")).toBe("functionName")
		expect(kindAt("foo.math.@@floor(1)")).toBe("functionName")
		expect(kindAt("local n = foo.@@floor")).toBe("property")
	end)

	it("never reads a member name as a global builtin", function()
		expect(kindAt("local n = obj.@@print")).toBe("property")
		expect(kindAt("local n = obj.@@game")).toBe("property")
		expect(kindAt("obj:@@print()")).toBe("method")
	end)

	it("recognizes library members when a concat precedes the library", function()
		-- The token before the library is the concat operator rather than a
		-- member access dot, so the library really is the global here.
		expect(kindAt('local s = x .. math.@@floor(1) .. "px"')).toBe("builtin")
	end)

	it("knows the buffer and vector libraries", function()
		expect(kindAt("@@buffer.create(4)")).toBe("builtin")
		expect(kindAt("buffer.@@create(4)")).toBe("builtin")
		expect(kindAt("vector.@@create(1, 2, 3)")).toBe("builtin")
	end)
end)

describe("numbers", function()
	it("lexes every notation as a whole token", function()
		const cases = {
			"42",
			"3.14",
			".5",
			"1e-5",
			"1_000_000",
			"0xFF_AA",
			"0b1010",
		}
		for _, literal in cases do
			const kind, text = tokenAt("local n = @@" .. literal)
			expect(kind).toBe("number")
			expect(text).toBe(literal)
		end
	end)

	it("keeps a marker in the middle of a literal on the same token", function()
		expect(kindAt("local n = 3@@.14")).toBe("number")
	end)

	it("keeps malformed literals whole like Luau does", function()
		-- Luau's lexer skips a number-like pattern greedily and reports the
		-- whole thing as one malformed number, so highlighting matches that.
		const cases = { "1.2.3", "3px", "1e", "0x", "12abc" }
		for _, literal in cases do
			const kind, text = tokenAt("local n = @@" .. literal)
			expect(kind).toBe("number")
			expect(text).toBe(literal)
		end
	end)
end)

describe("quoted strings", function()
	it("keeps escaped quotes inside the string", function()
		local kind, text = tokenAt('local s = @@"say \\"hi\\"" .. x')
		expect(kind).toBe("string")
		expect(text).toBe('"say \\"hi\\""')

		kind, text = tokenAt("local s = @@'it\\'s fine'")
		expect(kind).toBe("string")
		expect(text).toBe("'it\\'s fine'")
	end)

	it("closes on an escaped backslash before the quote", function()
		expect(kindAt('local path = "C:\\\\" @@print(1)')).toBe("builtin")
	end)

	it("lexes the empty string", function()
		const kind, text = tokenAt('local s = @@"" .. x')
		expect(kind).toBe("string")
		expect(text).toBe('""')
	end)

	it("keeps comment lookalikes inside strings", function()
		expect(kindAt('local s = "a @@-- b"')).toBe("string")
	end)

	it("ends unfinished strings at their line so code resumes below", function()
		expect(kindAt('local s = @@"oops')).toBe("string")
		expect(kindAt('local s = "oops\n@@print(1)')).toBe("builtin")
	end)

	it("continues a literal across an escaped line break", function()
		expect(kindAt('local s = "line one\\\n@@still string"')).toBe("string")
	end)

	it("continues a literal across lines after a z escape", function()
		expect(kindAt('local s = "one \\z\n   @@two"')).toBe("string")
		expect(kindAt('local s = "one \\z\n   two" @@print(1)')).toBe("builtin")
	end)
end)

describe("multiline strings and comments", function()
	it("tracks bracket levels", function()
		const kind, text = tokenAt("local s = @@[[raw]]")
		expect(kind).toBe("string")
		expect(text).toBe("[[raw]]")

		expect(kindAt("local s = [=[ @@contains ]] still ]=]")).toBe("string")
		expect(kindAt("local s = [=[ x ]] y ]=] @@z = 1")).toBe("iden")
		expect(kindAt("local s = [=[ never closed\n@@code here")).toBe("string")
	end)

	it("lexes comments in every form", function()
		expect(kindAt("local x = 1 @@--[[ note ]]")).toBe("comment")
		expect(kindAt("--[==[ big\ncomment ]==] @@print(2)")).toBe("builtin")
		expect(kindAt("--[[ open\n@@anything")).toBe("comment")
		expect(kindAt("@@-- do the thing\nprint(1)")).toBe("comment")
		expect(kindAt("-- x\n@@print(1)")).toBe("builtin")
		expect(kindAt("@@--!strict\nlocal x = 1")).toBe("comment")
	end)
end)

describe("interpolated strings", function()
	it("lexes text as string and holes as code", function()
		expect(kindAt("local m = @@`plain`")).toBe("string")
		expect(kindAt("local m = `@@hi {name} bye`")).toBe("string")
		expect(kindAt("local m = `hi {@@name} bye`")).toBe("iden")
		expect(kindAt("local m = `hi {name} @@bye`")).toBe("string")
		expect(kindAt("local m = `sum {math.@@max(1, 2)}`")).toBe("builtin")
	end)

	it("balances nested braces inside holes", function()
		expect(kindAt("local m = `braces { {@@1, 2} } done`")).toBe("number")
		expect(kindAt("local m = `braces { {1, 2} } @@done`")).toBe("string")
	end)

	it("ignores quoted braces inside holes", function()
		expect(kindAt('local m = `x {("}")} @@y`')).toBe("string")
	end)

	it("treats escaped braces and backticks as text", function()
		expect(kindAt("local m = `no \\{@@hole} here`")).toBe("string")
		expect(kindAt("local m = `esc \\` @@tick`")).toBe("string")
	end)

	it("keeps unicode escapes inside the string text", function()
		expect(kindAt("local m = `snow \\u{@@2603} man`")).toBe("string")
		expect(kindAt("local m = `snow \\u{2603} @@man`")).toBe("string")
		expect(kindAt("local m = `snow \\u{2603} {@@x} end`")).toBe("iden")
	end)

	it("handles unfinished interpolated strings while typing", function()
		expect(kindAt("local m = @@`unfinished")).toBe("string")
		expect(kindAt("local m = `hi {@@count")).toBe("iden")
	end)
end)

describe("Luau type operators", function()
	it("lexes type syntax as operators", function()
		expect(kindAt("local x: number@@? = nil")).toBe("operator")
		expect(kindAt("local u: string @@| number")).toBe("operator")
		expect(kindAt("local i: A @@& B")).toBe("operator")
		expect(kindAt("local f: (number) @@-> string")).toBe("operator")
		expect(kindAt("local n = x @@:: number")).toBe("operator")
	end)

	it("lexes varargs and compound assignments as operators", function()
		expect(kindAt("local function f(@@...) end")).toBe("operator")
		expect(kindAt("count @@+= 1")).toBe("operator")
		expect(kindAt('s @@..= "x"')).toBe("operator")
		expect(kindAt("n @@//= 2")).toBe("operator")
		expect(kindAt("local q = a @@// b")).toBe("operator")
	end)

	it("lexes attributes as whole keyword tokens", function()
		-- The first @@ is the marker, leaving the attribute's @ marked.
		const kind, text = tokenAt("@@@native\nlocal function f() end")
		expect(kind).toBe("keyword")
		expect(text).toBe("@native")
	end)

	it("keeps the at sign of an attribute list as an operator", function()
		expect(kindAt("@@@[deprecated]\nlocal function f() end")).toBe("operator")
	end)
end)

describe("type positions", function()
	it("lexes annotations as type tokens", function()
		expect(kindAt("local x: @@number = 1")).toBe("type")
		expect(kindAt('local s: @@string = ""')).toBe("type")
		expect(kindAt("local x: @@number? = nil")).toBe("type")
		expect(kindAt("local u: @@string | number")).toBe("type")
		expect(kindAt("local u: string | @@number")).toBe("type")
		expect(kindAt("local function f(a: @@number, b: string) end")).toBe("type")
		expect(kindAt("local function f(a: number, b: @@string) end")).toBe("type")
		expect(kindAt("local function f(): @@boolean end")).toBe("type")
		expect(kindAt("for i: @@number = 1, 3 do end")).toBe("type")
	end)

	it("stays in type context through generics, paths, and table types", function()
		expect(kindAt("local a: @@Array<number>")).toBe("type")
		expect(kindAt("local a: Array<@@number>")).toBe("type")
		expect(kindAt("local e: @@Enum.KeyCode")).toBe("type")
		expect(kindAt("local e: Enum.@@KeyCode")).toBe("type")
		expect(kindAt("local t: { x: @@number, y: string }")).toBe("type")
		expect(kindAt("local t: { x: number, y: @@string }")).toBe("type")
		expect(kindAt("local d: { [@@string]: number }")).toBe("type")
		expect(kindAt("local f: (@@number) -> string")).toBe("type")
		expect(kindAt("local f: (number) -> @@string")).toBe("type")
	end)

	it("treats casts and alias statements as type contexts", function()
		expect(kindAt("local n = x :: @@number")).toBe("type")
		expect(kindAt("type Vec = { x: @@number }")).toBe("type")
		expect(kindAt("export type Id = @@number")).toBe("type")
	end)

	it("colors the declared alias name as an identifier", function()
		expect(kindAt("type @@Foo = number")).toBe("iden")
		expect(kindAt("type Foo @@= number")).toBe("operator")
		expect(kindAt("type Foo = @@number")).toBe("type")
		expect(kindAt("type @@Vec = { x: number }")).toBe("iden")
		expect(kindAt("export type @@Id = number")).toBe("iden")
		expect(kindAt("type @@List<T> = { T }")).toBe("iden")
		expect(kindAt("type List<@@T> = { T }")).toBe("iden")
		expect(kindAt("type List<T> = { @@T }")).toBe("type")
		expect(kindAt("do type @@Foo = number end")).toBe("iden")
		expect(kindAt("local x: @@Foo = y")).toBe("type")
	end)

	it("reads alias statements with comments between the pieces", function()
		expect(kindAt("type --[[note]] @@Foo = number")).toBe("iden")
		expect(kindAt("type --[[note]] Foo = @@number")).toBe("type")
		expect(kindAt("type Foo --[[note]] = @@number")).toBe("type")
		expect(kindAt("type -- note\nFoo = @@number")).toBe("type")
		expect(kindAt("type List<T> --[[note]] = { @@T }")).toBe("type")
		expect(kindAt("type --[[unfinished @@Foo = number")).toBe("comment")
	end)

	it("colors alias generic parameters as identifiers", function()
		expect(kindAt("type Pair<@@K, V = string> = {}")).toBe("iden")
		expect(kindAt("type Pair<K, @@V = string> = {}")).toBe("iden")
		expect(kindAt("type Pair<K, V = @@string> = {}")).toBe("type")
		expect(kindAt("type M<T = Array<number>, @@U...> = () -> ()")).toBe("iden")
		expect(kindAt("type M<T = Array<@@number>, U...> = () -> ()")).toBe("type")
		expect(kindAt("type M<T = Map<@@K, V>> = T")).toBe("type")
		expect(kindAt("type M<T = Map<K, @@V>> = T")).toBe("type")
		expect(kindAt("type Pair<K, V> = { key: @@K }")).toBe("type")
		expect(kindAt("local m: Map<@@K, V> = x")).toBe("type")
		expect(kindAt("local m: Map<K, @@V> = x")).toBe("type")
	end)

	it("colors generic function type parameters as identifiers", function()
		expect(kindAt("type F = <@@T>(T) -> T")).toBe("iden")
		expect(kindAt("type F = <T>(@@T) -> T")).toBe("type")
		expect(kindAt("type F = <T>(T) -> @@T")).toBe("type")
		expect(kindAt("local f: <T, @@U>(a: T) -> U = g")).toBe("iden")
		expect(kindAt("local f: <T, U>(a: T) -> @@U = g")).toBe("type")
		expect(kindAt("type F = { map: <@@K>(K) -> K }")).toBe("iden")
		expect(kindAt("type F = Array<<@@T>(T) -> T>")).toBe("iden")
		expect(kindAt("type F = Array<<T>(T) -> T, @@number>")).toBe("type")
	end)

	it("colors field and parameter labels in types as identifiers", function()
		expect(kindAt("type P = { @@key: K, value: V }")).toBe("iden")
		expect(kindAt("type P = { key: K, @@value: V }")).toBe("iden")
		expect(kindAt("type P = { key: @@K, value: V }")).toBe("type")
		expect(kindAt("type Fn = (@@a: number, ...string) -> boolean")).toBe("iden")
		expect(kindAt("type Fn = (a: @@number, ...string) -> boolean")).toBe("type")
		expect(kindAt("local f: (@@a: number) -> () = g")).toBe("iden")
		expect(kindAt("local t: { @@key --[[note]] : string }")).toBe("iden")
		expect(kindAt("local t: { [@@string]: number }")).toBe("type")
		expect(kindAt("local n = x :: @@T")).toBe("type")
	end)

	it("reads self as a plain label inside types", function()
		expect(kindAt("type T = { f: (@@self: T) -> () }")).toBe("iden")
		expect(kindAt("type T = { f: (self: @@T) -> () }")).toBe("type")
		expect(kindAt("local function m(@@self, print) end")).toBe("keyword")
		expect(kindAt("local e = @@self")).toBe("keyword")
		expect(kindAt("local x: typeof(@@self) = y")).toBe("keyword")
	end)

	it("colors read and write property modifiers as identifiers", function()
		expect(kindAt("type R = { @@read x: number }")).toBe("iden")
		expect(kindAt("type R = { read @@x: number }")).toBe("iden")
		expect(kindAt("type R = { read x: @@number }")).toBe("type")
		expect(kindAt("type R = { a: number, @@write y: number }")).toBe("iden")
		expect(kindAt("type R = { read x: number, write @@y: number }")).toBe("iden")
		expect(kindAt("type R = { @@read [string]: number }")).toBe("iden")
		expect(kindAt("type R = { read [@@string]: number }")).toBe("type")
		expect(kindAt("type R = { @@read: number }")).toBe("iden")
		expect(kindAt("type R = { x: @@read }")).toBe("type")
	end)

	it("colors generic type packs as identifiers", function()
		expect(kindAt("type Packed<@@T...> = (T...) -> ()")).toBe("iden")
		expect(kindAt("type Packed<T...> = (@@T...) -> ()")).toBe("iden")
		expect(kindAt("type F<T...> = () -> @@T...")).toBe("iden")
		expect(kindAt("type V = (...@@string) -> ()")).toBe("type")
	end)

	it("reads the type after a vararg as a type pack", function()
		expect(kindAt("type Fn = (...@@string) -> ()")).toBe("type")
		expect(kindAt("local f: (number, ...@@any) -> () = g")).toBe("type")
		expect(kindAt("type F<T...> = () -> T...\n@@print(x)")).toBe("builtin")
		expect(kindAt("local function f(...) @@print(...) end")).toBe("builtin")
	end)

	it("suspends type context inside typeof", function()
		expect(kindAt("type T = @@typeof(game)")).toBe("keyword")
		expect(kindAt("type T = typeof(@@game)")).toBe("builtin")
	end)

	it("keeps typeof armed across a comment before its paren", function()
		expect(kindAt("type T = typeof --[[why]] (@@game)")).toBe("builtin")
		expect(kindAt("type T = typeof -- note\n(@@game)")).toBe("builtin")
	end)

	it("continues a union past a line break", function()
		expect(kindAt("local x: number |\n@@string")).toBe("type")
	end)

	it("keeps an annotation whose type sits past a comment", function()
		expect(kindAt("local x: -- why\n@@number = 3")).toBe("type")
		expect(kindAt("local x: --[[why]] @@number = 3")).toBe("type")
		expect(kindAt("local x: --[[\nwhy]] @@number = 3")).toBe("type")
	end)

	it("continues a union written with leading operators", function()
		expect(kindAt("type Mode =\n\t| Alpha\n\t| @@Beta")).toBe("type")
		expect(kindAt("local x: Alpha\n\t& @@Beta")).toBe("type")
		expect(kindAt("type F = (number)\n\t-> @@string")).toBe("type")
	end)

	it("keeps a multiline union alive past a trailing comment", function()
		expect(kindAt("type Mode =\n\t| Alpha -- first\n\t| @@Beta")).toBe("type")
		expect(kindAt("local x: Alpha -- both\n\t& @@Beta")).toBe("type")
		expect(kindAt("type F = (number) -- ret\n\t-> @@string")).toBe("type")
	end)

	it("keeps a multiline union alive past a comment line", function()
		expect(kindAt("type Mode =\n\t| Alpha\n\t-- doc\n\t| @@Beta")).toBe("type")
		expect(kindAt("type Mode =\n\t| Alpha\n\t--[[ doc\n\tspanning ]]\n\t| @@Beta")).toBe("type")
	end)
end)

describe("value positions", function()
	it("never types method accesses", function()
		expect(kindAt("obj:@@method(1)")).toBe("method")
		expect(kindAt('obj:@@method "x"')).toBe("method")
		expect(kindAt("obj:@@method {}")).toBe("method")
		expect(kindAt("function Foo:@@bar() end")).toBe("method")
		expect(kindAt("local t = { x = obj:@@m() }")).toBe("method")
	end)

	it("never types comparisons", function()
		expect(kindAt("local ok = a < @@b")).toBe("iden")
	end)

	it("never types method calls taking long bracket strings", function()
		expect(kindAt("obj:@@method [[arg]]")).toBe("method")
		expect(kindAt("y = a:@@concat [=[chunk]=]")).toBe("method")
	end)

	it("returns to value context after an annotation without an initializer", function()
		expect(kindAt("local x: string @@print(x)")).toBe("builtin")
		expect(kindAt("local x: string print(@@x)")).toBe("iden")
		expect(kindAt("local a: Foo<T> @@print(a)")).toBe("builtin")
		expect(kindAt("local b: true @@print(b)")).toBe("builtin")
	end)

	it("exits type context at the right boundaries", function()
		expect(kindAt("local x: number = @@foo")).toBe("iden")
		expect(kindAt("local z = (x :: any) + @@y")).toBe("iden")
		expect(kindAt("if b :: boolean then @@print(1) end")).toBe("builtin")
		expect(kindAt("local x: Foo\n@@print(1)")).toBe("builtin")
		expect(kindAt('local y: number = 1\nlocal z = @@string.rep("a", 2)')).toBe("builtin")
	end)
end)

describe("literal keywords", function()
	it("gives booleans and nil their own kinds", function()
		expect(kindAt("local a = @@true")).toBe("bool")
		expect(kindAt("local a = @@false")).toBe("bool")
		expect(kindAt("local a = @@nil")).toBe("nil")
		expect(kindAt("if x == @@nil then end")).toBe("nil")
		expect(kindAt("while @@true do end")).toBe("bool")
	end)

	it("keeps the literal kinds inside type expressions", function()
		expect(kindAt("local x: @@nil | number")).toBe("nil")
		expect(kindAt("local x: nil | @@number")).toBe("type")
		expect(kindAt("local b: @@true")).toBe("bool")
		expect(kindAt("local x: number? = @@nil")).toBe("nil")
	end)

	it("leaves words that only start like literals alone", function()
		expect(kindAt("local @@truthy = 1")).toBe("iden")
		expect(kindAt("local @@nils = 1")).toBe("iden")
	end)
end)

describe("properties", function()
	it("colors enum items as properties", function()
		expect(kindAt("@@Enum.KeyCode.Clear")).toBe("builtin")
		expect(kindAt("Enum.@@KeyCode.Clear")).toBe("builtin")
		expect(kindAt("Enum.KeyCode.@@Clear")).toBe("property")
		expect(kindAt("print(Enum.Material.@@Plastic)")).toBe("property")
		expect(kindAt("local k: Enum.KeyCode = Enum.KeyCode.@@Clear")).toBe("property")
	end)

	it("colors any field read after a dot, whatever its left side is", function()
		-- Studio does not check that the item or field exists.
		expect(kindAt("local e = Enum.KeyCode.@@NotAnItem")).toBe("property")
		expect(kindAt("local g = Enum.KeyCode.Clear.@@Name")).toBe("property")
		expect(kindAt("local h = workspace.@@Gravity")).toBe("property")
		expect(kindAt("local i = game.@@Workspace")).toBe("property")
		expect(kindAt("local j = t.@@field")).toBe("property")
		expect(kindAt("foo.KeyCode.@@Clear")).toBe("property")
		expect(kindAt("a.b.@@c = 1")).toBe("property")
		expect(kindAt("self.@@value += 1")).toBe("property")
		expect(kindAt("local s = `{t.@@field}`")).toBe("property")
	end)

	it("leaves the left side, the dot, and other accesses alone", function()
		expect(kindAt("local h = @@workspace.Gravity")).toBe("builtin")
		expect(kindAt("local h = workspace@@.Gravity")).toBe("operator")
		expect(kindAt("local j = @@t.field")).toBe("iden")
		expect(kindAt("local j = t[@@field]")).toBe("iden")
		expect(kindAt("local j = t.a .. @@b")).toBe("iden")
		expect(kindAt("Enum.KeyCode:@@GetEnumItems()")).toBe("method")
	end)

	it("keeps type paths as types", function()
		expect(kindAt("local m: Mod.@@Thing = x")).toBe("type")
	end)
end)

describe("contextual keywords", function()
	it("keeps the bare words as keywords", function()
		expect(kindAt("@@type")).toBe("keyword")
		expect(kindAt("@@const")).toBe("keyword")
	end)

	it("reads typeof outside a type expression as the global", function()
		expect(kindAt("@@typeof")).toBe("builtin")
		expect(kindAt("x = 1\n@@typeof")).toBe("builtin")
		expect(kindAt("type T = @@typeof(x)")).toBe("keyword")
	end)

	it("reads the name after an incomplete alias head as the alias name", function()
		expect(kindAt("@@type type")).toBe("keyword")
		expect(kindAt("type @@type")).toBe("iden")
		expect(kindAt("type @@print")).toBe("iden")
		expect(kindAt("type @@typeof")).toBe("iden")
		expect(kindAt("type --[[c]] @@type")).toBe("iden")
		expect(kindAt("type\n@@local x = 1")).toBe("keyword")
		expect(kindAt("type; @@print(x)")).toBe("builtin")
	end)

	it("reads const as a keyword only where a statement starts", function()
		expect(kindAt("@@const x = 1")).toBe("keyword")
		expect(kindAt("@@const function f() end")).toBe("keyword")
		expect(kindAt("const @@const")).toBe("iden")
		expect(kindAt("local @@const = 1")).toBe("iden")
		expect(kindAt("@@const = 1")).toBe("iden")
		expect(kindAt("print(@@const)")).toBe("iden")
		expect(kindAt("local @@local")).toBe("keyword")
		expect(kindAt("const a, @@print = 1, 2")).toBe("iden")
	end)

	it("starts a statement after a closed type argument list", function()
		const source = 'type Keys = keyof<Point>\ntype RawKeys = rawkeyof<Point>\ntype X = index<Point, "x">\n'
		expect(kindAt(source .. "@@type Meta = getmetatable<Object>")).toBe("keyword")
		expect(kindAt(source .. "type @@Meta = getmetatable<Object>")).toBe("iden")
		expect(kindAt(source .. "type Meta = @@getmetatable<Object>")).toBe("type")
		expect(kindAt(source .. "type Meta = getmetatable<@@Object>")).toBe("type")
		expect(kindAt("type Keys = keyof<Point>\ntype R = @@rawkeyof<Point>")).toBe("type")
		expect(kindAt('type Keys = keyof<Point>\ntype X = @@index<Point, "x">')).toBe("type")
		expect(kindAt('type Keys = keyof<Point>\ntype X = index<@@Point, "x">')).toBe("type")
		expect(kindAt("local a: Array<number>\n@@type T = number")).toBe("keyword")
		expect(kindAt("local a: Array<number>\n@@if x then end")).toBe("keyword")
		expect(kindAt("local b = a > @@type")).toBe("builtin")
	end)

	it("reads the words as the global functions in expressions", function()
		expect(kindAt("{@@type}")).toBe("builtin")
		expect(kindAt("@@type.")).toBe("builtin")
		expect(kindAt("@@type,")).toBe("builtin")
		expect(kindAt("{@@typeof}")).toBe("builtin")
		expect(kindAt("@@typeof.")).toBe("builtin")
		expect(kindAt("@@typeof,")).toBe("builtin")
	end)

	it("keeps alias statements as keywords", function()
		expect(kindAt("@@type Foo = number")).toBe("keyword")
		expect(kindAt("export @@type Foo = number")).toBe("keyword")
		expect(kindAt("print(1) @@type Foo = number")).toBe("keyword")
		expect(kindAt("do @@type Foo = number end")).toBe("keyword")
		expect(kindAt("@@type\nFoo = number")).toBe("keyword")
	end)

	it("reads calls, indexes, and assignments as the global", function()
		expect(kindAt("@@type(x)")).toBe("builtin")
		expect(kindAt('@@type "x"')).toBe("builtin")
		expect(kindAt("@@type[1] = 2")).toBe("builtin")
		expect(kindAt("@@type:method()")).toBe("builtin")
		expect(kindAt("@@type = 1")).toBe("builtin")
		expect(kindAt("@@type += 1")).toBe("builtin")
		expect(kindAt("@@type //= 2")).toBe("builtin")
		expect(kindAt("@@type ..= 's'")).toBe("builtin")
		expect(kindAt("@@type, other = 1, 2")).toBe("builtin")
	end)

	it("reads operand positions as the global", function()
		expect(kindAt("local t = @@typeof(x)")).toBe("builtin")
		expect(kindAt('if @@typeof(x) == "table" then end')).toBe("builtin")
		expect(kindAt("local x = @@type")).toBe("builtin")
		expect(kindAt("return @@typeof")).toBe("builtin")
		expect(kindAt("print(@@type)")).toBe("builtin")
		expect(kindAt("local m = `{@@type}`")).toBe("builtin")
	end)

	it("reads continue and export as names outside statement keywords", function()
		expect(kindAt("@@continue = 1")).toBe("iden")
		expect(kindAt("@@export = 1")).toBe("iden")
		expect(kindAt("local @@continue = 1")).toBe("iden")
		expect(kindAt("print(@@export)")).toBe("iden")
		expect(kindAt("@@continue()")).toBe("functionName")
		expect(kindAt("@@export.x = 1")).toBe("iden")
		expect(kindAt("local k = obj.@@continue")).toBe("property")
		expect(kindAt("local t: { @@continue: number }")).toBe("iden")
	end)

	it("keeps continue and export statements as keywords", function()
		expect(kindAt("@@continue")).toBe("keyword")
		expect(kindAt("for i = 1, 3 do @@continue end")).toBe("keyword")
		expect(kindAt("if x then @@continue end")).toBe("keyword")
		expect(kindAt("while true do\n\t@@continue\nend")).toBe("keyword")
		expect(kindAt("@@export type T = number")).toBe("keyword")
		expect(kindAt("local x: number\n@@export type T = number")).toBe("keyword")
	end)

	it("reads the branches of an if-expression as values", function()
		expect(kindAt("local w = if a then print else @@type")).toBe("builtin")
		expect(kindAt("local w = if a then @@type else 1")).toBe("builtin")
		expect(kindAt("local w = if a then 1 elseif b then @@typeof else 2")).toBe("builtin")
		expect(kindAt("local w = if a then 1 else if b then @@type else 2")).toBe("builtin")
		expect(kindAt("local w = if a then 1 else if b then 2 else @@type")).toBe("builtin")
		expect(kindAt("f(if a then @@type else 1)")).toBe("builtin")
		expect(kindAt("return if a then 1 else @@type")).toBe("builtin")
	end)

	it("keeps statement if branches as statements", function()
		expect(kindAt("if a then @@type Foo = number end")).toBe("keyword")
		expect(kindAt("if a then x() else @@type Foo = number end")).toBe("keyword")
		expect(kindAt("local y = if a then 1 else 2\nif b then @@type Bar = string end")).toBe("keyword")
		expect(kindAt("if a then if b then @@type Foo = number end end")).toBe("keyword")
		expect(kindAt("for _ = 1, 2 do if a then @@continue end end")).toBe("keyword")
	end)

	it("lets statement keywords end an unfinished if-expression", function()
		expect(kindAt("local y = if a then\nlocal z = 1\nif b then @@type Bar = string end")).toBe("keyword")
	end)

	it("reads member names as plain fields and methods", function()
		expect(kindAt("local k = obj.@@type")).toBe("property")
		expect(kindAt("obj:@@type()")).toBe("method")
	end)

	it("keeps type query and field roles inside type expressions", function()
		expect(kindAt("local x: @@typeof(y)")).toBe("keyword")
		expect(kindAt("local x: typeof(@@y)")).toBe("iden")
		expect(kindAt("local t: { @@type: string }")).toBe("iden")
		expect(kindAt("type T = typeof(@@type)")).toBe("builtin")
	end)
end)

describe("comments between tokens", function()
	it("never count as the previous token", function()
		expect(kindAt("local --[[c]] @@print = 1")).toBe("iden")
		expect(kindAt("local a, --[[c]] @@print = 1")).toBe("iden")
		expect(kindAt("local function f(--[[c]] @@print) end")).toBe("iden")
		expect(kindAt("for --[[c]] @@print = 1, 2 do end")).toBe("iden")
		expect(kindAt("local t = { --[[c]] @@print = 1 }")).toBe("iden")
		expect(kindAt("local n = math --[[c]] . --[[c]] @@floor")).toBe("builtin")
		expect(kindAt("local n = t. --[[c]] @@field")).toBe("property")
		expect(kindAt("return -- c\n@@typeof")).toBe("builtin")
		expect(kindAt("local x = 1 -- c\n@@type Foo = number")).toBe("keyword")
	end)
end)

describe("declared names", function()
	it("colors builtin names a local statement declares as identifiers", function()
		expect(kindAt("local @@print = 1")).toBe("iden")
		expect(kindAt("local print = 1 return @@print")).toBe("builtin")
		expect(kindAt("local @@type = 1")).toBe("iden")
		expect(kindAt("const @@print = 1")).toBe("iden")
		expect(kindAt("local a, @@print = 1, 2")).toBe("iden")
		expect(kindAt("local a: number, @@print = 1, 2")).toBe("iden")
		expect(kindAt("local a: { x: number }, @@print = 1, 2")).toBe("iden")
		expect(kindAt("local a, b\n@@print(x)")).toBe("builtin")
		expect(kindAt("local a: number\n@@print(x)")).toBe("builtin")
		expect(kindAt("local a, b\nf(x, @@print)")).toBe("builtin")
		expect(kindAt("local a = 1, @@print")).toBe("builtin")
	end)

	it("colors builtin names a for loop declares as identifiers", function()
		expect(kindAt("for @@print = 1, 2 do end")).toBe("iden")
		expect(kindAt("for _, @@type in pairs({}) do end")).toBe("iden")
		expect(kindAt("for i: number, @@print in pairs(t) do end")).toBe("iden")
		expect(kindAt("for _, v in @@pairs(t) do end")).toBe("builtin")
		expect(kindAt("for print = 1, 2 do @@print(1) end")).toBe("builtin")
		expect(kindAt("for i = 1, @@select(2) do end")).toBe("builtin")
	end)

	it("colors builtin names used as function parameters as identifiers", function()
		expect(kindAt("local function f(@@print, type) end")).toBe("iden")
		expect(kindAt("local function f(print, @@type) end")).toBe("iden")
		expect(kindAt("local function f(print) return @@print end")).toBe("builtin")
		expect(kindAt("local f = function(@@print) end")).toBe("iden")
		expect(kindAt("function obj:m(@@print) end")).toBe("iden")
		expect(kindAt("function a.b(@@print) end")).toBe("iden")
		expect(kindAt("function f<T>(@@print: T) end")).toBe("iden")
		expect(kindAt("function f(a: number, @@print) end")).toBe("iden")
		expect(kindAt("function f(a: { x: number }, @@print) end")).toBe("iden")
		expect(kindAt("function f(\n\t@@print,\n\ttype\n) end")).toBe("iden")
		expect(kindAt("f(function(@@print) end, print)")).toBe("iden")
		expect(kindAt("f(function(print) end, @@print)")).toBe("builtin")
		expect(kindAt("local function f(...) @@print(...) end")).toBe("builtin")
	end)

	it("colors declared function names that shadow builtins as function names", function()
		expect(kindAt("local function @@print() end")).toBe("functionName")
		expect(kindAt("function @@print() end")).toBe("functionName")
		expect(kindAt("function math.@@floor() end")).toBe("builtin")
		expect(kindAt("function @@math.floor() end")).toBe("builtin")
		expect(kindAt("function mod.@@helper() end")).toBe("functionName")
		expect(kindAt("function obj:@@print() end")).toBe("method")
	end)

	it("reads a local function's single name and nothing chained onto it", function()
		expect(kindAt("local function @@math.floor() end")).toBe("functionName")
		expect(kindAt("local function math.@@floor() end")).toBe("iden")
		expect(kindAt("const function @@math.floor() end")).toBe("functionName")
		expect(kindAt("const function math.@@floor() end")).toBe("iden")
		expect(kindAt("local function a:@@b() end")).toBe("iden")
		expect(kindAt("local function f(@@print) end")).toBe("iden")
		expect(kindAt("function @@math.floor() end")).toBe("builtin")
		expect(kindAt("function math.@@floor() end")).toBe("builtin")
	end)

	it("colors builtin names used as record keys as identifiers", function()
		expect(kindAt("local t = { @@type = 1 }")).toBe("iden")
		expect(kindAt("local t = { a = 1, @@print = 2 }")).toBe("iden")
		expect(kindAt("local t = { a = 1; @@print = 2 }")).toBe("iden")
		expect(kindAt("local t = { @@print --[[note]] = 2 }")).toBe("iden")
		expect(kindAt("local t = { x = { @@print = 1 } }")).toBe("iden")
		expect(kindAt("local t = { [@@print] = 1 }")).toBe("builtin")
		expect(kindAt("local t = { @@print }")).toBe("builtin")
		expect(kindAt("local t = { @@print == 1 }")).toBe("builtin")
		expect(kindAt("local t = { a, @@print }")).toBe("builtin")
		expect(kindAt("x, @@print = 1, 2")).toBe("builtin")
	end)

	it("only reads commas inside a brace as field separators", function()
		expect(kindAt("pcall(function() a, @@print = 1, 2 end)")).toBe("builtin")
		expect(kindAt("t[function() a, @@print = 1 end] = 1")).toBe("builtin")
		expect(kindAt("f(a, { @@print = 1 }, print)")).toBe("iden")
		expect(kindAt("f(a, { print = 1 }, @@print)")).toBe("builtin")
		expect(kindAt("local t = { f(a, b), @@print = 1 }")).toBe("iden")
		expect(kindAt("local t = { [f(a)] = 1, @@print = 2 }")).toBe("iden")
	end)

	it("reads commas inside a block stored in a table as statement pieces", function()
		expect(kindAt("a = {\n\tfunction()\n\t\tb, @@print = 1, 1\n\tend,\n}")).toBe("builtin")
		expect(kindAt("local t = { f = function() a, @@print = 1, 2 end }")).toBe("builtin")
		expect(kindAt("local t = { function() if x then a, @@print = 1 end end }")).toBe("builtin")
		expect(kindAt("local t = { function() if x then end a, @@print = 1 end }")).toBe("builtin")
		expect(kindAt("local t = { function() do end a, @@print = 1 end }")).toBe("builtin")
		expect(kindAt("local t = { function() while x do end a, @@print = 1 end }")).toBe("builtin")
		expect(kindAt("local t = { function() for i = 1, 2 do end a, @@print = 1 end }")).toBe("builtin")
		expect(kindAt("local t = { function() repeat a, @@print = 1 until x end }")).toBe("builtin")
		expect(kindAt("local t = { function() repeat until x a, @@print = 1 end }")).toBe("builtin")
		expect(kindAt("local t = { function() f(function() end) a, @@print = 1 end }")).toBe("builtin")
		expect(kindAt("local t = { function() x = if a then b else c a, @@print = 1 end }")).toBe("builtin")
		expect(kindAt("local t = { function() return { function() a, @@print = 1 end } end }")).toBe("builtin")
	end)

	it("reads fields again once a block stored in a table closes", function()
		expect(kindAt("local t = { function() end, @@print = 1 }")).toBe("iden")
		expect(kindAt("local t = { function() if x then end end, @@print = 1 }")).toBe("iden")
		expect(kindAt("local t = { function() repeat until x end, @@print = 1 }")).toBe("iden")
		expect(kindAt("local t = { f = function() x = if a then b else c end, @@print = 1 }")).toBe("iden")
		expect(kindAt("local t = { function() local u = { a = 1, @@print = 2 } end }")).toBe("iden")
		expect(kindAt("local t = { function() f(function() end) end, @@print = 1 }")).toBe("iden")
		-- An unfinished function body closes with its table, so it cannot
		-- leak into the fields of a later one.
		expect(kindAt("local t = { function() }\nlocal u = { a = 1, @@print = 2 }")).toBe("iden")
	end)
end)

describe("function names", function()
	it("colors declared function names", function()
		expect(kindAt("@@local function test() end")).toBe("keyword")
		expect(kindAt("local @@function test() end")).toBe("keyword")
		expect(kindAt("local function @@test() end")).toBe("functionName")
		expect(kindAt("local function test() @@end")).toBe("keyword")
		expect(kindAt("function @@test() end")).toBe("functionName")
		expect(kindAt("local function @@f<T>(x: T) end")).toBe("functionName")
		expect(kindAt("local function @@te")).toBe("functionName")
	end)

	it("colors only the last segment of a declared member path", function()
		expect(kindAt("function @@mod.test() end")).toBe("iden")
		expect(kindAt("function mod.@@test() end")).toBe("functionName")
		expect(kindAt("function a.b.@@c() end")).toBe("functionName")
	end)

	it("colors generic declaration names through their name path", function()
		expect(kindAt("function Foo:@@bar<T>() end")).toBe("method")
		expect(kindAt("function Foo@@:bar<T>() end")).toBe("operator")
		expect(kindAt("function Foo:bar<@@T>() end")).toBe("iden")
		expect(kindAt("function a.@@b<T>() end")).toBe("functionName")
		expect(kindAt("function Foo:@@ba")).toBe("method")
		expect(kindAt("function Foo:bar<T>(x: @@T) end")).toBe("type")
	end)

	it("only treats a colon as a method colon inside the name path", function()
		expect(kindAt("local f = function(a: @@number) end")).toBe("type")
		expect(kindAt("function f(): @@number end")).toBe("type")
		expect(kindAt("local function f() end local x: @@Foo = y")).toBe("type")
	end)

	it("colors called names", function()
		expect(kindAt("@@call()")).toBe("functionName")
		expect(kindAt('@@call "x"')).toBe("functionName")
		expect(kindAt("@@call {}")).toBe("functionName")
		expect(kindAt("@@call [[x]]")).toBe("functionName")
		expect(kindAt("@@call --[[note]] ()")).toBe("functionName")
		expect(kindAt("local x = @@call(1)")).toBe("functionName")
		expect(kindAt("@@a.b()")).toBe("iden")
		expect(kindAt("a.@@b()")).toBe("functionName")
	end)

	it("keeps builtin calls builtin", function()
		expect(kindAt("@@print()")).toBe("builtin")
		expect(kindAt("math.@@floor(1)")).toBe("builtin")
	end)

	it("leaves names that are not called or declared alone", function()
		expect(kindAt("local @@call = 1")).toBe("iden")
		expect(kindAt("@@x[1] = 2")).toBe("iden")
		expect(kindAt("@@x = f()")).toBe("iden")
		expect(kindAt("local @@test = function() end")).toBe("iden")
		expect(kindAt("local m = @@t `x`")).toBe("iden")
		expect(kindAt("local ok = @@a < b")).toBe("iden")
	end)
end)

-- Awkward sources shared by the coverage and scanEach agreement tests.
const COVERAGE_SOURCES = table.freeze({
	"local x: number? = nil",
	"local u: { [string]: number } | nil = {}",
	'local s = "say \\"hi\\"" .. "C:\\\\" .. `sum {math.max(1, 2)} done`',
	'local m = `braces { {1, 2} } and {("}")} tricky`',
	"local m = `unfinished {count",
	'local s = "oops\nprint(1)',
	"local s = [=[ never closed\ncode here",
	"--[[ open\nanything",
	"@native\nlocal function f<T>(a: {T}, ...: number): (T, ...string)\n\treturn a[1], ...\nend",
	"local café = 1 -- naïve comment 🚀",
	'local s = "one \\z\n   two" .. `snow \\u{2603} {x} end`',
	"local bad = 1.2.3 + 3px + 0x @native",
	'local emoji = "🍕" .. `{"🎲"}`',
	")(*&^ garbage $$ ## !!",
	"type Point = { x: number, y: number }\nexport type Points = { Point }\nlocal p = point :: Point\nlocal d: { [string]: (Point) -> number } = {}",
})

describe("token stream coverage", function()
	it("reassembles every source exactly", function()
		for _, source in COVERAGE_SOURCES do
			expect(rebuild(source)).toBe(source)
		end
	end)
end)

describe("scanEach", function()
	it("produces the same stream as the scan iterator", function()
		-- The rich text builder prefers scanEach, so a divergence between the
		-- two walks would mishighlight in production while iterator-based
		-- tests stay green.
		for _, source in COVERAGE_SOURCES do
			const scanned = {}
			for kind, content in Lexer.scan(source) do
				table.insert(scanned, kind)
				table.insert(scanned, content)
			end

			const walked = {}
			Lexer.scanEach(source, function(kind, content)
				table.insert(walked, kind)
				table.insert(walked, content)
			end)

			expect(walked).toEqual(scanned)
		end
	end)
end)

describe("scan from a start index", function()
	it("covers the source from the given byte onward", function()
		const source = "local x = 1\nprint(x)"
		const startIndex = string.find(source, "print", 1, true)
		assert(startIndex, "sample lost its print call")

		const parts = {}
		for _, content in Lexer.scan(source, startIndex) do
			table.insert(parts, content)
		end
		expect(table.concat(parts)).toBe(string.sub(source, startIndex))
	end)

	it("yields nothing when the start index is past the end", function()
		const kind, content = Lexer.scan("abc", 10)()
		expect(kind).toBe(nil)
		expect(content).toBe("")
	end)
end)

describe("iterator contract", function()
	it("returns nil and an empty string once exhausted", function()
		const iterator = Lexer.scan("local x = 1")
		local kind, content = iterator()
		while kind ~= nil do
			kind, content = iterator()
		end
		expect(content).toBe("")

		const kindAgain, contentAgain = iterator()
		expect(kindAgain).toBe(nil)
		expect(contentAgain).toBe("")
	end)

	it("returns nil and an empty string for an empty source", function()
		const kind, content = Lexer.scan("")()
		expect(kind).toBe(nil)
		expect(content).toBe("")
	end)

	it("raises a failure inside the scan once and then reads as ended", function()
		-- A seed missing its brackets makes the scan fail before its first
		-- token, standing in for any failure inside the scanner itself.
		const brokenSeed: any = { previous1 = "", previous2 = "", previous3 = "" }
		const iterator = Lexer.scanRestartable("local x = 1", 1, brokenSeed)
		expect(function()
			iterator()
		end).toThrow()
		const kind, content = iterator()
		expect(kind).toBe(nil)
		expect(content).toBe("")
	end)

	it("delivers every token of a long source in order", function()
		-- Long enough that the iterator hands tokens over in many batches.
		const source = string.rep("local value = math.floor(input * 2) -- note\n", 200)
		const expected = {}
		Lexer.scanEach(source, function(kind, content)
			table.insert(expected, kind .. ":" .. content)
		end)
		local index = 0
		const iterator = Lexer.scanRestartable(source, nil, nil)
		while true do
			const kind, content = iterator()
			if kind == nil then
				break
			end
			index += 1
			if expected[index] ~= kind .. ":" .. content then
				break
			end
		end
		expect(index).toBe(#expected)
		expect((iterator())).toBe(nil)
	end)
end)

--[[
	Drains a navigator with Next and returns its kinds and contents as two
	arrays. Tests use it to run a navigator dry and to compare two navigators
	token by token.
]]
const function drain(nav): ({ string }, { string })
	const kinds, contents = {}, {}
	local kind, content = nav:Next()
	while kind ~= nil do
		table.insert(kinds, kind)
		table.insert(contents, content)
		kind, content = nav:Next()
	end
	return kinds, contents
end

describe("navigator", function()
	it("iterates tokens with Next and Peek", function()
		const nav = Lexer.navigator()
		nav:SetSource("local x = 1")

		local kind, content = nav:Next()
		expect(kind).toBe("keyword")
		expect(content).toBe("local ")

		const peekedKind = nav:Peek(1)
		expect(peekedKind).toBe("iden")

		kind, content = nav:Next()
		expect(kind).toBe("iden")
		expect(content).toBe("x ")
	end)

	it("peeks without advancing", function()
		const nav = Lexer.navigator()
		nav:SetSource("local x = 1")

		const firstPeekKind, firstPeekContent = nav:Peek(1)
		const secondPeekKind, secondPeekContent = nav:Peek(1)
		expect(secondPeekKind).toBe(firstPeekKind)
		expect(secondPeekContent).toBe(firstPeekContent)

		const kind, content = nav:Next()
		expect(kind).toBe(firstPeekKind)
		expect(content).toBe(firstPeekContent)
	end)

	it("peeks multiple tokens ahead", function()
		const nav = Lexer.navigator()
		nav:SetSource("local x = 1")

		const kind, content = nav:Peek(3)
		expect(kind).toBe("operator")
		expect(content).toBe("= ")
	end)

	it("peeks backward into already read tokens", function()
		const nav = Lexer.navigator()
		nav:SetSource("local x = 1")
		nav:Next()
		nav:Next()

		const kind, content = nav:Peek(-1)
		expect(kind).toBe("keyword")
		expect(content).toBe("local ")
	end)

	it("returns nil when reading or peeking past the end", function()
		const nav = Lexer.navigator()
		nav:SetSource("x")

		expect(nav:Peek(5)).toBe(nil)

		const kind = nav:Next()
		expect(kind).toBe("iden")
		expect(nav:Next()).toBe(nil)
		expect(nav:Next()).toBe(nil)
	end)

	it("keeps its position when reading past the end", function()
		const nav = Lexer.navigator()
		nav:SetSource("local x = 1")

		-- Ten reads drain the four tokens and then keep reading past the end.
		for _ = 1, 10 do
			nav:Next()
		end
		expect(nav:Next()).toBe(nil)

		local kind, content = nav:Peek(0)
		expect(kind).toBe("number")
		expect(content).toBe("1")
		kind = nav:Peek(-1)
		expect(kind).toBe("operator")
	end)

	it("resets its position when the source changes", function()
		const nav = Lexer.navigator()
		nav:SetSource("local x = 1")
		drain(nav)

		nav:SetSource("print(1)")
		const kind, content = nav:Next()
		expect(kind).toBe("builtin")
		expect(content).toBe("print")
	end)

	it("destroys without error", function()
		const nav = Lexer.navigator()
		nav:SetSource("local x = 1")
		nav:Next()

		expect(function()
			nav:Destroy()
		end).never.toThrow()
	end)

	it("hotswaps to a new source", function()
		const nav = Lexer.navigator()
		nav:SetSource("local x = 1")
		nav:Next()
		nav:Next()

		nav:HotswapSource("local x = 2 -- changed")

		const parts = {}
		local kind, content = nav:Next()
		while kind ~= nil do
			table.insert(parts, content)
			kind, content = nav:Next()
		end
		expect(table.concat(parts)).toBe("local x = 2 -- changed")
	end)

	it("propagates a scan error instead of ending the stream", function()
		--[[
			Builds a navigator over a scan that works for two tokens and then
			throws, standing in for a buggy custom lexer. The failure has to
			surface as an error rather than reading like a clean end of the
			source, which would silently blank everything past it.
		]]
		const function failingNavigator()
			const nav = Navigator.new(function(src: string, startIndex: number?, seed)
				const iterate = Lexer.scanRestartable(src, startIndex, seed)
				local produced = 0
				return function()
					produced += 1
					if produced > 2 then
						error("scanner exploded")
					end
					return iterate()
				end
			end)
			nav:SetSource("local x = 1")
			return nav
		end

		const nav = failingNavigator()
		expect((nav:Next())).never.toBe(nil)
		expect((nav:Next())).never.toBe(nil)
		expect(function()
			nav:Next()
		end).toThrow("scanner exploded")

		const peeked = failingNavigator()
		expect(function()
			peeked:Peek(3)
		end).toThrow("scanner exploded")
	end)

	it("seeks to the token containing a byte position", function()
		const nav = Lexer.navigator()
		nav:SetSource("abc def ghi")
		drain(nav)

		-- The tokens are "abc ", "def ", and "ghi", so byte 5 starts the
		-- second token exactly and byte 7 lands two bytes into it.
		local trim = nav:SeekToByte(5)
		expect(trim).toBe(0)
		local kind, content = nav:Next()
		expect(kind).toBe("iden")
		expect(content).toBe("def ")

		trim = nav:SeekToByte(7)
		expect(trim).toBe(2)
		kind, content = nav:Next()
		expect(content).toBe("def ")
		expect(string.sub(content, trim + 1)).toBe("f ")

		trim = nav:SeekToByte(1)
		expect(trim).toBe(0)
		kind, content = nav:Next()
		expect(kind).toBe("iden")
		expect(content).toBe("abc ")
	end)
end)

-- The scan spy proves a hotswap resumed partway through the source instead
-- of rescanning, without reading the navigator's internals.
const navigatorWithScanSpy = Spies.navigatorWithScanSpy

--[[
	Scans oldSource through a navigator, hotswaps it to newSource, and
	asserts the resulting token stream matches a fresh scan of newSource
	exactly. preScanCount controls how many tokens are read before the swap,
	with nil meaning a full drain. When expectReuse is true it also asserts
	that the post swap scan resumed past the first byte, which is what cached
	tokens surviving looks like from outside, rather than the full rescan
	fallback running.
]]
const function expectHotswapMatchesFresh(
	oldSource: string,
	newSource: string,
	expectReuse: boolean?,
	preScanCount: number?
)
	const swapped, scanStarts = navigatorWithScanSpy()
	swapped:SetSource(oldSource)
	if preScanCount == nil then
		drain(swapped)
	else
		for _ = 1, preScanCount do
			swapped:Next()
		end
	end

	swapped:HotswapSource(newSource)

	const fresh = Lexer.navigator()
	fresh:SetSource(newSource)

	const swappedKinds, swappedContents = drain(swapped)
	const freshKinds, freshContents = drain(fresh)
	expect(swappedContents).toEqual(freshContents)
	expect(swappedKinds).toEqual(freshKinds)

	if expectReuse then
		expect(#scanStarts).toBe(2)
		expect(scanStarts[2] > 1).toBe(true)
	end
end

describe("hotswap reuse", function()
	it("keeps cached tokens when the edit is near the end", function()
		const body = string.rep("local x = math.floor(y) + 1\n", 30)
		expectHotswapMatchesFresh(body .. "print(1)", body .. "print(2)", true)
	end)

	it("re-decides a colon whose lookahead crossed the edit", function()
		-- In the old source the colon reads as a method access because call
		-- arguments follow the name. The edit deletes them, which turns the
		-- same colon into a type annotation, so reuse must stop before the
		-- colon rather than trust tokens decided by bytes that changed.
		expectHotswapMatchesFresh('local a = 1\nlocal r = obj:member ("x")', "local a = 1\nlocal r = obj:member ")
	end)

	it("reuses tokens inside an edited table literal", function()
		const head = "local config = {\n" .. string.rep("\tenabled = true,\n\tcount = math.max(1, 2),\n", 12)
		expectHotswapMatchesFresh(head .. '\tlabel = "old",\n}', head .. '\tlabel = "new",\n}', true)
	end)

	it("rescans an edited long string", function()
		const head = "local a = 1\nlocal s = [[line one\nline two\n"
		expectHotswapMatchesFresh(head .. "old]]\nprint(s)", head .. "new tail]]\nprint(s)")
	end)

	it("rescans an edited long comment", function()
		const head = "local a = 1\n--[==[ note\n"
		expectHotswapMatchesFresh(head .. "old ]==]\nprint(1)", head .. "new ]==]\nprint(1)")
	end)

	it("rescans an interpolated string edited inside a hole", function()
		const head = "local a = 1\nlocal m = `sum {math.max(1, "
		expectHotswapMatchesFresh(head .. "2)} done`", head .. "30)} done`")
	end)

	it("re-reads a lookahead that skipped a comment past the edit", function()
		-- The colon lookahead skips the comment and then peeks one byte past
		-- the lone dash to rule out a second comment. The edit turns that
		-- byte into a dash, which flips the annotation decision, so reuse
		-- must not trust a snapshot whose watermark missed the peek.
		expectHotswapMatchesFresh("o: --a\n-5\nz", "o: --a\n--\nz")
	end)

	it("re-reads a lookahead that ran into the end of the source", function()
		-- An unfinished comment at the end hides whatever follows it, so each
		-- lookahead's answer here depended on the source ending where it did.
		-- Appending text finishes the comment and exposes call arguments, an
		-- annotation, a union member, or an assignment, so reuse must not
		-- trust a decision the old end made.
		expectHotswapMatchesFresh("x = f --[[ c", "x = f --[[ c]](x)")
		expectHotswapMatchesFresh('game:GetService("X"): --[[\nnote ', 'game:GetService("X"): --[[\nnote ]]tr')
		expectHotswapMatchesFresh("x = y :: number\n-- c", "x = y :: number\n-- c\n| string")
		expectHotswapMatchesFresh("type --[[ c", "type --[[ c ]] = 1")
	end)

	it("matches a fresh scan at every keystroke typed past an unfinished comment", function()
		-- Every keystroke hotswaps the same navigator, so a watermark that
		-- missed the end of the source would ride along on the kept token and
		-- vouch for it again on each later swap.
		const keystrokes = { "x = f --[[ c", "x = f --[[ c]", "x = f --[[ c]]", "x = f --[[ c]](" }
		const nav = Lexer.navigator()
		nav:SetSource(keystrokes[1])
		drain(nav)
		for step = 2, #keystrokes do
			nav:HotswapSource(keystrokes[step])
			const fresh = Lexer.navigator()
			fresh:SetSource(keystrokes[step])

			const swappedKinds, swappedContents = drain(nav)
			const freshKinds, freshContents = drain(fresh)
			expect(swappedContents).toEqual(freshContents)
			expect(swappedKinds).toEqual(freshKinds)
		end
	end)

	it("restores the open bracket kinds across the resume seam", function()
		const body = string.rep("local x = math.floor(y) + 1\n", 30)
		expectHotswapMatchesFresh(
			"pcall(function()\n" .. body .. "a, pri",
			"pcall(function()\n" .. body .. "a, print = 1, 2 end)",
			true
		)
		expectHotswapMatchesFresh("local t = {\n" .. body .. "pri", "local t = {\n" .. body .. "print = 1 }", true)
		expectHotswapMatchesFresh(
			"local t = { function()\n" .. body .. "a, pri",
			"local t = { function()\n" .. body .. "a, print = 1, 2 end }",
			true
		)
		expectHotswapMatchesFresh(
			"local t = { function()\n" .. body .. "end,\npri",
			"local t = { function()\n" .. body .. "end,\nprint = 1 }",
			true
		)
	end)

	it("rescans an if-expression the edit extended", function()
		const body = string.rep("local x = math.floor(y) + 1\n", 30)
		expectHotswapMatchesFresh(body .. "local w = if a then 1 else", body .. "local w = if a then 1 else type", true)
	end)

	it("sees through a comment right before the resume seam", function()
		const body = string.rep("local x = math.floor(y) + 1\n", 30)
		expectHotswapMatchesFresh(body .. "local --[[c]] pri", body .. "local --[[c]] print = 1", true)
		expectHotswapMatchesFresh(body .. "local t = math --[[c]] .", body .. "local t = math --[[c]] .floor", true)
	end)

	it("rescans a parameter list the edit extended", function()
		const body = string.rep("local x = math.floor(y) + 1\n", 30)
		expectHotswapMatchesFresh(body .. "local function f(a, ", body .. "local function f(a, print) end", true)
	end)

	it("rescans an alias head the edit extended", function()
		const body = string.rep("local x = math.floor(y) + 1\n", 30)
		expectHotswapMatchesFresh(body .. "type ", body .. "type type", true)
		expectHotswapMatchesFresh(body .. "type Keys = keyof<Point>\n", body .. "type Keys = keyof<Point>\ntype", true)
		expectHotswapMatchesFresh(
			body .. "type Keys = keyof<Point>\ntype T = number",
			body .. "type Keys = keyof<Point> \ntype T = number",
			true
		)
	end)

	it("rescans a local statement the edit extended", function()
		const body = string.rep("local x = math.floor(y) + 1\n", 30)
		expectHotswapMatchesFresh(body .. "local a, ", body .. "local a, print = 1, 2", true)
	end)

	it("rescans a declaration name path the edit extended", function()
		const body = string.rep("local x = math.floor(y) + 1\n", 30)
		expectHotswapMatchesFresh(body .. "function Foo:bar", body .. "function Foo:bar<T>() end", true)
	end)

	it("keeps member context across the resume seam", function()
		-- The resume lands right after the dot, so the property check reads
		-- the dot from the seeded history.
		const body = string.rep("local x = math.floor(y) + 1\n", 30)
		expectHotswapMatchesFresh(body .. "local k = t.fiel", body .. "local k = t.field", true)
	end)

	it("recolors a property that becomes a call", function()
		const body = string.rep("local x = math.floor(y) + 1\n", 30)
		expectHotswapMatchesFresh(body .. "t.field", body .. "t.field()", true)
	end)

	it("handles a whitespace only edit at the boundary", function()
		expectHotswapMatchesFresh("local a = 1\nlocal b = 2", "local a = 1\nlocal b  = 2")
	end)

	it("handles a changed long bracket level", function()
		expectHotswapMatchesFresh("local a = 1\nlocal s = [[text]]", "local a = 1\nlocal s = [=[text]=]")
	end)

	it("handles a shorter source that cuts a token in half", function()
		const head = "local x = math.floor(1.5)\n"
		expectHotswapMatchesFresh(head .. "local name = 123", head .. "local na")
	end)

	it("reports how many bytes of the source the kept tokens cover", function()
		const body = string.rep("local x = math.floor(y) + 1\n", 30)
		const nav = Lexer.navigator()
		nav:SetSource(body .. "print(1)")
		drain(nav)

		-- The edit only touches the digit, so the kept tokens reach into the
		-- final line while stopping short of the changed byte at #body + 7.
		const reused = nav:HotswapSource(body .. "print(2)")
		expect(reused >= #body).toBe(true)
		expect(reused <= #body + 6).toBe(true)

		-- An identical swap covers everything and an unrelated source, which
		-- falls back to a full rescan, covers nothing.
		drain(nav)
		expect(nav:HotswapSource(body .. "print(2)")).toBe(#body + 8)
		expect(nav:HotswapSource("nothing shared at the front")).toBe(0)
	end)

	it("keeps everything when hotswapped to an identical source", function()
		const source = string.rep("local x = math.floor(1.5)\n", 5)
		const nav, scanStarts = navigatorWithScanSpy()
		nav:SetSource(source)
		drain(nav)

		nav:HotswapSource(source)

		const kind, content = nav:Next()
		expect(kind).toBe("keyword")
		expect(content).toBe("local ")

		-- The identical swap keeps the whole cache, so the only scan that
		-- ever started is the one SetSource ran.
		expect(#scanStarts).toBe(1)
	end)

	it("hotswaps before anything was scanned", function()
		expectHotswapMatchesFresh("local x = 1", "local y = 2", nil, 0)
	end)

	it("hotswaps after a partial scan", function()
		const body = string.rep("local x = 1\n", 10)
		expectHotswapMatchesFresh(body .. "print(1)", body .. "print(2)", nil, 6)
	end)

	it("peeks in both directions after a hotswap", function()
		const body = string.rep("local x = 1\n", 10)
		const nav = Lexer.navigator()
		nav:SetSource(body .. "print(1)")
		drain(nav)
		nav:HotswapSource(body .. "print(2)")
		nav:Next()
		nav:Next()

		const fresh = Lexer.navigator()
		fresh:SetSource(body .. "print(2)")
		fresh:Next()
		fresh:Next()

		local navKind, navContent = nav:Peek(1)
		local freshKind, freshContent = fresh:Peek(1)
		expect(navKind).toBe(freshKind)
		expect(navContent).toBe(freshContent)

		navKind, navContent = nav:Peek(-1)
		freshKind, freshContent = fresh:Peek(-1)
		expect(navKind).toBe(freshKind)
		expect(navContent).toBe(freshContent)
	end)
end)

--[[
	Builds a navigator whose scans count every token they produce, so a test
	can tell rejoined tokens, which no scan produced, from rescanned ones.
]]
const function navigatorWithTokenCount(): (any, { count: number })
	const counter = { count = 0 }
	const nav = Navigator.new(function(src: string, startIndex: number?, seed: any)
		const iterate = Lexer.scanRestartable(src, startIndex, seed)
		return function()
			const kind, content, brackets, watermark = iterate()
			if kind ~= nil then
				counter.count += 1
			end
			return kind, content, brackets, watermark
		end
	end)
	return nav, counter
end

--[[
	Asserts the navigator's whole cache matches what a fresh scan of its
	source caches. Kinds, contents, end offsets, and snapshot brackets must
	match exactly. A rejoined watermark may only err on the high side, since
	it is an upper bound on what the scan read, and it must exist exactly
	where the fresh scan has one.
]]
const function expectCacheMatchesFresh(nav: any)
	drain(nav)
	const fresh = Lexer.navigator()
	fresh:SetSource(nav.source)
	drain(fresh)
	-- The comparison runs in plain code and reports the first mismatch,
	-- since an expectation per token would dominate long fuzz runs.
	local mismatch: string? = nil
	if nav.realIndex ~= fresh.realIndex then
		mismatch = `token count {nav.realIndex} vs {fresh.realIndex}`
	end
	for tokenIndex = 1, fresh.realIndex do
		if mismatch ~= nil then
			break
		end
		const watermark = nav.restartWatermarks[tokenIndex]
		const freshWatermark = fresh.restartWatermarks[tokenIndex]
		if nav.tokenKinds[tokenIndex] ~= fresh.tokenKinds[tokenIndex] then
			mismatch = `kind of token {tokenIndex}`
		elseif nav.tokenContents[tokenIndex] ~= fresh.tokenContents[tokenIndex] then
			mismatch = `content of token {tokenIndex}`
		elseif nav.endOffsets[tokenIndex] ~= fresh.endOffsets[tokenIndex] then
			mismatch = `end offset of token {tokenIndex}`
		elseif nav.restartBrackets[tokenIndex] ~= fresh.restartBrackets[tokenIndex] then
			mismatch = `snapshot brackets of token {tokenIndex}`
		elseif (watermark == 0) ~= (freshWatermark == 0) or watermark < freshWatermark then
			mismatch = `watermark of token {tokenIndex}: {watermark} vs {freshWatermark}`
		end
	end
	if mismatch ~= nil then
		mismatch ..= ` in source:\n{nav.source}`
	end
	expect(mismatch).toBe(nil)
end

describe("hotswap rejoin", function()
	const BODY = string.rep("local value = math.floor(input * 2) -- note\nprint(`{value} done`)\n", 40)

	it("rejoins the cached tail after a head edit instead of rescanning it", function()
		const nav, counter = navigatorWithTokenCount()
		nav:SetSource("local head = 1\n" .. BODY)
		drain(nav)
		const total = counter.count

		counter.count = 0
		expect(nav:HotswapSource("local head = 2\n" .. BODY)).toBe(0)
		const rejoinStart = nav:RejoinTail()
		expect(rejoinStart ~= nil).toBe(true)
		expect(rejoinStart > 14).toBe(true)
		expect(counter.count < 20).toBe(true)
		expect(total > 500).toBe(true)

		expectCacheMatchesFresh(nav)
		expect(counter.count < 20).toBe(true)
	end)

	it("rejoins after an edit that adds and removes lines in the middle", function()
		const half = math.floor(#BODY / 2)
		const added = string.sub(BODY, 1, half) .. "\nlocal extra = {\n\t1,\n}\n" .. string.sub(BODY, half + 1)
		const nav, counter = navigatorWithTokenCount()
		nav:SetSource(BODY)
		drain(nav)

		counter.count = 0
		nav:HotswapSource(added)
		expect(nav:RejoinTail() ~= nil).toBe(true)
		expect(counter.count < 40).toBe(true)
		expectCacheMatchesFresh(nav)

		counter.count = 0
		nav:HotswapSource(BODY)
		expect(nav:RejoinTail() ~= nil).toBe(true)
		expect(counter.count < 40).toBe(true)
		expectCacheMatchesFresh(nav)
	end)

	it("does not rejoin when the edit changes how the rest of the source lexes", function()
		const nav = Lexer.navigator()
		nav:SetSource("local a = 1\n" .. BODY)
		drain(nav)

		-- An unfinished long comment swallows the rest of the source.
		nav:HotswapSource("--[[ local a = 1\n" .. BODY)
		expect(nav:RejoinTail()).toBe(nil)
		expectCacheMatchesFresh(nav)
	end)

	it("reports no rejoin for an identical swap or a swap with no shared tail", function()
		const nav = Lexer.navigator()
		nav:SetSource(BODY)
		drain(nav)
		nav:HotswapSource(BODY)
		expect(nav:RejoinTail()).toBe(nil)

		nav:HotswapSource(BODY .. "print(1)")
		expect(nav:RejoinTail()).toBe(nil)
		expectCacheMatchesFresh(nav)
	end)

	it("carries on the previous scan when it had not finished", function()
		const nav = Lexer.navigator()
		nav:SetSource("local head = 1\n" .. BODY)
		for _ = 1, 40 do
			nav:Next()
		end
		nav:HotswapSource("local head = 22\n" .. BODY)
		expect(nav:RejoinTail() ~= nil).toBe(true)
		expectCacheMatchesFresh(nav)
	end)

	it("matches a fresh scan across a long run of random edits", function()
		const random = Random.new(1729)
		const pieces = {
			"\n",
			"x",
			" ",
			"local y = 1\n",
			"--[[",
			"]]",
			"--",
			'"',
			"'",
			"`",
			"{",
			"}",
			"(",
			")",
			":",
			"::",
			"type T = ",
			"function f(a: number)\n",
			"end\n",
			"if a then b else c\n",
			"[[",
			"[=[",
			"\\",
			"<T>",
			"->",
			",",
			"=",
			".",
		}
		const base = string.rep(
			"export type Entry<T> = { name: string, tags: { T } }\n"
				.. "local function scoreFor(entry: Entry<number>): number\n"
				.. "\treturn math.max(entry.score or 0, 1_000) -- [[ c ]]\n"
				.. "end\n"
				.. "local message = `{greeting} at {os.clock()}` .. [[raw\ntext]]\n"
				.. "local t = { type = 1, print, read = function() return 1 end }\n",
			6
		)

		for _, preScan in { -1, 0, 25 } do
			const nav = Lexer.navigator()
			local source = base
			nav:SetSource(source)
			drain(nav)
			for _ = 1, 60 do
				const at = random:NextInteger(1, #source + 1)
				if random:NextNumber() < 0.6 then
					const piece = pieces[random:NextInteger(1, #pieces)]
					source = string.sub(source, 1, at - 1) .. piece .. string.sub(source, at)
				else
					const finish = math.min(#source, at + random:NextInteger(0, 12))
					source = string.sub(source, 1, at - 1) .. string.sub(source, finish + 1)
				end
				nav:HotswapSource(source)
				if preScan >= 0 then
					-- A partial read leaves the scan unfinished, so the next
					-- swap's tail carries a live iterator.
					for _ = 1, preScan do
						nav:Next()
					end
				else
					expectCacheMatchesFresh(nav)
				end
			end
			expectCacheMatchesFresh(nav)
		end
	end)
end)

describe("language tables", function()
	it("exposes keywords, builtins, and libraries", function()
		expect(Lexer.language).toBeDefined()
		expect(Lexer.language.keyword["local"]).toBe("keyword")
		expect(Lexer.language.keyword["true"]).toBe("bool")
		expect(Lexer.language.keyword["nil"]).toBe("nil")
		expect(Lexer.language.builtin["typeof"]).toBe("function")
		expect(Lexer.language.builtin["print"]).toBe("function")
		expect(Lexer.language.builtin["buffer"]).toBe("table")
		expect(Lexer.language.builtin["vector"]).toBe("table")
		expect(Lexer.language.libraries.math.floor).toBe("function")
		expect(Lexer.language.libraries.string.rep).toBe("function")
		expect(Lexer.language.libraries.vector.create).toBe("function")
	end)
end)

describe("common prefix and suffix", function()
	--[[
		Measures the shared prefix one byte at a time, as the ground truth the
		chunked measurement must agree with.
	]]
	const function naivePrefix(a: string, b: string): number
		const limit = math.min(#a, #b)
		local matched = 0
		while matched < limit and string.byte(a, matched + 1) == string.byte(b, matched + 1) do
			matched += 1
		end
		return matched
	end

	--[[
		Measures the shared suffix one byte at a time, kept clear of the given
		prefix length the same way the chunked measurement is.
	]]
	const function naiveSuffix(a: string, b: string, prefixLength: number): number
		const limit = math.min(#a, #b) - prefixLength
		local matched = 0
		while matched < limit and string.byte(a, #a - matched) == string.byte(b, #b - matched) do
			matched += 1
		end
		return matched
	end

	-- Offsets that straddle every chunk size the measurements step by, so a
	-- difference lands on, just before, and just after each chunk boundary.
	const BOUNDARIES = { 0, 1, 2, 15, 16, 17, 255, 256, 257, 4095, 4096, 4097, 4111, 4112, 4352, 8191, 8192, 8193 }

	--[[
		Builds a body of the given length whose bytes vary, so a misaligned
		comparison cannot pass by accident.
	]]
	const function body(length: number): string
		const unit = "local value = math.floor(input * 2) -- note\n"
		return string.sub(string.rep(unit, length // #unit + 1), 1, length)
	end

	it("finds the exact split around every chunk boundary", function()
		for _, length in { 0, 1, 17, 300, 4100, 9000 } do
			const base = body(length)
			for _, at in BOUNDARIES do
				if at < length then
					const changed = string.sub(base, 1, at) .. "#" .. string.sub(base, at + 2)
					expect(Navigator.commonPrefixLength(base, changed)).toBe(naivePrefix(base, changed))
					expect(Navigator.commonPrefixLength(base, changed)).toBe(at)
					const prefix = Navigator.commonPrefixLength(base, changed)
					expect(Navigator.commonSuffixLength(base, changed, prefix)).toBe(naiveSuffix(base, changed, prefix))
				end
			end
			-- Identical strings and strict prefixes share everything up to
			-- the shorter length.
			expect(Navigator.commonPrefixLength(base, base)).toBe(length)
			expect(Navigator.commonPrefixLength(base, base .. "x")).toBe(length)
		end
	end)

	it("finds the exact suffix around every chunk boundary from the end", function()
		for _, length in { 1, 17, 300, 4100, 9000 } do
			const base = body(length)
			for _, fromEnd in BOUNDARIES do
				if fromEnd < length then
					const at = length - fromEnd
					const changed = string.sub(base, 1, at - 1) .. "#" .. string.sub(base, at + 1)
					expect(Navigator.commonSuffixLength(base, changed, 0)).toBe(naiveSuffix(base, changed, 0))
					expect(Navigator.commonSuffixLength(base, changed, 0)).toBe(fromEnd)
				end
			end
		end
	end)

	it("keeps the suffix clear of the shared prefix", function()
		-- An insertion into a run of identical bytes matches on both sides,
		-- so only the prefix clearance stops the suffix from overlapping it.
		for _, length in { 16, 256, 4096, 5000 } do
			const run = string.rep("a", length)
			for _, insertAt in { 0, 1, length // 2, length } do
				const inserted = string.sub(run, 1, insertAt) .. "a" .. string.sub(run, insertAt + 1)
				const prefix = Navigator.commonPrefixLength(run, inserted)
				expect(prefix).toBe(length)
				expect(Navigator.commonSuffixLength(run, inserted, prefix)).toBe(naiveSuffix(run, inserted, prefix))
				expect(Navigator.commonSuffixLength(run, inserted, prefix)).toBe(0)
			end
		end
	end)

	it("agrees with byte walks on random long edits", function()
		const random = Random.new(4096)
		for _ = 1, 200 do
			const base = body(random:NextInteger(0, 12000))
			const first = random:NextInteger(1, #base + 1)
			const removed = random:NextInteger(0, 40)
			const inserted = string.rep("x", random:NextInteger(0, 40))
			const changed = string.sub(base, 1, first - 1) .. inserted .. string.sub(base, first + removed)
			const prefix = Navigator.commonPrefixLength(base, changed)
			expect(prefix).toBe(naivePrefix(base, changed))
			expect(Navigator.commonSuffixLength(base, changed, prefix)).toBe(naiveSuffix(base, changed, prefix))
		end
	end)
end)
