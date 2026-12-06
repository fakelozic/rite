//! The built-in modules (`use fs`, `use json`, ...) as data: their functions with
//! signatures, and their types (`fs.Info`, `fs.Kind`, and the global `ErrorKind`). The checker
//! types a call from this table; `stdlib_run.zig` runs it. A new module (L2 `proc`, `time`; L3
//! `json`) adds a `Module` value, its rows in `fns` and its cases in `stdlib_run.call`.

const std = @import("std");
const T = @import("types.zig");

pub const Module = enum { fs, env, hash, proc, time, json, regex };

/// Module names that come in a later version: `use proc` says so instead of "no such module".
pub const later = [_][]const u8{"csv"};

/// What an error is about: `e.kind` in an `err(e)` arm. `fail(msg)` gives `other`,
/// `fail(msg, kind)` the kind given.
/// What an error is about (`e.kind`). Open: new kinds are added at the end as the library grows,
/// so a `match` on it needs a `_` arm (E184).
pub const ErrorKind = enum { not_found, permission, exists, not_empty, not_dir, is_dir, loop, busy, no_space, invalid, failed, timeout, io, other, limit };

/// `fs.Kind`: what `fs.info` found at a path. Symlinks are never followed, so a link is `link`.
pub const FsKind = enum { file, dir, link, other };

/// The fields of `fs.Info`, in order.
pub const InfoField = enum { path, name, kind, size, mtime, mode, inode, links, target };

/// A parameter or result type, before the checker turns it into a type id.
/// `any`: a value of any type JSON can hold (`json.encode`); `decoded`: the type the call's
/// context asks for (`let c: Config = json.decode(s)?`). The checker handles both itself.
pub const Ty = enum { str, int, bool_, unit, list_str, opt_str, fs_info, list_fs_info, proc_cmd, proc_result, regex_pattern, regex_match, opt_regex_match, list_regex_match, opt_regex_span, any, decoded };

/// The fields of `proc.Cmd` (a command to run, built by `proc.cmd(argv)` and its methods), in order.
pub const CmdField = enum { argv, dir, timeout_ms, input, env };
/// The fields of `proc.Result` (what `exec` gives), in order.
pub const ResultField = enum { code, signal, out, err };
/// The fields of `regex.Pattern` (made by `regex.compile`), in order.
pub const PatternField = enum { source };
/// The fields of `regex.Match` a program sees, in order. A match value has two more, hidden
/// (`lib/regex.zig`): the groups' offsets and the pattern.
pub const MatchField = enum { start, end, text };
/// The fields of `regex.Span`, in order.
pub const SpanField = enum { start, end };

pub const Id = enum(u16) {
    fs_read,
    fs_lines,
    fs_read_lossy,
    fs_lines_lossy,
    fs_write,
    fs_append,
    fs_exists,
    fs_info,
    fs_list,
    fs_walk,
    fs_mkdir,
    fs_remove,
    fs_remove_tree,
    fs_rename,
    fs_copy,
    fs_chmod,
    fs_join,
    fs_base,
    fs_dir,
    fs_ext,
    fs_cwd,
    env_args,
    env_get,
    env_home,
    hash_sha256,
    hash_sha256_file,
    proc_cmd,
    proc_run,
    proc_run_line,
    proc_exec,
    cmd_dir,
    cmd_timeout_ms,
    cmd_input,
    cmd_env,
    cmd_run,
    cmd_run_line,
    cmd_exec,
    time_now,
    time_now_ms,
    time_iso,
    time_local,
    time_sleep,
    time_parse_iso,
    json_decode,
    json_encode,
    json_pretty,
    regex_compile,
    regex_escape,
    re_is_match,
    re_find,
    re_find_all,
    re_replace,
    re_replace_expand,
    re_split,
    match_group,
    match_named,
    match_span,
};

pub const Param = struct {
    name: []const u8,
    ty: Ty,
    /// a path the call hands to the system (so it can't contain a NUL byte)
    path: bool = false,
};

pub const Fn = struct {
    id: Id,
    module: Module,
    name: []const u8,
    params: []const Param,
    ret: Ty,
    /// `-> T!`: the call must be handled (`?`, `??`, `match`)
    fallible: bool = false,
    /// a method of this library type (`cmd.dir(p)`): the receiver comes first at run time and
    /// isn't in `params`
    recv: ?Ty = null,
};

