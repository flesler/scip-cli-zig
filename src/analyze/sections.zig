const std = @import("std");
const sql = @import("../sql.zig");
const live = @import("live.zig");

pub const Priority = enum {
    high,
    medium,
    low,

    pub fn parse(name: []const u8) !Priority {
        const key = std.ascii.allocLowerString(std.heap.page_allocator, name) catch return error.UnknownPriority;
        defer std.heap.page_allocator.free(key);
        if (std.mem.eql(u8, key, "high") or std.mem.eql(u8, key, "1") or std.mem.eql(u8, key, "h")) {
            return .high;
        }
        if (std.mem.eql(u8, key, "medium") or std.mem.eql(u8, key, "2") or std.mem.eql(u8, key, "m")) {
            return .medium;
        }
        if (std.mem.eql(u8, key, "low") or std.mem.eql(u8, key, "3") or std.mem.eql(u8, key, "l")) {
            return .low;
        }
        return error.UnknownPriority;
    }

    pub fn label(self: Priority) []const u8 {
        return switch (self) {
            .high => "high",
            .medium => "medium",
            .low => "low",
        };
    }
};

pub const CheckFn = *const fn (
    std.mem.Allocator,
    *sql.Db,
    usize,
    bool,
    ?[]const u8,
) anyerror![]const []const u8;

pub const Check = struct {
    key: []const u8,
    priority: Priority,
    title: []const u8,
    run: CheckFn,
    false_positive_preface: ?[]const u8 = null,

    pub fn labeled_title(self: Check, allocator: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(allocator, "[{s}] {s}", .{ self.priority.label(), self.title });
    }
};

pub const RenderedSection = struct {
    title: []const u8,
    lines: []const []const u8,
    preface: ?[]const u8,
};

pub const RowBudget = struct {
    remaining: usize,

    pub fn init(limit: usize) RowBudget {
        return .{ .remaining = limit };
    }

    pub fn exhausted(self: RowBudget) bool {
        return self.remaining <= 0;
    }
};

pub const TRUNCATION_LINE = "… truncated (raise --limit or --per-check-limit)";

const RG_STEM = "Verify each row: rg -F STEM  (STEM = basename of the (...) path, no extension; ignore hits in that same file)";

const FALSE_POSITIVE_PREFACES = std.StaticStringMap([]const u8).initComptime(.{
    .{ "dead_exports", "Warn: SCIP misses require()/default exports; empty rdeps is not unused. " ++ RG_STEM },
    .{ "dead_files", "Warn: SCIP often has no import edge (named import, barrel, require). " ++ RG_STEM },
    .{ "unreferenced", "Warn: no index mentions — may still be called dynamically. " ++ RG_STEM },
    .{ "same_file_only", "Warn: in-file only in SCIP — callers may be unindexed. " ++ RG_STEM },
    .{ "stale_types", "Warn: type-only imports are often dropped by SCIP. " ++ RG_STEM },
    .{ "cycles", "Warn: remaining cycles may be barrel re-exports. Confirm the listed files before refactoring." },
    .{ "dead_in_file", "Warn: SCIP may miss dynamic loading and export const arrows. " ++ RG_STEM },
    .{ "unreferenced_in_file", "Warn: no index mentions — may still be registered dynamically. " ++ RG_STEM },
    .{ "unused_imports", "Warn: may still be a type-only use SCIP did not bind. " ++ RG_STEM },
    .{ "test_only", "Warn: index may miss production calls, so this can look test-only. " ++ RG_STEM },
});

const REDUNDANT_IF_COVERED = [_]struct { redundant: []const u8, covers: []const []const u8 }{
    .{ .redundant = "unreferenced", .covers = &.{ "dead_exports", "dead_in_file" } },
};

const CHECK_KEYS = [_][]const u8{
    "affected",
    "bottlenecks",
    "change_surface",
    "consumer_files",
    "coupling",
    "cycles",
    "dead_exports",
    "dead_files",
    "dead_in_file",
    "def_context",
    "dependencies",
    "file_consumers",
    "hotspots",
    "imports_summary",
    "same_file_only",
    "stale_types",
    "symbol_pressure",
    "test_only",
    "top_coupling",
    "top_symbols",
    "unreferenced",
    "unused_imports",
};

