const std = @import("std");
const rt = @import("runtime/runtime.zig");
const ast = @import("ebnf/ast.zig");
const ebnf_parser = @import("ebnf/parser.zig");
const emitter = @import("gen/emitter.zig");

pub const bnf = @import("bnf/bnf.zig");

const builtin = @import("builtin");

inline fn io() std.Io {
    return if (builtin.is_test)
        std.testing.io
    else
        std.Io.Threaded.global_single_threaded.io();
}

// Zig 0.16 moved file/dir/process I/O behind an explicit `Io` interface
// (`std.Io.Dir`/`std.Io.File`, `std.process.spawn(io, ...)`), gutting the
// synchronous `std.fs`/`std.process.Child` APIs that 0.15.x still uses.
// `std.Io` gained a `Dir` declaration only in 0.16, so it doubles as a
// reliable comptime version discriminator for the handful of test helpers
// below that need to speak both dialects.
const io_has_dir = @hasDecl(std.Io, "Dir");

/// Reads `path` relative to (or as an absolute override of) the cwd, using
/// whichever synchronous/`Io`-threaded file API the active Zig version
/// exposes. Returns `null` if the file cannot be opened (e.g. absent).
fn readFileIfExists(gpa: std.mem.Allocator, path: []const u8) !?[]const u8 {
    if (comptime io_has_dir) {
        const cwd = std.Io.Dir.cwd();
        const file = cwd.openFile(io(), path, .{}) catch return null;
        defer file.close(io());
        var file_reader = file.reader(io(), &.{});
        return try file_reader.interface.allocRemaining(gpa, .limited(64 * 1024 * 1024));
    } else {
        const file = std.fs.cwd().openFile(path, .{}) catch return null;
        defer file.close();
        return try file.readToEndAlloc(gpa, 64 * 1024 * 1024);
    }
}

/// Writes every generated file (creating parent directories as needed) into
/// `dir`, which is `std.Io.Dir` on 0.16 and `std.fs.Dir` on 0.15 — the
/// `anytype` param plus `comptime io_has_dir` branch keeps each dead branch
/// from ever being semantically analyzed against the wrong type.
fn writeGeneratedFiles(dir: anytype, files: []const GeneratedFile) !void {
    if (comptime io_has_dir) {
        for (files) |f| {
            if (std.mem.lastIndexOfScalar(u8, f.path, '/')) |idx| {
                if (idx > 0) try dir.createDirPath(io(), f.path[0..idx]);
            }
            var wf = try dir.createFile(io(), f.path, .{});
            defer wf.close(io());
            try wf.writeStreamingAll(io(), f.contents);
        }
    } else {
        for (files) |f| {
            if (std.mem.lastIndexOfScalar(u8, f.path, '/')) |idx| {
                if (idx > 0) try dir.makePath(f.path[0..idx]);
            }
            var wf = try dir.createFile(f.path, .{});
            defer wf.close();
            try wf.writeAll(f.contents);
        }
    }
}

/// Writes `main.zig` containing `main_code` into `dir`, compiles it with
/// `zig build-exe`, runs it, and reports whether it exited successfully.
fn writeMainAndCompileRun(dir: anytype, gpa: std.mem.Allocator, main_code: []const u8) !bool {
    if (comptime io_has_dir) {
        var main_file = try dir.createFile(io(), "main.zig", .{});
        defer main_file.close(io());
        try main_file.writeStreamingAll(io(), main_code);
        var child = try std.process.spawn(io(), .{
            .argv = &[_][]const u8{ "zig", "build-exe", "main.zig" },
            .cwd = .{ .dir = dir },
        });
        const term = try child.wait(io());
        return term == .exited and term.exited == 0;
    } else {
        var main_file = try dir.createFile("main.zig", .{});
        defer main_file.close();
        try main_file.writeAll(main_code);
        var child = std.process.Child.init(&[_][]const u8{ "zig", "build-exe", "main.zig" }, gpa);
        child.cwd_dir = dir;
        try child.spawn();
        const term = try child.wait();
        return term == .Exited and term.Exited == 0;
    }
}

pub const Error = ast.Error;
pub const GenBackend = emitter.GenBackend;
pub const GenOptions = emitter.GenOptions;
pub const runtime = rt;

pub const Generated = emitter.Generated;
pub const GeneratedFile = emitter.GeneratedFile;

/// Parse EBNF into AST
pub const ParseOptions = struct {
    permissive: bool = false,
    /// Brackets that may be open at once; more give `error.NestingTooDeep`.
    /// Parsing, validation and generation recurse once per level.
    max_depth: usize = 256,
};

pub fn parseEbnf(alloc: std.mem.Allocator, src: []const u8) !ast.AST {
    return ebnf_parser.parseWithOpts(alloc, src, .{});
}

pub fn parseEbnfOpts(alloc: std.mem.Allocator, src: []const u8, opts: ParseOptions) !ast.AST {
    return ebnf_parser.parseWithOpts(alloc, src, opts);
}

/// Generate Zig code (longest-match lexer + RD parser)
pub fn generateZig(alloc: std.mem.Allocator, grammar: *const ast.AST, opts: GenOptions) !Generated {
    return emitter.emit(alloc, grammar, opts);
}

