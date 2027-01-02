#!/usr/bin/env bash
# Checks that the executable from scripts/build-binary.sh starts and reports a type error, and
# that working in copies of the process gives the same result as one process.
set -euo pipefail
exe=build/bin/tsc-lua
[ -f "$exe.exe" ] && exe="$exe.exe"
"$exe" --version
mkdir -p build/smoke-test
printf 'const x: number = "nope";\n' > build/smoke-test/a.ts
printf 'export const y: string = 1;\n' > build/smoke-test/b.ts
check() {
	set +e
	"$exe" --ignoreConfig --noEmit build/smoke-test/a.ts build/smoke-test/b.ts
	status=$?
	set -e
	[ "$status" -eq 2 ] || {
		echo "expected exit code 2, got $status"
		exit 1
	}
}
check
TSCLUA_CHECK_PROCESSES=1 check > build/smoke-test/one-process.txt
TSCLUA_CHECK_DEBUG=1 check > build/smoke-test/copies.txt 2> build/smoke-test/copies.log
cat build/smoke-test/copies.log
cmp build/smoke-test/one-process.txt build/smoke-test/copies.txt
# A machine with one processor or little memory makes no copies, which is not a failure.
if grep -q 'no usable result\|could not be made\|could not be shared\|no shared memory\|ended early' build/smoke-test/copies.log; then
	echo "a copy of the process failed"
	exit 1
fi
printf 'export class A { #p = 1; get(): number { return this.#p; } }\n' > build/smoke-test/c.ts
emit() {
	"$exe" --ignoreConfig --declaration --sourceMap --outDir "build/smoke-test/$1" build/smoke-test/c.ts
}
rm -rf build/smoke-test/emit-one build/smoke-test/emit-copies
TSCLUA_CHECK_PROCESSES=1 emit emit-one
emit emit-copies
diff -r build/smoke-test/emit-one build/smoke-test/emit-copies
# An incremental compilation saves its diagnostics, so the copies must hand over everything in them,
# such as what makes the next compilation word a missing module's error again. Each of tsc's four
# checkers also saves that a global type is missing (ImportMeta here), however they are shared out.
inc=build/smoke-test/incremental
mkdir -p "$inc/node_modules/untyped"
printf '{ "name": "untyped", "version": "1.0.0", "main": "index.js" }\n' > "$inc/node_modules/untyped/package.json"
printf 'exports.a = 1;\n' > "$inc/node_modules/untyped/index.js"
for name in Array Boolean CallableFunction Function IArguments NewableFunction Number Object RegExp String; do
	case "$name" in
		Array) echo 'interface Array<T> { length: number; [n: number]: T; }' ;;
		*) echo "interface $name {}" ;;
	esac
done > "$inc/lib.d.ts"
sources=("$inc/lib.d.ts")
for i in $(seq 100); do
	printf 'import { a } from "untyped";\nexport const x%d: { y: { z: string } } = { y: { z: %d } };\nexport const b = a;\n' "$i" "$i" > "$inc/$i.ts"
	# Left out of the first half, so that a plain check only learns about ImportMeta from copies.
	if [ "$i" -gt 50 ]; then
		echo 'export const url = import.meta;' >> "$inc/$i.ts"
	fi
	sources+=("$inc/$i.ts")
done
check_project() {
	set +e
	"$exe" --ignoreConfig --noEmit --strict --noLib --module esnext "$@" "${sources[@]}"
	status=$?
	set -e
	[ "$status" -eq 2 ] || {
		echo "expected exit code 2, got $status"
		exit 1
	}
}
mkdir -p "$inc/one" "$inc/copies"
rm -f "$inc/one/tsbuildinfo" "$inc/copies/tsbuildinfo"
TSCLUA_CHECK_PROCESSES=1 check_project --incremental --tsBuildInfoFile "$inc/one/tsbuildinfo" > "$inc/one.txt"
TSCLUA_CHECK_DEBUG=1 check_project --incremental --tsBuildInfoFile "$inc/copies/tsbuildinfo" > "$inc/copies.txt" 2> "$inc/copies.log"
cat "$inc/copies.log"
cmp "$inc/one.txt" "$inc/copies.txt"
cmp "$inc/one/tsbuildinfo" "$inc/copies/tsbuildinfo"
grep -q "ImportMeta" "$inc/one/tsbuildinfo"
check_project > "$inc/plain.txt"
cmp "$inc/one.txt" "$inc/plain.txt"
grep -q "ImportMeta" "$inc/plain.txt"
if grep -q 'copy 1 checked' build/smoke-test/copies.log && ! grep -q 'copy 1 checked' "$inc/copies.log"; then
	echo "an incremental compilation did not check in copies"
	exit 1
fi