fn p(name: []const u8, ty: Ty) Param {
    return .{ .name = name, .ty = ty, .path = ty == .str and isPathName(name) };
}

fn isPathName(name: []const u8) bool {
    for ([_][]const u8{ "path", "dir", "from", "to" }) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// Every function, indexed by `Id`.
pub const fns = [_]Fn{
    .{ .id = .fs_read, .module = .fs, .name = "read", .params = &.{p("path", .str)}, .ret = .str, .fallible = true },
    .{ .id = .fs_lines, .module = .fs, .name = "lines", .params = &.{p("path", .str)}, .ret = .list_str, .fallible = true },
    .{ .id = .fs_read_lossy, .module = .fs, .name = "read_lossy", .params = &.{p("path", .str)}, .ret = .str, .fallible = true },
    .{ .id = .fs_lines_lossy, .module = .fs, .name = "lines_lossy", .params = &.{p("path", .str)}, .ret = .list_str, .fallible = true },
    .{ .id = .fs_write, .module = .fs, .name = "write", .params = &.{ p("path", .str), p("text", .str) }, .ret = .unit, .fallible = true },
    .{ .id = .fs_append, .module = .fs, .name = "append", .params = &.{ p("path", .str), p("text", .str) }, .ret = .unit, .fallible = true },
    .{ .id = .fs_exists, .module = .fs, .name = "exists", .params = &.{p("path", .str)}, .ret = .bool_, .fallible = true },
    .{ .id = .fs_info, .module = .fs, .name = "info", .params = &.{p("path", .str)}, .ret = .fs_info, .fallible = true },
    .{ .id = .fs_list, .module = .fs, .name = "list", .params = &.{p("dir", .str)}, .ret = .list_fs_info, .fallible = true },
    .{ .id = .fs_walk, .module = .fs, .name = "walk", .params = &.{p("dir", .str)}, .ret = .list_fs_info, .fallible = true },
    .{ .id = .fs_mkdir, .module = .fs, .name = "mkdir", .params = &.{p("path", .str)}, .ret = .unit, .fallible = true },
    .{ .id = .fs_remove, .module = .fs, .name = "remove", .params = &.{p("path", .str)}, .ret = .unit, .fallible = true },
    .{ .id = .fs_remove_tree, .module = .fs, .name = "remove_tree", .params = &.{p("path", .str)}, .ret = .unit, .fallible = true },
    .{ .id = .fs_rename, .module = .fs, .name = "rename", .params = &.{ p("from", .str), p("to", .str) }, .ret = .unit, .fallible = true },
    .{ .id = .fs_copy, .module = .fs, .name = "copy", .params = &.{ p("from", .str), p("to", .str) }, .ret = .unit, .fallible = true },
    .{ .id = .fs_chmod, .module = .fs, .name = "chmod", .params = &.{ p("path", .str), p("mode", .int) }, .ret = .unit, .fallible = true },
    .{ .id = .fs_join, .module = .fs, .name = "join", .params = &.{ p("a", .str), p("b", .str) }, .ret = .str },
    .{ .id = .fs_base, .module = .fs, .name = "base", .params = &.{p("path", .str)}, .ret = .str },
    .{ .id = .fs_dir, .module = .fs, .name = "dir", .params = &.{p("path", .str)}, .ret = .str },
    .{ .id = .fs_ext, .module = .fs, .name = "ext", .params = &.{p("path", .str)}, .ret = .str },
    .{ .id = .fs_cwd, .module = .fs, .name = "cwd", .params = &.{}, .ret = .str },
    .{ .id = .env_args, .module = .env, .name = "args", .params = &.{}, .ret = .list_str },
    .{ .id = .env_get, .module = .env, .name = "get", .params = &.{p("name", .str)}, .ret = .opt_str },
    .{ .id = .env_home, .module = .env, .name = "home", .params = &.{}, .ret = .str },
    .{ .id = .hash_sha256, .module = .hash, .name = "sha256", .params = &.{p("text", .str)}, .ret = .str },
    .{ .id = .hash_sha256_file, .module = .hash, .name = "sha256_file", .params = &.{p("path", .str)}, .ret = .str, .fallible = true },
    .{ .id = .proc_cmd, .module = .proc, .name = "cmd", .params = &.{p("argv", .list_str)}, .ret = .proc_cmd },
    .{ .id = .proc_run, .module = .proc, .name = "run", .params = &.{p("argv", .list_str)}, .ret = .str, .fallible = true },
    .{ .id = .proc_run_line, .module = .proc, .name = "run_line", .params = &.{p("argv", .list_str)}, .ret = .str, .fallible = true },
    .{ .id = .proc_exec, .module = .proc, .name = "exec", .params = &.{p("argv", .list_str)}, .ret = .proc_result, .fallible = true },
    .{ .id = .cmd_dir, .module = .proc, .name = "dir", .params = &.{p("path", .str)}, .ret = .proc_cmd, .recv = .proc_cmd },
    .{ .id = .cmd_timeout_ms, .module = .proc, .name = "timeout_ms", .params = &.{p("ms", .int)}, .ret = .proc_cmd, .recv = .proc_cmd },
    .{ .id = .cmd_input, .module = .proc, .name = "input", .params = &.{p("text", .str)}, .ret = .proc_cmd, .recv = .proc_cmd },
    .{ .id = .cmd_env, .module = .proc, .name = "env", .params = &.{ p("name", .str), p("value", .str) }, .ret = .proc_cmd, .recv = .proc_cmd },
    .{ .id = .cmd_run, .module = .proc, .name = "run", .params = &.{}, .ret = .str, .fallible = true, .recv = .proc_cmd },
    .{ .id = .cmd_run_line, .module = .proc, .name = "run_line", .params = &.{}, .ret = .str, .fallible = true, .recv = .proc_cmd },
    .{ .id = .cmd_exec, .module = .proc, .name = "exec", .params = &.{}, .ret = .proc_result, .fallible = true, .recv = .proc_cmd },
    .{ .id = .time_now, .module = .time, .name = "now", .params = &.{}, .ret = .int },
    .{ .id = .time_now_ms, .module = .time, .name = "now_ms", .params = &.{}, .ret = .int },
    .{ .id = .time_iso, .module = .time, .name = "iso", .params = &.{p("t", .int)}, .ret = .str },
    .{ .id = .time_local, .module = .time, .name = "local", .params = &.{p("t", .int)}, .ret = .str },
    .{ .id = .time_sleep, .module = .time, .name = "sleep", .params = &.{p("ms", .int)}, .ret = .unit },
    .{ .id = .time_parse_iso, .module = .time, .name = "parse_iso", .params = &.{p("text", .str)}, .ret = .int, .fallible = true },
    .{ .id = .json_decode, .module = .json, .name = "decode", .params = &.{p("text", .str)}, .ret = .decoded, .fallible = true },
    .{ .id = .json_encode, .module = .json, .name = "encode", .params = &.{p("value", .any)}, .ret = .str, .fallible = true },
    .{ .id = .json_pretty, .module = .json, .name = "pretty", .params = &.{p("value", .any)}, .ret = .str, .fallible = true },
    .{ .id = .regex_compile, .module = .regex, .name = "compile", .params = &.{p("pattern", .str)}, .ret = .regex_pattern, .fallible = true },
    .{ .id = .regex_escape, .module = .regex, .name = "escape", .params = &.{p("text", .str)}, .ret = .str },
    .{ .id = .re_is_match, .module = .regex, .name = "is_match", .params = &.{p("text", .str)}, .ret = .bool_, .fallible = true, .recv = .regex_pattern },
    .{ .id = .re_find, .module = .regex, .name = "find", .params = &.{p("text", .str)}, .ret = .opt_regex_match, .fallible = true, .recv = .regex_pattern },
    .{ .id = .re_find_all, .module = .regex, .name = "find_all", .params = &.{p("text", .str)}, .ret = .list_regex_match, .fallible = true, .recv = .regex_pattern },
    .{ .id = .re_replace, .module = .regex, .name = "replace", .params = &.{ p("text", .str), p("with", .str) }, .ret = .str, .fallible = true, .recv = .regex_pattern },
    .{ .id = .re_replace_expand, .module = .regex, .name = "replace_expand", .params = &.{ p("text", .str), p("template", .str) }, .ret = .str, .fallible = true, .recv = .regex_pattern },
    .{ .id = .re_split, .module = .regex, .name = "split", .params = &.{p("text", .str)}, .ret = .list_str, .fallible = true, .recv = .regex_pattern },
    .{ .id = .match_group, .module = .regex, .name = "group", .params = &.{p("index", .int)}, .ret = .opt_str, .recv = .regex_match },
    .{ .id = .match_named, .module = .regex, .name = "named", .params = &.{p("name", .str)}, .ret = .opt_str, .recv = .regex_match },
    .{ .id = .match_span, .module = .regex, .name = "span", .params = &.{p("index", .int)}, .ret = .opt_regex_span, .recv = .regex_match },
};

comptime {
    for (fns, 0..) |f, i| std.debug.assert(@backingInt(f.id) == i);
}

/// A type a module declares (`fs.Info`): its name inside the module.
pub const ModType = struct { module: Module, name: []const u8, which: enum { fs_info, fs_kind, proc_cmd, proc_result, regex_pattern, regex_match, regex_span } };

pub const types = [_]ModType{
    .{ .module = .fs, .name = "Info", .which = .fs_info },
    .{ .module = .fs, .name = "Kind", .which = .fs_kind },
    .{ .module = .proc, .name = "Cmd", .which = .proc_cmd },
    .{ .module = .proc, .name = "Result", .which = .proc_result },
    .{ .module = .regex, .name = "Pattern", .which = .regex_pattern },
    .{ .module = .regex, .name = "Match", .which = .regex_match },
    .{ .module = .regex, .name = "Span", .which = .regex_span },
};

/// The built-in types, registered once in a program's type table (`register`).
pub const TypeIds = struct {
    fs_info: T.Id = T.invalid,
    fs_kind: T.Id = T.invalid,
    error_kind: T.Id = T.invalid,
    proc_cmd: T.Id = T.invalid,
    proc_result: T.Id = T.invalid,
    regex_pattern: T.Id = T.invalid,
    regex_match: T.Id = T.invalid,
    regex_span: T.Id = T.invalid,
    /// indexes into `Table.structs` / `Table.enums`, for building values
    fs_info_struct: u32 = 0,
    fs_kind_enum: u32 = 0,
    error_kind_enum: u32 = 0,
    proc_cmd_struct: u32 = 0,
    proc_result_struct: u32 = 0,
    regex_pattern_struct: u32 = 0,
    regex_match_struct: u32 = 0,
    regex_span_struct: u32 = 0,

    pub fn of(ids: TypeIds, mt: ModType) T.Id {
        return switch (mt.which) {
            .fs_info => ids.fs_info,
            .fs_kind => ids.fs_kind,
            .proc_cmd => ids.proc_cmd,
            .proc_result => ids.proc_result,
            .regex_pattern => ids.regex_pattern,
            .regex_match => ids.regex_match,
            .regex_span => ids.regex_span,
        };
    }
};

pub fn moduleByName(name: []const u8) ?Module {
    return std.meta.stringToEnum(Module, name);
}

pub fn isLater(name: []const u8) bool {
    for (later) |l| if (std.mem.eql(u8, l, name)) return true;
    return false;
}

pub fn find(m: Module, name: []const u8) ?*const Fn {
    for (&fns) |*f| if (f.module == m and f.recv == null and std.mem.eql(u8, f.name, name)) return f;
    return null;
}

/// The method `name` of library type `recv` (`proc.Cmd`'s `dir`), if there is one.
pub fn findMethod(recv: Ty, name: []const u8) ?*const Fn {
    for (&fns) |*f| if (f.recv == recv and std.mem.eql(u8, f.name, name)) return f;
    return null;
}

/// The methods of library type `recv`, for "did you mean" fixes.
pub fn methodNames(arena: std.mem.Allocator, recv: Ty) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (fns) |f| if (f.recv == recv) out.append(arena, f.name) catch {};
    return out.items;
}

