// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Parallel EBNF operations using thread-pool batch submission.
//!
//! Provides parallel processing for grammar validation and code generation.

const std = @import("std");
const build_options = @import("build_options");
const tp = if (build_options.enable_tp) @import("thread_pool") else struct {
    pub const ThreadPool = void;
    pub const TaskContext = void;
    pub const BatchTask = void;
    pub const WaitGroup = void;
};

var global_pool: if (build_options.enable_tp) ?tp.ThreadPool else void = if (build_options.enable_tp) null else {};
/// Only tests change this, to make the creation of the pool fail.
var pool_allocator: std.mem.Allocator = std.heap.page_allocator;
var pool_mutex: if (build_options.enable_tp) tp.sync.Mutex else void = if (build_options.enable_tp) .{} else {};

/// Panics if the pool cannot be created. The parallel operations of this module
/// do not: without a pool they run in the calling thread.
pub fn getPool() if (build_options.enable_tp) *tp.ThreadPool else void {
    if (!build_options.enable_tp) return;

    return availablePool() orelse @panic("thread-pool: init failed");
}

/// Like `getPool()`, but null if the pool cannot be created.
fn availablePool() ?*tp.ThreadPool {
    pool_mutex.lock();
    defer pool_mutex.unlock();

    if (global_pool == null) {
        global_pool = tp.ThreadPool.init(pool_allocator, .{}) catch return null;
    }
    return &global_pool.?;
}

pub fn deinitPool() void {
    if (!build_options.enable_tp) return;

    pool_mutex.lock();
    defer pool_mutex.unlock();

    if (global_pool) |*pool| {
        pool.deinit();
        global_pool = null;
    }
}

// ============================================================================
// Batch Execution
// ============================================================================

const MAX_CHUNKS = 64;

/// Run `process` on every chunk, on the pool as far as it takes them.
/// Without a pool, everything runs in the calling thread.
///
/// The pool may accept none or only the first part of a batch, and it drops
/// waiting tasks when it is cancelled. Whatever did not run there runs in the
/// calling thread, so on return every chunk has been processed exactly once.
fn runBatch(comptime Chunk: type, pool: ?*tp.ThreadPool, chunks: []Chunk) void {
    const Tracked = struct {
        chunk: *Chunk,
        done: bool = false,

        fn run(ctx_ptr: *anyopaque, _: *tp.TaskContext) void {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            self.chunk.process();
            self.done = true;
        }
    };
    std.debug.assert(chunks.len <= MAX_CHUNKS);
    var tracked: [MAX_CHUNKS]Tracked = undefined;
    var batch: [MAX_CHUNKS]tp.BatchTask = undefined;
    for (chunks, tracked[0..chunks.len], batch[0..chunks.len]) |*chunk, *t, *task| {
        t.* = .{ .chunk = chunk };
        task.* = .{ .task_fn = Tracked.run, .ctx = t };
    }

    if (pool) |p| {
        // Not `p.waitGroup()`, which asserts that the pool still runs.
        var wg: tp.WaitGroup = .{};
        // After an error the pool has taken no task.
        _ = p.submitBatch(batch[0..chunks.len], .{ .wait_group = &wg }) catch {};
        wg.wait();
    }

    for (tracked[0..chunks.len]) |*t| {
        if (!t.done) t.chunk.process();
    }
}

// ============================================================================
// Parallel Rule Processing
// ============================================================================

fn RuleChunk(comptime T: type) type {
    return struct {
        rules: []const T,
        results: []bool,
        valid_count: usize,
        validate_fn: *const fn (T) bool,

        fn process(chunk: *@This()) void {
            var count: usize = 0;
            for (chunk.rules, 0..) |rule, i| {
                chunk.results[i] = chunk.validate_fn(rule);
                if (chunk.results[i]) count += 1;
            }
            chunk.valid_count = count;
        }
    };
}

