const std = @import("std");

pub fn debug_log(comptime fmt: []const u8, args: anytype) void {
    if (std.posix.getenv("SCIP_CLI_DEBUG") != null) {
        std.io.getStdErr().writer().print(fmt ++ "\n", args) catch {};
    }
}
