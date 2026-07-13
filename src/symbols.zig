const std = @import("std");

pub const SymbolKind = enum {
    function,
    method,
    class,
    property,
    unknown,

    pub fn filterable_values() []const SymbolKind {
        return &.{ .function, .method, .class, .property };
    }

    pub fn toString(self: SymbolKind) []const u8 {
        return switch (self) {
            .function => "function",
            .method => "method",
            .class => "class",
            .property => "property",
            .unknown => "unknown",
        };
    }

    pub fn parseFilter(name: []const u8) ?SymbolKind {
        for (filterable_values()) |kind| {
            if (std.mem.eql(u8, name, toString(kind))) {
                return kind;
            }
        }
        return null;
    }
};

pub fn kind_sql_clause(kind: SymbolKind) []const u8 {
    return switch (kind) {
        .function => " AND gs.symbol LIKE '%().' AND gs.symbol NOT LIKE '%#%().'",
        .method => " AND gs.symbol LIKE '%#%' AND gs.symbol LIKE '%().'",
        .class => " AND gs.symbol LIKE '%#' AND gs.symbol NOT LIKE '%().'",
        .property => " AND gs.symbol LIKE '%#typeLiteral%'",
        .unknown => "",
    };
}

pub fn is_variable_symbol(symbol: []const u8) bool {
    if (std.mem.endsWith(u8, symbol, "/")) return false;
    if (std.mem.indexOf(u8, symbol, ").(") != null) return false;
    if (std.mem.indexOf(u8, symbol, "#typeLiteral") != null) return false;
    return std.mem.endsWith(u8, symbol, ".") and !std.mem.endsWith(u8, symbol, "().");
}

pub fn sql_exclude_variable_symbols(column: []const u8) []const u8 {
    _ = column;
    return "(NOT (symbol LIKE '%.' AND symbol NOT LIKE '%().' AND symbol NOT LIKE '%#typeLiteral%' AND symbol NOT LIKE '%).(%' AND symbol NOT LIKE '%/)'))";
}

pub fn is_module_symbol(symbol: []const u8) bool {
    return std.mem.endsWith(u8, symbol, "/");
}

pub fn is_type_or_interface_symbol(symbol: []const u8) bool {
    if (std.mem.endsWith(u8, symbol, "/")) return false;
    if (std.mem.endsWith(u8, symbol, "().")) return false;
    if (std.mem.indexOf(u8, symbol, "#typeLiteral") != null) return true;
    const last_slash = std.mem.lastIndexOf(u8, symbol, "/") orelse return false;
    const tail = symbol[last_slash + 1 ..];
    return std.mem.indexOf(u8, tail, "#") != null;
}

pub fn cycle_edge_type_sql() []const u8 {
    return "(gs.symbol LIKE '%().' OR gs.symbol LIKE '%/' OR (gs.symbol NOT LIKE '%#%' AND gs.symbol NOT LIKE '%#typeLiteral%'))";
}

pub fn cycle_runtime_edge_sql() []const u8 {
    return "(gs.symbol LIKE '%().' OR (gs.symbol NOT LIKE '%#%' AND gs.symbol NOT LIKE '%#typeLiteral%' AND gs.symbol NOT LIKE '%/'))";
}

pub fn infer_kind(symbol: []const u8) SymbolKind {
    if (std.mem.indexOf(u8, symbol, "#") != null and std.mem.endsWith(u8, symbol, "().")) {
        return .method;
    }
    if (std.mem.endsWith(u8, symbol, "().")) {
        return .function;
    }
    if (std.mem.endsWith(u8, symbol, "#")) {
        const last_slash = std.mem.lastIndexOf(u8, symbol, "/") orelse return .unknown;
        const name_part = symbol[last_slash + 1 .. symbol.len - 1];
        if (name_part.len > 0 and std.ascii.isUpper(name_part[0])) {
            return .class;
        }
    }
    if (std.mem.indexOf(u8, symbol, "#typeLiteral") != null and std.mem.indexOf(u8, symbol, ":") != null and std.mem.endsWith(u8, symbol, ".")) {
        return .property;
    }
    return .unknown;
}

