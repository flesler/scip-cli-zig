const std = @import("std");

pub fn debug_log(comptime fmt: []const u8, args: anytype) void {
    const c = @import("c");
    if (c.getenv("SCIP_CLI_DEBUG") != null) {
        std.debug.print(fmt ++ "\n", args);
    }
}
