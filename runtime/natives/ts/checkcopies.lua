-- Type checking in copies of the process. Go checks a program's files on several threads; Lua
-- has one. So for a plain `--noEmit` compilation the program is built and bound once, with a
-- single checker, and then the process is copied (fork, or its Windows equivalent): the copies
-- share everything built so far and each checks a share of the files, carrying on from the
-- same checker. A copy writes the diagnostics it found to a file and exits, and the original
-- reports them. A file is checked by one checker either way, as `tsc --singleThreaded` does.
-- An incremental `--noEmit` compilation has tsc's four checkers, and each process runs whole ones.
-- A copy that fails for any reason only costs time: the original checks its files itself.
-- The memory is shared for as long as nothing writes to it, so the compilation collects only
-- young objects (collectgarbage('young'), added to the LuaJIT in vendor/): what the program
-- was built from stays untouched, and each process still frees its own garbage. See
-- "Checking in copies of the process" in docs/RUNTIME.md.
local rt = require('rt')
local native = require('tscnative')
local sformat, sbyte, tconcat = string.format, string.byte, table.concat

local W = {}

-- The compilation in progress when it may check in copies:
--   count              how many processes may check, the original included
--   copies[j]          { handle, out } for copy j
--   program, checked   set once the program's files have been checked
-- An incremental compilation shares whole checkers instead (see "Incremental compilations"):
--   incremental        true
--   collecting         whether the diagnostics are being gathered, which is as far as a copy goes
--   elsewhere[checker] what a checker that ran in a copy found, while this process has not run it
--   mine, out          in a copy: the groups it checked, by checker, and the file it reports to
local session

local megabyte = 2 ^ 20
-- The weight of the files (see weightOf) that an incremental compilation makes another copy for.
local smallestShare = 2000
-- Megabytes a process allocates between collections of its young objects (TSCLUA_GC_YOUNG).
local nursery = tonumber(os.getenv('TSCLUA_GC_YOUNG') or '') or 64
local trace = os.getenv('TSCLUA_CHECK_DEBUG') and function(...)
	io.stderr:write('tsc-lua check: ', sformat(...), '\n')
end or function() end

local function tempDir()
	return os.getenv('TEMP') or os.getenv('TMP') or os.getenv('TMPDIR') or '/tmp'
end

-- A Lua string literal on one line: control and non-ASCII bytes are written as escapes.
local function quote(s)
	return '"' .. s:gsub('[%c"\\\127-\255]', function(c)
		return sformat('\\%03d', sbyte(c))
	end) .. '"'
end