/// Process grammar rules in parallel (e.g., for validation)
pub fn parallelProcessRules(
    comptime T: type,
    rules: []const T,
    results: []bool,
    comptime validateFn: fn (T) bool,
) usize {
    std.debug.assert(rules.len == results.len);

    const THRESHOLD = 8;

    if (!build_options.enable_tp or rules.len < THRESHOLD) {
        var valid_count: usize = 0;
        for (rules, 0..) |rule, i| {
            results[i] = validateFn(rule);
            if (results[i]) valid_count += 1;
        }
        return valid_count;
    }

    const pool = availablePool();
    const chunk_size = @max(THRESHOLD, std.math.divCeil(usize, rules.len, MAX_CHUNKS) catch unreachable);

    var chunks: [MAX_CHUNKS]RuleChunk(T) = undefined;
    var n: usize = 0;
    var i: usize = 0;

    while (i < rules.len and n < MAX_CHUNKS) {
        const end = @min(i + chunk_size, rules.len);
        chunks[n] = .{
            .rules = rules[i..end],
            .results = results[i..end],
            .valid_count = 0,
            .validate_fn = &validateFn,
        };
        n += 1;
        i = end;
    }

    runBatch(RuleChunk(T), pool, chunks[0..n]);

    var total: usize = 0;
    for (chunks[0..n]) |chunk| total += chunk.valid_count;
    return total;
}

// ============================================================================
// Parallel Count
// ============================================================================

fn CountChunk(comptime T: type) type {
    return struct {
        items: []const T,
        count: usize,
        predicate_fn: *const fn (T) bool,

        fn process(chunk: *@This()) void {
            var c: usize = 0;
            for (chunk.items) |item| {
                if (chunk.predicate_fn(item)) c += 1;
            }
            chunk.count = c;
        }
    };
}

/// Parallel count of unique items
pub fn parallelCount(
    comptime T: type,
    items: []const T,
    comptime predicate: fn (T) bool,
) usize {
    const THRESHOLD = 64;

    if (!build_options.enable_tp or items.len < THRESHOLD) {
        var count: usize = 0;
        for (items) |item| {
            if (predicate(item)) count += 1;
        }
        return count;
    }

    const pool = availablePool();
    const chunk_size = @max(THRESHOLD, std.math.divCeil(usize, items.len, MAX_CHUNKS) catch unreachable);

    var chunks: [MAX_CHUNKS]CountChunk(T) = undefined;
    var n: usize = 0;
    var i: usize = 0;

    while (i < items.len and n < MAX_CHUNKS) {
        const end = @min(i + chunk_size, items.len);
        chunks[n] = .{
            .items = items[i..end],
            .count = 0,
            .predicate_fn = &predicate,
        };
        n += 1;
        i = end;
    }

    runBatch(CountChunk(T), pool, chunks[0..n]);

    var total: usize = 0;
    for (chunks[0..n]) |chunk| total += chunk.count;
    return total;
}

test "parallel count" {
    if (!build_options.enable_tp) return error.SkipZigTest;

    const items = [_]i32{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 };
    const count = parallelCount(i32, &items, struct {
        fn isEven(x: i32) bool {
            return @mod(x, 2) == 0;
        }
    }.isEven);
    try std.testing.expectEqual(@as(usize, 5), count);
}

fn acceptAll(_: usize) bool {
    return true;
}

fn expectAllProcessed(length: usize) !void {
    const items = try std.testing.allocator.alloc(usize, length);
    defer std.testing.allocator.free(items);
    @memset(items, 1);
    const results = try std.testing.allocator.alloc(bool, length);
    defer std.testing.allocator.free(results);
    @memset(results, false);
    try std.testing.expectEqual(length, parallelProcessRules(usize, items, results, acceptAll));
    for (results) |result| try std.testing.expect(result);
    try std.testing.expectEqual(length, parallelCount(usize, items, acceptAll));
}

test "parallel operations process all tail elements across chunk boundaries" {
    defer deinitPool();
    for ([_]usize{ 7, 8, 63, 64, 65, 511, 512, 513, 1000, 4097 }) |length| {
        try expectAllProcessed(length);
    }
}

test "parallel operations finish in the calling thread when the pool is shut down" {
    if (!build_options.enable_tp) return error.SkipZigTest;

    defer deinitPool();
    try getPool().shutdown(.drain, null);
    for ([_]usize{ 8, 64, 1000, 4097 }) |length| try expectAllProcessed(length);
}

test "parallel operations work without a pool" {
    if (!build_options.enable_tp) return error.SkipZigTest;

    deinitPool();
    pool_allocator = std.testing.failing_allocator;
    defer pool_allocator = std.heap.page_allocator;
    for ([_]usize{ 8, 64, 1000, 4097 }) |length| try expectAllProcessed(length);
    try std.testing.expect(global_pool == null);
}
