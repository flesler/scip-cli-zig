const std = @import("std");
const c = @import("c");
const sql = @import("sql.zig");
const cache = @import("cache.zig");
const config = @import("config.zig");
const debug = @import("debug.zig");
const discover = @import("discover.zig");
const merge = @import("merge.zig");
const project = @import("project.zig");
const scip_tool = @import("scip_tool.zig");
const scope = @import("scope.zig");
const symbols = @import("symbols.zig");
const exclude_globs_mod = @import("exclude.zig");

pub const INDEX_TIMEOUT = 300;
pub const DEFAULT_MAX_HEAP_MB = 8192;
pub const PROGRESS_LOG_MIN_PROJECTS = 10;
pub const SCIP_INSTALL_URL = "https://github.com/scip-code/scip/releases";
pub const SCIP_TYPESCRIPT_VERSION = "0.4.0";
pub const SCIP_PYTHON_VERSION = "0.6.6";

pub fn default_index_workers() usize {
    const cpu_count = std.Thread.getCpuCount() catch 4;
    return @min(8, cpu_count);
}

pub fn format_db_size(allocator: std.mem.Allocator, db_path: []const u8) ![]const u8 {
    const db_path_z = try allocator.allocSentinel(u8, db_path.len, 0);
    @memcpy(db_path_z[0..db_path.len], db_path);
    defer allocator.free(db_path_z);

    var stat: c.struct_stat = undefined;
    if (c.stat(db_path_z.ptr, &stat) != 0) {
        return try allocator.dupe(u8, "unknown");
    }
    const nbytes = @as(usize, @intCast(stat.st_size));

    if (nbytes < 1024) {
        return std.fmt.allocPrint(allocator, "{d} B", .{nbytes});
    }
    if (nbytes < 1024 * 1024) {
        return std.fmt.allocPrint(allocator, "{d:.1} KB", .{@as(f64, @floatFromInt(nbytes)) / 1024.0});
    }
    return std.fmt.allocPrint(allocator, "{d:.1} MB", .{@as(f64, @floatFromInt(nbytes)) / (1024.0 * 1024.0)});
}

pub fn format_elapsed(allocator: std.mem.Allocator, seconds: f64) ![]const u8 {
    if (seconds >= 60.0) {
        const minutes = @as(u64, @intFromFloat(seconds / 60.0));
        const secs = @as(u64, @intFromFloat(@round(seconds - @as(f64, @floatFromInt(minutes)) * 60.0)));
        if (secs == 60) {
            return std.fmt.allocPrint(allocator, "{d}m 0s", .{minutes + 1});
        }
        return std.fmt.allocPrint(allocator, "{d}m {d}s", .{ minutes, secs });
    }
    if (seconds >= 10.0) {
        return std.fmt.allocPrint(allocator, "{d}s", .{@as(u64, @intFromFloat(@round(seconds)))});
    }
    return std.fmt.allocPrint(allocator, "{d:.1}s", .{seconds});
}

pub fn log_index_complete(
    allocator: std.mem.Allocator,
    db_path: []const u8,
    lang: []const u8,
    projects: ?usize,
    skipped: usize,
    elapsed_seconds: ?f64,
) !void {
    const size = try format_db_size(allocator, db_path);
    defer allocator.free(size);

    var elapsed_suffix: []const u8 = "";
    var elapsed_owned: []const u8 = "";
    if (elapsed_seconds) |elapsed| {
        elapsed_owned = try format_elapsed(allocator, elapsed);
        elapsed_suffix = elapsed_owned;
    }
    defer if (elapsed_owned.len > 0) allocator.free(elapsed_owned);

    const elapsed_part = if (elapsed_suffix.len > 0)
        try std.fmt.allocPrint(allocator, ", {s}", .{elapsed_suffix})
    else
        "";
    defer if (elapsed_part.len > 0) allocator.free(elapsed_part);

    if (projects) |p| {
        if (p > 1) {
            if (skipped > 0) {
                std.debug.print("Indexed {s} ({s}, {s}, {d} tsconfigs, {d} skipped{s})\n", .{ db_path, size, lang, p, skipped, elapsed_part });
            } else {
                std.debug.print("Indexed {s} ({s}, {s}, {d} tsconfigs{s})\n", .{ db_path, size, lang, p, elapsed_part });
            }
            return;
        }
    }
    std.debug.print("Indexed {s} ({s}, {s}{s})\n", .{ db_path, size, lang, elapsed_part });
}

