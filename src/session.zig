const std = @import("std");
const project = @import("project.zig");
const config = @import("config.zig");
const queries = @import("queries.zig");
const output = @import("output.zig");
const sql = @import("sql.zig");

pub const SessionError = error{
    ProjectNotFound,
    ConfigError,
    DatabaseError,
    SymbolNotFound,
    FileNotFound,
};

pub const Session = struct {
    db: *sql.Db,
    project_root: []const u8,

    pub fn deinit(self: *Session, allocator: std.mem.Allocator) void {
        self.db.close();
        allocator.free(self.project_root);
    }
};

pub fn setup(allocator: std.mem.Allocator) !Session {
    const project_root = try project.find_project_root(allocator, null) orelse {
        std.debug.print("Error: Could not find project root\n", .{});
        return SessionError.ProjectNotFound;
    };
    errdefer allocator.free(project_root);

    // Load config (validates it exists and is readable)
    _ = try config.load_project_config(allocator, project_root);

    // Open database
    const db_path = try std.fs.path.join(allocator, &.{ project_root, ".scip-cli", "index.db" });
    defer allocator.free(db_path);

    const db_ptr = try allocator.create(sql.Db);
    errdefer allocator.destroy(db_ptr);
    
    db_ptr.* = sql.Db.open(db_path) catch {
        std.debug.print("Error: Could not open index database at {s}\n", .{db_path});
        return SessionError.DatabaseError;
    };
    errdefer db_ptr.close();

    // Configure for read operations
    db_ptr.configure_read_connection();

    return Session{
        .db = db_ptr,
        .project_root = project_root,
    };
}

pub fn resolve_one_symbol(allocator: std.mem.Allocator, db: *sql.Db, name: []const u8, kind_filter: ?@import("symbols.zig").SymbolKind, path_scope: ?[]const u8) !struct { id: i64, symbol: []const u8, display_name: []const u8 } {
    const symbols = try queries.resolve_symbol(allocator, db, name, kind_filter, 2, path_scope);
    defer {
        for (symbols) |s| {
            allocator.free(s.symbol);
            allocator.free(s.display_name);
        }
        allocator.free(symbols);
    }

    if (symbols.len == 0) {
        std.debug.print("Symbol '{s}' not found\n", .{name});
        return SessionError.SymbolNotFound;
    }

    if (symbols.len > 1) {
        output.warn_ambiguous(name, symbols.len, "symbol");
    }

    return .{
        .id = symbols[0].id,
        .symbol = try allocator.dupe(u8, symbols[0].symbol),
        .display_name = try allocator.dupe(u8, symbols[0].display_name),
    };
}

pub fn resolve_one_file(allocator: std.mem.Allocator, db: *sql.Db, pattern: []const u8, path_scope: ?[]const u8) ![]const u8 {
    const files = try queries.resolve_file(allocator, db, pattern, path_scope);
    defer {
        for (files) |f| allocator.free(f);
        allocator.free(files);
    }

    if (files.len == 0) {
        std.debug.print("File '{s}' not found\n", .{pattern});
        return SessionError.FileNotFound;
    }

    if (files.len > 1) {
        output.warn_ambiguous(pattern, files.len, "file");
    }

    return try allocator.dupe(u8, files[0]);
}
