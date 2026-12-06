//! `match`: arms, patterns (qualified ones too), exhaustiveness, `ok`/`err` on fallible values.

const std = @import("std");
const ast = @import("ast.zig");
const T = @import("types.zig");
const diag = @import("diag.zig");
const loader = @import("loader.zig");
const lexer = @import("lexer.zig");
const stdlib = @import("stdlib.zig");
const chk = @import("check.zig");

const Id = T.Id;
const Expr = ast.Expr;
const Stmt = ast.Stmt;
const Span = ast.Span;
const Checker = chk.Checker;

pub fn checkMatch(c: *Checker, s: *Stmt, subject: *Expr, arms: []ast.Arm) void {
    const st = c.checkExpr(subject, null);
    var wildcard = false;
    switch (c.types.get(st)) {
        .enum_ => |ei| {
            const info = c.types.enums.items[ei];
            const seen = c.arena.alloc(bool, info.variants.len) catch return;
            @memset(seen, false);
            for (arms) |*arm| {
                c.pushScope();
                switch (arm.pattern.kind) {
                    .wildcard => wildcard = true,
                    .variant => |v| {
                        if (v.qual) |q| if (!c.patternQual(q, st, v.name)) {
                            for (v.binds) |*b| b.slot = c.declare(b.name, b.span, T.invalid, .bind);
                            c.checkBlockNoScope(arm.body);
                            c.popScope();
                            continue;
                        };
                        const idx = variantIndex(info, v.name);
                        if (idx) |vi| {
                            arm.pattern.index = vi;
                            if (seen[vi]) c.err("E180", arm.pattern.span, "remove this arm", "`{s}` is already matched above", .{v.name});
                            seen[vi] = true;
                            const fields = info.variants[vi].field_types;
                            if (v.binds.len != fields.len) {
                                c.err("E181", arm.pattern.span, c.hint("`{s}` has {d} field(s): write {s}", .{ v.name, fields.len, c.variantShape(info.variants[vi]) }), "wrong number of names for `{s}`", .{v.name});
                            }
                            for (v.binds, 0..) |*b, j| b.slot = c.declare(b.name, b.span, if (j < fields.len) fields[j] else T.invalid, .bind);
                        } else {
                            c.err("E182", arm.pattern.span, c.suggest(v.name, variantNames(c, info)) orelse c.oneOf("variants", variantNames(c, info)), "`{s}` has no variant `{s}`", .{ info.name, v.name });
                        }
                    },
                    else => c.err("E183", arm.pattern.span, "use a pattern of the value's type: variants for an enum, numbers for an Int, strings for a Str", "this pattern doesn't fit a `{s}`", .{info.name}),
                }
                c.checkBlockNoScope(arm.body);
                c.popScope();
            }
            if (!wildcard and st == c.lib.error_kind) {
                // the library adds kinds as it grows (`limit` came with `regex`): a program that
                // lists every kind of today must still compile when one more comes
                c.err("E184", s.span, "add `_ => ...` for the other kinds; rite adds kinds as its library grows", "a match on `ErrorKind` needs a `_` arm", .{});
            } else if (!wildcard) {
                var missing: std.ArrayList(u8) = .empty;
                for (seen, 0..) |ok, i| if (!ok) {
                    if (missing.items.len > 0) missing.appendSlice(c.arena, ", ") catch {};
                    missing.appendSlice(c.arena, info.variants[i].name) catch {};
                };
                if (missing.items.len > 0) {
                    c.err("E184", s.span, c.hint("add arms for: {s} (or `_ =>` for the rest)", .{missing.items}), "this match doesn't cover every variant of `{s}`", .{info.name});
                }
            }
        },
        .optional, .fallible => {
            const is_opt = c.types.get(st) == .optional;
            const inner = if (is_opt) c.types.get(st).optional else c.types.get(st).fallible;
            var got_a = false;
            var got_b = false;
            for (arms) |*arm| {
                c.pushScope();
                switch (arm.pattern.kind) {
                    .wildcard => wildcard = true,
                    .none_ => if (is_opt) {
                        arm.pattern.index = 1;
                        got_b = true;
                    } else c.err("E183", arm.pattern.span, "use `err(e)`", "a call that can fail has `ok(v)` and `err(e)`, not `none`", .{}),
                    .variant => |v| {
                        if (v.qual) |q| _ = c.patternQual(q, st, v.name);
                        const a_name: []const u8 = if (is_opt) "some" else "ok";
                        const b_name: []const u8 = if (is_opt) "none" else "err";
                        if (std.mem.eql(u8, v.name, a_name)) {
                            arm.pattern.index = 0;
                            got_a = true;
                            if (v.binds.len != 1) c.err("E181", arm.pattern.span, c.hint("write `{s}(v)`", .{a_name}), "`{s}` holds one value", .{a_name});
                            if (inner == T.unit) for (v.binds) |b| if (!std.mem.eql(u8, b.name, "_")) {
                                c.err("E141", b.span, "write `ok(_)`", "this call returns nothing, so `ok` has no value to name", .{});
                            };
                            for (v.binds) |*b| b.slot = c.declare(b.name, b.span, inner, .bind);
                        } else if (!is_opt and std.mem.eql(u8, v.name, b_name)) {
                            arm.pattern.index = 1;
                            got_b = true;
                            if (v.binds.len != 1) c.err("E181", arm.pattern.span, "write `err(e)`; the error's text is `e.message`", "`err` holds one value", .{});
                            for (v.binds) |*b| b.slot = c.declare(b.name, b.span, T.err, .bind);
                        } else {
                            c.err("E182", arm.pattern.span, c.hint("use `{s}(v)` and `{s}`", .{ a_name, if (is_opt) "none" else "err(e)" }), "`{s}` isn't a pattern for `{s}`", .{ v.name, c.tname(st) });
                        }
                    },
                    else => c.err("E183", arm.pattern.span, "use a pattern of the value's type: variants for an enum, numbers for an Int, strings for a Str", "this pattern doesn't fit a `{s}`", .{c.tname(st)}),
                }
                c.checkBlockNoScope(arm.body);
                c.popScope();
            }
            if (!wildcard and !(got_a and got_b)) {
                c.err("E184", s.span, if (is_opt) "add both `some(v) =>` and `none =>`" else "add both `ok(v) =>` and `err(e) =>`", "this match doesn't cover every case", .{});
            }
        },
        .int, .str => {
            for (arms) |*arm| {
                c.pushScope();
                switch (arm.pattern.kind) {
                    .wildcard => wildcard = true,
                    .int => if (st != T.int) c.err("E183", arm.pattern.span, "use a pattern of the value's type: variants for an enum, numbers for an Int, strings for a Str", "this pattern is a number, but the value is a `{s}`", .{c.tname(st)}),
                    .string => if (st != T.str) c.err("E183", arm.pattern.span, "use a pattern of the value's type: variants for an enum, numbers for an Int, strings for a Str", "this pattern is a string, but the value is a `{s}`", .{c.tname(st)}),
                    else => c.err("E183", arm.pattern.span, "use a pattern of the value's type: variants for an enum, numbers for an Int, strings for a Str", "this pattern doesn't fit a `{s}`", .{c.tname(st)}),
                }
                c.checkBlockNoScope(arm.body);
                c.popScope();
            }
            if (!wildcard) c.err("E184", s.span, "add `_ => ...` for every other value", "a match on `{s}` needs a `_` arm", .{c.tname(st)});
        },
        .invalid => for (arms) |arm| {
            c.pushScope();
            switch (arm.pattern.kind) {
                .variant => |v| for (v.binds) |*b| {
                    b.slot = c.declare(b.name, b.span, T.invalid, .bind);
                },
                else => {},
            }
            c.checkBlockNoScope(arm.body);
            c.popScope();
        },
        else => c.err("E185", subject.span, "match on an enum, an optional, a call that can fail, an Int or a Str", "can't match on `{s}`", .{c.tname(st)}),
    }
    // a wildcard must be last
    for (arms, 0..) |arm, i| if (arm.pattern.kind == .wildcard and i + 1 < arms.len) {
        c.err("E186", arms[i + 1].pattern.span, "move `_ =>` to the end", "arms after `_` can never match", .{});
        break;
    };
}