pub fn indexer_env(allocator: std.mem.Allocator, project_root: ?[]const u8) ![]const u8 {
    var heap_mb: []const u8 = undefined;
    var heap_mb_owned = false;

    if (c.getenv("SCIP_CLI_MAX_HEAP_MB")) |heap_env| {
        heap_mb = std.mem.span(heap_env);
    } else if (project_root) |root| {
        const cfg = try config.load_project_config(allocator, root);
        if (cfg.max_heap_mb) |max_heap| {
            heap_mb = try std.fmt.allocPrint(allocator, "{d}", .{max_heap});
            heap_mb_owned = true;
        } else {
            heap_mb = try std.fmt.allocPrint(allocator, "{d}", .{DEFAULT_MAX_HEAP_MB});
            heap_mb_owned = true;
        }
    } else {
        heap_mb = try std.fmt.allocPrint(allocator, "{d}", .{DEFAULT_MAX_HEAP_MB});
        heap_mb_owned = true;
    }
    defer if (heap_mb_owned) allocator.free(heap_mb);

    const flag = try std.fmt.allocPrint(allocator, "--max-old-space-size={s}", .{heap_mb});
    defer allocator.free(flag);

    const node_options = c.getenv("NODE_OPTIONS");
    const node_options_str = if (node_options) |n| std.mem.span(n) else "";
    if (std.mem.indexOf(u8, node_options_str, flag) == null) {
        const new_options = try std.fmt.allocPrint(allocator, "{s} {s}", .{ node_options_str, flag });
        const trimmed = std.mem.trim(u8, new_options, " ");
        return try allocator.dupe(u8, trimmed);
    }

    return try allocator.dupe(u8, node_options_str);
}

pub fn typescript_projects(allocator: std.mem.Allocator, root: []const u8) ![][]const u8 {
    const settings = try config.load_project_config(allocator, root);
    const index_scope = try scope.load_index_scope(allocator, root);

    if (index_scope) |idx_scope| {
        const discovered = try discover.discover_typescript_projects(allocator, root);
        defer {
            for (discovered) |d| allocator.free(d);
            allocator.free(discovered);
        }

        const filtered = try scope.projects_matching_scope(allocator, discovered, idx_scope.paths);
        if (filtered.len == 0) {
            return error.NoProjectsInScope;
        }
        return filtered;
    }

    if (settings.index_roots.len > 0) {
        const configured = try config.resolve_index_roots(allocator, root, settings);

        if (settings.only_index_roots) {
            if (configured.len == 0) {
                return error.NoIndexRoots;
            }
            return configured;
        }

        const discovered = try discover.discover_typescript_projects(allocator, root);
        defer {
            for (discovered) |d| allocator.free(d);
            allocator.free(discovered);
        }

        // Merge discovered and configured
        var merged = std.StringHashMap(void).init(allocator);
        defer merged.deinit();

        for (discovered) |d| {
            try merged.put(d, {});
        }
        for (configured) |cfg| {
            try merged.put(cfg, {});
        }

        var result: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (result.items) |r| allocator.free(r);
            result.deinit(allocator);
        }

        var iter = merged.iterator();
        while (iter.next()) |entry| {
            try result.append(allocator, try allocator.dupe(u8, entry.key_ptr.*));
        }

        return result.toOwnedSlice(allocator);
    }

    return discover.discover_typescript_projects(allocator, root);
}

pub const SubprocessResult = struct {
    exit_code: i32,
    stdout: []const u8,
    stderr: []const u8,

    pub fn success(self: SubprocessResult) bool {
        return self.exit_code == 0;
    }

    pub fn deinit(self: *SubprocessResult, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }
};

