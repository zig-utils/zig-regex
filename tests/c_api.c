/* Uses src/zig_regex.h the way a C program does; run by `zig build test`. */
#include "zig_regex.h"

#include <stdio.h>
#include <string.h>

#define CHECK(condition)                                                  \
    do {                                                                  \
        if (!(condition)) {                                               \
            fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #condition); \
            return 1;                                                     \
        }                                                                 \
    } while (0)

int main(void) {
    static const char pattern[] = "(\\w+)=(\\d+)?";
    static const char input[] = "A=1\0b=\0c=33";
    const size_t input_len = sizeof(input) - 1;
    int error = 1;
    size_t start = 0, end = 0, matches = 0, len = 0;
    ZigRegex *regex;
    ZigMatch *match;
    char *replaced;

    CHECK(strchr(zig_regex_version(), '.') != NULL);

    CHECK(zig_regex_compile("(") == NULL);
    CHECK(zig_regex_compile_with_flags("[", 1, 0, &error) == NULL);
    CHECK(error == ZIG_REGEX_INVALID_PATTERN);

    regex = zig_regex_compile_with_flags(pattern, strlen(pattern), ZIG_REGEX_CASE_INSENSITIVE | ZIG_REGEX_MULTILINE, &error);
    CHECK(regex != NULL && error == ZIG_REGEX_OK);
    CHECK(zig_regex_capture_count(regex) == 2);
    CHECK(zig_regex_is_match(regex, "none") == 0);
    CHECK(zig_regex_is_match(NULL, "none") == ZIG_REGEX_NULL_POINTER);
    CHECK(zig_regex_is_match_n(regex, input, input_len) == 1);
    CHECK(zig_regex_count(regex, input, input_len) == 3);

    /* Every match, over input that contains NUL. */
    while ((match = zig_regex_find_at(regex, input, input_len, end, &error)) != NULL) {
        matches++;
        CHECK(zig_match_capture_count(match) == 2);
        CHECK(zig_match_get_capture(match, 2, &start, &end) == (matches != 2));
        CHECK(zig_match_get_capture(match, 0, &start, &end) == 1);
        CHECK(strlen(zig_match_get_text(match)) == end - start);
        CHECK(zig_match_get_start(match) == (int)start && zig_match_get_end(match) == (int)end);
        zig_match_free(match);
    }
    CHECK(error == ZIG_REGEX_NO_MATCH);
    CHECK(matches == 3);

    replaced = zig_regex_replace(regex, "x=1 y=2", 7, "$2", 2, 1, &len, &error);
    CHECK(replaced != NULL && len == 3 && strcmp(replaced, "1 2") == 0);
    zig_regex_string_free(replaced, len);

    zig_match_free(NULL);
    zig_regex_free(regex);
    zig_regex_free(NULL);
    return 0;
}
