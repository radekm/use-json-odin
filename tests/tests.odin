package tests

import "core:slice"
import "core:strings"
import "core:testing"
import "../ujson"

@(test)
test_reading_without_parsing :: proc(t: ^testing.T) {
    // Manually construct representation of
    // { "str": "Hello", "num": 123, "list": [0.12, true, null] }
    dict: ujson.Dict
    defer delete(dict.entries)  // Only this map is dynamic, otherwise everything is on stack.

    s := ujson.String{ string = "Hello" }
    dict.entries["str"] = ujson.Value(uintptr(&s) | uintptr(ujson.Kind.String))

    n := ujson.Number{ number = "123" }
    dict.entries["num"] = ujson.Value(uintptr(&n) | uintptr(ujson.Kind.Number))

    n2 := ujson.Number{ number = "0.12" }

    list: ujson.List
    list.items = []ujson.Value{
        ujson.Value(uintptr(&n2) | uintptr(ujson.Kind.Number)),
        ujson.Value(               uintptr(ujson.Kind.True)),
        ujson.Value(               uintptr(ujson.Kind.Null)),
    }

    dict.entries["list"] = ujson.Value(uintptr(&list) | uintptr(ujson.Kind.List))

    root := ujson.Value(uintptr(&dict) | uintptr(ujson.Kind.Dict))

    // Test reading.
    reader: ujson.Reader
    ujson.reader_init(&reader, root)
    defer ujson.reader_destroy(&reader)

    cur := ujson.reader_get_root_cursor(&reader)
    dict_cur := ujson.dict(cur)
    testing.expect_value(t, ujson.key_str(dict_cur, "str"), "Hello")
    testing.expect_value(t, ujson.key_num_as_str(dict_cur, "num"), "123")

    list_cur := ujson.key_list(dict_cur, "list")
    idx := 0
    for cur in ujson.item(&list_cur) {
        switch idx {
        case 0:
            testing.expect_value(t, ujson.num_as_str(cur), "0.12")
        case 1:
            testing.expect_value(t, ujson.boolean(cur), true)
        case 2:
            testing.expect_value(t, ujson.not_null(cur), false)
        case:
            testing.fail(t)
        }
        idx += 1
    }
    testing.expect_value(t, idx, 3)  // List has 3 items.

    _, found := ujson.key_opt(dict_cur, "non-existent key")
    testing.expect_value(t, found, false)

    testing.expect_value(t, ujson.reader_has_error(&reader), false)
}

@(test)
test_parsing_and_reading :: proc(t: ^testing.T) {
    s := `{ "str": "Hello", "num": 123, "list": [0.12, true, null, false, ] }`
    input := slice.clone(transmute([]u8)s)
    defer delete(input)

    root, max_depth, parsed_bytes, parsed_pos, err := ujson.parse_prefix_and_mutate_input(input)
    testing.expect_value(t, err, nil)

    // Test reading.
    reader: ujson.Reader
    ujson.reader_init(&reader, root)
    defer ujson.reader_destroy(&reader)

    cur := ujson.reader_get_root_cursor(&reader)
    dict_cur := ujson.dict(cur)
    testing.expect_value(t, ujson.key_str(dict_cur, "str"), "Hello")
    testing.expect_value(t, ujson.key_num_as_str(dict_cur, "num"), "123")

    list_cur := ujson.key_list(dict_cur, "list")
    idx := 0
    for cur in ujson.item(&list_cur) {
        switch idx {
        case 0:
            testing.expect_value(t, ujson.num_as_str(cur), "0.12")
        case 1:
            testing.expect_value(t, ujson.boolean(cur), true)
        case 2:
            testing.expect_value(t, ujson.not_null(cur), false)
        case 3:
            testing.expect_value(t, ujson.boolean(cur), false)
        case:
            testing.fail(t)
        }
        idx += 1
    }
    testing.expect_value(t, idx, 4)  // List has 4 items.

    _, found := ujson.key_opt(dict_cur, "non-existent key")
    testing.expect_value(t, found, false)

    testing.expect_value(t, ujson.reader_has_error(&reader), false)
}

