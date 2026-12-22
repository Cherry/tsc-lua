-- Parsing and binding in copies of the process. Go parses a program's files on several threads.
-- Here the process is copied before the first file is read, and the copies parse and bind the
-- files the original asks for while it resolves their imports. A copy makes its syntax trees in
-- memory shared at the same address in every process, so the original uses them where they are
-- (native/share.h, vendor/luajit/src/lj_region.c). See "Parsing in copies of the process" in
-- docs/RUNTIME.md. A file that no copy could parse is parsed by the original.
local rt = require('rt')
local native = require('tscnative')
local sfind, ssub, sbyte = string.find, string.sub, string.byte

local W = {}

-- What a copy may use of its region: its syntax trees, and garbage from making them.
local REGION = 4 * 2 ^ 30

-- How many copies may parse the next program, set by ts/checkcopies.lua; nil parses in one process.
local allowed
-- How much the original allocates between collections while it builds the program, in KB.
local nursery
-- The copies at work: host (nil once all have crashed), count, handles, waiting[job] =
-- goroutine, results[job] = file, pending.
local pool
local trace

-- Called before a program is built, with how many copies may parse it.
function W.begin(count, kilobytes, tracer)
	allowed, nursery, trace = count, kilobytes, tracer
end

function W.install(P)
	local ast, parser, binder = rt.import('ts.ast'), rt.import('ts.parser'), rt.import('ts.binder')
	local key = rt.fieldkey
	local O = ast.SourceFileParseOptions
	local NAME, PATH = key(O, 'FileName'), key(O, 'PathKey')
	local JSX, FORCE = key(ast.ExternalModuleIndicatorOptions, 'JSX'), key(ast.ExternalModuleIndicatorOptions, 'Force')
	local getSourceFile = P.compilerHost__GetSourceFile

	-- A job is the parse options: two flags, the file name and its path key.
	local function encode(opts)
		local flags = (opts[JSX] and 'j' or '-') .. (opts[FORCE] and 'f' or '-')
		return flags .. opts[NAME] .. '\0' .. opts[PATH]
	end

	local function decode(job)
		local split = sfind(job, '%z', 3)
		local opts = O.zero()
		opts[JSX], opts[FORCE] = sbyte(job, 1) == 106, sbyte(job, 2) == 102
		opts[NAME], opts[PATH] = ssub(job, 3, split - 1), ssub(job, split + 1)
		return opts
	end

	-- What a copy does until there are no more files.
	local function work(host, index)
		native.work(index)
		-- Ids given out while binding must differ between processes. They only appear in names.
		local base = 2 ^ 40 + index * 2 ^ 32 + 0ULL
		ast.nextNodeId:_mStore(base)
		ast.nextSymbolId:_mStore(base)
		local function parse(job)
			local file = getSourceFile(host, decode(job))
			if file ~= nil then
				binder.BindSourceFile(file)
			end
			return file
		end
		while true do
			local job, options = native.take()
			if job == nil then
				native.exit(0)
			end
			local ok, file = pcall(parse, options)
			-- Nothing made for the next file may be part of this one, which the original now owns.
			parser.parserPool.items, binder.binderPool.items = nil, nil
			native.finish(job, ok and file or nil)
		end
	end

	local function start(host)
		local count = allowed
		allowed = nil
		if not native.share(count, REGION) then
			trace('no shared memory to parse in')
			return
		end
		-- Trees refer to what existed before the copies were made, so none of it may be freed.
		collectgarbage('young', nursery)
		io.stdout:flush()
		io.stderr:flush()
		pool = { host = host, handles = {}, waiting = {}, results = {}, pending = 0, posted = 0, failed = 0, started = native.monotime() }
		local pid = native.getpid()
		for i = 1, count do
			local handle = native.fork()
			if handle == 0 then
				if native.os ~= 'windows' then
					native.watchparent(pid)
				end
				pcall(work, host, i - 1)
				native.exit(1)
			end
			if handle == nil then
				break
			end
			pool.handles[i] = handle
			pool.count = i
		end
		if #pool.handles == 0 then
			pool = nil
		end
	end

	local function settle(job, file, why)
		local s = pool
		if file == nil then
			s.failed = s.failed + 1
			if why ~= 'failed' then
				trace('a parsed file could not be shared: %s', tostring(why))
			end
		end
		s.results[job] = file
		s.pending = s.pending - 1
		local g = s.waiting[job]
		s.waiting[job] = nil
		rt.ready(g)
	end

	-- Fails the jobs of copies that ended, which only happens when one crashed. Returns whether
	-- there were any.
	local function reap()
		local s = pool
		for i, handle in pairs(s.handles) do
			if native.wait(handle, 0) ~= nil then
				trace('parsing copy %d ended early', i)
				s.handles[i] = nil
			end
		end
		local alive = next(s.handles) ~= nil
		if not alive then
			s.host = nil
		end
		local lost = {}
		for job in pairs(s.waiting) do
			local taker = native.taker(job)
			if not alive or (taker ~= nil and s.handles[taker + 1] == nil) then
				lost[#lost + 1] = job
			end
		end
		for _, job in ipairs(lost) do
			settle(job, nil, 'failed')
		end
		return #lost > 0
	end

	-- Called by the scheduler when every goroutine waits: takes the files that are done.
	rt.idle = function()
		local s = pool
		if s == nil or s.pending == 0 then
			return false
		end
		local job, file, why = native.finished(1000)
		while job == nil do
			if reap() then
				return true
			end
			job, file, why = native.finished(1000)
		end
		while job ~= nil do
			-- A crashed copy's last file can still arrive after it was given up.
			if s.waiting[job] ~= nil then
				settle(job, file, why)
			end
			job, file, why = native.finished(0)
		end
		return true
	end

	P.compilerHost__GetSourceFile = function(h, opts)
		if allowed ~= nil then
			start(h)
		end
		local s = pool
		if s == nil or s.host ~= h then
			return getSourceFile(h, opts)
		end
		local job = native.post(encode(opts))
		if job == nil then
			return getSourceFile(h, opts)
		end
		s.waiting[job] = rt.current()
		s.pending, s.posted = s.pending + 1, s.posted + 1
		rt.park()
		local file = s.results[job]
		s.results[job] = nil
		if file == nil then
			return getSourceFile(h, opts)
		end
		return file
	end

	local parseFiles = P.filesParser__parse
	P.filesParser__parse = function(...)
		parseFiles(...)
		local s = pool
		allowed, pool = nil, nil
		if s == nil then
			return
		end
		native.close()
		for _, handle in pairs(s.handles) do
			native.wait(handle)
		end
		native.own()
		trace('%d copies parsed %d of %d files in %.2fs', s.count, s.posted - s.failed, s.posted, native.monotime() - s.started)
	end
end

return W
