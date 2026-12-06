//! The checker: resolves every name, gives every expression a type, enforces the strict rules,
//! and records where locals live (slots) so the interpreter never looks names up. It reports every
//! problem it finds, each with a code and, wherever possible, the exact fix.

const std = @import("std");
const ast = @import("ast.zig");
const T = @import("types.zig");
const diag = @import("diag.zig");
const loader = @import("loader.zig");
const lexer = @import("lexer.zig");
const stdlib = @import("stdlib.zig");

const Id = T.Id;
const Expr = ast.Expr;
const Stmt = ast.Stmt;
const Span = ast.Span;

pub const FnInfo = struct {
    decl: *ast.FnDecl,
    params: []Id,
    ret: Id,
    fallible: bool,
    /// set for methods: the struct they belong to
    owner: ?u32,
    /// the file that declares it (`loader.Graph.files` index)
    file: u32 = 0,
};

pub const ConstInfo = struct {
    name: []const u8,
    ty: Id,
    value: *Expr,
    span: Span,
    /// the file that declares it (`loader.Graph.files` index)
    file: u32 = 0,
    /// `pub const`
    public: bool = false,
};

/// How a local came to exist; decides whether it can change and what to say when it can't.
pub const LocalKind = enum { let_, var_, param, self_, self_mut, loop, bind };

pub const Local = struct { name: []const u8, ty: Id, kind: LocalKind, span: Span, slot: u32 };

/// A local as an editor sees it: where it was declared and in which function. `func` is the
/// function's index in `funcs` (null outside any function, e.g. a closure in a constant).
pub const LocalDef = struct { local: Local, func: ?u32, file: u32 };

/// A checked program, ready to run. Functions and constants of every file are in one table each;
/// `FnInfo.file` and `ConstInfo.file` say where each came from. Constants are in the order they
/// must be computed (a file's constants after those of the files it uses).
pub const Checked = struct {
    types: T.Table,
    funcs: []FnInfo,
    consts: []ConstInfo,
    /// the entry file's `main`
    main: u32,
    /// the built-in types (`fs.Info`, `ErrorKind`, ...)
    lib: stdlib.TypeIds,
};

/// What `analyze` gives an editor: everything the checker learned, even when the program has
/// errors. `Expr.ty` (0 = never checked, `T.invalid` = broken) and `Expr.res` in `prog` stay
/// readable. Everything lives in the arena passed to `analyze`.
pub const Analysis = struct {
    prog: ast.Program,
    types: T.Table,
    funcs: []FnInfo,
    consts: []ConstInfo,
    /// `main`'s index in `funcs`, if there is one
    main: ?u32,
    /// every diagnostic in the list when the check ended (parser diagnostics included, if any)
    diags: []const diag.Diag,
    /// every local of every function, in the order they were declared
    locals: []const LocalDef,
};

/// `analyzeGraph`'s result: like `Analysis`, for every file of a loaded program (the typed
/// programs are the graph's own `files[i].prog`).
pub const GraphAnalysis = struct {
    types: T.Table,
    funcs: []FnInfo,
    consts: []ConstInfo,
    /// the entry file's `main`, if there is one
    main: ?u32,
    /// every diagnostic, loader and parser ones included; `Diag.file` says whose
    diags: []const diag.Diag,
    /// every local of every function of every file, in the order they were declared
    locals: []const LocalDef,
};

pub const MethodSig = struct { builtin: ast.Builtin, params: []const Id, ret: Id, closure: bool = false };

/// A file `use`d by the file being checked, under the name it was given.
pub const Module = struct {
    /// index in the graph; null when it wasn't loaded (that was reported): its names are
    /// unknown and give no further errors. Also null for a built-in module (`builtin` set).
    file: ?u32,
    /// `use fs`: a built-in module
    builtin: ?stdlib.Module = null,
    /// where the name comes from: the path, or the name after `as`
    span: Span,
    path: []const u8,
};

/// What a name inside a module turned out to be.
pub const Member = union(enum) {
    func: u32,
    const_: u32,
    type_: Id,
    /// a function of a built-in module (`fs.read`)
    lib_func: *const stdlib.Fn,
    /// not found, or not known (already reported): no further errors
    none,
};

/// The tables every file of a program shares, so a type, function or constant has one id.
pub const Shared = struct {
    types: T.Table,
    lib: stdlib.TypeIds = .{},
    funcs: std.ArrayList(FnInfo) = .empty,
    consts: std.ArrayList(ConstInfo) = .empty,
    /// every local declared, for editors (`analyzeGraph`); not kept by `checkGraph`
    locals: std.ArrayList(LocalDef) = .empty,
};

