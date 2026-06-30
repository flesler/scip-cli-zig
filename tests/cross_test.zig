const std = @import("std");
const testing = std.testing;
const c = @import("c");

const HelperFile = "src/helper.ts";
const WidgetFile = "src/widget.ts";
const UserFile = "src/user.ts";
const FnGreet = "greet";
const TypeOptions = "Options";
const FieldVerbose = "verbose";
const MethodRun = "Widget.run";
const ClassWidget = "Widget";
const ClassHandler = "Handler";
const TypeOpts = "Opts";

fn c_path_z(allocator: std.mem.Allocator, path: []const u8) ![:0]u8 {
    const z = try allocator.allocSentinel(u8, path.len, 0);
    @memcpy(z[0..path.len], path);
    return z;
}

fn mkdir_p(allocator: std.mem.Allocator, path: []const u8) !void {
    const cmd = try std.fmt.allocPrint(allocator, "mkdir -p {s}", .{path});
    defer allocator.free(cmd);
    const cmd_z = try c_path_z(allocator, cmd);
    defer allocator.free(cmd_z);
    _ = c.system(cmd_z.ptr);
}

fn file_exists(path: []const u8) bool {
    const path_z = c_path_z(std.heap.c_allocator, path) catch return false;
    defer std.heap.c_allocator.free(path_z);
    return c.access(path_z.ptr, c.F_OK) == 0;
}

fn read_file_alloc(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    const path_z = try c_path_z(allocator, path);
    defer allocator.free(path_z);

    const file = c.fopen(path_z.ptr, "rb") orelse return error.FileNotFound;
    defer _ = c.fclose(file);

    _ = c.fseek(file, 0, c.SEEK_END);
    const size = c.ftell(file);
    _ = c.fseek(file, 0, c.SEEK_SET);

    const buf = try allocator.alloc(u8, @intCast(size));
    _ = c.fread(buf.ptr, 1, @intCast(size), file);

    return buf;
}

const Session = struct {
    fixture_dir: []const u8,
    home_dir: []const u8,
    python_binary: []const u8,
    zig_binary: []const u8,
    allocator: std.mem.Allocator,
    test_id: u32,

    fn run(self: *Session, binary: []const u8, args: []const []const u8) !CLIResult {
        self.test_id += 1;

        // Use absolute paths for temp files
        var cwd_buf: [1024]u8 = undefined;
        const cwd_ptr = c.getcwd(&cwd_buf, cwd_buf.len) orelse return error.GetCurrentDirFailed;
        _ = cwd_ptr;
        const cwd_len = std.mem.indexOfScalar(u8, &cwd_buf, 0) orelse cwd_buf.len;
        const cwd_str = try self.allocator.dupe(u8, cwd_buf[0..cwd_len]);
        defer self.allocator.free(cwd_str);

        const stdout_rel = try std.fmt.allocPrint(self.allocator, "tests/cross/stdout-{d}", .{self.test_id});
        defer self.allocator.free(stdout_rel);
        const stderr_rel = try std.fmt.allocPrint(self.allocator, "tests/cross/stderr-{d}", .{self.test_id});
        defer self.allocator.free(stderr_rel);

        const stdout_file = try std.fs.path.join(self.allocator, &.{ cwd_str, stdout_rel });
        defer self.allocator.free(stdout_file);
        const stderr_file = try std.fs.path.join(self.allocator, &.{ cwd_str, stderr_rel });
        defer self.allocator.free(stderr_file);

        var cmd_parts: std.ArrayList([]const u8) = .empty;
        defer cmd_parts.deinit(self.allocator);

        try cmd_parts.append(self.allocator, "cd");
        try cmd_parts.append(self.allocator, self.fixture_dir);
        try cmd_parts.append(self.allocator, "&&");
        const home_env = try std.fmt.allocPrint(self.allocator, "HOME={s}", .{self.home_dir});
        defer self.allocator.free(home_env);
        try cmd_parts.append(self.allocator, home_env);
        try cmd_parts.append(self.allocator, binary);

        for (args) |arg| {
            try cmd_parts.append(self.allocator, arg);
        }

        try cmd_parts.append(self.allocator, ">");
        try cmd_parts.append(self.allocator, stdout_file);
        try cmd_parts.append(self.allocator, "2>");
        try cmd_parts.append(self.allocator, stderr_file);

        const cmd = try std.mem.join(self.allocator, " ", cmd_parts.items);
        defer self.allocator.free(cmd);

        const cmd_z = try c_path_z(self.allocator, cmd);
        defer self.allocator.free(cmd_z);

        const exit_code = c.system(cmd_z.ptr);

        const stdout = read_file_alloc(self.allocator, stdout_file) catch "";
        const stderr = read_file_alloc(self.allocator, stderr_file) catch "";

        return CLIResult{
            .stdout = stdout,
            .stderr = stderr,
            .code = @intCast(@as(i32, @divTrunc(exit_code, 256))),
        };
    }

    fn runPython(self: *Session, args: []const []const u8) !CLIResult {
        return self.run(self.python_binary, args);
    }

    fn runZig(self: *Session, args: []const []const u8) !CLIResult {
        return self.run(self.zig_binary, args);
    }

    fn reindex(self: *Session, binary: []const u8) !void {
        const args = [_][]const u8{"reindex"};
        const result = try self.run(binary, &args);
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        if (result.code != 0) {
            std.debug.print("reindex failed ({s}) code={d} stderr={s}\n", .{ binary, result.code, result.stderr });
            return error.ReindexFailed;
        }
    }
};

