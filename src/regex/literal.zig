//! Where a match can start, read off a compiled program:
//!   - `anchored`: every path starts with `\A`, so only position 0 can match;
//!   - `line_anchored`: every path starts with `(?m)^`, so only position 0 and the positions
//!     after a `\n` can match: with no thread running the VM jumps past the next `\n`.
//! The bytes a match must hold are the prefilters' (`filter.zig`, read off the tree). Every fast
//! path gives exactly the plain VM's answer (`Program.Fast`; `fixture.zig` checks each on every
//! table and fuzz case).

const prog = @import("prog.zig");

pub fn analyze(p: *prog.Program) void {
    const insts = p.insts;
    var pc: usize = p.start + 1; // past `save 0`
    while (insts[pc].op == .save) pc += 1;
    if (insts[pc].op == .assert and insts[pc].a == @backingInt(prog.Assert.text_start)) p.anchored = true;
    if (insts[pc].op == .assert and insts[pc].a == @backingInt(prog.Assert.line_start)) p.line_anchored = true;
}
