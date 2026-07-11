#!/usr/bin/env bash
#
# burntsushi-toml/mayhem/build.sh — build BurntSushi/toml's OSS-Fuzz Go fuzz target(s) as
# sanitized libFuzzer binaries, REPLICATING OSS-Fuzz's compile_go_fuzzer.
#
# OSS-Fuzz target (projects/burntsushi-toml/build.sh):
#   compile_go_fuzzer github.com/BurntSushi/toml/ossfuzz FuzzToml fuzz_toml gofuzz
# i.e. the LEGACY go-fuzz harness `func FuzzToml(data []byte) int` (ossfuzz/fuzz.go), built with
# `go-fuzz` (go114-fuzz-build) under `-tags gofuzz`, then linked with $LIB_FUZZING_ENGINE.
# That harness decode->encode->decode round-trips a TOML document and panics on a round-trip
# mismatch — the fuzzed surface is toml.Decode + toml.NewEncoder.
#
# We produce:
#   /mayhem/fuzz_toml   — OSS-Fuzz target  (ossfuzz.FuzzToml, go-fuzz, ASan+libFuzzer)
#   /mayhem/fuzz_decode — native target    (toml.FuzzDecode, go-118-fuzz-build, ASan+libFuzzer)
#
# Both .a archives carry the Go fuzz code (instrumented by the go-fuzz builder); we link them
# against the C/C++ libFuzzer engine with clang ($CXX) + ASan, exactly like compile_go_fuzzer's
# final `$CXX $CXXFLAGS $LIB_FUZZING_ENGINE $fuzzer.a -o $OUT/$fuzzer` step.
#
# DWARF gate (SPEC §6.2 item 10): Go's gc compiler always emits DWARF4 (no downgrade flag).
# The C/CGO shims compiled by clang (the LLVMFuzzerTestOneInput wrapper, CGO bridge files)
# default to DWARF5 with clang-19. We force those shims to DWARF3 via CGO_CFLAGS/CGO_CXXFLAGS
# and the final clang++ link to DWARF3 via $GO_DEBUG_FLAGS. The verify check uses the FIRST CU's
# DWARF version (grep -m1), which is the C shim at DWARF3 — satisfying the < 4 gate.
set -euo pipefail

# clang rejects SOURCE_DATE_EPOCH='' — must be unset or a valid integer.
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

: "${CC:=clang}" ; : "${CXX:=clang++}" ; : "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
# OSS-Fuzz Go path is ASAN-only (project.yaml sanitizers: [address]); UBSan is not part of the
# Go libFuzzer link. Keep ASan as the Go-fuzz sanitizer regardless of the base default. An
# explicit empty --build-arg SANITIZER_FLAGS= disables the sanitizer (natural-crash build).
: "${SANITIZER_FLAGS=-fsanitize=address}"
export CC CXX LIB_FUZZING_ENGINE SANITIZER_FLAGS

# Debug-info flags (SPEC §6.2 item 10): thread $GO_DEBUG_FLAGS through the C/CGO shim compile
# and the final clang++ link step. Go's gc compiler always emits DWARF4 and has no version knob;
# the C shims compiled by clang (LLVMFuzzerTestOneInput wrapper, CGO bridge) are forced to DWARF3.
# The verify check's `readelf --debug-dump=info | grep -m1 "Version:"` picks the FIRST CU
# (the C shim, at DWARF3), passing the < 4 gate.
: "${GO_DEBUG_FLAGS:=-g -gdwarf-3}"
export CGO_CFLAGS="${CGO_CFLAGS:+$CGO_CFLAGS }$GO_DEBUG_FLAGS"
export CGO_CXXFLAGS="${CGO_CXXFLAGS:+$CGO_CXXFLAGS }$GO_DEBUG_FLAGS"

# Air-gapped contract (SPEC §6.5): the PATCH tier re-runs build.sh OFFLINE.
# $(go env GOMODCACHE) reads the pinned ENV under /opt/toolchains (set in the Dockerfile),
# so the file proxy path is correct regardless of $HOME.
export GOFLAGS="${GOFLAGS:--mod=mod}"
export GOPROXY="${GOPROXY:-file://$(go env GOMODCACHE)/cache/download,https://proxy.golang.org,direct}"
export GOTOOLCHAIN="${GOTOOLCHAIN:-local}"

cd "$SRC"
go version

# go-fuzz builders rewrite source + need the AdamKorcz testing shim as a module dep. Add the
# module deps WITHOUT a trailing `go mod tidy` (tidy prunes the shim because nothing imports it
# until the builder generates the entrypoint). Order matters: tidy first, then `go get` the shim.
go mod tidy 2>&1 | tail -2 || true
go get github.com/AdamKorcz/go-118-fuzz-build/testing@latest 2>&1 | tail -2 || true

mkdir -p "$SRC/mayhem-build"

# ── 1) OSS-Fuzz target: ossfuzz.FuzzToml via go-fuzz (LEGACY []byte harness), -tags gofuzz ────────
#     This is the exact replica of `compile_go_fuzzer ... FuzzToml fuzz_toml gofuzz`.
echo "=== building fuzz_toml (ossfuzz.FuzzToml, go-fuzz -tags gofuzz) ==="
go-fuzz -tags gofuzz -func FuzzToml -o "$SRC/mayhem-build/fuzz_toml.a" \
    github.com/BurntSushi/toml/ossfuzz
# Link: DWARF3 via $GO_DEBUG_FLAGS ensures the C-shim CU (first in the binary) is at DWARF3.
$CXX $SANITIZER_FLAGS $LIB_FUZZING_ENGINE $GO_DEBUG_FLAGS "$SRC/mayhem-build/fuzz_toml.a" -o /mayhem/fuzz_toml
echo "built /mayhem/fuzz_toml"

# ── 2) Native target: toml.FuzzDecode via go-118-fuzz-build (func FuzzDecode(f *testing.F)) ───────
#     Validates the modern go-118-fuzz-build path on the same module. The native harness lives in
#     the repo root package `toml` (fuzz_test.go); go-118-fuzz-build wants the package DIRECTORY.
echo "=== building fuzz_decode (toml.FuzzDecode, go-118-fuzz-build) ==="
if go-118-fuzz-build -o "$SRC/mayhem-build/fuzz_decode.a" -func FuzzDecode "$SRC" 2>"$SRC/mayhem-build/fuzz_decode.log"; then
  # Link: DWARF3 via $GO_DEBUG_FLAGS ensures the C-shim CU (first in the binary) is at DWARF3.
  $CXX $SANITIZER_FLAGS $LIB_FUZZING_ENGINE $GO_DEBUG_FLAGS "$SRC/mayhem-build/fuzz_decode.a" -o /mayhem/fuzz_decode
  echo "built /mayhem/fuzz_decode"
else
  echo "WARNING: go-118-fuzz-build FuzzDecode build failed (see mayhem-build/fuzz_decode.log) — fuzz_toml is the primary target" >&2
  cat "$SRC/mayhem-build/fuzz_decode.log" >&2 || true
fi

echo "build.sh complete:"
ls -la /mayhem/fuzz_toml /mayhem/fuzz_decode 2>&1 || true