/// The library type behind type id `t`, if it has methods.
pub fn recvOf(ids: TypeIds, t: T.Id) ?Ty {
    if (t == T.invalid) return null;
    if (t == ids.proc_cmd) return .proc_cmd;
    if (t == ids.regex_pattern) return .regex_pattern;
    if (t == ids.regex_match) return .regex_match;
    return null;
}

/// The library type with methods named `full` (`"regex.Pattern"`), for the editor, which has the
/// type table but not the `TypeIds`.
pub fn recvNamed(full: []const u8) ?Ty {
    for (types) |t| {
        if (full.len != @tagName(t.module).len + 1 + t.name.len) continue;
        if (!std.mem.startsWith(u8, full, @tagName(t.module)) or !std.mem.endsWith(u8, full, t.name)) continue;
        return switch (t.which) {
            .proc_cmd => .proc_cmd,
            .regex_pattern => .regex_pattern,
            .regex_match => .regex_match,
            else => null,
        };
    }
    return null;
}

pub fn findType(m: Module, name: []const u8) ?ModType {
    for (types) |t| if (t.module == m and std.mem.eql(u8, t.name, name)) return t;
    return null;
}

/// The names in module `m`: functions, then types (for "did you mean" fixes).
pub fn names(arena: std.mem.Allocator, m: Module, types_only: bool) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (!types_only) for (fns) |f| if (f.module == m and f.recv == null) out.append(arena, f.name) catch {};
    for (types) |t| if (t.module == m) out.append(arena, t.name) catch {};
    return out.items;
}

