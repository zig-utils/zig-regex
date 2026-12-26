---
name: regex-testing-and-regressions
description: Run zig-regex test suites and write Zig regression tests wired into build.zig. Use when fixing any regex bug, closing an issue, testing byte mode, flat Program/Scratch, bounded backtracking, required literal factors, fuzzing, or validating C ABI and ECMAScript edge cases.
---

# Testing and regression workflow for zig-regex

## 1. Mandatory rule: every bug fix gets a real Zig regression test

Whenever you fix a bug or close an issue in `zig-regex`:
1. Add or extend a test in `tests/<topic>.zig` (importing `@import("regex")`)
   covering both the reproduction and boundary/negative cases.
2. Wire any new test file into `build.zig`'s `test` step (`b.addTest` +
   `addRunArtifact` + `test_step.dependOn(...)`).
3. Never rely on manual CLI probes alone.

## 2. Targeted and full test commands

Use the pinned Zig toolchain (`0.17.1` via Pantry / `deps.yaml`, never a mismatched system Zig):

```bash
zig build test               # full suite (core, edge cases, C ABI, regressions)
zig build test-core          # bounded core correctness suite
zig build test-bytes         # byte-mode compilation & matching (PCRE2/AV use)
zig build test-program       # flat Program and allocation-free Scratch matcher
zig build test-bt            # bounded-backtracking program tests
zig build test-factors       # required literal factor extraction tests
```

Check [`tests/differential_fuzz.zig`](../../../tests/differential_fuzz.zig),
[`tests/fuzz.zig`](../../../tests/fuzz.zig), and [`tests/c_api.c`](../../../tests/c_api.c)
when touching parser, compiler, optimizer, or C ABI boundaries.

## 3. Commit conventions

- Push small conventional commits directly to `origin/main` as the human author
  (no PR branches, no `Co-Authored-By` trailers).
- Do not commit untracked build binaries (e.g. a stray `./zig-regex` binary in
  the repo root).
