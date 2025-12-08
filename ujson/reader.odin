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

// For indexing hash map with a position `pos`.
// `pos` must be lower than the capacity returned by `runtime.map_cap`.
@(private)
entry_by_pos :: proc "contextless" (entries: map[string]Value, pos: int) -> (key: string, value: Value, ok: bool) {
    ks, vs, hs := runtime.map_kvh_data_static(entries)
    hash := hs[pos]
    if !runtime.map_hash_is_valid(hash) {
        return
    }

    key   = runtime.map_cell_index_static(ks, uintptr(pos))^
    value = runtime.map_cell_index_static(vs, uintptr(pos))^
    ok    = true
    return
}

// A segment identifies a list item or a dict key.
// Returned by `reader_find_next_unused_key`.
Path_Segment :: struct {
    // CONSIDER: Rename to `parent`.
    // Parent value must be list or dict.
    value: Value,
    // For list index of the item,
    // for dict position of the entry with `key` in the hash map (will differ accross runs).
    idx: int,
    // Only if `value` is a dict.
    key: string,
}

// Call this function with an empty dynamic array `path`,
// and it will populate it with the path to the first unused key.
// To find the next unused key, call it again with the `path` returned by the previous call.
// When the returned `path` is empty, there are no more unused keys.
reader_find_next_unused_key :: proc(reader: ^Reader, path: ^[dynamic]Path_Segment) -> (err: runtime.Allocator_Error) {
    // Traversal order:
    // - Move down if `path` identifies a list item or dict key whose value is itself a list or dict.
    // - Move up until we can move right to the next list item or the next valid map entry.
    // - Move right to the next list item or the next valid map entry.
    //   ==> If it's a map entry, its key will be a candidate for the next unused key.
    move_down_loop: for {
        down: Value

        // We were called with empty `path`.
        // So let's start with the root.
        if len(path) == 0 {
            down = reader.root
        } else {
            p := &path[len(path) - 1]
            #partial switch kind(p.value) {
            case .List:
                list := (^List)(ptr(p.value))
                down = list.items[p.idx]
            case .Dict:
                dict := (^Dict)(ptr(p.value))
                key, value, ok := entry_by_pos(dict.entries, p.idx)
                // Assert that `p.idx` points to the valid entry in hash map.
                assert(ok)
                assert(key == p.key)
                down = value
            case:
                panic("Kind of Path_Segment must be either List or Dict")
            }
        }

        // Append `down` to `path` if it's List or Dict
        // (in other words we go down only if `down` is list or dict).
        #partial switch kind(down) {
        case .List, .Dict:
            // We set `idx` to `-1` because in the following step we move to the right.
            segment := Path_Segment { value = down, idx = -1 }
            append(path, segment) or_return
        }

        // Move right to the next valid value.
        // If unable to move right, move up until a rightward move becomes possible. Then move right.
        move_up_loop: for {

            // We have searched everything and no unused key was found.
            if len(path) == 0 {
                return
            }

            p := &path[len(path) - 1]
            #partial switch kind(p.value) {
            case .List:
                list := (^List)(ptr(p.value))
                p.idx += 1
                // We have successfully moved right.
                if p.idx < len(list.items) {
                    continue move_down_loop
                }
                // We can't move right - there are no more list items.
                // We will go up.
            case .Dict:
                dict := (^Dict)(ptr(p.value))
                cap  := runtime.map_cap(transmute(runtime.Raw_Map)dict.entries)
                // We need a loop because not every slot in hash map contains a valid value.
                // So it may happen that we have to make multiple moves before finding a valid value.
                move_right_loop: for {
                    p.idx += 1
                    // We can't move right - there are no more hash map entries.
                    // We will go up.
                    if p.idx >= cap {
                        break move_right_loop
                    }
                    key, _, ok := entry_by_pos(dict.entries, p.idx)
                    // This hash map slot doesn't contain any value.
                    // Let's move to another one.
                    if !ok {
                        continue move_right_loop
                    }
                    p.key = key
                    // `p.value` remains same because we're in the same dict.

                    used_key := Used_Key{ dict_ptr = uintptr(dict), key = key }
                    // This key has been already used so let's continue down.
                    if used_key in reader.used {
                        continue move_down_loop
                    }
                    // This key hasn't been used yet. So we have the result.
                    return
                }
            case:
                panic("Kind of Path_Segment must be either List or Dict")
            }

            // We were unable to move right.
            // Let's move up and try again.
            pop(path)
        }
    }
}

reader_destroy :: proc(reader: ^Reader) {
    delete(reader.used)
    reader^ = {}
}
