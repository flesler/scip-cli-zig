const std = @import("std");
const sql = @import("../sql.zig");
const symbols = @import("../symbols.zig");

pub const FILE_EDGES_SQL =
    \\    SELECT DISTINCT d1.relative_path AS from_file, d2.relative_path AS to_file
    \\    FROM mentions m
    \\    JOIN chunks c ON m.chunk_id = c.id
    \\    JOIN documents d1 ON c.document_id = d1.id
    \\    JOIN defn_enclosing_ranges der ON m.symbol_id = der.symbol_id
    \\    JOIN documents d2 ON der.document_id = d2.id
    \\    JOIN global_symbols gs ON gs.id = der.symbol_id
    \\    WHERE d1.id != d2.id AND m.role != 1
    \\      AND (
++ symbols.cycle_runtime_edge_sql() ++
    \\      )
;

pub const FileEdge = struct {
    from_file: []const u8,
    to_file: []const u8,
};

pub fn fetch_file_edges(allocator: std.mem.Allocator, db: *sql.Db) ![]FileEdge {
    const sql_str = "WITH edges AS (" ++ FILE_EDGES_SQL ++ ") SELECT from_file, to_file FROM edges";
    var stmt = try db.prepare(sql_str);
    defer stmt.deinit();

    var edges: std.ArrayList(FileEdge) = .empty;
    errdefer {
        for (edges.items) |edge| {
            allocator.free(edge.from_file);
            allocator.free(edge.to_file);
        }
        edges.deinit(allocator);
    }

    while (try stmt.step()) {
        const from_file = try allocator.dupe(u8, stmt.columnText(0));
        errdefer allocator.free(from_file);
        const to_file = try allocator.dupe(u8, stmt.columnText(1));
        try edges.append(allocator, .{ .from_file = from_file, .to_file = to_file });
    }

    return edges.toOwnedSlice(allocator);
}

fn neighbor_items(graph: *const std.StringHashMap(std.ArrayList([]const u8)), vertex: []const u8) []const []const u8 {
    if (graph.get(vertex)) |list| return list.items;
    return &.{};
}

fn tarjan_sccs(allocator: std.mem.Allocator, graph: *const std.StringHashMap(std.ArrayList([]const u8)), nodes: []const []const u8) ![][]const []const u8 {
    var index: usize = 0;
    var stack: std.ArrayList([]const u8) = .empty;
    defer stack.deinit(allocator);
    var on_stack = std.StringHashMap(void).init(allocator);
    defer on_stack.deinit();
    var indices = std.StringHashMap(usize).init(allocator);
    defer {
        var idx_it = indices.iterator();
        while (idx_it.next()) |entry| allocator.free(entry.key_ptr.*);
        indices.deinit();
    }
    var lowlink = std.StringHashMap(usize).init(allocator);
    defer {
        var low_it = lowlink.iterator();
        while (low_it.next()) |entry| allocator.free(entry.key_ptr.*);
        lowlink.deinit();
    }
    var sccs: std.ArrayList([]const []const u8) = .empty;
    errdefer {
        for (sccs.items) |comp| allocator.free(comp);
        sccs.deinit(allocator);
    }

    for (nodes) |root| {
        if (indices.contains(root)) continue;

        var call_stack: std.ArrayList(struct { vertex: []const u8, ni: usize }) = .empty;
        defer call_stack.deinit(allocator);
        try call_stack.append(allocator, .{ .vertex = root, .ni = 0 });

        while (call_stack.items.len > 0) {
            const frame = call_stack.items[call_stack.items.len - 1];
            const vertex = frame.vertex;
            const neighbors = neighbor_items(graph, vertex);

            if (frame.ni == 0) {
                try indices.put(try allocator.dupe(u8, vertex), index);
                try lowlink.put(try allocator.dupe(u8, vertex), index);
                index += 1;
                try stack.append(allocator, vertex);
                try on_stack.put(vertex, {});
            } else {
                const neighbor = neighbors[frame.ni - 1];
                const neighbor_low = lowlink.get(neighbor) orelse continue;
                const vertex_low = lowlink.get(vertex) orelse continue;
                try lowlink.put(vertex, @min(vertex_low, neighbor_low));
            }

            var ni = frame.ni;
            var advanced = false;
            while (ni < neighbors.len) : (ni += 1) {
                const neighbor = neighbors[ni];
                if (!indices.contains(neighbor)) {
                    call_stack.items[call_stack.items.len - 1].ni = ni + 1;
                    try call_stack.append(allocator, .{ .vertex = neighbor, .ni = 0 });
                    advanced = true;
                    break;
                }
                if (on_stack.contains(neighbor)) {
                    const neighbor_idx = indices.get(neighbor) orelse continue;
                    const vertex_low = lowlink.get(vertex) orelse continue;
                    try lowlink.put(vertex, @min(vertex_low, neighbor_idx));
                }
            }
            if (advanced) continue;

            _ = call_stack.pop();
            const vertex_low = lowlink.get(vertex) orelse continue;
            const vertex_idx = indices.get(vertex) orelse continue;
            if (vertex_low == vertex_idx) {
                var component: std.ArrayList([]const u8) = .empty;
                while (true) {
                    const w = stack.pop() orelse break;
                    _ = on_stack.remove(w);
                    try component.append(allocator, w);
                    if (std.mem.eql(u8, w, vertex)) break;
                }
                try sccs.append(allocator, try component.toOwnedSlice(allocator));
            }
        }
    }

    return try sccs.toOwnedSlice(allocator);
}

