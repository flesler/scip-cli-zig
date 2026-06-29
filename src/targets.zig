const std = @import("std");

pub fn looks_like_file_target(target: []const u8) bool {
    if (std.mem.indexOf(u8, target, "/") != null or std.mem.indexOf(u8, target, "\\") != null) {
        return true;
    }
    
    const extensions = [_][]const u8{ ".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".py" };
    const target_lower = std.ascii.toLower(target);
    
    for (extensions) |ext| {
        if (target_lower.len >= ext.len and std.mem.eql(u8, target_lower[target_lower.len - ext.len ..], ext)) {
            return true;
        }
    }
    
    return false;
}

test "looks_like_file_target" {
    try std.testing.expect(looks_like_file_target("src/main.ts"));
    try std.testing.expect(looks_like_file_target("src/main.tsx"));
    try std.testing.expect(looks_like_file_target("src/main.js"));
    try std.testing.expect(looks_like_file_target("src/main.py"));
    try std.testing.expect(looks_like_file_target("src/main.TS"));
    try std.testing.expect(looks_like_file_target("src/app/main.ts"));
    try std.testing.expect(looks_like_file_target("src\\app\\main.ts"));
    try std.testing.expect(!looks_like_file_target("Transcriber.getMatch"));
    try std.testing.expect(!looks_like_file_target("MyClass"));
    try std.testing.expect(!looks_like_file_target("function_name"));
}