/// One checker per file. Names (functions, constants, types, modules) are per file; the type,
/// function and constant tables are shared by all files of the program.
pub const Checker = struct {
    arena: std.mem.Allocator,
    diags: *diag.List,
    types: *T.Table,
    funcs: *std.ArrayList(FnInfo),
    consts: *std.ArrayList(ConstInfo),
    /// the built-in types (shared)
    lib: *const stdlib.TypeIds,
    func_by_name: std.StringHashMapUnmanaged(u32) = .empty,
    const_by_name: std.StringHashMapUnmanaged(u32) = .empty,
    type_by_name: std.StringHashMapUnmanaged(Id) = .empty,
    /// where each struct or enum name was declared
    type_span: std.StringHashMapUnmanaged(Span) = .empty,
    /// whether each struct or enum of this file is `pub`
    type_pub: std.StringHashMapUnmanaged(bool) = .empty,
    // per-function state
    locals: std.ArrayList(Local) = .empty,
    /// where every declared local is logged, for editors (null when only checking)
    local_log: ?*std.ArrayList(LocalDef) = null,
    scope_marks: std.ArrayList(usize) = .empty,
    next_slot: u32 = 0,
    loop_depth: u32 = 0,
    cur: ?*const FnInfo = null,
    /// source text, for line numbers in messages
    diags_src: []const u8 = "",
    /// unknown names already reported, so a misspelled name gives one error, not one per use
    unknown_seen: std.StringHashMapUnmanaged(void) = .empty,
    /// names of declarations that didn't parse (`ast.Decl.broken`, editor recovery only): a use
    /// of one has an unknown type and gives no error, since the syntax error already said why
    broken: std.StringHashMapUnmanaged(void) = .empty,

    // ---------- files and modules ----------
    /// this file's index in the graph
    file: u32 = 0,
    /// false when the file has a syntax error: other files can't see into it
    parsed: bool = true,
    prog: ast.Program = .{ .decls = &.{} },
    /// every file's checker, by file index
    peers: []const *Checker = &.{},
    /// every file's path, by file index (for messages)
    paths: []const []const u8 = &.{},
    /// module name -> file, from this file's `use "..."` lines
    modules: std.StringHashMapUnmanaged(Module) = .empty,
    /// how this file writes other files' types in messages (`util.`), by file index
    prefixes: []const []const u8 = &.{},
    /// struct or enum declarations whose name was taken (set by `declareTypes`)
    dup_type: []bool = &.{},
    /// this file's constants are declared (`declareConsts` ran)
    consts_done: bool = false,
    /// private types already reported in a `pub` declaration (E305): each is reported once
    leaked: std.StringHashMapUnmanaged(void) = .empty,

    // A program is checked in phases, each over every file before the next starts: modules,
    // type names, members (fields, variants, signatures), constants (each file after the files
    // it uses), bodies. So a file can name another file's types in its signatures, and its
    // constants can use another file's constants. Each pass lives in its own file; these
    // aliases let every pass call the others as `c.name(...)`.

    // check_decl.zig: declarations: modules, type names, members, constants (phases 0-3, then bodies)
    pub const declareModules = @import("check_decl.zig").declareModules;
    pub const declareBuiltinModules = @import("check_decl.zig").declareBuiltinModules;
    pub const declareTypes = @import("check_decl.zig").declareTypes;
    pub const declareMembers = @import("check_decl.zig").declareMembers;
    pub const declareConsts = @import("check_decl.zig").declareConsts;
    pub const checkBodies = @import("check_decl.zig").checkBodies;
    pub const exposes = @import("check_decl.zig").exposes;
    pub const exposesFn = @import("check_decl.zig").exposesFn;
    pub const addFn = @import("check_decl.zig").addFn;
    pub const refuseBuiltinName = @import("check_decl.zig").refuseBuiltinName;
    pub const declaredAnywhere = @import("check_decl.zig").declaredAnywhere;
    pub const moduleNamed = @import("check_decl.zig").moduleNamed;
    pub const peerOf = @import("check_decl.zig").peerOf;
    pub const memberKind = @import("check_decl.zig").memberKind;
    pub const member = @import("check_decl.zig").member;
    pub const memberOf = @import("check_decl.zig").memberOf;
    pub const libMember = @import("check_decl.zig").libMember;
    pub const typeNamed = @import("check_decl.zig").typeNamed;
    pub const private = @import("check_decl.zig").private;
    pub const namedType = @import("check_decl.zig").namedType;
    pub const resolveType = @import("check_decl.zig").resolveType;
    pub const moduleStem = @import("check_decl.zig").moduleStem;
    pub const validModuleName = @import("check_decl.zig").validModuleName;
    pub const isIdentText = @import("check_decl.zig").isIdentText;
    pub const suggestModuleName = @import("check_decl.zig").suggestModuleName;
    pub const libAlias = @import("check_decl.zig").libAlias;
    pub const pythonModule = @import("check_decl.zig").pythonModule;
    pub const builtinName = @import("check_decl.zig").builtinName;

    // check_stmt.zig: function bodies, statements, scopes, flow
    pub const resetFn = @import("check_stmt.zig").resetFn;
    pub const pushScope = @import("check_stmt.zig").pushScope;
    pub const popScope = @import("check_stmt.zig").popScope;
    pub const declare = @import("check_stmt.zig").declare;
    pub const lookupLocal = @import("check_stmt.zig").lookupLocal;
    pub const checkFn = @import("check_stmt.zig").checkFn;
    pub const checkBlock = @import("check_stmt.zig").checkBlock;
    pub const checkBlockNoScope = @import("check_stmt.zig").checkBlockNoScope;
    pub const checkStmt = @import("check_stmt.zig").checkStmt;
    pub const rangeHint = @import("check_stmt.zig").rangeHint;
    pub const checkAssign = @import("check_stmt.zig").checkAssign;
    pub const requireMutable = @import("check_stmt.zig").requireMutable;
    pub const assignOpText = @import("check_stmt.zig").assignOpText;
    pub const isConstExpr = @import("check_stmt.zig").isConstExpr;
    pub const stmtExits = @import("check_stmt.zig").stmtExits;
    pub const isExitCall = @import("check_stmt.zig").isExitCall;
    pub const blockExits = @import("check_stmt.zig").blockExits;
    pub const containsBreak = @import("check_stmt.zig").containsBreak;

    // check_match.zig: `match` and patterns
    pub const checkMatch = @import("check_match.zig").checkMatch;
    pub const patternQual = @import("check_match.zig").patternQual;
    pub const variantShape = @import("check_match.zig").variantShape;
    pub const variantNames = @import("check_match.zig").variantNames;
    pub const variantIndex = @import("check_match.zig").variantIndex;

    // check_expr.zig: expressions
    pub const isFallible = @import("check_expr.zig").isFallible;
    pub const expectBool = @import("check_expr.zig").expectBool;
    pub const expectType = @import("check_expr.zig").expectType;
    pub const itemValue = @import("check_expr.zig").itemValue;
    pub const checkExpr = @import("check_expr.zig").checkExpr;
    pub const checkExprInner = @import("check_expr.zig").checkExprInner;
    pub const structLit = @import("check_expr.zig").structLit;
    pub const compareHint = @import("check_expr.zig").compareHint;
    pub const arith = @import("check_expr.zig").arith;
    pub const checkField = @import("check_expr.zig").checkField;
    pub const isCompare = @import("check_expr.zig").isCompare;

    // check_call.zig: calls and methods
    pub const checkLibCall = @import("check_call.zig").checkLibCall;
    pub const checkArgs = @import("check_call.zig").checkArgs;
    pub const checkCall = @import("check_call.zig").checkCall;
    pub const methodSig = @import("check_call.zig").methodSig;
    pub const methodHint = @import("check_call.zig").methodHint;

    // check_hints.zig: fix texts and name suggestions
    pub const typeFix = @import("check_hints.zig").typeFix;
    pub const moduleFix = @import("check_hints.zig").moduleFix;
    pub const oneOf = @import("check_hints.zig").oneOf;
    pub const unknownName = @import("check_hints.zig").unknownName;
    pub const suggest = @import("check_hints.zig").suggest;
    pub const builtinFreeHint = @import("check_hints.zig").builtinFreeHint;
    pub const typeCandidates = @import("check_hints.zig").typeCandidates;
    pub const indexOf = @import("check_hints.zig").indexOf;

    pub fn err(c: *Checker, code: []const u8, s: Span, fix: ?[]const u8, comptime fmt: []const u8, args: anytype) void {
        c.diags.file = c.file;
        c.diags.addHint(code, s, fix, fmt, args);
    }

    pub fn hint(c: *Checker, comptime fmt: []const u8, args: anytype) ?[]const u8 {
        return c.diags.fmtHint(fmt, args);
    }

    pub fn tname(c: *Checker, id: Id) []const u8 {
        return c.types.nameIn(c.arena, id, c.prefixes);
    }

    /// what a name is in another file (`check_decl.zig` `memberKind`)
    pub const MemberKind = enum { func, const_, type_ };
};

