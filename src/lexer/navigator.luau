--!strict
--!optimize 2

--[[
	A token navigator supporting non-sequential reads over a source, caching
	scanned tokens so earlier ones can be revisited. The lexer's scan function
	arrives through Navigator.new, which keeps this module from requiring its
	parent and forming a cycle. When the scan function reports restart
	snapshots, HotswapSource keeps every cached token the edit provably left
	untouched and resumes scanning from there instead of re-lexing everything.
	The tokens after the edit are kept aside too, and the resumed scan rejoins
	them as soon as it reaches a point where its state provably matches the
	state the previous scan had at the same spot in the unchanged tail.
]]

-- The scanner state a resumed scan needs beyond its start position. The
-- open brackets come from a restart snapshot and the previous token contents
-- come back out of the token cache.
export type ScanSeed = {
	brackets: string,
	previous1: string,
	previous2: string,
	previous3: string,
}

type ScanIterator = () -> (string?, string, string?, number?)

type ScanFunction = (src: string, startIndex: number?, seed: ScanSeed?) -> ScanIterator

-- The previous source's cached tokens past the edit, held while the resumed
-- scan looks for a point to rejoin them. Old tokens up to keptCount are the
-- ones the cache kept, and old tokens keptCount + 1 through last stay right
-- where they were in the cache's own arrays, past the tokens the resumed
-- scan has appended so far. Before an append overwrites one of them, a run
-- of them starting there is copied into the stash arrays, which hold old
-- token k at index k - keptCount. Old tokens keptCount + 1 through
-- stashedThrough are in the stash, which always reaches at least as far as
-- the cache does, and the rest are untouched where they always were. The
-- end offsets and watermarks are in the previous source's byte positions.
type Tail = {
	stashKinds: { string },
	stashContents: { string },
	stashEndOffsets: { number },
	stashBrackets: { string },
	stashWatermarks: { number },
	stashedThrough: number,
	keptCount: number,
	last: number,
	-- How far every byte of the shared suffix moved, new position minus old.
	byteShift: number,
	-- The first byte of the shared suffix in the current source. A rejoin
	-- point has to lie inside it, since only there does the rest of the
	-- current source match the rest of the previous one.
	suffixStart: number,
	-- The next old token whose end could match a new token's end.
	cursor: number,
	-- The previous scan's iterator when it had not finished, which carries
	-- on past the cached tokens after a rejoin, along with the watermark
	-- adjustment its own tokens were already getting.
	iterator: ScanIterator?,
	iteratorShift: number,
	iteratorFloor: number,
}

-- How many bytes the common prefix and suffix measurements compare at a
-- time, coarsest first. Each tier walks whole chunks until one differs, and
-- the next tier refines inside that chunk, before single bytes pin down the
-- exact split. Every chunk comparison builds two substrings, so a long
-- shared run costs few of them while the final byte walk stays short.
const PREFIX_CHUNKS = table.freeze({ 4096, 256, 16 })

-- How many lexemes the scanner's history holds, which is how many tokens
-- a rejoin compares on each side.
const HISTORY_LENGTH = 3

-- How many old tokens the first copy into a tail's stash takes. A resumed
-- scan usually rejoins within a few tokens, so this one copy is all most
-- edits pay. Each later copy takes as many as the stash already holds, so a
-- scan that never rejoins still copies each old token about once.
const STASH_CHUNK = 64

const Navigator = {}

