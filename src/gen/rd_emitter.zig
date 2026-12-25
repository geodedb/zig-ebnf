const std = @import("std");
const ast = @import("../ebnf/ast.zig");
const emitter = @import("emitter.zig");
const fmtString = std.zig.fmtString;

// Small writer wrapper so we can pass (buffer, allocator) together to emit helpers.
const Writer = struct {
    buf: *std.ArrayList(u8),
    alloc: std.mem.Allocator,

    fn writeAll(self: *Writer, s: []const u8) !void {
        try self.buf.appendSlice(self.alloc, s);
    }

    fn print(self: *Writer, comptime fmt: []const u8, args: anytype) !void {
        try self.buf.print(self.alloc, fmt, args);
    }
};

pub fn emitRecursiveDescent(alloc: std.mem.Allocator, grammar: *const ast.AST, start_rule: []const u8, header: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    var w_state: Writer = .{ .buf = &buf, .alloc = alloc };
    const w = &w_state;
    try w.writeAll(header);
    try w.writeAll("const std = @import(\"std\");\n");
    try w.writeAll("pub const RecognizerError = error{Unexpected, Trailing};\n");
    try w.writeAll(
        "const Cursor = struct { buf: []const u8, idx: usize = 0, fn atEnd(self: *const Cursor) bool { return self.idx >= self.buf.len; } fn save(self: *const Cursor) usize { return self.idx; } fn restore(self: *Cursor, m: usize) void { self.idx = m; } };\n",
    );
    try w.writeAll(
        "fn matchLit(c: *Cursor, lit: []const u8) bool { if (c.idx + lit.len > c.buf.len) return false; if (!std.mem.eql(u8, c.buf[c.idx..c.idx+lit.len], lit)) return false; c.idx += lit.len; return true; }\n",
    );

    var inline_counter: usize = 0;
    for (grammar.rules) |r| {
        try w.print("fn {f}(c: *Cursor) bool ", .{emitter.ruleFn(r.name)});
        try w.writeAll("{\n");
        try emitRuleBody(w, r.expr, 1, &inline_counter);
        try w.writeAll("}\n\n");
    }
    // Final recognizer: avoid braces in format strings by splitting pieces
    try w.print("pub fn {f}(input: []const u8) !void ", .{emitter.recognizeFn(start_rule)});
    try w.writeAll("{ var c = Cursor{ .buf = input }; ");
    try w.print("if (!{f}(&c)) return RecognizerError.Unexpected; ", .{emitter.ruleFn(start_rule)});
    try w.writeAll("if (!c.atEnd()) return RecognizerError.Trailing; }\n");
    return buf.toOwnedSlice(alloc);
}
// Statement oriented emission (simpler & clearer for initial RD backend)
fn emitRuleBody(w: *Writer, e: ast.ExprRef, level: usize, counter: *usize) !void {
    switch (e.*) {
        .empty => {
            try indent(w, level);
            try w.writeAll("_ = c;\n");
            try indent(w, level);
            try w.writeAll("return true;\n");
        },
        .literal => |lit| {
            try indent(w, level);
            try w.print("return matchLit(c, \"{f}\");\n", .{fmtString(lit)});
        },
        .ident => |nm| {
            try indent(w, level);
            try w.print("return {f}(c);\n", .{emitter.ruleFn(nm)});
        },
        .seq => |items| try emitSeq(w, items, level, counter),
        .choice => |alts| try emitChoice(w, alts, level, counter),
        .opt => |sub| try emitOpt(w, sub, level, counter),
        .rep => |sub| try emitRep(w, sub, level, counter),
    }
}

fn indent(w: *Writer, level: usize) !void {
    var i: usize = 0;
    while (i < level) : (i += 1) try w.writeAll("    ");
}

fn emitSeq(w: *Writer, items: []ast.ExprRef, level: usize, counter: *usize) !void {
    if (items.len == 0) {
        try indent(w, level);
        try w.writeAll("return true;\n");
        return;
    }
    // Optional items restore the position themselves; an unused `m` would not compile.
    for (items) |it| switch (it.*) {
        .opt, .rep => {},
        else => {
            try indent(w, level);
            try w.writeAll("const m = c.save();\n");
            break;
        },
    };
    for (items) |it| switch (it.*) {
        .opt => |sub| try emitOptStmt(w, sub, level, counter),
        .rep => |sub| try emitRepStmt(w, sub, level, counter),
        else => {
            try indent(w, level);
            try w.writeAll("if (!");
            try emitInlineExpr(w, it, counter);
            try w.writeAll(") { c.restore(m); return false; }\n");
        },
    };
    try indent(w, level);
    try w.writeAll("return true;\n");
}

fn emitChoice(w: *Writer, alts: []ast.ExprRef, level: usize, counter: *usize) !void {
    for (alts) |alt| {
        try indent(w, level);
        try w.writeAll("{ const m2 = c.save(); if (\n");
        try indent(w, level + 1);
        try emitInlineExpr(w, alt, counter);
        try w.writeAll(") { return true; } c.restore(m2); }\n");
    }
    try indent(w, level);
    try w.writeAll("return false;\n");
}

