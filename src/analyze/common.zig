const std = @import("std");
const symbols = @import("../symbols.zig");

pub const DEFAULT_LIMIT: usize = 20;
pub const ANALYZE_MAX_SCAN_ROWS: usize = 10_000;

pub fn short_name(symbol: []const u8) []const u8 {
    if (symbols.is_module_symbol(symbol)) {
        return "(module)";
    }
    const leaf = symbols.extract_leaf_name(symbol);
    if (leaf.len > 0) {
        return leaf;
    }
    if (std.mem.endsWith(u8, symbol, "/")) {
        return "(module)";
    }
    const last_slash = std.mem.lastIndexOfScalar(u8, symbol, '/');
    const last = if (last_slash) |idx| symbol[idx + 1 ..] else symbol;
    if (last.len > 60) {
        return last[0..60];
    }
    return last;
}

pub const SYM_DEF_JOIN =
    \\    JOIN defn_enclosing_ranges sym_def ON sym_def.symbol_id = gs.id
    \\    JOIN documents def_d ON sym_def.document_id = def_d.id
;

pub fn section(title: []const u8, lines: []const []const u8, preface: ?[]const u8) SectionResult {
    if (lines.len == 0) {
        const none_lines = &[_][]const u8{"(none)"};
        return .{ .title = title, .lines = none_lines, .preface = null };
    }
    return .{ .title = title, .lines = lines, .preface = preface };
}

pub fn defaultPageSize(limit: usize) usize {
    return @max(limit, 50);
}

pub fn collectUntilLimit(
    allocator: std.mem.Allocator,
    limit: usize,
    comptime Row: type,
    ctx: anytype,
    fetchPage: *const fn (@TypeOf(ctx), usize, usize, *std.ArrayList(Row)) anyerror!void,
    accept: *const fn (@TypeOf(ctx), Row, std.mem.Allocator) anyerror!?[]const u8,
) ![]const []const u8 {
    return collectUntilLimitOpts(allocator, limit, Row, ctx, fetchPage, accept, null, ANALYZE_MAX_SCAN_ROWS);
}

pub fn collectUntilLimitOpts(
    allocator: std.mem.Allocator,
    limit: usize,
    comptime Row: type,
    ctx: anytype,
    fetchPage: *const fn (@TypeOf(ctx), usize, usize, *std.ArrayList(Row)) anyerror!void,
    accept: *const fn (@TypeOf(ctx), Row, std.mem.Allocator) anyerror!?[]const u8,
    page_size: ?usize,
    max_scan: usize,
) ![]const []const u8 {
    const batch = page_size orelse defaultPageSize(limit);
    var lines: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }

    var page_rows: std.ArrayList(Row) = .empty;
    defer page_rows.deinit(allocator);

    var offset: usize = 0;
    var scanned: usize = 0;
    while (lines.items.len < limit) {
        page_rows.clearRetainingCapacity();
        try fetchPage(ctx, batch, offset, &page_rows);
        if (page_rows.items.len == 0) break;
        for (page_rows.items) |row| {
            scanned += 1;
            if (scanned > max_scan) {
                return try lines.toOwnedSlice(allocator);
            }
            if (try accept(ctx, row, allocator)) |line| {
                try lines.append(allocator, line);
                if (lines.items.len >= limit) {
                    return try lines.toOwnedSlice(allocator);
                }
            }
        }
        if (page_rows.items.len < batch) break;
        offset += page_rows.items.len;
    }
    return try lines.toOwnedSlice(allocator);
}

pub fn collectFromProducer(
    allocator: std.mem.Allocator,
    limit: usize,
    ctx: anytype,
    produce: *const fn (@TypeOf(ctx), usize) anyerror![]const []const u8,
    accept: *const fn (@TypeOf(ctx), []const u8, std.mem.Allocator) anyerror!?[]const u8,
) ![]const []const u8 {
    return collectFromProducerOpts(allocator, limit, ctx, produce, accept, ANALYZE_MAX_SCAN_ROWS);
}

