package use_json

import "base:runtime"

Kind :: enum {
    Null,
    True,
    False,
    String,
    Number,
    List,
    Dict,
}

// NOTE: We don't implement `free_value` because it's complex to
//       implement it without additional memory in O(n) time where `n` is the number of values.
//       We would need to add `parent` and `index_in_parent` fields into `List` and `Dict`.

// Pointer where the lowest 3 bits indicate `Kind`.
Value :: distinct uintptr

String :: struct #align(8) {
    string: string,
}

Number :: struct #align(8) {
    number: string,
}

List :: struct #align(8) {
    items:  []Value,
}

// Tady neni mapa, protoze dovolujeme duplcitni klice a dovolujeme, aby bylo zachovano poradi
Dict :: struct #align(8) {
    entries: map[string]Value,
}

Used_Key :: struct {
    dict_ptr: uintptr,
    key:      string,
}

Empty :: struct {}

Reader :: struct {
    root: Value,

    invalid_kind_error_loc:     runtime.Source_Code_Location,
    missing_key_error_loc:      runtime.Source_Code_Location,
    missing_key_name:           string,
    key_already_used_error_loc: runtime.Source_Code_Location,
    key_already_used_name:      string,
    // Allocator error while inserting `Used_Key` into `used`.
    allocator_error_loc:        runtime.Source_Code_Location,

    used: map[Used_Key]Empty,
}

Cursor :: struct {
    reader: ^Reader,
    value:  Value,
}

List_Cursor :: struct {
    reader:   ^Reader,
    list:     ^List,
    next_idx: uint,
}

Dict_Cursor :: struct {
    reader: ^Reader,
    dict:   ^Dict,
}

kind :: proc(val: Value) -> Kind {
    return Kind(uintptr(val) & 7)
}

@(private)
ptr :: proc(val: Value) -> rawptr {
    return rawptr(uintptr(val) & ~uintptr(7))
}

not_null :: proc(cursor: Cursor, loc := #caller_location) -> bool {
    // Ensure that cursor is properly initialized.
    if cursor.reader == nil {
        return false
    }

    return kind(cursor.value) != .Null
}

boolean :: proc(cursor: Cursor, loc := #caller_location) -> bool {
    #partial switch kind(cursor.value) {
    case .True:
        return true
    case .False:
        return false
    case:
        // Record location of the invalid value kind error.
        if cursor.reader != nil && cursor.reader.invalid_kind_error_loc == {} {
            cursor.reader.invalid_kind_error_loc = loc
        }
        return false
    }
}

str :: proc(cursor: Cursor, loc := #caller_location) -> string {
    if kind(cursor.value) != .String {
        // Record location of the invalid value kind error.
        if cursor.reader != nil && cursor.reader.invalid_kind_error_loc == {} {
            cursor.reader.invalid_kind_error_loc = loc
        }
        return ""
    }

    str_val := (^String)(ptr(cursor.value))
    return str_val.string
}

num_as_str :: proc(cursor: Cursor, loc := #caller_location) -> string {
    if kind(cursor.value) != .Number {
        // Record location of the invalid value kind error.
        if cursor.reader != nil && cursor.reader.invalid_kind_error_loc == {} {
            cursor.reader.invalid_kind_error_loc = loc
        }
        return ""
    }

    num_val := (^Number)(ptr(cursor.value))
    return num_val.number
}

list :: proc(cursor: Cursor, loc := #caller_location) -> List_Cursor {
    if kind(cursor.value) != .List {
        // Record location of the invalid value kind error.
        if cursor.reader != nil && cursor.reader.invalid_kind_error_loc == {} {
            cursor.reader.invalid_kind_error_loc = loc
        }
        return {}
    }

    list_val := (^List)(ptr(cursor.value))
    return List_Cursor{ reader = cursor.reader, list = list_val }
}

// Modifies the cursor (other procs like `str`, `list`, `dict`, `key` or `key_opt` don't modify it).
item :: proc(cursor: ^List_Cursor) -> (Cursor, bool) {
    orig_cursor := cursor^
    if orig_cursor.list == nil || orig_cursor.next_idx >= len(orig_cursor.list.items) {
        return {}, false
    }

    cursor.next_idx += 1
    return Cursor{ reader = orig_cursor.reader, value = orig_cursor.list.items[orig_cursor.next_idx] }, true
}

dict :: proc(cursor: Cursor, loc := #caller_location) -> Dict_Cursor {
    if kind(cursor.value) != .Dict {
        // Record location of the invalid value kind error.
        if cursor.reader != nil && cursor.reader.invalid_kind_error_loc == {} {
            cursor.reader.invalid_kind_error_loc = loc
        }
        return {}
    }

    dict_val := (^Dict)(ptr(cursor.value))
    return Dict_Cursor{ reader = cursor.reader, dict = dict_val }
}

// `name` of the key must outlive `reader` associated with `cursor`.
key_opt :: proc(cursor: Dict_Cursor, name: string, loc := #caller_location) -> (Cursor, bool) {
    if cursor.dict == nil {
        return {}, false
    }

    // Check if the key was already used and try to mark it as used.
    used_key := Used_Key{ dict_ptr = uintptr(cursor.dict), key = name }
    key_ptr, value_ptr, just_inserted, alloc_error := map_entry(&cursor.reader.used, used_key)
    if alloc_error != nil {
        if cursor.reader.allocator_error_loc == {} {
            cursor.reader.allocator_error_loc = loc
        }
    } else if !just_inserted {
        if cursor.reader.key_already_used_error_loc == {} {
            cursor.reader.key_already_used_error_loc = loc
            cursor.reader.key_already_used_name = name
        }
    }

    value, found := cursor.dict.entries[name]
    if !found {
        return {}, false
    }

    return Cursor{ reader = cursor.reader, value = value }, true
}

// `name` of the key must outlive `reader` associated with `cursor`.
key :: proc(cursor: Dict_Cursor, name: string, loc := #caller_location) -> Cursor {
    if cursor.dict == nil {
        return {}
    }

    new_cursor, found := key_opt(cursor, name, loc = loc)
    if !found {
        if cursor.reader.missing_key_error_loc == {} {
            cursor.reader.missing_key_error_loc = loc
            cursor.reader.missing_key_name = name
        }
    }
    return new_cursor
}

reader_init :: proc(reader: ^Reader, root: Value, allocator := context.allocator) {
    reader.root = root
    reader.used = make(map[Used_Key]Empty, allocator = allocator)
}

reader_get_root_cursor :: proc(reader: ^Reader) -> Cursor {
    return Cursor{ reader = reader, value = reader.root }
}

reader_has_error :: proc(reader: ^Reader) -> bool {
    res := false
    res = res || reader.invalid_kind_error_loc != {}
    res = res || reader.missing_key_error_loc != {}
    res = res || reader.key_already_used_error_loc != {}
    res = res || reader.allocator_error_loc != {}
    return res
}

reader_destroy :: proc(reader: ^Reader) {
    delete(reader.used)
    reader^ = {}
}
