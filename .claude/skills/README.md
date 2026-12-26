# Project skills

Packaged workflows for developing, testing, and benchmarking `zig-regex`.

| Skill | Use it for |
| --- | --- |
| [`regex-development`](regex-development/SKILL.md) | Engine architecture (NFA/DFA/backtrack/Program/prefilters), mixed match semantics, `Regex.matcher()` reuse invariant, ECMAScript vs PCRE2 modes. |
| [`regex-testing-and-regressions`](regex-testing-and-regressions/SKILL.md) | Mandatory Zig regression tests in `tests/*.zig`, targeted build test steps (`test-core`, `test-bytes`, `test-program`, `test-bt`, `test-factors`), C ABI & fuzz checks. |
| [`regex-benchmarks`](regex-benchmarks/SKILL.md) | `bench-basic`/`bench-prefix`/`bench-findall`/`bench-scratch`, honest single-file vs multi-file comparisons against ripgrep/PCRE2. |

`.agents/skills` symlinks to this directory so all agent tools share one copy.
