-- Fast ASCII paths for case folding and case-insensitive comparisons: avoids allocating
-- []byte slices and avoids O(n^2) string slicing per rune in CompareStringsCaseInsensitive.
-- overrides: toLowerASCII toUpperASCII CompareStringsCaseInsensitive IsWhiteSpaceSingleLine IsLineBreak
local sfind, slower, supper = string.find, string.lower, string.upper

return function(P)
	local origCompare = P.CompareStringsCaseInsensitive
	local origIsWS = P.IsWhiteSpaceSingleLine

	P.IsWhiteSpaceSingleLine = function(ch)
		if ch == 32 or ch == 9 or ch == 11 or ch == 12 then
			return true
		end
		if ch < 128 then
			return false
		end
		return origIsWS(ch)
	end

	P.IsLineBreak = function(ch)
		return ch == 10 or ch == 13 or ch == 0x2028 or ch == 0x2029
	end

	P.toLowerASCII = function(str)
		if sfind(str, '[\128-\255]') then
			return '', false
		end
		if not sfind(str, '%u') then
			return str, true
		end
		return slower(str), true
	end

	P.toUpperASCII = function(str)
		if sfind(str, '[\128-\255]') then
			return '', false
		end
		if not sfind(str, '%l') then
			return str, true
		end
		return supper(str), true
	end

	P.CompareStringsCaseInsensitive = function(a, b)
		if a == b then
			return 0
		end
		if not sfind(a, '[\128-\255]') and not sfind(b, '[\128-\255]') then
			local la, lb = slower(a), slower(b)
			if la == lb then
				return 0
			end
			return la < lb and -1 or 1
		end
		return origCompare(a, b)
	end
end
