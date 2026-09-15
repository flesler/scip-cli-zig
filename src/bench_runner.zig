const std = @import("std");
const c = @import("c");
const sql = @import("sql.zig");
const project = @import("analyze/project.zig");
const hotspots = @import("analyze/hotspots.zig");
const cycles = @import("analyze/cycles.zig");
const dead_exports = @import("analyze/dead_exports.zig");
const queries = @import("queries.zig");
const sections = @import("analyze/sections.zig");
const analyze_db = @import("test_support/analyze_db.zig");

const BenchFn = *const fn (std.mem.Allocator, *sql.Db) anyerror!void;

fn nowNanos() i128 {
    var ts: c.struct_timespec = .{};
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(i128, ts.tv_sec) * std.time.ns_per_s + ts.tv_nsec;
}

fn benchQuery(name: []const u8, db: *sql.Db, allocator: std.mem.Allocator, fn_ptr: BenchFn) !void {
    const warmup = 1;
    const runs = 3;
    var i: usize = 0;
    while (i < warmup) : (i += 1) {
        fn_ptr(allocator, db) catch {};
    }
    var times: [3]f64 = undefined;
    i = 0;
    while (i < runs) : (i += 1) {
        const start = nowNanos();
        fn_ptr(allocator, db) catch {};
        times[i] = @as(f64, @floatFromInt(nowNanos() - start)) / 1_000_000.0;
    }
    std.mem.sort(f64, &times, {}, std.sort.asc(f64));
    const median = times[runs / 2];
    var buf: [64]u8 = undefined;
    const ms = std.fmt.bufPrint(&buf, "{d:.2}", .{median}) catch "0.00";
    std.debug.print("BENCH:{s}:{s}\n", .{ name, ms });
}

