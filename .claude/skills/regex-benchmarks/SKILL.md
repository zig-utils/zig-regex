---
name: regex-benchmarks
description: Measure and compare zig-regex throughput honestly against ripgrep, PCRE2, or across internal engines (Program/Scratch vs Regex.Matcher vs prefix optimizations). Use when running bench-basic, bench-prefix, bench-findall, bench-scratch, profiling patterns, or verifying performance claims.
---

# Honest benchmarking for zig-regex

## 1. Built-in benchmark targets

`zig-bench` is a lazy dependency in `build.zig.zon`. Always run benchmarks in
`ReleaseFast`:

```bash
zig build bench-basic -Doptimize=ReleaseFast
zig build bench-prefix -Doptimize=ReleaseFast
zig build bench-findall -Doptimize=ReleaseFast
zig build bench-scratch -Doptimize=ReleaseFast
zig build profiling-example -Doptimize=ReleaseFast
```

Pass `-Dfindall-bench-arg=<arg>` (repeatable) to parameterize `bench-findall`,
and `-Dinstall-benchmarks=true` to install host benchmark executables.

## 2. Benchmarking discipline (avoid misleading comparisons)

- **Multi-file corpus vs single concatenated file:**
  Beating `ripgrep` on tens of thousands of tiny files can reflect per-file
  `open`/`stat` overhead rather than regex engine throughput. Always benchmark
  engine throughput on a **single large concatenated file** as well as real
  multi-file corpora before making speed claims.
- **State reuse fairness:**
  When benchmarking repeated/per-line matching, compare `Regex.matcher()` and
  `Program` + `Scratch` separately from one-shot `Regex.find` (which rebuilds
  the lazy DFA per call).
- **Check `src/literals/` prefilters** (`simd.zig`, `teddy.zig`, `aho_corasick.zig`)
  and `zig build test-factors` when optimizing inner-literal or prefix skipping
  to confirm both throughput gains and match-semantics preservation.