@(test)
test_unicode_parsing :: proc(t: ^testing.T) {
    // Unicode without escape sequences.
    {
        // Code points 'pč∞🙈'.
        s := "\"1-byte code point 'p', 2-byte code point '\xc4\x8d', 3-byte code point '\xe2\x88\x9e', 4-byte code point '\xf0\x9f\x99\x88'\""
        input := slice.clone(transmute([]u8)s)
        defer delete(input)

        root, max_depth, parsed_bytes, parsed_pos, err := ujson.parse_prefix_and_mutate_input(input)
        testing.expect_value(t, max_depth, 0)
        testing.expect_value(t, parsed_bytes, 43 + 2 + 22 + 3 + 22 + 4 + 2)
        testing.expect_value(t, parsed_pos.line, 0)
        testing.expect_value(t, parsed_pos.code_point, 43 + 1 + 22 + 1 + 22 + 1 + 2)
        testing.expect_value(t, err, nil)

        reader: ujson.Reader
        ujson.reader_init(&reader, root)
        defer ujson.reader_destroy(&reader)

        cur := ujson.reader_get_root_cursor(&reader)
        // Reader reads the same string as `s` but without double quotes.
        testing.expect_value(t, ujson.str(cur), s[1:len(s) - 1])
        testing.expect_value(t, ujson.reader_has_error(&reader), false)
    }

    // Unicode with `\uXXXX` escape sequences.
    {
        // Code points 'pč∞🙈'. The last code point intetionally used lower case hex digits.
        s := "\"1-byte cp '\\u0070', 2-byte cp '\\u010D', 3-byte cp '\\u221E', 4-byte cp '\\ud83d\\ude48'\""
        input := slice.clone(transmute([]u8)s)
        defer delete(input)

        root, max_depth, parsed_bytes, parsed_pos, err := ujson.parse_prefix_and_mutate_input(input)
        testing.expect_value(t, max_depth, 0)
        testing.expect_value(t, parsed_bytes, 12 + 6 + 14 + 6 + 14 + 6 + 14 + 12 + 2)
        testing.expect_value(t, parsed_pos.line, 0)
        testing.expect_value(t, parsed_pos.code_point, parsed_bytes)
        testing.expect_value(t, err, nil)

        reader: ujson.Reader
        ujson.reader_init(&reader, root)
        defer ujson.reader_destroy(&reader)

        cur := ujson.reader_get_root_cursor(&reader)
        // Reader reads string where escape sequences are replaced by actual code points.
        testing.expect_value(t, ujson.str(cur), "1-byte cp 'p', 2-byte cp 'č', 3-byte cp '∞', 4-byte cp '🙈'")
        testing.expect_value(t, ujson.reader_has_error(&reader), false)
    }

    // Overlong encodings are rejected.
    {
        // 1-byte code point `p` encoded in 2, 3 and 4 bytes.
        {
            cp1as2 := "\"Foo \xC1\xB0 bar\""
            input := slice.clone(transmute([]u8)cp1as2)
            defer delete(input)

            root, max_depth, parsed_bytes, parsed_pos, err := ujson.parse_prefix_and_mutate_input(input)
            testing.expect_value(t, max_depth, 0)
            testing.expect_value(t, parsed_bytes, 5)
            testing.expect_value(t, parsed_pos.line, 0)
            testing.expect_value(t, parsed_pos.code_point, 5)
            testing.expect_value(t, err, ujson.Invalid_Utf8{})
        }
        {
            cp1as3 := "\"Foo \xE0\x81\xB0 bar\""
            input := slice.clone(transmute([]u8)cp1as3)
            defer delete(input)

            root, max_depth, parsed_bytes, parsed_pos, err := ujson.parse_prefix_and_mutate_input(input)
            testing.expect_value(t, max_depth, 0)
            testing.expect_value(t, parsed_bytes, 5)
            testing.expect_value(t, parsed_pos.line, 0)
            testing.expect_value(t, parsed_pos.code_point, 5)
            testing.expect_value(t, err, ujson.Invalid_Utf8{})
        }
        {
            cp1as4 := "\"Foo \xF0\x80\x81\xB0 bar\""
            input := slice.clone(transmute([]u8)cp1as4)
            defer delete(input)

            root, max_depth, parsed_bytes, parsed_pos, err := ujson.parse_prefix_and_mutate_input(input)
            testing.expect_value(t, max_depth, 0)
            testing.expect_value(t, parsed_bytes, 5)
            testing.expect_value(t, parsed_pos.line, 0)
            testing.expect_value(t, parsed_pos.code_point, 5)
            testing.expect_value(t, err, ujson.Invalid_Utf8{})
        }

        // 2-byte code point `č` encoded in 3 and 4 bytes.
        {
            cp2as3 := "\"\xE0\x84\x8D\""
            input := slice.clone(transmute([]u8)cp2as3)
            defer delete(input)

            root, max_depth, parsed_bytes, parsed_pos, err := ujson.parse_prefix_and_mutate_input(input)
            testing.expect_value(t, max_depth, 0)
            testing.expect_value(t, parsed_bytes, 1)
            testing.expect_value(t, parsed_pos.line, 0)
            testing.expect_value(t, parsed_pos.code_point, 1)
            testing.expect_value(t, err, ujson.Invalid_Utf8{})
        }
        {
            cp2as4 := "\"\xF0\x80\x84\x8D\""
            input := slice.clone(transmute([]u8)cp2as4)
            defer delete(input)

            root, max_depth, parsed_bytes, parsed_pos, err := ujson.parse_prefix_and_mutate_input(input)
            testing.expect_value(t, max_depth, 0)
            testing.expect_value(t, parsed_bytes, 1)
            testing.expect_value(t, parsed_pos.line, 0)
            testing.expect_value(t, parsed_pos.code_point, 1)
            testing.expect_value(t, err, ujson.Invalid_Utf8{})
        }

        // 3-byte code point `∞` encoded in 4 bytes.
        {
            cp3as4 := "\"\xF0\x82\x88\x9E\""
            input := slice.clone(transmute([]u8)cp3as4)
            defer delete(input)

            root, max_depth, parsed_bytes, parsed_pos, err := ujson.parse_prefix_and_mutate_input(input)
            testing.expect_value(t, max_depth, 0)
            testing.expect_value(t, parsed_bytes, 1)
            testing.expect_value(t, parsed_pos.line, 0)
            testing.expect_value(t, parsed_pos.code_point, 1)
            testing.expect_value(t, err, ujson.Invalid_Utf8{})
        }

        // 4-byte code point `🙈` encoded in 5 bytes.
        {
            cp4as5 := "\"\xf8\x80\x9F\x99\x88\""
            input := slice.clone(transmute([]u8)cp4as5)
            defer delete(input)

            root, max_depth, parsed_bytes, parsed_pos, err := ujson.parse_prefix_and_mutate_input(input)
            testing.expect_value(t, max_depth, 0)
            testing.expect_value(t, parsed_bytes, 1)
            testing.expect_value(t, parsed_pos.line, 0)
            testing.expect_value(t, parsed_pos.code_point, 1)
            testing.expect_value(t, err, ujson.Invalid_Utf8{})
        }
    }

    // Code points from surrogate range are rejected.
    {
        // Valid treasure chest `🪎` (4 bytes) followed by space and surrogate.
        s := "\"\xf0\x9f\xaa\x8e \xED\xA0\x80\""
        input := slice.clone(transmute([]u8)s)
        defer delete(input)

        root, max_depth, parsed_bytes, parsed_pos, err := ujson.parse_prefix_and_mutate_input(input)
        testing.expect_value(t, max_depth, 0)
        testing.expect_value(t, parsed_bytes, 6)
        testing.expect_value(t, parsed_pos.line, 0)
        testing.expect_value(t, parsed_pos.code_point, 3)
        testing.expect_value(t, err, ujson.Invalid_Utf8{})
    }

    // Incomplete code point is rejected.
    {
        // Incomplete treasure chest `🪎` (only 3 bytes instead of 4) followed by ASCII.
        s := "\"\xf0\x9f\xaaHello\""
        input := slice.clone(transmute([]u8)s)
        defer delete(input)

        root, max_depth, parsed_bytes, parsed_pos, err := ujson.parse_prefix_and_mutate_input(input)
        testing.expect_value(t, max_depth, 0)
        testing.expect_value(t, parsed_bytes, 1)
        testing.expect_value(t, parsed_pos.line, 0)
        testing.expect_value(t, parsed_pos.code_point, 1)
        testing.expect_value(t, err, ujson.Invalid_Utf8{})
    }

    // Code point starting with continuation byte is rejected.
    {
        s := "\"Hello\x80World\""
        input := slice.clone(transmute([]u8)s)
        defer delete(input)

        root, max_depth, parsed_bytes, parsed_pos, err := ujson.parse_prefix_and_mutate_input(input)
        testing.expect_value(t, max_depth, 0)
        testing.expect_value(t, parsed_bytes, 6)
        testing.expect_value(t, parsed_pos.line, 0)
        testing.expect_value(t, parsed_pos.code_point, 6)
        testing.expect_value(t, err, ujson.Invalid_Utf8{})
    }
}