/// Check a whole loaded program (`loader.load`): every file, all together. `null` when there is
/// any diagnostic (loader and parser ones included), so nothing runs if any file has a problem.
pub fn checkGraph(arena: std.mem.Allocator, g: *const loader.Graph, diags: *diag.List) !?Checked {
    const r = try runGraph(arena, g, diags, true);
    if (diags.items.items.len > 0) return null;
    return .{ .types = r.sh.types, .funcs = r.sh.funcs.items, .consts = r.sh.consts.items, .main = r.main.?, .lib = r.sh.lib };
}

/// The same checking as `checkGraph`, for editors: everything is returned even with errors.
pub fn analyzeGraph(arena: std.mem.Allocator, g: *const loader.Graph, diags: *diag.List) !GraphAnalysis {
    const r = try runGraph(arena, g, diags, false);
    return .{ .types = r.sh.types, .funcs = r.sh.funcs.items, .consts = r.sh.consts.items, .main = r.main, .diags = diags.items.items, .locals = r.sh.locals.items };
}

pub const GraphRun = struct { sh: *Shared, main: ?u32 };

pub fn runGraph(arena: std.mem.Allocator, g: *const loader.Graph, diags: *diag.List, strict: bool) !GraphRun {
    const prev_file = diags.file;
    defer diags.file = prev_file;
    const sh = try arena.create(Shared);
    sh.* = .{ .types = try T.Table.init(arena) };
    sh.lib = try stdlib.register(&sh.types, arena);
    const n = g.files.len;
    const cs = try arena.alloc(*Checker, n);
    const paths = try arena.alloc([]const u8, n);
    for (g.files, 0..) |f, i| paths[i] = f.path;
    for (g.files, 0..) |f, i| {
        cs[i] = try arena.create(Checker);
        cs[i].* = .{
            .arena = arena,
            .diags = diags,
            .types = &sh.types,
            .funcs = &sh.funcs,
            .consts = &sh.consts,
            .lib = &sh.lib,
            .diags_src = f.src,
            .file = @intCast(i),
            .parsed = f.prog != null,
            .prog = f.prog orelse .{ .decls = &.{} },
            .peers = cs,
            .paths = paths,
            .local_log = if (strict) null else &sh.locals,
        };
    }
    for (g.order) |i| try cs[i].declareModules(g.files[i].imports, g.complete, strict);
    for (cs) |c| {
        // `util.Point` in this file's messages, for a file it uses as `util`
        const pre = try arena.alloc([]const u8, n);
        @memset(pre, "");
        var it = c.modules.iterator();
        while (it.next()) |e| if (e.value_ptr.file) |f| {
            if (f != c.file) pre[f] = try std.fmt.allocPrint(arena, "{s}.", .{e.key_ptr.*});
        };
        c.prefixes = pre;
    }
    for (g.order) |i| try cs[i].declareTypes();
    for (g.order) |i| try cs[i].declareMembers();
    for (g.order) |i| try cs[i].declareConsts();
    var main: ?u32 = null;
    for (g.order) |i| {
        const m = cs[i].checkBodies();
        if (i == 0) main = m;
    }
    return .{ .sh = sh, .main = main };
}

/// Check one parsed file on its own. `null` when there is any diagnostic (they are in `diags`).
/// Its `use "..."` lines aren't loaded, which is an error here (E301): use `checkGraph` for a
/// program of several files.
pub fn check(arena: std.mem.Allocator, src: []const u8, prog: ast.Program, diags: *diag.List) !?Checked {
    const g = try loader.single(arena, "", src, prog);
    return checkGraph(arena, &g, diags);
}

/// The same checking as `check`, for editors: the types, functions, constants and the typed
/// program are returned even when there are diagnostics. Modules from `use "..."` lines aren't
/// loaded; their names are unknown and give no errors (`analyzeGraph` sees every file).
pub fn analyze(arena: std.mem.Allocator, src: []const u8, prog: ast.Program, diags: *diag.List) !Analysis {
    const g = try loader.single(arena, "", src, prog);
    const r = try analyzeGraph(arena, &g, diags);
    return .{
        .prog = prog,
        .types = r.types,
        .funcs = r.funcs,
        .consts = r.consts,
        .main = r.main,
        .diags = r.diags,
        .locals = r.locals,
    };
}
