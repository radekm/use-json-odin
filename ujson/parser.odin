package use_json

import "core:mem"
import "core:slice"

// - We allow optional comma after the last item in lists and dicts.
// - We allow single-line comments starting with `//` which end at the end of line or with the end of data.
// - Duplicate keys in dicts are not allowed.
//   Keys are considered duplicate if after decoding of escape sequences they produce same bytes.
// - Strings must be valid UTF-8.
// - Parser is not recursive and supports unlimited depth
//   (the only limit is memory provided by allocators).
// - Parser supports unlimited precision of numbers
//   (reader can return numbers as strings).

// Initial `Pos` is zero.
// `line` is incremented after `\r\n` or `\r` or `\n`.
// `code_point` is incremented after each code point on the line and zeroed with a new line.
//
// `code_point` is an approximation of column but column should depend on graphemes.
Pos :: struct { line, code_point: int }

Invalid_Utf8              :: struct {}
Invalid_Comment           :: struct {}
Invalid_String            :: struct {}
Invalid_Escape_Sequence   :: struct {}
Invalid_Number            :: struct {}
Invalid_Token             :: struct {}
Unexpected_End_Of_Input   :: struct {}
Duplicate_Key             :: struct { key: string }
Unexpected_Trailing_Input :: struct {}

Parse_Error :: union {
    Invalid_Utf8,
    Invalid_Comment,
    Invalid_String,
    Invalid_Escape_Sequence,
    Invalid_Number,
    Invalid_Token,
    Unexpected_End_Of_Input,
    Duplicate_Key,
    Unexpected_Trailing_Input,
    mem.Allocator_Error,
}

// Style:
// - Currently we use `or_return` only for `Allocator_Error` and `parse_4_hex_digits` function.
//   It seems nicer to have `if err != nil { return }` on a separate line rather
//   than `or_return` at the end of a possibly already long line.

@(private)
Partial_List :: struct {
    items: [dynamic]Value,
}

@(private)
Partial_Dict :: struct {
    last_key: string,
    entries: map[string]Value,
}

@(private)
Partial :: union {
    Partial_List,
    Partial_Dict,
}

// Used to validate and read both single-byte and multi-byte code points inside comments and strings.
// `n` is the number of bytes read.
@(private)
read_code_point :: proc "contextless" (input: []byte, at: int) -> (code_point: u32, n: int, ok: bool) {
    if at >= len(input) { return }
    b := input[at]

    switch {
    case b < 0x80:
        return u32(b), 1, true
    case (b & 0b1110_0000) == 0b1100_0000:
        if at + 1 >= len(input) { return }
        b2 := input[at + 1]
        if (b2 & 0xC0) != 0x80 { return }

        cp := (u32(b & 0x1F) << 6) | u32(b2 & 0x3F)
        if cp < 0x80 { return }  // Overlong.
        return cp, 2, true
    case (b & 0b1111_0000) == 0b1110_0000:
        if at + 2 >= len(input) { return }
        b2 := input[at + 1]
        b3 := input[at + 2]
        if (b2 & 0xC0) != 0x80 || (b3 & 0xC0) != 0x80 { return }

        cp := (u32(b & 0x0F) << 12) | (u32(b2 & 0x3F) << 6) | u32(b3 & 0x3F)
        if cp < 0x800 { return }  // Overlong.
        if cp >= 0xD800 && cp <= 0xDFFF { return }  // Surrogates are not legal Unicode values.
        return cp, 3, true
    case (b & 0b1111_1000) == 0b1111_0000:
        if at + 3 >= len(input) { return }
        b2 := input[at + 1]
        b3 := input[at + 2]
        b4 := input[at + 3]
        if (b2 & 0xC0) != 0x80 || (b3 & 0xC0) != 0x80 || (b4 & 0xC0) != 0x80 { return }

        cp := (u32(b & 0x07) << 18) | (u32(b2 & 0x3F) << 12) | (u32(b3 & 0x3F) << 6) | u32(b4 & 0x3F)
        if cp < 0x10000 { return }  // Overlong.
        if cp > 0x10FFFF { return }  // Too big code point.
        return cp, 4, true
    case:
        return
    }
}