fn run_subprocess(allocator: std.mem.Allocator, argv: []const []const u8, cwd: []const u8, node_options: ?[]const u8) !SubprocessResult {
    // Build command string with proper escaping
    var cmd: std.ArrayList(u8) = .empty;
    defer cmd.deinit(allocator);

    // Add cd to cwd
    try cmd.appendSlice(allocator, "cd ");
    try cmd.appendSlice(allocator, cwd);
    try cmd.appendSlice(allocator, " && ");

    // Set NODE_OPTIONS if provided
    if (node_options) |opts| {
        try cmd.appendSlice(allocator, "NODE_OPTIONS=\"");
        try cmd.appendSlice(allocator, opts);
        try cmd.appendSlice(allocator, "\" ");
    }

    // Add command and args
    for (argv, 0..) |arg, i| {
        if (i > 0) try cmd.appendSlice(allocator, " ");
        // Simple escaping: wrap in quotes if contains spaces
        if (std.mem.indexOf(u8, arg, " ") != null) {
            try cmd.appendSlice(allocator, "\"");
            try cmd.appendSlice(allocator, arg);
            try cmd.appendSlice(allocator, "\"");
        } else {
            try cmd.appendSlice(allocator, arg);
        }
    }

    // Create temp files for stdout/stderr
    const stdout_path = try std.fmt.allocPrint(allocator, "/tmp/scip-cli-stdout-{d}", .{c.getpid()});
    defer allocator.free(stdout_path);
    const stderr_path = try std.fmt.allocPrint(allocator, "/tmp/scip-cli-stderr-{d}", .{c.getpid()});
    defer allocator.free(stderr_path);

    // Add redirects
    try cmd.appendSlice(allocator, " > ");
    try cmd.appendSlice(allocator, stdout_path);
    try cmd.appendSlice(allocator, " 2> ");
    try cmd.appendSlice(allocator, stderr_path);

    // Null-terminate for C
    const cmd_z = try allocator.allocSentinel(u8, cmd.items.len, 0);
    @memcpy(cmd_z[0..cmd.items.len], cmd.items);
    defer allocator.free(cmd_z);

    // Execute
    const exit_code = c.system(cmd_z.ptr);

    // Read stdout
    const stdout_content = read_file_or_empty(allocator, stdout_path);
    // Read stderr
    const stderr_content = read_file_or_empty(allocator, stderr_path);

    // Cleanup temp files
    _ = c.unlink(stdout_path.ptr);
    _ = c.unlink(stderr_path.ptr);

    return .{
        .exit_code = @intCast(exit_code),
        .stdout = stdout_content,
        .stderr = stderr_content,
    };
}

fn read_file_or_empty(allocator: std.mem.Allocator, path: []const u8) []const u8 {
    const path_z = allocator.allocSentinel(u8, path.len, 0) catch return "";
    @memcpy(path_z[0..path.len], path);
    defer allocator.free(path_z);

    const file = c.fopen(path_z.ptr, "r") orelse return "";
    defer _ = c.fclose(file);

    // Get file size
    _ = c.fseek(file, 0, c.SEEK_END);
    const size = c.ftell(file);
    _ = c.fseek(file, 0, c.SEEK_SET);

    if (size <= 0) return "";

    const buf = allocator.alloc(u8, @intCast(size)) catch return "";
    const read = c.fread(buf.ptr, 1, @intCast(size), file);
    if (read != @as(usize, @intCast(size))) {
        allocator.free(buf);
        return "";
    }

    return buf;
}

fn run_with_fallback(allocator: std.mem.Allocator, binary: []const u8, npx_package: []const u8, cwd: []const u8, args: []const []const u8, node_options: ?[]const u8, npx_version: ?[]const u8) !SubprocessResult {
    // Try binary first
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);

    try argv.append(allocator, binary);
    for (args) |arg| {
        try argv.append(allocator, arg);
    }

    const result = run_subprocess(allocator, argv.items, cwd, node_options) catch {
        // Fallback to npx
        debug.debug_log("Tool not found, trying npx...", .{});

        argv.clearRetainingCapacity();
        try argv.append(allocator, "npx");
        try argv.append(allocator, "-y");

        if (npx_version) |ver| {
            const spec = try std.fmt.allocPrint(allocator, "{s}@~{s}", .{ npx_package, ver });
            defer allocator.free(spec);
            try argv.append(allocator, spec);
        } else {
            try argv.append(allocator, npx_package);
        }

        for (args) |arg| {
            try argv.append(allocator, arg);
        }

        return run_subprocess(allocator, argv.items, cwd, node_options);
    };

    // Check if binary not found and we should try npx
    if (result.exit_code == 127 or std.mem.indexOf(u8, result.stderr, "not found") != null) {
        debug.debug_log("Tool not found, trying npx...", .{});

        argv.clearRetainingCapacity();
        try argv.append(allocator, "npx");
        try argv.append(allocator, "-y");

        if (npx_version) |ver| {
            const spec = try std.fmt.allocPrint(allocator, "{s}@~{s}", .{ npx_package, ver });
            defer allocator.free(spec);
            try argv.append(allocator, spec);
        } else {
            try argv.append(allocator, npx_package);
        }

        for (args) |arg| {
            try argv.append(allocator, arg);
        }

        allocator.free(result.stdout);
        allocator.free(result.stderr);

        return run_subprocess(allocator, argv.items, cwd, node_options);
    }

    return result;
}

fn convert_scip_to_db(allocator: std.mem.Allocator, scip_path: []const u8, db_path: []const u8, exclude_globs: []const []const u8) !void {
    const scip_binary = try scip_tool.ensure_scip_binary(allocator);

    const argv = [_][]const u8{ scip_binary, "expt-convert", std.fs.path.basename(scip_path), "--output", std.fs.path.basename(db_path) };
    var result = try run_subprocess(allocator, &argv, std.fs.path.dirname(db_path) orelse ".", null);
    defer result.deinit(allocator);

    if (!result.success()) {
        return error.ConvertFailed;
    }

    try postprocess_index(allocator, db_path, null, exclude_globs);
}

