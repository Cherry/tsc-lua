-- Native line start computation: string.find skips between line terminators in C instead of
-- visiting every byte in Lua. U+2028 and U+2029 are E2 80 A8/A9 in UTF-8, and E2 is never a
-- continuation byte, so this matches Go's per-rune decoding even for invalid UTF-8.
-- Arena in Lua allocates directly without slab chunks: Lua structs are already independent
-- tables, so retaining them in arena chunks adds overhead and prevents GC/increases memory.
-- LinkStore and PagedLinkStore use direct Lua tables instead of 256-entry pages / mapOf lookup.
-- overrides: ComputeECMALineStartsSeq ComputeECMALineStarts Arena__New Arena__NewSlice Arena__NewSlice1 Arena__Clone LinkStore__Get LinkStore__Has LinkStore__TryGet PagedLinkStore__Get PagedLinkStore__Has PagedLinkStore__TryGet Some Every Find FindIndex Filter Map
local rt = require('rt')
local okNative, native = pcall(require, 'tscnative')
local cLinestarts = okNative and native.linestarts or nil
local cCountLineStarts = okNative and native.countlinestarts or nil
local sbyte, sfind = string.byte, string.find
local tnew = require('table.new')
local tmove = table.move
local NILKEY = rt.NILKEY

-- nextLineStart finds the first line terminator at or after byte init (1-based) and returns the
-- 0-based position after it with the byte to continue from, or nil when there is none.
local function nextLineStart(text, init)
	while true do
		local i = sfind(text, '[\r\n\226]', init)
		if i == nil then
			return nil
		end
		local b = sbyte(text, i)
		if b == 10 then
			return i, i + 1
		elseif b == 13 then
			if sbyte(text, i + 1) == 10 then
				return i + 1, i + 2
			end
			return i, i + 1
		end
		local b2, b3 = sbyte(text, i + 1, i + 2)
		if b2 == 0x80 and (b3 == 0xA8 or b3 == 0xA9) then
			return i + 2, i + 3
		end
		init = i + 1
	end
end