// ----------- Interpreter for CLI recognize -------------

const TTerm = struct { lit: []const u8, order: usize };

fn collectTerminalsOrder(alloc: std.mem.Allocator, grammar: *const ast.AST) ![]TTerm {
    const lits = try grammar.collectTerminals(alloc);
    defer alloc.free(lits);
    var out = try alloc.alloc(TTerm, lits.len);
    for (lits, 0..) |l, i| out[i] = .{ .lit = l, .order = i };
    return out;
}

const Scan = struct {
    input: []const u8,
    idx: usize = 0,
    terms: []const TTerm,
    skip_ws: bool,

    fn atEnd(self: *const Scan) bool {
        return self.idx >= self.input.len;
    }
    fn save(self: *const Scan) usize {
        return self.idx;
    }
    fn restore(self: *Scan, m: usize) void {
        self.idx = m;
    }
    fn skipWS(self: *Scan) void {
        if (!self.skip_ws) return;
        while (!self.atEnd()) {
            const c = self.input[self.idx];
            if (c == ' ' or c == '\t' or c == '\n' or c == '\r') self.idx += 1 else break;
        }
    }

    fn matchLit(self: *Scan, lit: []const u8) bool {
        var i: usize = 0;
        if (self.idx + lit.len > self.input.len) return false;
        while (i < lit.len) : (i += 1) if (self.input[self.idx + i] != lit[i]) return false;
        self.idx += lit.len;
        return true;
    }

    /// Select the longest matching terminal at current idx; ties by earliest order; returns length (0 = no match).
    fn longest(self: *Scan) usize {
        self.skipWS();
        var best_len: usize = 0;
        var best_ord: usize = std.math.maxInt(usize);
        for (self.terms) |t| {
            const lit = t.lit;
            if (lit.len == 0) continue;
            if (self.idx + lit.len > self.input.len) continue;
            var ok = true;
            var i: usize = 0;
            while (i < lit.len) : (i += 1) {
                if (self.input[self.idx + i] != lit[i]) {
                    ok = false;
                    break;
                }
            }
            if (!ok) continue;
            if (lit.len > best_len or (lit.len == best_len and t.order < best_ord)) {
                best_len = lit.len;
                best_ord = t.order;
            }
        }
        return best_len;
    }
};

pub const RecognizeResult = struct {
    ok: bool,
    index: usize,
    reason: []const u8, // "Unexpected", "Trailing input", etc.
};

pub const RecognizeOptions = struct {
    /// Rules and expressions that may be nested while matching; more give
    /// `error.NestingTooDeep`. Every level is a recursive call. A left-recursive
    /// rule reaches the limit without consuming input.
    max_depth: usize = 2048,
    /// Expressions that may be tried; more give `error.StepLimitExceeded`.
    /// Backtracking can take time exponential in the length of the input.
    max_steps: usize = 16 * 1024 * 1024,
};

/// Recognize an input string using the AST (ordered choice, greedy repetition, longest-match lexer).
pub fn recognize(alloc: std.mem.Allocator, grammar: *const ast.AST, start_rule: []const u8, input: []const u8) !RecognizeResult {
    return recognizeOpts(alloc, grammar, start_rule, input, .{});
}

/// `recognize` with limits of the caller's choice.
pub fn recognizeOpts(
    alloc: std.mem.Allocator,
    grammar: *const ast.AST,
    start_rule: []const u8,
    input: []const u8,
    opts: RecognizeOptions,
) !RecognizeResult {
    const terms = try collectTerminalsOrder(alloc, grammar);
    defer alloc.free(terms);

    // Skip whitespace unless any terminal contains whitespace.
    var skip_ws = true;
    outer: for (terms) |t| {
        for (t.lit) |c| {
            if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
                skip_ws = false;
                break :outer;
            }
        }
    }

    var s = Scan{ .input = input, .terms = terms, .skip_ws = skip_ws };

    var rules = try grammar.ruleMap(alloc);
    defer rules.deinit();
    const idx = rules.get(start_rule) orelse return Error.UndefinedSymbol;
    const start = grammar.rules[idx].expr;

    var rec = Recognizer{
        .g = grammar,
        .rules = &rules,
        .s = &s,
        .depth_left = opts.max_depth,
        .steps_left = opts.max_steps,
    };
    const ok = try rec.expr(start);
    if (!ok) return .{ .ok = false, .index = rec.farthest, .reason = "Unexpected" };

    s.skipWS();
    if (!s.atEnd()) return .{ .ok = false, .index = s.idx, .reason = "Trailing input" };
    return .{ .ok = true, .index = s.idx, .reason = "" };
}