// Assumes that `code_point` is valid (ie. not too big and not surrogate).
// This assumption is fine because we only write code points which we read and validated before.
//
// Another assumption is that there's enough space in a buffer.
// This should also be the case because we use this function to replace one or two unicode escape sequences
// which have 6 or 12 bytes.
@(private)
write_code_point :: proc "contextless" (output: []byte, at: int, code_point: u32) -> (n: int) {
    switch {
    case code_point < 0x80:  // 7 bits.
        output[at] = byte(code_point)
        n = 1
    case code_point < 0x800:  // 11 bits.
        output[at]     = byte(code_point >> 6)   | 0xC0
        output[at + 1] = byte(code_point & 0x3F) | 0x80
        n = 2
    case code_point < 0x10000:  // 16 bits.
        output[at]     = byte(code_point >> 12)         | 0xE0
        output[at + 1] = byte((code_point >> 6) & 0x3F) | 0x80
        output[at + 2] = byte(code_point & 0x3F)        | 0x80
        n = 3
    case:  // 21 bits.
        // 4 bytes (we assume that code point is not too big).
        output[at]     = byte(code_point >> 18)          | 0xF0
        output[at + 1] = byte((code_point >> 12) & 0x3F) | 0x80
        output[at + 2] = byte((code_point >> 6) & 0x3F)  | 0x80
        output[at + 3] = byte(code_point & 0x3F)         | 0x80
        n = 4
    }
    return
}

// When this function returns without error we're at the end of input
// or before a non-comment and a non-whitespace code point.
skip_comments_and_whitespace :: proc "contextless" (
    input: []byte,
    cur_parsed_bytes: int,
    cur_parsed_pos: Pos,
) -> (parsed_bytes: int, parsed_pos: Pos, err: Parse_Error) {

    parsed_bytes = cur_parsed_bytes
    parsed_pos = cur_parsed_pos

    for parsed_bytes < len(input) {
        b := input[parsed_bytes]
        switch b {
        case ' ', '\t':
            parsed_bytes += 1
            parsed_pos.code_point += 1
        case '\n', '\r':
            parsed_bytes += 1
            parsed_pos.line += 1
            parsed_pos.code_point = 0

            // Check if the line ending isn't `\r\n`.
            if b == '\r' && parsed_bytes < len(input) && input[parsed_bytes] == '\n' {
                parsed_bytes += 1
            }
        case '/':
            if parsed_bytes + 1 >= len(input) || input[parsed_bytes + 1] != '/' {
                err = Invalid_Comment{}
                return
            }
            parsed_bytes += 2
            parsed_pos.code_point += 2

            // Skip code points until end of line or end of input.
            for parsed_bytes < len(input) {
                // Multi-byte code points can appear only inside comments.
                // So we use `read_code_point` only inside comments.
                cp, n, ok := read_code_point(input, parsed_bytes)
                if !ok {
                    err = Invalid_Utf8{}
                    return
                }

                // End of line is processed by outer loop.
                if cp == '\n' || cp == '\r' { break }

                if cp < 32 && cp != '\t' {
                    err = Invalid_Comment{}
                    return
                }

                parsed_bytes += n
                parsed_pos.code_point += 1
            }
        case:
            return
        }
    }

    return
}

@(private)
parse_4_hex_digits :: proc "contextless" (input: []byte, at: int) -> (res: u32, err: Parse_Error) {
    if at + 3 >= len(input) {
        err = Invalid_Escape_Sequence{}
        return
    }

    n: u32
    for i in 0..=3 {
        n *= 16
        switch d := input[at + i]; d {
            case '0' ..= '9': n += u32(d - '0')
            case 'a' ..= 'f': n += u32(d - 'a' + 10)
            case 'A' ..= 'F': n += u32(d - 'A' + 10)
            case:
                err = Invalid_Escape_Sequence{}
                return
        }
    }

    res = n
    return
}