fn variantsOf(arena: std.mem.Allocator, comptime E: type) ![]T.VariantInfo {
    const field_names = @typeInfo(E).@"enum".field_names;
    const vs = try arena.alloc(T.VariantInfo, field_names.len);
    inline for (field_names, 0..) |n, i| vs[i] = .{ .name = n, .field_names = &.{}, .field_types = &.{} };
    return vs;
}

/// Add the built-in types to a program's type table. Their `file` is `T.builtin_file`, and their
/// names carry the module (`fs.Info`), so they read the same in messages and in printed values.
pub fn register(t: *T.Table, arena: std.mem.Allocator) !TypeIds {
    var ids: TypeIds = .{};
    ids.fs_kind_enum = @intCast(t.enums.items.len);
    try t.enums.append(arena, .{ .name = "fs.Kind", .variants = try variantsOf(arena, FsKind), .file = T.builtin_file });
    ids.fs_kind = try t.enumType(ids.fs_kind_enum);
    ids.error_kind_enum = @intCast(t.enums.items.len);
    try t.enums.append(arena, .{ .name = "ErrorKind", .variants = try variantsOf(arena, ErrorKind), .file = T.builtin_file });
    ids.error_kind = try t.enumType(ids.error_kind_enum);
    const field_names = @typeInfo(InfoField).@"enum".field_names;
    const fnames = try arena.alloc([]const u8, field_names.len);
    inline for (field_names, 0..) |n, i| fnames[i] = n;
    const ftypes = try arena.dupe(T.Id, &.{ T.str, T.str, ids.fs_kind, T.int, T.int, T.int, T.int, T.int, try t.optional(T.str) });
    ids.fs_info_struct = @intCast(t.structs.items.len);
    try t.structs.append(arena, .{ .name = "fs.Info", .field_names = fnames, .field_types = ftypes, .file = T.builtin_file });
    ids.fs_info = try t.structType(ids.fs_info_struct);
    const list_str = try t.list(T.str);
    const opt_str = try t.optional(T.str);
    ids.proc_cmd_struct = @intCast(t.structs.items.len);
    try t.structs.append(arena, .{ .name = "proc.Cmd", .field_names = try fieldNames(arena, CmdField), .field_types = try arena.dupe(T.Id, &.{ list_str, opt_str, T.int, opt_str, list_str }), .file = T.builtin_file });
    ids.proc_cmd = try t.structType(ids.proc_cmd_struct);
    ids.proc_result_struct = @intCast(t.structs.items.len);
    try t.structs.append(arena, .{ .name = "proc.Result", .field_names = try fieldNames(arena, ResultField), .field_types = try arena.dupe(T.Id, &.{ T.int, T.int, T.str, T.str }), .file = T.builtin_file });
    ids.proc_result = try t.structType(ids.proc_result_struct);
    // regex values are made only by the library: their fields can be read, not set (`sealed`)
    ids.regex_pattern_struct = @intCast(t.structs.items.len);
    try t.structs.append(arena, .{ .name = "regex.Pattern", .field_names = try fieldNames(arena, PatternField), .field_types = try arena.dupe(T.Id, &.{T.str}), .file = T.builtin_file, .sealed = true });
    ids.regex_pattern = try t.structType(ids.regex_pattern_struct);
    ids.regex_match_struct = @intCast(t.structs.items.len);
    try t.structs.append(arena, .{ .name = "regex.Match", .field_names = try fieldNames(arena, MatchField), .field_types = try arena.dupe(T.Id, &.{ T.int, T.int, T.str }), .file = T.builtin_file, .sealed = true });
    ids.regex_match = try t.structType(ids.regex_match_struct);
    ids.regex_span_struct = @intCast(t.structs.items.len);
    try t.structs.append(arena, .{ .name = "regex.Span", .field_names = try fieldNames(arena, SpanField), .field_types = try arena.dupe(T.Id, &.{ T.int, T.int }), .file = T.builtin_file });
    ids.regex_span = try t.structType(ids.regex_span_struct);
    return ids;
}

