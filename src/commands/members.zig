const std = @import("std");
const sql = @import("../sql.zig");
const session = @import("../session.zig");
const queries = @import("../queries.zig");
const output = @import("../output.zig");
const paths = @import("../paths.zig");
const symbols = @import("../symbols.zig");

pub fn main(allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len == 0) {
        std.debug.print("Error: members requires a symbol name\n", .{});
        std.process.exit(1);
    }

    var sess = try session.setup(allocator);
    defer sess.deinit(allocator);

    var path_scope: ?[]const u8 = null;
    var limit: usize = 10;
    var names_only = false;
    var symbol_name: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--path")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("Error: --path requires a value\n", .{});
                std.process.exit(1);
            }
            path_scope = try paths.normalize_path_scope(allocator, args[i], sess.project_root);
        } else if (std.mem.eql(u8, arg, "--limit")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("Error: --limit requires a value\n", .{});
                std.process.exit(1);
            }
            limit = std.fmt.parseInt(usize, args[i], 10) catch {
                std.debug.print("Error: --limit must be a positive integer\n", .{});
                std.process.exit(1);
            };
        } else if (std.mem.eql(u8, arg, "--names-only")) {
            names_only = true;
        } else {
            symbol_name = try allocator.dupe(u8, arg);
        }
        i += 1;
    }
    defer if (symbol_name) |sn| allocator.free(sn);

    if (symbol_name == null) {
        std.debug.print("Error: members requires a symbol name\n", .{});
        std.process.exit(1);
    }

    const sym = try session.resolve_one_symbol(allocator, sess.db, symbol_name.?, null, path_scope);
    defer {
        allocator.free(sym.symbol);
        allocator.free(sym.display_name);
    }

    const members = try queries.get_members(allocator, sess.db, sym.id);
    defer {
        for (members) |m| {
            allocator.free(m.symbol);
            allocator.free(m.display_name);
        }
        allocator.free(members);
    }

    if (members.len == 0) {
        std.debug.print("No members found for '{s}'\n", .{symbol_name.?});
        std.process.exit(1);
    }

    const trimmed = if (members.len > limit) members[0..limit] else members;

    for (trimmed) |member| {
        const kind = symbols.infer_kind(member.symbol);
        const kind_str = switch (kind) {
            .function => "function",
            .method => "method",
            .class => "class",
            .property => "property",
            .unknown => "unknown",
        };

        const leaf = symbols.extract_leaf_name(member.symbol);
        defer allocator.free(leaf);

        if (names_only) {
            std.debug.print("{s}\n", .{leaf});
            continue;
        }

        const line_range = try output.format_line_range(allocator, if (member.start_line) |l| @as(usize, @intCast(l)) else null, if (member.end_line) |l| @as(usize, @intCast(l)) else null, ":");
        defer allocator.free(line_range);

        std.debug.print("{s} {s} {s}\n", .{ line_range, kind_str, leaf });
    }
}