// Assumes that opening double quote has already been consumed
// and `input[cur_parsed_bytes]` points to the first code point of the string.
// This function consumes closing double quote.
//
// Escape sequences are replaced by the code points they represent.
// So the `input` is mutated in place.
@(private)
parse_string_and_mutate_input :: proc "contextless" (
    input: []byte,
    cur_parsed_bytes: int,
    cur_parsed_pos: Pos,
) -> (res: string, parsed_bytes: int, parsed_pos: Pos, err: Parse_Error) {

    parsed_bytes = cur_parsed_bytes
    parsed_pos = cur_parsed_pos
    write_at := cur_parsed_bytes

    for parsed_bytes < len(input) {
        // Multi-byte code points can appear inside string, so we use `read_code_point`.
        cp, n, ok := read_code_point(input, parsed_bytes)
        if !ok {
            err = Invalid_Utf8{}
            return
        }

        switch cp {
        case '"':
            parsed_bytes += n
            parsed_pos.code_point += 1
            res = string(input[cur_parsed_bytes:write_at])
            return
        case '\\':
            assert_contextless(n == 1)

            if parsed_bytes + 1 >= len(input) {
                err = Invalid_Escape_Sequence{}
                return
            }

            switch b := input[parsed_bytes + 1]; b {
            case '"', '\\', '/', 'b', 'f', 'n', 'r', 't':
                parsed_bytes += 2
                parsed_pos.code_point += 2
                switch b {
                    case 'b': b = '\b'
                    case 'f': b = '\f'
                    case 'n': b = '\n'
                    case 'r': b = '\r'
                    case 't': b = '\t'
                }
                input[write_at] = b
                write_at += 1
            case 'u':
                hex_code := parse_4_hex_digits(input, parsed_bytes + 2) or_return

                // Surrogate range.
                if hex_code >= 0xD800 && hex_code <= 0xDFFF {
                    if hex_code > 0xDBFF {
                        // Low surrogate before preceding high surrogate.
                        err = Invalid_Escape_Sequence{}
                        return
                    }
                    parsed_bytes += 6
                    parsed_pos.code_point += 6

                    // We have high surrogate and we must read low surrogate.
                    if parsed_bytes + 5 >= len(input) {
                        err = Invalid_Escape_Sequence{}
                        return
                    }
                    if input[parsed_bytes] != '\\' || input[parsed_bytes + 1] != 'u' {
                        err = Invalid_Escape_Sequence{}
                        return
                    }
                    hex_code_low_sur := parse_4_hex_digits(input, parsed_bytes + 2) or_return

                    // `hex_code_low_sur` must contain low surrogate.
                    if hex_code_low_sur < 0xDC00 || hex_code_low_sur > 0xDFFF {
                        err = Invalid_Escape_Sequence{}
                        return
                    }
                    parsed_bytes += 6
                    parsed_pos.code_point += 6

                    cp = (((hex_code & 0x3FF) << 10) | (hex_code_low_sur & 0x3FF)) + 0x10000
                } else {
                    // No surrogate pair.

                    parsed_bytes += 6
                    parsed_pos.code_point += 6

                    cp = hex_code
                }

                // Write code point in UTF-8 encoding.
                n = write_code_point(input, write_at, cp)
                write_at += n
            case:
                err = Invalid_Escape_Sequence{}
                return
            }
        case:
            if cp < 32 {
                err = Invalid_String{}
                return
            }
            copy(input[write_at:write_at+n], input[parsed_bytes:parsed_bytes+n])
            parsed_bytes += n
            parsed_pos.code_point += 1
            write_at += n
        }
    }

    err = Unexpected_End_Of_Input{}
    return
}

@(private)
skip_digits :: proc "contextless" (input: []byte, at: int) -> (n: int) {
    for at + n < len(input) {
        switch input[at + n] {
        case '0' ..= '9':
            n += 1
        case:
            return
        }
    }
    return
}

