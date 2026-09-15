const std = @import("std");
const c = @import("c");

pub const ANALYZE_SCHEMA =
    \\CREATE TABLE documents (
    \\    id INTEGER PRIMARY KEY,
    \\    relative_path TEXT NOT NULL UNIQUE
    \\);
    \\CREATE TABLE chunks (
    \\    id INTEGER PRIMARY KEY,
    \\    document_id INTEGER NOT NULL,
    \\    start_line INTEGER NOT NULL,
    \\    end_line INTEGER NOT NULL
    \\);
    \\CREATE TABLE global_symbols (
    \\    id INTEGER PRIMARY KEY,
    \\    symbol TEXT NOT NULL UNIQUE,
    \\    display_name TEXT,
    \\    kind INTEGER
    \\);
    \\CREATE TABLE mentions (
    \\    chunk_id INTEGER NOT NULL,
    \\    symbol_id INTEGER NOT NULL,
    \\    role INTEGER NOT NULL,
    \\    PRIMARY KEY (chunk_id, symbol_id, role)
    \\);
    \\CREATE TABLE defn_enclosing_ranges (
    \\    id INTEGER PRIMARY KEY,
    \\    document_id INTEGER NOT NULL,
    \\    symbol_id INTEGER NOT NULL,
    \\    start_line INTEGER NOT NULL,
    \\    start_char INTEGER NOT NULL DEFAULT 0,
    \\    end_line INTEGER NOT NULL,
    \\    end_char INTEGER NOT NULL DEFAULT 0
    \\);
;