fn prune_excluded_documents(allocator: std.mem.Allocator, db: *sql.Db, exclude_globs: []const []const u8) !void {
    if (exclude_globs.len == 0) return;

    const sql_str = "SELECT id, relative_path FROM documents";
    var stmt = try db.prepare(sql_str);
    defer stmt.deinit();

    var exclude_ids: std.ArrayList(i64) = .empty;
    defer exclude_ids.deinit(allocator);

    while (try stmt.step()) {
        const doc_id = stmt.columnInt64(0);
        const path = stmt.columnText(1);
        if (exclude_globs_mod.path_matches_any_glob(path, exclude_globs)) {
            try exclude_ids.append(allocator, doc_id);
        }
    }
    if (exclude_ids.items.len == 0) return;

    var id_list: std.ArrayList(u8) = .empty;
    defer id_list.deinit(allocator);
    for (exclude_ids.items, 0..) |doc_id, idx| {
        if (idx > 0) try id_list.appendSlice(allocator, ",");
        const num = try std.fmt.allocPrint(allocator, "{d}", .{doc_id});
        defer allocator.free(num);
        try id_list.appendSlice(allocator, num);
    }
    const not_in = try std.fmt.allocPrint(allocator, " WHERE id NOT IN ({s})", .{id_list.items});
    defer allocator.free(not_in);

    try db.debug_execute(
        \\CREATE TABLE documents_new (
        \\    id INTEGER PRIMARY KEY,
        \\    relative_path TEXT NOT NULL UNIQUE
        \\)
    );
    const insert_docs = try std.fmt.allocPrint(allocator, "INSERT INTO documents_new (id, relative_path) SELECT id, relative_path FROM documents{s}", .{not_in});
    defer allocator.free(insert_docs);
    try db.debug_execute(insert_docs);
    try db.debug_execute("DROP TABLE documents");
    try db.debug_execute("ALTER TABLE documents_new RENAME TO documents");

    const chunks_exist = db.query_single(allocator, "SELECT 1 FROM sqlite_master WHERE type='table' AND name='chunks' LIMIT 1") catch null;
    if (chunks_exist != null) {
        try db.debug_execute(
            \\CREATE TABLE chunks_new (
            \\    id INTEGER PRIMARY KEY,
            \\    document_id INTEGER NOT NULL,
            \\    chunk_index INTEGER NOT NULL,
            \\    start_line INTEGER NOT NULL,
            \\    end_line INTEGER NOT NULL,
            \\    occurrences BLOB NOT NULL
            \\)
        );
        try db.debug_execute(
            \\INSERT INTO chunks_new SELECT c.* FROM chunks c JOIN documents d ON c.document_id = d.id
        );
        try db.debug_execute("DROP TABLE chunks");
        try db.debug_execute("ALTER TABLE chunks_new RENAME TO chunks");
    }

    const mentions_exist = db.query_single(allocator, "SELECT 1 FROM sqlite_master WHERE type='table' AND name='mentions' LIMIT 1") catch null;
    if (mentions_exist != null) {
        try db.debug_execute(
            \\CREATE TABLE mentions_new (
            \\    chunk_id INTEGER NOT NULL,
            \\    symbol_id INTEGER NOT NULL,
            \\    role INTEGER NOT NULL,
            \\    PRIMARY KEY (chunk_id, symbol_id, role)
            \\)
        );
        try db.debug_execute(
            \\INSERT INTO mentions_new (chunk_id, symbol_id, role)
            \\SELECT m.chunk_id, m.symbol_id, m.role
            \\FROM mentions m
            \\JOIN chunks c ON c.id = m.chunk_id
        );
        try db.debug_execute("DROP TABLE mentions");
        try db.debug_execute("ALTER TABLE mentions_new RENAME TO mentions");
    }

    const defn_exist = db.query_single(allocator, "SELECT 1 FROM sqlite_master WHERE type='table' AND name='defn_enclosing_ranges' LIMIT 1") catch null;
    if (defn_exist != null) {
        try db.debug_execute(
            \\CREATE TABLE defn_enclosing_ranges_new (
            \\    id INTEGER PRIMARY KEY,
            \\    document_id INTEGER NOT NULL,
            \\    symbol_id INTEGER NOT NULL,
            \\    start_line INTEGER NOT NULL,
            \\    start_char INTEGER NOT NULL,
            \\    end_line INTEGER NOT NULL,
            \\    end_char INTEGER NOT NULL
            \\)
        );
        try db.debug_execute(
            \\INSERT INTO defn_enclosing_ranges_new (
            \\    id, document_id, symbol_id, start_line, start_char, end_line, end_char
            \\)
            \\SELECT d.id, d.document_id, d.symbol_id, d.start_line, d.start_char, d.end_line, d.end_char
            \\FROM defn_enclosing_ranges d
            \\JOIN documents doc ON doc.id = d.document_id
        );
        try db.debug_execute("DROP TABLE defn_enclosing_ranges");
        try db.debug_execute("ALTER TABLE defn_enclosing_ranges_new RENAME TO defn_enclosing_ranges");
    }

    try db.debug_execute(
        \\CREATE TABLE global_symbols_new (
        \\    id INTEGER PRIMARY KEY,
        \\    symbol TEXT NOT NULL UNIQUE,
        \\    display_name TEXT,
        \\    kind INTEGER
        \\)
    );
    try db.debug_execute(
        \\INSERT INTO global_symbols_new (id, symbol, display_name, kind)
        \\SELECT g.id, g.symbol, g.display_name, g.kind
        \\FROM global_symbols g
        \\WHERE EXISTS (SELECT 1 FROM defn_enclosing_ranges d WHERE d.symbol_id = g.id)
        \\   OR EXISTS (SELECT 1 FROM mentions m WHERE m.symbol_id = g.id)
    );
    try db.debug_execute("DROP TABLE global_symbols");
    try db.debug_execute("ALTER TABLE global_symbols_new RENAME TO global_symbols");

    if (mentions_exist != null) {
        try db.debug_execute(
            \\CREATE TABLE mentions_new (
            \\    chunk_id INTEGER NOT NULL,
            \\    symbol_id INTEGER NOT NULL,
            \\    role INTEGER NOT NULL,
            \\    PRIMARY KEY (chunk_id, symbol_id, role)
            \\)
        );
        try db.debug_execute(
            \\INSERT INTO mentions_new (chunk_id, symbol_id, role)
            \\SELECT m.chunk_id, m.symbol_id, m.role
            \\FROM mentions m
            \\JOIN global_symbols g ON g.id = m.symbol_id
        );
        try db.debug_execute("DROP TABLE mentions");
        try db.debug_execute("ALTER TABLE mentions_new RENAME TO mentions");
    }

    if (defn_exist != null) {
        try db.debug_execute(
            \\CREATE TABLE defn_enclosing_ranges_new (
            \\    id INTEGER PRIMARY KEY,
            \\    document_id INTEGER NOT NULL,
            \\    symbol_id INTEGER NOT NULL,
            \\    start_line INTEGER NOT NULL,
            \\    start_char INTEGER NOT NULL,
            \\    end_line INTEGER NOT NULL,
            \\    end_char INTEGER NOT NULL
            \\)
        );
        try db.debug_execute(
            \\INSERT INTO defn_enclosing_ranges_new (
            \\    id, document_id, symbol_id, start_line, start_char, end_line, end_char
            \\)
            \\SELECT d.id, d.document_id, d.symbol_id, d.start_line, d.start_char, d.end_line, d.end_char
            \\FROM defn_enclosing_ranges d
            \\JOIN global_symbols g ON g.id = d.symbol_id
        );
        try db.debug_execute("DROP TABLE defn_enclosing_ranges");
        try db.debug_execute("ALTER TABLE defn_enclosing_ranges_new RENAME TO defn_enclosing_ranges");
    }
}

