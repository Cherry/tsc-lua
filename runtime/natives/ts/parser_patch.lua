-- Fast Parser mark/rewind/lookAhead: avoids embedcopy, redundant ParserState.clone on
-- immutable snapshots, and no-op slice() calls on rewind when diagnostic/jsdoc lengths did not
-- change. lookAhead pools its ParserState table so speculative lookaheads allocate nothing.
-- overrides: Parser__mark Parser__rewind Parser__lookAhead
local rt = require('rt')
local tnew = require('table.new')
local setmetatable = setmetatable
local dupslice, slice0, reslice = rt.dupslice, rt.slice0, rt.reslice

return function(P)
	local scanner = rt.import('ts.scanner')
	local key = rt.fieldkey
	local PS, PR, SS = P.ParserState, P.Parser, scanner.ScannerState

	-- Build struct ops first, then make ParserState.clone a no-op: mark() snapshots are never mutated.
	PS.zero()
	PS.clone = function(x)
		return x
	end
	local psMT = PS.pmt

	-- ScannerState slots (flattened into both Scanner and ParserState).
	local S1 = key(SS, 'pos')
	local S2 = key(SS, 'fullStartPos')
	local S3 = key(SS, 'tokenStart')
	local S4 = key(SS, 'token')
	local S5 = key(SS, 'tokenValue')
	local S6 = key(SS, 'tokenFlags')
	local S7 = key(SS, 'commentDirectives')
	local S8 = key(SS, 'skipJSDocLeadingAsterisks')

	-- ParserState own slots.
	local PS_CTX = key(PS, 'contextFlags')
	local PS_DL = key(PS, 'diagnosticsLen')
	local PS_JDL = key(PS, 'jsDiagnosticsLen')
	local PS_JIL = key(PS, 'jsdocInfosLen')
	local PS_RCL = key(PS, 'reparsedClonesLen')
	local PS_AWAIT = key(PS, 'statementHasAwaitIdentifier')
	local PS_ERR = key(PS, 'hasParseError')
	local PS_CJS = key(PS, 'commonJSModuleIndicator')
	local PS_JCJS = key(PS, 'jsdocHasCommonJSConstruct')

	-- Parser own slots.
	local P_SCAN = key(PR, 'scanner')
	local P_DIAG = key(PR, 'diagnostics')
	local P_JDIAG = key(PR, 'jsDiagnostics')
	local P_TOK = key(PR, 'token')
	local P_CTX = key(PR, 'contextFlags')
	local P_AWAIT = key(PR, 'statementHasAwaitIdentifier')
	local P_ERR = key(PR, 'hasParseError')
	local P_JINFO = key(PR, 'jsdocInfos')
	local P_RCLONE = key(PR, 'reparsedClones')
	local P_CJS = key(PR, 'commonJSModuleIndicator')
	local P_JCJS = key(PR, 'jsdocHasCommonJSConstruct')

	local jsdocZero = rt.zerofn(P.JSDocInfo)

	local function fillState(st, p)
		local s = p[P_SCAN]
		st[S1] = s[S1]
		st[S2] = s[S2]
		st[S3] = s[S3]
		st[S4] = s[S4]
		st[S5] = s[S5]
		st[S6] = s[S6]
		local dirs = s[S7]
		st[S7] = dirs ~= nil and dupslice(dirs) or nil
		st[S8] = s[S8]
		st[PS_CTX] = p[P_CTX]
		local d = p[P_DIAG]
		st[PS_DL] = d ~= nil and d[3] or 0
		local jd = p[P_JDIAG]
		st[PS_JDL] = jd ~= nil and jd[3] or 0
		local ji = p[P_JINFO]
		st[PS_JIL] = ji ~= nil and ji[3] or 0
		local rc = p[P_RCLONE]
		st[PS_RCL] = rc ~= nil and rc[3] or 0
		st[PS_AWAIT] = p[P_AWAIT]
		st[PS_ERR] = p[P_ERR]
		st[PS_CJS] = p[P_CJS]
		st[PS_JCJS] = p[P_JCJS]
		return st
	end

	P.Parser__mark = function(p)
		return fillState(setmetatable(tnew(17, 0), psMT), p)
	end

	P.Parser__rewind = function(p, state)
		local s = p[P_SCAN]
		s[S1] = state[S1]
		s[S2] = state[S2]
		s[S3] = state[S3]
		local tok = state[S4]
		s[S4] = tok
		s[S5] = state[S5]
		s[S6] = state[S6]
		local dirs = state[S7]
		s[S7] = dirs ~= nil and dupslice(dirs) or nil
		s[S8] = state[S8]
		p[P_TOK] = tok
		p[P_CTX] = state[PS_CTX]
		local d, dl = p[P_DIAG], state[PS_DL]
		if d ~= nil and d[3] ~= dl then
			p[P_DIAG] = slice0(d, 0, dl)
		end
		local jd, jdl = p[P_JDIAG], state[PS_JDL]
		if jd ~= nil and jd[3] ~= jdl then
			p[P_JDIAG] = slice0(jd, 0, jdl)
		end
		local ji, jil = p[P_JINFO], state[PS_JIL]
		if ji ~= nil and ji[3] ~= jil then
			p[P_JINFO] = reslice(ji, 0, jil, jsdocZero)
		end
		local rc, rcl = p[P_RCLONE], state[PS_RCL]
		if rc ~= nil and rc[3] ~= rcl then
			p[P_RCLONE] = slice0(rc, 0, rcl)
		end
		p[P_AWAIT] = state[PS_AWAIT]
		p[P_ERR] = state[PS_ERR]
		p[P_CJS] = state[PS_CJS]
		p[P_JCJS] = state[PS_JCJS]
	end

	local pool, poolN = {}, 0
	P.Parser__lookAhead = function(p, callback)
		local state
		if poolN > 0 then
			state = pool[poolN]
			pool[poolN] = nil
			poolN = poolN - 1
		else
			state = setmetatable(tnew(17, 0), psMT)
		end
		fillState(state, p)
		local result = callback(p)
		P.Parser__rewind(p, state)
		if poolN < 16 then
			state[S5] = ''
			state[S7] = nil
			state[PS_CJS] = nil
			poolN = poolN + 1
			pool[poolN] = state
		end
		return result
	end
end
