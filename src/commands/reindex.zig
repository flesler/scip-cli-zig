const std = @import("std");
const c = @import("c");
const sql = @import("../sql.zig");
const project = @import("../project.zig");
const cache = @import("../cache.zig");
const indexing = @import("../indexing.zig");
const paths = @import("../paths.zig");
const scope = @import("../scope.zig");
const metadata = @import("../metadata.zig");

fn monotonic_seconds() f64 {
    var ts: c.struct_timespec = undefined;
    if (c.clock_gettime(c.CLOCK_MONOTONIC, &ts) != 0) {
        return 0;
    }
    return @as(f64, @floatFromInt(ts.tv_sec)) +
        @as(f64, @floatFromInt(ts.tv_nsec)) / @as(f64, @floatFromInt(std.time.ns_per_s));
}

pub fn main(allocator: std.mem.Allocator, args: []const []const u8) !void {
    const root_lang = try project.find_project_root_and_language(allocator, null);
    if (root_lang.root == null) {
        std.debug.print("Error: Could not find project root\n", .{});
        std.process.exit(1);
    }

    const root = root_lang.root.?;
    const lang = root_lang.lang.?;

    var path_args: std.ArrayList([]const u8) = .empty;
    defer path_args.deinit(allocator);

    var tsconfig_args: std.ArrayList([]const u8) = .empty;
    defer {
        for (tsconfig_args.items) |t| allocator.free(t);
        tsconfig_args.deinit(allocator);
    }

    var with_external = false;
    var fresh = false;
    var exclude_specified = false;
    var exclude_args: std.ArrayList([]const u8) = .empty;
    defer {
        for (exclude_args.items) |e| allocator.free(e);
        exclude_args.deinit(allocator);
    }

    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--path")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("Error: --path requires a value\n", .{});
                std.process.exit(1);
            }
            try path_args.append(allocator, try allocator.dupe(u8, args[i]));
        } else if (std.mem.eql(u8, arg, "--tsconfig")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("Error: --tsconfig requires a value\n", .{});
                std.process.exit(1);
            }
            try tsconfig_args.append(allocator, try allocator.dupe(u8, args[i]));
        } else if (std.mem.eql(u8, arg, "--exclude")) {
            exclude_specified = true;
            i += 1;
            while (i < args.len and !std.mem.startsWith(u8, args[i], "--")) {
                try exclude_args.append(allocator, try allocator.dupe(u8, args[i]));
                i += 1;
            }
            continue;
        } else if (std.mem.eql(u8, arg, "--fresh")) {
            fresh = true;
        } else if (std.mem.eql(u8, arg, "--with-external")) {
            with_external = true;
        }
        i += 1;
    }

    if (with_external) {
        _ = c.setenv("SCIP_CLI_KEEP_EXTERNAL", "1", 1);
    }
    defer {
        for (path_args.items) |p| allocator.free(p);
    }

    if (path_args.items.len > 0 and tsconfig_args.items.len > 0) {
        std.debug.print("Error: reindex --path and --tsconfig cannot be combined\n", .{});
        std.process.exit(1);
    }

    if ((path_args.items.len > 0 or tsconfig_args.items.len > 0) and lang == .python) {
        const flag = if (tsconfig_args.items.len > 0) "--tsconfig" else "--path";
        std.debug.print("Error: reindex {s} is only supported for TypeScript projects\n", .{flag});
        std.process.exit(1);
    }

    if (tsconfig_args.items.len > 0) {
        std.debug.print("Error: reindex --tsconfig is not yet supported in the Zig port; use reindex with no flags or reindex --path\n", .{});
        std.process.exit(1);
    }

    var scope_update: metadata.ListUpdate = .unset;
    if (path_args.items.len > 0) {
        var scope_paths: std.ArrayList([]const u8) = .empty;
        defer {
            for (scope_paths.items) |p| allocator.free(p);
            scope_paths.deinit(allocator);
        }

        for (path_args.items) |path_arg| {
            const normalized = try paths.normalize_path_scope(allocator, path_arg, root);
            if (normalized) |n| {
                try scope_paths.append(allocator, n);
            }
        }

        scope_update = .{ .set = scope_paths.items };

        var joined: std.ArrayList([]const u8) = .empty;
        defer joined.deinit(allocator);

        for (scope_paths.items) |p| {
            try joined.append(allocator, p);
        }

        const joined_str = try std.mem.join(allocator, ", ", joined.items);
        defer allocator.free(joined_str);

        std.debug.print("Index scope: {s}\n", .{joined_str});
        std.debug.print("Warning: scoped reindex replaces the cache with only these projects; run reindex --fresh to restore the full index\n", .{});
    }

    var exclude_update: metadata.ListUpdate = .unset;
    if (exclude_specified) {
        exclude_update = .{ .set = exclude_args.items };
        if (exclude_args.items.len > 0) {
            var joined: std.ArrayList(u8) = .empty;
            defer joined.deinit(allocator);
            for (exclude_args.items, 0..) |glob, idx| {
                if (idx > 0) try joined.appendSlice(allocator, ", ");
                try joined.appendSlice(allocator, glob);
            }
            std.debug.print("Index exclude: {s}\n", .{joined.items});
        }
    }

    const cache_dir = try cache.get_cache_dir(allocator, root);
    defer allocator.free(cache_dir);

    try cache.mkdir_p(allocator, cache_dir);

    _ = try cache.index_build_lock(allocator, cache_dir);

    var result = try metadata.apply_metadata_updates(allocator, root, fresh, scope_update, exclude_update);
    defer result.deinit(allocator);

    try cache.cleanup_in_progress_index(allocator, cache_dir);

    const started = monotonic_seconds();
    const index_result = indexing.index_project(allocator, root, lang, cache_dir, true, false) catch {
        try cache.cleanup_in_progress_index(allocator, cache_dir);
        std.debug.print("Error: indexing failed\n", .{});
        std.process.exit(1);
    };
    defer allocator.free(index_result);

    const next_db = try cache.index_db_path(allocator, cache_dir, true);
    defer allocator.free(next_db);

    const next_db_z = try allocator.allocSentinel(u8, next_db.len, 0);
    @memcpy(next_db_z[0..next_db.len], next_db);
    defer allocator.free(next_db_z);

    var stat_buf: c.struct_stat = undefined;
    if (c.stat(next_db_z.ptr, &stat_buf) != 0) {
        try cache.cleanup_in_progress_index(allocator, cache_dir);
        std.debug.print("Error: No index.db found after indexing\n", .{});
        std.process.exit(1);
    }

    try cache.promote_next_index(allocator, cache_dir);

    const final_db = try cache.index_db_path(allocator, cache_dir, false);
    defer allocator.free(final_db);

    const lang_str = switch (lang) {
        .typescript => "typescript",
        .python => "python",
    };

    const elapsed_seconds = monotonic_seconds() - started;
    try indexing.log_index_complete(allocator, final_db, lang_str, null, 0, elapsed_seconds);
}