pub const Builder = struct {
    handle: *c.sqlite3,
    next_doc: i64 = 1,
    next_chunk: i64 = 1,
    next_sym: i64 = 1,
    next_der: i64 = 1,

    pub fn openMemory() !Builder {
        var db: ?*c.sqlite3 = null;
        const rc = c.sqlite3_open(":memory:", &db);
        if (rc != c.SQLITE_OK) return error.SqliteOpenFailed;
        const handle = db.?;
        _ = c.sqlite3_exec(handle, ANALYZE_SCHEMA, null, null, null);
        return .{ .handle = handle };
    }

    pub fn finish(self: *Builder) *c.sqlite3 {
        _ = c.sqlite3_exec(self.handle, "COMMIT", null, null, null);
        return self.handle;
    }

    pub fn deinit(self: *Builder) void {
        _ = c.sqlite3_close(self.handle);
    }

    fn exec(self: *Builder, sql: []const u8) void {
        _ = c.sqlite3_exec(self.handle, sql.ptr, null, null, null);
    }

    fn bindText(stmt: *c.sqlite3_stmt, col: c_int, text: []const u8) void {
        _ = c.sqlite3_bind_text(stmt, col, text.ptr, @intCast(text.len), c.SQLITE_TRANSIENT);
    }

    fn bindInt(stmt: *c.sqlite3_stmt, col: c_int, val: i64) void {
        _ = c.sqlite3_bind_int64(stmt, col, val);
    }

    pub fn addFile(self: *Builder, path: []const u8) struct { i64, i64 } {
        const doc_id = self.next_doc;
        self.next_doc += 1;
        const chunk_id = self.next_chunk;
        self.next_chunk += 1;

        var stmt: ?*c.sqlite3_stmt = null;
        _ = c.sqlite3_prepare_v2(self.handle, "INSERT INTO documents (id, relative_path) VALUES (?, ?)", -1, &stmt, null);
        bindInt(stmt.?, 1, doc_id);
        bindText(stmt.?, 2, path);
        _ = c.sqlite3_step(stmt.?);
        _ = c.sqlite3_finalize(stmt);

        _ = c.sqlite3_prepare_v2(self.handle, "INSERT INTO chunks (id, document_id, start_line, end_line) VALUES (?, ?, 0, 200)", -1, &stmt, null);
        bindInt(stmt.?, 1, chunk_id);
        bindInt(stmt.?, 2, doc_id);
        _ = c.sqlite3_step(stmt.?);
        _ = c.sqlite3_finalize(stmt);

        return .{ doc_id, chunk_id };
    }

    fn ensureFile(self: *Builder, path: []const u8) struct { i64, i64 } {
        var stmt: ?*c.sqlite3_stmt = null;
        _ = c.sqlite3_prepare_v2(self.handle, "SELECT id FROM documents WHERE relative_path = ?", -1, &stmt, null);
        bindText(stmt.?, 1, path);
        if (c.sqlite3_step(stmt.?) == c.SQLITE_ROW) {
            const doc_id = c.sqlite3_column_int64(stmt.?, 0);
            _ = c.sqlite3_finalize(stmt);
            _ = c.sqlite3_prepare_v2(self.handle, "SELECT id FROM chunks WHERE document_id = ? LIMIT 1", -1, &stmt, null);
            bindInt(stmt.?, 1, doc_id);
            _ = c.sqlite3_step(stmt.?);
            const chunk_id = c.sqlite3_column_int64(stmt.?, 0);
            _ = c.sqlite3_finalize(stmt);
            return .{ doc_id, chunk_id };
        }
        _ = c.sqlite3_finalize(stmt);
        return self.addFile(path);
    }

    pub fn define(self: *Builder, path: []const u8, name: []const u8) i64 {
        const ids = self.ensureFile(path);
        const doc_id = ids[0];
        const chunk_id = ids[1];
        const sym_id = self.next_sym;
        self.next_sym += 1;

        const file_label = std.fs.path.basename(path);
        var symbol_buf: [512]u8 = undefined;
        const symbol = if (name.len > 0 and name[0] >= 'A' and name[0] <= 'Z')
            std.fmt.bufPrint(&symbol_buf, "scip-typescript npm test 1.0 {s}/`{s}`/{s}#", .{ path, file_label, name }) catch return 0
        else
            std.fmt.bufPrint(&symbol_buf, "scip-typescript npm test 1.0 {s}/`{s}`/{s}().", .{ path, file_label, name }) catch return 0;

        var stmt: ?*c.sqlite3_stmt = null;
        _ = c.sqlite3_prepare_v2(self.handle, "INSERT INTO global_symbols (id, symbol, display_name) VALUES (?, ?, ?)", -1, &stmt, null);
        bindInt(stmt.?, 1, sym_id);
        bindText(stmt.?, 2, symbol);
        bindText(stmt.?, 3, name);
        _ = c.sqlite3_step(stmt.?);
        _ = c.sqlite3_finalize(stmt);

        const der_id = self.next_der;
        self.next_der += 1;
        _ = c.sqlite3_prepare_v2(self.handle, "INSERT INTO defn_enclosing_ranges (id, document_id, symbol_id, start_line, start_char, end_line, end_char) VALUES (?, ?, ?, 0, 0, 10, 0)", -1, &stmt, null);
        bindInt(stmt.?, 1, der_id);
        bindInt(stmt.?, 2, doc_id);
        bindInt(stmt.?, 3, sym_id);
        _ = c.sqlite3_step(stmt.?);
        _ = c.sqlite3_finalize(stmt);

        _ = c.sqlite3_prepare_v2(self.handle, "INSERT OR IGNORE INTO mentions (chunk_id, symbol_id, role) VALUES (?, ?, 1)", -1, &stmt, null);
        bindInt(stmt.?, 1, chunk_id);
        bindInt(stmt.?, 2, sym_id);
        _ = c.sqlite3_step(stmt.?);
        _ = c.sqlite3_finalize(stmt);

        return sym_id;
    }

    pub fn defineModule(self: *Builder, path: []const u8) i64 {
        const ids = self.ensureFile(path);
        const doc_id = ids[0];
        const sym_id = self.next_sym;
        self.next_sym += 1;
        const file_label = std.fs.path.basename(path);
        var symbol_buf: [512]u8 = undefined;
        const symbol = std.fmt.bufPrint(&symbol_buf, "scip-typescript npm test 1.0 {s}/`{s}`/", .{ path, file_label }) catch return 0;

        var stmt: ?*c.sqlite3_stmt = null;
        _ = c.sqlite3_prepare_v2(self.handle, "INSERT INTO global_symbols (id, symbol, display_name) VALUES (?, ?, ?)", -1, &stmt, null);
        bindInt(stmt.?, 1, sym_id);
        bindText(stmt.?, 2, symbol);
        bindText(stmt.?, 3, file_label);
        _ = c.sqlite3_step(stmt.?);
        _ = c.sqlite3_finalize(stmt);

        const der_id = self.next_der;
        self.next_der += 1;
        _ = c.sqlite3_prepare_v2(self.handle, "INSERT INTO defn_enclosing_ranges (id, document_id, symbol_id, start_line, start_char, end_line, end_char) VALUES (?, ?, ?, 0, 0, 200, 0)", -1, &stmt, null);
        bindInt(stmt.?, 1, der_id);
        bindInt(stmt.?, 2, doc_id);
        bindInt(stmt.?, 3, sym_id);
        _ = c.sqlite3_step(stmt.?);
        _ = c.sqlite3_finalize(stmt);
        return sym_id;
    }

    pub fn defineType(self: *Builder, path: []const u8, name: []const u8) i64 {
        const ids = self.ensureFile(path);
        const doc_id = ids[0];
        const chunk_id = ids[1];
        const sym_id = self.next_sym;
        self.next_sym += 1;
        const file_label = std.fs.path.basename(path);
        var symbol_buf: [512]u8 = undefined;
        const symbol = std.fmt.bufPrint(&symbol_buf, "scip-typescript npm test 1.0 {s}/`{s}`/{s}#", .{ path, file_label, name }) catch return 0;

        var stmt: ?*c.sqlite3_stmt = null;
        _ = c.sqlite3_prepare_v2(self.handle, "INSERT INTO global_symbols (id, symbol, display_name) VALUES (?, ?, ?)", -1, &stmt, null);
        bindInt(stmt.?, 1, sym_id);
        bindText(stmt.?, 2, symbol);
        bindText(stmt.?, 3, name);
        _ = c.sqlite3_step(stmt.?);
        _ = c.sqlite3_finalize(stmt);

        const der_id = self.next_der;
        self.next_der += 1;
        _ = c.sqlite3_prepare_v2(self.handle, "INSERT INTO defn_enclosing_ranges (id, document_id, symbol_id, start_line, start_char, end_line, end_char) VALUES (?, ?, ?, 0, 0, 5, 0)", -1, &stmt, null);
        bindInt(stmt.?, 1, der_id);
        bindInt(stmt.?, 2, doc_id);
        bindInt(stmt.?, 3, sym_id);
        _ = c.sqlite3_step(stmt.?);
        _ = c.sqlite3_finalize(stmt);

        _ = c.sqlite3_prepare_v2(self.handle, "INSERT OR IGNORE INTO mentions (chunk_id, symbol_id, role) VALUES (?, ?, 1)", -1, &stmt, null);
        bindInt(stmt.?, 1, chunk_id);
        bindInt(stmt.?, 2, sym_id);
        _ = c.sqlite3_step(stmt.?);
        _ = c.sqlite3_finalize(stmt);
        return sym_id;
    }

    pub fn reference(self: *Builder, from_path: []const u8, to_sym_id: i64) void {
        const ids = self.ensureFile(from_path);
        const chunk_id = ids[1];
        var stmt: ?*c.sqlite3_stmt = null;
        _ = c.sqlite3_prepare_v2(self.handle, "INSERT OR IGNORE INTO mentions (chunk_id, symbol_id, role) VALUES (?, ?, 0)", -1, &stmt, null);
        bindInt(stmt.?, 1, chunk_id);
        bindInt(stmt.?, 2, to_sym_id);
        _ = c.sqlite3_step(stmt.?);
        _ = c.sqlite3_finalize(stmt);
    }

    pub fn importSymbol(self: *Builder, into_path: []const u8, sym_id: i64) void {
        const ids = self.ensureFile(into_path);
        const chunk_id = ids[1];
        var stmt: ?*c.sqlite3_stmt = null;
        _ = c.sqlite3_prepare_v2(self.handle, "INSERT OR IGNORE INTO mentions (chunk_id, symbol_id, role) VALUES (?, ?, 2)", -1, &stmt, null);
        bindInt(stmt.?, 1, chunk_id);
        bindInt(stmt.?, 2, sym_id);
        _ = c.sqlite3_step(stmt.?);
        _ = c.sqlite3_finalize(stmt);
    }
};