pub fn is_noisy_symbol(symbol: []const u8) bool {
    if (std.mem.endsWith(u8, symbol, "/")) return true;
    if (std.mem.endsWith(u8, symbol, "/__init__:")) return true;
    if (std.mem.indexOf(u8, symbol, "typeLiteral") != null and infer_kind(symbol) != .property) return true;
    if (std.mem.indexOf(u8, symbol, ").(") != null) return true;
    return false;
}

pub fn symbol_like_patterns(allocator: std.mem.Allocator, leaf: []const u8) ![][]const u8 {
    var patterns: std.ArrayList([]const u8) = .empty;
    errdefer patterns.deinit(allocator);

    try patterns.append(allocator, try std.fmt.allocPrint(allocator, "%/{s}().", .{leaf}));
    try patterns.append(allocator, try std.fmt.allocPrint(allocator, "%/{s}#", .{leaf}));
    try patterns.append(allocator, try std.fmt.allocPrint(allocator, "%/{s}.", .{leaf}));
    try patterns.append(allocator, try std.fmt.allocPrint(allocator, "%#{s}().", .{leaf}));
    try patterns.append(allocator, try std.fmt.allocPrint(allocator, "%#{s}.", .{leaf}));
    try patterns.append(allocator, try std.fmt.allocPrint(allocator, "%typeLiteral%:{s}.", .{leaf}));

    return patterns.toOwnedSlice(allocator);
}

pub fn parse_qualified_name(name: []const u8, allocator: std.mem.Allocator) !struct { qualifier_parts: [][]const u8, leaf: []const u8 } {
    if (std.mem.indexOf(u8, name, ".") == null) {
        return .{ .qualifier_parts = &.{}, .leaf = name };
    }

    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(allocator);

    var it = std.mem.splitScalar(u8, name, '.');
    while (it.next()) |part| {
        try parts.append(allocator, part);
    }

    const leaf = parts.items[parts.items.len - 1];
    const qualifier_parts = try allocator.dupe([]const u8, parts.items[0 .. parts.items.len - 1]);

    return .{ .qualifier_parts = qualifier_parts, .leaf = leaf };
}

pub fn is_parameter_symbol(symbol: []const u8) bool {
    return std.mem.indexOf(u8, symbol, ").(") != null;
}

pub fn symbol_matches_qualifier(symbol: []const u8, qualifier_parts: [][]const u8, leaf: []const u8) bool {
    if (qualifier_parts.len == 0) return true;

    const last_slash = std.mem.lastIndexOf(u8, symbol, "/") orelse return false;
    const tail = symbol[last_slash + 1 ..];

    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(std.heap.page_allocator);
    for (qualifier_parts, 0..) |part, i| {
        if (i > 0) joined.append(std.heap.page_allocator, '#') catch {};
        joined.appendSlice(std.heap.page_allocator, part) catch {};
    }

    const search = std.fmt.allocPrint(std.heap.page_allocator, "{s}#{s}", .{ joined.items, leaf }) catch return false;
    defer std.heap.page_allocator.free(search);

    if (std.mem.indexOf(u8, tail, search) != null) return true;

    const container = qualifier_parts[qualifier_parts.len - 1];
    if (matches_type_literal_field(tail, container, leaf)) {
        if (qualifier_parts.len == 1) return true;
        for (qualifier_parts[0 .. qualifier_parts.len - 1]) |part| {
            if (std.mem.indexOf(u8, symbol, part) == null) return false;
        }
        return true;
    }

    const pattern2 = std.fmt.allocPrint(std.heap.page_allocator, "{s}#{s}", .{ container, leaf }) catch return false;
    defer std.heap.page_allocator.free(pattern2);

    if (std.mem.indexOf(u8, tail, pattern2) != null) {
        if (qualifier_parts.len == 1) return true;
        for (qualifier_parts[0 .. qualifier_parts.len - 1]) |part| {
            if (std.mem.indexOf(u8, symbol, part) == null) return false;
        }
        return true;
    }

    const dotted = std.mem.join(std.heap.page_allocator, ".", qualifier_parts) catch return false;
    defer std.heap.page_allocator.free(dotted);

    const pattern3 = std.fmt.allocPrint(std.heap.page_allocator, "{s}.{s}", .{ dotted, leaf }) catch return false;
    defer std.heap.page_allocator.free(pattern3);
    if (std.mem.indexOf(u8, symbol, pattern3) != null) return true;

    const pattern4 = std.fmt.allocPrint(std.heap.page_allocator, "{s}/{s}", .{ dotted, leaf }) catch return false;
    defer std.heap.page_allocator.free(pattern4);
    if (std.mem.indexOf(u8, symbol, pattern4) != null) return true;

    if (std.mem.indexOf(u8, symbol, ".py/") != null) {
        const pattern5 = std.fmt.allocPrint(std.heap.page_allocator, "{s}#{s}", .{ container, leaf }) catch return false;
        defer std.heap.page_allocator.free(pattern5);
        if (std.mem.indexOf(u8, symbol, pattern5) != null) {
            if (qualifier_parts.len == 1) return true;
            for (qualifier_parts[0 .. qualifier_parts.len - 1]) |part| {
                if (std.mem.indexOf(u8, symbol, part) == null) return false;
            }
            return true;
        }
    }

    return false;
}