fn emitOpt(w: *Writer, sub: ast.ExprRef, level: usize, counter: *usize) !void {
    try indent(w, level);
    try w.writeAll("{ const m = c.save(); if (!");
    try emitInlineExpr(w, sub, counter);
    try w.writeAll(") c.restore(m); } return true;\n");
}

fn emitRep(w: *Writer, sub: ast.ExprRef, level: usize, counter: *usize) !void {
    try indent(w, level);
    try w.writeAll("while (true) { const m = c.save(); if (!");
    try emitInlineExpr(w, sub, counter);
    try w.writeAll(") { c.restore(m); break; } } return true;\n");
}

fn emitOptStmt(w: *Writer, sub: ast.ExprRef, level: usize, counter: *usize) !void {
    try indent(w, level);
    try w.writeAll("{ const m1 = c.save(); if (!");
    try emitInlineExpr(w, sub, counter);
    try w.writeAll(") c.restore(m1); }\n");
}

fn emitRepStmt(w: *Writer, sub: ast.ExprRef, level: usize, counter: *usize) !void {
    try indent(w, level);
    try w.writeAll("while (true) { const m1 = c.save(); if (!");
    try emitInlineExpr(w, sub, counter);
    try w.writeAll(") { c.restore(m1); break; } }\n");
}

fn emitInlineExpr(w: *Writer, e: ast.ExprRef, counter: *usize) std.mem.Allocator.Error!void {
    switch (e.*) {
        .empty => try w.writeAll("true"),
        .literal => |lit| try w.print("matchLit(c, \"{f}\")", .{fmtString(lit)}),
        .ident => |nm| try w.print("{f}(c)", .{emitter.ruleFn(nm)}),
        .seq => |items| try inlineSeq(w, items, counter),
        .choice => |alts| try inlineChoice(w, alts, counter),
        .opt => |sub| try inlineOpt(w, sub, counter),
        .rep => |sub| try inlineRep(w, sub, counter),
    }
}

fn inlineSeq(w: *Writer, items: []ast.ExprRef, counter: *usize) std.mem.Allocator.Error!void {
    const id = counter.*;
    counter.* += 1;
    try w.writeAll("(blk");
    try w.print("{d}", .{id});
    try w.writeAll(": { const sv");
    try w.print("{d}", .{id});
    try w.writeAll(" = c.save();");
    for (items) |it| {
        try w.writeAll(" if (!");
        try emitInlineExpr(w, it, counter);
        try w.writeAll(") { c.restore(sv");
        try w.print("{d}", .{id});
        try w.writeAll("); break :blk");
        try w.print("{d}", .{id});
        try w.writeAll(" false; }");
    }
    try w.writeAll(" break :blk");
    try w.print("{d}", .{id});
    try w.writeAll(" true; })");
}

fn inlineChoice(w: *Writer, alts: []ast.ExprRef, counter: *usize) std.mem.Allocator.Error!void {
    const id = counter.*;
    counter.* += 1;
    try w.writeAll("(blk");
    try w.print("{d}", .{id});
    try w.writeAll(": { const sv");
    try w.print("{d}", .{id});
    try w.writeAll(" = c.save();");
    var i: usize = 0;
    while (i < alts.len) : (i += 1) {
        if (i > 0) {
            try w.writeAll(" c.restore(sv");
            try w.print("{d}", .{id});
            try w.writeAll(");");
        }
        try w.writeAll(" if (");
        try emitInlineExpr(w, alts[i], counter);
        try w.writeAll(") break :blk");
        try w.print("{d}", .{id});
        try w.writeAll(" true;");
    }
    try w.writeAll(" break :blk");
    try w.print("{d}", .{id});
    try w.writeAll(" false; })");
}

fn inlineOpt(w: *Writer, sub: ast.ExprRef, counter: *usize) std.mem.Allocator.Error!void {
    const id = counter.*;
    counter.* += 1;
    try w.writeAll("(blk");
    try w.print("{d}", .{id});
    try w.writeAll(": { const sv");
    try w.print("{d}", .{id});
    try w.writeAll(" = c.save(); if (!");
    try emitInlineExpr(w, sub, counter);
    try w.writeAll(") c.restore(sv");
    try w.print("{d}", .{id});
    try w.writeAll("); break :blk");
    try w.print("{d}", .{id});
    try w.writeAll(" true; })");
}

fn inlineRep(w: *Writer, sub: ast.ExprRef, counter: *usize) std.mem.Allocator.Error!void {
    const id = counter.*;
    counter.* += 1;
    try w.writeAll("(blk");
    try w.print("{d}", .{id});
    try w.writeAll(": { while (true) { const sv");
    try w.print("{d}", .{id});
    try w.writeAll(" = c.save(); if (!");
    try emitInlineExpr(w, sub, counter);
    try w.writeAll(") { c.restore(sv");
    try w.print("{d}", .{id});
    try w.writeAll("); break; } } break :blk");
    try w.print("{d}", .{id});
    try w.writeAll(" true; })");
}
