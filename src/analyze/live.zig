const std = @import("std");
const sql = @import("../sql.zig");
const symbols = @import("../symbols.zig");
const queries = @import("../queries.zig");

pub const LiveIndex = struct {
    live_module_docs: std.AutoHashMap(i64, void),
    live_alias_bases: std.StringHashMap(void),
    module_importers: std.AutoHashMap(i64, usize),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, db: *sql.Db) !LiveIndex {
        var self = LiveIndex{
            .live_module_docs = std.AutoHashMap(i64, void).init(allocator),
            .live_alias_bases = std.StringHashMap(void).init(allocator),
            .module_importers = std.AutoHashMap(i64, usize).init(allocator),
            .allocator = allocator,
        };
        try self.build(db);
        return self;
    }

    pub fn deinit(self: *LiveIndex) void {
        self.live_module_docs.deinit();
        self.live_alias_bases.deinit();
        self.module_importers.deinit();
    }

    fn build(self: *LiveIndex, db: *sql.Db) !void {
        const module_sql =
            \\SELECT der.document_id, COUNT(DISTINCT c.document_id)
            \\FROM global_symbols gs
            \\JOIN defn_enclosing_ranges der ON der.symbol_id = gs.id
            \\JOIN mentions m ON m.symbol_id = gs.id AND m.role != 1
            \\JOIN chunks c ON m.chunk_id = c.id
            \\WHERE gs.symbol LIKE '%/' AND gs.symbol NOT LIKE '%().'
            \\  AND c.document_id != der.document_id
            \\GROUP BY der.document_id
        ;
        var stmt = try db.prepare(module_sql);
        defer stmt.deinit();
        while (try stmt.step()) {
            const doc_id = stmt.columnInt64(0);
            const count: usize = @intCast(stmt.columnInt64(1));
            try self.live_module_docs.put(doc_id, {});
            try self.module_importers.put(doc_id, count);
        }

        const alias_sql =
            \\SELECT DISTINCT gs.symbol
            \\FROM global_symbols gs
            \\WHERE gs.symbol LIKE '%0:' AND gs.symbol NOT LIKE '%().%'
        ;
        var stmt2 = try db.prepare(alias_sql);
        defer stmt2.deinit();
        while (try stmt2.step()) {
            const sym = stmt2.columnText(0);
            if (export_alias_base(sym)) |base| {
                try self.live_alias_bases.put(base, {});
            }
        }
    }

    pub fn dead_export_noise(self: *const LiveIndex, symbol: []const u8, def_doc_id: i64) bool {
        if (symbols.is_module_symbol(symbol)) return true;
        if (self.possibly_live_label(symbol, def_doc_id)) |_| return true;
        return false;
    }

    pub fn same_file_export_noise(self: *const LiveIndex, symbol: []const u8, def_doc_id: i64) bool {
        const base = export_value_base(symbol) orelse return false;
        if (self.live_alias_bases.contains(base)) return true;
        return self.live_module_docs.contains(def_doc_id);
    }

    pub fn stale_type_live_noise(self: *const LiveIndex, symbol: []const u8, def_doc_id: i64) bool {
        const base = export_value_base(symbol) orelse return false;
        if (self.live_alias_bases.contains(base)) return true;
        return self.live_module_docs.contains(def_doc_id);
    }

    fn possibly_live_label(self: *const LiveIndex, symbol: []const u8, def_doc_id: i64) ?[]const u8 {
        if (export_alias_base(symbol)) |base| {
            if (self.live_alias_bases.contains(base)) return "export_alias";
        }
        if (self.live_module_docs.contains(def_doc_id)) {
            return "default_export";
        }
        return null;
    }
};

pub fn export_alias_base(symbol: []const u8) ?[]const u8 {
    const tail = blk: {
        if (std.mem.lastIndexOf(u8, symbol, "/")) |i| break :blk symbol[i + 1 ..];
        break :blk symbol;
    };
    if (!std.mem.endsWith(u8, tail, "0:")) return null;
    if (std.mem.indexOf(u8, tail, "().") != null) return null;
    return tail[0 .. tail.len - 2];
}