fn preface_for(check: Check) ?[]const u8 {
    if (check.false_positive_preface) |p| {
        return p;
    }
    return FALSE_POSITIVE_PREFACES.get(check.key);
}

fn priority_order(p: Priority) u8 {
    return switch (p) {
        .high => 0,
        .medium => 1,
        .low => 2,
    };
}

pub fn check_row_cap(remaining: usize, per_check_limit: ?usize) usize {
    if (per_check_limit) |pcl| {
        return @min(remaining, pcl);
    }
    return remaining;
}

fn should_skip_redundant(selected: []const Check, redundant: []const u8, covers: []const []const u8) bool {
    var has_redundant = false;
    var has_cover = false;
    for (selected) |check| {
        if (std.mem.eql(u8, check.key, redundant)) {
            has_redundant = true;
        }
        for (covers) |cover| {
            if (std.mem.eql(u8, check.key, cover)) {
                has_cover = true;
                break;
            }
        }
    }
    return has_redundant and has_cover;
}

pub fn parse_checks(allocator: std.mem.Allocator, values: ?[]const []const u8, unknown_part: *?[]const u8) !?[]const []const u8 {
    unknown_part.* = null;
    const raw = values orelse return null;
    if (raw.len == 0) return null;

    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(allocator);

    for (raw) |value| {
        var parts = std.mem.tokenizeAny(u8, value, ",");
        while (parts.next()) |part| {
            const trimmed = std.mem.trim(u8, part, " \t");
            if (trimmed.len == 0) continue;

            var key_buf: [64]u8 = undefined;
            if (trimmed.len > key_buf.len) return error.UnknownCheck;
            const key = std.ascii.lowerString(&key_buf, trimmed);

            var found = false;
            for (CHECK_KEYS) |allowed| {
                if (std.mem.eql(u8, key, allowed)) {
                    try out.append(allocator, try allocator.dupe(u8, allowed));
                    found = true;
                    break;
                }
            }
            if (!found) {
                unknown_part.* = try allocator.dupe(u8, trimmed);
                return error.UnknownCheck;
            }
        }
    }

    if (out.items.len == 0) return null;
    return try out.toOwnedSlice(allocator);
}