fn postprocess_index(allocator: std.mem.Allocator, db_path: []const u8, keep_external: ?bool, exclude_globs: []const []const u8) !void {
    var db = try sql.Db.open(db_path);
    defer db.close();

    const effective = if (keep_external) |v| v else blk: {
        if (c.getenv("SCIP_CLI_KEEP_EXTERNAL")) |env_val| {
            const val = std.mem.span(env_val);
            break :blk std.mem.eql(u8, val, "1");
        }
        break :blk false;
    };

    try prune_excluded_documents(allocator, &db, exclude_globs);
    try trim_unused_columns(&db, effective);
    try trim_mentions_to_known_symbols(allocator, &db);
    try trim_defn_to_known_symbols(allocator, &db);
}

fn trim_unused_columns(db: *sql.Db, keep_external: bool) !void {
    try db.debug_execute(
        \\CREATE TABLE documents_new (
        \\    id INTEGER PRIMARY KEY,
        \\    relative_path TEXT NOT NULL UNIQUE
        \\)
    );
    try db.debug_execute("INSERT INTO documents_new SELECT id, relative_path FROM documents");
    try db.debug_execute("DROP TABLE documents");
    try db.debug_execute("ALTER TABLE documents_new RENAME TO documents");

    const exclude = symbols.sql_exclude_variable_symbols("symbol");

    // Build the WHERE clause: exclude variables AND optionally require definitions
    const where_clause: []const u8 = if (keep_external) blk: {
        break :blk exclude;
    } else blk: {
        // Keep symbols that are either:
        // 1. Defined in the project (have defn_enclosing_ranges entries)
        // 2. Structural symbols needed for type analysis (type literals, parameters)
        // 3. Functions/methods (even without defs, they may be project code)
        const extra =
            \\ AND (EXISTS (SELECT 1 FROM defn_enclosing_ranges der WHERE der.symbol_id = global_symbols.id)
            \\  OR symbol LIKE '%typeLiteral%'
            \\  OR symbol LIKE '%).(%'
            \\  OR symbol LIKE '%().%')
        ;
        const joined = std.heap.page_allocator.alloc(u8, exclude.len + extra.len) catch return error.OutOfMemory;
        @memcpy(joined[0..exclude.len], exclude);
        @memcpy(joined[exclude.len..], extra);
        break :blk joined;
    };
    defer if (!keep_external) std.heap.page_allocator.free(where_clause);

    const insert_sql = try std.fmt.allocPrint(std.heap.page_allocator,
        \\INSERT INTO global_symbols_new
        \\SELECT id, symbol, display_name, kind FROM global_symbols
        \\WHERE {s}
    , .{where_clause});
    defer std.heap.page_allocator.free(insert_sql);

    try db.debug_execute("CREATE TABLE global_symbols_new (" ++
        "id INTEGER PRIMARY KEY, " ++
        "symbol TEXT NOT NULL UNIQUE, " ++
        "display_name TEXT, " ++
        "kind INTEGER)");

    try db.debug_execute(insert_sql);
    try db.debug_execute("DROP TABLE global_symbols");
    try db.debug_execute("ALTER TABLE global_symbols_new RENAME TO global_symbols");
}

