-- SourceFile.ECMALineMap guards its lazily computed line map with a RWMutex and a deferred
-- unlock; tsc-lua runs on one thread, so the lock and the defer frame are pure overhead on
-- every position-to-line lookup.
-- SymbolMap uses a native Lua hash table for its index instead of open-addressing + maphash
-- with 64-bit FFI integers. The ordered entries slice stays intact for All/Keys/Values.
-- overrides: SourceFile__ECMALineMap NodeFactory__ReleaseArenas GetSourceFileOfNode NewSymbolTable NewSymbolTableWithCapacity SymbolTableOf SymbolMap__KeyAt SymbolMap__SymbolAt SymbolMap__Find SymbolMap__Len SymbolMap__Get SymbolMap__Lookup SymbolMap__Set SymbolMap__AddIfAbsent SymbolMap__Delete SymbolMap__Clone SymbolMap__Clear
local rt = require('rt')
local tnew = require('table.new')
local tmove = table.move
local setmetatable = setmetatable

return function(P)
	local core = rt.import('ts.core')
	local LINE_MAP, TEXT = rt.fieldkey(P.SourceFile, 'ecmaLineMap'), rt.fieldkey(P.SourceFile, 'text')
	P.SourceFile__ECMALineMap = function(node)
		local lineMap = node[LINE_MAP]
		if lineMap == nil then
			lineMap = core.ComputeECMALineStarts(node[TEXT])
			node[LINE_MAP] = lineMap
		end
		return lineMap
	end

	-- Arena is stateless in Lua (core_patch.lua), so releasing NodeFactory arenas is a no-op.
	P.NodeFactory__ReleaseArenas = function() end

	local NODE_KIND, NODE_PARENT = rt.fieldkey(P.Node, 'Kind'), rt.fieldkey(P.Node, 'Parent')
	local KIND_SOURCE_FILE = 307
	P.GetSourceFileOfNode = function(node)
		while node ~= nil do
			if node[NODE_KIND] == KIND_SOURCE_FILE then
				return node
			end
			node = node[NODE_PARENT]
		end
		return nil
	end

	-- SymbolMap fields and Symbol/symbolData slots.
	local ENTRIES, INDEX = rt.fieldkey(P.SymbolMap, 'entries'), rt.fieldkey(P.SymbolMap, 'index')
	local SYM_FLAGS, SYM_DATA = rt.fieldkey(P.Symbol, 'flags'), rt.fieldkey(P.Symbol, 'data')
	local DATA_NAME, DATA_PARENT = rt.fieldkey(P.symbolData, 'name'), rt.fieldkey(P.symbolData, 'parent')
	local PROXY_FLAG = 1073741824 -- SymbolFlagsNameProxy (1 << 30)
	local LINEAR_MAX = 4
	local SymbolMapMT = P.SymbolMap.pmt
	local newSymbol = P.NewSymbol

	local function makeEntry(key, symbol)
		if key == symbol[SYM_DATA][DATA_NAME] then
			return symbol
		end
		local proxy = newSymbol()
		proxy[SYM_FLAGS] = PROXY_FLAG
		local d = proxy[SYM_DATA]
		d[DATA_NAME] = key
		d[DATA_PARENT] = symbol
		return proxy
	end

	local function buildIndex(m)
		local entries = m[ENTRIES]
		local arr, off, n = entries[1], entries[2], entries[3]
		local idx = tnew(0, n * 2)
		for i = 0, n - 1 do
			idx[arr[off + i][SYM_DATA][DATA_NAME]] = i
		end
		m[INDEX] = idx
		return idx
	end

	P.NewSymbolTable = function()
		return setmetatable({ nil, nil }, SymbolMapMT)
	end

	P.NewSymbolTableWithCapacity = function(capacity)
		if capacity > 0 then
			local entries = { tnew(capacity, 0), 1, 0, capacity }
			local idx = capacity > LINEAR_MAX and tnew(0, capacity) or nil
			return setmetatable({ entries, idx }, SymbolMapMT)
		end
		return setmetatable({ nil, nil }, SymbolMapMT)
	end

	P.SymbolTableOf = function(name, symbol)
		local entries = { { makeEntry(name, symbol) }, 1, 1, 1 }
		return setmetatable({ entries, nil }, SymbolMapMT)
	end

	P.SymbolMap__KeyAt = function(m, i)
		local entries = m[ENTRIES]
		return entries[1][entries[2] + i][SYM_DATA][DATA_NAME]
	end

	P.SymbolMap__SymbolAt = function(m, i)
		local entries = m[ENTRIES]
		local sym = entries[1][entries[2] + i]
		if sym[SYM_FLAGS] == PROXY_FLAG then
			return sym[SYM_DATA][DATA_PARENT]
		end
		return sym
	end

	P.SymbolMap__Len = function(m)
		if m == nil then
			return 0
		end
		local entries = m[ENTRIES]
		return entries and entries[3] or 0
	end

	P.SymbolMap__Find = function(m, key)
		if m == nil then
			return -1
		end
		local idx = m[INDEX]
		if idx ~= nil then
			return idx[key] or -1
		end
		local entries = m[ENTRIES]
		if entries == nil then
			return -1
		end
		local arr, off, n = entries[1], entries[2], entries[3]
		for i = 0, n - 1 do
			if arr[off + i][SYM_DATA][DATA_NAME] == key then
				return i
			end
		end
		return -1
	end

	P.SymbolMap__Get = function(m, key)
		if m == nil then
			return nil
		end
		local idx = m[INDEX]
		local entries = m[ENTRIES]
		local i
		if idx ~= nil then
			i = idx[key]
			if i == nil then
				return nil
			end
		else
			if entries == nil then
				return nil
			end
			local arr, off, n = entries[1], entries[2], entries[3]
			for j = 0, n - 1 do
				if arr[off + j][SYM_DATA][DATA_NAME] == key then
					i = j
					break
				end
			end
			if i == nil then
				return nil
			end
		end
		local sym = entries[1][entries[2] + i]
		if sym[SYM_FLAGS] == PROXY_FLAG then
			return sym[SYM_DATA][DATA_PARENT]
		end
		return sym
	end

	P.SymbolMap__Lookup = function(m, key)
		if m == nil then
			return nil, false
		end
		local idx = m[INDEX]
		local entries = m[ENTRIES]
		local i
		if idx ~= nil then
			i = idx[key]
			if i == nil then
				return nil, false
			end
		else
			if entries == nil then
				return nil, false
			end
			local arr, off, n = entries[1], entries[2], entries[3]
			for j = 0, n - 1 do
				if arr[off + j][SYM_DATA][DATA_NAME] == key then
					i = j
					break
				end
			end
			if i == nil then
				return nil, false
			end
		end
		local sym = entries[1][entries[2] + i]
		if sym[SYM_FLAGS] == PROXY_FLAG then
			return sym[SYM_DATA][DATA_PARENT], true
		end
		return sym, true
	end

	local function setOrAdd(m, key, symbol, replace)
		local idx = m[INDEX]
		local entries = m[ENTRIES]
		local i
		if idx ~= nil then
			i = idx[key]
		elseif entries ~= nil then
			local arr, off, n = entries[1], entries[2], entries[3]
			for j = 0, n - 1 do
				if arr[off + j][SYM_DATA][DATA_NAME] == key then
					i = j
					break
				end
			end
		end
		if i ~= nil then
			if replace then
				entries[1][entries[2] + i] = makeEntry(key, symbol)
			end
			return replace
		end
		local entry = makeEntry(key, symbol)
		if entries == nil then
			entries = { tnew(2, 0), 1, 1, 2 }
			entries[1][1] = entry
			m[ENTRIES] = entries
			return true
		end
		local n = entries[3]
		if n < entries[4] then
			entries[1][entries[2] + n] = entry
			entries[3] = n + 1
		else
			entries = rt.append1(entries, entry)
			m[ENTRIES] = entries
		end
		if idx ~= nil then
			idx[key] = n
		elseif n + 1 > LINEAR_MAX then
			buildIndex(m)
		end
		return true
	end

	P.SymbolMap__Set = function(m, key, symbol)
		setOrAdd(m, key, symbol, true)
	end

	P.SymbolMap__AddIfAbsent = function(m, key, symbol)
		return setOrAdd(m, key, symbol, false)
	end

	P.SymbolMap__Delete = function(m, key)
		local d = P.SymbolMap__Find(m, key)
		if d < 0 then
			return
		end
		local entries = m[ENTRIES]
		local arr, off, n = entries[1], entries[2], entries[3]
		if d < n - 1 then
			tmove(arr, off + d + 1, off + n - 1, off + d)
		end
		arr[off + n - 1] = nil
		entries[3] = n - 1
		if m[INDEX] ~= nil then
			buildIndex(m)
		end
	end

	P.SymbolMap__Clone = function(m)
		if m == nil then
			return nil
		end
		local entries = m[ENTRIES]
		local cEntries
		if entries ~= nil and entries[3] > 0 then
			local n = entries[3]
			local a = tnew(n, 0)
			tmove(entries[1], entries[2], entries[2] + n - 1, 1, a)
			cEntries = { a, 1, n, n }
		end
		local clone = setmetatable({ cEntries, nil }, SymbolMapMT)
		if cEntries ~= nil and cEntries[3] > LINEAR_MAX then
			buildIndex(clone)
		end
		return clone
	end

	P.SymbolMap__Clear = function(m)
		if m ~= nil then
			local entries = m[ENTRIES]
			if entries ~= nil and entries[3] ~= 0 then
				local arr, off, n = entries[1], entries[2], entries[3]
				for i = 0, n - 1 do
					arr[off + i] = nil
				end
				entries[3] = 0
				m[INDEX] = nil
			end
		end
	end
end
