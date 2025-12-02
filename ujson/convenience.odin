package use_json

key_str :: proc(cursor: Dict_Cursor, name: string, loc := #caller_location) -> string {
    new_cursor := key(cursor, name, loc)
    return str(new_cursor, loc)
}

key_num_as_str :: proc(cursor: Dict_Cursor, name: string, loc := #caller_location) -> string {
    new_cursor := key(cursor, name, loc)
    return num_as_str(new_cursor, loc)
}

key_list :: proc(cursor: Dict_Cursor, name: string, loc := #caller_location) -> List_Cursor {
    new_cursor := key(cursor, name, loc)
    return list(new_cursor, loc)
}

key_dict :: proc(cursor: Dict_Cursor, name: string, loc := #caller_location) -> Dict_Cursor {
    new_cursor := key(cursor, name, loc)
    return dict(new_cursor, loc)
}
