-- scanASCIIWhile calls a predicate for every byte. Predicates that capture nothing are created
-- once per module, so the same closure comes back on every call: after seeing it twice, its
-- ASCII class is recorded as a 256-byte FFI lookup table (bytes >= 128 are 0), and the scan
-- runs as a tight JIT-compiled byte loop with no C/pattern call and no trace aborts.
-- overrides: Scanner__scanASCIIWhile
local rt = require('rt')
local ffi = require('ffi')
local sbyte = string.byte
local ffi_new = ffi.new
local u8_256 = ffi.typeof('uint8_t[256]')

return function(P)
	-- The scanner's fields, its flattened ScannerState's included, are numbered slots.
	local TEXT, POS, END = rt.fieldkey(P.Scanner, 'text'), rt.fieldkey(P.Scanner, 'pos'), rt.fieldkey(P.Scanner, 'end')
	local tables = setmetatable({}, { __mode = 'k' })
	local seen = setmetatable({}, { __mode = 'k' })

	local function buildTable(pred)
		local tbl = ffi_new(u8_256)
		local any = false
		for b = 0, 127 do
			if pred(b) then
				tbl[b] = 1
				any = true
			end
		end
		if not any then
			return false
		end
		return tbl
	end

	P.Scanner__scanASCIIWhile = function(s, pred)
		local tbl = tables[pred]
		if tbl == nil then
			if seen[pred] then
				tbl = buildTable(pred)
				tables[pred] = tbl
			else
				seen[pred] = true
			end
		end
		if tbl == false then
			return
		end
		local text, i, stop = s[TEXT], s[POS], s[END]
		if tbl then
			while i < stop and tbl[sbyte(text, i + 1)] ~= 0 do
				i = i + 1
			end
			s[POS] = i
			return
		end
		while i < stop do
			local b = sbyte(text, i + 1)
			if b >= 128 or not pred(b) then
				break
			end
			i = i + 1
		end
		s[POS] = i
	end
end