fn trim_mentions_to_known_symbols(allocator: std.mem.Allocator, db: *sql.Db) !void {
    // Check if mentions table exists
    const check_sql = "SELECT 1 FROM sqlite_master WHERE type='table' AND name='mentions' LIMIT 1";
    const exists = db.query_single(allocator, check_sql) catch null;

    if (exists == null) return;

    try db.debug_execute(
        \\CREATE TABLE mentions_new (
        \\    chunk_id INTEGER NOT NULL,
        \\    symbol_id INTEGER NOT NULL,
        \\    role INTEGER NOT NULL,
        \\    PRIMARY KEY (chunk_id, symbol_id, role)
        \\)
    );
    try db.debug_execute(
        \\INSERT INTO mentions_new (chunk_id, symbol_id, role)
        \\SELECT m.chunk_id, m.symbol_id, m.role
        \\FROM mentions m
        \\JOIN global_symbols g ON g.id = m.symbol_id
    );
    try db.debug_execute("DROP TABLE mentions");
    try db.debug_execute("ALTER TABLE mentions_new RENAME TO mentions");
}

fn trim_defn_to_known_symbols(allocator: std.mem.Allocator, db: *sql.Db) !void {
    const check_sql = "SELECT 1 FROM sqlite_master WHERE type='table' AND name='defn_enclosing_ranges' LIMIT 1";
    const exists = db.query_single(allocator, check_sql) catch null;

    if (exists == null) return;

    try db.debug_execute(
        \\CREATE TABLE defn_enclosing_ranges_new (
        \\    id INTEGER PRIMARY KEY,
        \\    document_id INTEGER NOT NULL,
        \\    symbol_id INTEGER NOT NULL,
        \\    start_line INTEGER NOT NULL,
        \\    start_char INTEGER NOT NULL,
        \\    end_line INTEGER NOT NULL,
        \\    end_char INTEGER NOT NULL
        \\)
    );
    try db.debug_execute(
        \\INSERT INTO defn_enclosing_ranges_new (
        \\    id, document_id, symbol_id, start_line, start_char, end_line, end_char
        \\)
        \\SELECT d.id, d.document_id, d.symbol_id, d.start_line, d.start_char, d.end_line, d.end_char
        \\FROM defn_enclosing_ranges d
        \\JOIN global_symbols g ON g.id = d.symbol_id
    );
    try db.debug_execute("DROP TABLE defn_enclosing_ranges");
    try db.debug_execute("ALTER TABLE defn_enclosing_ranges_new RENAME TO defn_enclosing_ranges");
}

pub fn index_workers() usize {
    if (c.getenv("SCIP_CLI_INDEX_WORKERS")) |env_val| {
        return std.fmt.parseInt(usize, std.mem.span(env_val), 10) catch return default_index_workers();
    }
    return default_index_workers();
}