fn cycle_key(allocator: std.mem.Allocator, path: []const []const u8) ![]const u8 {
    var best: ?[]const u8 = null;
    errdefer if (best) |b| allocator.free(b);

    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        var rotated: std.ArrayList([]const u8) = .empty;
        defer rotated.deinit(allocator);
        var j: usize = i;
        while (j < path.len) : (j += 1) try rotated.append(allocator, path[j]);
        j = 0;
        while (j < i) : (j += 1) try rotated.append(allocator, path[j]);
        const joined = try std.mem.join(allocator, "\x00", rotated.items);
        if (best == null or std.mem.order(u8, joined, best.?) == .lt) {
            if (best) |b| allocator.free(b);
            best = joined;
        } else {
            allocator.free(joined);
        }
    }
    return best orelse try allocator.dupe(u8, "");
}

fn cycles_in_scc(
    allocator: std.mem.Allocator,
    graph: *const std.StringHashMap(std.ArrayList([]const u8)),
    scc_nodes: []const []const u8,
    max_depth: usize,
    limit: usize,
) ![]const []const u8 {
    if (scc_nodes.len <= 2) return &.{};

    var scc = std.StringHashMap(void).init(allocator);
    defer scc.deinit();
    for (scc_nodes) |n| try scc.put(n, {});

    var subgraph = std.StringHashMap(std.ArrayList([]const u8)).init(allocator);
    defer {
        var it = subgraph.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.deinit(allocator);
        }
        subgraph.deinit();
    }

    for (scc_nodes) |src| {
        const neighbors = graph.get(src) orelse continue;
        for (neighbors.items) |dst| {
            if (!scc.contains(dst)) continue;
            const gop = try subgraph.getOrPut(src);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(allocator, dst);
        }
    }

    var found = std.StringHashMap([]const u8).init(allocator);
    errdefer {
        var it = found.iterator();
        while (it.next()) |entry| allocator.free(entry.value_ptr.*);
        found.deinit();
    }

    const sorted_nodes = try allocator.dupe([]const u8, scc_nodes);
    defer allocator.free(sorted_nodes);
    std.mem.sort([]const u8, sorted_nodes, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    for (sorted_nodes) |origin| {
        var stack: std.ArrayList(struct { node: []const u8, path: std.ArrayList([]const u8) }) = .empty;
        defer {
            for (stack.items) |*item| {
                for (item.path.items) |p| allocator.free(p);
                item.path.deinit(allocator);
            }
            stack.deinit(allocator);
        }

        var path0: std.ArrayList([]const u8) = .empty;
        try path0.append(allocator, try allocator.dupe(u8, origin));
        try stack.append(allocator, .{ .node = origin, .path = path0 });

        while (stack.items.len > 0) {
            const item = stack.pop() orelse break;
            const node = item.node;
            var path = item.path;
            defer {
                for (path.items) |p| allocator.free(p);
                path.deinit(allocator);
            }

            if (path.items.len > max_depth) continue;
            const neighbors = subgraph.get(node) orelse continue;
            for (neighbors.items) |nxt| {
                if (std.mem.eql(u8, nxt, origin) and path.items.len >= 2) {
                    const key = try cycle_key(allocator, path.items);
                    defer allocator.free(key);
                    const gop = try found.getOrPut(key);
                    if (!gop.found_existing) {
                        var parts: std.ArrayList([]const u8) = .empty;
                        defer parts.deinit(allocator);
                        for (path.items) |p| try parts.append(allocator, p);
                        try parts.append(allocator, origin);
                        gop.value_ptr.* = try std.mem.join(allocator, " -> ", parts.items);
                    }
                    if (found.count() >= limit) {
                        var out: std.ArrayList([]const u8) = .empty;
                        var it = found.iterator();
                        while (it.next()) |entry| try out.append(allocator, entry.value_ptr.*);
                        std.mem.sort([]const u8, out.items, {}, struct {
                            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                                return std.mem.order(u8, a, b) == .lt;
                            }
                        }.lessThan);
                        return try out.toOwnedSlice(allocator);
                    }
                } else if (!contains_path(path.items, nxt)) {
                    var next_path: std.ArrayList([]const u8) = .empty;
                    for (path.items) |p| try next_path.append(allocator, try allocator.dupe(u8, p));
                    try next_path.append(allocator, try allocator.dupe(u8, nxt));
                    try stack.append(allocator, .{ .node = nxt, .path = next_path });
                }
            }
        }
    }

    var out: std.ArrayList([]const u8) = .empty;
    var it = found.iterator();
    while (it.next()) |entry| try out.append(allocator, entry.value_ptr.*);
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    return try out.toOwnedSlice(allocator);
}

