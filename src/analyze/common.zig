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

pub fn is_test_path(path: []const u8) bool {
    if (std.mem.indexOf(u8, path, "test") != null) return true;
    if (std.mem.indexOf(u8, path, "__tests__") != null) return true;
    if (std.mem.endsWith(u8, path, ".test.ts") or std.mem.endsWith(u8, path, ".test.js")) return true;
    if (std.mem.endsWith(u8, path, ".spec.ts") or std.mem.endsWith(u8, path, ".spec.js")) return true;
    if (std.mem.endsWith(u8, path, "_test.py") or std.mem.endsWith(u8, path, "_test.go")) return true;
    return false;
}

pub fn analyze_noise(path: []const u8, symbol: []const u8, include_tests: bool) bool {
    if (!include_tests and is_test_path(path)) return true;
    if (std.mem.startsWith(u8, symbol, "_")) return true;
    if (std.mem.endsWith(u8, path, "types/resolvers.ts")) return true;
    if (std.mem.endsWith(u8, path, "types/prisma/index.ts")) return true;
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
    _ = path;
    _ = symbol;
    _ = consumers;
    // Placeholder for stale type noise detection
    return false;
}

pub const SectionResult = struct {
    title: []const u8,
    lines: []const []const u8,
    preface: ?[]const u8,
};

pub fn format_section(title: []const u8, lines: []const []const u8, preface: ?[]const u8) SectionResult {
    if (lines.len == 0) {
        const none_lines = &[_][]const u8{"(none)"};
        return .{ .title = title, .lines = none_lines, .preface = null };
    }
    return .{ .title = title, .lines = lines, .preface = preface };
}
