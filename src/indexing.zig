const std = @import("std");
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
    const stat = std.fs.cwd().statFile(db_path) catch return try allocator.dupe(u8, "unknown");
    const nbytes = stat.size;
    
    if (nbytes < 1024) {
        return std.fmt.allocPrint(allocator, "{d} B", .{nbytes});
    }
    if (nbytes < 1024 * 1024) {
        return std.fmt.allocPrint(allocator, "{d:.1} KB", .{@as(f64, @floatFromInt(nbytes)) / 1024.0});
    }
    return std.fmt.allocPrint(allocator, "{d:.1} MB", .{@as(f64, @floatFromInt(nbytes)) / (1024.0 * 1024.0)});
}

pub fn log_index_complete(allocator: std.mem.Allocator, db_path: []const u8, lang: []const u8, projects: ?usize, skipped: usize) !void {
    const size = try format_db_size(allocator, db_path);
    defer allocator.free(size);
    
    if (projects) |p| {
        if (p > 1) {
            if (skipped > 0) {
                std.debug.print("Indexed {s} ({s}, {s}, {d} tsconfigs, {d} skipped)\n", .{ db_path, size, lang, p, skipped });
            } else {
                std.debug.print("Indexed {s} ({s}, {s}, {d} tsconfigs)\n", .{ db_path, size, lang, p });
            }
            return;
        }
    }
    std.debug.print("Indexed {s} ({s}, {s})\n", .{ db_path, size, lang });
}