fn fieldNames(arena: std.mem.Allocator, comptime E: type) ![]const []const u8 {
    const field_names = @typeInfo(E).@"enum".field_names;
    const out = try arena.alloc([]const u8, field_names.len);
    inline for (field_names, 0..) |n, i| out[i] = n;
    return out;
}

/// The type id of a table type.
pub fn typeId(t: *T.Table, ids: TypeIds, ty: Ty) T.Id {
    return switch (ty) {
        .str => T.str,
        .int => T.int,
        .bool_ => T.bool_,
        .unit => T.unit,
        .list_str => t.list(T.str) catch T.invalid,
        .opt_str => t.optional(T.str) catch T.invalid,
        .fs_info => ids.fs_info,
        .list_fs_info => t.list(ids.fs_info) catch T.invalid,
        .proc_cmd => ids.proc_cmd,
        .proc_result => ids.proc_result,
        .regex_pattern => ids.regex_pattern,
        .regex_match => ids.regex_match,
        .opt_regex_match => t.optional(ids.regex_match) catch T.invalid,
        .list_regex_match => t.list(ids.regex_match) catch T.invalid,
        .opt_regex_span => t.optional(ids.regex_span) catch T.invalid,
        .any, .decoded => T.invalid,
    };
}

/// `fs.read(path: Str) -> Str!` or `fs.write(path: Str, text: Str)!`, for messages.
pub fn signature(arena: std.mem.Allocator, f: *const Fn) []const u8 {
    var b: std.ArrayList(u8) = .empty;
    if (f.recv) |r| {
        b.print(arena, "{s}.{s}(", .{ tyText(r), f.name }) catch return f.name;
    } else b.print(arena, "{s}.{s}(", .{ @tagName(f.module), f.name }) catch return f.name;
    for (f.params, 0..) |pa, i| {
        if (i > 0) b.appendSlice(arena, ", ") catch {};
        b.print(arena, "{s}: {s}", .{ pa.name, tyText(pa.ty) }) catch {};
    }
    b.append(arena, ')') catch {};
    if (f.ret != .unit) b.print(arena, " -> {s}", .{tyText(f.ret)}) catch {};
    if (f.fallible) b.append(arena, '!') catch {};
    return b.items;
}

fn tyText(ty: Ty) []const u8 {
    return switch (ty) {
        .str => "Str",
        .int => "Int",
        .bool_ => "Bool",
        .unit => "nothing",
        .list_str => "List[Str]",
        .opt_str => "Str?",
        .fs_info => "fs.Info",
        .list_fs_info => "List[fs.Info]",
        .proc_cmd => "proc.Cmd",
        .proc_result => "proc.Result",
        .regex_pattern => "regex.Pattern",
        .regex_match => "regex.Match",
        .opt_regex_match => "regex.Match?",
        .list_regex_match => "List[regex.Match]",
        .opt_regex_span => "regex.Span?",
        .any, .decoded => "T",
    };
}