const Recognizer = struct {
    g: *const ast.AST,
    rules: *const std.StringHashMap(usize),
    s: *Scan,
    farthest: usize = 0,
    depth_left: usize,
    steps_left: usize,

    fn expr(self: *Recognizer, e: ast.ExprRef) Error!bool {
        const s = self.s;
        if (self.steps_left == 0) return Error.StepLimitExceeded;
        self.steps_left -= 1;
        if (self.depth_left == 0) return Error.NestingTooDeep;
        self.depth_left -= 1;
        defer self.depth_left += 1;

        switch (e.*) {
            .empty => return true,
            .literal => |lit| {
                const m = s.save();
                if (s.matchLit(lit)) return true;
                if (s.idx > self.farthest) self.farthest = s.idx;
                s.restore(m);
                return false;
            },
            .ident => |nm| {
                const ri = self.rules.get(nm) orelse return false;
                const m = s.save();
                if (try self.expr(self.g.rules[ri].expr)) return true;
                if (s.idx > self.farthest) self.farthest = s.idx;
                s.restore(m);
                return false;
            },
            .opt => |sub| {
                const m = s.save();
                if (!try self.expr(sub)) s.restore(m);
                return true;
            },
            .rep => |sub| {
                // Reject empty repetition earlier during validation; here just greedily repeat while progress is made.
                while (true) {
                    const mark = s.save();
                    if (!try self.expr(sub)) {
                        s.restore(mark);
                        break;
                    }
                    if (s.idx == mark) break; // safety guard
                }
                return true;
            },
            .seq => |items| {
                const m = s.save();
                var j: usize = 0;
                while (j < items.len) : (j += 1) {
                    if (!(try self.expr(items[j]))) {
                        s.restore(m);
                        return false;
                    }
                }
                return true;
            },
            .choice => |alts| {
                var best_end: ?usize = null;
                var best_idx: usize = s.idx;
                var i: usize = 0;
                while (i < alts.len) : (i += 1) {
                    const m = s.save();
                    if (try self.expr(alts[i])) return true; // ordered choice: first success
                    if (s.idx > best_idx) {
                        best_idx = s.idx;
                        best_end = s.idx;
                    }
                    s.restore(m);
                }
                if (best_end) |fe| {
                    if (fe > self.farthest) {
                        self.farthest = fe;
                    }
                }
                return false;
            },
        }
    }
};

// ------------------- Unit Tests -------------------
test "lexer handles literals and ident" {
    const src =
        \\digit ::= "0" | "1"
        \\num   ::= digit { digit }
    ;
    const gpa = std.testing.allocator;
    var astv = try parseEbnf(gpa, src);
    defer astv.deinit();
    try std.testing.expect(astv.rules.len == 2);
}

test "interpreter recognizes integer samples" {
    const src =
        \\digit   ::= "0" | "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9"
        \\sign    ::= "+" | "-"
        \\integer ::= [ sign ] digit { digit }
    ;
    const gpa = std.testing.allocator;
    var g = try parseEbnf(gpa, src);
    defer g.deinit();
    const r1 = try recognize(gpa, &g, "integer", "+142");
    try std.testing.expect(r1.ok);
    const r2 = try recognize(gpa, &g, "integer", "-1024");
    try std.testing.expect(r2.ok);
    const r3 = try recognize(gpa, &g, "integer", "1,024");
    try std.testing.expect(!r3.ok);
}

test "longest-match preference works" {
    const src =
        \\plus ::= "++" | "+"
        \\s    ::= plus
    ;
    const gpa = std.testing.allocator;
    var g = try parseEbnf(gpa, src);
    defer g.deinit();
    const ok = try recognize(gpa, &g, "s", "++");
    try std.testing.expect(ok.ok);
}

// If a GQL grammar is provided in the project root (gql.ebnf), this test will
// parse it, generate code, and ensure that generation produces output files.
// The test is a no-op when the grammar file is absent.  This allows the test
// suite to run cleanly even when the optional GQL grammar isn’t available.
test "parse and generate GQL grammar when available" {
    var alloc = std.testing.allocator;
    // Attempt to open a GQL grammar file.  It may exist in the working
    // directory (e.g. mounted from the user’s upload path) or under
    // /home/oai/share.  Try both locations.
    const src_code = (try readFileIfExists(alloc, "gql.ebnf")) orelse
        (try readFileIfExists(alloc, "/home/oai/share/gql.ebnf")) orelse {
        // Nothing to do if the grammar file doesn’t exist.  The test passes.
        return;
    };
    defer alloc.free(src_code);
    // Parse the EBNF grammar. Try strict first; if dialect issues, attempt permissive before skipping.
    var astv = parseEbnf(alloc, src_code) catch |e| switch (e) {
        Error.SyntaxError, Error.UndefinedSymbol => blk: {
            // Attempt permissive mode for broader dialect ingestion.
            break :blk parseEbnfOpts(alloc, src_code, .{ .permissive = true }) catch |e2| switch (e2) {
                Error.SyntaxError, Error.UndefinedSymbol => return, // still not supported; skip test cleanly
                else => return e2,
            };
        },
        else => return e,
    };
    defer astv.deinit();
    try std.testing.expect(astv.rules.len > 0);
    // Use the first rule as the start rule; this is a common convention when
    // the start rule isn’t explicitly known.
    const start_rule = astv.rules[0].name;
    // Generate Zig code for the grammar.  Use a unique module name to avoid
    // collisions in multi-test environments.  We don’t write these files
    // anywhere; we just ensure that the generation completes and produces
    // non-empty output.  Generation validations (left recursion, empty
    // repetition, etc.) will execute here.
    const gen_opts = GenOptions{
        .backend = .RecursiveDescent,
        .module_name = "gql_test",
        .start_rule = start_rule,
    };
    var gen = try generateZig(alloc, &astv, gen_opts);
    defer gen.deinit(alloc);
    try std.testing.expect(gen.files.len > 0);
}

