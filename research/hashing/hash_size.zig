const choice = @import("choice");
const hashes = @import("hash.zig");

// Deliberately accept a runtime length and seed when measuring reachable code size.
export fn hashProbe(ptr: [*]const u8, len: usize, seed: u64) u64 {
    return hashes.digest(@field(hashes.Hash, choice.name), seed, ptr[0..len]);
}