fn scaledBenchDb(allocator: std.mem.Allocator) !*sql.Db {
    var raw: ?*c.sqlite3 = null;
    if (c.sqlite3_open(":memory:", &raw) != c.SQLITE_OK) return error.SqliteOpenFailed;
    const handle = raw.?;
    _ = c.sqlite3_exec(handle, analyze_db.ANALYZE_SCHEMA, null, null, null);
    _ = c.sqlite3_exec(handle,
        \\CREATE INDEX IF NOT EXISTS idx_documents_path ON documents(relative_path);
        \\CREATE INDEX IF NOT EXISTS idx_mentions_symbol ON mentions(symbol_id, role);
        \\CREATE INDEX IF NOT EXISTS idx_mentions_chunk ON mentions(chunk_id);
        \\CREATE INDEX IF NOT EXISTS idx_der_symbol ON defn_enclosing_ranges(symbol_id);
        \\CREATE INDEX IF NOT EXISTS idx_der_document ON defn_enclosing_ranges(document_id);
        \\CREATE INDEX IF NOT EXISTS idx_chunks_document ON chunks(document_id);
    , null, null, null);

    var rng = std.Random.DefaultPrng.init(42);
    const random = rng.random();

    var doc_id: i64 = 1;
    var chunk_id: i64 = 1;
    var sym_id: i64 = 1;
    var der_id: i64 = 1;

    var all_files: std.ArrayList([]const u8) = .empty;
    defer {
        for (all_files.items) |p| allocator.free(p);
        all_files.deinit(allocator);
    }

    var file_sym_ids: std.StringHashMap(std.ArrayList(i64)) = .init(allocator);
    defer {
        var it = file_sym_ids.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.deinit(allocator);
        }
        file_sym_ids.deinit();
    }

    const insert_doc = "INSERT INTO documents (id, relative_path) VALUES (?, ?)";
    const insert_chunk = "INSERT INTO chunks (id, document_id, start_line, end_line) VALUES (?, ?, 0, 200)";
    const insert_sym = "INSERT INTO global_symbols (id, symbol, display_name) VALUES (?, ?, ?)";
    const insert_der = "INSERT INTO defn_enclosing_ranges (id, document_id, symbol_id, start_line, start_char, end_line, end_char) VALUES (?, ?, ?, 0, 0, 10, 0)";
    const insert_mention = "INSERT OR IGNORE INTO mentions (chunk_id, symbol_id, role) VALUES (?, ?, ?)";

    for (0..20) |mod| {
        for (0..50) |j| {
            const path = try std.fmt.allocPrint(allocator, "src/module{d:0>2}/file{d:0>3}.ts", .{ mod, j });
            try all_files.append(allocator, path);

            var stmt: ?*c.sqlite3_stmt = null;
            _ = c.sqlite3_prepare_v2(handle, insert_doc, -1, &stmt, null);
            _ = c.sqlite3_bind_int64(stmt.?, 1, doc_id);
            _ = c.sqlite3_bind_text(stmt.?, 2, path.ptr, @intCast(path.len), c.SQLITE_TRANSIENT);
            _ = c.sqlite3_step(stmt.?);
            _ = c.sqlite3_finalize(stmt);

            _ = c.sqlite3_prepare_v2(handle, insert_chunk, -1, &stmt, null);
            _ = c.sqlite3_bind_int64(stmt.?, 1, chunk_id);
            _ = c.sqlite3_bind_int64(stmt.?, 2, doc_id);
            _ = c.sqlite3_step(stmt.?);
            _ = c.sqlite3_finalize(stmt);

            var syms = std.ArrayList(i64).empty;
            for (0..10) |fi| {
                var symbol_buf: [256]u8 = undefined;
                const base = std.fs.path.basename(path);
                const symbol = try std.fmt.bufPrint(&symbol_buf, "scip-typescript npm test 1.0 {s}/`{s}`/func{d}().", .{ path, base, fi });
                var display_buf: [32]u8 = undefined;
                const display = try std.fmt.bufPrint(&display_buf, "func{d}", .{fi});

                _ = c.sqlite3_prepare_v2(handle, insert_sym, -1, &stmt, null);
                _ = c.sqlite3_bind_int64(stmt.?, 1, sym_id);
                _ = c.sqlite3_bind_text(stmt.?, 2, symbol.ptr, @intCast(symbol.len), c.SQLITE_TRANSIENT);
                _ = c.sqlite3_bind_text(stmt.?, 3, display.ptr, @intCast(display.len), c.SQLITE_TRANSIENT);
                _ = c.sqlite3_step(stmt.?);
                _ = c.sqlite3_finalize(stmt);

                _ = c.sqlite3_prepare_v2(handle, insert_der, -1, &stmt, null);
                _ = c.sqlite3_bind_int64(stmt.?, 1, der_id);
                _ = c.sqlite3_bind_int64(stmt.?, 2, doc_id);
                _ = c.sqlite3_bind_int64(stmt.?, 3, sym_id);
                _ = c.sqlite3_step(stmt.?);
                _ = c.sqlite3_finalize(stmt);

                _ = c.sqlite3_prepare_v2(handle, insert_mention, -1, &stmt, null);
                _ = c.sqlite3_bind_int64(stmt.?, 1, chunk_id);
                _ = c.sqlite3_bind_int64(stmt.?, 2, sym_id);
                _ = c.sqlite3_bind_int64(stmt.?, 3, 1);
                _ = c.sqlite3_step(stmt.?);
                _ = c.sqlite3_finalize(stmt);

                try syms.append(allocator, sym_id);
                sym_id += 1;
                der_id += 1;
            }
            try file_sym_ids.put(path, syms);
            doc_id += 1;
            chunk_id += 1;
        }
    }

    var hub_ids: [5]i64 = undefined;
    for (0..5) |hi| {
        const path = all_files.items[hi];
        var symbol_buf: [256]u8 = undefined;
        const base = std.fs.path.basename(path);
        const symbol = try std.fmt.bufPrint(&symbol_buf, "scip-typescript npm test 1.0 {s}/`{s}`/hubFunc{d}().", .{ path, base, hi });
        var display_buf: [32]u8 = undefined;
        const display = try std.fmt.bufPrint(&display_buf, "hubFunc{d}", .{hi});
        const hub_doc: i64 = @intCast(hi + 1);

        var stmt: ?*c.sqlite3_stmt = null;
        _ = c.sqlite3_prepare_v2(handle, insert_sym, -1, &stmt, null);
        _ = c.sqlite3_bind_int64(stmt.?, 1, sym_id);
        _ = c.sqlite3_bind_text(stmt.?, 2, symbol.ptr, @intCast(symbol.len), c.SQLITE_TRANSIENT);
        _ = c.sqlite3_bind_text(stmt.?, 3, display.ptr, @intCast(display.len), c.SQLITE_TRANSIENT);
        _ = c.sqlite3_step(stmt.?);
        _ = c.sqlite3_finalize(stmt);

        _ = c.sqlite3_prepare_v2(handle, insert_der, -1, &stmt, null);
        _ = c.sqlite3_bind_int64(stmt.?, 1, der_id);
        _ = c.sqlite3_bind_int64(stmt.?, 2, hub_doc);
        _ = c.sqlite3_bind_int64(stmt.?, 3, sym_id);
        _ = c.sqlite3_step(stmt.?);
        _ = c.sqlite3_finalize(stmt);

        hub_ids[hi] = sym_id;
        sym_id += 1;
        der_id += 1;
    }

    for (all_files.items, 0..) |path, file_idx| {
        if (file_sym_ids.get(path) == null) continue;
        const self_chunk: i64 = @intCast(file_idx + 1);
        const num_refs = 5 + random.intRangeAtMost(usize, 0, 10);
        var r: usize = 0;
        while (r < num_refs) : (r += 1) {
            const ref_file = all_files.items[random.intRangeAtMost(usize, 0, all_files.items.len - 1)];
            if (std.mem.eql(u8, ref_file, path)) continue;
            const ref_syms = file_sym_ids.get(ref_file) orelse continue;
            if (ref_syms.items.len == 0) continue;
            const ref_sym = ref_syms.items[random.intRangeAtMost(usize, 0, ref_syms.items.len - 1)];
            var stmt: ?*c.sqlite3_stmt = null;
            _ = c.sqlite3_prepare_v2(handle, insert_mention, -1, &stmt, null);
            _ = c.sqlite3_bind_int64(stmt.?, 1, self_chunk);
            _ = c.sqlite3_bind_int64(stmt.?, 2, ref_sym);
            _ = c.sqlite3_bind_int64(stmt.?, 3, 0);
            _ = c.sqlite3_step(stmt.?);
            _ = c.sqlite3_finalize(stmt);
        }
        if (random.float(f32) < 0.3) {
            var stmt: ?*c.sqlite3_stmt = null;
            const hub = hub_ids[random.intRangeAtMost(usize, 0, 4)];
            _ = c.sqlite3_prepare_v2(handle, insert_mention, -1, &stmt, null);
            _ = c.sqlite3_bind_int64(stmt.?, 1, self_chunk);
            _ = c.sqlite3_bind_int64(stmt.?, 2, hub);
            _ = c.sqlite3_bind_int64(stmt.?, 3, 0);
            _ = c.sqlite3_step(stmt.?);
            _ = c.sqlite3_finalize(stmt);
        }
    }

    const owned = try allocator.create(sql.Db);
    owned.* = .{ .handle = handle };
    return owned;
}