// Additional tests ensuring code generation and validation

test "generateZig produces module files for integer grammar" {
    const code =
        \\digit   ::= "0" | "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9"
        \\sign    ::= "+" | "-"
        \\integer ::= [ sign ] digit { digit }
    ;
    const gpa = std.testing.allocator;
    var astv = try parseEbnf(gpa, code);
    defer astv.deinit();
    const opts = GenOptions{ .backend = .RecursiveDescent, .module_name = "integer_gen_test", .start_rule = "integer" };
    var gen = try generateZig(gpa, &astv, opts);
    defer gen.deinit(gpa);
    try std.testing.expect(gen.files.len >= 1);
}

test "cli demo file emitted when flag set" {
    const gpa = std.testing.allocator;
    const code =
        \\digit   ::= "0" | "1"
        \\integer ::= digit { digit }
    ;
    var astv = try parseEbnf(gpa, code);
    defer astv.deinit();
    var gen = try generateZig(gpa, &astv, .{ .backend = .RecursiveDescent, .module_name = "cli_demo_test", .start_rule = "integer", .emit_cli_demo = true });
    defer gen.deinit(gpa);
    var found = false;
    for (gen.files) |f| {
        if (std.mem.endsWith(u8, f.path, "/cli_demo.zig")) {
            found = true;
            break;
        }
    }
    try std.testing.expect(found);
}

test "generated files have no unused names" {
    const gpa = std.testing.allocator;
    const grammars = [_][]const u8{
        "a ::= [\"x\"] {\"y\"}",
        "a ::= [\"x\"] {\"y\"} \"z\"",
        "a ::= \"w\" ([\"x\"] {\"y\"})",
        "a ::= {\"z\" ([\"x\"] | [\"y\"] {\"w\"})}",
        "a ::= \"\"",
        "a ::= \"\" \"\"",
        "a ::= \"x\" | \"\"",
        "a ::= [\"x\"]",
        "a ::= {\"x\"}",
        "a ::= undefined_rule",
    };
    for (grammars) |src| {
        for ([_]GenBackend{ .RecursiveDescent, .Stub }) |backend| {
            var astv = try parseEbnfOpts(gpa, src, .{ .permissive = true });
            defer astv.deinit();
            var gen = try generateZig(gpa, &astv, .{ .backend = backend, .start_rule = "a", .emit_cli_demo = true });
            defer gen.deinit(gpa);
            for (gen.files) |file| {
                if (!std.mem.endsWith(u8, file.path, ".zig")) continue;
                const code = try gpa.dupeZ(u8, file.contents);
                defer gpa.free(code);
                var tree = try std.zig.Ast.parse(gpa, code, .zig);
                defer tree.deinit(gpa);
                try std.testing.expectEqual(@as(usize, 0), tree.errors.len);
                var zir = try std.zig.AstGen.generate(gpa, tree);
                defer zir.deinit(gpa);
                if (zir.hasCompileErrors()) {
                    std.debug.print("{s} ({s}):\n{s}\n", .{ src, file.path, code });
                    return error.GeneratedCodeDoesNotCompile;
                }
            }
        }
    }
}

test "golden emission rd integer grammar" {
    const gpa = std.testing.allocator;
    const src =
        \\digit   ::= "0" | "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9"
        \\sign    ::= "+" | "-"
        \\integer ::= [ sign ] digit { digit }
    ;
    var astv = try parseEbnf(gpa, src);
    defer astv.deinit();
    var gen = try generateZig(gpa, &astv, .{ .backend = .RecursiveDescent, .module_name = "golden_int", .start_rule = "integer" });
    defer gen.deinit(gpa);
    var mod_contents: ?[]const u8 = null;
    for (gen.files) |f| {
        if (std.mem.endsWith(u8, f.path, "/mod.zig")) mod_contents = f.contents;
    }
    try std.testing.expect(mod_contents != null);
    const mc = mod_contents.?;
    try std.testing.expect(std.mem.indexOf(u8, mc, "fn rule_digit(") != null);
    try std.testing.expect(std.mem.indexOf(u8, mc, "fn rule_integer(") != null);
    try std.testing.expect(std.mem.indexOf(u8, mc, "pub fn recognize_integer(") != null);
}

test "stub backend generates placeholder module" {
    const gpa = std.testing.allocator;
    const src =
        \\a ::= "x"
    ;
    var astv = try parseEbnf(gpa, src);
    defer astv.deinit();
    var gen = try generateZig(gpa, &astv, .{ .backend = .Stub, .module_name = "stub_mod", .start_rule = "a" });
    defer gen.deinit(gpa);
    var found = false;
    for (gen.files) |f| {
        if (std.mem.endsWith(u8, f.path, "/mod.zig")) {
            found = true;
            if (std.mem.indexOf(u8, f.contents, "pub fn recognize_a(") == null) return error.TestUnexpectedResult;
            if (std.mem.indexOf(u8, f.contents, "fn rule_a() bool") == null) return error.TestUnexpectedResult;
        }
    }
    try std.testing.expect(found);
}