pub fn collectFromProducerOpts(
    allocator: std.mem.Allocator,
    limit: usize,
    ctx: anytype,
    produce: *const fn (@TypeOf(ctx), usize) anyerror![]const []const u8,
    accept: *const fn (@TypeOf(ctx), []const u8, std.mem.Allocator) anyerror!?[]const u8,
    max_scan: usize,
) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }

    var seen = std.StringHashMap(void).init(allocator);
    defer {
        var it = seen.keyIterator();
        while (it.next()) |key| allocator.free(key.*);
        seen.deinit();
    }

    var scanned: usize = 0;
    var fetch_cap: usize = limit;
    while (lines.items.len < limit and fetch_cap <= max_scan) {
        const candidates = try produce(ctx, fetch_cap);
        defer {
            for (candidates) |candidate| allocator.free(candidate);
            allocator.free(candidates);
        }
        if (candidates.len == 0) break;
        for (candidates) |candidate| {
            if (seen.contains(candidate)) {
                allocator.free(candidate);
                continue;
            }
            try seen.put(try allocator.dupe(u8, candidate), {});
            scanned += 1;
            if (scanned > max_scan) {
                return try lines.toOwnedSlice(allocator);
            }
            if (try accept(ctx, candidate, allocator)) |line| {
                try lines.append(allocator, line);
                if (lines.items.len >= limit) {
                    return try lines.toOwnedSlice(allocator);
                }
            }
        }
        if (candidates.len < fetch_cap) break;
        fetch_cap += limit;
    }
    return try lines.toOwnedSlice(allocator);
}

pub fn collectFromIterable(
    allocator: std.mem.Allocator,
    limit: usize,
    candidates: []const []const u8,
    ctx: anytype,
    accept: *const fn (@TypeOf(ctx), []const u8, std.mem.Allocator) anyerror!?[]const u8,
) ![]const []const u8 {
    return collectFromIterableOpts(allocator, limit, candidates, ctx, accept, ANALYZE_MAX_SCAN_ROWS);
}

pub fn collectFromIterableOpts(
    allocator: std.mem.Allocator,
    limit: usize,
    candidates: []const []const u8,
    ctx: anytype,
    accept: *const fn (@TypeOf(ctx), []const u8, std.mem.Allocator) anyerror!?[]const u8,
    max_scan: usize,
) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }

    var scanned: usize = 0;
    for (candidates) |candidate| {
        scanned += 1;
        if (scanned > max_scan) break;
        if (try accept(ctx, candidate, allocator)) |line| {
            try lines.append(allocator, line);
            if (lines.items.len >= limit) break;
        }
    }
    return try lines.toOwnedSlice(allocator);
}

pub fn is_test_path(path: []const u8) bool {
    var buf: [512]u8 = undefined;
    if (path.len > buf.len) return false;
    const lower = std.ascii.lowerString(&buf, path);

    if (std.mem.startsWith(u8, lower, "tests/") or std.mem.startsWith(u8, lower, "test/")) {
        return true;
    }
    if (std.mem.indexOf(u8, lower, "/tests/") != null or std.mem.indexOf(u8, lower, "/test/") != null or std.mem.indexOf(u8, lower, "/__tests__/") != null) {
        return true;
    }
    if (std.mem.indexOf(u8, lower, "/__fixtures__/") != null or std.mem.indexOf(u8, lower, "/__mocks__/") != null) {
        return true;
    }

    const slash = std.mem.lastIndexOfScalar(u8, lower, '/');
    const name = if (slash) |idx| lower[idx + 1 ..] else lower;

    if (std.mem.indexOf(u8, name, ".test.") != null or std.mem.indexOf(u8, name, ".spec.") != null or std.mem.indexOf(u8, name, ".mocha.") != null) {
        return true;
    }

    const dot = std.mem.lastIndexOfScalar(u8, name, '.');
    const stem = if (dot) |idx| name[0..idx] else name;
    if (std.mem.endsWith(u8, stem, "_test") or std.mem.endsWith(u8, stem, "_spec")) {
        return true;
    }
    if (std.mem.indexOf(u8, name, "test-fixture") != null or std.mem.indexOf(u8, name, "test_fixture") != null or std.mem.indexOf(u8, name, "test-mocks") != null) {
        return true;
    }
    if (std.mem.startsWith(u8, name, "test_") and std.mem.endsWith(u8, name, ".py")) {
        return true;
    }
    return std.mem.eql(u8, name, "conftest.py");
}

