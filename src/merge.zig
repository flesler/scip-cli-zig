const std = @import("std");
const sql = @import("sql.zig");
const symbols = @import("symbols.zig");
const cache = @import("cache.zig");

pub const MergeError = error{
    DatabaseError,
    NoInputs,
    FileOperationError,
};

pub fn merge_sqlite_indexes(allocator: std.mem.Allocator, part_paths: []const []const u8, output_path: []const u8) MergeError!void {
    if (part_paths.len == 0) {
        return MergeError.NoInputs;
    }

    // Create parent directory if needed
    if (std.fs.path.dirname(output_path)) |parent| {
        if (parent.len > 0) {
            cache.mkdir_p(allocator, parent) catch {};
        }
    }

    // Remove existing output file
    cache.remove_file(output_path);

    // Copy first part to output
    cache.copy_file(allocator, part_paths[0], output_path) catch {
        return MergeError.FileOperationError;
    };

    // Open destination database
    var dest_db = sql.Db.open(output_path) catch {
        return MergeError.DatabaseError;
    };
    defer dest_db.close();

    // Merge remaining parts
    for (part_paths[1..]) |part_path| {
        merge_one_database(allocator, &dest_db, part_path) catch {
            return MergeError.DatabaseError;
        };
    }
}

fn merge_one_database(allocator: std.mem.Allocator, dest_db: *sql.Db, part_path: []const u8) !void {
    // Attach source database
    const attach_sql = try std.fmt.allocPrint(allocator, "ATTACH DATABASE '{s}' AS src", .{part_path});
    defer allocator.free(attach_sql);
    
    dest_db.debug_execute(attach_sql) catch return;

    // Create temporary mapping tables
    dest_db.debug_execute(
        \\CREATE TEMPORARY TABLE doc_map (old_id INTEGER, new_id INTEGER)
    ) catch return;
    
    dest_db.debug_execute(
        \\CREATE TEMPORARY TABLE symbol_map (old_id INTEGER, new_id INTEGER)
    ) catch return;
    
    dest_db.debug_execute(
        \\CREATE TEMPORARY TABLE chunk_map (old_id INTEGER, new_id INTEGER)
    ) catch return;

    dest_db.debug_execute("BEGIN") catch return;

    // Merge documents
    dest_db.debug_execute(
        \\INSERT OR IGNORE INTO documents (relative_path)
        \\SELECT relative_path FROM src.documents
    ) catch return;

    dest_db.debug_execute(
        \\INSERT INTO doc_map (old_id, new_id)
        \\SELECT src.id, dest.id
        \\FROM src.documents src
        \\JOIN documents dest ON dest.relative_path = src.relative_path
    ) catch return;

    // Merge global symbols (excluding variables)
    const exclude_vars = symbols.sql_exclude_variable_symbols("symbol");
    const symbols_sql = try std.fmt.allocPrint(allocator,
        \\INSERT OR IGNORE INTO global_symbols (symbol, display_name, kind)
        \\SELECT symbol, display_name, kind
        \\FROM src.global_symbols
        \\WHERE {s}
    , .{exclude_vars});
    defer allocator.free(symbols_sql);
    
    dest_db.debug_execute(symbols_sql) catch return;

    dest_db.debug_execute(
        \\INSERT INTO symbol_map (old_id, new_id)
        \\SELECT src.id, dest.id
        \\FROM src.global_symbols src
        \\JOIN global_symbols dest ON dest.symbol = src.symbol
    ) catch return;

    // Merge chunks
    dest_db.debug_execute(
        \\INSERT OR IGNORE INTO chunks (document_id, chunk_index, start_line, end_line, occurrences)
        \\SELECT dm.new_id, src.chunk_index, src.start_line, src.end_line, src.occurrences
        \\FROM src.chunks src
        \\JOIN doc_map dm ON dm.old_id = src.document_id
        \\WHERE NOT EXISTS (
        \\    SELECT 1 FROM chunks
        \\    WHERE document_id = dm.new_id
        \\    AND chunk_index = src.chunk_index
        \\)
    ) catch return;

    dest_db.debug_execute(
        \\INSERT INTO chunk_map (old_id, new_id)
        \\SELECT src.id, dest.id
        \\FROM src.chunks src
        \\JOIN doc_map dm ON dm.old_id = src.document_id
        \\JOIN chunks dest ON dest.document_id = dm.new_id AND dest.chunk_index = src.chunk_index
    ) catch return;

    // Merge mentions
    dest_db.debug_execute(
        \\INSERT OR IGNORE INTO mentions (chunk_id, symbol_id, role)
        \\SELECT cm.new_id, sm.new_id, src.role
        \\FROM src.mentions src
        \\JOIN chunk_map cm ON cm.old_id = src.chunk_id
        \\JOIN symbol_map sm ON sm.old_id = src.symbol_id
    ) catch return;

    // Merge definition enclosing ranges
    dest_db.debug_execute(
        \\INSERT OR IGNORE INTO defn_enclosing_ranges (
        \\    document_id, symbol_id, start_line, start_char, end_line, end_char
        \\)
        \\SELECT dm.new_id, sm.new_id, src.start_line, src.start_char, src.end_line, src.end_char
        \\FROM src.defn_enclosing_ranges src
        \\JOIN doc_map dm ON dm.old_id = src.document_id
        \\JOIN symbol_map sm ON sm.old_id = src.symbol_id
    ) catch return;

    dest_db.debug_execute("COMMIT") catch return;

    // Clean up temporary tables
    dest_db.debug_execute("DROP TABLE doc_map") catch return;
    dest_db.debug_execute("DROP TABLE symbol_map") catch return;
    dest_db.debug_execute("DROP TABLE chunk_map") catch return;

    dest_db.debug_execute("DETACH DATABASE src") catch return;
}