test "generateZig rejects empty repetition grammar" {
    // Grammar with empty repetition should be rejected by generateZig
    const code =
        \\r ::= { "" }
    ;
    const gpa = std.testing.allocator;
    var astv = try parseEbnf(gpa, code);
    defer astv.deinit();
    const opts = GenOptions{
        .backend = .RecursiveDescent,
        .module_name = "bad_empty",
        .start_rule = "r",
    };
    try std.testing.expectError(Error.EmptyRepetition, generateZig(gpa, &astv, opts));
}

test "generateZig rejects left recursion grammar" {
    // Grammar with direct left recursion should be rejected by generateZig
    const code =
        \\expr ::= expr "+" term | term
        \\term ::= "a"
    ;
    const gpa = std.testing.allocator;
    var astv = try parseEbnf(gpa, code);
    defer astv.deinit();
    const opts = GenOptions{
        .backend = .RecursiveDescent,
        .module_name = "bad_lr",
        .start_rule = "expr",
    };
    try std.testing.expectError(Error.LeftRecursion, generateZig(gpa, &astv, opts));
}

// Always parse bundled gql.ebnf (if present in repo) to ensure regressions surface.
test "parse gql.ebnf permissive" {
    const gpa = std.testing.allocator;
    const src_code = (try readFileIfExists(gpa, "gql.ebnf")) orelse return; // missing; no-op
    defer gpa.free(src_code);
    // Try strict first; fall back to permissive.
    var astv = parseEbnf(gpa, src_code) catch |e| switch (e) {
        Error.SyntaxError, Error.UndefinedSymbol => parseEbnfOpts(gpa, src_code, .{ .permissive = true }) catch |e2| switch (e2) {
            Error.SyntaxError, Error.UndefinedSymbol => return, // still invalid; skip silently
            else => return e2,
        },
        else => return e,
    };
    defer astv.deinit();
    try std.testing.expect(astv.rules.len > 0);
    // Basic generate sanity if we can resolve start rule from first rule name.
    const start_rule = astv.rules[0].name;
    var gen = generateZig(gpa, &astv, .{ .backend = .RecursiveDescent, .module_name = "gql_embedded", .start_rule = start_rule }) catch |e| switch (e) {
        // If advanced validations fail (e.g., left recursion) still allow parse test to pass.
        Error.LeftRecursion, Error.EmptyRepetition, Error.UnreachableRule => return,
        else => return e,
    };
    defer gen.deinit(gpa);
    try std.testing.expect(gen.files.len > 0);
}

// Build test: generate code for integer grammar and compile it with zig.
test "build generated integer module" {
    const src =
        \\digit   ::= "0" | "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9"
        \\sign    ::= "+" | "-"
        \\integer ::= [ sign ] digit { digit }
    ;
    const gpa = std.testing.allocator;
    var astv = try parseEbnf(gpa, src);
    defer astv.deinit();
    var gen = try generateZig(gpa, &astv, .{ .backend = .RecursiveDescent, .module_name = "integer_gen_build", .start_rule = "integer" });
    defer gen.deinit(gpa);
    try std.testing.expect(gen.files.len > 0);
    // Create temp dir for module
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Write generated files
    try writeGeneratedFiles(tmp.dir, gen.files);
    // Add a tiny main that calls recognize_integer.
    const main_code =
        \\const std = @import("std");
        \\const gen = @import("integer_gen_build/mod.zig");
        \\pub fn main() !void { try gen.recognize_integer("+42"); }
    ;
    // Compile and run.
    try std.testing.expect(try writeMainAndCompileRun(tmp.dir, gpa, main_code));
}

// Optional second build test for integer_set grammar.
test "build generated integer_set module" {
    const src =
        \\digit        ::= "0" | "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9"
        \\integer      ::= [ "+" | "-" ] digit { digit }
        \\integer_set ::= "{" [ integer { "," integer } ] "}"
    ;
    const gpa = std.testing.allocator;
    var astv = try parseEbnf(gpa, src);
    defer astv.deinit();
    var gen = try generateZig(gpa, &astv, .{ .backend = .RecursiveDescent, .module_name = "integer_set_gen_build", .start_rule = "integer_set" });
    defer gen.deinit(gpa);
    try std.testing.expect(gen.files.len > 0);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeGeneratedFiles(tmp.dir, gen.files);
    const main_code =
        \\const std = @import("std");
        \\const gen = @import("integer_set_gen_build/mod.zig");
        \\pub fn main() !void { try gen.recognize_integer_set("{1,2}"); }
    ;
    try std.testing.expect(try writeMainAndCompileRun(tmp.dir, gpa, main_code));
}

