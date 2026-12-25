// A small wrapper around zig-out/lib/zig_regex.wasm (`zig build wasm`), for
// browsers, Node.js, Bun and Deno. src/zig_regex.h documents the functions.

const FLAGS = { i: 1, m: 2, s: 4, x: 8, u: 16, v: 32 }
const ECMASCRIPT = 64
const ERRORS = {
  '-1': 'pattern over a limit of the engine',
  '-2': 'invalid pattern',
  '-3': 'out of memory',
  '-6': 'match error',
  '-7': 'step budget exceeded',
}

const encoder = new TextEncoder()
const decoder = new TextDecoder()

/** Instantiate the module from its bytes, a Response, or a promise of either. */
export async function load(source) {
  const module = await source
  const { instance } = module instanceof Response
    ? await WebAssembly.instantiateStreaming(module)
    : await WebAssembly.instantiate(module)
  const wasm = instance.exports

  // Growing the memory detaches old views, so make one for every access.
  const view = () => new DataView(wasm.memory.buffer)
  const bytes = (ptr, len) => new Uint8Array(wasm.memory.buffer, ptr, len)

  /** Call `use(ptr, len)` with a copy of `data` in the module's memory. */
  function withBytes(data, use) {
    const ptr = wasm.zig_regex_alloc(data.length)
    if (!ptr)
      throw new Error(ERRORS[-3])
    try {
      bytes(ptr, data.length).set(data)
      return use(ptr, data.length)
    }
    finally {
      wasm.zig_regex_dealloc(ptr, data.length)
    }
  }

  function check(code) {
    if (code < 0)
      throw new Error(ERRORS[code] ?? `error ${code}`)
    return code
  }

  return class Regex {
    #handle

    /** Compile `pattern`; `flags` are the letters of `i m s x u v`. */
    constructor(pattern, flags = '', { ecmascript = false } = {}) {
      let bits = ecmascript ? ECMASCRIPT : 0
      for (const flag of flags) {
        if (!(flag in FLAGS))
          throw new Error(`unknown flag: ${flag}`)
        bits |= FLAGS[flag]
      }
      withBytes(new Uint8Array(4), (error) => {
        this.#handle = withBytes(encoder.encode(pattern), (ptr, len) =>
          wasm.zig_regex_compile_with_flags(ptr, len, bits, error))
        check(view().getInt32(error, true))
      })
    }

    static get version() {
      const start = wasm.zig_regex_version()
      const end = bytes(0, wasm.memory.buffer.byteLength).indexOf(0, start)
      return decoder.decode(bytes(start, end - start))
    }

    test(input) {
      return withBytes(encoder.encode(input), (ptr, len) =>
        check(wasm.zig_regex_is_match_n(this.#handle, ptr, len)) === 1)
    }

    /** Every match as `{ text, start, end, groups }`, offsets being UTF-8 bytes. */
    matchAll(input) {
      const data = encoder.encode(input)
      const text = (start, end) => decoder.decode(data.subarray(start, end))
      const matches = []
      withBytes(data, (ptr, len) => withBytes(new Uint8Array(12), (out) => {
        const span = (match, index) => wasm.zig_match_get_capture(match, index, out, out + 4)
          ? [view().getUint32(out, true), view().getUint32(out + 4, true)]
          : undefined
        for (let from = 0; ;) {
          const match = wasm.zig_regex_find_at(this.#handle, ptr, len, from, out + 8)
          if (!match) {
            const code = view().getInt32(out + 8, true)
            if (code !== -4)
              check(code)
            return
          }
          const [start, end] = span(match, 0)
          const groups = []
          for (let i = 1; i <= wasm.zig_match_capture_count(match); i++) {
            const group = span(match, i)
            groups.push(group && text(...group))
          }
          wasm.zig_match_free(match)
          matches.push({ text: text(start, end), start, end, groups })
          from = end > start ? end : end + 1
        }
      }))
      return matches
    }

    /** Free the pattern's memory; the garbage collector does not do it. */
    free() {
      wasm.zig_regex_free(this.#handle)
      this.#handle = 0
    }
  }
}