@(test)
test_unexpected_end :: proc(t: ^testing.T) {
    samples := [?]string {
        " \"hello",

        "-",
        "1.",
        "1.2e",
        "1.2e+",
        "1.2e-",

        "[",
        "[1",
        "[1,",

        "{",
        "{ \"foo\"",
        "{ \"foo\": ",
        "{ \"foo\": true",
        "{ \"foo\": true, ",
    }
    for s in samples {
        input := slice.clone(transmute([]u8)s)
        defer delete(input)

        root, max_depth, parsed_bytes, parsed_pos, err := ujson.parse_prefix_and_mutate_input(input)
        testing.expect_value(t, max_depth, strings.contains_any(s, "{[") ? 1 : 0)
        testing.expect_value(t, parsed_bytes, len(s))
        testing.expect_value(t, parsed_pos.line, 0)
        testing.expect_value(t, parsed_pos.code_point, len(s))
        testing.expect_value(t, err, ujson.Unexpected_End_Of_Input{})
    }
}

@(test)
test_invalid_token :: proc(t: ^testing.T) {
    samples := [?]string {
        "  nul",
        " t",
        " fa",
        "\thello",
    }
    for s in samples {
        input := slice.clone(transmute([]u8)s)
        defer delete(input)

        root, max_depth, parsed_bytes, parsed_pos, err := ujson.parse_prefix_and_mutate_input(input)
        testing.expect_value(t, max_depth, 0)
        skipped_spaces := len(s) - len(strings.trim_left_space(s))
        testing.expect_value(t, parsed_bytes, skipped_spaces)
        testing.expect_value(t, parsed_pos.line, 0)
        testing.expect_value(t, parsed_pos.code_point, skipped_spaces)
        testing.expect_value(t, err, ujson.Invalid_Token{})
    }
}

