const std = @import("std");
const symbols = @import("../symbols.zig");

pub const DEFAULT_LIMIT: usize = 20;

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

pub fn is_test_path(path: []const u8) bool {
    if (std.mem.indexOf(u8, path, "tests/") != null or std.mem.indexOf(u8, path, "/tests/") != null) return true;
    if (std.mem.indexOf(u8, path, "test/") != null or std.mem.indexOf(u8, path, "/test/") != null) return true;
    if (std.mem.indexOf(u8, path, "__tests__") != null) return true;
    if (std.mem.indexOf(u8, path, ".test.") != null or std.mem.indexOf(u8, path, ".spec.") != null) return true;
    if (std.mem.endsWith(u8, path, "_test.py")) return true;
    return std.mem.endsWith(u8, path, "conftest.py");
}

pub fn file_pair_noise(file1: []const u8, file2: []const u8, include_tests: bool) bool {
    if (include_tests) return false;
    return is_test_path(file1) or is_test_path(file2);
}

pub fn is_generated_analyze_path(relative_path: []const u8) bool {
    const p = relative_path;
    if (std.mem.indexOf(u8, p, "/types/prisma/") != null) return true;
    return std.mem.endsWith(u8, p, "types/resolvers.ts");
}

pub fn analyze_noise(path: []const u8, symbol: []const u8, include_tests: bool) bool {
    if (!include_tests and is_test_path(path)) return true;
    if (is_generated_analyze_path(path)) return true;
    if (std.mem.startsWith(u8, symbol, "_")) return true;
    return false;
}

pub fn cycle_path_noise(cycle_line: []const u8, include_tests: bool) bool {
    if (include_tests) return false;

    // Split by " <-> " or " -> "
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