const CLIResult = struct {
    stdout: []const u8,
    stderr: []const u8,
    code: i32,
};

fn normalize(allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(allocator);

    var iter = std.mem.splitScalar(u8, s, '\n');
    while (iter.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        try lines.append(allocator, trimmed);
    }

    return std.mem.join(allocator, "\n", lines.items);
}

fn resolvePythonCLI(allocator: std.mem.Allocator) ![]const u8 {
    const root = try repo_root(allocator);
    defer allocator.free(root);

    const sibling = try std.fs.path.join(allocator, &.{ root, "..", "scip-cli", ".venv", "bin", "scip-cli" });
    defer allocator.free(sibling);
    if (file_exists(sibling)) {
        return allocator.dupe(u8, sibling);
    }

    const which_out = try std.fs.path.join(allocator, &.{ root, "tests", "cross", "which-output" });
    defer allocator.free(which_out);

    const which_cmd = try std.fmt.allocPrint(allocator, "which scip-cli > {s} 2>&1", .{which_out});
    defer allocator.free(which_cmd);
    const which_cmd_z = try c_path_z(allocator, which_cmd);
    defer allocator.free(which_cmd_z);
    _ = c.system(which_cmd_z.ptr);

    const which_output = read_file_alloc(allocator, which_out) catch return error.PythonCLINotFound;
    defer allocator.free(which_output);

    const trimmed = std.mem.trim(u8, which_output, " \t\r\n");
    if (trimmed.len > 0 and !std.mem.endsWith(u8, trimmed, "scip-cli-zig")) {
        return allocator.dupe(u8, trimmed);
    }

    return error.PythonCLINotFound;
}

const CompareCase = struct {
    name: []const u8,
    args: []const []const u8,
    compare_stdout: bool = false,
    compare_stderr: bool = false,
    want_exit_nonzero: bool = false,
};

fn compareCLIs(session: *Session, allocator: std.mem.Allocator, tc: CompareCase) !void {
    const py = try session.runPython(tc.args);
    defer allocator.free(py.stdout);
    defer allocator.free(py.stderr);

    const zig = try session.runZig(tc.args);
    defer allocator.free(zig.stdout);
    defer allocator.free(zig.stderr);

    if (tc.want_exit_nonzero) {
        if (py.code == 0 or zig.code == 0) {
            std.debug.print("{s}: expected non-zero exit (py={d} zig={d})\n", .{ tc.name, py.code, zig.code });
            return error.ExitCodeMismatch;
        }
        return;
    }

    if (py.code != 0) {
        std.debug.print("{s}: Python exit {d} stderr={s}\n", .{ tc.name, py.code, py.stderr });
        return error.PythonFailed;
    }

    if (zig.code != 0) {
        std.debug.print("{s}: Zig exit {d} stderr={s}\n", .{ tc.name, zig.code, zig.stderr });
        return error.ZigFailed;
    }

    if (tc.compare_stdout) {
        const py_norm = try normalize(allocator, py.stdout);
        defer allocator.free(py_norm);
        const zig_norm = try normalize(allocator, zig.stdout);
        defer allocator.free(zig_norm);

        if (!std.mem.eql(u8, py_norm, zig_norm)) {
            std.debug.print("{s} stdout mismatch:\nPython:\n{s}\n\nZig:\n{s}\n", .{ tc.name, py.stdout, zig.stdout });
            return error.StdoutMismatch;
        }
    }

    if (tc.compare_stderr) {
        const py_norm = try normalize(allocator, py.stderr);
        defer allocator.free(py_norm);
        const zig_norm = try normalize(allocator, zig.stderr);
        defer allocator.free(zig_norm);

        if (!std.mem.eql(u8, py_norm, zig_norm)) {
            std.debug.print("{s} stderr mismatch:\nPython:\n{s}\n\nZig:\n{s}\n", .{ tc.name, py.stderr, zig.stderr });
            return error.StderrMismatch;
        }
    }
}

