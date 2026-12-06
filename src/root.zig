//! The compiler as a library, for tools built alongside `rite` (the docs generator runs every docs
//! example through the real checker and interpreter, so the docs always match the compiler).
pub const ast = @import("ast.zig");
pub const diag = @import("diag.zig");
pub const parser = @import("parser.zig");
pub const loader = @import("loader.zig");
pub const check = @import("check.zig");
pub const interp = @import("interp.zig");
pub const lsp_index = @import("lsp/index.zig");
pub const lsp_complete = @import("lsp/complete.zig");
pub const regex = @import("regex/regex.zig");
pub const regex_fixture = @import("regex/fixture.zig");
pub const regex_skip = @import("regex/skip.zig");
