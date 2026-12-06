//! The groups of a match the DFA (`dfa.zig`) already found, from its start to its end, without
//! the Pike VM: a backtracker that tries the threads in priority order, depth first, and marks
//! each (instruction, position) it reaches so it never tries one twice (RE2's "bit state").
//! The first path to reach `match` is the highest-priority one, the one the VM keeps: the same
//! groups. Its work is at most instructions x span, and its memory is fixed: a bit per
//! (instruction, position) up to `max_bits`, a stack of `max_frames`. A match too long for
//! either goes back to the VM (`pike.zig`), which reads only from the match's start.
//!
//! Only programs the DFA takes get here: their text up to the end is ASCII, and their only
//! assertions are `\A` and `(?m)^` before the first character.

const std = @import("std");
const prog = @import("prog.zig");
const dfa = @import("dfa.zig");

const Allocator = std.mem.Allocator;
const Program = prog.Program;

pub const max_bits = 32 * 1024;
pub const max_frames = 1024;

const Frame = struct {
    /// explore: the instruction; restore: the slot
    n: u32,
    restore: bool,
    /// explore: the position; restore: the slot's old value
    val: usize,
};

pub const Replay = struct {
    gpa: Allocator,
    bits: []u64 = &.{},
    stack: []Frame = &.{},
    /// matches replayed here, and ones left to the VM
    done: u64 = 0,
    declined: u64 = 0,
    /// tests make it small to force the VM
    frames: usize = max_frames,

    pub fn deinit(r: *Replay) void {
        r.gpa.free(r.bits);
        r.gpa.free(r.stack);
        r.bits = &.{};
        r.stack = &.{};
    }

    pub fn bytes(r: *const Replay) usize {
        return r.bits.len * 8 + r.stack.len * @sizeOf(Frame);
    }

    /// The `slots.len` capture slots of the match `[start, end)` into `slots` (`caps` is scratch
    /// of the same length), or false when it is too big for this: the VM must do it.
    pub fn run(r: *Replay, p: *const Program, hay: []const u8, start: usize, end: usize, caps: []usize, slots: []usize, work: *u64) bool {
        const span = end - start + 1;
        const nbits = p.insts.len * span;
        if (nbits > max_bits) return r.decline();
        if (r.bits.len == 0) {
            r.bits = r.gpa.alloc(u64, max_bits / 64) catch return r.decline();
            r.stack = r.gpa.alloc(Frame, max_frames) catch {
                r.gpa.free(r.bits);
                r.bits = &.{};
                return r.decline();
            };
        }
        const bits = r.bits[0 .. (nbits + 63) / 64];
        @memset(bits, 0);
        @memset(caps, @import("pike.zig").none);
        const ns = caps.len;
        var sp: usize = 0;
        r.stack[0] = .{ .n = p.start, .restore = false, .val = start };
        sp = 1;
        while (sp > 0) {
            sp -= 1;
            const f = r.stack[sp];
            if (f.restore) {
                caps[f.n] = f.val;
                continue;
            }
            var pc = f.n;
            var i = f.val;
            while (true) {
                // past the end the bits of one instruction would alias the next one's
                std.debug.assert(i <= end);
                const bit = pc * span + (i - start);
                const w = &bits[bit >> 6];
                const m = @as(u64, 1) << @intCast(bit & 63);
                if (w.* & m != 0) break;
                w.* |= m;
                work.* += 1;
                const in = p.insts[pc];
                switch (in.op) {
                    .split => {
                        if (sp == r.frames) return r.decline();
                        r.stack[sp] = .{ .n = in.b, .restore = false, .val = i };
                        sp += 1;
                        pc = in.a;
                    },
                    .jmp => pc = in.a,
                    .save => {
                        if (in.a < ns) {
                            if (sp == r.frames) return r.decline();
                            r.stack[sp] = .{ .n = in.a, .restore = true, .val = caps[in.a] };
                            sp += 1;
                            caps[in.a] = i;
                        }
                        pc += 1;
                    },
                    .assert => {
                        const a: prog.Assert = @fromBackingInt(@intCast(in.a));
                        const ok = switch (a) {
                            .text_start => i == 0,
                            .line_start => i == 0 or hay[i - 1] == '\n',
                            else => return r.decline(),
                        };
                        if (!ok) break;
                        pc += 1;
                    },
                    .match => {
                        @memcpy(slots, caps);
                        r.done += 1;
                        return true;
                    },
                    .char, .class, .any, .any_not_nl => {
                        if (i == end or !dfa.consumes(p, in, hay[i])) break;
                        pc += 1;
                        i += 1;
                    },
                }
            }
        }
        // the DFA said there is a match: not reached
        return r.decline();
    }

    fn decline(r: *Replay) bool {
        r.declined += 1;
        return false;
    }
};