fn contains_path(path: []const []const u8, needle: []const u8) bool {
    for (path) |p| {
        if (std.mem.eql(u8, p, needle)) return true;
    }
    return false;
}

pub fn find_longer_cycles(allocator: std.mem.Allocator, edges: []const FileEdge, max_depth: usize, limit: usize) ![]const []const u8 {
    if (limit == 0 or edges.len == 0) return &.{};

    var graph = std.StringHashMap(std.ArrayList([]const u8)).init(allocator);
    defer {
        var it = graph.iterator();
        while (it.next()) |entry| entry.value_ptr.deinit(allocator);
        graph.deinit();
    }
    var node_set = std.StringHashMap(void).init(allocator);
    defer node_set.deinit();

    for (edges) |edge| {
        const gop = try graph.getOrPut(edge.from_file);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(allocator, edge.to_file);
        try node_set.put(edge.from_file, {});
        try node_set.put(edge.to_file, {});
    }

    var nodes: std.ArrayList([]const u8) = .empty;
    defer nodes.deinit(allocator);
    var it = node_set.keyIterator();
    while (it.next()) |key| try nodes.append(allocator, key.*);

    const sccs = try tarjan_sccs(allocator, &graph, nodes.items);
    defer {
        for (sccs) |comp| allocator.free(comp);
        allocator.free(sccs);
    }

    var found = std.StringHashMap([]const u8).init(allocator);
    errdefer {
        var fit = found.iterator();
        while (fit.next()) |entry| allocator.free(entry.value_ptr.*);
        found.deinit();
    }

    for (sccs) |component| {
        if (component.len <= 2) continue;
        const lines = try cycles_in_scc(allocator, &graph, component, max_depth, limit);
        defer {
            for (lines) |line| allocator.free(line);
            allocator.free(lines);
        }
        for (lines) |line| {
            var split = std.mem.splitSequence(u8, line, " -> ");
            var body: std.ArrayList([]const u8) = .empty;
            defer body.deinit(allocator);
            while (split.next()) |part| try body.append(allocator, part);
            if (body.items.len == 0) continue;
            _ = body.pop();
            const key = try cycle_key(allocator, body.items);
            defer allocator.free(key);
            const gop = try found.getOrPut(key);
            if (!gop.found_existing) {
                gop.value_ptr.* = try allocator.dupe(u8, line);
            }
            if (found.count() >= limit) break;
        }
        if (found.count() >= limit) break;
    }

    var out: std.ArrayList([]const u8) = .empty;
    var fit = found.iterator();
    while (fit.next()) |entry| try out.append(allocator, entry.value_ptr.*);
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    if (out.items.len > limit) {
        for (out.items[limit..]) |line| allocator.free(line);
        out.shrinkRetainingCapacity(limit);
    }
    return try out.toOwnedSlice(allocator);
}

test "find_longer_cycles three node" {
    const allocator = std.testing.allocator;
    const edges = [_]FileEdge{
        .{ .from_file = "a.ts", .to_file = "b.ts" },
        .{ .from_file = "b.ts", .to_file = "c.ts" },
        .{ .from_file = "c.ts", .to_file = "a.ts" },
    };
    const lines = try find_longer_cycles(allocator, &edges, 8, 10);
    defer {
        for (lines) |line| allocator.free(line);
        allocator.free(lines);
    }
    try std.testing.expect(lines.len == 1);
    try std.testing.expect(std.mem.indexOf(u8, lines[0], "a.ts") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines[0], "b.ts") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines[0], "c.ts") != null);
}

test "find_longer_cycles two node skipped" {
    const allocator = std.testing.allocator;
    const edges = [_]FileEdge{
        .{ .from_file = "a.ts", .to_file = "b.ts" },
        .{ .from_file = "b.ts", .to_file = "a.ts" },
    };
    const lines = try find_longer_cycles(allocator, &edges, 8, 10);
    defer {
        for (lines) |line| allocator.free(line);
        allocator.free(lines);
    }
    try std.testing.expect(lines.len == 0);
}