// Assumes that initial digit or minus sign wasn't consumed
// and `input[cur_parsed_bytes]` points to this digit or minus sign.
//
// Parsing is greedy, it tries to consume as much bytes as possible.
@(private)
parse_number :: proc "contextless" (
    input: []byte,
    cur_parsed_bytes: int,
    cur_parsed_pos: Pos,
) -> (res: string, parsed_bytes: int, parsed_pos: Pos, err: Parse_Error) {

    parsed_bytes = cur_parsed_bytes
    parsed_pos = cur_parsed_pos

    // Skip optional `-` at the beginning.
    if input[parsed_bytes] == '-' {
        parsed_bytes += 1
        parsed_pos.code_point += 1
    }

    // Skip digits after sign.
    if parsed_bytes >= len(input) {
        err = Unexpected_End_Of_Input{}
        return
    }
    {
        n := skip_digits(input, parsed_bytes)
        switch {
            // No digits.
            case n == 0:
                err = Invalid_Number{}
                return
            // Zero must not be followed by other digits.
            case n > 1 && input[parsed_bytes] == '0':
                // Move after initial zero.
                parsed_bytes += 1
                parsed_pos.code_point += 1

                err = Invalid_Number{}
                return
        }

        parsed_bytes += n
        parsed_pos.code_point += n
    }

    // Skip optional fraction.
    if parsed_bytes < len(input) && input[parsed_bytes] == '.' {
        parsed_bytes += 1
        parsed_pos.code_point += 1

        n := skip_digits(input, parsed_bytes)
        parsed_bytes += n
        parsed_pos.code_point += n

        // Fraction must contain at least one digit.
        if n == 0 {
            if parsed_bytes >= len(input) {
                err = Unexpected_End_Of_Input{}
            } else {
                err = Invalid_Number{}
            }
            return
        }
    }

    // Skip optional exponent.
    if parsed_bytes < len(input) {
        b := input[parsed_bytes]
        if b == 'e' || b == 'E' {
            parsed_bytes += 1
            parsed_pos.code_point += 1

            if parsed_bytes >= len(input) {
                err = Unexpected_End_Of_Input{}
                return
            }

            // Skip optional sign.
            b = input[parsed_bytes]
            if b == '+' || b == '-' {
                parsed_bytes += 1
                parsed_pos.code_point += 1
            }

            n := skip_digits(input, parsed_bytes)
            parsed_bytes += n
            parsed_pos.code_point += n

            // Exponent must contain at least one digit.
            if n == 0 {
                if parsed_bytes >= len(input) {
                    err = Unexpected_End_Of_Input{}
                } else {
                    err = Invalid_Number{}
                }
                return
            }
        }
    }

    res = string(input[cur_parsed_bytes:parsed_bytes])
    return
}