fn benchHotspots(allocator: std.mem.Allocator, db: *sql.Db) !void {
    const lines = try hotspots.run(allocator, db, 25, false, null);
    for (lines) |line| allocator.free(line);
    allocator.free(lines);
}

fn benchCycles(allocator: std.mem.Allocator, db: *sql.Db) !void {
    const lines = try cycles.run(allocator, db, 25, false, null);
    for (lines) |line| allocator.free(line);
    allocator.free(lines);
}

fn benchDeadExports(allocator: std.mem.Allocator, db: *sql.Db) !void {
    const lines = try dead_exports.run(allocator, db, 25, false, null);
    for (lines) |line| allocator.free(line);
    allocator.free(lines);
}

fn benchRunAll(allocator: std.mem.Allocator, db: *sql.Db) !void {
    var budget = sections.RowBudget.init(25);
    const rendered = try project.run_all(allocator, db, 25, false, null, null, &budget, null, null);
    sections.free_sections(allocator, rendered);
}

fn benchRunAllPerCheck(allocator: std.mem.Allocator, db: *sql.Db) !void {
    var budget = sections.RowBudget.init(40);
    const rendered = try project.run_all(allocator, db, 40, false, null, null, &budget, null, 5);
    sections.free_sections(allocator, rendered);
}

fn benchResolveSymbol(allocator: std.mem.Allocator, db: *sql.Db) !void {
    const rows = try queries.resolve_symbol(allocator, db, "func0", null, 10, null);
    for (rows) |row| {
        allocator.free(row.symbol);
        allocator.free(row.display_name);
    }
    allocator.free(rows);
}

pub fn main() !void {
    const allocator = std.heap.page_allocator;
    const db_ptr = try scaledBenchDb(allocator);
    defer {
        db_ptr.close();
        allocator.destroy(db_ptr);
    }
    db_ptr.configure_read_connection();

    try benchQuery("resolve_symbol_bare", db_ptr, allocator, benchResolveSymbol);
    try benchQuery("analyze_hotspots", db_ptr, allocator, benchHotspots);
    try benchQuery("analyze_cycles", db_ptr, allocator, benchCycles);
    try benchQuery("analyze_dead_exports", db_ptr, allocator, benchDeadExports);
    try benchQuery("analyze_run_all", db_ptr, allocator, benchRunAll);
    try benchQuery("analyze_run_all_per_check_limit", db_ptr, allocator, benchRunAllPerCheck);
}
