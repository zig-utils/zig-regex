/*
 * zig_regex.h: C API of zig-regex, https://github.com/zig-utils/zig-regex
 *
 * `zig build lib` installs this header with a static and a shared library,
 * `zig build wasm` builds the same functions as a WebAssembly module.
 *
 * A compiled regex may be used by several threads at once, except while it is
 * freed or its step budget is set. Every offset is a byte offset. Input is
 * UTF-8 text unless the pattern was compiled with ZIG_REGEX_BYTES.
 */
#ifndef ZIG_REGEX_H
#define ZIG_REGEX_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ZigRegex ZigRegex;
typedef struct ZigMatch ZigMatch;

/* Error codes. Functions returning a number return them as they are. */
typedef enum {
    ZIG_REGEX_OK = 0,
    /* Valid, but over one of the engine's limits, or an unknown flag bit. */
    ZIG_REGEX_COMPILE_ERROR = -1,
    ZIG_REGEX_INVALID_PATTERN = -2,
    ZIG_REGEX_OUT_OF_MEMORY = -3,
    ZIG_REGEX_NO_MATCH = -4,
    ZIG_REGEX_NULL_POINTER = -5,
    ZIG_REGEX_MATCH_ERROR = -6,
    /* The search ran out of its step budget. */
    ZIG_REGEX_TIMEOUT = -7
} ZigRegexError;

/* Flags of zig_regex_compile_with_flags. */
#define ZIG_REGEX_CASE_INSENSITIVE (1u << 0)
#define ZIG_REGEX_MULTILINE        (1u << 1) /* ^ and $ match at line breaks */
#define ZIG_REGEX_DOT_ALL          (1u << 2) /* . matches a newline too */
#define ZIG_REGEX_EXTENDED         (1u << 3) /* ignore whitespace and #-comments */
#define ZIG_REGEX_UNICODE          (1u << 4) /* ECMAScript's u flag */
#define ZIG_REGEX_UNICODE_SETS     (1u << 5) /* ECMAScript's v flag */
#define ZIG_REGEX_ECMASCRIPT       (1u << 6) /* ECMAScript syntax and semantics */
#define ZIG_REGEX_BYTES            (1u << 7) /* pattern and input are raw bytes */

/* ---- Compiling ---- */

/* Compile a NUL-terminated pattern without flags. NULL when it is invalid. */
ZigRegex *zig_regex_compile(const char *pattern);

/* Compile pattern_len bytes under flags. NULL on an error, whose code is in
 * *error_code; error_code may be NULL. */
ZigRegex *zig_regex_compile_with_flags(const char *pattern, size_t pattern_len,
                                       uint32_t flags, int *error_code);

/* Free a compiled regex. NULL is ignored. */
void zig_regex_free(ZigRegex *regex);

/* The number of capture groups, the whole match not included. */
size_t zig_regex_capture_count(const ZigRegex *regex);

/* The number of the group called name, or 0 when there is none. */
size_t zig_regex_capture_index(const ZigRegex *regex, const char *name);

/* Limit the steps of one search on the backtracking engine, which patterns
 * with backreferences or lookaround need. A search that runs out reports
 * ZIG_REGEX_TIMEOUT. */
void zig_regex_set_step_budget(ZigRegex *regex, size_t steps);

/* ---- Searching ---- */

/* 1 when the pattern matches somewhere in the input, 0 when not, or an error
 * code. The _n form takes a length, so the input may contain NUL. */
int zig_regex_is_match(const ZigRegex *regex, const char *input);
int zig_regex_is_match_n(const ZigRegex *regex, const char *input, size_t input_len);

/* The number of matches that do not overlap, or an error code. */
ptrdiff_t zig_regex_count(const ZigRegex *regex, const char *input, size_t input_len);

/* The first match in a NUL-terminated input; NULL without one. Free it with
 * zig_match_free. */
ZigMatch *zig_regex_find(const ZigRegex *regex, const char *input);

/* The first match at or after byte start of the input. ^, \b and lookbehind
 * see the bytes before start. NULL without a match, when *error_code is
 * ZIG_REGEX_NO_MATCH, or on an error; error_code may be NULL.
 *
 * To visit every match, go on from the end of the last one, one character
 * further when it was empty. */
ZigMatch *zig_regex_find_at(const ZigRegex *regex, const char *input, size_t input_len,
                            size_t start, int *error_code);

/* Replace the first match, or every match when all is not 0. In the
 * replacement $1, ${name} and $& stand for what the groups and the whole
 * pattern matched, $$ for a dollar sign.
 *
 * Returns a NUL-terminated string and its length in *result_len. Free it with
 * zig_regex_string_free. NULL on an error; error_code may be NULL. */
char *zig_regex_replace(const ZigRegex *regex, const char *input, size_t input_len,
                        const char *replacement, size_t replacement_len, int all,
                        size_t *result_len, int *error_code);

/* Free a string of zig_regex_replace, len being its *result_len. */
void zig_regex_string_free(char *string, size_t len);

/* ---- Matches ---- */

/* The matched text, NUL-terminated. It lives as long as the match does. */
const char *zig_match_get_text(const ZigMatch *match);

/* Where the match starts and ends (exclusive); -1 when that is over INT_MAX.
 * zig_match_get_capture(match, 0, ...) has no such limit. */
int zig_match_get_start(const ZigMatch *match);
int zig_match_get_end(const ZigMatch *match);

/* The number of capture groups, whether they took part in the match or not. */
size_t zig_match_capture_count(const ZigMatch *match);

/* Where group index matched: 0 is the whole match, 1 the first group. Returns
 * 1 and sets *start and *end, or 0 when the group took no part in the match or
 * does not exist. */
int zig_match_get_capture(const ZigMatch *match, size_t index, size_t *start, size_t *end);

/* Free a match. NULL is ignored. */
void zig_match_free(ZigMatch *match);

/* The library's version, for example "1.2.3". */
const char *zig_regex_version(void);

#ifdef __wasm__
/* WebAssembly only: memory for the host to pass strings in. */
void *zig_regex_alloc(size_t len);
void zig_regex_dealloc(void *ptr, size_t len);
#endif

#ifdef __cplusplus
}
#endif

#endif /* ZIG_REGEX_H */
