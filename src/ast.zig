//! The syntax tree. Everything is allocated in one arena per program and never freed piecemeal.
//! `Expr.ty` is filled in by the checker.

const std = @import("std");

pub const Span = struct {
    start: u32,
    end: u32,

    pub fn to(a: Span, b: Span) Span {
        return .{ .start = a.start, .end = b.end };
    }
};

pub const TypeExpr = struct {
    span: Span,
    kind: union(enum) {
        /// `Int`, `Str`, `Point`, ...
        name: []const u8,
        /// `List[T]`, `Map[K, V]`
        generic: struct { name: []const u8, args: []*TypeExpr },
        /// `T?`
        optional: *TypeExpr,
        /// `util.Point`: a type from the file `use`d as `util`
        qualified: struct { module: []const u8, module_span: Span, name: []const u8, name_span: Span },
    },
};

pub const BinOp = enum {
    add,
    sub,
    mul,
    div,
    mod,
    eq,
    ne,
    lt,
    le,
    gt,
    ge,
    @"and",
    @"or",

    pub fn text(op: BinOp) []const u8 {
        return switch (op) {
            .add => "+",
            .sub => "-",
            .mul => "*",
            .div => "/",
            .mod => "%",
            .eq => "==",
            .ne => "!=",
            .lt => "<",
            .le => "<=",
            .gt => ">",
            .ge => ">=",
            .@"and" => "and",
            .@"or" => "or",
        };
    }
};

pub const UnOp = enum { neg, not };

pub const StrPart = union(enum) {
    /// already unescaped
    lit: []const u8,
    expr: *Expr,
};

pub const MapEntry = struct { key: *Expr, value: *Expr };
pub const FieldInit = struct { name: []const u8, name_span: Span, value: *Expr };

pub const Expr = struct {
    span: Span,
    kind: Kind,
    /// type id, set by the checker (0 = not checked yet)
    ty: u32 = 0,
    /// resolution data set by the checker (local slot, builtin id, ...)
    res: Res = .none,

    pub const Res = union(enum) {
        none,
        local: u32,
        global_const: u32,
        func: u32,
        method: struct { func: u32 },
        builtin: Builtin,
        variant: struct { enum_ty: u32, index: u32 },
        field: u32,
        conversion: enum { to_int, to_float, to_str },
        /// a function of a built-in module (`fs.read`): an index into `stdlib.fns`
        lib: u16,
    };

    pub const Kind = union(enum) {
        int: i64,
        float: f64,
        bool_: bool,
        none_,
        string: []StrPart,
        ident: []const u8,
        self_,
        list: []*Expr,
        map: []MapEntry,
        unary: struct { op: UnOp, operand: *Expr },
        binary: struct { op: BinOp, lhs: *Expr, rhs: *Expr },
        call: struct { callee: *Expr, args: []*Expr },
        field: struct { obj: *Expr, name: []const u8, name_span: Span },
        index: struct { obj: *Expr, index: *Expr },
        slice: struct { obj: *Expr, lo: ?*Expr, hi: ?*Expr },
        /// postfix `?`: hand an error up
        try_: *Expr,
        /// `a ?? b`
        default: struct { lhs: *Expr, rhs: *Expr },
        /// `Point { ... }`, or `util.Point { ... }` with `module` set
        struct_lit: struct { name: []const u8, fields: []FieldInit, module: ?[]const u8 = null, module_span: Span = .{ .start = 0, .end = 0 } },
        closure: struct { params: []Param, body: *Expr },
        /// `fail("...")` or `fail("...", kind)`: never produces a value
        fail: struct { msg: *Expr, kind: ?*Expr },
    };
};

/// Built-in functions and methods, resolved by the checker.
pub const Builtin = enum {
    print,
    eprint,
    exit,
    str_len,
    str_upper,
    str_lower,
    str_trim,
    str_starts_with,
    str_ends_with,
    str_contains,
    str_find,
    str_split,
    str_lines,
    str_replace,
    str_to_int,
    str_to_float,
    list_len,
    list_push,
    list_pop,
    list_first,
    list_last,
    list_contains,
    list_sort,
    list_sort_by_key,
    list_get,
    list_reverse,
    list_join,
    map_len,
    map_get,
    map_has,
    map_remove,
    map_keys,
    map_values,
};

pub const Param = struct { name: []const u8, span: Span, ty: ?*TypeExpr, slot: u32 = 0 };

pub const Block = struct { stmts: []*Stmt, span: Span };

pub const AssignOp = enum { set, add, sub, mul, div, mod };