@(test)
test_already_used_keys :: proc(t: ^testing.T) {
    s := `{ "a": 1, "b": 2, "c": [true, { "d": 3, "e": 4 }] }`
    input := slice.clone(transmute([]u8)s)
    defer delete(input)

    root, max_depth, parsed_bytes, parsed_pos, err := ujson.parse_prefix_and_mutate_input(input)
    testing.expect_value(t, err, nil)

    // Test reading.
    reader: ujson.Reader
    ujson.reader_init(&reader, root)
    defer ujson.reader_destroy(&reader)

    cur := ujson.reader_get_root_cursor(&reader)
    dict_cur := ujson.dict(cur)
    testing.expect_value(t, ujson.key_num_as_str(dict_cur, "a"), "1")
    testing.expect_value(t, ujson.key_num_as_str(dict_cur, "b"), "2")

    list_cur := ujson.key_list(dict_cur, "c")
    ok: bool

    cur, ok = ujson.item(&list_cur)
    testing.expect(t, ok)

    cur, ok = ujson.item(&list_cur)
    testing.expect(t, ok)
    {
        dict_cur := ujson.dict(cur)
        ujson.key(dict_cur, "d")
        // Intentionally use `d` again.
        ujson.key(dict_cur, "d")
    }

    _, ok = ujson.item(&list_cur)
    testing.expect(t, !ok)

    // Intentionally use `a` again.
    testing.expect_value(t, ujson.key_num_as_str(dict_cur, "a"), "1")

    testing.expect_value(t, ujson.reader_has_error(&reader), true)
    // `d` is the first key which has been used multiple times.
    testing.expect_value(t, reader.key_already_used_name, "d")
}