return function(P)
	local ENTRIES = rt.fieldkey(P.LinkStore(rt.int, rt.int), 'entries')
	local PAGES = rt.fieldkey(P.PagedLinkStore(rt.int), 'pages')

	P.Arena__New = function(T, _)
		if T.aggr then
			return T.zero()
		end
		return { v = T.zero() }
	end

	P.Arena__NewSlice = function(T, _, size)
		if size == 0 then
			return nil
		end
		local a = tnew(size, 0)
		if T.aggr then
			local zero = T.zero
			for i = 1, size do
				a[i] = zero()
			end
		else
			local z = T.zero()
			if z ~= nil then
				for i = 1, size do
					a[i] = z
				end
			end
		end
		return { a, 1, size, size }
	end

	P.Arena__NewSlice1 = function(T, _, v)
		if T.aggr then
			v = T.clone(v)
		end
		return { { v }, 1, 1, 1 }
	end

	P.Arena__Clone = function(T, _, t)
		if t == nil or t[3] == 0 then
			return nil
		end
		local n = t[3]
		local a = tnew(n, 0)
		if T.aggr then
			local clone, ta, to = T.clone, t[1], t[2]
			for i = 0, n - 1 do
				a[i + 1] = clone(ta[to + i])
			end
		else
			tmove(t[1], t[2], t[2] + n - 1, 1, a)
		end
		return { a, 1, n, n }
	end

	P.LinkStore__Get = function(K, V, s, key)
		local entries = s[ENTRIES]
		local k
		if K.direct then
			k = key == nil and NILKEY or key
		else
			k = K.mapkey(key)
		end
		if entries == nil then
			entries = {}
			s[ENTRIES] = entries
		end
		local v = entries[k]
		if v == nil then
			v = V.aggr and V.zero() or { v = V.zero() }
			entries[k] = v
		end
		return v
	end

	P.LinkStore__Has = function(K, _, s, key)
		local entries = s[ENTRIES]
		if entries == nil then
			return false
		end
		local k = K.direct and (key == nil and NILKEY or key) or K.mapkey(key)
		return entries[k] ~= nil
	end

	P.LinkStore__TryGet = function(K, _, s, key)
		local entries = s[ENTRIES]
		if entries == nil then
			return nil
		end
		local k = K.direct and (key == nil and NILKEY or key) or K.mapkey(key)
		return entries[k]
	end

	P.PagedLinkStore__Get = function(V, s, key)
		local k = tonumber(key)
		local pages = s[PAGES]
		if pages == nil then
			pages = {}
			s[PAGES] = pages
		end
		local link = pages[k]
		if link == nil then
			link = V.aggr and V.zero() or { v = V.zero() }
			pages[k] = link
		end
		return link
	end

	P.PagedLinkStore__Has = function(_, s, key)
		local pages = s[PAGES]
		return pages ~= nil and pages[tonumber(key)] ~= nil
	end

	P.PagedLinkStore__TryGet = function(_, s, key)
		local pages = s[PAGES]
		if pages == nil then
			return nil
		end
		return pages[tonumber(key)]
	end

	-- Generic slice helpers with T.aggr hoisted out of the loop (nearly all elements are pointers).
	P.Some = function(T, s, f)
		if s == nil then
			return false
		end
		local a, o, n = s[1], s[2], s[3]
		if not T.aggr then
			for i = 0, n - 1 do
				if f(a[o + i]) then
					return true
				end
			end
		else
			local clone = T.clone
			for i = 0, n - 1 do
				if f(clone(a[o + i])) then
					return true
				end
			end
		end
		return false
	end

	P.Every = function(T, s, f)
		if s == nil then
			return true
		end
		local a, o, n = s[1], s[2], s[3]
		if not T.aggr then
			for i = 0, n - 1 do
				if not f(a[o + i]) then
					return false
				end
			end
		else
			local clone = T.clone
			for i = 0, n - 1 do
				if not f(clone(a[o + i])) then
					return false
				end
			end
		end
		return true
	end

	P.Find = function(T, s, f)
		if s ~= nil then
			local a, o, n = s[1], s[2], s[3]
			if not T.aggr then
				for i = 0, n - 1 do
					local v = a[o + i]
					if f(v) then
						return v
					end
				end
			else
				local clone = T.clone
				for i = 0, n - 1 do
					local v = clone(a[o + i])
					if f(v) then
						return v
					end
				end
			end
		end
		return T.zero()
	end

	P.FindIndex = function(T, s, f)
		if s == nil then
			return -1
		end
		local a, o, n = s[1], s[2], s[3]
		if not T.aggr then
			for i = 0, n - 1 do
				if f(a[o + i]) then
					return i
				end
			end
		else
			local clone = T.clone
			for i = 0, n - 1 do
				if f(clone(a[o + i])) then
					return i
				end
			end
		end
		return -1
	end

	-- Callers compare the result with core.Same and with nil, so like Go this returns s itself when
	-- every element is kept, and an empty slice rather than nil when none are.
	P.Filter = function(T, s, f)
		if s == nil then
			return nil
		end
		local a, o, n = s[1], s[2], s[3]
		local aggr, clone = T.aggr, T.clone
		local res, rn = nil, 0
		for i = 0, n - 1 do
			local v = a[o + i]
			if aggr then
				v = clone(v)
			end
			if f(v) then
				if res ~= nil then
					rn = rn + 1
					res[rn] = v
				end
			elseif res == nil then
				res, rn = {}, i
				for j = 0, i - 1 do
					local kept = a[o + j]
					if aggr then
						kept = clone(kept)
					end
					res[j + 1] = kept
				end
			end
		end
		if res == nil then
			return s
		end
		return { res, 1, rn, rn }
	end

	-- An empty slice must not become nil: `"typeRoots": []` means something else than leaving it out.
	P.Map = function(T, U, s, f)
		if s == nil then
			return nil
		end
		local a, o, n = s[1], s[2], s[3]
		local res = tnew(n, 0)
		if not T.aggr and not U.aggr then
			for i = 0, n - 1 do
				res[i + 1] = f(a[o + i])
			end
		else
			local tAggr, uAggr = T.aggr, U.aggr
			local tClone, uClone = T.clone, U.clone
			for i = 0, n - 1 do
				local v = tAggr and tClone(a[o + i]) or a[o + i]
				local r = f(v)
				res[i + 1] = uAggr and uClone(r) or r
			end
		end
		return { res, 1, n, n }
	end

	P.ComputeECMALineStartsSeq = function(text)
		return function(yield)
			local lineStart, init = 0, 1
			while lineStart do
				if not yield(lineStart) then
					return
				end
				lineStart, init = nextLineStart(text, init)
			end
		end
	end

	-- Without the iterator: ranging over it makes two closures, which LuaJIT cannot compile.
	if cLinestarts ~= nil then
		P.ComputeECMALineStarts = function(text)
			local starts, n = cLinestarts(text)
			return { starts, 1, n, n }
		end
		P.__countLineStarts = cCountLineStarts
	else
		P.ComputeECMALineStarts = function(text)
			local starts, n = { 0 }, 1
			local lineStart, init = nextLineStart(text, 1)
			while lineStart do
				n = n + 1
				starts[n] = lineStart
				lineStart, init = nextLineStart(text, init)
			end
			return { starts, 1, n, n }
		end

		-- __countLineStarts returns how many lines text has and where its last one starts.
		P.__countLineStarts = function(text)
			local count, last = 1, 0
			local lineStart, init = nextLineStart(text, 1)
			while lineStart do
				count, last = count + 1, lineStart
				lineStart, init = nextLineStart(text, init)
			end
			return count, last
		end
	end
end
