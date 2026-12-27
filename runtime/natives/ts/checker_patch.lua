-- Hot checker data structures and fast paths:
-- - keyBuilder: pooled FFI byte buffer + ffi.string interning (avoids xxh3-128 & table.unpack).
-- - CacheHashKey: immutable clone no-op + direct packed integer keys for simple getRelationKey.
-- - Relation: direct numeric-keyed Lua table without {key, val} pair wrappers.
-- - clearableMap: native Lua table + table.clear instead of open-addressing + 64-bit FFI mul.
-- - nodeLinkStore / symbolLinkStore: direct Lua tables keyed by Node/Symbol table identity.
-- - putFlowState / putRelater: reset pooled structs in place with zero allocations.
-- - mapTypeEx: fast path for non-union types that skips defer/xpcall setup.
-- overrides: keyBuilder__reserve keyBuilder__writeByte keyBuilder__writeString keyBuilder__writeUint32 keyBuilder__writeUint64 keyBuilder__writeInt keyBuilder__writeSymbol keyBuilder__writeType keyBuilder__writeTypes keyBuilder__writeNodeId keyBuilder__writeNode keyBuilder__hash getRelationKey Relation__get Relation__set Relation__size clearableMap__get clearableMap__set clearableMap__clear nodeLinkStore__Get nodeLinkStore__Has nodeLinkStore__TryGet symbolLinkStore__Get symbolLinkStore__Has symbolLinkStore__TryGet Checker__putFlowState Checker__putRelater Checker__mapTypeEx
local rt = require('rt')
local ffi = require('ffi')
local bit = require('bit')
local tclear = require('table.clear')
local setmetatable, tostring = setmetatable, tostring
local band = bit.band
local ffi_new, ffi_cast, ffi_copy, ffi_string = ffi.new, ffi.cast, ffi.copy, ffi.string
local u8arr = ffi.typeof('uint8_t[?]')
local i32p = ffi.typeof('int32_t*')
local i64p = ffi.typeof('int64_t*')
local u64p = ffi.typeof('uint64_t*')
local LEN, NIL = rt.LEN, rt.NIL

-- Interned keys carry INTERNED in Hi; packed simple relation keys carry INTERNED_REL in Hi.
-- Both stay below 1e14 so intKey/wideKey in struct map keys never fall back to string.format.
local INTERNED = 0x7473636c75ULL
local INTERNED_REL = 0x7473636c76ULL