fn matches_type_literal_field(tail: []const u8, container: []const u8, leaf: []const u8) bool {
    const marker = std.fmt.allocPrint(std.heap.page_allocator, "{s}#typeLiteral", .{container}) catch return false;
    defer std.heap.page_allocator.free(marker);

    const pos = std.mem.indexOf(u8, tail, marker) orelse return false;
    var i = pos + marker.len;
    while (i < tail.len and std.ascii.isDigit(tail[i])) {
        i += 1;
    }
    if (i >= tail.len or tail[i] != ':') {
        return false;
    }
    i += 1;
    if (!std.mem.startsWith(u8, tail[i..], leaf)) {
        return false;
    }
    i += leaf.len;
    return i < tail.len and tail[i] == '.';
}

pub fn extract_leaf_name(symbol: []const u8) []const u8 {
    const idx = std.mem.lastIndexOf(u8, symbol, "/");
    var leaf = if (idx) |i| symbol[i + 1 ..] else symbol;

    if (std.mem.endsWith(u8, leaf, ".")) leaf = leaf[0 .. leaf.len - 1];
    if (std.mem.endsWith(u8, leaf, "#")) leaf = leaf[0 .. leaf.len - 1];
    if (std.mem.endsWith(u8, leaf, "()")) leaf = leaf[0 .. leaf.len - 2];

    // Match Python: take the segment after the *last* ':' / '#' (nested typeLiterals).
    if (std.mem.lastIndexOf(u8, leaf, ":")) |colon_pos| {
        leaf = leaf[colon_pos + 1 ..];
    }
    if (std.mem.lastIndexOf(u8, leaf, "#")) |hash_pos| {
        leaf = leaf[hash_pos + 1 ..];
    }

    leaf = std.mem.replaceOwned(u8, std.heap.page_allocator, leaf, "`", "") catch leaf;

    if (std.mem.startsWith(u8, leaf, "<get>")) leaf = leaf[5..];
    if (std.mem.startsWith(u8, leaf, "<set>")) leaf = leaf[5..];

    return leaf;
}

pub fn extract_file_path_from_symbol(symbol: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, symbol, "`")) |backtick_pos| {
        const start = backtick_pos + 1;
        const end = std.mem.indexOfPos(u8, symbol, start, "`") orelse return null;
        const filename = symbol[start..end];

        const before = symbol[0..backtick_pos];
        var parts = std.mem.splitScalar(u8, before, ' ');
        var count: usize = 0;
        while (parts.next()) |_| : (count += 1) {}

        if (count >= 5) {
            parts = std.mem.splitScalar(u8, before, ' ');
            var dir_parts: std.ArrayList([]const u8) = .empty;
            defer dir_parts.deinit(std.heap.page_allocator);
            var i: usize = 0;
            while (parts.next()) |part| : (i += 1) {
                if (i >= 4) dir_parts.append(std.heap.page_allocator, part) catch {};
            }
            const dir_path = std.mem.join(std.heap.page_allocator, " ", dir_parts.items) catch return null;
            return std.fmt.allocPrint(std.heap.page_allocator, "{s}{s}", .{ dir_path, filename }) catch null;
        }
        return filename;
    }

    if (std.mem.indexOf(u8, symbol, ".py/")) |py_pos| {
        var end = py_pos + 4;
        while (end < symbol.len and !std.ascii.isWhitespace(symbol[end])) : (end += 1) {}
        return symbol[0..end];
    }

    return null;
}