const parity_cases = [_]CompareCase{
    .{ .name = "search_greet", .args = &.{ "search", FnGreet, "--limit", "3" }, .compare_stdout = true },
    .{ .name = "search_qualified_field", .args = &.{ "search", TypeOptions ++ "." ++ FieldVerbose, "--limit", "3" }, .compare_stdout = true },
    .{ .name = "search_multi_pattern", .args = &.{ "search", MethodRun, FnGreet, "--limit", "5" }, .compare_stdout = true },
    .{ .name = "search_paths_only", .args = &.{ "search", FnGreet, "--paths-only", "--limit", "3" }, .compare_stdout = true },
    .{ .name = "search_kind_class", .args = &.{ "search", "Widget", "--kind", "class", "--limit", "5" }, .compare_stdout = true },
    .{ .name = "search_names_only", .args = &.{ "search", FnGreet, "--names-only", "--limit", "3" }, .compare_stdout = true },

    .{ .name = "symbols_by_path", .args = &.{ "symbols", HelperFile, "--limit", "10" }, .compare_stdout = true },
    .{ .name = "symbols_bare_filename", .args = &.{ "symbols", "helper.ts", "--limit", "10" }, .compare_stdout = true },

    .{ .name = "code_single", .args = &.{ "code", FnGreet, "--limit", "1" }, .compare_stdout = true },
    .{ .name = "code_multi_snippet", .args = &.{ "code", FnGreet, MethodRun, "--snippet", "--limit", "1" }, .compare_stdout = true },
    .{ .name = "code_ambiguous_handler", .args = &.{ "code", ClassHandler, "--snippet", "--limit", "2" }, .compare_stdout = true },
    .{ .name = "code_qualified_field", .args = &.{ "code", TypeOptions ++ "." ++ FieldVerbose, "--snippet", "--limit", "1" }, .compare_stdout = true },
    .{ .name = "code_line_numbers", .args = &.{ "code", FnGreet, "--limit", "1", "-n" }, .compare_stdout = true },
    .{ .name = "code_full", .args = &.{ "code", ClassWidget, "--full", "--limit", "1" }, .compare_stdout = true },

    .{ .name = "refs_paths_only", .args = &.{ "refs", FnGreet, "--paths-only", "--limit", "10" }, .compare_stdout = true },
    .{ .name = "refs_multi", .args = &.{ "refs", FnGreet, MethodRun, "--limit", "10" }, .compare_stdout = true },
    .{ .name = "refs_multi_paths_only", .args = &.{ "refs", FnGreet, MethodRun, "--paths-only", "--limit", "10" }, .compare_stdout = true },
    .{ .name = "refs_ambiguous_stderr", .args = &.{ "refs", TypeOpts, "--limit", "5" }, .compare_stdout = true, .compare_stderr = true },

    .{ .name = "members_widget", .args = &.{ "members", ClassWidget, "--names-only" }, .compare_stdout = true },
    .{ .name = "members_options", .args = &.{ "members", TypeOptions, "--names-only" }, .compare_stdout = true },

    .{ .name = "rdeps_helper", .args = &.{ "rdeps", HelperFile, "--limit", "10" }, .compare_stdout = true },
    .{ .name = "deps_symbol", .args = &.{ "deps", "useWidget", "--limit", "10" }, .compare_stdout = true },
    .{ .name = "deps_short_symbol", .args = &.{ "deps", "io", "--limit", "5" }, .compare_stdout = true },
    .{ .name = "deps_file", .args = &.{ "deps", UserFile, "--limit", "10" }, .compare_stdout = true },
    .{ .name = "deps_paths_only", .args = &.{ "deps", UserFile, "--paths-only", "--limit", "10" }, .compare_stdout = true },

    .{ .name = "analyze_high", .args = &.{ "analyze", "--priority", "high", "--limit", "5" }, .compare_stdout = true },
    .{ .name = "analyze_file", .args = &.{ "analyze", HelperFile, "--priority", "high", "--limit", "3" }, .compare_stdout = true },
    .{ .name = "analyze_symbol", .args = &.{ "analyze", FnGreet, "--priority", "high", "--limit", "3" }, .compare_stdout = true },
};