pub fn is_dynamic_loader_path(relative_path: []const u8) bool {
    var buf: [512]u8 = undefined;
    if (relative_path.len > buf.len) return false;
    const lower = std.ascii.lowerString(&buf, relative_path);
    return std.mem.indexOf(u8, lower, "/migrations/") != null;
}

pub fn is_main_entrypoint(relative_path: []const u8, symbol: []const u8) bool {
    if (!std.mem.eql(u8, short_name(symbol), "main")) {
        return false;
    }
    const path = relative_path;
    return std.mem.endsWith(u8, path, "__main__.py") or std.mem.endsWith(u8, path, "src/main.zig");
}

const analyze_dashboard_suffixes = [_][]const u8{
    "analyze/project.py",
    "analyze/file.py",
    "analyze/symbol.py",
    "analyze/project.zig",
    "analyze/file.zig",
    "analyze/symbol.zig",
};

pub fn is_analyze_dashboard_export(relative_path: []const u8, symbol: []const u8) bool {
    for (analyze_dashboard_suffixes) |suffix| {
        if (std.mem.endsWith(u8, relative_path, suffix)) {
            const name = short_name(symbol);
            return std.mem.indexOf(u8, symbol, "().") != null or std.mem.endsWith(u8, name, ")");
        }
    }
    return false;
}

pub fn analyze_noise(path: []const u8, symbol: []const u8, include_tests: bool) bool {
    if (!include_tests and is_test_path(path)) return true;
    const name = short_name(symbol);
    if (name.len > 0 and name[0] == '_') return true;
    if (is_main_entrypoint(path, symbol)) return true;
    if (is_dynamic_loader_path(path)) return true;
    if (std.mem.eql(u8, name, "<constructor>") or std.mem.eql(u8, name, "constructor")) return true;
    return is_analyze_dashboard_export(path, symbol);
}

pub fn file_pair_noise(file1: []const u8, file2: []const u8, include_tests: bool) bool {
    if (include_tests) return false;
    return is_test_path(file1) or is_test_path(file2);
}

pub fn cycle_path_noise(cycle_line: []const u8, include_tests: bool) bool {
    if (include_tests) return false;

    var iter = std.mem.splitSequence(u8, cycle_line, " <-> ");
    var has_parts = false;
    while (iter.next()) |part| {
        has_parts = true;
        const trimmed = std.mem.trim(u8, part, " \t");
        if (trimmed.len > 0 and is_test_path(trimmed)) {
            return true;
        }
    }

    if (!has_parts) {
        var iter2 = std.mem.splitSequence(u8, cycle_line, " -> ");
        while (iter2.next()) |part| {
            const trimmed = std.mem.trim(u8, part, " \t");
            if (trimmed.len > 0 and is_test_path(trimmed)) {
                return true;
            }
        }
    }

    return false;
}

pub fn stale_type_noise(path: []const u8, symbol: []const u8, consumers: usize) bool {
    if (is_component_props_type(symbol)) return true;
    if (consumers > 0) return false;
    const name = short_name(symbol);
    if (name.len == 0 or std.mem.eql(u8, name, "(module)")) return false;
    if (name[0] < 'A' or name[0] > 'Z') return false;
    return std.mem.endsWith(u8, path, "config.py") or std.mem.endsWith(u8, path, "scope.py") or std.mem.endsWith(u8, path, "analyze/targets.py");
}

fn is_component_props_type(symbol: []const u8) bool {
    const name = short_name(symbol);
    if (name.len == 0 or !std.mem.endsWith(u8, name, "Props")) return false;
    const tail = blk: {
        if (std.mem.lastIndexOf(u8, symbol, "/")) |i| break :blk symbol[i + 1 ..];
        break :blk symbol;
    };
    return std.mem.indexOf(u8, tail, "#") != null;
}

pub const SectionResult = struct {
    title: []const u8,
    lines: []const []const u8,
    preface: ?[]const u8,
};
