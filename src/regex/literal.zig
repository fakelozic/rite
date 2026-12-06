//! What the literal fast paths need, read off a compiled program:
//!   - `anchored`: every path starts with `\A`, so only position 0 can match;
//!   - `line_anchored`: every path starts with `(?m)^`, so only position 0 and the positions
//!     after a `\n` can match: with no thread running the VM jumps past the next `\n`;
//!   - `prefix`: every match starts with these bytes (the chain of plain `char` instructions at
//!     the start, captures skipped). When no thread is running, the VM jumps to the next place the
//!     prefix occurs instead of stepping byte by byte (Go's `exec.go` does the same);
//!   - `literal`: the whole pattern is that prefix (no groups, classes or assertions), so a search
//!     is a substring search.
//! The prefix never holds U+FFFD: the VM reads a byte that isn't UTF-8 as U+FFFD, so the bytes
//! `EF BF BD` aren't the only text it matches. Every fast path gives exactly the plain VM's
//! answer (`Program.plain`; `fixture.zig` checks both on every table and fuzz case).
//! Case-insensitive letters compile to classes, so `(?i)` patterns get no prefix: the skip must
//! never pass over a possible match.

const std = @import("std");
const prog = @import("prog.zig");

pub fn analyze(p: *prog.Program, a: std.mem.Allocator) std.mem.Allocator.Error!void {
    const insts = p.insts;
    var pc: usize = p.start + 1; // past `save 0`
    while (insts[pc].op == .save) pc += 1;
    if (insts[pc].op == .assert and insts[pc].a == @backingInt(prog.Assert.text_start)) p.anchored = true;
    if (insts[pc].op == .assert and insts[pc].a == @backingInt(prog.Assert.line_start)) p.line_anchored = true;
    var bytes: std.ArrayList(u8) = .empty;
    var nchars: usize = 0;
    while (true) : (pc += 1) {
        switch (insts[pc].op) {
            .save => continue,
            .char => {
                // the VM reads a byte that isn't UTF-8 as U+FFFD, so U+FFFD in the pattern can
                // match text that doesn't hold its bytes: the prefix stops before it (Go's
                // `Prog.Prefix` does the same)
                if (insts[pc].a == 0xFFFD) break;
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(@intCast(insts[pc].a), &buf) catch unreachable;
                try bytes.appendSlice(a, buf[0..n]);
                nchars += 1;
            },
            else => break,
        }
    }
    p.prefix = bytes.items;
    // save 0, the chars, save 1, match: nothing else
    p.literal = p.ngroups == 0 and nchars > 0 and insts.len == nchars + 3;
}

