const std = @import("std");
const ast = @import("../ebnf/ast.zig");
const rd = @import("rd_emitter.zig");
const stub_backend = @import("stub_emitter.zig");

/// `prefix` and a rule name as one identifier of the generated code. Names from
/// the parser are plain identifiers, but callers can also pass any start rule or
/// build the AST themselves.
pub const Identifier = struct {
    prefix: []const u8,
    name: []const u8,

    pub fn format(self: Identifier, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const plain = for (self.name) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '_') break false;
        } else true;
        if (plain) return w.print("{s}{s}", .{ self.prefix, self.name });
        try w.print("@\"{s}{f}\"", .{ self.prefix, std.zig.fmtString(self.name) });
    }
};

pub fn ruleFn(name: []const u8) Identifier {
    return .{ .prefix = "rule_", .name = name };
}

pub fn recognizeFn(name: []const u8) Identifier {
    return .{ .prefix = "recognize_", .name = name };
}

pub const GenBackend = enum { RecursiveDescent, Stub };
pub const GenOptions = struct {
    backend: GenBackend = .RecursiveDescent,
    module_name: []const u8 = "generated",
    start_rule: []const u8,
    emit_cli_demo: bool = false,
};

pub const GeneratedFile = struct { path: []const u8, contents: []const u8 };
pub const Generated = struct {
    files: []const GeneratedFile,
    pub fn deinit(self: *Generated, alloc: std.mem.Allocator) void {
        for (self.files) |f| {
            alloc.free(f.path);
            alloc.free(f.contents);
        }
        alloc.free(self.files);
        self.* = undefined;
    }
};

pub fn emit(alloc: std.mem.Allocator, grammar: *const ast.AST, opts: GenOptions) !Generated {
    try grammar.ensureNoDuplicates();
    var has_stub = false;
    for (grammar.rules) |r| {
        if (r.span.line == 0) {
            has_stub = true;
            break;
        }
    }
    if (!has_stub) try grammar.ensureDefinedSymbols();
    try grammar.checkReachability(opts.start_rule);
    try grammar.checkEmptyRepetition();
    try grammar.checkLeftRecursion();

    // Gather synthetic stubs for header comment
    var stub_count: usize = 0;
    for (grammar.rules) |r| {
        if (r.span.line == 0) stub_count += 1;
    }

    // Shared stub header (used by stub or RD backend)
    var header_buf: std.ArrayList(u8) = .empty;
    defer header_buf.deinit(alloc);
    try header_buf.appendSlice(alloc, "// Generated parser module (zig-ebnfgen)\n");
    if (stub_count > 0) {
        try header_buf.print(alloc, "// NOTE: {d} synthetic stub rule(s) inserted (permissive mode).\n// synthetic stub rule list: ", .{stub_count});
        var first = true;
        for (grammar.rules) |r| {
            if (r.span.line == 0) {
                if (!first) try header_buf.appendSlice(alloc, ", ") else first = false;
                // Escaped, or a newline would end the comment.
                try header_buf.print(alloc, "{f}", .{std.zig.fmtString(r.name)});
            }
        }
        try header_buf.appendSlice(alloc, "\n");
    }
    const header = header_buf.items;
    const mod_code = switch (opts.backend) {
        .RecursiveDescent => try rd.emitRecursiveDescent(alloc, grammar, opts.start_rule, header),
        .Stub => try stub_backend.emitStub(alloc, grammar, opts.start_rule, header),
    };

    var files: std.ArrayList(GeneratedFile) = .empty;
    errdefer {
        for (files.items) |f| {
            alloc.free(f.path);
            alloc.free(f.contents);
        }
        files.deinit(alloc);
    }
    try appendFile(alloc, &files, opts.module_name, "mod.zig", mod_code);

    const readme = try std.fmt.allocPrint(
        alloc,
        "# {s}\n\nBackend: {s}\n\nSynthetic stub rules: {d}\n",
        .{ opts.module_name, @tagName(opts.backend), stub_count },
    );
    try appendFile(alloc, &files, opts.module_name, "README.generated.md", readme);

    if (opts.emit_cli_demo and opts.backend == .RecursiveDescent) {
        var demo_buf: std.ArrayList(u8) = .empty;
        defer demo_buf.deinit(alloc);
        try demo_buf.appendSlice(alloc, "const std = @import(\"std\");\nconst gen = @import(\"mod.zig\");\npub fn main(init: std.process.Init) !void {\n    const args = try init.minimal.args.toSlice(init.arena.allocator());\n    if (args.len < 2) { std.debug.print(\"usage: <prog> <input>\\n\", .{}); return; }\n    const input = args[1];\n    gen.");
        try demo_buf.print(alloc, "{f}", .{recognizeFn(opts.start_rule)});
        try demo_buf.appendSlice(alloc, "(input) catch |e| {\n        switch (e) {\n            error.Unexpected => std.debug.print(\"REJECT unexpected\\n\", .{}),\n            error.Trailing => std.debug.print(\"REJECT trailing\\n\", .{}),\n        }\n        std.process.exit(1);\n    };\n    std.debug.print(\"ACCEPT\\n\", .{});\n}\n");
        const demo_code = try demo_buf.toOwnedSlice(alloc);
        try appendFile(alloc, &files, opts.module_name, "cli_demo.zig", demo_code);
    }
    return Generated{ .files = try files.toOwnedSlice(alloc) };
}

/// Append `<module>/<name>`. Takes ownership of `contents`, also on error.
fn appendFile(
    alloc: std.mem.Allocator,
    files: *std.ArrayList(GeneratedFile),
    module_name: []const u8,
    name: []const u8,
    contents: []const u8,
) !void {
    errdefer alloc.free(contents);
    const path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ module_name, name });
    errdefer alloc.free(path);
    try files.append(alloc, .{ .path = path, .contents = contents });
}
