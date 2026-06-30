const std = @import("std");
const sql = @import("../sql.zig");
const common = @import("common.zig");
const live = @import("live.zig");
const symbols = @import("../symbols.zig");

pub const DeadExportRow = struct {
    symbol_id: i64,
    symbol: []const u8,
    path: []const u8,
    loc: i64,
    def_doc_id: i64,
};

pub fn format_dead_export_rows(
    allocator: std.mem.Allocator,
    db: *sql.Db,
    live_idx: *const live.LiveIndex,
    include_tests: bool,
    limit: usize,
    rows: []const DeadExportRow,
) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }

    for (rows) |row| {
        if (common.analyze_noise(row.path, row.symbol, include_tests)) continue;
        if (live.has_same_file_reference_usage(db, row.symbol_id, row.def_doc_id)) continue;
        if (live.has_same_file_usage_mention(db, row.symbol_id, row.def_doc_id)) continue;
        if (live_idx.dead_export_noise(row.symbol, row.def_doc_id)) continue;
        if (symbols.is_module_symbol(row.symbol)) continue;

        const line = try std.fmt.allocPrint(allocator, "{s}  loc={d}  ({s})", .{
            common.short_name(row.symbol),
            row.loc,
            row.path,
        });
        try lines.append(allocator, line);
        if (lines.items.len >= limit) break;
    }

    return try lines.toOwnedSlice(allocator);
}
