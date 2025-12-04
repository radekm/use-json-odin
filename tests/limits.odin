package tests

import "core:fmt"
import "core:strings"
import "core:testing"
import "../ujson"

@(test)
test_parser_has_no_depth_limit :: proc(t: ^testing.T) {
    HALF_DEPTH :: 2_000_000
    NUM_OF_BYTES :: 9 * HALF_DEPTH + 5 + 3 * HALF_DEPTH

    b: strings.Builder
    strings.builder_init(&b, 0, NUM_OF_BYTES)
    defer strings.builder_destroy(&b)

    w := strings.to_writer(&b)

    for i in 0 ..< HALF_DEPTH {
        fmt.wprintf(w, "{{ \"k%d\": [", i % 10)
    }

    fmt.wprint(w, "\"mid\"")

    for i in 0 ..< HALF_DEPTH {
        fmt.wprint(w, "] }")
    }

    testing.expect_value(t, len(b.buf), NUM_OF_BYTES)

    root, max_depth, parsed_bytes, parsed_pos, err := ujson.parse_prefix_and_mutate_input(b.buf[:])
    testing.expect_value(t, max_depth, 2 * HALF_DEPTH)
    testing.expect_value(t, parsed_bytes, NUM_OF_BYTES)
    testing.expect_value(t, parsed_pos.line, 0)
    testing.expect_value(t, parsed_pos.code_point, NUM_OF_BYTES)
    testing.expect_value(t, err, nil)

    reader: ujson.Reader
    ujson.reader_init(&reader, root)
    defer ujson.reader_destroy(&reader)

    cur := ujson.reader_get_root_cursor(&reader)
    // Keys must outlive `reader`.
    keys := [10]string { "k0", "k1", "k2", "k3", "k4", "k5", "k6", "k7", "k8", "k9" }
    i := 0  // For picking keys.
    loop: for {
        #partial switch ujson.kind(cur.value) {
        case .String:
            testing.expect_value(t, ujson.str(cur), "mid")
            break loop
        case .List:
            list_cursor := ujson.list(cur)
            has_item: bool
            cur, has_item = ujson.item(&list_cursor)
            testing.expect(t, has_item, "list without item")
            if !has_item { break loop }
        case .Dict:
            dict_cursor := ujson.dict(cur)
            has_key: bool
            cur, has_key = ujson.key_opt(dict_cursor, keys[i % 10])
            testing.expect(t, has_key, "dict without key")
            if !has_key { break loop }
            i += 1
        case:
            testing.expect(t, false, "unexpected kind")
            break loop
        }
    }
}