/// `Shape.circle(r) =>`: the type written in front of a variant must be the matched value's.
/// Gives false (after reporting it) when it isn't.
pub fn patternQual(c: *Checker, q: *ast.TypeExpr, st: Id, name: []const u8) bool {
    if (c.types.get(st) != .enum_) {
        c.err("E183", q.span, c.hint("write `{s}` without the type in front", .{name}), "`{s}` patterns are written without a type in front", .{c.tname(st)});
        return false;
    }
    const qt = c.resolveType(q);
    if (qt == st or qt == T.invalid) return true; // an unknown type is reported already
    const info = c.types.enums.items[c.types.get(st).enum_];
    c.err("E183", q.span, c.oneOf("variants", variantNames(c, info)), "this pattern is for a `{s}`, but the value is a `{s}`", .{ c.tname(qt), c.tname(st) });
    return false;
}

pub fn variantShape(c: *Checker, v: T.VariantInfo) []const u8 {
    var b: std.ArrayList(u8) = .empty;
    b.appendSlice(c.arena, v.name) catch {};
    if (v.field_names.len > 0) {
        b.append(c.arena, '(') catch {};
        for (v.field_names, 0..) |n, i| {
            if (i > 0) b.appendSlice(c.arena, ", ") catch {};
            b.appendSlice(c.arena, n) catch {};
        }
        b.append(c.arena, ')') catch {};
    }
    return b.items;
}

pub fn variantNames(c: *Checker, info: T.EnumInfo) []const []const u8 {
    const out = c.arena.alloc([]const u8, info.variants.len) catch return &.{};
    for (info.variants, out) |v, *o| o.* = v.name;
    return out;
}

pub fn variantIndex(info: T.EnumInfo, name: []const u8) ?u32 {
    for (info.variants, 0..) |v, i| if (std.mem.eql(u8, v.name, name)) return @intCast(i);
    return null;
}