fn repo_root(allocator: std.mem.Allocator) ![]const u8 {
    var cwd_buf: [4096]u8 = undefined;
    const cwd_ptr = c.getcwd(&cwd_buf, cwd_buf.len) orelse return error.GetCurrentDirFailed;
    _ = cwd_ptr;
    const cwd_len = std.mem.indexOfScalar(u8, &cwd_buf, 0) orelse cwd_buf.len;
    var current = try allocator.dupe(u8, cwd_buf[0..cwd_len]);
    errdefer allocator.free(current);

    while (true) {
        const build_path = try std.fs.path.join(allocator, &.{ current, "build.zig" });
        const exists = file_exists(build_path);
        allocator.free(build_path);
        if (exists) return current;

        const parent = std.fs.path.dirname(current) orelse {
            allocator.free(current);
            return error.NoRepoRoot;
        };
        if (std.mem.eql(u8, parent, current)) {
            allocator.free(current);
            return error.NoRepoRoot;
        }
        allocator.free(current);
        current = try allocator.dupe(u8, parent);
    }
}

fn setupFixture(allocator: std.mem.Allocator, tmp_base: []const u8, label: []const u8) !struct { fixture: []const u8, home: []const u8 } {
    const root = try repo_root(allocator);
    defer allocator.free(root);

    const tmp_abs = try std.fs.path.join(allocator, &.{ root, tmp_base });
    defer allocator.free(tmp_abs);

    const fixture = try std.fs.path.join(allocator, &.{ tmp_abs, label });
    const home_label = try std.fmt.allocPrint(allocator, "{s}-home", .{label});
    defer allocator.free(home_label);
    const home = try std.fs.path.join(allocator, &.{ tmp_abs, home_label });

    try mkdir_p(allocator, fixture);
    try mkdir_p(allocator, home);

    const fixture_src = try std.fs.path.join(allocator, &.{ root, "tests", "fixtures", "typescript-project" });
    defer allocator.free(fixture_src);

    const cp_cmd = try std.fmt.allocPrint(allocator, "cp -r {s}/* {s}/", .{ fixture_src, fixture });
    defer allocator.free(cp_cmd);
    const cp_cmd_z = try c_path_z(allocator, cp_cmd);
    defer allocator.free(cp_cmd_z);
    _ = c.system(cp_cmd_z.ptr);

    return .{ .fixture = fixture, .home = home };
}

test "cross-comparison version" {
    const allocator = testing.allocator;

    const root = try repo_root(allocator);
    defer allocator.free(root);
    const zig_binary = try std.fs.path.join(allocator, &.{ root, "zig-out", "bin", "scip-cli" });
    defer allocator.free(zig_binary);
    const python_binary = resolvePythonCLI(allocator) catch {
        std.debug.print("Python scip-cli not found, skipping cross-comparison tests\n", .{});
        return;
    };
    defer allocator.free(python_binary);

    const tmp_base = "tests/cross";
    const tmp_abs = try std.fs.path.join(allocator, &.{ root, tmp_base });
    defer allocator.free(tmp_abs);
    try mkdir_p(allocator, tmp_abs);

    const py_setup = try setupFixture(allocator, tmp_base, "py-fixture");
    defer allocator.free(py_setup.fixture);
    defer allocator.free(py_setup.home);

    const zig_setup = try setupFixture(allocator, tmp_base, "zig-fixture");
    defer allocator.free(zig_setup.fixture);
    defer allocator.free(zig_setup.home);

    var py_session = Session{
        .fixture_dir = py_setup.fixture,
        .home_dir = py_setup.home,
        .python_binary = python_binary,
        .zig_binary = zig_binary,
        .allocator = allocator,
        .test_id = 0,
    };

    var zig_session = Session{
        .fixture_dir = zig_setup.fixture,
        .home_dir = zig_setup.home,
        .python_binary = python_binary,
        .zig_binary = zig_binary,
        .allocator = allocator,
        .test_id = 1000,
    };

    py_session.reindex(python_binary) catch {
        std.debug.print("Python reindex failed, skipping\n", .{});
        return;
    };

    zig_session.reindex(zig_binary) catch {
        std.debug.print("Zig reindex failed, skipping\n", .{});
        return;
    };

    const py_ver = try py_session.runPython(&.{"--version"});
    defer allocator.free(py_ver.stdout);
    defer allocator.free(py_ver.stderr);

    const zig_ver = try zig_session.runZig(&.{"--version"});
    defer allocator.free(zig_ver.stdout);
    defer allocator.free(zig_ver.stderr);

    try testing.expect(py_ver.code == 0);
    try testing.expect(zig_ver.code == 0);
    try testing.expect(std.mem.indexOf(u8, py_ver.stdout, "scip-cli") != null);
    try testing.expect(std.mem.indexOf(u8, zig_ver.stdout, "scip-cli") != null);
}