pub const Pattern = struct {
    span: Span,
    kind: union(enum) {
        wildcard,
        /// `circle(r)`, `empty`, `some(v)`, `ok(v)`, `err(e)`; `qual` is the type written in
        /// front (`Shape.circle(r)`, `fs.Kind.file`), checked against the matched value's type
        variant: struct { name: []const u8, binds: []Param, qual: ?*TypeExpr = null },
        none_,
        int: i64,
        string: []const u8,
    },
    /// variant index set by the checker
    index: u32 = 0,
};

pub const Arm = struct { pattern: Pattern, body: Block };

pub const Stmt = struct {
    span: Span,
    kind: union(enum) {
        let: struct { name: []const u8, name_span: Span, mutable: bool, ty: ?*TypeExpr, value: *Expr, slot: u32 = 0 },
        assign: struct { target: *Expr, op: AssignOp, value: *Expr },
        expr: *Expr,
        if_: struct { cond: *Expr, then: Block, else_: ?Block },
        if_let: struct { name: []const u8, name_span: Span, value: *Expr, then: Block, else_: ?Block, slot: u32 = 0 },
        for_cond: struct { cond: *Expr, body: Block },
        for_range: struct { name: []const u8, name_span: Span, lo: *Expr, hi: *Expr, inclusive: bool, body: Block, slot: u32 = 0 },
        for_each: struct { names: []Param, iter: *Expr, body: Block },
        break_,
        continue_,
        return_: ?*Expr,
        match: struct { subject: *Expr, arms: []Arm },
        block: Block,
    },
};

/// Declarations keep two spans: `span` is the name (diagnostics point there; an editor's
/// selection range) and `decl_span` the whole declaration, from the keyword (or the name, for a
/// field or variant) to the closing brace or the end of the value (an editor's outline range).
pub const FnDecl = struct {
    name: []const u8,
    span: Span,
    /// `fn` to the body's closing `}`
    decl_span: Span,
    params: []Param,
    has_self: bool,
    /// `fn m(var self)`: the method may change the struct it's called on
    self_mutable: bool = false,
    ret: ?*TypeExpr,
    fallible: bool,
    body: Block,
    /// number of local slots, set by the checker
    locals: u32 = 0,
    /// index in the checker's function table
    id: u32 = 0,
    /// Editor recovery only (`parser.parseRecover`): the signature parsed but the body didn't, so
    /// `body` is empty. The checker types calls to it from the signature and skips the body.
    broken: bool = false,
    /// `pub fn`: other files that `use` this one may call it (never set on methods: a `pub
    /// struct`'s methods are all visible)
    public: bool = false,
};

/// `decl_span`: the name to the end of the type
pub const Field = struct { name: []const u8, span: Span, decl_span: Span, ty: *TypeExpr };

/// `decl_span`: `struct` to the closing `}`
/// `public`: `pub struct` (its fields and methods are visible to other files too)
pub const StructDecl = struct { name: []const u8, span: Span, decl_span: Span, fields: []Field, methods: []*FnDecl, public: bool = false };

/// `decl_span`: the name to the closing `)` (just the name for a variant without fields)
pub const Variant = struct { name: []const u8, span: Span, decl_span: Span, fields: []Field };

/// `decl_span`: `enum` to the closing `}`
/// `public`: `pub enum` (its variants are visible to other files too)
pub const EnumDecl = struct { name: []const u8, span: Span, decl_span: Span, variants: []Variant, public: bool = false };

/// `use fs` (built-in modules: `names`, `path` null) or `use "./util.rite"` / `use "./a.rite" as b`
/// (a file: `path` is the text between the quotes, never unescaped). `span` is the `use` keyword.
pub const Use = struct {
    names: [][]const u8 = &.{},
    /// where each of `names` is written
    name_spans: []Span = &.{},
    span: Span,
    path: ?[]const u8 = null,
    path_span: Span = .{ .start = 0, .end = 0 },
    /// the name after `as`
    alias: ?[]const u8 = null,
    alias_span: Span = .{ .start = 0, .end = 0 },
};

pub const Allow = struct { kind: []const u8, target: []const u8, span: Span };

/// Editor recovery only (`parser.parseRecover`): a top-level declaration that didn't parse.
/// `span` is the name when it was read (else the first token), `decl_span` runs from the first
/// token to the last one before the next declaration. The checker treats `name` as declared but
/// of unknown type, so uses of it give no further errors.
pub const Broken = struct {
    kind: enum { func, struct_, enum_, const_, other },
    name: ?[]const u8,
    span: Span,
    decl_span: Span,
};

pub const Decl = union(enum) {
    func: *FnDecl,
    struct_: *StructDecl,
    enum_: *EnumDecl,
    /// `decl_span`: `const` to the end of the value
    const_: struct { name: []const u8, span: Span, decl_span: Span, value: *Expr, public: bool = false },
    use: Use,
    allow: Allow,
    /// only from `parser.parseRecover`, never from `parser.parse`
    broken: Broken,
};

pub const Program = struct {
    decls: []Decl,
};
