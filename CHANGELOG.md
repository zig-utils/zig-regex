# Changelog

## v0.5.7 (2027-01-02)

[Compare changes](https://github.com/zig-utils/zig-regex/compare/v0.5.6...v0.5.7)

### Performance Improvements

- **class**: check only the characters a class lists for other cases ([`0e14adf`](https://github.com/zig-utils/zig-regex/commit/0e14adfbeceb7bfdc091a36026801e777434369c)) by [@chrisbbreuer](https://github.com/chrisbbreuer)

### Contributors

- [@chrisbbreuer](https://github.com/chrisbbreuer)

## v0.5.6 (2026-12-31)

[Compare changes](https://github.com/zig-utils/zig-regex/compare/v0.5.5...v0.5.6)

### Performance Improvements

- **backtrack**: skip to the first letters when case is ignored ([`429fb58`](https://github.com/zig-utils/zig-regex/commit/429fb58cd4bcfb4bbba9546410cdce9f236a5041)) by [@chrisbbreuer](https://github.com/chrisbbreuer)
- **backtrack**: skip a loop to the whole text that follows it ([`7deeca6`](https://github.com/zig-utils/zig-regex/commit/7deeca6c24f7f152a2dc3883f8795a13f8de053a)) by [@chrisbbreuer](https://github.com/chrisbbreuer)
- **backtrack**: skip to the first letters behind a lookaround ([`9d2a925`](https://github.com/zig-utils/zig-regex/commit/9d2a925fb1e3fc8f97c7beb3a4bbe83e6918c031)) by [@chrisbbreuer](https://github.com/chrisbbreuer)
- **regex**: try the backtracker first for lazy loops over one character ([`f9a6a53`](https://github.com/zig-utils/zig-regex/commit/f9a6a53fa20b3ef753d8ad1b5836f7a45a8a151a)) by [@chrisbbreuer](https://github.com/chrisbbreuer)
- **backtrack**: skip ahead in a loop over one character ([`683cbce`](https://github.com/zig-utils/zig-regex/commit/683cbce9bfccc35a13d7a7fa1e8dc7aa52e59f3b)) by [@chrisbbreuer](https://github.com/chrisbbreuer)
- **backtrack**: match what follows a group before setting its captures ([`c437cff`](https://github.com/zig-utils/zig-regex/commit/c437cff011dd4fd8c9659e78f12cb7bd81ac5462)) by [@chrisbbreuer](https://github.com/chrisbbreuer)

### Bug Fixes

- **backtrack**: do not count a long text as a runaway match ([`99a742e`](https://github.com/zig-utils/zig-regex/commit/99a742e3da86e011f921bb94e9db604f56551693)) by [@chrisbbreuer](https://github.com/chrisbbreuer)
- **regex**: compile every valid ECMAScript pattern ([`f191f10`](https://github.com/zig-utils/zig-regex/commit/f191f10309091b9745f7d27f772c7c99d308ba85)) by [@chrisbbreuer](https://github.com/chrisbbreuer)
- **parser**: reject ranges as operands of v-mode set operators ([`a34d312`](https://github.com/zig-utils/zig-regex/commit/a34d3125331302c99dc8a613caeff541020c6450)) by [@chrisbbreuer](https://github.com/chrisbbreuer)

### Documentation

- **skills**: add regex-benchmarks skill ([`d66fd78`](https://github.com/zig-utils/zig-regex/commit/d66fd78f013e198dc605a59ec516af632a658cf0)) by [@chrisbbreuer](https://github.com/chrisbbreuer)
- **skills**: add regex-testing-and-regressions skill ([`c931b3a`](https://github.com/zig-utils/zig-regex/commit/c931b3a55bee22b5c3a448024491ebcc406d06a6)) by [@chrisbbreuer](https://github.com/chrisbbreuer)
- **skills**: add regex-development skill ([`1d8a202`](https://github.com/zig-utils/zig-regex/commit/1d8a202d93245913e368eec1ea9642ce03b42a90)) by [@chrisbbreuer](https://github.com/chrisbbreuer)

### Chores

- **skills**: add skill index and .agents/skills symlink ([`fa67fb8`](https://github.com/zig-utils/zig-regex/commit/fa67fb803be986e25271e2c9603aff4e91a6b5ee)) by [@chrisbbreuer](https://github.com/chrisbbreuer)
- **deps**: depend on Zig 0.17.1 ([`837f995`](https://github.com/zig-utils/zig-regex/commit/837f9957784ef47b4e43dc819f3916b16aec4f4c)) by [@chrisbbreuer](https://github.com/chrisbbreuer)
- **deps**: lock Zig 0.17.1 and zlib 1.3.2.1 ([`5a43cbd`](https://github.com/zig-utils/zig-regex/commit/5a43cbd5f947583ddc28403e13afdf846946d03d)) by [@chrisbbreuer](https://github.com/chrisbbreuer)

### Contributors

- [@chrisbbreuer](https://github.com/chrisbbreuer)

## v0.5.5 (2026-12-25)

[Compare changes](https://github.com/zig-utils/zig-regex/compare/v0.5.4...v0.5.5)

### Features

- **wasm**: build the C API as a WebAssembly module ([`f0665b1`](https://github.com/zig-utils/zig-regex/commit/f0665b1cd62f8fc8f369d403448f5f58bf7abb18)) by [@chrisbbreuer](https://github.com/chrisbbreuer)
- **c-api**: add flags, sized input, captures, count and replace ([`83b7902`](https://github.com/zig-utils/zig-regex/commit/83b790251f2b7627768328d4fffcf7aa241b016b)) by [@chrisbbreuer](https://github.com/chrisbbreuer)
- **cli**: add -s and -x, combined short options and an error status ([`8d07baf`](https://github.com/zig-utils/zig-regex/commit/8d07bafd2eeb4ea7f33e59fcafe3f5e9d7be07ec)) by [@chrisbbreuer](https://github.com/chrisbbreuer)

### Bug Fixes

- **parser**: read \p{…} as plain text in ECMAScript without u or v ([`6c5b100`](https://github.com/zig-utils/zig-regex/commit/6c5b10075a3b1f2a97e59c43390260be28e34ec7)) by [@chrisbbreuer](https://github.com/chrisbbreuer)
- **regex**: compile every valid ECMAScript pattern ([`9afd1af`](https://github.com/zig-utils/zig-regex/commit/9afd1af01eb2d8f93382d642ca53472d0bbb047a)) by [@chrisbbreuer](https://github.com/chrisbbreuer)
- report the version of build.zig.zon ([`ba77a88`](https://github.com/zig-utils/zig-regex/commit/ba77a88dcf498beee0b72ce3d3de04c515b2b330)) by [@chrisbbreuer](https://github.com/chrisbbreuer)
- **backtrack**: leave an optional group that matched empty undefined ([`f3bdd10`](https://github.com/zig-utils/zig-regex/commit/f3bdd1000af382f0b569930368a95704e887583c)) by [@chrisbbreuer](https://github.com/chrisbbreuer)
- **parser**: match whole characters in classes holding \D or \W ([`8fb4ddb`](https://github.com/zig-utils/zig-regex/commit/8fb4ddb07d035deac515adeedfe248513d2997bb)) by [@chrisbbreuer](https://github.com/chrisbbreuer)
- **regex**: do not report an empty line after a trailing newline ([`3e995c6`](https://github.com/zig-utils/zig-regex/commit/3e995c6d255aa6a18b9339a4c42b369f58d61607)) by [@chrisbbreuer](https://github.com/chrisbbreuer)
- **regex**: never start a match inside a UTF-8 character ([`c4fab79`](https://github.com/zig-utils/zig-regex/commit/c4fab798e0941675993f7b77ac309c7ab7d2cfcf)) by [@chrisbbreuer](https://github.com/chrisbbreuer)

### Documentation

- replace the invented C, WASM, lint and profiling APIs ([`fb731aa`](https://github.com/zig-utils/zig-regex/commit/fb731aa03c1e02259848d343628abaf0e8a114e1)) by [@chrisbbreuer](https://github.com/chrisbbreuer)
- **api**: describe the current API ([`fa259be`](https://github.com/zig-utils/zig-regex/commit/fa259be557f59cb9adfd2d665bd5b6c3556c031b)) by [@chrisbbreuer](https://github.com/chrisbbreuer)
- **readme**: install from a tag and fix the dot-all flag (#19) ([`786db9b`](https://github.com/zig-utils/zig-regex/commit/786db9b3797d744039f8eb6fcf833a17eef82626)) by [@chrisbbreuer](https://github.com/chrisbbreuer)

### Tests

- **c-api**: time out on a pattern the compiler accepts ([`5784f76`](https://github.com/zig-utils/zig-regex/commit/5784f769f0b200be3c60601c2123f830835e40ec)) by [@chrisbbreuer](https://github.com/chrisbbreuer)
- **parser**: cover an escaped hyphen in a class (#22) ([`aa999f9`](https://github.com/zig-utils/zig-regex/commit/aa999f95f3f362ab7c510e84dc50e5978f79e045)) by [@chrisbbreuer](https://github.com/chrisbbreuer)
- **backtrack**: analyze the tree before counting allocations ([`794ee42`](https://github.com/zig-utils/zig-regex/commit/794ee42fcac1d96e5e2432bfcacf838420c057bc)) by [@chrisbbreuer](https://github.com/chrisbbreuer)

### Build & CI

- **release**: take the release notes from pantry's changelog ([`360e479`](https://github.com/zig-utils/zig-regex/commit/360e47908d7d7e11ae83317bb267868ccff9c47a)) by [@chrisbbreuer](https://github.com/chrisbbreuer)
- **release**: allow a dry run ([`0bde200`](https://github.com/zig-utils/zig-regex/commit/0bde200ec3495c94d587f0dec1dc239f6935a559)) by [@chrisbbreuer](https://github.com/chrisbbreuer)
- build the C libraries and run the WebAssembly example ([`f8556ac`](https://github.com/zig-utils/zig-regex/commit/f8556ac4498c238d46f5d1dac08144d3b284def6)) by [@chrisbbreuer](https://github.com/chrisbbreuer)
- run the literal engines' unit tests in the test step ([`9588ec3`](https://github.com/zig-utils/zig-regex/commit/9588ec317850a579538e86588ac13376d31d1e0d)) by [@chrisbbreuer](https://github.com/chrisbbreuer)
- check formatting and allow manual runs ([`e87b2c8`](https://github.com/zig-utils/zig-regex/commit/e87b2c87cc9b81e6d677b3b14ba2d33286d1f9cf)) by [@chrisbbreuer](https://github.com/chrisbbreuer)
- **release**: create the GitHub release with the pantry action ([`6eb06b9`](https://github.com/zig-utils/zig-regex/commit/6eb06b9bc21ea2950d9319759a3262c3dff2d010)) by [@chrisbbreuer](https://github.com/chrisbbreuer)

### Chores

- apply zig fmt ([`c618b90`](https://github.com/zig-utils/zig-regex/commit/c618b907d1c4e935769d101b763aa0c8c3992c78)) by [@chrisbbreuer](https://github.com/chrisbbreuer)

### Contributors

- [@chrisbbreuer](https://github.com/chrisbbreuer)

## v0.5.3 - 2026-12-06

- perf(regex,vm): keep byte-mode single-entry captures with inline modifiers on linear Thompson PikeVM (40dbe3a)
- perf(compiler,backtrack): flatten alternation NFA & drop plus wrapper, hoist backtrack scratch/prefilter/prefix/CaptureSnapshots (916185b)
- perf(bt,onepass,vm): add SIMD .rep & 4x scanPair in bt, SIMD segment scans in onepass, and early-stop/pre-dedup in VM (a44c322)
- perf(program): add mid-match self-loop accel, O(1) transitionBytes, 4x scanAnchorPair, max_len reverse clamp, and approx shufti (fcbb838)
- perf(dfa): accelerate longestMatchFrom self-loops, use power-of-2 stride shift, add range/Shufti accel, and skip anchored closureOrdered (1d30369)
- perf(regex,optimizer,factors): add fast paths to findFrom/iterator/scanMatchingLines/DFA-anchored, fix BoundedLiteral shadowing, handle /iu factors, and optimize SearchDfaPool (3918b0c)
- perf(regex): add rare-byte 4x SIMD prefilters, SIMD Shufti RepeatMatcher, and AhoCorasick >64-literal fast path (c861067)
- feat(regex): support $&, $`, $', and $<name>/${name} in replace/replaceAll (6ec2b93)
- feat(literals): add AhoCorasick.findLeftmostFirst and SIMD eqlFolded (fbca4f2)
- fix(unicode,utf8_class): fix loose alias resolution & normalize clamping, add ASCII fast paths and fast small-set caseInvariant (751bdaf)
- fix(cli,c_api,examples): fix CLI --/stdin-before-compile/trailing-newline, c_api OOM code & const ptrs, and example UAF/UB/NaN bugs (fc797e5)
- fix(pretty_print,builder,macros): fix compact precedence/escaping/named/atomic/flag groups, builder errdefers & escaping, and macro escape/precedence bugs (397b9e2)
- fix(debug,profiling,benchmark): fix Zig 0.17 compile errors, real clock timing, saturation, and nested-quantifier detection (c660510)
- fix(backtrack): fix ECMAScript lookbehind loop captures, /v unicode_sets checks, \p{} WTF-8 pairs, \q{} lookbehind, unbounded 0x80 scan, capture leaks, and empty-repeat hang (0a23b8a)
- fix(compiler): fix ECMAScript lazy {m,n}? priority order and negated ASCII char_class UTF-8 codepoint matching (10e3e29)
- fix(parser,ast): fix /v RGI_Emoji leak, POSIX O(N^2), Annex B class escapes, decimalEscapeFallback truncation/bytes, /v punctuator/MayContainStrings/iv-property, and (?i) branch propagation (1ecec30)
- fix(build): isolate mod_tests link_libc/optimize and wire orphaned & bounded tests into test-core (0bcd9c7)
- fix(compiler,dfa,vm,bt,program): fix ECMAScript nullable + priority, bt .rep budget cap, dfa initMode OOM & empty NFA, vm start_pos bounds, and program dfa_cap==0 double-skip (d535d09)
- fix(optimizer,regex,factors): fix surrogate leadByte, /i class_set first_bytes, requiredLiteral under /i, BacktrackMatch allocator, fixedWidth overflow, and factors tie-break (1bac35d)
- fix(literals): fix Teddy from-overflow & load index validation, blob readHeader order, sbbf NaN, and AC 32-bit cast (94ba37b)
- test(anchors): update string_anchors \Z test to expect match before final newline (9c74a3d)
- fix(pattern_analyzer,lint,advanced_features): fix ReDoS false negatives, lint panics/false positives, and node teardown (7b98779)
- fix(ast_optimizer,nfa_optimizer): fix soundness bugs, memory leaks, state-ID corruption, and toDot compile error (99eeda6)
- perf(unicode,common): add ASCII O(1) fast-path to getGeneralCategory/CharClass and cap SpecMatcher linear scan (b23d73f)
- perf(literals): optimize Teddy Slim recurrence/16B tail/bucket early-exit, AC sparse binary search & dead-edge trim, and Sbbf bitmask compaction (0a780d7)
- perf(backtrack): eliminate hot-loop capture allocs, add anchored_start prefilter, and flatten alternation spines (31eecd0)
- perf(vm,onepass): O(1) generation visited, single-pass O(n) VM.find, packed capture slots, and zero-alloc onepass probes (f094477)
- perf(bt): merge/elide undo frames, add anchored_start, fix cloop firstBytes, and add SIMD prefilter (c4f6c09)
- perf(program,regex): fix NEON movemask anti-pattern, wire Teddy multi-literal prefilter, add forward/reverse/NFA skip optimizations (90c48f0)
- perf(optimizer,regex): fix O(N^3) longestCommonSubstring, keep CI VM first_bytes, avoid redundant scans and O(N*min) unicode_repeat_atom (a306d72)
- perf(dfa): add byte equivalence classes, @ctz bitset scans, start_closure fix, premultiplied loop, SIMD accel, and cache reset (87e60c0)
- perf(utf8_class,compiler): collapse surrogate/ASCII ranges, share continuation suffixes, and optimize caseInvariant (4e1f7e2)
- fix(anchor): distinguish \Z from \z before trailing newline (b3d192f)
- fix(bt): fix lookbehind branch/length order, bounded empty-loop exit, and duplicate named backrefs (a533d81)
- fix(backtrack): fix PCRE atomic loops, backref continuations, lookbehind flags, captures, UTF-8, /v, and ReDoS (81eac4b)
- fix(ast): fix ClassSet range/property case folding, legacy folding, and /v negated/string ops (91bcfc6)
- fix(named_captures): prevent OOM double-free in register and make count const (44bcf9a)
- fix(thread_safety): stabilize RegexCache pointers across rehashes and update docs (be51ed7)
- fix(c_api): add null checks, own null-terminated match text, and sync version 0.5.2 (401da8f)
- fix(errors): eliminate ErrorHelper stack-use-after-return and update format for Zig 0.17 (a9c2194)
- fix(vm): fix OOM capture leaks and pool best match in matchAtLongest (49a3a49)
- fix(literals): harden AhoCorasick validation, Teddy/Sbbf bounds, and sbbf.theoreticalFpr (235ef41)
- fix(bt): initialize Scratch.counters, saturate lengthRange, and validate instruction flags (781a1bb)
- fix(factors): fix empty-repeat hang, O(K^2) concat inner growth, and Unicode fold soundness (8158581)
- fix(compiler): enforce max_states for all dialects, fix /v unicode checks, and skip O(N^2) capture scan (a668570)
- fix(parser): fix decimal escape OOB/overflow, /v OOB/nesting, in_class reset, and errdefers (7055a94)
- fix(regex): widen digit type in braced replacement expansion (c7506d7)
- fix(regex): stream replaceAll to fix OOM UB, support $10+, and clamp countMatchingLinesParallel (c2f7e7c)
- fix(program): enforce step_budget in dfaReverseStart and fix leftmost-first/bounds edge cases (8854eff)
- fix(reverse): run reverse LazyDfa unordered and guard empty NFAs (0771575)
- fix(regex): preserve compile_flags for requiredFactors and fix optimizer hints/selectivity (a1c3962)
- fix(regex): fix backtracking findAll/count context, findFrom bounds, captures_present, and UTF-8 empty advance (612fd48)
- fix(unicode): keep official Unicode gc aliases digit, punct, and cntrl in strict mode (c908d54)
- fix(unicode): reject invalid UTF-8 lead bytes/surrogates and fix resolveProperty (de67580)
- fix(onepass): check disjointness across nullable segments and exclude CR from dot (f65454c)
- fix(regex): restrict dfaFailSkip to leading unbounded class bytes (ec5d711)
- fix(backtrack): match lookbehinds forwards in PCRE mode, as PCRE2 does (e0bd279)
- fix(backtrack): take an empty loop iteration as PCRE does in PCRE mode (2783b55)
- fix(backtrack): try every end of a loop body with choices in patterns with a backreference (5b2754f)
- fix(backtrack): keep a group's capture from an earlier iteration in PCRE mode (95cfb43)
- fix(backtrack): report allocation failures instead of turning them into misses (4c786d4)
- test(bench): compare Regex's backtracker with PCRE2 (9e67b53)
- fix(backtrack): try every end of a loop body with choices (02b8898)

## v0.5.2 - 2026-11-24

- perf(regex): keep isMatch's search DFA warm between calls (0d4b9b5)
- feat(bench): benchmark every CRS @rx pattern against PCRE2 (aa6543d)
- docs(bench): record the CRS results (523c2c6)

### Changes (v0.5.2)

- `Regex.isMatch` keeps its lazy search DFA between calls instead of building
  it from scratch every time (#56). Each `Regex` holds up to four warm DFAs,
  claimed and returned atomically, so a shared `Regex` is still safe to use
  from several threads, and a moved `Regex` keeps working. A DFA larger than
  256 states after a call is freed rather than kept. On OWASP CRS 4.28.0's 318
  `@rx` patterns, span-only `isMatch` over 24 request values went from 362.7 ms
  to 0.99 ms, against 8.59 ms for the PCRE2 interpreter and 0.56 ms with JIT,
  with identical results. The first calls, while DFAs are built, still cost
  160 to 260 ms over all patterns.
- `isMatch` on a pattern with lazy quantifiers now uses the search DFA: laziness
  changes which match is reported, never whether one exists. `find` is
  unchanged.
- Adding a lazy DFA state is all or nothing when memory runs out. Before, a
  failed allocation could free a state's key twice or leave the tables out of
  step, and a failed DFA construction leaked its buffers.
- `benchmarks/crs/compare.sh <crs-checkout>` measures every `@rx` pattern of a
  CRS checkout against PCRE2 and fails on any disagreement
  (docs/BENCHMARKS.md).

## v0.5.1 - 2026-11-23

- fix(backtrack): search on a per-call copy of the engine (#54) (a97e44a)
- perf(backtrack): store subtree facts on each node instead of re-walking (#55) (b5df4c1)

### Changes (v0.5.1)

- A `Regex` on the backtracking engine is safe to search from several threads
  at once. Each search runs on its own copy of the engine's match state
  instead of writing into the shared `Regex`; before, concurrent searches
  raced and returned wrong matches (#54). `(?i)`, lazy quantifiers, repeated
  groups and lookarounds all select this engine.
- The stored engine's `step_count` no longer changes when you search. Read a
  search's step count with the new `Regex.searchSteps(input)`.
- The backtracker computes what each subtree contains once, at compile time,
  instead of walking the subtree every time it asks while matching (#53). The
  full OWASP CRS rule set through zig-waf: a 1 KB form POST went from 85.6 ms
  to 11.9 ms.

## v0.5.0 - 2026-11-18

- docs(bench): measure regex.bt programs against PCRE2 (ad5a5c4)
- feat(bt): add serialisable bounded-backtracking programs (fed0c83)
- feat(regex): support atomic groups (?>...) (71ccdcd)

### Highlights (v0.5.0)

The constructs a linear `Program` cannot run now have a home that keeps its
guarantees: `regex.bt`, a bounded-backtracking program that is serialisable,
loads in place without allocating, matches with a fixed-size scratch and no
recursion, and stops at a per-search step budget. Atomic groups parse and
run everywhere. Numbers and the PCRE2 differential are in
docs/BENCHMARKS.md.

### New APIs

- `regex.bt`: `bt.Program` (`compile`, `bytes`, `load`, `dupe`,
  `capacity`, `isMatch`, `find`, `findFrom`, `iterator`, `findAll`, `count`),
  `bt.Scratch` (`init`, `initCapacity`, `initBuffer`, `bytesNeeded`,
  `step_budget`, `steps`), `bt.Capacity` (`slots`, `counters`, `frames`),
  `bt.MatchError` (`ScratchTooSmall`, `BudgetExceeded`, `StackExhausted`),
  `bt.magic` and `bt.format_version`. Byte mode: backreferences (numbered,
  `\k<name>`, `(?P=name)`), lookahead, bounded lookbehind, atomic groups,
  counted repeats with a counter instead of copies (`x{50000,}` is a few
  instructions) and inline modifiers, with PCRE's leftmost-first matching
  and its empty-iteration rule.
- Atomic groups `(?>...)` parse (they were a syntax error). `Regex` runs them
  on its backtracker; `Regex` and `Program` run one whose body always matches
  a single length as a plain group.
- `MODE=bt benchmarks/pcre2/diff.sh` and `zig build test-bt`.

## v0.4.1 - 2026-11-18

- feat(program): compile inline modifiers into byte-mode programs (4065d58)
- fix(parser): read {,n} as {0,n} and parse (?P=name) outside ECMAScript (31c6e85)

### Changes (v0.4.1)

From zav's E13 differential of ClamAV PCRE subsignatures and YARA regex
strings against PCRE2 (#51):

- `{,n}` is `{0,n}` outside ECMAScript, as in YARA, Perl 5.34 and PCRE2
  10.43 and later; ECMAScript keeps it literal (Annex B) and `{,}` is literal
  everywhere. Before, every pattern was read the ECMAScript way.
- `(?P=name)` parses as a named backreference (it was a syntax error), and
  `(?P<name>...)` enables `\k<name>` as `(?<name>...)` does.
- A standalone `(?flags)` lasts to the end of its group, later alternatives
  included (`(a(?i)b|c)` matches `C`), as in PCRE2 and Perl; it used to end at
  the next `|`.
- Byte-mode `Program.compile` builds inline modifiers (`(?i)`, `(?s:..)`,
  `(?-i:..)`, `(?m:..)`) into the program instead of refusing them with
  `error.UnsupportedByProgram`.

## v0.4.0 - 2026-11-18

- docs(bench): measure programs against PCRE2 after leftmost-first and prefilters (7091a3f)
- feat(program): add leftmost-first programs, reverse start search and prefilters (56d39f1)
- perf(compiler): nest the optional copies of capture-free bounded repeats (b1d4b85)
- fix(regex): end literal-alternation fast-path matches leftmost-longest (b82ec26)
- fix(bench): time basic and prefix benchmarks on the std.Io clock (1797d27)
- fix(parser): walk flat patterns along their spine in post-parse checks (f8c1ad3)

### Highlights (v0.4.0)

Programs gain PCRE2's match semantics and stop rescanning: a leftmost-first
match kind, a reverse DFA that finds match starts in linear time, and a start
prefilter that also works for patterns with assertions. Measured numbers
against PCRE2 are in docs/BENCHMARKS.md.

### New APIs

- `program.MatchKind` (`.leftmost_longest`, the default, and
  `.leftmost_first`) and `program.BuildOptions`, taken by
  `Program.compileWithOptions` and `Program.fromRegexWithOptions`.
  `Program.matchKind()` reports a program's kind; `bytes()`/`load()` keep it.
  Leftmost-first programs end matches where PCRE2, Perl and YARA do:
  alternatives in order, greedy and lazy repeats honoured.
- `vm.VM.matchAtLeftmostFirst` is public (the reference the leftmost-first
  tests use).
- `benchmarks/pcre2/diff.sh`: a differential test of leftmost-first programs
  against PCRE2; `zig build bench-basic` for the Regex micro-benchmarks.

### Behaviour changes

- The program blob layout is version 2 (`program.format_version`): it adds
  the match kind, the reversed program and the prefilter. Blobs written by
  0.3.x fail to load with `error.UnsupportedVersion`; rebuild them from their
  patterns.
- `Program.capacity().states` counts the reversed program's extra start
  state, and `Scratch.bytesNeeded` grew to `56N + 4D(C+1) + 4D(W+9) + 4H +
  16W + 40` bytes (`Scratch.boundFor`); `max_dfa_states` is now 2,088,991.
- `Regex.find`, `findAll`, `count` and the iterator end a top-level literal
  alternation leftmost-longest outside ECMAScript (`a|ab` finds `ab`), as the
  rest of `Regex` already did (#50).
- Bounded repeats of a capture-free atom compile their optional copies
  nested (`x{0,3}` as `(?:x(?:x(?:x)?)?)?`), as RE2 and Rust's regex-syntax
  do; matches are unchanged.

## v0.3.1 - 2026-11-18

- fix(program): compile repeated alternations and lazy repeats as programs (11ec9c0)

## v0.3.0 - 2026-11-18

- perf(bench): measure every literal matcher and byte-mode regex against PCRE2 (9b77709)
- fix(program): compile capture groups inside alternations as programs (f8ddb54)
- build: pin Zig 0.17.0-dev.1857 and apply its formatter (5544c99)
- feat(program): serialise programs and load them without allocation (48f6ea6)
- feat(factors): add a required-literal factor extraction API (3fa5506)
- feat(program): add a configurable DFA state cap and per-search step budget (70ec06f)
- feat(program): add flat programs and an allocation-free scratch matcher (08053cc)
- test(backtrack): keep the exact-budget test on the backtracker (95ca770)
- feat(regex): add byte-mode compilation for raw binary patterns (c4031b6)
- feat(literals): add sampled split-block Bloom prefilter (0af5bd5)
- feat(literals): add binary-safe Aho-Corasick with pattern ids (6992767)
- feat(literals): add Teddy multi-literal search (90c8649)
- fix(regex): lower case invariant Unicode sets without backtracking (684d848)
- fix(regex): recognize unconditional atomic assertion tails (c7da4fd)
- fix(regex): lower single-entry captures and nested complements (8894d44)
- fix(regex): recognize Unicode singleton separator atoms (732424d)
- fix(regex): recognize disjoint literal separator choices (8eb34df)
- fix(regex): keep literal predicates out of transition payloads (da4d2a6)
- fix(regex): execute fixed literal assertions in ordered NFA (5010174)
- fix(regex): route capture-free ordered repeats through NFA (361a0f3)
- fix(backtrack): recycle unreachable continuation states (16df987)
- fix(backtrack): search sparse lazy captures by continuation (974a077)
- fix(backtrack): retain capture-aware continuations (1117a2b)
- fix(backtrack): preserve finite repeat choice order (89d9c20)
- fix(backtrack): reconstruct final captures in fixed repeats (ab2ab7e)
- fix(backtrack): complete fixed capture-free repetitions (a341f0c)
- fix(backtrack): preserve choices inside single required repetitions (b4ff843)
- fix(backtrack): report exhausted search budgets as errors (16687e4)
- fix(parser): distinguish escaped hyphens from range separators (429fa48)
- fix(matcher): separate persistent scratch allocation (fdd9c2e)
- fix(backtrack): retain captures after a failed bounded iteration (#30) (601edb4)
- fix(ecmascript): reject quantified assertions and `(?P`, and name three more compile reasons (1d3e5c9)
- fix(ecmascript): stop refusing linear-engine patterns as ReDoS risks (30c1fa9)
- fix(ecmascript): leftmost-first captures and match ends in the VM and lazy DFA (#27) (bc14170)
- fix(ecmascript): treat CR, U+2028 and U+2029 as line terminators for multiline anchors (#28) (6e805ad)
- fix(backtrack): compare ECMAScript ignoreCase backreferences after Canonicalize (#29) (452345d)
- perf(compile): keep diagnostics off the default path (73cc22d)
- feat(parser): retain exact compile failure reasons (4783058)
- fix(compile): walk pattern spines instead of recursing over them (#23) (3e8654e)
- fix(onepass): decline non-ASCII input instead of counting bytes as characters (c60344d)
- fix(compat): avoid removed ArrayList getLast (#21) (87e9ca2)
- fix(parser): make class-set construction failure-atomic (#20) (cfb24da)
- fix(parser): roll back RegExp AST allocations on OOM (#20) (e9ea8b5)
- fix(parser): allow opening bracket class atoms (7196733)
- feat(matcher): reuse findFrom scratch (0da6eb2)
- fix(regex): keep backref repeats dynamic (2de4668)
- fix(regex): preserve quantified lookahead repeats (d0ae54e)
- fix(regex): bound unicode repeat backtracking (58907ef)
- fix(regex): consume unicode shorthand code points (489b114)
- docs: update Discord community links (3c42573)
- docs: add Community section to README (db1b9a7)

### Highlights (v0.3.0)

Byte mode, allocation-free matching and the multi-literal engines that
zig-anti-virus and zig-waf build on. Measured numbers are in
docs/BENCHMARKS.md.

### New APIs

- **Byte mode** (`CompileFlags.bytes`): the pattern and the input are raw
  bytes. `\xHH` and `\x{H..}` are single bytes, `.` matches one byte (any but
  `\n` without `dot_all`), classes are byte sets, `\s` is ASCII and case
  folding is ASCII only. Constructs defined over code points fail with the new
  `error.UnsupportedInBytesMode`.
- **Flat programs** (`regex.program`, `Program`, `Scratch`): a compiled
  pattern in one relocatable, checksummed blob, matched with a caller-sized
  `Scratch` that never allocates. `isMatch`, `find`, `findFrom`, `iterator`,
  `findAll` and `count` report spans. `Program.bytes()` serialises a program
  and `Program.load()` validates one in borrowed memory (an mmapped file)
  without allocating. `Program.compile` compiles groups as non-capturing, so
  an alternation of capture groups is still a program.
- **Search limits**: `Capacity.dfa_states` caps the lazy DFA per scratch (a
  search that outgrows it finishes on the NFA simulation), and
  `Scratch.step_budget` bounds the work of one search with
  `error.BudgetExceeded`.
- **Required-literal factors** (`regex.factors`, `requiredFactors`): literal
  strings every match must contain, for building prefilters.
- **Multi-literal engines** (`regex.literals`): `Teddy` (SIMD, up to 64
  literals), binary-safe `AhoCorasick` (dense and sparse layouts, ASCII case
  folding, pattern ids, all-matches, leftmost-longest and streaming search)
  and `Sbbf`, a sampled split-block Bloom prefilter over 4-byte grams with
  stride tiers. Each builds a relocatable blob that is searched in place and
  never allocates while searching.
- `Regex.compileWithoutCaptures`: compile with every group non-capturing.
- `Regex.compileWithFlagsDiagnostic` and `CompileErrorReason`: the exact parse
  failure reason next to the stable `RegexError`.
- `zig build bench`: the benchmark suite behind docs/BENCHMARKS.md, and
  `benchmarks/pcre2/compare.sh` for the PCRE2 comparison.

### Breaking changes

- Zig 0.17.0-dev.1857 or newer is required (`minimum_zig_version`).
- `RegexError` has a new member, `UnsupportedInBytesMode`; exhaustive
  switches over it need a prong.
- ECMAScript mode (`CompileFlags.ecmascript`) now matches leftmost-first with
  ECMAScript's repeat rules in the VM and lazy DFA, treats CR, U+2028 and
  U+2029 as multiline line terminators, and compares ignoreCase
  backreferences after Canonicalize. Match ends and captures can differ from
  0.2.x on the same pattern. It no longer refuses linear-engine patterns such
  as `/(a*)*/` as ReDoS risks.
- An exhausted backtracking search budget is reported as an error from every
  search, transform and iterator instead of as "no match".
