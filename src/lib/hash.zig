//! `hash`: SHA-256 of text or of a file (read in pieces, any size).

const std = @import("std");
const linux = std.os.linux;
const V = @import("../value.zig");
const I = @import("../interp.zig");
const stdlib = @import("../stdlib.zig");
const cx = @import("ctx.zig");

const Value = V.Value;
const Allocator = std.mem.Allocator;
const Ctx = cx.Ctx;
const RunError = cx.RunError;

fn sha256Hex(a: Allocator, h: *std.crypto.hash.sha2.Sha256) Allocator.Error![]const u8 {
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return a.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

/// Run `hash` function `c.id`.
pub fn run(c: *Ctx) RunError!Value {
    const a = c.it.a;
    switch (c.id) {
        .hash_sha256 => {
            var h: std.crypto.hash.sha2.Sha256 = .init(.{});
            h.update(c.str(0));
            return .{ .str = try sha256Hex(a, &h) };
        },
        .hash_sha256_file => {
            const fd = try cx.openRead(c, c.str(0));
            defer _ = linux.close(fd);
            var h: std.crypto.hash.sha2.Sha256 = .init(.{});
            var buf: [64 * 1024]u8 = undefined;
            while (true) {
                const rc = linux.read(fd, &buf, buf.len);
                if (linux.errno(rc) == .INTR) continue;
                const n = try c.sys(rc);
                if (n == 0) break;
                h.update(buf[0..n]);
            }
            return .{ .str = try sha256Hex(a, &h) };
        },
        else => unreachable,
    }
}