// Parses JSON from `input` buffer. `input` buffer may be mutated (even if this function fails).
// Parsed `String` and `Number` values will point directly into `input` buffer.
//
// Parsed values are allocated with `value_arena` allocator.
// These values are not freed even if `parse_prefix_and_mutate_input` fails.
//
// On the other hand, temporary structures used for parsing are allocated with `work_allocator`
// and these are always freed. Since these temporary structures may grow and shrink,
// allocators which don't support reallocation are not a good fit for them.
parse_prefix_and_mutate_input :: proc(
    input: []byte,
    cur_parsed_bytes: int = 0,
    cur_parsed_pos := Pos{},
    value_arena := context.temp_allocator,
    work_allocator := context.allocator,
) -> (root: Value, max_depth: int, parsed_bytes: int, parsed_pos: Pos, err: Parse_Error) {

    parsed_bytes = cur_parsed_bytes
    parsed_pos = cur_parsed_pos

    partial := make([dynamic]Partial, allocator = work_allocator)
    defer {
        // We intentionally don't free values allocated with `value_arena`.
        // It would be too difficult because they can be arbitrary deep and we don't want to use any extra memory.
        for p in partial {
            switch p in p {
                case Partial_List: delete(p.items)
                case Partial_Dict: delete(p.entries)
            }
        }
        delete(partial)
    }

    State :: enum {
        After_List_Opening, After_List_Item, After_List_Comma,
        After_Dict_Opening, After_Dict_Key, After_Dict_Colon, After_Dict_Value, After_Dict_Comma,
    }
    state: State  // Only useful when `partial` is non-empty.

    // Each iteration processes one token optionally preceded by comments and whitespace.
    // The loop ends with an error or when the value is parsed.
    for {
        parsed_bytes, parsed_pos, err = skip_comments_and_whitespace(input, parsed_bytes, parsed_pos)
        if err != nil { return }

        if parsed_bytes >= len(input) {
            err = Unexpected_End_Of_Input{}
            return
        }
        // Multi-byte code points can appear only in comments and strings.
        // So at this point we don't have to use `read_code_point`.
        b := input[parsed_bytes]

        value: Maybe(Value)

        // Process tokens which may appear only inside list or dict.
        if len(partial) != 0 {
            switch b {
            case ']':
                #partial switch state {
                // End of list may appear in any list state.
                case .After_List_Opening, .After_List_Item, .After_List_Comma:
                    parsed_bytes += 1
                    parsed_pos.code_point += 1

                    p := pop(&partial).(Partial_List)
                    defer delete(p.items)

                    // Create list value. Copy items from `work_allocator` to `value_arena`.
                    list_value := new(List, allocator = value_arena) or_return
                    list_value.items = slice.clone(p.items[:], allocator = value_arena) or_return
                    value = Value(uintptr(list_value) | uintptr(Kind.List))
                    // New `state` is set when processing new `value`.
                case:
                    err = Invalid_Token{}
                    return
                }
            case '}':
                #partial switch state {
                case .After_Dict_Opening, .After_Dict_Value, .After_Dict_Comma:
                    parsed_bytes += 1
                    parsed_pos.code_point += 1

                    p := pop(&partial).(Partial_Dict)
                    defer delete(p.entries)

                    // Create dict value. Copy entries from `work_allocator` to `value_arena`.
                    dict_value := new(Dict, allocator = value_arena) or_return
                    dict_value.entries = make(map[string]Value, len(p.entries), allocator = value_arena) or_return
                    for k, v in p.entries {
                        // Hopefully this cannot fail with `Allocator_Error`
                        // since we have preallocated map with correct capacity.
                        dict_value.entries[k] = v
                    }
                    assert(len(dict_value.entries) == len(p.entries))  // Ensure that all entries were copied.
                    value = Value(uintptr(dict_value) | uintptr(Kind.Dict))
                    // New `state` is set when processing new `value`.
                case:
                    err = Invalid_Token{}
                    return
                }
            case ':':
                #partial switch state {
                case .After_Dict_Key:
                    parsed_bytes += 1
                    parsed_pos.code_point += 1
                    state = .After_Dict_Colon
                    continue
                case:
                    err = Invalid_Token{}
                    return
                }
            case ',':
                #partial switch state {
                case .After_List_Item:
                    parsed_bytes += 1
                    parsed_pos.code_point += 1
                    state = .After_List_Comma
                    continue
                case .After_Dict_Value:
                    parsed_bytes += 1
                    parsed_pos.code_point += 1
                    state = .After_Dict_Comma
                    continue
                case:
                    err = Invalid_Token{}
                    return
                }
            case:
                #partial switch state {
                case .After_List_Opening, .After_List_Comma, .After_Dict_Colon:
                    // We expect start of new value.
                    // Let the execution continue below.
                case .After_Dict_Opening, .After_Dict_Comma:
                    // We expect key (because we already know that there isn't `}`).
                    if b != '"' {
                        err = Invalid_Token{}
                        return
                    }

                    parsed_bytes += 1
                    parsed_pos.code_point += 1

                    key: string
                    key, parsed_bytes, parsed_pos, err = parse_string_and_mutate_input(input, parsed_bytes, parsed_pos)
                    if err != nil { return }

                    p := &partial[len(partial) - 1].(Partial_Dict)
                    p.last_key = key
                    state = .After_Dict_Key
                    continue
                case:
                    // We read byte which was not expected in current state.
                    err = Invalid_Token{}
                    return
                }
            }
        }

        // No `value` at this point means that `b` wasn't processed yet
        // and start of a new value is expected.
        if value == nil {
            switch b {
            case 'n':
                ok := parsed_bytes + 3 < len(input)
                ok = ok && input[parsed_bytes + 1] == 'u'
                ok = ok && input[parsed_bytes + 2] == 'l'
                ok = ok && input[parsed_bytes + 3] == 'l'
                if !ok {
                    err = Invalid_Token{}
                    return
                }
                parsed_bytes += 4
                parsed_pos.code_point += 4
                value = Value(Kind.Null)
            case 't':
                ok := parsed_bytes + 3 < len(input)
                ok = ok && input[parsed_bytes + 1] == 'r'
                ok = ok && input[parsed_bytes + 2] == 'u'
                ok = ok && input[parsed_bytes + 3] == 'e'
                if !ok {
                    err = Invalid_Token{}
                    return
                }
                parsed_bytes += 4
                parsed_pos.code_point += 4
                value = Value(Kind.True)
            case 'f':
                ok := parsed_bytes + 4 < len(input)
                ok = ok && input[parsed_bytes + 1] == 'a'
                ok = ok && input[parsed_bytes + 2] == 'l'
                ok = ok && input[parsed_bytes + 3] == 's'
                ok = ok && input[parsed_bytes + 4] == 'e'
                if !ok {
                    err = Invalid_Token{}
                    return
                }
                parsed_bytes += 5
                parsed_pos.code_point += 5
                value = Value(Kind.False)
            case '"':
                parsed_bytes += 1
                parsed_pos.code_point += 1

                str: string
                str, parsed_bytes, parsed_pos, err = parse_string_and_mutate_input(input, parsed_bytes, parsed_pos)
                if err != nil { return }

                str_value := new(String, allocator = value_arena) or_return
                str_value.string = str
                value = Value(uintptr(str_value) | uintptr(Kind.String))
            // Numbers can't start with `+`.
            case '-', '0' ..= '9':
                num: string
                num, parsed_bytes, parsed_pos, err = parse_number(input, parsed_bytes, parsed_pos)
                if err != nil { return }

                num_value := new(Number, allocator = value_arena) or_return
                num_value.number = num
                value = Value(uintptr(num_value) | uintptr(Kind.Number))
            case '[':
                parsed_bytes += 1
                parsed_pos.code_point += 1

                p := Partial_List{ items = make([dynamic]Value, allocator = work_allocator) }
                _ = append(&partial, p) or_return
                max_depth = max(max_depth, len(partial))  // Update `max_depth`.

                state = .After_List_Opening
            case '{':
                parsed_bytes += 1
                parsed_pos.code_point += 1

                p := Partial_Dict{ entries = make(map[string]Value, allocator = work_allocator) }
                _ = append(&partial, p) or_return
                max_depth = max(max_depth, len(partial))  // Update `max_depth`.

                state = .After_Dict_Opening
            case:
                err = Invalid_Token{}
                return
            }
        }

        // We have read value.
        // If we don't exit the function we must set new `state`.
        v, value_ready := value.(Value)
        if value_ready {
            // Top-level value has been read. We're done.
            if len(partial) == 0 {
                root = v
                return
            }

            // Othwerwise we're inside list or dict and we read one item.
            switch &p in partial[len(partial) - 1] {
            case Partial_List:
                state = .After_List_Item
                _ = append(&p.items, v) or_return
            case Partial_Dict:
                state = .After_Dict_Value
                _, value_ptr, just_inserted := map_entry(&p.entries, p.last_key) or_return
                if !just_inserted {
                    err = Duplicate_Key{ key = p.last_key }
                    return
                }
                value_ptr^ = v
            }
        }
    }
}

// Parses whole `input` ensuring that nothing remains.
parse_and_mutate_input :: proc(
    input: []byte,
    value_arena := context.temp_allocator,
    work_allocator := context.allocator,
) -> (root: Value, max_depth: int, parsed_bytes: int, parsed_pos: Pos, err: Parse_Error) {

    root, max_depth, parsed_bytes, parsed_pos, err = parse_prefix_and_mutate_input(
        input,
        value_arena    = value_arena,
        work_allocator = work_allocator,
    )
    if err != nil { return }

    parsed_bytes, parsed_pos, err = skip_comments_and_whitespace(input, parsed_bytes, parsed_pos)
    if err != nil { return }

    if parsed_bytes != len(input) {
        err = Unexpected_Trailing_Input{}
    }
    return
}
