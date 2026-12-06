//! What the checker needs to know about `json`: which types JSON can hold. Kept apart from
//! json.zig (which runs `json.decode`/`json.encode` and so imports the interpreter) so the checker,
//! and through it `rite lsp`, never imports the interpreter.

const std = @import("std");
const T = @import("../types.zig");

const Allocator = std.mem.Allocator;

/// For the checker: the part of type `t` that JSON can't hold (a closure, an enum with fields,
/// an error, nothing), or null when every part of it can be read and written.
pub fn unsupported(types: *const T.Table, t: T.Id, seen: *std.ArrayList(u32), a: Allocator) ?T.Id {
    switch (types.get(t)) {
        // `never` (`fail(...)`) gives no value, so it fits anywhere
        .invalid, .never, .int, .float, .bool_, .str => return null,
        .list => |e| return unsupported(types, e, seen, a),
        .optional => |o| return unsupported(types, o, seen, a),
        // keys are Int, Str or Bool, the only map keys there are
        .map => |m| return unsupported(types, m.v, seen, a),
        .struct_ => |si| {
            // a library value only the library makes (`regex.Match`) isn't plain data
            if (types.structs.items[si].sealed) return t;
            for (seen.items) |s| if (s == si) return null;
            seen.append(a, si) catch return null;
            for (types.structs.items[si].field_types) |ft| if (unsupported(types, ft, seen, a)) |bad| return bad;
            return null;
        },
        .enum_ => |ei| {
            for (types.enums.items[ei].variants) |v| if (v.field_names.len > 0) return t;
            return null;
        },
        else => return t,
    }
}