pub fn miniCodebaseDb() !*c.sqlite3 {
    var b = try Builder.openMemory();
    const foo = b.define("src/lib.ts", "foo");
    _ = b.define("src/lib.ts", "Orphan");
    const same_file = b.define("src/lib.ts", "sameFileHelper");
    b.reference("src/lib.ts", same_file);
    const bar = b.define("src/lib.ts", "Bar");
    const unused = b.define("src/dead.ts", "deadFn");
    const test_only = b.define("src/lib.ts", "testOnlyFn");
    const module_used = b.define("src/lib.ts", "moduleUsed");
    b.reference("src/lib.ts", module_used);
    _ = b.define("src/consumer.ts", "message");
    b.reference("src/consumer.ts", foo);
    b.reference("src/consumer.ts", bar);
    b.importSymbol("src/consumer.ts", foo);
    b.importSymbol("src/importer.ts", unused);
    _ = b.addFile("tests/harness.ts");
    b.reference("tests/harness.ts", test_only);
    b.reference("tests/harness.ts", module_used);

    const sym_x = b.define("src/cycle/a.ts", "alpha");
    const sym_y = b.define("src/cycle/b.ts", "beta");
    b.reference("src/cycle/a.ts", sym_y);
    b.reference("src/cycle/b.ts", sym_x);

    const stale = b.define("src/types.ts", "StaleType");
    b.reference("src/only.ts", stale);

    return b.finish();
}
