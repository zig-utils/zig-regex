# WebAssembly

`zig build wasm` builds the C API as a WebAssembly module that needs no
imports, for browsers, Node.js, Bun and Deno:

```bash
zig build wasm
ls zig-out/lib/zig_regex.wasm
```

## JavaScript

[`examples/wasm/regex.mjs`](../examples/wasm/regex.mjs) wraps the module in a
class. Copy it into your project and adapt it as needed.

```javascript
import { load } from './regex.mjs'

// In a browser. In Node.js: await load(readFile('zig_regex.wasm'))
const Regex = await load(fetch('zig_regex.wasm'))

const regex = new Regex('(\\w+)=(\\d+)?', 'i')
regex.test('a=1') // true
regex.matchAll('a=1, b=')
// [ { text: 'a=1', start: 0, end: 3, groups: ['a', '1'] },
//   { text: 'b=', start: 5, end: 7, groups: ['b', undefined] } ]
regex.free()
```

`node examples/wasm/node.mjs` runs a complete example, as CI does.

- The flags are `i`, `m`, `s`, `x`, `u` and `v`. Pass `{ ecmascript: true }` as
  the third argument for JavaScript's own matching rules.
- Offsets count UTF-8 bytes, not UTF-16 code units.
- Call `free()` when done with a pattern: it lives in the module's memory,
  which the garbage collector does not manage.

## Calling the module directly

The exports are the functions of [`src/zig_regex.h`](../src/zig_regex.h), whose
pointers are offsets into the exported `memory`. The host has to copy strings
into that memory first; two more exports hand out space for them:

```c
void *zig_regex_alloc(size_t len);             /* 0 when out of memory */
void zig_regex_dealloc(void *ptr, size_t len); /* the same length */
```

A call may grow the memory, which detaches every `ArrayBuffer` view of it, so
create views after the call that needs them.

The module is single-threaded. To search in parallel, instantiate it in each
worker.
