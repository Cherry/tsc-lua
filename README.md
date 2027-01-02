# tsc-lua

[![npm version](https://img.shields.io/npm/v/tsc-lua)](https://www.npmjs.com/package/tsc-lua)
[![CI](https://github.com/Cherry/tsc-lua/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/Cherry/tsc-lua/actions/workflows/ci.yml)
[![license](https://img.shields.io/npm/l/tsc-lua)](./LICENSE)

The TypeScript 7 compiler (`tsc`), ported to Lua and run on LuaJIT 2.1.

TypeScript 7 is the native port of the TypeScript compiler, written in Go. tsc-lua runs that exact compiler as Lua: the Go sources are translated by a purpose built Go to Lua transpiler (`transpiler/`), and run on a small Lua runtime that implements Go's semantics (`runtime/`). Because it is the same compiler, it reports the same diagnostics and emits the same output as `tsc` from TypeScript 7, and it is checked against TypeScript's own baseline test suite.

This is a for-fun project. It is much slower than the Go compiler; see [Benchmarks](#benchmarks).

> [!NOTE]
> **Heads-up:** this project was primarily AI-authored. The transpiler, runtime, tooling, and this README were written by AI coding agents in interactive sessions, with a human operator directing the work, reviewing output, and validating it against TypeScript's conformance suite and real projects. Read the code before trusting it in production.

## Status

- **Same results.** All 14,133 configurations of TypeScript's compiler and conformance tests pass, comparing every baseline (errors, emitted JavaScript, declarations, source maps, types and symbols) byte for byte. See [Conformance](#conformance).
- **Real projects.** On the [benchmark apps](#benchmarks) tsc-lua reports the same diagnostics as `tsc` 7.
- **Slower than `tsc` 7, faster than `tsc` 6.** About 7.5 times slower than `tsc` 7 on real projects, and 1.2 times faster than `tsc` 6, at about twice the memory of `tsc` 7 per process. See [Benchmarks](#benchmarks).

tsc-lua is pinned to [microsoft/TypeScript@715a8bf](https://github.com/microsoft/TypeScript/commit/715a8bf8d11b6ffac48be74167ea8caefa09e7a7) (2026-12-17), the commit `typescript@7.1.2` was built from. `tsc-lua --version` prints `7.1.2`. When tsc-lua and that `typescript` build disagree, that is a tsc-lua bug; when they agree, it is upstream TypeScript behavior.

## Install

```sh
npm install -g tsc-lua
tsc-lua --version
tsc-lua -p tsconfig.json
```

The npm package installs a standalone executable for your platform through optional dependencies, the same way esbuild does. If your package manager skips optional dependencies, a postinstall script downloads the executable from the npm registry instead.

| Platform | Package |
| --- | --- |
| Windows x64 (arm64 runs it under emulation) | `@tsc-lua/win32-x64` |
| macOS x64, arm64 | `@tsc-lua/darwin-x64`, `@tsc-lua/darwin-arm64` |
| Linux x64, arm64 (glibc) | `@tsc-lua/linux-x64`, `@tsc-lua/linux-arm64` |
| Linux x64, arm64 (musl, e.g. Alpine) | `@tsc-lua/linux-x64-musl`, `@tsc-lua/linux-arm64-musl` |

The executable is LuaJIT with the compiler and the TypeScript lib files embedded; nothing else is needed at runtime. Set `TSC_LUA_BINARY_PATH` to use another executable.

`tsc-lua` accepts the same command line as `tsc`, including `-b` and `--extendedDiagnostics`. The language server (`--lsp`) and API (`--api`) modes are not included, and `--watch` is untested.

## Known differences

- **One thread per process.** Goroutines run as coroutines on one thread, so work that Go spreads over CPU cores runs one piece at a time. The work is still split the same way (for example between `--checkers`), so the output does not change. Parsing, and type checking with `--noEmit`, are the exception: they are shared with copies of the process, see [Checking in parallel](#checking-in-parallel).
- **Timing dependent output.** Where Go's output can depend on goroutine timing (for example `tsc -b` without project references reading sibling outputs), tsc-lua always gives the same one of Go's answers.
- **`--extendedDiagnostics`.** "Memory used" is the Lua heap of the process that reports, including garbage it had no need to free, and "Memory allocs" counts Lua allocations, so neither is comparable to Go's numbers. When the check is shared between processes, "Types", "Symbols" and "Instantiations" add up what each of them made, which is more than one checker makes alone.
- **Local time zone.** Times shown by `-b --verbose` use the system's current UTC offset; a daylight saving change during a run is not picked up.
- **`int` overflow.** LuaJIT numbers are doubles, so Go's `int` is exact up to 2^53 and does not wrap around at 2^64. The compiler's integers (positions, counts, flags) stay far below that. The sized types, `int64`, `uint64` and `uint` keep Go's exact wraparound.

## How it works

```
upstream/TypeScript/tsc  (Go)  --transpiler-->  build/lua  (Lua for LuaJIT)  +  runtime/  -->  tsc-lua executable
```

- **Transpiler** (`transpiler/`): loads the Go packages with `go/types` and emits one Lua module per package. Go semantics are preserved: integer widths and wraparound, struct value semantics, embedded structs, interfaces and type switches, generics (type descriptors are passed at runtime, including Go 1.27 generic methods), closures with per-iteration loop variables, `defer`/`panic`/`recover`, goroutines and channels (coroutines), maps with any comparable key, and range-over-func iterators. It also optimizes for Lua: small functions and accessors are inlined, and Go substrings are represented as views to avoid copying.
- **Built for LuaJIT's compiler**: 32-bit integer types use LuaJIT's bit operations directly and 64-bit ones are FFI integers. Go function literals and range-over-func loop bodies become callable tables rather than Lua closures, and functions with `defer` run their body as a module-level function, since LuaJIT's JIT cannot compile code that creates closures.
- **Compact values**: the compiler's structs keep their fields in Lua array slots instead of named keys, each struct type at the same slots wherever it is stored, with nested structs flattened into the same table, and slice headers are 4-slot arrays. An AST identifier takes about 120 bytes instead of 300, which cuts both memory and garbage collection time.
- **Runtime** (`runtime/rt.lua`): type descriptors, interface boxing and dispatch, slices, maps, strings, a cooperative goroutine scheduler and channels. The representation is described in [docs/RUNTIME.md](docs/RUNTIME.md).
- **Natives** (`runtime/natives/`): Lua implementations of Go packages that cannot or should not be transpiled (`fmt`, `os`, `reflect`, `encoding/json/v2`, `sync`, `xxh3`, ...), and small patches of transpiled packages.
- **Executable** (`native/`): a C host embedding LuaJIT, a small OS module (`tscnative`: Unicode and long path file access on Windows, directory listing, stat, clocks and copying the process) and an archive of the precompiled LuaJIT bytecode and lib files.

### Checking in parallel

TypeScript 7 type checks on several threads. tsc-lua has one thread per process, so it copies the process instead (`fork`, or its Windows equivalent), twice. The first copies parse and bind files into memory they share with the original, which uses the syntax trees where they are. For a `--noEmit` compilation the process is copied again to check: the copies share the memory of the original, so each starts with the whole program already built, and each checks its share of the files. A copy writes the diagnostics it found to a file, and the original reports them.

This uses one checker for the whole program, as `tsc --singleThreaded` does, where `tsc` uses four by default. Every process goes through its files in the program's order, as each of `tsc`'s checkers does, and the [benchmark apps](#benchmarks) and the tests of this mode report the same either way; pass `--checkers 4` to check with four independent checkers in one process, exactly as `tsc` divides the work.

An `--incremental --noEmit` compilation saves what it found in `.tsbuildinfo`, where the differences between one checker and four would stay. So it keeps the four checkers of `tsc`, with the files `tsc` gives each, and shares those: up to 4 processes each run one checker or more from start to end.

Up to 8 processes are used, fewer when memory is short. An ordinary garbage collection writes to every object, which would end the sharing, so a compilation collects only young objects: each process frees its own garbage and leaves the program they all started from untouched. A copy stops taking files when the machine runs low on memory, and whatever a copy did not finish (or could not, if it failed) the original checks itself (every file of an unfinished checker, in an incremental compilation). Copying a process is tried once on a small throwaway copy first; where that does not work, the check runs in one process. Compilations that emit parse in copies but check in one process; `-b` and `--watch` do both in one process. Set `TSCLUA_CHECK_PROCESSES=1` to never copy the process, or to a number to use fewer processes.

## Conformance

tsc-lua runs typescript-go's own compiler test runner (`internal/testrunner`), transpiled to Lua, over TypeScript's compiler and conformance test cases. Every generated baseline is compared with the reference baselines byte for byte.

| Baseline | What is compared | Passing |
| --- | --- | --- |
| `error` | Diagnostics, as printed by `tsc` | 14,133 / 14,133 |
| `output` | Emitted JavaScript and declarations | 14,058 / 14,058 |
| `sourcemap`, `sourcemap_record` | Source maps and their decoded mappings | 14,133 / 14,133 each |
| `type`, `symbol` | The type and symbol of every expression and name | 13,381 / 13,381 each |
| `union_ordering` | Order of union members | 14,133 / 14,133 |
| `content_mapper` | Content mapper (embedded file) handling | 14,133 / 14,133 |
| `source_file_parent_pointers` | AST parent pointers | 14,133 / 14,133 |
| `module_resolution` | Module resolution traces | 163 / 163 |
| **All** | **14,133 test configurations, 125,781 baselines** | **100%** |

A test configuration is a test file with one combination of its `// @option: a, b` variations. 1,729 configurations are skipped exactly as typescript-go skips them (options TypeScript 7 removed, such as `module: umd`). The full run takes about 20 minutes on 6 processes: `node scripts/conformance.ts`.

The transpiler has its own tests (`transpiler/testdata/`): Go programs whose output under tsc-lua must match `go run`.

[pingdotgg/ts-rust](https://github.com/pingdotgg/ts-rust)'s bug reports were checked too: each one that could affect a port was reproduced and compared with Go `tsc` at the same commit.

## Benchmarks

Seconds for a full type check (`--noEmit`), the fastest run of each compiler on a computer that was also in light use: of 10 to 15 runs (tsc-lua: 6 to 9, in one process 3 to 6), after warming up. Every compiler reported 0 errors on every app, the same as `tsc` 7.

| App | tsc 6 | tsc 7 | tsc-rs | tsc-rs `--fast` | tsrs | bun check | tsc-ts | tsc-lua | tsc-lua, one process |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| tRPC | 3.17 | 0.38 | 0.32 | 0.32 | 0.23 | 0.20 | 0.40 | 3.1 | 6.9 |
| TypeORM | 11.21 | 1.21 | 1.11 | 0.83 | 0.68 | 0.41 | 1.23 | 9.4 | 26.0 |
| Excalidraw | 14.10 | 1.63 | 1.86 | 1.79 | 0.69 | 0.48 | 1.05 | 11.3 | 38.8 |
| Playwright | 12.22 | 1.33 | 1.08 | 0.81 | 0.60 | 0.41 | 1.12 | 9.7 | 34.7 |
| **vs tsc 7 (geometric mean)** | **8.8× slower** | **1×** | **1.1× faster** | **1.3× faster** | **2.0× faster** | **2.8× faster** | **1.2× faster** | **7.5× slower** | **22× slower** |

```
tsc 6        ████████████████████████████████████████   8.8×
tsc-lua      ██████████████████████████████████         7.5×
tsc 7        █████                                        1×
tsc-rs       ████                                      0.92×
tsc-ts       ████                                      0.87×
tsc-rs fast  ████                                      0.79×
tsrs         ██                                        0.50×
bun check    ██                                        0.36×
```

"One process" is `TSCLUA_CHECK_PROCESSES=1`: everything in a single process, with the four checkers `tsc` 7 uses run one after the other. By default tsc-lua [parses and checks in copies of the process](#checking-in-parallel), up to 8 of them here.

Peak memory in MB (the largest peak working set of the compiler's processes, from the warm up run):

| App | tsc 6 | tsc 7 | tsc-rs | tsc-rs `--fast` | tsrs | bun check | tsc-ts | tsc-lua | tsc-lua, one process |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| tRPC | 438 | 190 | 200 | 193 | 112 | 128 | 207 | 522 | 677 |
| TypeORM | 861 | 483 | 510 | 598 | 244 | 193 | 507 | 996 | 1,448 |
| Excalidraw | 1,065 | 669 | 601 | 900 | 410 | 262 | 771 | 1,033 | 2,084 |
| Playwright | 1,179 | 625 | 699 | 1,030 | 380 | 283 | 926 | 1,217 | 2,140 |
| **vs tsc 7 (geometric mean)** | **1.9×** | **1×** | **1.0×** | **1.3×** | **0.58×** | **0.47×** | **1.2×** | **2.0×** | **3.3×** |

That is one process. tsc-lua's copies share the memory they start with and each frees its own garbage, so together they took about 1.1 GB (tRPC), 2.9 GB (TypeORM), 3.2 GB (Excalidraw) and 2.8 GB (Playwright) of the machine's memory. They take less when less is free, and `TSCLUA_CHECK_PROCESSES` limits them.

Measured on Windows 11 with an AMD Ryzen 7 3700X (8 cores, 16 threads) and 32 GB of RAM, on 2026-12-27 (other compilers measured 2026-12-22). Versions: `typescript` 7.1.2 and 6.0.3 (Node.js 26.15.1, `--max-old-space-size=16384`), `tsc-rs` 0.8.0, [`tsrs`](https://www.npmjs.com/package/tsrs) 7.1.0, `tsc-ts` 0.2.0, bun 1.5.0, and tsc-lua at the pinned commit. Most of the gap is Lua itself. The rest is that a check takes as long as its slowest process, which on Excalidraw works about a third longer than the average one.

Where the time went, for anyone working on this: the time is spread thinly over the whole checker, so what helped was structural. LuaJIT switches a whole machine code area between writable and executable for every trace it compiles, which cost 10% until the areas were made small. The JSDoc parser cuts the source text at the end of each comment, free in Go and a copy of most of the file in Lua, until the transpiler learned to keep such strings as views. Four independent checkers repeat each other's work (Excalidraw takes 53 seconds with four in one process and 40 with one), and copies of the process only pay off when each gets a run of neighbouring files; dealing the files out makes every copy resolve everything. LuaJIT's collector writes to every object it visits, which ends the sharing, and copies that never collect took up to 12.6 GB between them; a collector mode that leaves old objects alone fixed that, and for a compilation that exits when it is done it is also faster than LuaJIT's own (18% on TypeORM in one process). Nothing may be freed before the copies are made either: each copy fills the holes with its own objects, which unshares those pages. Parsing and binding in copies, which hand over their syntax trees through shared memory, made those two phases two to three times faster. The processes slow each other down by sharing cores and caches: keeping each to a core of its own on Windows and allocating small blocks without headers took another 8% to 16% off on a quiet computer. Fewer aborted JIT traces, a larger trace constant limit, building LuaJIT with `-O3` and warming up the parser before copying made no measurable difference.

Not measured yet: the Sentry and VS Code apps, which took tsc-lua well over an hour each before it checked in several processes and have not been run since.

### Method

The apps and commits are the ones [pingdotgg/ts-rust](https://github.com/pingdotgg/ts-rust) benchmarks, so the numbers are comparable. `scripts/bench/setup.sh` downloads each app as a source archive at its commit, installs its dependencies without running install scripts, and applies the same fixes as ts-rust so that each config type checks with no errors under `tsc` 7:

| App | Commit | Config | Preparation |
| --- | --- | --- | --- |
| [tRPC](https://github.com/trpc/trpc) | [`d756e59`](https://github.com/trpc/trpc/tree/d756e591a5e37ef20b8d75ecd4d736c195497289) | `packages/server/tsconfig.json` | |
| [TypeORM](https://github.com/typeorm/typeorm) | [`c64a1f0`](https://github.com/typeorm/typeorm/tree/c64a1f052fc39f6688b6b73b83d065d7147ba8bb) | `packages/typeorm/tsconfig.json` | `module` and `moduleResolution` set to `nodenext` |
| [Excalidraw](https://github.com/excalidraw/excalidraw) | [`53973c3`](https://github.com/excalidraw/excalidraw/tree/53973c3a423fbd75a4ce68107786b4fcb90e4968) | `tsconfig.json` | `baseUrl` removed |
| [Playwright](https://github.com/microsoft/playwright) | [`d469960`](https://github.com/microsoft/playwright/tree/d469960fdfc461e2d5795a3fa48a58a52a91ecaf) | `tsconfig.json` | `node utils/generate_injected.js` |
| [Sentry](https://github.com/getsentry/sentry) | [`8294650`](https://github.com/getsentry/sentry/tree/8294650589dbd26f230c73f4ab26b62a68aede8f) | `tsconfig.json` | |
| [VS Code](https://github.com/microsoft/vscode) | [`3f07e1a`](https://github.com/microsoft/vscode/tree/3f07e1aba32acacb8b08ae91bfdc954b580ad1fd) | `src/tsconfig.json` | Electron 43 typings installed |

`scripts/bench/run.ts` runs every compiler with `-p <config> --noEmit --incremental false --pretty false` (bun: `bun check` with the same options), with default thread counts. It reports the median of 5 runs after a warm up run (tsc-lua: `--slow-runs 3`) and keeps every time; the table has the fastest one from several such benchmarks, since other programs only ever make a run slower. The error count of each run is reported next to its time, so a faster tool that checks less is visible. Peak memory comes from the warm up run: the largest process's peak working set on Windows (`scripts/bench/peak.ps1`, which follows child processes such as the native compiler behind `tsc` 7's Node.js launcher) and peak RSS from `/usr/bin/time` elsewhere. On Windows it also records how much physical memory the machine gave up while the compiler ran, which is the figure given for tsc-lua's processes together. Raw times, memory and diagnostics are written to `<work dir>/results`.

```sh
bash scripts/bench/setup.sh ../tsc-lua-bench
node scripts/bench/run.ts ../tsc-lua-bench --apps trpc,typeorm --runs 5
```

## Development

Requirements: Go 1.27, a C compiler (gcc or clang), make and Node.js 26. LuaJIT is built from `vendor/luajit` (LuaJIT 2.1 with its Lua stack limit raised to a million slots, a collector mode that leaves old objects alone, memory regions shared between processes and an allocator for small blocks, see [docs/RUNTIME.md](docs/RUNTIME.md)).

```sh
bash scripts/fetch-upstream.sh       # microsoft/TypeScript at the commit in upstream.lock
bash scripts/build-dev-lua.sh        # LuaJIT + tscnative in build/tools
bash scripts/transpile.sh            # Go -> Lua into build/lua
build/tools/luajit runtime/run.lua build/lua tsc.cmd.tsclua --version
bash scripts/test-transpiler.sh      # transpiler test programs, compared with `go run`
node scripts/conformance.ts          # TypeScript baseline tests (--run 'X/^name' for a subset)
bash scripts/build-binary.sh         # standalone executable in build/bin
npm run lint                         # ESLint for TypeScript, scripts/lint-lua.ts + StyLua for Lua
```

The transpiler is only ever run with `go run`; do not leave built transpiler executables around, as some antivirus software flags them.

Environment variables for investigating a run with `runtime/run.lua`:

| Variable | Effect |
| --- | --- |
| `TSCLUA_PROFILE=1` | Prints a sampling profile (LuaJIT's profiler, every millisecond) by VM state, function and line |
| `TSCLUA_PROFILE_TOP=60` | How many functions and lines the profile lists |
| `TSCLUA_TRACE_PANICS=1` | Prints Go panics with Lua tracebacks |
| `TSCLUA_MEMLOG=30` | Prints the Lua heap size every 30 seconds of CPU time |
| `TSCLUA_HEAPCENSUS=500` | When the heap first passes 500 MB, prints which Go types fill it |
| `TSCLUA_MEMLIMIT_MB=12288` | Allocations past the limit fail, which panics in the running goroutine (the conformance runner sets 12 GB, so a runaway test fails instead of exhausting memory). It counts garbage not yet collected too |
| `TSCLUA_GC_PAUSE=200` | LuaJIT's GC pause (200, LuaJIT's default, starts a cycle when the heap has doubled); higher is faster and uses more memory |
| `TSCLUA_GC_STEPMUL=400` | LuaJIT's GC step multiplier; 400 is the default here, against LuaJIT's 200, for a lower peak at the same speed |
| `TSCLUA_GC_YOUNG=64` | Megabytes allocated between collections of young objects, which a one-shot compilation uses instead of LuaJIT's collector (64 by default). Set for any other program, it turns that mode on from the start |
| `TSCLUA_JIT=off` | Runs the interpreter only |
| `TSCLUA_JIT_OPT='hotloop=56 maxtrace=1000'` | Replaces tsc-lua's `jit.opt.start` parameters (it raises LuaJIT's trace limits and hot counts for a program this size) |
| `TSCLUA_CLOSE=1` | Closes the Lua state on exit, which LuaJIT's `-jp` profiler needs to write its report |
| `TSCLUA_CHECK_PROCESSES=1` | The most processes that parsing and `--noEmit` checking are shared between (8 by default); 1 does everything in a single process |
| `TSCLUA_CHECK_DEBUG=1` | Reports how many files each process checked, how long it took and how much it allocated |

The executable reads the profile, panic tracing, GC, JIT and `TSCLUA_CHECK` variables too, but not `TSCLUA_MEMLOG`, `TSCLUA_HEAPCENSUS` or `TSCLUA_MEMLIMIT_MB`.

To move to a newer TypeScript, update `upstream.lock`, re-run `fetch-upstream.sh` and `transpile.sh`, and run the conformance tests.

### Website

[tsc-lua.jross.dev](https://tsc-lua.jross.dev) is the static page in `site/`, deployed by Cloudflare Workers Builds from `wrangler.jsonc`. `npx wrangler dev` serves it locally. Its benchmark and conformance figures are copied from this README, so update both together.

### Windows

The development interpreter is linked without MinGW's argument globbing, and the executable reads its arguments from the UTF-16 command line, so paths with `?`, `*` and non-ASCII characters work. Use Git Bash for the shell scripts.

## License

[MIT](LICENSE). The executable includes TypeScript (Apache License 2.0, Microsoft), the Go standard library and modules (BSD style licenses) and LuaJIT (MIT, Mike Pall, including parts of Lua by Lua.org, PUC-Rio); their licenses are in [THIRD_PARTY_NOTICES.txt](THIRD_PARTY_NOTICES.txt), which `scripts/notices.sh` regenerates after `upstream.lock` changes.