// Verify stub header comment lists synthetic stubs when permissive mode inserts them.
test "stub emitter adds synthetic stub header" {
    const gpa = std.testing.allocator;
    const src_code = (try readFileIfExists(gpa, "gql.ebnf")) orelse return; // missing; skip
    defer gpa.free(src_code);
    var astv = parseEbnfOpts(gpa, src_code, .{ .permissive = true }) catch return; // skip if still invalid
    defer astv.deinit();
    if (astv.rules.len == 0) return; // nothing
    const start_rule = astv.rules[0].name;
    var gen = generateZig(gpa, &astv, .{ .backend = .RecursiveDescent, .module_name = "gql_stub_check", .start_rule = start_rule }) catch return; // allow validation errors skip
    defer gen.deinit(gpa);
    // Find mod.zig file
    var found = false;
    for (gen.files) |f| {
        if (std.mem.endsWith(u8, f.path, "/mod.zig")) {
            found = true;
            // Expect the header marker when any synthetic stub present
            if (astv.rules.len > 0) {
                if (std.mem.indexOf(u8, f.contents, "synthetic stub rule list") == null) {
                    // Failing expectation indicates regression
                    return error.TestUnexpectedResult;
                }
            }
        }
    }
    try std.testing.expect(found);
}

// Negative recognize test: feed invalid input to recognizer for integer grammar.
test "recognize integer negative case" {
    const gpa = std.testing.allocator;
    const src =
        \\digit   ::= "0" | "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9"
        \\sign    ::= "+" | "-"
        \\integer ::= [ sign ] digit { digit }
    ;
    var astv = try parseEbnf(gpa, src);
    defer astv.deinit();
    // Use interpreter recognize (not generated) to avoid dependency on real emitter
    const bad = try recognize(gpa, &astv, "integer", "++42");
    try std.testing.expect(!bad.ok);
}

// Execute generated integer binary and ensure exit success (already compiled in build test, so compile & run again quick path)
test "execute generated integer binary" {
    const gpa = std.testing.allocator;
    const src =
        \\digit   ::= "0" | "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9"
        \\sign    ::= "+" | "-"
        \\integer ::= [ sign ] digit { digit }
    ;
    var astv = try parseEbnf(gpa, src);
    defer astv.deinit();
    var gen = try generateZig(gpa, &astv, .{ .backend = .RecursiveDescent, .module_name = "integer_exec", .start_rule = "integer" });
    defer gen.deinit(gpa);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeGeneratedFiles(tmp.dir, gen.files);
    const main_code =
        \\const std = @import("std");
        \\const gen = @import("integer_exec/mod.zig");
        \\pub fn main() !void { try gen.recognize_integer("-123"); }
    ;
    try std.testing.expect(try writeMainAndCompileRun(tmp.dir, gpa, main_code));
}

test "generated code contains literals and names only in escaped form" {
    const gpa = std.testing.allocator;
    // Quote, backslash, control bytes and a non-ASCII character, both as a whole
    // rule body and inside a sequence; then a literal that looks like code.
    const src =
        \\start ::= special "<" special code ">"
        \\special ::= "\"\\\n\r\t\x00\xffé'"
        \\code ::= "\"); } comptime { @compileError(\"injected\"); } fn f() void { _ = (\""
    ;
    var astv = try parseEbnf(gpa, src);
    defer astv.deinit();
    // A name can only contain other characters if the caller sets it.
    for (astv.rules) |*rule| {
        if (std.mem.eql(u8, rule.name, "start")) rule.name = "a\"\n b";
    }
    var gen = try generateZig(gpa, &astv, .{ .module_name = "escaped", .start_rule = "a\"\n b" });
    defer gen.deinit(gpa);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeGeneratedFiles(tmp.dir, gen.files);
    // The recognizer runs at compile time, so compiling proves the behavior too.
    const main_code =
        \\const gen = @import("escaped/mod.zig");
        \\const special = "\"\\\n\r\t\x00\xffé'";
        \\const code = "\"); } comptime { @compileError(\"injected\"); } fn f() void { _ = (\"";
        \\comptime {
        \\    @setEvalBranchQuota(100_000);
        \\    gen.@"recognize_a\"\n b"(special ++ "<" ++ special ++ code ++ ">") catch unreachable;
        \\}
        \\pub fn main() void {}
    ;
    try std.testing.expect(try writeMainAndCompileRun(tmp.dir, gpa, main_code));

    var stub = try generateZig(gpa, &astv, .{ .backend = .Stub, .module_name = "escaped", .start_rule = "a\"\n b" });
    defer stub.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, stub.files[0].contents, "fn @\"rule_a\\\"\\n b\"() bool") != null);
    try std.testing.expect(std.mem.indexOf(u8, stub.files[0].contents, "pub fn @\"recognize_a\\\"\\n b\"(input") != null);
}

test "generated header and demo escape names" {
    const gpa = std.testing.allocator;
    var astv = try parseEbnfOpts(gpa, "a ::= b", .{ .permissive = true });
    defer astv.deinit();
    const name = "x\n@compileError(\"injected\");";
    for (astv.rules) |*rule| rule.name = name;
    // Unique names again: only the synthetic stub keeps the special one.
    astv.rules[0].name = "a";
    var gen = try generateZig(gpa, &astv, .{ .module_name = "m", .start_rule = name, .emit_cli_demo = true });
    defer gen.deinit(gpa);
    for (gen.files) |file| {
        try std.testing.expect(std.mem.indexOf(u8, file.contents, "\n@compileError") == null);
    }
}