return function(P)
	local ast = rt.import('ts.ast')
	local collections = rt.import('ts.collections')
	local key = rt.fieldkey
	local getSymbolId = ast.GetSymbolId
	local getNodeId = ast.GetNodeId
	local keyBuilderMT = P.keyBuilder.pmt
	local CacheHashKeyMT = P.CacheHashKey.pmt
	local TYPE_FLAGS = key(P.Type, 'flags')
	local TYPE_ID = key(P.Type, 'id')
	-- Reuse the keyBuilder struct's 3 slots for (len, cap, ffi_buf).
	local KB_LEN, KB_CAP, KB_BUF = key(P.keyBuilder, 'inlineLength'), key(P.keyBuilder, 'overflowBuffer'), key(P.keyBuilder, 'inlineBuffer')
	local INIT_CAP = 256

	local pool, poolN = {}, 0

	P.keyBuilder.zero = function()
		if poolN > 0 then
			local b = pool[poolN]
			pool[poolN] = nil
			poolN = poolN - 1
			b[KB_LEN] = 0
			return b
		end
		local b = setmetatable({}, keyBuilderMT)
		b[KB_LEN] = 0
		b[KB_CAP] = INIT_CAP
		b[KB_BUF] = ffi_new(u8arr, INIT_CAP)
		return b
	end

	local function grow(b, need)
		local ncap = b[KB_CAP] * 2
		while ncap < need do
			ncap = ncap * 2
		end
		local nbuf = ffi_new(u8arr, ncap)
		local len = b[KB_LEN]
		if len > 0 then
			ffi_copy(nbuf, b[KB_BUF], len)
		end
		b[KB_BUF] = nbuf
		b[KB_CAP] = ncap
		return nbuf
	end

	P.keyBuilder__reserve = function(b, size)
		local need = b[KB_LEN] + size
		if need > b[KB_CAP] then
			grow(b, need)
		end
	end

	P.keyBuilder__writeByte = function(b, c)
		local i = b[KB_LEN]
		local buf = i + 1 > b[KB_CAP] and grow(b, i + 1) or b[KB_BUF]
		buf[i] = c
		b[KB_LEN] = i + 1
	end

	P.keyBuilder__writeString = function(b, s)
		local n = #s
		if n == 0 then
			return
		end
		local i = b[KB_LEN]
		local need = i + n
		local buf = need > b[KB_CAP] and grow(b, need) or b[KB_BUF]
		ffi_copy(buf + i, s, n)
		b[KB_LEN] = need
	end

	P.keyBuilder__writeUint32 = function(b, v)
		local i = b[KB_LEN]
		local need = i + 4
		local buf = need > b[KB_CAP] and grow(b, need) or b[KB_BUF]
		ffi_cast(i32p, buf + i)[0] = v
		b[KB_LEN] = need
	end

	P.keyBuilder__writeUint64 = function(b, v)
		local i = b[KB_LEN]
		local need = i + 8
		local buf = need > b[KB_CAP] and grow(b, need) or b[KB_BUF]
		ffi_cast(u64p, buf + i)[0] = v
		b[KB_LEN] = need
	end

	P.keyBuilder__writeInt = function(b, v)
		local i = b[KB_LEN]
		local need = i + 8
		local buf = need > b[KB_CAP] and grow(b, need) or b[KB_BUF]
		ffi_cast(i64p, buf + i)[0] = v
		b[KB_LEN] = need
	end

	P.keyBuilder__writeNodeId = function(b, id)
		local i = b[KB_LEN]
		local need = i + 8
		local buf = need > b[KB_CAP] and grow(b, need) or b[KB_BUF]
		ffi_cast(u64p, buf + i)[0] = id
		b[KB_LEN] = need
	end

	P.keyBuilder__writeNode = function(b, node)
		if node ~= nil then
			local id = getNodeId(node)
			local i = b[KB_LEN]
			local need = i + 8
			local buf = need > b[KB_CAP] and grow(b, need) or b[KB_BUF]
			ffi_cast(u64p, buf + i)[0] = id
			b[KB_LEN] = need
		end
	end

	P.keyBuilder__writeSymbol = function(b, sym)
		local id = getSymbolId(sym)
		local i = b[KB_LEN]
		local need = i + 8
		local buf = need > b[KB_CAP] and grow(b, need) or b[KB_BUF]
		ffi_cast(u64p, buf + i)[0] = id
		b[KB_LEN] = need
	end

	P.keyBuilder__writeType = function(b, t)
		local i = b[KB_LEN]
		local need = i + 4
		local buf = need > b[KB_CAP] and grow(b, need) or b[KB_BUF]
		ffi_cast(i32p, buf + i)[0] = t[TYPE_ID]
		b[KB_LEN] = need
	end

	P.keyBuilder__writeTypes = function(b, types)
		local count = types ~= nil and types[3] or 0
		local i = b[KB_LEN]
		local need = i + 8 + count * 4
		local buf = need > b[KB_CAP] and grow(b, need) or b[KB_BUF]
		ffi_cast(i64p, buf + i)[0] = count
		i = i + 8
		if count > 0 then
			local a, o = types[1], types[2]
			for k = 0, count - 1 do
				ffi_cast(i32p, buf + i)[0] = a[o + k][TYPE_ID]
				i = i + 4
			end
		end
		b[KB_LEN] = i
	end

	local interned = {}
	local count = 0
	P.keyBuilder__hash = function(b)
		local n = b[KB_LEN]
		local s = n > 0 and ffi_string(b[KB_BUF], n) or ''
		if poolN < 16 and b[KB_CAP] <= 4096 then
			poolN = poolN + 1
			pool[poolN] = b
		end
		local cached = interned[s]
		if cached == nil then
			count = count + 1
			cached = setmetatable({ Hi = INTERNED, Lo = count }, CacheHashKeyMT)
			interned[s] = cached
		end
		return cached
	end

	-- CacheHashKey is immutable after creation: cloning can return the value itself.
	local K = P.CacheHashKey
	K.zero()
	local structKey = K.mapkey
	K.clone = function(x)
		return x
	end
	local function fastKey(k)
		local hi = k.Hi
		if hi == INTERNED then
			return k.Lo
		elseif hi == INTERNED_REL then
			return -k.Lo - 1
		end
		return structKey(k)
	end
	K.mapkey = fastKey

	-- Numeric / fast mapkey overrides for hot checker struct map keys: avoid string
	-- formatting and FFI uint64 wideKey conversions on every cache lookup.
	P.CachedTypeKey.zero()
	local origCachedTypeKey = P.CachedTypeKey.mapkey
	P.CachedTypeKey.mapkey = function(x)
		local k, id = x[1], x[2]
		if k >= 0 and k < 64 and id >= 0 and id < 140737488355328 then
			return id * 64 + k
		end
		return origCachedTypeKey(x)
	end

	P.AssignmentReducedKey.zero()
	local origAssignKey = P.AssignmentReducedKey.mapkey
	P.AssignmentReducedKey.mapkey = function(x)
		local a, b = x[1], x[2]
		if a >= 0 and a < 67108864 and b >= 0 and b < 67108864 then
			return a * 67108864 + b
		end
		return origAssignKey(x)
	end

	P.SubstitutionTypeKey.zero()
	local origSubstKey = P.SubstitutionTypeKey.mapkey
	P.SubstitutionTypeKey.mapkey = function(x)
		local a, b = x[1], x[2]
		if a >= 0 and a < 67108864 and b >= 0 and b < 67108864 then
			return a * 67108864 + b
		end
		return origSubstKey(x)
	end

	P.IterationTypesKey.zero()
	local origIterKey = P.IterationTypesKey.mapkey
	P.IterationTypesKey.mapkey = function(x)
		local a, b = x[1], x[2]
		if a >= 0 and a < 2199023255552 and b >= 0 and b < 4096 then
			return a * 4096 + b
		end
		return origIterKey(x)
	end

	P.CachedSignatureKey.zero()
	local origCachedSigKey = P.CachedSignatureKey.mapkey
	P.CachedSignatureKey.mapkey = function(x)
		if x.Hi == INTERNED then
			return 'i|' .. tostring(x[1]) .. '|' .. x.Lo
		end
		return origCachedSigKey(x)
	end

	P.FlowLoopKey.zero()
	local origFlowLoopKey = P.FlowLoopKey.mapkey
	P.FlowLoopKey.mapkey = function(x)
		local hi = x.Hi
		if hi == INTERNED then
			return 'i|' .. tostring(x[1]) .. '|' .. x.Lo
		elseif hi == INTERNED_REL then
			return 'r|' .. tostring(x[1]) .. '|' .. x.Lo
		end
		return origFlowLoopKey(x)
	end

	P.UnionOfUnionKey.zero()
	local origUnionKey = P.UnionOfUnionKey.mapkey
	P.UnionOfUnionKey.mapkey = function(x)
		if x.Hi == INTERNED then
			return 'i|' .. x[1] .. '|' .. x[2] .. '|' .. x[3] .. '|' .. x.Lo
		end
		return origUnionKey(x)
	end

	P.CompositeTypeCacheIdentity.zero()
	local origCompKey = P.CompositeTypeCacheIdentity.mapkey
	P.CompositeTypeCacheIdentity.mapkey = function(x)
		if x.Hi == INTERNED then
			return 'i|' .. x[1] .. '|' .. x[2] .. '|' .. x[3] .. '|' .. x.Lo
		end
		return origCompKey(x)
	end

	-- Fast getRelationKey: simple (non-generic-ref) relations pack (sourceId, targetId, state)
	-- directly into a 52-bit integer without string interning or keyBuilder overhead.
	local origGetRelationKey = P.getRelationKey
	local isTypeRefGeneric = P.isTypeReferenceWithGenericArguments
	P.getRelationKey = function(source, target, intersectionState, isIdentity, ignoreConstraints)
		if not (isTypeRefGeneric(source) and isTypeRefGeneric(target)) then
			local sid, tid = source[TYPE_ID], target[TYPE_ID]
			if sid >= 0 and sid < 16777216 and tid >= 0 and tid < 16777216 and intersectionState >= 0 and intersectionState < 16 then
				if isIdentity and sid > tid then
					sid, tid = tid, sid
				end
				return setmetatable({ Hi = INTERNED_REL, Lo = (sid * 16777216 + tid) * 16 + intersectionState }, CacheHashKeyMT), false
			end
		end
		return origGetRelationKey(source, target, intersectionState, isIdentity, ignoreConstraints)
	end

	-- Relation: direct Lua table keyed by fastKey(k) without {k, v} pair wrappers.
	local REL_RES = key(P.Relation, 'results')
	P.Relation__get = function(r, k)
		local m = r[REL_RES]
		if m == nil then
			return 0
		end
		return m[fastKey(k)] or 0
	end
	P.Relation__set = function(r, k, result)
		local m = r[REL_RES]
		if m == nil then
			m = { [LEN] = 0 }
			r[REL_RES] = m
		end
		local fk = fastKey(k)
		if m[fk] == nil then
			m[LEN] = m[LEN] + 1
		end
		m[fk] = result
	end
	P.Relation__size = function(r)
		local m = r[REL_RES]
		return m ~= nil and m[LEN] or 0
	end

	-- clearableMap: native Lua table + table.clear instead of open-addressing + 64-bit FFI mul.
	local CM_T = P.clearableMap(rt.int)
	local CM_ENTRIES, CM_COUNT = key(CM_T, 'entries'), key(CM_T, 'count')
	P.clearableMap__get = function(V, m, k)
		if m[CM_COUNT] == 0 then
			return V.zero(), false
		end
		local v = m[CM_ENTRIES][fastKey(k)]
		if v == nil then
			return V.zero(), false
		end
		if v == NIL then
			return nil, true
		end
		return v, true
	end
	P.clearableMap__set = function(_, m, k, value)
		local t = m[CM_ENTRIES]
		if t == nil then
			t = {}
			m[CM_ENTRIES] = t
		end
		m[CM_COUNT] = 1
		t[fastKey(k)] = value == nil and NIL or value
	end
	P.clearableMap__clear = function(_, m)
		if m[CM_COUNT] == 0 then
			return
		end
		tclear(m[CM_ENTRIES])
		m[CM_COUNT] = 0
	end

	-- nodeLinkStore / symbolLinkStore: key a plain Lua table directly by Node / Symbol object
	-- identity (stored in flattened links.entries, which starts nil with no metatable).
	local NL_MAP = key(P.nodeLinkStore(rt.int), 'entries')
	local SL_MAP = key(P.symbolLinkStore(rt.int), 'entries')

	P.nodeLinkStore__Get = function(V, s, node)
		local m = s[NL_MAP]
		if m == nil then
			m = {}
			s[NL_MAP] = m
		end
		local v = m[node]
		if v == nil then
			v = V.aggr and V.zero() or { v = V.zero() }
			m[node] = v
		end
		return v
	end
	P.nodeLinkStore__Has = function(_, s, node)
		local m = s[NL_MAP]
		return m ~= nil and m[node] ~= nil
	end
	P.nodeLinkStore__TryGet = function(_, s, node)
		local m = s[NL_MAP]
		if m == nil then
			return nil
		end
		return m[node]
	end

	P.symbolLinkStore__Get = function(V, s, sym)
		local m = s[SL_MAP]
		if m == nil then
			m = {}
			s[SL_MAP] = m
		end
		local v = m[sym]
		if v == nil then
			v = V.aggr and V.zero() or { v = V.zero() }
			m[sym] = v
		end
		return v
	end
	P.symbolLinkStore__Has = function(_, s, sym)
		local m = s[SL_MAP]
		return m ~= nil and m[sym] ~= nil
	end
	P.symbolLinkStore__TryGet = function(_, s, sym)
		local m = s[SL_MAP]
		if m == nil then
			return nil
		end
		return m[sym]
	end

	-- In-place pool resets: avoid allocating a fresh FlowState/Relater + slice headers on every return.
	local C_FLOW_POOL = key(P.Checker, 'freeFlowState')
	local C_REL_POOL = key(P.Checker, 'freeRelater')

	local FS_REF = key(P.FlowState, 'reference')
	local FS_DECL = key(P.FlowState, 'declaredType')
	local FS_INIT = key(P.FlowState, 'initialType')
	local FS_CONT = key(P.FlowState, 'flowContainer')
	local FS_DEPTH = key(P.FlowState, 'depth')
	local FS_SHARED = key(P.FlowState, 'sharedFlowStart')
	local FS_REDUCE = key(P.FlowState, 'reduceLabels')
	local FS_NEXT = key(P.FlowState, 'next')

	P.Checker__putFlowState = function(c, f)
		f[FS_REF] = nil
		f[FS_DECL] = nil
		f[FS_INIT] = nil
		f[FS_CONT] = nil
		f.Hi = 0ULL
		f.Lo = 0ULL
		f[FS_DEPTH] = 0
		f[FS_SHARED] = 0
		local rl = f[FS_REDUCE]
		if rl ~= nil then
			rl[3] = 0
		end
		f[FS_NEXT] = c[C_FLOW_POOL]
		c[C_FLOW_POOL] = f
	end

	local R_C = key(P.Relater, 'c')
	local R_REL = key(P.Relater, 'relation')
	local R_ENODE = key(P.Relater, 'errorNode')
	local R_ECHAIN = key(P.Relater, 'errorChain')
	local R_RINFO = key(P.Relater, 'relatedInfo')
	local R_MKEYS = key(P.Relater, 'maybeKeys')
	local R_MSET = key(collections.Set(P.CacheHashKey), 'M')
	local R_SSTACK = key(P.Relater, 'sourceStack')
	local R_TSTACK = key(P.Relater, 'targetStack')
	local R_MCNT = key(P.Relater, 'maybeCount')
	local R_SDEP = key(P.Relater, 'sourceDepth')
	local R_TDEP = key(P.Relater, 'targetDepth')
	local R_EXP = key(P.Relater, 'expandingFlags')
	local R_OVF = key(P.Relater, 'overflow')
	local R_RCNT = key(P.Relater, 'relationCount')
	local R_NEXT = key(P.Relater, 'next')

	P.Checker__putRelater = function(c, r)
		local m = r[R_MSET]
		if m ~= nil and m[LEN] ~= 0 then
			tclear(m)
			m[LEN] = 0
		end
		r[R_C] = c
		r[R_REL] = nil
		r[R_ENODE] = nil
		r[R_ECHAIN] = nil
		r[R_RINFO] = nil
		local mk = r[R_MKEYS]
		if mk ~= nil then
			mk[3] = 0
		end
		local ss = r[R_SSTACK]
		if ss ~= nil then
			ss[3] = 0
		end
		local ts = r[R_TSTACK]
		if ts ~= nil then
			ts[3] = 0
		end
		r[R_MCNT] = 0
		r[R_SDEP] = 0
		r[R_TDEP] = 0
		r[R_EXP] = 0
		r[R_OVF] = false
		r[R_RCNT] = 0
		r[R_NEXT] = c[C_REL_POOL]
		c[C_REL_POOL] = r
	end

	-- Fast path for non-union types in mapTypeEx: skips allocating defer table + xpcall.
	local origMapTypeEx = P.Checker__mapTypeEx
	P.Checker__mapTypeEx = function(c, t, f, noReductions)
		local flags = t[TYPE_FLAGS]
		if band(flags, 262144) ~= 0 then
			return t
		end
		if band(flags, 134217728) == 0 then
			return f(t)
		end
		return origMapTypeEx(c, t, f, noReductions)
	end
end
