const std = @import("std");
const sql = @import("../sql.zig");

pub const FileEdge = struct {
    from_file: []const u8,
    to_file: []const u8,
};

pub fn fetch_file_edges(allocator: std.mem.Allocator, db: *sql.Db) ![]FileEdge {
    const sql_str =
        \\SELECT DISTINCT d1.relative_path AS from_file, d2.relative_path AS to_file
        \\FROM mentions m
        \\JOIN chunks c ON m.chunk_id = c.id
        \\JOIN documents d1 ON c.document_id = d1.id
        \\JOIN defn_enclosing_ranges der ON m.symbol_id = der.symbol_id
        \\JOIN documents d2 ON der.document_id = d2.id
        \\JOIN global_symbols gs ON gs.id = der.symbol_id
        \\WHERE d1.id != d2.id AND m.role != 1
        \\  AND (gs.symbol NOT LIKE '%()%' OR gs.symbol LIKE '%/%')
    ;

    var stmt = try db.prepare(sql_str);
    defer stmt.deinit();

    var edges: std.ArrayList(FileEdge) = .empty;
    errdefer {
        for (edges.items) |edge| {
            allocator.free(edge.from_file);
            allocator.free(edge.to_file);
        }
        edges.deinit(allocator);
    }

    while (try stmt.step()) {
        const from_file = try allocator.dupe(u8, stmt.columnText(0));
        errdefer allocator.free(from_file);
        const to_file = try allocator.dupe(u8, stmt.columnText(1));
        try edges.append(allocator, .{ .from_file = from_file, .to_file = to_file });
    }

    return edges.toOwnedSlice();
}