fn index_one_ts_project(allocator: std.mem.Allocator, root: []const u8, proj: []const u8, work_dir: []const u8, node_options: ?[]const u8, exclude_globs: []const []const u8) !struct { label: []const u8, db_path: ?[]const u8, error_msg: ?[]const u8 } {
    try cache.mkdir_p(allocator, work_dir);

    const label = if (std.mem.eql(u8, proj, ".")) try allocator.dupe(u8, ".") else try allocator.dupe(u8, proj);
    const part_scip = try std.fs.path.join(allocator, &.{ work_dir, "index.scip" });
    defer allocator.free(part_scip);

    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(allocator);

    try args.append(allocator, "index");
    try args.append(allocator, "--output");
    try args.append(allocator, part_scip);

    const tsconfig_path = try std.fs.path.join(allocator, &.{ root, "tsconfig.json" });
    defer allocator.free(tsconfig_path);

    const tsconfig_path_z = try allocator.allocSentinel(u8, tsconfig_path.len, 0);
    @memcpy(tsconfig_path_z[0..tsconfig_path.len], tsconfig_path);
    defer allocator.free(tsconfig_path_z);

    if (c.access(tsconfig_path_z.ptr, c.F_OK) == 0) {
        try args.append(allocator, "--infer-tsconfig");
    }

    try args.append(allocator, proj);

    var result = run_with_fallback(allocator, "scip-typescript", "@sourcegraph/scip-typescript", root, args.items, node_options, SCIP_TYPESCRIPT_VERSION) catch {
        return .{ .label = label, .db_path = null, .error_msg = try allocator.dupe(u8, "indexing failed") };
    };
    defer result.deinit(allocator);

    if (!result.success()) {
        return .{ .label = label, .db_path = null, .error_msg = try allocator.dupe(u8, "indexing failed") };
    }

    const work_db = try std.fs.path.join(allocator, &.{ work_dir, "index.db" });
    try convert_scip_to_db(allocator, part_scip, work_db, exclude_globs);

    return .{ .label = label, .db_path = work_db, .error_msg = null };
}

pub fn get_db(allocator: std.mem.Allocator, project_root: ?[]const u8) !*sql.Db {
    const root = project_root orelse (try project.find_project_root(allocator, null)) orelse return error.ProjectNotFound;

    if (try cache.find_db(allocator, root)) |db_path| {
        defer allocator.free(db_path);
        const db_ptr = try allocator.create(sql.Db);
        db_ptr.* = try sql.Db.open(db_path);
        db_ptr.configure_read_connection();
        return db_ptr;
    }

    // Need to index
    const root_resolved = try project.find_project_root_and_language(allocator, project_root);
    if (root_resolved.root == null) return error.ProjectNotFound;
    if (root_resolved.lang == null) return error.NoSupportedLanguage;
    defer if (project_root == null) allocator.free(root_resolved.root.?);

    const cache_dir = try cache.get_cache_dir(allocator, root_resolved.root.?);
    defer allocator.free(cache_dir);

    // Acquire lock and index
    try cache.index_build_lock(allocator, cache_dir);

    // Check again after acquiring lock
    if (try cache.find_db(allocator, root)) |db_path| {
        defer allocator.free(db_path);
        const db_ptr = try allocator.create(sql.Db);
        db_ptr.* = try sql.Db.open(db_path);
        db_ptr.configure_read_connection();
        return db_ptr;
    }

    try cache.cleanup_in_progress_index(allocator, cache_dir);

    _ = try index_project(allocator, root_resolved.root.?, root_resolved.lang.?, cache_dir, true, false);
    try cache.promote_next_index(allocator, cache_dir);

    if (true) {
        const log_path = try cache.index_db_path(allocator, cache_dir, false);
        defer allocator.free(log_path);
        try log_index_complete(allocator, log_path, @tagName(root_resolved.lang.?), null, 0, null);
    }

    const final_db_path = try cache.find_db(allocator, root) orelse return error.NoIndexAfterBuild;
    defer allocator.free(final_db_path);
    const db_ptr = try allocator.create(sql.Db);
    db_ptr.* = try sql.Db.open(final_db_path);
    db_ptr.configure_read_connection();
    return db_ptr;
}