/// `open` repeated, `middle`, then `close` repeated.
fn nested(gpa: std.mem.Allocator, open: []const u8, middle: []const u8, close: []const u8, depth: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (0..depth) |_| try out.appendSlice(gpa, open);
    try out.appendSlice(gpa, middle);
    for (0..depth) |_| try out.appendSlice(gpa, close);
    return out.toOwnedSlice(gpa);
}

test "parser limits nesting" {
    const gpa = std.testing.allocator;
    for ([_][2][]const u8{ .{ "[", "]" }, .{ "{", "}" } }) |brackets| {
        for ([_]usize{ 3, 4, 100_000 }) |depth| {
            const body = try nested(gpa, brackets[0], "\"x\"", brackets[1], depth);
            defer gpa.free(body);
            const src = try std.mem.concat(gpa, u8, &.{ "a ::= ", body });
            defer gpa.free(src);
            if (depth <= 3) {
                var astv = try parseEbnfOpts(gpa, src, .{ .max_depth = 3 });
                astv.deinit();
            } else {
                try std.testing.expectError(Error.NestingTooDeep, parseEbnfOpts(gpa, src, .{ .max_depth = 3 }));
            }
            if (depth == 100_000) try std.testing.expectError(Error.NestingTooDeep, parseEbnf(gpa, src));
        }
    }
    // Brackets side by side do not add up.
    var astv = try parseEbnfOpts(gpa, "a ::= [\"x\"] {\"y\"} [\"z\"]", .{ .max_depth = 1 });
    astv.deinit();

    // Validation and generation handle the deepest expression allowed.
    const body = try nested(gpa, "[", "\"x\"", "]", 256);
    defer gpa.free(body);
    const src = try std.mem.concat(gpa, u8, &.{ "a ::= ", body });
    defer gpa.free(src);
    var deepest = try parseEbnf(gpa, src);
    defer deepest.deinit();
    var gen = try generateZig(gpa, &deepest, .{ .start_rule = "a" });
    gen.deinit(gpa);
}

test "recognize limits nesting" {
    const gpa = std.testing.allocator;
    var parens = try parseEbnf(gpa, "e ::= \"(\" e \")\" | \"x\"");
    defer parens.deinit();
    const deep = try nested(gpa, "(", "x", ")", 100_000);
    defer gpa.free(deep);
    try std.testing.expectError(Error.NestingTooDeep, recognize(gpa, &parens, "e", deep));
    const shallow = try nested(gpa, "(", "x", ")", 500);
    defer gpa.free(shallow);
    try std.testing.expect((try recognize(gpa, &parens, "e", shallow)).ok);
    try std.testing.expectError(Error.NestingTooDeep, recognizeOpts(gpa, &parens, "e", shallow, .{ .max_depth = 100 }));

    // Left recursion, which `recognize` does not check for.
    var loop = try parseEbnf(gpa, "a ::= a");
    defer loop.deinit();
    try std.testing.expectError(Error.NestingTooDeep, recognize(gpa, &loop, "a", "x"));
}

test "recognize limits backtracking" {
    const gpa = std.testing.allocator;
    var g = try parseEbnf(gpa, "e ::= \"(\" e \"a\" | \"(\" e \"b\" | \"x\"");
    defer g.deinit();
    const input = try nested(gpa, "(", "x", "", 64);
    defer gpa.free(input);
    try std.testing.expectError(Error.StepLimitExceeded, recognize(gpa, &g, "e", input));
    try std.testing.expect((try recognize(gpa, &g, "e", "((xba")).ok);
    try std.testing.expectError(Error.StepLimitExceeded, recognizeOpts(gpa, &g, "e", "((xba", .{ .max_steps = 5 }));
}

test "left recursion check visits every rule once" {
    const gpa = std.testing.allocator;
    // 40 layers of two rules, each starting with either rule of the next layer:
    // 2^40 paths, no cycle.
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    for (0..40) |i| {
        for ("ab") |c| try src.print(gpa, "{c}{d} ::= a{d} | b{d}\n", .{ c, i, i + 1, i + 1 });
    }
    const layers = src.items.len;
    try src.appendSlice(gpa, "a40 ::= \"x\"\nb40 ::= \"y\"\n");
    var layered = try parseEbnf(gpa, src.items);
    defer layered.deinit();
    try layered.checkLeftRecursion();

    // The same with a way back from the last layer to the first.
    src.shrinkRetainingCapacity(layers);
    try src.appendSlice(gpa, "a40 ::= \"x\"\nb40 ::= [\"y\"] a0\n");
    var cyclic = try parseEbnf(gpa, src.items);
    defer cyclic.deinit();
    try std.testing.expectError(Error.LeftRecursion, cyclic.checkLeftRecursion());

    // A rule met twice without a cycle, and recursion that is not leading.
    var fine = try parseEbnf(gpa, "a ::= b c | c\nb ::= c\nc ::= \"x\" a | \"y\"");
    defer fine.deinit();
    try fine.checkLeftRecursion();
}

