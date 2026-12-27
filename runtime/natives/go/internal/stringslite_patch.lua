-- Native string search/prefix/suffix/cut operations for internal/stringslite using Lua's C
-- string.find(..., true) and string.sub instead of transpiled byte-by-byte Go loops.
-- overrides: Index IndexByte HasPrefix HasSuffix Cut CutPrefix CutSuffix TrimPrefix TrimSuffix
local sfind, ssub, schar = string.find, string.sub, string.char

return function(P)
	P.HasPrefix = function(s, prefix)
		local n = #prefix
		return n == 0 or (#s >= n and ssub(s, 1, n) == prefix)
	end

	P.HasSuffix = function(s, suffix)
		local n = #suffix
		local m = #s
		return n == 0 or (m >= n and ssub(s, m - n + 1) == suffix)
	end

	P.IndexByte = function(s, c)
		local i = sfind(s, schar(c), 1, true)
		return i and i - 1 or -1
	end

	P.Index = function(s, substr)
		if #substr == 0 then
			return 0
		end
		local i = sfind(s, substr, 1, true)
		return i and i - 1 or -1
	end

	P.Cut = function(s, sep)
		if #sep == 0 then
			return '', s, true
		end
		local i = sfind(s, sep, 1, true)
		if i == nil then
			return s, '', false
		end
		return ssub(s, 1, i - 1), ssub(s, i + #sep), true
	end

	P.CutPrefix = function(s, prefix)
		local n = #prefix
		if n == 0 then
			return s, true
		end
		if #s >= n and ssub(s, 1, n) == prefix then
			return ssub(s, n + 1), true
		end
		return s, false
	end

	P.CutSuffix = function(s, suffix)
		local n = #suffix
		if n == 0 then
			return s, true
		end
		local m = #s
		if m >= n and ssub(s, m - n + 1) == suffix then
			return ssub(s, 1, m - n), true
		end
		return s, false
	end

	P.TrimPrefix = function(s, prefix)
		local n = #prefix
		if n > 0 and #s >= n and ssub(s, 1, n) == prefix then
			return ssub(s, n + 1)
		end
		return s
	end

	P.TrimSuffix = function(s, suffix)
		local n = #suffix
		local m = #s
		if n > 0 and m >= n and ssub(s, m - n + 1) == suffix then
			return ssub(s, 1, m - n)
		end
		return s
	end
end