pub fn index_project(allocator: std.mem.Allocator, root: []const u8, lang: project.Language, cache_dir: []const u8, replace: bool, log: bool) ![]const u8 {
    try cache.mkdir_p(allocator, cache_dir);
    const root_resolved = try cache.realpath_alloc(allocator, root);
    defer allocator.free(root_resolved);

    const env = try indexer_env(allocator, root_resolved);
    defer allocator.free(env);

    const exclude_globs = try exclude_globs_mod.resolve_exclude_globs(allocator, root_resolved);
    defer {
        for (exclude_globs) |g| allocator.free(g);
        allocator.free(exclude_globs);
    }

    if (lang == .typescript) {
        const projects = try typescript_projects(allocator, root_resolved);
        defer {
            for (projects) |p| allocator.free(p);
            allocator.free(projects);
        }

        return try index_typescript(allocator, root_resolved, cache_dir, projects, env, replace, exclude_globs);
    }

    // Python or other languages
    // Create tmp directory using C interop
    try cache.mkdir_p(allocator, "tmp");

    const index_scip = try std.fs.path.join(allocator, &.{ "tmp", "index.scip" });
    defer allocator.free(index_scip);

    if (lang == .python) {
        const args = [_][]const u8{ "index", ".", "--output", index_scip };
        var result = try run_with_fallback(allocator, "scip-python", "@sourcegraph/scip-python", root_resolved, &args, env, SCIP_PYTHON_VERSION);
        defer result.deinit(allocator);

        if (!result.success()) {
            return error.IndexingFailed;
        }
    } else {
        return error.UnsupportedLanguage;
    }

    const out = try cache.index_db_path(allocator, cache_dir, replace);
    try convert_scip_to_db(allocator, index_scip, out, exclude_globs);

    if (log) {
        try log_index_complete(allocator, out, @tagName(lang), null, 0, null);
    }

    return out;
}

fn index_typescript(allocator: std.mem.Allocator, root: []const u8, cache_dir: []const u8, projects: []const []const u8, node_options: ?[]const u8, replace: bool, exclude_globs: []const []const u8) ![]const u8 {
    const output_db = try cache.index_db_path(allocator, cache_dir, replace);
    const workers = index_workers();
    const use_parallel = projects.len > 1 and workers > 1;

    var part_dbs: std.ArrayList([]const u8) = .empty;
    defer {
        for (part_dbs.items) |p| allocator.free(p);
        part_dbs.deinit(allocator);
    }

    var skipped: usize = 0;
    const total = projects.len;
    const show_progress = total > PROGRESS_LOG_MIN_PROJECTS;

    if (show_progress and use_parallel) {
        std.debug.print("Indexing {d} TypeScript projects ({d} workers; merge is serial)...\n", .{ total, workers });
    }

    if (use_parallel) {
        // Parallel indexing - for now, just run sequentially since Thread.Pool is gone in 0.17.0-dev
        // TODO: Implement proper parallel execution with std.Thread.spawn if needed
        var completed: usize = 0;
        for (projects, 0..) |proj, idx| {
            const work_dir = try std.fmt.allocPrint(allocator, "tmp/part-{d}", .{idx + 1});
            defer allocator.free(work_dir);

            const result = try index_one_ts_project(allocator, root, proj, work_dir, node_options, exclude_globs);
            defer allocator.free(result.label);
            if (result.error_msg) |msg| {
                defer allocator.free(msg);
                skipped += 1;
                std.debug.print("Warning: skipped {s}: {s}\n", .{ result.label, msg });
            } else if (result.db_path) |db_path| {
                try part_dbs.append(allocator, db_path);
                completed += 1;
                if (show_progress) {
                    std.debug.print("Indexed {d}/{d}: {s}\n", .{ completed, total, result.label });
                }
            }
        }
    } else {
        // Sequential indexing
        for (projects, 0..) |proj, idx| {
            const label = if (std.mem.eql(u8, proj, ".")) try allocator.dupe(u8, ".") else try allocator.dupe(u8, proj);
            defer allocator.free(label);

            if (show_progress) {
                std.debug.print("Indexing {d}/{d}: {s}\n", .{ idx + 1, total, label });
            }

            const work_dir = try std.fmt.allocPrint(allocator, "tmp/part-{d}", .{idx + 1});
            defer allocator.free(work_dir);

            const result = try index_one_ts_project(allocator, root, proj, work_dir, node_options, exclude_globs);
            defer allocator.free(result.label);

            if (result.error_msg) |msg| {
                defer allocator.free(msg);
                skipped += 1;
                std.debug.print("Warning: skipped {s}: {s}\n", .{ result.label, msg });
                continue;
            }

            if (result.db_path) |db_path| {
                try part_dbs.append(allocator, db_path);
            }
        }
    }

    if (part_dbs.items.len == 0) {
        return error.IndexingFailed;
    }

    if (part_dbs.items.len == 1) {
        try cache.copy_file(allocator, part_dbs.items[0], output_db);
    } else {
        try merge.merge_sqlite_indexes(allocator, part_dbs.items, output_db);
    }

    return output_db;
}
