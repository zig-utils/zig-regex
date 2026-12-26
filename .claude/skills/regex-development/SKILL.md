---
name: regex-development
description: Develop, debug, and optimize zig-regex engines — parser, AST/NFA optimizers, Thompson NFA, lazy DFA, one-pass, bounded backtracking, flat Program/Scratch matcher, literal/SIMD prefilters (Teddy, Aho-Corasick), Unicode/ECMAScript modes, and C ABI. Use when editing src/*.zig, debugging match semantics, optimizing per-line matching with Regex.matcher(), or integrating zig-regex into zig-js, zig-waf, or zig-anti-virus.
---

# zig-regex engine development

`zig-regex` is a zero-dependency Zig regular expression library (Zig `0.17.1`,
pinned in `build.zig.zon` and `deps.yaml`) powering downstream engines including
`zig-js`, `zig-waf`, and `zig-anti-virus`.

## 1. Architecture map

- Public entry points: [`src/root.zig`](../../../src/root.zig), [`src/regex.zig`](../../../src/regex.zig), [`src/c_api.zig`](../../../src/c_api.zig), [`src/zig_regex.h`](../../../src/zig_regex.h)
- Front-end & optimization: [`src/parser.zig`](../../../src/parser.zig), [`src/ast.zig`](../../../src/ast.zig), [`src/ast_optimizer.zig`](../../../src/ast_optimizer.zig), [`src/compiler.zig`](../../../src/compiler.zig), [`src/nfa_optimizer.zig`](../../../src/nfa_optimizer.zig), [`src/optimizer.zig`](../../../src/optimizer.zig), [`src/pattern_analyzer.zig`](../../../src/pattern_analyzer.zig)
- Execution engines: [`src/vm.zig`](../../../src/vm.zig) (Thompson NFA), [`src/dfa.zig`](../../../src/dfa.zig) (lazy DFA), [`src/onepass.zig`](../../../src/onepass.zig), [`src/backtrack.zig`](../../../src/backtrack.zig), [`src/bt.zig`](../../../src/bt.zig) (bounded backtracking), [`src/program.zig`](../../../src/program.zig) (flat allocation-free `Program`/`Scratch`), [`src/reverse.zig`](../../../src/reverse.zig)
- Prefilters & literals: [`src/literals/`](../../../src/literals/) (`simd.zig`, `teddy.zig`, `aho_corasick.zig`, `sbbf.zig`, `blob.zig`), [`src/factors.zig`](../../../src/factors.zig)
- Unicode & ECMAScript data (generated — never hand-edit): `src/unicode_*_data.zig`, `src/rgi_emoji_data.zig`

## 2. Critical semantic and performance invariants

1. **Per-line / repeated matching MUST reuse state (`Regex.matcher()` or `Program`/`Scratch`):**
   `Regex.find`, `count`, `isMatch`, and `findAll` construct a fresh lazy DFA
   per call so `Regex` remains immutable and safely shareable across threads.
   Calling them in a per-line loop pays DFA subset-construction on every line
   (10-56x slower). Always use `Regex.matcher()` (or `Program` + `Scratch`) for
   repeated matching.
2. **Respect mixed match semantics across fast paths:**
   - Literal / alternation fast paths (`exact_literal`, `literal_set`) use
     **leftmost-first** (source order): `foo|foobar` on `"foobar"` -> `"foo"`.
   - The lazy DFA path uses **leftmost-longest** (tracks last accepting state).
   - Any new prefilter or reverse-DFA optimization must preserve the exact match
     semantics expected by existing tests and downstream callers (`zig-js`
     ECMAScript mode vs PCRE2/byte mode).
3. **ECMAScript vs PCRE2 dialect discipline:**
   Quantifiers like `{,n}`, `\p{...}` without `u`/`v` flags, and `v`-mode set
   operators differ strictly between ECMAScript and PCRE2/YARA modes. Keep
   dialect checks explicit in `src/parser.zig`.
4. **Backtracking capture order:**
   In `src/backtrack.zig`, match what follows a group before committing capture
   updates on backtracking paths so failed branches never leak stale captures.
5. **Concurrent edits:**
   Other agents or downstream `zig-js` builds may touch the main checkout. For
   multi-file changes, use a worktree under `../zig-regex-worktrees/` or commit
   small verified steps straight to `origin/main` frequently.
