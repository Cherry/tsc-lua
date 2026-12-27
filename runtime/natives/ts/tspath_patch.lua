-- Fast JIT-compilable ASCII lowercasing and PathKey for file paths without pattern matching
-- or allocating []byte slices.
-- overrides: ToFileNameLowerCase CaseSensitivity__PathKey
local sbyte, ssub, slower = string.byte, string.sub, string.lower

return function(P)
	local origToFileNameLowerCase = P.ToFileNameLowerCase

	local function toFileNameLowerCase(fileName)
		local hasUpper = false
		for i = 1, #fileName do
			local b = sbyte(fileName, i)
			if b >= 65 and b <= 90 then
				hasUpper = true
			elseif b >= 128 then
				return origToFileNameLowerCase(fileName)
			end
		end
		if not hasUpper then
			return fileName
		end
		return slower(fileName)
	end

	P.ToFileNameLowerCase = toFileNameLowerCase

	P.CaseSensitivity__PathKey = function(c, path)
		if sbyte(path, 1) == 94 and ssub(path, 1, 11) == '^/~ts-uri~/' then
			if P.GetRootLength(path) == #path and not P.HasTrailingDirectorySeparator(path) then
				return path .. '/'
			end
			return path
		end
		if c == 1 then
			return path
		end
		return toFileNameLowerCase(path)
	end
end