--[[
	Measures the longest shared byte prefix of two strings. Whole chunks
	compare first so large untouched heads go quickly, each finer tier
	narrows in on the first chunk that differs, and the last few bytes walk
	one at a time to the exact split point.
]]
function Navigator.commonPrefixLength(a: string, b: string): number
	const limit = math.min(#a, #b)
	local matched = 0
	for _, chunk in PREFIX_CHUNKS do
		while
			matched + chunk <= limit
			and string.sub(a, matched + 1, matched + chunk) == string.sub(b, matched + 1, matched + chunk)
		do
			matched += chunk
		end
	end
	while matched < limit and string.byte(a, matched + 1) == string.byte(b, matched + 1) do
		matched += 1
	end
	return matched
end

--[[
	Measures the longest shared byte suffix of two strings that stays clear
	of their shared prefix of the given length, so the prefix, the changed
	middles, and the suffix always partition both strings. Chunks compare
	from the end first, the same way the prefix measurement works.
]]
function Navigator.commonSuffixLength(a: string, b: string, prefixLength: number): number
	const lengthA, lengthB = #a, #b
	const limit = math.min(lengthA, lengthB) - prefixLength
	local matched = 0
	for _, chunk in PREFIX_CHUNKS do
		while
			matched + chunk <= limit
			and string.sub(a, lengthA - matched - chunk + 1, lengthA - matched)
				== string.sub(b, lengthB - matched - chunk + 1, lengthB - matched)
		do
			matched += chunk
		end
	end
	while matched < limit and string.byte(a, lengthA - matched) == string.byte(b, lengthB - matched) do
		matched += 1
	end
	return matched
end

const commonPrefixLength = Navigator.commonPrefixLength
const commonSuffixLength = Navigator.commonSuffixLength

--[[
	Builds a navigator that reads tokens through the given scan function.
	Every method except Destroy closes over nav instead of reading through
	self because the new solver types self generically there, which blocks
	compound assignment, widens the token cache, and rejects internal calls
	between methods. The ignored parameter keeps them callable as methods
	alongside the rest.
]]
function Navigator.new(scan: ScanFunction)
	const nav = {
		source = "",

		realIndex = 0,
		userIndex = 0,
		-- The token iterator of the scan in progress, or nil once it ran out.
		scanIterator = nil :: ScanIterator?,
		-- An iterator carrying on the previous source's scan after a rejoin
		-- reports watermarks in that source's byte positions, so the cache
		-- shifts each real watermark by watermarkShift and raises it to at
		-- least watermarkFloor. A fresh scan leaves both at zero.
		watermarkShift = 0,
		watermarkFloor = 0,

		-- Token storage and restart bookkeeping live in parallel flat
		-- arrays so appending a token allocates no per token table and the
		-- cache stays cheap for the garbage collector to trace. tokenKinds
		-- and tokenContents hold each token's two halves. endOffsets holds
		-- each token's cumulative byte length, so endOffsets[k] + 1 is
		-- where the token after k starts. restartBrackets holds the open
		-- brackets right after a token, innermost last, and
		-- restartWatermarks the furthest byte the scan had read by that
		-- point, lookahead included. Tokens the scan cannot resume after
		-- store an empty string and zero, and since a real
		-- watermark always covers at least the first token plus its peek
		-- slack, a zero watermark alone marks the absent snapshot.
		tokenKinds = table.create(50) :: { string },
		tokenContents = table.create(50) :: { string },
		endOffsets = table.create(50) :: { number },
		restartBrackets = table.create(50) :: { string },
		restartWatermarks = table.create(50) :: { number },

		-- The previous source's tokens past the latest edit, while the
		-- resumed scan has neither rejoined them nor finished.
		tail = nil :: Tail?,
		-- The byte of the current source where tokens rejoined from the
		-- previous source begin, or nil while the latest hotswap has not
		-- rejoined any.
		rejoinStart = nil :: number?,
	}

	--[[
		Reads one field of a token from the previous source, given the cache
		array that holds the field and the matching stash array. Tokens up to
		the kept count are shared with the current cache, tokens the resumed
		scan has overwritten sit in the stash, and the rest have not moved.
	]]
	const function oldEntry<T>(tail: Tail, array: { T }, stash: { T }, oldIndex: number): T
		if oldIndex > tail.keptCount and oldIndex <= tail.stashedThrough then
			return stash[oldIndex - tail.keptCount]
		end
		return array[oldIndex]
	end

	--[[
		Copies a run of old tokens starting at firstIndex, which the cache is
		about to overwrite, into the tail's stash. Copies run in bulk, and
		each takes at least as many tokens as the stash holds so far, so the
		appends that follow only compare their index against the stash end.
	]]
	const function stashAhead(tail: Tail, firstIndex: number)
		const keptCount = tail.keptCount
		const count = math.max(STASH_CHUNK, firstIndex - 1 - keptCount)
		const through = math.min(firstIndex + count - 1, tail.last)
		const at = firstIndex - keptCount
		table.move(nav.tokenKinds, firstIndex, through, at, tail.stashKinds)
		table.move(nav.tokenContents, firstIndex, through, at, tail.stashContents)
		table.move(nav.endOffsets, firstIndex, through, at, tail.stashEndOffsets)
		table.move(nav.restartBrackets, firstIndex, through, at, tail.stashBrackets)
		table.move(nav.restartWatermarks, firstIndex, through, at, tail.stashWatermarks)
		tail.stashedThrough = through
	end

	--[[
		Reads the kind and content of a token from the previous source.
	]]
	const function oldToken(tail: Tail, oldIndex: number): (string, string)
		return oldEntry(tail, nav.tokenKinds, tail.stashKinds, oldIndex),
			oldEntry(tail, nav.tokenContents, tail.stashContents, oldIndex)
	end

	--[[
		Decides whether the previous scan's lexeme history after old token
		oldIndex equals the current scan's history after token newIndex. The
		scanner's history skips comments, so both walks do too, and contents
		compare whole, which is stricter than the lexemes the scanner keeps.
	]]
	const function historyMatches(tail: Tail, newIndex: number, oldIndex: number): boolean
		const kinds = nav.tokenKinds
		const contents = nav.tokenContents
		local newCursor, oldCursor = newIndex, oldIndex
		for _ = 1, HISTORY_LENGTH do
			while newCursor > 0 and kinds[newCursor] == "comment" do
				newCursor -= 1
			end
			local oldKind, oldContent = "", ""
			while oldCursor > 0 do
				oldKind, oldContent = oldToken(tail, oldCursor)
				if oldKind ~= "comment" then
					break
				end
				oldCursor -= 1
			end
			if newCursor == 0 or oldCursor == 0 then
				return newCursor == oldCursor
			end
			if contents[newCursor] ~= oldContent then
				return false
			end
			newCursor -= 1
			oldCursor -= 1
		end
		return true
	end

	--[[
		Removes the cache entries from lastIndex down to firstIndex.
	]]
	const function clearEntries(firstIndex: number, lastIndex: number)
		for stale = lastIndex, firstIndex, -1 do
			nav.tokenKinds[stale] = nil
			nav.tokenContents[stale] = nil
			nav.endOffsets[stale] = nil
			nav.restartBrackets[stale] = nil
			nav.restartWatermarks[stale] = nil
		end
	end

	--[[
		Drops the pending tail without rejoining it. Its old tokens past the
		scan's reach still sit in the cache's arrays, so they clear out with
		it, and every entry past the scanned tokens is gone again.
	]]
	const function dropTail()
		const tail = nav.tail
		if tail == nil then
			return
		end
		nav.tail = nil
		clearEntries(nav.realIndex + 1, tail.last)
	end

	--[[
		Moves the old tokens after old token boundary within one cache array
		so they sit right after the cache's tokens. Those past the stash
		never moved, so they slide over in one move first, and the stashed
		ones then copy into the gap the slide left, which comes after every
		token the cache holds and so after every overwritten one. An edit
		that left fewer tokens than it replaced leaves stale entries past
		the new end, which must not outlive the move.
	]]
	const function rejoinArray<T>(array: { T }, stash: { T }, tail: Tail, boundary: number)
		const tokenIndex = nav.realIndex
		const last = tail.last
		const keptCount = tail.keptCount
		const stashedThrough = tail.stashedThrough
		const slideFrom = math.max(boundary, stashedThrough) + 1
		if slideFrom <= last and tokenIndex ~= boundary then
			table.move(array, slideFrom, last, slideFrom + tokenIndex - boundary)
		end
		if boundary < stashedThrough then
			table.move(stash, boundary + 1 - keptCount, stashedThrough - keptCount, tokenIndex + 1, array)
		end
		for stale = last, tokenIndex + last - boundary + 1, -1 do
			array[stale] = nil
		end
	end

	--[[
		Appends the tail's tokens after old token boundary onto the cache,
		moved into the current source's byte positions, and hands the rest
		of the stream to the previous scan's iterator if it had one. The
		watermarks also rise to at least the watermark the current scan
		reached at the boundary, since the state there came from what the
		current scan read, which can reach further than the previous scan
		did before the same point. The old tokens never left the cache's
		arrays apart from the few in the stash, so the rejoin moves them in
		bulk and only their offsets need a pass.
	]]
	const function rejoin(tail: Tail, boundary: number, boundaryWatermark: number)
		local tokenIndex = nav.realIndex
		if boundary < tail.last then
			const finalIndex = tokenIndex + tail.last - boundary
			rejoinArray(nav.tokenKinds, tail.stashKinds, tail, boundary)
			rejoinArray(nav.tokenContents, tail.stashContents, tail, boundary)
			rejoinArray(nav.restartBrackets, tail.stashBrackets, tail, boundary)
			rejoinArray(nav.endOffsets, tail.stashEndOffsets, tail, boundary)
			rejoinArray(nav.restartWatermarks, tail.stashWatermarks, tail, boundary)
			const endOffsets = nav.endOffsets
			const restartWatermarks = nav.restartWatermarks
			const byteShift = tail.byteShift
			for movedIndex = tokenIndex + 1, finalIndex do
				endOffsets[movedIndex] += byteShift
				const watermark = restartWatermarks[movedIndex]
				if watermark ~= 0 then
					restartWatermarks[movedIndex] = math.max(watermark + byteShift, boundaryWatermark)
				end
			end
			tokenIndex = finalIndex
		else
			-- Nothing follows the boundary, but entries the scan has not
			-- reached yet must still go.
			clearEntries(tokenIndex + 1, tail.last)
		end
		nav.rejoinStart = nav.endOffsets[nav.realIndex] + 1
		nav.realIndex = tokenIndex
		nav.scanIterator = tail.iterator
		nav.watermarkShift = tail.iteratorShift + tail.byteShift
		nav.watermarkFloor = math.max(tail.iteratorFloor + tail.byteShift, boundaryWatermark)
		nav.tail = nil
	end

	--[[
		Checks whether the scan can rejoin the tail right after the token
		just appended at tokenIndex, which ends where a restart snapshot with
		the given brackets and watermark applies, and rejoins if so. The
		rejoin needs an old token ending at the same spot of the shared
		suffix with an identical snapshot and identical lexeme history, which
		is exactly the scanner state a resumed scan rebuilds from, so every
		token after it would come out of a rescan unchanged.
	]]
	const function tryRejoin(tail: Tail, tokenIndex: number, brackets: string, watermark: number)
		const endOffsets = nav.endOffsets
		const newEnd = endOffsets[tokenIndex]
		if newEnd + 1 < tail.suffixStart then
			return
		end
		const oldEnd = newEnd - tail.byteShift
		-- This runs for every token the resumed scan appends, so the reads
		-- of old tokens inline the stash lookup rather than calling
		-- oldEntry.
		const keptCount = tail.keptCount
		const stashedThrough = tail.stashedThrough
		const last = tail.last
		const stashEndOffsets = tail.stashEndOffsets
		local cursor = tail.cursor
		while cursor <= last do
			const cursorEnd = if cursor > keptCount and cursor <= stashedThrough
				then stashEndOffsets[cursor - keptCount]
				else endOffsets[cursor]
			if cursorEnd >= oldEnd then
				break
			end
			cursor += 1
		end
		tail.cursor = cursor
		if cursor > last then
			-- The scan moved past every cached old token, so nothing is
			-- left to rejoin.
			dropTail()
			return
		end
		const stashed = cursor > keptCount and cursor <= stashedThrough
		const at = cursor - keptCount
		if (if stashed then stashEndOffsets[at] else endOffsets[cursor]) ~= oldEnd then
			return
		end
		if (if stashed then tail.stashWatermarks[at] else nav.restartWatermarks[cursor]) == 0 then
			return
		end
		if
			(if stashed then tail.stashBrackets[at] else nav.restartBrackets[cursor]) == brackets
			and historyMatches(tail, tokenIndex, cursor)
		then
			rejoin(tail, cursor, watermark)
		end
	end

	--[[
		Pulls tokens from the scan in progress and appends them, with their
		restart bookkeeping, onto the cache until it reaches goalIndex, the
		scan runs out of tokens, or, when untilRejoined is set, the pending
		tail resolves. The scan iterator is already lazy, so this calls it
		directly rather than through a coroutine of its own, which would add
		a second resume and yield round trip to every token. A scan error
		propagates straight out of the iterator rather than masquerading as
		a clean end of the stream and silently truncating whatever the
		caller is building. A scan function that never reports snapshots
		just fills the cache with no restart points, which makes hotswapping
		fall back to a full rescan and never rejoin.
	]]
	const function fillTo(goalIndex: number, untilRejoined: boolean?)
		while nav.realIndex < goalIndex do
			if untilRejoined and nav.tail == nil then
				return
			end
			const iterate = nav.scanIterator
			if iterate == nil then
				return
			end
			const token, content, brackets, watermark = iterate()
			if token == nil then
				nav.scanIterator = nil
				dropTail()
				return
			end
			const tokenIndex = nav.realIndex + 1
			-- An old token a pending tail still holds at this index must be
			-- in the stash before the new token overwrites it.
			const pending = nav.tail
			if pending ~= nil and tokenIndex > pending.stashedThrough and tokenIndex <= pending.last then
				stashAhead(pending, tokenIndex)
			end
			-- The index publishes per token so a scan error partway through
			-- leaves the cache consistent with everything appended so far.
			nav.realIndex = tokenIndex
			nav.tokenKinds[tokenIndex] = token
			nav.tokenContents[tokenIndex] = content
			nav.endOffsets[tokenIndex] = (nav.endOffsets[tokenIndex - 1] or 0) + #content
			if brackets ~= nil and watermark ~= nil then
				const adjusted = math.max(watermark + nav.watermarkShift, nav.watermarkFloor)
				nav.restartBrackets[tokenIndex] = brackets
				nav.restartWatermarks[tokenIndex] = adjusted
				const tail = nav.tail
				if tail ~= nil then
					tryRejoin(tail, tokenIndex, brackets, adjusted)
				end
			else
				nav.restartBrackets[tokenIndex] = ""
				nav.restartWatermarks[tokenIndex] = 0
			end
		end
	end

	--[[
		Drops every cached token and points the scan at the start of the
		current source.
	]]
	const function resetCache()
		nav.realIndex = 0
		nav.userIndex = 0
		table.clear(nav.tokenKinds)
		table.clear(nav.tokenContents)
		table.clear(nav.endOffsets)
		table.clear(nav.restartBrackets)
		table.clear(nav.restartWatermarks)
		nav.watermarkShift = 0
		nav.watermarkFloor = 0
		nav.scanIterator = scan(nav.source, nil, nil)
	end

	--[[
		Sets the cached tokens after keptCount aside as a tail the scan of
		the new source can rejoin, and returns it, or returns nil when the
		edit left no shared suffix to rejoin in. Nothing gets copied, since
		the old tokens stay put in the cache's arrays until the resumed scan
		reaches them, and only those it overwrites move into the stash.
	]]
	const function detachTail(keptCount: number, oldSource: string, sharedPrefix: number): Tail?
		const sharedSuffix = commonSuffixLength(oldSource, nav.source, sharedPrefix)
		const suffixStart = #nav.source - sharedSuffix + 1
		if suffixStart > #nav.source then
			return nil
		end
		return {
			stashKinds = {},
			stashContents = {},
			stashEndOffsets = {},
			stashBrackets = {},
			stashWatermarks = {},
			stashedThrough = keptCount,
			keptCount = keptCount,
			last = nav.realIndex,
			byteShift = #nav.source - #oldSource,
			suffixStart = suffixStart,
			cursor = keptCount + 1,
			iterator = nav.scanIterator,
			iteratorShift = nav.watermarkShift,
			iteratorFloor = nav.watermarkFloor,
		}
	end

	--[[
		Clears every field so a discarded navigator keeps nothing alive.
	]]
	function nav:Destroy()
		self.source = nil
		self.realIndex = nil
		self.userIndex = nil
		self.scanIterator = nil
		self.tokenKinds = nil
		self.tokenContents = nil
		self.endOffsets = nil
		self.restartBrackets = nil
		self.restartWatermarks = nil
		self.tail = nil
		self.rejoinStart = nil
	end

	--[[
		Points the navigator at a new source, dropping every cached token
		and starting a fresh scan from the beginning.
	]]
	function nav.SetSource(_self: any, sourceString: string)
		nav.source = sourceString
		nav.tail = nil
		nav.rejoinStart = nil
		resetCache()
	end

	--[[
		Swaps in an edited source while keeping every cached token the edit
		provably left untouched, resuming the scan from the latest restart
		snapshot inside the shared prefix. The tokens past the edit are set
		aside for the resumed scan to rejoin, which RejoinTail drives and
		ordinary reads do along the way. Returns how many leading bytes of
		the new source the kept tokens cover, which is the prefix whose
		tokenization provably matches the previous source. An identical swap
		reports the whole source and the full rescan fallback reports zero.
	]]
	function nav.HotswapSource(_self: any, sourceString: string): number
		-- An identical swap reuses everything, so no tokens count as
		-- rejoined from an edit.
		nav.rejoinStart = nil
		if sourceString == nav.source then
			nav.userIndex = 0
			return #sourceString
		end

		-- A cached token stays valid for the new source when everything the
		-- scanner read to produce it, lookahead included, lies inside the
		-- shared prefix. The scan resumes right after the latest such token
		-- that also carries a restart snapshot, since tokens without one
		-- ended somewhere the scanner state cannot be rebuilt, like inside
		-- a type context or an open interpolation hole.
		const oldSource = nav.source
		const sharedPrefix = commonPrefixLength(oldSource, sourceString)

		-- A token's watermark always reaches past its own bytes, so every
		-- token ending beyond the shared prefix is guaranteed to fail the
		-- check below. Binary searching the end offsets for the last token
		-- ending inside the prefix bounds the walk to candidates that can
		-- actually qualify, which keeps a head edit from walking the whole
		-- cache one token at a time.
		local low, high = 1, nav.realIndex
		local candidate = 0
		while low <= high do
			const mid = math.floor((low + high) / 2)
			if nav.endOffsets[mid] <= sharedPrefix then
				candidate = mid
				low = mid + 1
			else
				high = mid - 1
			end
		end

		local restartToken = 0
		while candidate > 0 do
			-- A zero watermark marks a token with no snapshot, and it needs
			-- its own check because zero always sits inside the prefix.
			const watermark = nav.restartWatermarks[candidate]
			if watermark ~= 0 and watermark <= sharedPrefix then
				restartToken = candidate
				break
			end
			candidate -= 1
		end

		-- A tail left pending by an earlier swap belongs to a source older
		-- than the cache, so it can never rejoin this scan.
		dropTail()
		nav.source = sourceString

		-- Tokens past the restart point move aside as a tail when there is
		-- a shared suffix for the resumed scan to rejoin them in, and are
		-- dropped otherwise.
		local tail: Tail? = nil
		if nav.realIndex > restartToken and #sourceString - sharedPrefix > 0 and #oldSource - sharedPrefix > 0 then
			tail = detachTail(restartToken, oldSource, sharedPrefix)
		end
		if tail ~= nil then
			nav.tail = tail
			if restartToken == 0 then
				nav.realIndex = 0
				nav.userIndex = 0
				nav.watermarkShift = 0
				nav.watermarkFloor = 0
				nav.scanIterator = scan(sourceString, nil, nil)
				return 0
			end
		elseif restartToken == 0 then
			resetCache()
			return 0
		else
			clearEntries(restartToken + 1, nav.realIndex)
		end
		nav.realIndex = restartToken
		nav.userIndex = 0
		nav.watermarkShift = 0
		nav.watermarkFloor = 0

		-- The scanner's lexeme history skips comments, so the seed collects
		-- the last three cached tokens that are not comments.
		const contents = nav.tokenContents
		const kinds = nav.tokenKinds
		const history = { "", "", "" }
		local found = 0
		local cursor = restartToken
		while found < HISTORY_LENGTH and cursor > 0 do
			if kinds[cursor] ~= "comment" then
				found += 1
				history[found] = contents[cursor]
			end
			cursor -= 1
		end
		const seed: ScanSeed = {
			brackets = nav.restartBrackets[restartToken],
			previous1 = history[1],
			previous2 = history[2],
			previous3 = history[3],
		}
		nav.scanIterator = scan(sourceString, nav.endOffsets[restartToken] + 1, seed)
		return nav.endOffsets[restartToken]
	end

	--[[
		Scans ahead until the latest hotswap's scan rejoins the previous
		source's tokens or runs out, and returns the byte of the current
		source where the rejoined tokens begin, or nil when it never
		rejoined. Every token from that byte on is exactly what a full scan
		of the current source would produce there, and so is every token the
		previous source's scan produced from the matching byte on.
	]]
	function nav.RejoinTail(_self: any): number?
		fillTo(math.huge, true)
		return nav.rejoinStart
	end

	--[[
		Moves the read position so the next Next returns the token containing
		the given byte, and returns how many bytes of that token sit before
		the byte so the caller can trim them off the first read. The position
		must lie inside the scanned bytes or exactly one past them, where the
		next read simply resumes the scan. Peeks keep returning whole tokens,
		since the trim is the caller's to apply.
	]]
	function nav.SeekToByte(_self: any, position: number): number
		-- A binary search over the cumulative end offsets finds the last
		-- token that ends before the position.
		local low, high = 1, nav.realIndex
		local before = 0
		while low <= high do
			const mid = math.floor((low + high) / 2)
			if nav.endOffsets[mid] < position then
				before = mid
				low = mid + 1
			else
				high = mid - 1
			end
		end
		nav.userIndex = before
		return position - 1 - (nav.endOffsets[before] or 0)
	end

	--[[
		Advances to the next token and returns it, reading from the cache
		when the position sits behind the scan.
	]]
	function nav.Next(_self: any): ...string?
		-- The position only advances when a token actually comes back, so
		-- reads past the end never drift where relative Peeks resolve.
		const goalIndex = nav.userIndex + 1
		if nav.realIndex < goalIndex then
			fillTo(goalIndex)
		end
		if nav.realIndex >= goalIndex then
			nav.userIndex = goalIndex
			return nav.tokenKinds[goalIndex], nav.tokenContents[goalIndex]
		end
		return
	end

	--[[
		Returns the token peekAmount away from the current position without
		moving it, scanning forward on demand. Peeks landing outside the
		token range return nothing.
	]]
	function nav.Peek(_self: any, peekAmount: number): ...string?
		const goalIndex = nav.userIndex + peekAmount
		if goalIndex <= 0 then
			return
		end
		if nav.realIndex < goalIndex then
			fillTo(goalIndex)
		end
		if nav.realIndex >= goalIndex then
			return nav.tokenKinds[goalIndex], nav.tokenContents[goalIndex]
		end
		return
	end

	return nav
end

return Navigator