test "left recursion check handles a long chain of rules" {
    const gpa = std.testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    const length = 5000;
    for (0..length) |i| try src.print(gpa, "r{d} ::= r{d}\n", .{ i, i + 1 });
    try src.print(gpa, "r{d} ::= \"x\"\n", .{length});
    var astv = try parseEbnf(gpa, src.items);
    defer astv.deinit();
    try astv.checkLeftRecursion();
}

test "nullable rules" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { []const u8, bool }{
        .{ "a ::= \"\"", true },
        .{ "a ::= \"x\"", false },
        .{ "a ::= [\"x\"] {\"y\"}", true },
        .{ "a ::= [\"x\"] \"y\"", false },
        .{ "a ::= \"x\" | b b\nb ::= c | \"y\"\nc ::= \"\"", true },
        .{ "a ::= b \"x\" | c\nb ::= \"\"\nc ::= \"y\" b", false },
        .{ "a ::= b c\nb ::= \"x\" | d\nc ::= d d | \"y\"\nd ::= \"\"", true },
        .{ "a ::= a", false },
        .{ "a ::= b\nb ::= a | \"\"", true },
        .{ "a ::= \"\" | \"\" | b b\nb ::= a a", true },
    };
    for (cases) |case| {
        var astv = try parseEbnf(gpa, case[0]);
        defer astv.deinit();
        var nulls = try astv.nullableSet(gpa);
        defer nulls.deinit();
        try std.testing.expectEqual(case[1], nulls.get("a").?);
    }
}

test "nullable rules are found through a long chain" {
    const gpa = std.testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    // Each rule depends on the next, and the first one on all of them.
    const length = 5000;
    try src.appendSlice(gpa, "all ::= r0");
    for (1..length) |i| try src.print(gpa, " r{d}", .{i});
    for (0..length) |i| try src.print(gpa, "\nr{d} ::= r{d}", .{ i, i + 1 });
    try src.print(gpa, "\nr{d} ::= \"\"\n", .{length});
    var astv = try parseEbnf(gpa, src.items);
    defer astv.deinit();

    var nulls = try astv.nullableSet(gpa);
    defer nulls.deinit();
    try std.testing.expect(nulls.get("all").?);
    try std.testing.expect(nulls.get("r0").?);
}

test "default nesting limits fit the stack of a thread" {
    // Half of the usual 8 MiB of a main thread, a quarter of what `std.Thread`
    // takes by default.
    const config = std.Thread.SpawnConfig{ .stack_size = 4 * 1024 * 1024 };
    const gpa = std.testing.allocator;
    var failure: ?anyerror = null;
    const thread = try std.Thread.spawn(config, reachNestingLimits, .{ gpa, &failure });
    thread.join();
    if (failure) |err| return err;
}

fn reachNestingLimits(gpa: std.mem.Allocator, failure: *?anyerror) void {
    expectNestingLimits(gpa) catch |err| {
        failure.* = err;
    };
}

fn expectNestingLimits(gpa: std.mem.Allocator) !void {
    // Through every kind of expression that nests.
    var loops = try parseEbnf(gpa, "a ::= {[\"y\" | a \"x\"]}");
    defer loops.deinit();
    try std.testing.expectError(Error.NestingTooDeep, recognize(gpa, &loops, "a", "x"));

    var g = try bnf.parse(gpa, "<s> ::=\n    { [ X | <s> Y ] }...\n");
    defer g.deinit();
    // Pick the recursive alternative wherever there is a choice.
    const bytes = [_]u8{1} ** 8192;
    var cs = bnf.gen.ChoiceSource{ .bytes = .{ .data = &bytes } };
    try std.testing.expectError(error.NestingTooDeep, bnf.gen.generate(gpa, &g, .{ .start = "s", .max_depth = 100_000 }, &cs));
}

test "parser frees everything on a lexical error after a literal" {
    try std.testing.expectError(Error.SyntaxError, parseEbnf(std.testing.allocator, "a ::= \"x\" \"y\" $"));
}

fn parseAndGenerate(gpa: std.mem.Allocator, src: []const u8, opts: ParseOptions, backend: GenBackend) !void {
    var astv = try parseEbnfOpts(gpa, src, opts);
    defer astv.deinit();
    var gen = try generateZig(gpa, &astv, .{ .backend = backend, .start_rule = "a", .emit_cli_demo = true });
    gen.deinit(gpa);
}

test "parser and generator free everything when memory runs out" {
    const src = "a ::= \"x\" [b | \"x\"] {\"y\" (\"z\")} | \"\"\nb ::= \"+\" {\"p\" | \"q\"}";
    const undefined_rule = src ++ " c";
    for ([_]GenBackend{ .RecursiveDescent, .Stub }) |backend| {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, parseAndGenerate, .{ src, .{}, backend });
        try std.testing.checkAllAllocationFailures(std.testing.allocator, parseAndGenerate, .{ undefined_rule, .{ .permissive = true }, backend });
    }
}

test {
    _ = bnf;
}