pub fn export_value_base(symbol: []const u8) ?[]const u8 {
    if (std.mem.endsWith(u8, symbol, "().")) {
        const leaf = symbols.extract_leaf_name(symbol);
        if (leaf.len > 0) return leaf;
        return null;
    }
    const tail = blk: {
        if (std.mem.lastIndexOf(u8, symbol, "/")) |i| break :blk symbol[i + 1 ..];
        break :blk symbol;
    };
    if (std.mem.endsWith(u8, symbol, "#") and std.mem.indexOf(u8, tail, "#typeLiteral") == null and std.mem.indexOf(u8, tail, "().") == null) {
        const leaf = symbols.extract_leaf_name(symbol);
        if (leaf.len > 0) return leaf;
    }
    return null;
}

pub fn has_same_file_reference_usage(db: *sql.Db, symbol_id: i64, def_doc_id: i64) bool {
    const sql_str =
        \\SELECT 1 FROM mentions m
        \\JOIN chunks c ON m.chunk_id = c.id
        \\WHERE m.symbol_id = ? AND m.role = 0 AND c.document_id = ?
        \\LIMIT 1
    ;
    var stmt = db.prepare(sql_str) catch return false;
    defer stmt.deinit();
    stmt.bindInt64(1, symbol_id) catch return false;
    stmt.bindInt64(2, def_doc_id) catch return false;
    return stmt.step() catch false;
}

pub fn has_same_file_usage_mention(db: *sql.Db, symbol_id: i64, def_doc_id: i64) bool {
    const sql_str =
        \\SELECT 1 FROM mentions m
        \\JOIN chunks c ON m.chunk_id = c.id
        \\WHERE m.symbol_id = ? AND c.document_id = ? AND m.role != 1
        \\LIMIT 1
    ;
    var stmt = db.prepare(sql_str) catch return false;
    defer stmt.deinit();
    stmt.bindInt64(1, symbol_id) catch return false;
    stmt.bindInt64(2, def_doc_id) catch return false;
    return stmt.step() catch false;
}

pub fn is_low_signal_dead_file(db: *sql.Db, document_id: i64) bool {
    const sql_str =
        \\SELECT gs.symbol
        \\FROM defn_enclosing_ranges der
        \\JOIN global_symbols gs ON gs.id = der.symbol_id
        \\WHERE der.document_id = ?
    ;
    var stmt = db.prepare(sql_str) catch return false;
    defer stmt.deinit();
    stmt.bindInt64(1, document_id) catch return false;

    var saw_row = false;
    while (stmt.step() catch return false) {
        saw_row = true;
        const symbol = stmt.columnText(0);
        if (symbols.is_module_symbol(symbol) or symbols.is_type_or_interface_symbol(symbol)) {
            continue;
        }
        return false;
    }
    return saw_row;
}

pub fn file_has_scip_importers(allocator: std.mem.Allocator, db: *sql.Db, relative_path: []const u8, live: *const LiveIndex, def_doc_id: i64) !bool {
    if (live.live_module_docs.contains(def_doc_id)) return true;
    const syms = try queries.get_file_symbols(allocator, db, relative_path, null);
    defer {
        for (syms) |s| {
            allocator.free(s.symbol);
            allocator.free(s.display_name);
        }
        allocator.free(syms);
    }
    if (syms.len == 0) return false;
    var ids: std.ArrayList(i64) = .empty;
    defer ids.deinit(allocator);
    for (syms) |s| try ids.append(allocator, s.id);
    const importers = try queries.get_importer_paths(allocator, db, ids.items, relative_path, null);
    defer {
        for (importers) |p| allocator.free(p);
        allocator.free(importers);
    }
    return importers.len > 0;
}