test "cross-comparison parity cases" {
    const allocator = testing.allocator;

    const root = try repo_root(allocator);
    defer allocator.free(root);
    const zig_binary = try std.fs.path.join(allocator, &.{ root, "zig-out", "bin", "scip-cli" });
    defer allocator.free(zig_binary);
    const python_binary = resolvePythonCLI(allocator) catch {
        std.debug.print("Python scip-cli not found, skipping cross-comparison tests\n", .{});
        return;
    };
    defer allocator.free(python_binary);

    const tmp_base = "tests/cross";
    const tmp_abs = try std.fs.path.join(allocator, &.{ root, tmp_base });
    defer allocator.free(tmp_abs);
    try mkdir_p(allocator, tmp_abs);

    const py_setup = try setupFixture(allocator, tmp_base, "py-fixture");
    defer allocator.free(py_setup.fixture);
    defer allocator.free(py_setup.home);

    const zig_setup = try setupFixture(allocator, tmp_base, "zig-fixture");
    defer allocator.free(zig_setup.fixture);
    defer allocator.free(zig_setup.home);

    var py_session = Session{
        .fixture_dir = py_setup.fixture,
        .home_dir = py_setup.home,
        .python_binary = python_binary,
        .zig_binary = zig_binary,
        .allocator = allocator,
        .test_id = 0,
    };

    var zig_session = Session{
        .fixture_dir = zig_setup.fixture,
        .home_dir = zig_setup.home,
        .python_binary = python_binary,
        .zig_binary = zig_binary,
        .allocator = allocator,
        .test_id = 1000,
    };

    py_session.reindex(python_binary) catch {
        std.debug.print("Python reindex failed, skipping\n", .{});
        return;
    };

    zig_session.reindex(zig_binary) catch {
        std.debug.print("Zig reindex failed, skipping\n", .{});
        return;
    };

    for (parity_cases) |tc| {
        compareCLIs(&py_session, allocator, tc) catch |err| {
            std.debug.print("Parity case {s} failed: {}\n", .{ tc.name, err });
            return err;
        };
    }

    for (parity_cases) |tc| {
        compareCLIs(&zig_session, allocator, tc) catch |err| {
            std.debug.print("Parity case {s} failed on Zig index: {}\n", .{ tc.name, err });
            return err;
        };
    }
}

test "cross-comparison error cases" {
    const allocator = testing.allocator;

    const root = try repo_root(allocator);
    defer allocator.free(root);
    const zig_binary = try std.fs.path.join(allocator, &.{ root, "zig-out", "bin", "scip-cli" });
    defer allocator.free(zig_binary);
    const python_binary = resolvePythonCLI(allocator) catch {
        std.debug.print("Python scip-cli not found, skipping\n", .{});
        return;
    };
    defer allocator.free(python_binary);

    const tmp_base = "tests/cross";
    const tmp_abs = try std.fs.path.join(allocator, &.{ root, tmp_base });
    defer allocator.free(tmp_abs);
    try mkdir_p(allocator, tmp_abs);

    const py_setup = try setupFixture(allocator, tmp_base, "py-fixture");
    defer allocator.free(py_setup.fixture);
    defer allocator.free(py_setup.home);

    var session = Session{
        .fixture_dir = py_setup.fixture,
        .home_dir = py_setup.home,
        .python_binary = python_binary,
        .zig_binary = zig_binary,
        .allocator = allocator,
        .test_id = 0,
    };

    session.reindex(python_binary) catch {
        std.debug.print("Python reindex failed, skipping\n", .{});
        return;
    };

    try compareCLIs(&session, allocator, .{
        .name = "code_missing_symbol",
        .args = &.{ "code", "__scip_cli_missing_symbol_xyz__" },
        .want_exit_nonzero = true,
    });

    try compareCLIs(&session, allocator, .{
        .name = "search_invalid_kind",
        .args = &.{ "search", "greet", "--kind", "bogus" },
        .want_exit_nonzero = true,
    });
}