@(test)
test_unused_keys :: proc(t: ^testing.T) {
    s := `{ "a": 1, "b": 2, "c": [true, { "d": 3, "e": 4 }] }`
    input := slice.clone(transmute([]u8)s)
    defer delete(input)

    root, max_depth, parsed_bytes, parsed_pos, err := ujson.parse_prefix_and_mutate_input(input)
    testing.expect_value(t, err, nil)

    // Test reading.
    reader: ujson.Reader
    ujson.reader_init(&reader, root)
    defer ujson.reader_destroy(&reader)

    cur := ujson.reader_get_root_cursor(&reader)
    dict_cur := ujson.dict(cur)
    testing.expect_value(t, ujson.key_num_as_str(dict_cur, "a"), "1")
    // Intentionally don't use `b`.

    list_cur := ujson.key_list(dict_cur, "c")
    ok: bool

    cur, ok = ujson.item(&list_cur)
    testing.expect(t, ok)

    cur, ok = ujson.item(&list_cur)
    testing.expect(t, ok)
    {
        dict_cur := ujson.dict(cur)
        ujson.key(dict_cur, "d")
        // Intentionally don't use `e`.
    }

    _, ok = ujson.item(&list_cur)
    testing.expect(t, !ok)

    testing.expect_value(t, ujson.reader_has_error(&reader), false)

    // Find unused keys.
    {
        path := make([dynamic]ujson.Path_Segment)
        defer delete(path)

        unused_b, unused_e: bool
        find_unused_keys: for {
            err := ujson.reader_find_next_unused_key(&reader, &path)
            testing.expect_value(t, err, nil)

            switch len(path) {
            case 0:
                // We found everything.
                break find_unused_keys
            case 1:
                testing.expect_value(t, path[0].value, reader.root)
                // We don't check `idx` because entry position in hash map will differ accross runs.
                testing.expect_value(t, path[0].key, "b")

                testing.expect(t, !unused_b)
                unused_b = true
            case 3:
                testing.expect_value(t, path[0].value, reader.root)
                testing.expect_value(t, path[0].key, "c")
                testing.expect_value(t, path[1].value, ujson.Value(uintptr(list_cur.list) | uintptr(ujson.Kind.List)))
                testing.expect_value(t, path[1].idx, 1)
                testing.expect_value(t, path[1].key, "")
                testing.expect_value(t, path[2].value, cur.value)
                testing.expect_value(t, path[2].key, "e")

                testing.expect(t, !unused_e)
                unused_e = true
            case:
                // Unexpected length.
                testing.fail(t)
                break find_unused_keys
            }
        }
        testing.expect(t, unused_b && unused_e)
    }
}