pub fn format_allowed_checks(allocator: std.mem.Allocator) ![]const u8 {
    var sorted: [CHECK_KEYS.len][]const u8 = CHECK_KEYS;
    std.mem.sort([]const u8, &sorted, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(allocator);
    for (&sorted) |key| {
        try parts.append(allocator, key);
    }
    return std.mem.join(allocator, ", ", parts.items);
}

pub fn format_unknown_check_error(allocator: std.mem.Allocator, part: []const u8) ![]const u8 {
    const allowed = try format_allowed_checks(allocator);
    defer allocator.free(allowed);
    return std.fmt.allocPrint(allocator, "Error: unknown analyze check '{s}' (use {s})", .{ part, allowed });
}

fn check_keys_contains(set: ?[]const []const u8, key: []const u8) bool {
    const keys = set orelse return true;
    for (keys) |item| {
        if (std.mem.eql(u8, item, key)) return true;
    }
    return false;
}

pub fn parse_priorities(allocator: std.mem.Allocator, value: ?[]const u8) !?[]Priority {
    const raw = value orelse return null;
    if (raw.len == 0) return null;

    var out: std.ArrayList(Priority) = .empty;
    errdefer out.deinit(allocator);

    var parts = std.mem.tokenizeAny(u8, raw, ",");
    while (parts.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t");
        if (trimmed.len == 0) continue;
        try out.append(allocator, try Priority.parse(trimmed));
    }

    if (out.items.len == 0) return null;
    return try out.toOwnedSlice(allocator);
}

pub fn priorities_contains(set: ?[]const Priority, p: Priority) bool {
    const priorities = set orelse return true;
    for (priorities) |item| {
        if (item == p) return true;
    }
    return false;
}

pub fn run_checks(
    allocator: std.mem.Allocator,
    checks: []const Check,
    db: *sql.Db,
    _: usize,
    priorities: ?[]const Priority,
    include_tests: bool,
    scope: ?[]const u8,
    budget: *RowBudget,
    check_keys: ?[]const []const u8,
    per_check_limit: ?usize,
) ![]RenderedSection {
    var selected: std.ArrayList(Check) = .empty;
    defer selected.deinit(allocator);

    for (checks) |check| {
        if (!priorities_contains(priorities, check.priority)) continue;
        if (!check_keys_contains(check_keys, check.key)) continue;
        try selected.append(allocator, check);
    }

    std.mem.sort(Check, selected.items, {}, struct {
        fn lessThan(_: void, a: Check, b: Check) bool {
            const ao = priority_order(a.priority);
            const bo = priority_order(b.priority);
            if (ao != bo) return ao < bo;
            return std.mem.order(u8, a.key, b.key) == .lt;
        }
    }.lessThan);

    var filtered: std.ArrayList(Check) = .empty;
    defer filtered.deinit(allocator);
    for (selected.items) |check| {
        var skip = false;
        for (REDUNDANT_IF_COVERED) |rule| {
            if (std.mem.eql(u8, check.key, rule.redundant) and should_skip_redundant(selected.items, rule.redundant, rule.covers)) {
                skip = true;
                break;
            }
        }
        if (!skip) {
            try filtered.append(allocator, check);
        }
    }

    var sections: std.ArrayList(RenderedSection) = .empty;
    errdefer {
        for (sections.items) |sec| {
            allocator.free(sec.title);
            for (sec.lines) |line| allocator.free(line);
            allocator.free(sec.lines);
        }
        sections.deinit(allocator);
    }

    var remaining_after: usize = 0;
    try live.bind_live(allocator, db);
    defer live.reset_live(allocator);

    var index: usize = 0;
    while (index < filtered.items.len) {
        const check = filtered.items[index];
        if (budget.exhausted()) {
            remaining_after = filtered.items.len - index;
            break;
        }

        const cap = check_row_cap(budget.remaining, per_check_limit);
        var lines = try check.run(allocator, db, cap + 1, include_tests, scope);
        errdefer {
            for (lines) |line| allocator.free(line);
            allocator.free(lines);
        }

        var lines_copy: []const []const u8 = lines;
        const preface = preface_for(check);

        if (lines.len == 0 or (lines.len == 1 and std.mem.eql(u8, lines[0], "(none)"))) {
            for (lines) |line| allocator.free(line);
            allocator.free(lines);
            lines_copy = try empty_lines(allocator);
        } else {
            const truncated = lines.len > cap;
            if (truncated) {
                for (lines[cap..]) |line| allocator.free(line);
                lines_copy = try allocator.realloc(lines, cap);
            }
            budget.remaining -= lines_copy.len;

            if (truncated) {
                const with_trunc = try allocator.alloc([]const u8, lines_copy.len + 1);
                @memcpy(with_trunc[0..lines_copy.len], lines_copy);
                with_trunc[lines_copy.len] = try allocator.dupe(u8, TRUNCATION_LINE);
                allocator.free(lines_copy);
                lines_copy = with_trunc;
            }
        }

        const title = try check.labeled_title(allocator);
        try sections.append(allocator, .{
            .title = title,
            .lines = lines_copy,
            .preface = preface,
        });
        index += 1;
    }

    if (remaining_after > 0 and budget.exhausted()) {
        const note_title = try allocator.dupe(u8, "[note] Output truncated");
        errdefer allocator.free(note_title);
        const note_line = try allocator.dupe(u8, "global --limit reached; later checks skipped (raise --limit)");
        errdefer allocator.free(note_line);
        const note_lines = try allocator.alloc([]const u8, 1);
        note_lines[0] = note_line;
        try sections.append(allocator, .{
            .title = note_title,
            .lines = note_lines,
            .preface = null,
        });
    }

    return try sections.toOwnedSlice(allocator);
}

pub fn free_sections(allocator: std.mem.Allocator, sections: []RenderedSection) void {
    for (sections) |sec| {
        allocator.free(sec.title);
        for (sec.lines) |line| allocator.free(line);
        allocator.free(sec.lines);
    }
    allocator.free(sections);
}

pub fn empty_lines(allocator: std.mem.Allocator) ![]const []const u8 {
    const lines = try allocator.alloc([]const u8, 1);
    lines[0] = try allocator.dupe(u8, "(none)");
    return lines;
}

pub fn none_if_empty(allocator: std.mem.Allocator, lines: *std.ArrayList([]const u8)) ![]const []const u8 {
    if (lines.items.len == 0) {
        return empty_lines(allocator);
    }
    return try lines.toOwnedSlice(allocator);
}