function W.install(P)
	local ast, checker, diagnostics = package.loaded['ts.ast'], package.loaded['ts.checker'], package.loaded['ts.diagnostics']
	local core = package.loaded['ts.core']
	local D = ast.Diagnostic
	local key = rt.fieldkey
	local POOL, FILES = key(P.Program, 'compilerCheckerPool'), key(P.Program, 'files')
	local CHECKERS, CHECKER_OF = key(P.checkerPool, 'checkers'), key(P.checkerPool, 'fileAssociations')
	local PACKAGE_DIRECTORY = key(package.loaded['ts.packagejson'].InfoCacheEntry, 'name')
	local IS_DECLARATION = key(ast.SourceFile, 'IsDeclarationFile')
	local NODE_COUNT = key(ast.SourceFile, 'NodeCount')
	local DEFERRED = key(checker.Checker, 'deferredDiagnosticCallbacks')
	local COUNTS = {
		s = key(checker.Checker, 'SymbolCount'),
		t = key(checker.Checker, 'TypeCount'),
		i = key(checker.Checker, 'TotalInstantiationCount'),
	}
	local D_FILE, D_POS, D_END, D_CODE, D_CATEGORY = key(D, 'file'), key(D, 'pos'), key(D, 'end'), key(D, 'code'), key(D, 'category')
	local D_SOURCE, D_MESSAGE, D_TEXT, D_KEY = key(D, 'source'), key(D, 'message'), key(D, 'messageText'), key(D, 'messageKey')
	local D_ARGS, D_CHAIN, D_RELATED = key(D, 'messageArgs'), key(D, 'messageChain'), key(D, 'relatedInformation')
	local D_UNNECESSARY, D_DEPRECATED, D_SKIPPED = key(D, 'reportsUnnecessary'), key(D, 'reportsDeprecated'), key(D, 'skippedOnNoEmit')
	local D_REPOPULATE = key(D, 'repopulateInfo')
	local R = ast.RepopulateDiagnosticInfo
	local R_KIND, R_REFERENCE, R_MODE, R_PACKAGE = key(R, 'Kind'), key(R, 'ModuleReference'), key(R, 'Mode'), key(R, 'PackageName')

	local function hasExactly(T, known)
		for _, field in ipairs(T.fields) do
			if not known[field[3]] then
				return false
			end
			known[field[3]] = nil
		end
		return next(known) == nil
	end

	-- A diagnostic field this file does not know about would be lost between processes, so
	-- copies are only used while the structs have exactly the fields written below.
	W.supported = hasExactly(D, {
		file = true,
		loc = true,
		code = true,
		category = true,
		source = true,
		message = true,
		messageText = true,
		messageKey = true,
		messageArgs = true,
		messageChain = true,
		relatedInformation = true,
		reportsUnnecessary = true,
		reportsDeprecated = true,
		skippedOnNoEmit = true,
		repopulateInfo = true,
	}) and hasExactly(R, { Kind = true, ModuleReference = true, Mode = true, PackageName = true })

	local writeDiagnostics

	local function writeDiagnostic(out, d)
		out[#out + 1] = sformat('{p=%d,e=%d,c=%d,g=%d,', d[D_POS], d[D_END], d[D_CODE], d[D_CATEGORY])
		if d[D_FILE] ~= nil then
			out[#out + 1] = 'f=' .. quote(ast.SourceFile__FileName(d[D_FILE])) .. ','
		end
		if d[D_SOURCE] ~= '' then
			out[#out + 1] = 's=' .. quote(d[D_SOURCE]) .. ','
		end
		local message = d[D_MESSAGE]
		if message == nil then
			out[#out + 1] = 'n=true,'
		elseif d[D_CODE] == -1 then
			-- An ad hoc message exists only in the process that made it.
			out[#out + 1] = 'm=' .. quote(diagnostics.Message__String(message)) .. ','
		end
		if d[D_TEXT] ~= '' then
			out[#out + 1] = 't=' .. quote(d[D_TEXT]) .. ','
		end
		if d[D_KEY] ~= '' then
			out[#out + 1] = 'k=' .. quote(d[D_KEY]) .. ','
		end
		local args = d[D_ARGS]
		if args ~= nil then
			out[#out + 1] = 'a={'
			for i = 0, args[3] - 1 do
				out[#out + 1] = quote(args[1][args[2] + i]) .. ','
			end
			out[#out + 1] = '},'
		end
		if d[D_CHAIN] ~= nil then
			out[#out + 1] = 'h='
			writeDiagnostics(out, d[D_CHAIN])
			out[#out + 1] = ','
		end
		if d[D_RELATED] ~= nil then
			out[#out + 1] = 'r='
			writeDiagnostics(out, d[D_RELATED])
			out[#out + 1] = ','
		end
		if d[D_UNNECESSARY] then
			out[#out + 1] = 'u=true,'
		end
		if d[D_DEPRECATED] then
			out[#out + 1] = 'x=true,'
		end
		if d[D_SKIPPED] then
			out[#out + 1] = 'o=true,'
		end
		local info = d[D_REPOPULATE]
		if info ~= nil then
			out[#out + 1] =
				sformat('i={k=%d,r=%s,m=%d,p=%s},', info[R_KIND], quote(info[R_REFERENCE]), info[R_MODE], quote(info[R_PACKAGE]))
		end
		out[#out + 1] = '}'
	end

	-- Writes a slice of diagnostics (or nil) as a Lua list.
	function writeDiagnostics(out, list)
		out[#out + 1] = '{'
		if list ~= nil then
			for i = 0, list[3] - 1 do
				writeDiagnostic(out, list[1][list[2] + i])
				out[#out + 1] = ','
			end
		end
		out[#out + 1] = '}'
	end

	local readDiagnostics

	local function strings(list)
		if list == nil then
			return nil
		end
		return { list, 1, #list, #list }
	end

	local function readDiagnostic(s, t)
		local d = D.zero()
		if t.f ~= nil then
			d[D_FILE] = assert(s.fileByName[t.f], 'diagnostic in an unknown file')
		end
		d[D_POS], d[D_END], d[D_CODE], d[D_CATEGORY] = t.p, t.e, t.c, t.g
		d[D_SOURCE], d[D_TEXT], d[D_KEY] = t.s or '', t.t or '', t.k or ''
		if t.m ~= nil then
			d[D_MESSAGE] = diagnostics.NewAdHocMessage(t.m)
		elseif not t.n then
			d[D_MESSAGE] = assert(diagnostics.keyToMessage(d[D_KEY]), 'unknown diagnostic message')
		end
		d[D_ARGS] = strings(t.a)
		if t.h ~= nil then
			d[D_CHAIN] = readDiagnostics(s, t.h)
		end
		if t.r ~= nil then
			d[D_RELATED] = readDiagnostics(s, t.r)
		end
		d[D_UNNECESSARY], d[D_DEPRECATED], d[D_SKIPPED] = t.u == true, t.x == true, t.o == true
		if t.i ~= nil then
			local info = R.zero()
			info[R_KIND], info[R_REFERENCE], info[R_MODE], info[R_PACKAGE] = t.i.k, t.i.r, t.i.m, t.i.p
			d[D_REPOPULATE] = info
		end
		return d
	end

	-- Turns a list written by writeDiagnostics back into a slice of diagnostics.
	function readDiagnostics(s, list)
		local n = #list
		local a = {}
		for i = 1, n do
			a[i] = readDiagnostic(s, list[i])
		end
		return { a, 1, n, n }
	end

	-- Writes what a copy found: a line per file (S: its diagnostics, D: its declaration
	-- diagnostics), the checker's global diagnostics (G), its counters (C) and timing (T).
	-- Each line is a Lua literal, so one huge result cannot outgrow a single chunk's constants.
	local function writeResult(path, fileCount, semantic, globals, declaration, c, seconds, megabytes)
		local out = {}
		local function section(kind, lists)
			for index, list in pairs(lists) do
				out[#out + 1] = kind .. ' ' .. index .. ' '
				writeDiagnostics(out, list or nil)
				out[#out + 1] = '\n'
			end
		end
		section('S', semantic)
		section('G', { [0] = globals or false })
		section('D', declaration)
		out[#out + 1] = sformat('C 0 {s=%d,t=%d,i=%d}\n', c[COUNTS.s], c[COUNTS.t], c[COUNTS.i])
		out[#out + 1] = sformat('T 0 {t=%.3f,m=%.0f}\n', seconds, megabytes)
		-- A result without this line was cut short.
		out[#out + 1] = 'end ' .. fileCount .. '\n'
		local f = assert(io.open(path, 'wb'))
		f:write(tconcat(out))
		f:close()
	end

	-- Waits for copy j and returns what it wrote, or nil when it failed. declared lists the files
	-- with declaration diagnostics in the order the copy worked them out.
	local function readResult(s, j)
		local copy = s.copies[j]
		local code = native.wait(copy.handle)
		copy.handle = nil
		local result
		local f = code == 0 and io.open(copy.out, 'rb')
		if f then
			local data = f:read('*a')
			f:close()
			local parsed = { S = {}, G = {}, D = {}, C = {}, T = {}, P = {}, declared = {} }
			local complete = false
			local fileCount = 0
			-- Every diagnostic is read here, so a damaged result is rejected as a whole.
			local ok = pcall(function()
				for line in data:gmatch('[^\n]+') do
					local kind, index, body = line:match('^(%u) (%d+) (.*)$')
					if kind ~= nil then
						local value = assert(load('return ' .. body, '=copy', 't', {}))()
						if (kind == 'S' or kind == 'G' or kind == 'D') and value then
							value = readDiagnostics(s, value)
						end
						parsed[kind][tonumber(index)] = value
						if kind == 'S' then
							fileCount = fileCount + 1
						elseif kind == 'D' then
							parsed.declared[#parsed.declared + 1] = tonumber(index)
						end
					elseif line == 'end ' .. s.files[3] then
						complete = true
					end
				end
			end)
			if ok and complete then
				result = parsed
				trace('copy %d checked %d files in %.2fs and allocated %d MB', j, fileCount, parsed.T[0].t, parsed.T[0].m)
			end
		end
		if result == nil then
			trace('copy %d exited with %s and no usable result', j, tostring(code))
		end
		os.remove(copy.out)
		return result
	end

	local declarationDiagnostics = P.Program__getDeclarationDiagnosticsForFile

	-- How much work a file is to check. Declaration files (.d.ts) check much faster per node than
	-- source files, while small source files still carry per-file checking overhead.
	local function weightOf(p, file)
		if P.Program__SkipTypeChecking(p, file, false) then
			return 0
		end
		local nodes = file[NODE_COUNT] or 0
		if file[IS_DECLARATION] then
			return math.floor(nodes / 16) + 10
		end
		return nodes + 250
	end

	-- Divides the files into count runs of consecutive files.
	local function runsOf(s, p, count)
		local files = s.files
		local fa, fo, n = files[1], files[2], files[3]
		local weight, total = {}, 0
		for i = 0, n - 1 do
			weight[i] = weightOf(p, fa[fo + i])
			total = total + weight[i]
		end
		local runs = {}
		local low, size = 0, 0
		for i = 0, n - 1 do
			size = size + weight[i]
			local full = #runs < count - 1 and size >= total * (#runs + 1) / count
			if i == n - 1 or (full and size < total) then
				runs[#runs + 1] = { low, i }
				low = i + 1
			end
		end
		return runs
	end

	-- Whether the machine still has memory for this process to keep what it works out.
	local function memoryToSpare(s)
		local available, _, commit = native.memory()
		if available == nil then
			return true
		end
		return available > s.floor and (commit == nil or commit > s.floor)
	end

	-- What a copy does: its run of files, then what the original would ask its checker.
	local function runCopy(s, p, out, run)
		local fa, fo = s.files[1], s.files[2]
		local c = s.checker
		local started, heap = native.monotime(), collectgarbage('count')
		local semantic, clean = {}, true
		for i = run[1], run[2] do
			-- What a copy leaves is checked by the original once the copies are gone.
			if not memoryToSpare(s) then
				break
			end
			local found = s.collect(s.ctx, c, fa[fo + i])
			semantic[i] = found or false
			if found ~= nil and found[3] > 0 then
				clean = false
			end
		end
		local globals = checker.Checker__GetGlobalDiagnostics(c)
		-- Declaration diagnostics are only asked for when nothing else was reported.
		local declaration = {}
		if clean and s.declarations then
			for i in pairs(semantic) do
				if not fa[fo + i][IS_DECLARATION] then
					declaration[i] = declarationDiagnostics(p, s.ctx, fa[fo + i]) or false
				end
			end
		end
		local allocated = (collectgarbage('count') - heap) / 1024
		writeResult(out, s.files[3], semantic, globals, declaration, c, native.monotime() - started, allocated)
	end

	-- How many copies of this process there is memory for.
	local function copyCount(s)
		local copies = s.count - 1
		local available, total, commit = native.memory()
		if available == nil then
			return copies
		end
		-- Below this much free memory a copy takes no more files, so the machine stays usable.
		s.floor = math.max(2048 * megabyte, total / 8)
		local heap = collectgarbage('count') * 1024
		-- A copy shares this heap but writes to part of it (up to a quarter, on the benchmark
		-- apps), and has young objects and what it works out besides.
		copies = math.min(copies, math.floor((available - s.floor) / (heap / 4 + (nursery + 64) * megabyte)))
		if commit ~= nil then
			-- Windows commits the whole heap again for each copy, shared or not.
			copies = math.min(copies, math.floor((commit - s.floor) / (heap * 1.2)))
		end
		return math.max(copies, 0)
	end

	-- Works out the declaration diagnostics of a run this process checked while the copies are still
	-- busy. The program keeps them for when they are asked for, unless something was reported.
	local function declareRun(s, p, run, found)
		if not s.declarations then
			return
		end
		for i = run[1], run[2] do
			if found[i] and found[i][3] > 0 then
				return
			end
		end
		for i = run[1], run[2] do
			declarationDiagnostics(p, s.ctx, s.files[1][s.files[2] + i])
		end
	end

	-- Makes copy j of this process. Returns true in the copy, with the file it reports to, false in
	-- the original, and nil when there is no copy.
	local function copyProcess(s, j)
		io.stdout:flush()
		io.stderr:flush()
		local pid = native.getpid()
		local out = sformat('%s/tsc-lua-%d-%d.txt', tempDir(), pid, j)
		local handle = native.fork()
		if handle == 0 then
			if native.os ~= 'windows' then
				native.watchparent(pid)
			end
			return true, out
		end
		if handle == nil then
			trace('copy %d could not be made', j)
			return nil
		end
		s.copies[j] = { handle = handle, out = out }
		return false
	end

	-- Checks every file, sharing the work with copies of this process.
	local function forkCheck(s, p)
		local files = s.files
		local fa, fo, n = files[1], files[2], files[3]
		local c = s.checker
		local found = {}
		local function check(i)
			found[i] = s.collect(s.ctx, c, fa[fo + i]) or false
		end
		-- Everything made so far becomes old, garbage included (see W.begin), and each process
		-- collects what it makes from here on.
		collectgarbage('young', nursery * 1024)
		local runs = runsOf(s, p, copyCount(s) + 1)
		s.declarations = core.CompilerOptions__GetEmitDeclarations(P.Program__Options(p))
		-- The counters a copy reports include what its checker counted before the copy was made.
		s.base = { s = c[COUNTS.s], t = c[COUNTS.t], i = c[COUNTS.i] }
		if #runs > 1 then
			for j = 1, #runs - 1 do
				local isCopy, out = copyProcess(s, j)
				if isCopy then
					-- An error is the original's to report: it meets it checking this copy's files.
					local ok = pcall(runCopy, s, p, out, runs[j + 1])
					native.exit(ok and 0 or 1)
				elseif isCopy == nil then
					break
				end
			end
			local started = native.monotime()
			for i = runs[1][1], runs[1][2] do
				check(i)
			end
			trace(
				'the original checked %d files in %.2fs, with %d copies',
				runs[1][2] - runs[1][1] + 1,
				native.monotime() - started,
				#s.copies
			)
			declareRun(s, p, runs[1], found)
			for j = 1, #s.copies do
				local result = readResult(s, j)
				if result ~= nil then
					for i, list in pairs(result.S) do
						found[i] = list
						s.declaration[i] = result.D[i]
						s.remote[i] = true
					end
					s.globals[#s.globals + 1] = result.G[0]
					s.counts[#s.counts + 1] = result.C[0]
				end
			end
		end
		-- Whatever no process reported (a copy failed or stopped, or there were none) is checked here.
		for i = 0, n - 1 do
			if found[i] == nil then
				check(i)
			end
		end
		return found
	end

	-- Incremental compilations ------------------------------------------------------------------
	--
	-- What a checker reports can depend on what it checked before, and `.tsbuildinfo` keeps what each
	-- checker found. So these keep tsc's four checkers, which share nothing that affects a result, and
	-- a process runs whole checkers, each over the files and in the order forEachCheckerGroupDo would.

	-- What each checker has to check: files are indices into sourceFiles, in order.
	local function checkerGroups(p, sourceFiles)
		local checkers = p[POOL][CHECKERS]
		local indices = P.checkerPool__groupFilesByChecker(p[POOL], sourceFiles)
		local groups = {}
		for j = 0, checkers[3] - 1 do
			local group = { index = j, checker = checkers[1][checkers[2] + j], files = {}, weight = 0, declared = {}, asked = 0 }
			local list = indices[1][indices[2] + j]
			for k = 0, rt.len(list) - 1 do
				local i = list[1][list[2] + k]
				group.files[k + 1] = i
				group.weight = group.weight + weightOf(p, sourceFiles[1][sourceFiles[2] + i])
			end
			groups[j + 1] = group
		end
		return groups
	end

	-- Divides the checkers between processes, the one with most to check first. The original, which
	-- is the first process, also gets those with nothing to check.
	local function shareOut(s, groups)
		local busy, idle, total = {}, {}, 0
		for _, group in ipairs(groups) do
			total = total + group.weight
			local list = group.weight > 0 and busy or idle
			list[#list + 1] = group
		end
		table.sort(busy, function(a, b)
			if a.weight ~= b.weight then
				return a.weight > b.weight
			end
			return a.index < b.index
		end)
		local shares = {}
		for j = 1, math.min(copyCount(s) + 1, #busy, math.floor(total / smallestShare) + 1) do
			shares[j] = { weight = 0 }
		end
		for _, group in ipairs(busy) do
			local least = shares[1]
			for _, share in ipairs(shares) do
				if share.weight < least.weight then
					least = share
				end
			end
			least[#least + 1] = group
			least.weight = least.weight + group.weight
		end
		for _, group in ipairs(shares[1] and idle or {}) do
			table.insert(shares[1], group)
		end
		return shares
	end

	-- Runs a checker over its files. Returns false when a copy has to stop for lack of memory.
	local function runChecker(s, group, found)
		for _, i in ipairs(group.files) do
			if s.out ~= nil and not memoryToSpare(s) then
				return false
			end
			found[i] = s.collect(s.ctx, group.checker, s.files[1][s.files[2] + i]) or false
		end
		return true
	end

	-- What the compilation can ask about a checker as it is now: its global diagnostics, its counters
	-- and the package.json files looked up for it, which `.tsbuildinfo` lists. Returns nil while it has
	-- deferred diagnostics: asking for the global ones adds those, which would be too soon in a copy.
	local function stateOf(s, c)
		if rt.len(c[DEFERRED]) > 0 then
			return nil
		end
		local counts = { s = c[COUNTS.s], t = c[COUNTS.t], i = c[COUNTS.i] }
		local globals = checker.Checker__GetGlobalDiagnostics(c)
		local packages = {}
		P.Program__PackageJsonCacheEntries(s.program, function(directory, entry)
			if not s.packages[directory] then
				s.packages[directory] = true
				packages[#packages + 1] = entry[PACKAGE_DIRECTORY]
			end
			return true
		end)
		return { globals = globals, counts = counts, packages = packages }
	end

	-- Ends a copy once it has written what its checkers found. A checker it did not finish is left out:
	-- the original runs that one from the start, since part of its results would not fit a new run.
	local function report(s)
		local function write()
			local out = {}
			local function line(kind, index, list)
				out[#out + 1] = kind .. ' ' .. index .. ' '
				if list == nil or list == false then
					out[#out + 1] = 'false'
				else
					writeDiagnostics(out, list)
				end
				out[#out + 1] = '\n'
			end
			local function state(index, found)
				line('G', index, found.globals)
				local c = found.counts
				out[#out + 1] = sformat('C %d {s=%d,t=%d,i=%d}\n', index, c.s, c.t, c.i)
				out[#out + 1] = 'P ' .. index .. ' {'
				for _, directory in ipairs(found.packages) do
					out[#out + 1] = quote(directory) .. ','
				end
				out[#out + 1] = '}\n'
			end
			local indexOf, files = {}, s.program[FILES]
			for i = 0, files[3] - 1 do
				indexOf[files[1][files[2] + i]] = i
			end
			for _, group in pairs(s.mine) do
				for _, i in ipairs(group.files) do
					line('S', i, s.found[i])
				end
				state(2 * group.index, group.checked)
				local final = #group.declared > 0 and stateOf(s, group.checker)
				if final then
					for _, declared in ipairs(group.declared) do
						line('D', indexOf[declared.file], declared.found)
					end
					state(2 * group.index + 1, final)
				end
			end
			local allocated = (collectgarbage('count') - s.heap) / 1024
			out[#out + 1] = sformat('T 0 {t=%.3f,m=%.0f}\n', native.monotime() - s.started, allocated)
			-- A result without this line was cut short.
			out[#out + 1] = 'end ' .. s.files[3] .. '\n'
			local f = assert(io.open(s.out, 'wb'))
			f:write(tconcat(out))
			f:close()
		end
		native.exit(pcall(write) and 0 or 1)
	end

	-- What a copy does first: its share of the checkers. It then goes on as the original does, with
	-- nothing found in the other files, until the diagnostics have been gathered.
	local function checkShare(s, share, found)
		s.started, s.heap = native.monotime(), collectgarbage('count')
		s.mine, s.found = {}, found
		for _, group in ipairs(share) do
			if not runChecker(s, group, found) then
				report(s)
			end
			group.checked = stateOf(s, group.checker)
			if group.checked ~= nil then
				s.mine[group.checker] = group
			end
		end
	end

	-- Calls f, which only uses checkers that this process has run.
	local function here(s, f, ...)
		local elsewhere = s.elsewhere
		s.elsewhere = nil
		local result = f(...)
		s.elsewhere = elsewhere
		return result
	end

	-- Looks up what a checker in a copy looked up, so that the program knows about it here too.
	local function lookUp(s, packages)
		for _, directory in ipairs(packages) do
			P.Program__GetNearestAncestorDirectoryWithPackageJson(s.program, directory)
		end
	end

	-- Takes over what copy j found for a checker, or returns false when it did not finish that one.
	local function takeOver(s, result, group, found)
		local index = 2 * group.index
		if result == nil or result.C[index] == nil then
			return false
		end
		for _, i in ipairs(group.files) do
			found[i] = result.S[i]
		end
		local function state(k)
			return { globals = result.G[k] or nil, counts = result.C[k], packages = result.P[k] }
		end
		group.checked = state(index)
		if result.C[index + 1] ~= nil then
			group.final = state(index + 1)
			local files = s.program[FILES]
			for _, i in ipairs(result.declared) do
				local file = files[1][files[2] + i]
				if s.program[POOL][CHECKER_OF][file] == group.checker then
					group.declared[#group.declared + 1] = { file = file, found = result.D[i] or nil }
				end
			end
		end
		lookUp(s, group.checked.packages)
		s.elsewhere[group.checker] = group
		return true
	end

	-- Checks the files with each checker in one of several processes. Returns nil when that is not
	-- worthwhile or possible, and they are to be checked as usual.
	local function shareCheckers(s, p, ctx, sourceFiles, collect)
		if s.program ~= nil or not s.collecting or p[POOL] == nil or rt.len(sourceFiles) == 0 then
			return nil
		end
		s.program, s.ctx, s.collect, s.files = p, ctx, collect, sourceFiles
		-- Making a checker merges the globals of files that must already be bound.
		P.Program__bindSourceFiles(p, ctx)
		local shares = shareOut(s, checkerGroups(p, sourceFiles))
		if #shares < 2 then
			return nil
		end
		s.fileByName, s.packages = {}, {}
		local files = p[FILES]
		for i = 0, files[3] - 1 do
			local file = files[1][files[2] + i]
			s.fileByName[ast.SourceFile__FileName(file)] = file
		end
		P.Program__PackageJsonCacheEntries(p, function(directory)
			s.packages[directory] = true
			return true
		end)
		-- Everything made so far becomes old, so that collections leave the shared memory alone.
		collectgarbage('young', nursery * 1024)
		local found = {}
		for j = 2, #shares do
			local isCopy, out = copyProcess(s, j - 1)
			if isCopy then
				s.copies, s.out = {}, out
				-- An error is the original's to report: it meets it running these checkers.
				if not pcall(checkShare, s, shares[j], found) then
					native.exit(1)
				end
				break
			elseif isCopy == nil then
				break
			end
		end
		if s.out == nil then
			local started = native.monotime()
			local count = 0
			for _, group in ipairs(shares[1]) do
				runChecker(s, group, found)
				count = count + #group.files
			end
			trace('the original checked %d files in %.2fs, with %d copies', count, native.monotime() - started, #s.copies)
			s.elsewhere = {}
			local left = {}
			for j = 2, #shares do
				local result = s.copies[j - 1] ~= nil and readResult(s, j - 1) or nil
				for _, group in ipairs(shares[j]) do
					if not takeOver(s, result, group, found) then
						left[#left + 1] = group
					end
				end
			end
			for _, group in ipairs(left) do
				trace('the original checks %d files that no copy finished', #group.files)
				runChecker(s, group, found)
			end
		end
		local n = sourceFiles[3]
		local diagnostics = rt.mkslice(n)
		for i = 0, n - 1 do
			diagnostics[1][diagnostics[2] + i] = found[i] or nil
		end
		return diagnostics
	end

	-- What a checker that ran in a copy would answer now, or nil when the copy did not say.
	local function stateNow(group)
		if group.asked == 0 then
			return group.checked
		elseif group.asked == #group.declared then
			return group.final
		end
		return nil
	end

	-- Does here what a checker did in a copy, for a question that the copy did not answer.
	local function catchUp(s, group)
		trace('checking %d files again, to answer what no copy did', #group.files)
		s.elsewhere[group.checker] = nil
		here(s, function()
			runChecker(s, group, {})
			for k = 1, group.asked do
				declarationDiagnostics(s.program, s.ctx, group.declared[k].file)
			end
		end)
	end

	local function ranElsewhere(s, pool)
		return s ~= nil and s.elsewhere ~= nil and next(s.elsewhere) ~= nil and s.program[POOL] == pool
	end

	-- Every way to a checker goes through this function, so none can be used that has yet to do here
	-- what it did in a copy. The functions below answer what a compilation is known to ask.
	local createCheckers = P.checkerPool__createCheckers
	P.checkerPool__createCheckers = function(pool)
		createCheckers(pool)
		local s = session
		while ranElsewhere(s, pool) do
			local _, group = next(s.elsewhere)
			catchUp(s, group)
		end
	end

	-- The global diagnostics of every checker, or nil when a copy did not say.
	local function globalsOfCheckers(s, pool)
		local all = {}
		local checkers = pool[CHECKERS]
		for j = 0, checkers[3] - 1 do
			local c = checkers[1][checkers[2] + j]
			local group = s.elsewhere[c]
			local globals
			if group == nil then
				globals = checker.Checker__GetGlobalDiagnostics(c)
			else
				local state = stateNow(group)
				if state == nil then
					return nil
				end
				globals = state.globals
			end
			for i = 0, rt.len(globals) - 1 do
				all[#all + 1] = globals[1][globals[2] + i]
			end
		end
		return P.SortAndDeduplicateDiagnostics({ all, 1, #all, #all })
	end

	-- A counter added up over every checker, by a function that does so for those that ran here.
	local function countCheckers(s, p, k, original)
		local extra = 0
		for c, group in pairs(s.elsewhere) do
			local state = stateNow(group)
			if state == nil then
				return original(p)
			end
			extra = extra + state.counts[k] - c[COUNTS[k]]
		end
		return here(s, original, p) + extra
	end

	-- The declaration diagnostics of a file. They can depend on what the checker described before, so
	-- a copy's answers only count while they are asked for in the order it worked them out.
	local function declareIncremental(s, p, ctx, file)
		if s.program ~= p or file[IS_DECLARATION] or (s.out == nil and s.elsewhere == nil) then
			return declarationDiagnostics(p, ctx, file)
		end
		local c = p[POOL][CHECKER_OF][file]
		if s.out ~= nil then
			local group = s.mine[c]
			if group == nil then
				return nil
			end
			if not memoryToSpare(s) then
				for _, each in pairs(s.mine) do
					each.declared = {}
				end
				report(s)
			end
			local ok, found = pcall(declarationDiagnostics, p, ctx, file)
			if not ok then
				native.exit(1)
			end
			group.declared[#group.declared + 1] = { file = file, found = found }
			return found
		end
		local group = s.elsewhere[c]
		if group ~= nil then
			local answer = group.declared[group.asked + 1]
			if answer ~= nil and answer.file == file then
				group.asked = group.asked + 1
				if group.asked == #group.declared then
					lookUp(s, group.final.packages)
				end
				return answer.found
			end
			catchUp(s, group)
		end
		return here(s, declarationDiagnostics, p, ctx, file)
	end

	-- A copy ends where the original would report the diagnostics and write `.tsbuildinfo`.
	local diagnosticsOfProgram = P.GetDiagnosticsOfAnyProgram
	P.GetDiagnosticsOfAnyProgram = function(...)
		local s = session
		if s == nil or not s.incremental then
			return diagnosticsOfProgram(...)
		end
		s.collecting = true
		local found = diagnosticsOfProgram(...)
		s.collecting = false
		if s.out ~= nil then
			report(s)
		end
		return found
	end

	local collectFromFiles = P.Program__collectCheckerDiagnosticsFromFiles
	P.Program__collectCheckerDiagnosticsFromFiles = function(p, ctx, sourceFiles, collect)
		local s = session
		if s ~= nil and s.incremental then
			return shareCheckers(s, p, ctx, sourceFiles, collect) or collectFromFiles(p, ctx, sourceFiles, collect)
		end
		local files = p[FILES]
		local whole = sourceFiles ~= nil and files ~= nil and sourceFiles[1] == files[1] and sourceFiles[3] == files[3]
		if s == nil or s.program ~= nil then
			return collectFromFiles(p, ctx, sourceFiles, collect)
		end
		local pool = p[POOL]
		local list
		if pool ~= nil and whole then
			-- Making a checker merges the globals of files that must already be bound.
			P.Program__bindSourceFiles(p, ctx)
			P.checkerPool__createCheckers(pool)
			list = pool[CHECKERS]
		end
		if list == nil or list[3] ~= 1 then
			-- Not the compilation this was set up for: it checks as usual.
			collectgarbage('young', nursery * 1024)
			return collectFromFiles(p, ctx, sourceFiles, collect)
		end
		s.program, s.ctx, s.collect, s.files, s.checker = p, ctx, collect, sourceFiles, list[1][list[2]]
		s.fileIndex, s.fileByName = {}, {}
		local n = sourceFiles[3]
		for i = 0, n - 1 do
			local file = sourceFiles[1][sourceFiles[2] + i]
			s.fileIndex[file] = i
			s.fileByName[ast.SourceFile__FileName(file)] = file
		end
		local found = forkCheck(s, p)
		s.checked = true
		local diagnostics = rt.mkslice(n)
		local da, base = diagnostics[1], diagnostics[2]
		for i = 0, n - 1 do
			da[base + i] = found[i] or nil
		end
		return diagnostics
	end

	local globalDiagnostics = P.checkerPool__GetGlobalDiagnostics
	P.checkerPool__GetGlobalDiagnostics = function(pool)
		local s = session
		if ranElsewhere(s, pool) then
			return globalsOfCheckers(s, pool) or globalDiagnostics(pool)
		end
		if s == nil or not s.checked or s.program[POOL] ~= pool then
			return globalDiagnostics(pool)
		end
		-- The copies' checkers carried on from this one, so each has global diagnostics of its own.
		local all = {}
		local function add(found)
			if found ~= nil then
				for i = 0, found[3] - 1 do
					all[#all + 1] = found[1][found[2] + i]
				end
			end
		end
		add(checker.Checker__GetGlobalDiagnostics(s.checker))
		for _, theirs in ipairs(s.globals) do
			add(theirs)
		end
		return P.SortAndDeduplicateDiagnostics({ all, 1, #all, #all })
	end

	P.Program__getDeclarationDiagnosticsForFile = function(p, ctx, sourceFile)
		local s = session
		if s ~= nil and s.incremental then
			return declareIncremental(s, p, ctx, sourceFile)
		end
		local i = s ~= nil and s.checked and s.program == p and s.fileIndex[sourceFile]
		if not i or not s.remote[i] then
			return declarationDiagnostics(p, ctx, sourceFile)
		end
		local theirs = s.declaration[i]
		if theirs ~= nil then
			return theirs
		end
		-- This checker has to check the file before it can describe its declarations.
		s.remote[i] = nil
		s.collect(s.ctx, s.checker, sourceFile)
		return declarationDiagnostics(p, ctx, sourceFile)
	end

	-- The statistics add up the checker's counters, and each copy's checker went on counting.
	local function counted(name, k)
		local original = P[name]
		P[name] = function(p)
			local s = session
			if s ~= nil and ranElsewhere(s, p[POOL]) then
				return countCheckers(s, p, k, original)
			end
			local total = original(p)
			if s ~= nil and s.checked and s.program == p then
				for _, theirs in ipairs(s.counts) do
					total = total + theirs[k] - s.base[k]
				end
			end
			return total
		end
	end
	counted('Program__SymbolCount', 's')
	counted('Program__TypeCount', 't')
	counted('Program__InstantiationCount', 'i')
end

local function configured(config, name)
	local core, tsoptions = package.loaded['ts.core'], package.loaded['ts.tsoptions']
	return tsoptions.ParsedCommandLine__CompilerOptions(config)[rt.fieldkey(core.CompilerOptions, name)]
end

local YES = 2 -- core.TSTrue

-- How many processes may work on a compilation with this configuration; 1 means no copies.
local function processCount(config, testing)
	local limit = tonumber(os.getenv('TSCLUA_CHECK_PROCESSES') or '')
	if testing ~= nil or not W.supported or (limit ~= nil and limit < 2) then
		return 1
	end
	-- A copy has only the thread that made it, and these all run a timer thread.
	if os.getenv('TSCLUA_PROFILE') or os.getenv('TSCLUA_MEMLOG') or os.getenv('TSCLUA_HEAPCENSUS') then
		return 1
	end
	if configured(config, 'SingleThreaded') == YES or configured(config, 'GenerateTrace') ~= '' then
		return 1
	end
	return math.min(native.cpucount(), 8, limit or math.huge)
end

-- Whether the copies can share the checking and not only the parsing.
local function sharesChecking(config)
	-- Emit needs every file's checker in one process, and the other modes have their own output.
	if configured(config, 'NoEmit') ~= YES or configured(config, 'NoCheck') == YES or configured(config, 'ListFilesOnly') == YES then
		return false
	end
	if rt.len(package.loaded['ts.tsoptions'].ParsedCommandLine__ContentMappers(config)) > 0 then
		return false
	end
	-- An explicit --checkers asks for that many independent checkers, as Go would run them.
	return configured(config, 'Checkers') == nil
end

-- Whether a copy of this process can run here: one is made that allocates, writes a file and
-- exits. Copying is cheap while the heap is small, and a system where a copy fails or hangs
-- (the Windows call is undocumented) is found out before anything depends on one.
local function copiesWork()
	local out = sformat('%s/tsc-lua-%d-probe.txt', tempDir(), native.getpid())
	io.stdout:flush()
	io.stderr:flush()
	local handle = native.fork()
	if handle == 0 then
		local ok = pcall(function()
			local filler = {}
			for i = 1, 1000 do
				filler[i] = { i }
			end
			local f = assert(io.open(out, 'wb'))
			f:write('copy ', #filler)
			f:close()
		end)
		native.exit(ok and 0 or 1)
	end
	if handle == nil then
		trace('this system cannot copy the process')
		return false
	end
	local code = native.wait(handle, 10000)
	if code == nil then
		native.kill(handle)
		native.wait(handle)
	end
	local f = io.open(out, 'rb')
	local wrote = f ~= nil and f:read('*a')
	if f ~= nil then
		f:close()
		os.remove(out)
	end
	if code ~= 0 or wrote ~= 'copy 1000' then
		trace('a copy of the process did not work (exit %s)', tostring(code))
		return false
	end
	return true
end

-- Called before a compilation that the process exits after. Nearly everything such a
-- compilation keeps it keeps until the end, so it collects only young objects, which is faster
-- and peaks lower than collecting everything. Returns whether it does: tests compile many
-- programs in one process, and a LuaJIT other than the one in vendor/ cannot.
function W.collectYoung(testing)
	return testing == nil and pcall(collectgarbage, 'young', nursery * 1024)
end

-- Called before a compilation that is not watching builds its program.
function W.begin(config, testing, incremental)
	session = nil
	-- Copies share memory only while collections leave old objects alone.
	if not W.collectYoung(testing) then
		return
	end
	local count = processCount(config, testing)
	if count < 2 or not copiesWork() then
		return
	end
	-- Elsewhere the scheduler does this by itself.
	if native.spread ~= nil then
		native.spread(count)
	end
	local parsecopies = require('ts.parsecopies')
	local shared = sharesChecking(config)
	if incremental or not shared then
		if shared then
			session = { count = count, incremental = true, copies = {} }
		end
		parsecopies.begin(count, nursery * 1024, trace)
		return
	end
	-- One checker, which the copies of this process carry on from.
	local core, tsoptions = package.loaded['ts.core'], package.loaded['ts.tsoptions']
	local options = tsoptions.ParsedCommandLine__CompilerOptions(config)
	options[rt.fieldkey(core.CompilerOptions, 'Checkers')] = { v = 1 }
	session = { count = count, copies = {}, declaration = {}, remote = {}, globals = {}, counts = {} }
	-- Garbage freed before the copies are made leaves holes all over the heap, which every
	-- copy then fills, unsharing those pages. So nothing is collected while the program is
	-- built, unless the heap outgrows a quarter of the memory that was free.
	local available = native.memory()
	local building = nursery * 1024
	if available ~= nil then
		building = math.max(building, available / 4 / 1024)
	end
	collectgarbage('young', building)
	parsecopies.begin(count, building, trace)
end

-- Called when the compilation is over: copies whose results were never read are stopped.
function W.finish()
	local s = session
	session = nil
	if s == nil then
		return
	end
	for _, copy in pairs(s.copies) do
		if copy.handle ~= nil then
			native.kill(copy.handle)
			native.wait(copy.handle)
			os.remove(copy.out)
		end
	end
end

return W
