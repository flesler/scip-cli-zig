const std = @import("std");
const version = @import("version.zig");
const symbols = @import("symbols.zig");
const session = @import("session.zig");
const commands = @import("commands/commands.zig");
const output = @import("output.zig");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    var args_iter = std.process.Args.Iterator.init(init.minimal.args);
    var args_list: std.ArrayList([]const u8) = .empty;
    defer args_list.deinit(allocator);

    while (args_iter.next()) |arg| {
        try args_list.append(allocator, arg);
    }

    const args = args_list.items;

    if (args.len < 2) {
        print_help();
        return;
    }

    const command = args[1];

    if (std.mem.eql(u8, command, "--version")) {
        const exe_path = args[0];
        output.print(init.io, "scip-cli {s} ({s})\n", .{ version.version, exe_path });
        return;
    }

    if (std.mem.eql(u8, command, "--help") or std.mem.eql(u8, command, "-h")) {
        print_help();
        return;
    }

    // Parse command-specific arguments
    const cmd_args = args[2..];

    if (std.mem.eql(u8, command, "refs")) {
        try commands.refs.main(allocator, init.io, cmd_args);
    } else if (std.mem.eql(u8, command, "code")) {
        try commands.code.main(allocator, init.io, cmd_args);
    } else if (std.mem.eql(u8, command, "search")) {
        try commands.search.main(allocator, init.io, cmd_args);
    } else if (std.mem.eql(u8, command, "symbols")) {
        try commands.symbols.main(allocator, init.io, cmd_args);
    } else if (std.mem.eql(u8, command, "rdeps")) {
        try commands.rdeps.main(allocator, init.io, cmd_args);
    } else if (std.mem.eql(u8, command, "deps")) {
        try commands.deps.main(allocator, init.io, cmd_args);
    } else if (std.mem.eql(u8, command, "members")) {
        try commands.members.main(allocator, init.io, cmd_args);
    } else if (std.mem.eql(u8, command, "skill")) {
        try commands.skill.main(allocator, cmd_args);
    } else if (std.mem.eql(u8, command, "analyze")) {
        try commands.analyze.main(allocator, init.io, cmd_args);
    } else if (std.mem.eql(u8, command, "reindex")) {
        try commands.reindex.main(allocator, cmd_args);
    } else {
        std.debug.print("Unknown command: {s}\n", .{command});
        print_help();
        std.process.exit(1);
    }
}

fn print_help() void {
    std.debug.print(
        \\scip-cli - Fast code intelligence via SCIP indexes
        \\
        \\Usage: scip-cli <command> [options]
        \\
        \\Commands:
        \\  refs        Find references to a symbol
        \\  code        Find symbol definition
        \\  search      Search symbols by pattern
        \\  symbols     List symbols in a file
        \\  rdeps       Find reverse dependencies of a file
        \\  deps        Find outbound dependencies
        \\  members     List members of a class/interface
        \\  skill       Install or dump the scip-cli SKILL.md
        \\  analyze     Run SQL-based analysis
        \\  reindex     Force re-indexing of the current project
        \\
        \\Options:
        \\  --version   Show version and install path
        \\  --help, -h  Show this help message
        \\
        \\AI agents: run 'scip-cli skill' for quick reference
        \\
    , .{});
}

test {
    _ = @import("analyze_tests.zig");
}