pub fn indexer_env(allocator: std.mem.Allocator, project_root: ?[]const u8) !std.process.EnvMap {
    var env = try std.process.getEnvMap(allocator);
    errdefer env.deinit(allocator);
    
    var heap_mb: []const u8 = undefined;
    var heap_mb_owned = false;
    
    if (std.posix.getenv("SCIP_CLI_MAX_HEAP_MB")) |heap_env| {
        heap_mb = heap_env;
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
    
    const node_options = env.get("NODE_OPTIONS") orelse "";
    if (std.mem.indexOf(u8, node_options, flag) == null) {
        const new_options = try std.fmt.allocPrint(allocator, "{s} {s}", .{ node_options, flag });
        defer allocator.free(new_options);
        try env.put("NODE_OPTIONS", std.mem.trim(u8, new_options, " "));
    }
    
    return env;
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
        defer merged.deinit(allocator);
        
        for (discovered) |d| {
            try merged.put(d, {});
        }
        for (configured) |c| {
            try merged.put(c, {});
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
        
        return result.toOwnedSlice();
    }
    
    return discover.discover_typescript_projects(allocator, root);
}

fn run_subprocess(allocator: std.mem.Allocator, argv: []const []const u8, cwd: []const u8, env: ?*const std.process.EnvMap) !std.process.Child.RunResult {
    var child = std.process.Child.init(argv, allocator);
    child.cwd = cwd;
    if (env) |e| child.env_map = e;
    
    return child.run(.{ .timeout_ns = INDEX_TIMEOUT * std.time.ns_per_s }) catch |err| {
        if (err == error.TimedOut) {
            std.debug.print("Error: Command timed out after {d} seconds\n", .{INDEX_TIMEOUT});
            return error.IndexingTimedOut;
        }
        return err;
    };
}

fn run_with_fallback(allocator: std.mem.Allocator, binary: []const u8, npx_package: []const u8, cwd: []const u8, args: []const []const u8, env: ?*const std.process.EnvMap, npx_version: ?[]const u8) !std.process.Child.RunResult {
    // Try binary first
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    
    try argv.append(allocator, binary);
    for (args) |arg| {
        try argv.append(allocator, arg);
    }
    
    const result = run_subprocess(allocator, argv.items, cwd, env) catch {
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
        
        return run_subprocess(allocator, argv.items, cwd, env);
    };
    
    return result;
}

fn convert_scip_to_db(allocator: std.mem.Allocator, scip_path: []const u8, db_path: []const u8) !void {
    const scip_binary = try scip_tool.ensure_scip_binary(allocator);
    
    const argv = [_][]const u8{ scip_binary, "expt-convert", scip_path, "--output", std.fs.path.basename(db_path) };
    const result = try run_subprocess(allocator, &argv, std.fs.path.dirname(db_path) orelse ".", null);
    
    if (result.term != .Exited or result.term.Exited != 0) {
        return error.ConvertFailed;
    }
    
    try postprocess_index(db_path);
}

fn postprocess_index(db_path: []const u8) !void {
    var db = try sql.Db.open(db_path);
    defer db.close();
    
    try trim_unused_columns(&db);
    try trim_mentions_to_known_symbols(&db);
    try trim_defn_to_known_symbols(&db);
}

fn trim_unused_columns(db: *sql.Db) !void {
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
    const create_sql = try std.fmt.allocPrint(std.heap.page_allocator,
        \\CREATE TABLE global_symbols_new (
        \\    id INTEGER PRIMARY KEY,
        \\    symbol TEXT NOT NULL UNIQUE,
        \\    display_name TEXT,
        \\    kind INTEGER
        \\)
    , .{});
    defer std.heap.page_allocator.free(create_sql);
    
    try db.debug_execute(create_sql);
    
    const insert_sql = try std.fmt.allocPrint(std.heap.page_allocator,
        \\INSERT INTO global_symbols_new
        \\SELECT id, symbol, display_name, kind FROM global_symbols
        \\WHERE {s}
    , .{exclude});
    defer std.heap.page_allocator.free(insert_sql);
    
    try db.debug_execute(insert_sql);
    try db.debug_execute("DROP TABLE global_symbols");
    try db.debug_execute("ALTER TABLE global_symbols_new RENAME TO global_symbols");
}

fn trim_mentions_to_known_symbols(db: *sql.Db) !void {
    // Check if mentions table exists
    const check_sql = "SELECT 1 FROM sqlite_master WHERE type='table' AND name='mentions' LIMIT 1";
    const exists = db.query_single(check_sql) catch null;
    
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

fn trim_defn_to_known_symbols(db: *sql.Db) !void {
    const check_sql = "SELECT 1 FROM sqlite_master WHERE type='table' AND name='defn_enclosing_ranges' LIMIT 1";
    const exists = db.query_single(check_sql) catch null;
    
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
    if (std.posix.getenv("SCIP_CLI_INDEX_WORKERS")) |env_val| {
        return std.fmt.parseInt(usize, env_val, 10) catch return default_index_workers();
    }
    return default_index_workers();
}

fn index_one_ts_project(allocator: std.mem.Allocator, root: []const u8, proj: []const u8, work_dir: []const u8, env: *const std.process.EnvMap) !struct { label: []const u8, db_path: ?[]const u8, error_msg: ?[]const u8 } {
    try std.fs.cwd().makePath(work_dir);
    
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
    
    if (std.fs.cwd().access(tsconfig_path, .{})) {
        try args.append(allocator, "--infer-tsconfig");
    }
    
    try args.append(allocator, proj);
    
    const result = run_with_fallback(allocator, "scip-typescript", "@sourcegraph/scip-typescript", root, args.items, env, SCIP_TYPESCRIPT_VERSION) catch {
        return .{ .label = label, .db_path = null, .error_msg = try allocator.dupe(u8, "indexing failed") };
    };
    
    if (result.term != .Exited or result.term.Exited != 0) {
        return .{ .label = label, .db_path = null, .error_msg = try allocator.dupe(u8, "indexing failed") };
    }
    
    const work_db = try std.fs.path.join(allocator, &.{ work_dir, "index.db" });
    try convert_scip_to_db(allocator, part_scip, work_db);
    
    return .{ .label = label, .db_path = work_db, .error_msg = null };
}

pub fn get_db(allocator: std.mem.Allocator, project_root: ?[]const u8) !*sql.Db {
    const root = project_root orelse (try project.find_project_root(allocator, null)) orelse return error.ProjectNotFound;
    
    if (cache.find_db(allocator, root)) |db_path| {
        var db = try sql.Db.open(db_path);
        db.configure_read_connection();
        return db;
    }
    
    // Need to index
    const root_resolved = try project.find_project_root_and_language(allocator, project_root);
    if (root_resolved.root == null) return error.ProjectNotFound;
    if (root_resolved.lang == null) return error.NoSupportedLanguage;
    
    const cache_dir = try cache.get_cache_dir(allocator, root_resolved.root.?);
    
    // Acquire lock and index
    const lock = try cache.index_build_lock(allocator, cache_dir);
    defer {
        std.posix.close(lock);
    }
    
    // Check again after acquiring lock
    if (cache.find_db(allocator, root)) |db_path| {
        var db = try sql.Db.open(db_path);
        db.configure_read_connection();
        return db;
    }
    
    try cache.cleanup_in_progress_index(allocator, cache_dir);
    
    _ = try index_project(allocator, root_resolved.root.?, root_resolved.lang.?, cache_dir, true, false);
    try cache.promote_next_index(allocator, cache_dir);
    
    if (true) {
        try log_index_complete(allocator, try cache.index_db_path(allocator, cache_dir, false), @tagName(root_resolved.lang.?), null, 0);
    }
    
    const final_db_path = cache.find_db(allocator, root) orelse return error.NoIndexAfterBuild;
    var db = try sql.Db.open(final_db_path);
    db.configure_read_connection();
    return db;
}

fn index_project(allocator: std.mem.Allocator, root: []const u8, lang: project.Language, cache_dir: []const u8, replace: bool, log: bool) ![]const u8 {
    try std.fs.cwd().makePath(cache_dir);
    const root_resolved = try std.fs.cwd().realpathAlloc(allocator, root);
    defer allocator.free(root_resolved);
    
    const env = try indexer_env(allocator, root_resolved);
    defer env.deinit(allocator);
    
    if (lang == .typescript) {
        const projects = try typescript_projects(allocator, root_resolved);
        defer {
            for (projects) |p| allocator.free(p);
            allocator.free(projects);
        }
        
        return try index_typescript(allocator, root_resolved, cache_dir, projects, &env, replace);
    }
    
    // Python or other languages
    const tmpdir = try std.fs.cwd().makeOpenPath(".tmp", .{});
    defer tmpdir.close();
    
    const index_scip = try std.fs.path.join(allocator, &.{ ".tmp", "index.scip" });
    defer allocator.free(index_scip);
    
    if (lang == .python) {
        const args = [_][]const u8{ "index", ".", "--output", index_scip };
        const result = try run_with_fallback(allocator, "scip-python", "@sourcegraph/scip-python", root_resolved, &args, &env, SCIP_PYTHON_VERSION);
        
        if (result.term != .Exited or result.term.Exited != 0) {
            return error.IndexingFailed;
        }
    } else {
        return error.UnsupportedLanguage;
    }
    
    const out = try cache.index_db_path(allocator, cache_dir, replace);
    try convert_scip_to_db(allocator, index_scip, out);
    
    if (log) {
        try log_index_complete(allocator, out, @tagName(lang), null, 0);
    }
    
    return out;
}

fn index_typescript(allocator: std.mem.Allocator, root: []const u8, cache_dir: []const u8, projects: []const []const u8, env: *const std.process.EnvMap, replace: bool) ![]const u8 {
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
        // Parallel indexing
        var pool = try std.Thread.Pool.init(allocator, .{ .n_jobs = workers });
        defer pool.deinit(allocator);
        
        var completed: usize = 0;
        for (projects, 0..) |proj, idx| {
            const work_dir = try std.fmt.allocPrint(allocator, ".tmp/part-{d}", .{idx + 1});
            defer allocator.free(work_dir);
            
            const result = try index_one_ts_project(allocator, root, proj, work_dir, env);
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
            
            const work_dir = try std.fmt.allocPrint(allocator, ".tmp/part-{d}", .{idx + 1});
            defer allocator.free(work_dir);
            
            const result = try index_one_ts_project(allocator, root, proj, work_dir, env);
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
        try std.fs.cwd().copyFile(part_dbs.items[0], std.fs.cwd(), output_db, .{});
    } else {
        try merge.merge_sqlite_indexes(allocator, part_dbs.items, output_db);
    }
    
    return output_db;
}
