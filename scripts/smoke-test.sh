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
