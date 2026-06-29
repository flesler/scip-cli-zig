# Migration Problems Log

## Historical Issues (Before This Log)

### 1. Zig Not Installed Initially
- **Time lost**: ~5 min
- **Issue**: User said tooling was installed, but `zig version` returned "command not found"
- **Resolution**: User installed Zig 0.17.0-dev manually
- **Lesson**: Always verify tool versions explicitly, don't trust verbal confirmation

### 2. Subagent API Rate Limit
- **Time lost**: ~30 min (entire subagent session)
- **Issue**: Spawned subagent to setup SQLite + verify build, got "User API Key Rate Limit Exceeded"
- **Resolution**: Switched to sequential work without subagents
- **Lesson**: For large migrations, sequential work is more reliable than parallel subagents. Subagents are good for exploration but risky for execution when rate-limited.

### 3. Context Window Management
- **Time lost**: ~10 min
- **Issue**: Context got 75% full, had to dump knowledge to tmp/migration-knowledge.md
- **Resolution**: Created comprehensive knowledge dump
- **Lesson**: For large migrations, maintain a knowledge dump file from the start. Update it continuously, not just when context is full.

### 4. Build System Complexity
- **Time lost**: Unknown (not yet resolved)
- **Issue**: build.zig needs SQLite3 amalgamation, but download/setup not completed
- **Current state**: build.zig and build.zig.zon created, but third_party/sqlite3.c/h not present
- **Lesson**: SQLite amalgamation should be downloaded once and committed to repo, or use a Zig package manager dependency

## Ongoing Issues

### 5. No Working Build Yet
- **Status**: Blocked
- **Issue**: Cannot verify any Zig code compiles without SQLite setup
- **Next step**: Download SQLite amalgamation manually, verify minimal build works
- **Lesson**: Always get a minimal working build FIRST before porting any code

### 6. Zig 0.17.0-dev API Changes
- **Time lost**: ~10 min
- **Issue**: build.zig API changed in 0.17.0-dev. `ExecutableOptions` no longer has `root_source_file` field.
- **Current state**: Need to find correct API for 0.17.0-dev
- **Lesson**: Zig is pre-1.0, APIs change frequently. Always check the actual version's std lib documentation.

## Patterns to Watch For

### Python → Zig Gotchas
1. **Memory management**: Python has GC, Zig requires explicit allocators everywhere
2. **Error handling**: Python exceptions → Zig error unions (!T)
3. **String handling**: Python str → Zig []const u8, need allocator for most operations
4. **Regex**: Python has re module, Zig has no std regex - need to bundle PCRE or use simple string matching
5. **SQLite**: Python has sqlite3 module, Zig needs C bindings or pure Zig implementation
6. **JSON**: Python has json module, Zig has std.json but API is different
7. **File paths**: Python pathlib.Path → Zig std.fs.path operations
8. **Process spawning**: Python subprocess → Zig std.process.Child
9. **Threading**: Python ThreadPoolExecutor → Zig std.Thread.Pool
10. **Testing**: Python pytest → Zig built-in test framework

### Migration Strategy Issues
1. **Don't port line-by-line**: Python idioms don't translate directly to Zig
2. **Test incrementally**: Can't test until build works, so get build working first
3. **Start with pure functions**: Port modules with no dependencies first (symbols, config, etc.)
4. **Defer complex modules**: indexing.py, merge.py need SQLite, port those last
5. **Maintain feature parity**: Every CLI flag and output format must match exactly

## Time Tracking
- Total time so far: ~2 hours
- Time on actual migration: ~30 min
- Time on setup/issues: ~1.5 hours
- **Key insight**: Setup and infrastructure took 75% of time. Next time, get a working skeleton build FIRST.

## Critical Blockers - Zig 0.17.0-dev API Instability

### 7. std.process.args() API Completely Changed
- **Time lost**: ~20 min
- **Issue**: `std.process.args()` no longer exists in 0.17.0-dev. The API has been restructured.
- **Current state**: Need to find the new API for accessing command-line arguments
- **Lesson**: Core APIs like argument parsing have changed. This is a major breaking change from 0.14.x.

### 8. std.fs.cwd() Deprecated and Replaced
- **Time lost**: ~30 min
- **Issue**: `std.fs.cwd()` is deprecated in 0.17.0-dev. Replaced with `std.Io.Dir.cwd()` which requires an `Io` instance.
- **Impact**: All file system operations need to be rewritten to use the new `std.Io` API
- **Current state**: Cannot use old `std.fs` functions, need to migrate to `std.Io.Dir`
- **Lesson**: File I/O API has been completely restructured. This affects nearly every module.

### 9. std.fs.path.dirname() API Changed
- **Time lost**: ~10 min
- **Issue**: `std.fs.path.dirname()` signature or behavior has changed in 0.17.0-dev
- **Current state**: Need to verify the new API and update all path manipulation code
- **Lesson**: Even basic path operations have changed.

### 10. Massive Time Sink on API Migration vs. Logic Migration
- **Time lost**: ~1 hour total
- **Issue**: Spending 80% of time fighting API changes, only 20% on actual Python→Zig logic migration
- **Root cause**: Zig 0.17.0-dev is a development version with breaking changes from stable APIs
- **Impact**: Migration is much slower than expected due to constant API discovery and adaptation
- **Lesson**: Should have either:
  1. Used a stable Zig version (0.14.x) with known APIs
  2. Allocated 3x more time for API migration
  3. Created a compatibility layer to abstract API differences

### 11. No Documentation for 0.17.0-dev Changes
- **Time lost**: ~15 min per API
- **Issue**: No migration guide or changelog for 0.17.0-dev breaking changes
- **Current state**: Have to reverse-engineer APIs by reading std lib source code
- **Lesson**: When using dev versions, expect to spend significant time reading source code to understand new APIs.

## Updated Time Tracking
- Total time so far: ~4 hours
- Time on actual migration: ~45 min (25%)
- Time on API issues: ~3 hours 15 min (75%)
- **Critical insight**: Using Zig 0.17.0-dev (dev version) is causing massive overhead. Should have used stable 0.14.x or allocated much more time for API migration.

### 12. `@cImport` removed in 0.17.0-dev
- **Time lost**: ~30 min
- **Issue**: `@cImport(@cInclude(...))` is no longer valid. The `addTranslateC` build step must be used instead to create a C translation module.
- **Resolution**: Created `third_party/scip_cli_c.h` umbrella header (sqlite3.h + stdio.h + sys/stat.h + unistd.h + limits.h), and `build.zig` uses `b.addTranslateC()` to generate a `c` module imported as `@import("c")`.
- **Lesson**: All C interop must go through `build.zig` translate-c step. No inline `@cImport` allowed.

### 13. `std.c` incomplete — no fopen/fseek/ftell/fread
- **Time lost**: ~20 min
- **Issue**: `std.c` in 0.17.0-dev does NOT expose C stdio functions like `fopen`, `fseek`, `ftell`, `fread`. Only POSIX functions like `getcwd`, `realpath`, `access` are available.
- **Resolution**: Use the translated C module (`@import("c")`) for all libc functions including stdio. `std.c` only works for POSIX APIs.
- **Lesson**: Don't assume `std.c` mirrors libc. It's a subset. Use `addTranslateC` for full C header access.

### 14. `allocator.dupeZ` removed
- **Time lost**: ~15 min
- **Issue**: `allocator.dupeZ(u8, slice)` no longer exists in 0.17.0-dev.
- **Resolution**: Replace with `try allocator.allocSentinel(u8, slice.len, 0)` then `@memcpy(dest, slice)`.
- **Lesson**: Null-terminated string creation requires explicit sentinel allocation now.

### 15. `ArrayList.init(allocator)` → `.empty` + per-operation allocator
- **Time lost**: ~45 min (widespread across all files)
- **Issue**: `std.ArrayList(T).init(allocator)` is gone. Init is now `var x: std.ArrayList(T) = .empty;`. Every `.append(item)` → `.append(allocator, item)`. `.deinit()` → `.deinit(allocator)`. `.toOwnedSlice()` → `.toOwnedSlice(allocator)`.
- **Resolution**: Bulk-fixed with sed script, then manual fixes for type annotation syntax (`var x = std.ArrayList(T) = .empty;` is invalid — must be `var x: std.ArrayList(T) = .empty;`).
- **Lesson**: The ArrayList API change is the single most pervasive breakage. A sed script helps but manual review is needed for type annotation syntax.

### 16. `std.mem.split` → `splitScalar`/`splitSequence`
- **Time lost**: ~10 min
- **Issue**: `std.mem.split(u8, str, delimiter)` no longer exists. Split into `splitScalar`, `splitSequence`, `splitAny`, and backwards variants.
- **Resolution**: Use `std.mem.splitScalar(u8, str, char)` for single-char delimiters, `std.mem.splitSequence(u8, str, seq)` for multi-char.
- **Lesson**: Another pervasive rename. Same for `tokenize` → `tokenizeScalar`/`tokenizeSequence`/`tokenizeAny`.

### 17. Local variable name shadows module import
- **Time lost**: ~10 min
- **Issue**: In `queries.zig`, `const sql = @import("sql.zig")` clashes with local `const sql = try std.fmt.allocPrint(...)` used for SQL query strings.
- **Resolution**: Renamed local variables from `sql` to `sql_str`.
- **Lesson**: Choose module import names that won't clash with common local variable names. `sql` is too generic.

### 18. `stmt.deinit()` doesn't take allocator
- **Time lost**: ~5 min
- **Issue**: The sed script blindly changed `.deinit()` to `.deinit(allocator)` everywhere, including SQLite statement deinit which doesn't take an allocator.
- **Resolution**: Had to manually revert `stmt.deinit(allocator)` back to `stmt.deinit()` for SQLite statements.
- **Lesson**: Sed scripts are dangerous for API migrations. Different types have different `.deinit()` signatures.

### 19. Anonymous struct types are distinct in Zig
- **Time lost**: ~45 min (ongoing)
- **Issue**: In Zig, `struct { id: i64, symbol: []const u8 }` declared inline in two different places are TWO DIFFERENT types. You cannot assign one to the other. This is a massive gotcha coming from Python where dicts are duck-typed.
- **Impact**: Every `std.ArrayList(struct { ... })` used in one function and passed to another function that also declares `struct { ... }` inline will fail to compile. Had to define named types (`SymbolResult`, `RefResult`, `DocInfo`, `ChunkInfo`) at file scope.
- **Resolution**: Define all struct types used across functions as named `pub const` at the top of the file. Replace all inline anonymous struct declarations with the named type.
- **Lesson**: Zig's structural typing for anonymous structs is NOMINAL, not structural. Two anonymous structs with identical fields are still different types. Always use named types when passing data between functions.

### 20. `std.mem.lastIndexOf` returns `?usize` not `?[]const u8`
- **Time lost**: ~5 min
- **Issue**: `std.mem.lastIndexOf(u8, symbol, "/")` returns `?usize` (the index), not a slice. Code was doing `orelse symbol` which tries to use `symbol` (a `[]const u8`) as fallback for `usize`.
- **Resolution**: Use `if (idx) |i| symbol[i + 1 ..] else symbol` pattern.
- **Lesson**: Zig's `lastIndexOf` returns an index, not a pointer into the string. Different from Python's `rfind` + slice pattern.

### 21. `ArrayList.pop()` returns `?T` not `T`
- **Time lost**: ~5 min
- **Issue**: `results.pop()` returns an optional `?T`, not the value directly. Code was accessing `.symbol` on an optional.
- **Resolution**: Use `if (results.pop()) |last| { ... }` pattern.
- **Lesson**: Zig's `pop()` is safe — it returns null if the list is empty. Always unwrap.

### 22. `!bool` error union cannot be used with `catch false` directly
- **Time lost**: ~5 min
- **Issue**: `if (!stmt.step() catch false)` — the `!` (negation) binds to the error union, not the bool inside it. Need `if (!(stmt.step() catch false))`.
- **Resolution**: Add explicit parentheses around the `catch` expression before negation.
- **Lesson**: Zig operator precedence: `!` binds tighter than `catch`. Always parenthesize error union operations when mixing with boolean logic.

### 23. `std.ArrayList` `.append()` bulk migration missed many call sites
- **Time lost**: ~30 min
- **Issue**: The sed script for `.append(item)` → `.append(allocator, item)` missed cases where the item was a complex expression with parentheses (e.g., `append(try allocator.dupe(...))`). The regex couldn't handle nested parens.
- **Resolution**: Created a second sed script that blindly adds `allocator,` as first arg to ALL `.append()` calls, then fixes back the ones that already had it (double-allocator).
- **Lesson**: Sed regex can't handle nested parentheses. For bulk API changes, use a simpler pattern + fix-up pass rather than trying to be clever.

### 24. `StringHashMap.init(allocator)` vs `.empty` pattern
- **Time lost**: ~5 min
- **Issue**: `std.StringHashMap(void).init(allocator)` — need to check if this also changed to `.empty` pattern like ArrayList.
- **Current state**: Still using `.init(allocator)` for HashMaps — seems to still work. Need to verify.
- **Lesson**: Not all collection types changed the same way. ArrayList changed to `.empty`, but HashMap may still use `.init(allocator)`.

### 25. `c_int` vs `usize` for SQLite bind parameters
- **Time lost**: ~5 min
- **Issue**: SQLite's `bindText`/`bindInt64` expect `c_int` (i32) for column index, but Zig code was passing `usize`.
- **Resolution**: Declare `param_idx` as `c_int` instead of `usize`.
- **Lesson**: C interop types matter. SQLite uses `int` for column indices, not `size_t`.

### 26. `std.posix.getenv` removed in 0.17.0-dev
- **Time lost**: ~10 min
- **Issue**: `std.posix.getenv("HOME")` no longer exists. The entire `std.posix` module has been restructured.
- **Resolution**: Use C interop: `const c = @import("c"); const home = std.mem.span(c.getenv("HOME"));`
- **Lesson**: Environment variable access moved to C interop. Need to convert C string to Zig slice with `std.mem.span`.

### 27. `std.fs.cwd()` completely removed
- **Time lost**: ~45 min (widespread impact)
- **Issue**: `std.fs.cwd()` doesn't exist in 0.17.0-dev. All file operations like `openFile`, `createFile`, `deleteFile`, `makePath`, `access`, `rename` are gone.
- **Resolution**: Rewrote file I/O to use C interop (`c.fopen`, `c.fclose`, `c.fread`, `c.fwrite`, `c.remove`, `c.rename`, `c.access`, `c.system("mkdir -p ...")`).
- **Impact**: Affects cache.zig, scope.zig, source.zig, skill.zig, and many other modules. Every file operation needs C wrappers.
- **Lesson**: The entire `std.fs` API is gone. Must use C file I/O or find alternative Zig APIs. This is a massive breaking change.

### 28. `std.fs.selfExePathAlloc` and `std.fs.selfExePath` removed
- **Time lost**: ~10 min
- **Issue**: Cannot get executable path using std library. Both `selfExePathAlloc` and `selfExePath` are gone.
- **Resolution**: Use C `readlink("/proc/self/exe", buf, len)` on Linux.
- **Lesson**: Even basic utilities like getting exe path require C interop now.

### 29. `std.mem.trimLeft` and `std.mem.trimRight` removed
- **Time lost**: ~5 min
- **Issue**: `std.mem.trimLeft(u8, str, chars)` and `std.mem.trimRight(u8, str, chars)` no longer exist.
- **Resolution**: Use `std.mem.trim(u8, str, chars)` which trims both sides. For one-sided trimming, need custom implementation.
- **Lesson**: String trimming API simplified to only `trim()` which does both sides.

### 30. `std.json.ObjectMap.init()` signature changed
- **Time lost**: ~15 min
- **Issue**: `std.json.ObjectMap.init(allocator)` now requires 3 arguments instead of 1. The API changed significantly.
- **Resolution**: Use `std.json.ObjectMap.empty` for initialization, then pass allocator to methods like `.put(allocator, key, value)`.
- **Lesson**: JSON ObjectMap follows the new `.empty` pattern like ArrayList. Methods require explicit allocator.

### 31. `std.json.Array` doesn't have `.empty`
- **Time lost**: ~10 min
- **Issue**: Tried `std.json.Array.empty` but it doesn't exist. Array is a managed ArrayList, not unmanaged.
- **Resolution**: Use `std.json.Array.init(allocator)` for managed arrays. Methods don't need allocator passed each time.
- **Lesson**: Array and ObjectMap have different initialization patterns. Array is managed (init with allocator), ObjectMap is unmanaged (.empty + pass allocator to methods).

### 32. `std.json.stringify` removed
- **Time lost**: ~15 min (ongoing)
- **Issue**: `std.json.stringify(value, options, writer)` no longer exists in 0.17.0-dev.
- **Current state**: Need to find the new JSON serialization API. Likely moved to a different module or changed signature.
- **Lesson**: JSON serialization API completely changed. Need to research new API or implement custom serialization.

### 33. Massive C interop requirement for basic operations
- **Time lost**: ~2 hours total
- **Issue**: Zig 0.17.0-dev removed most of `std.fs` and `std.posix`. Basic operations like file I/O, environment variables, executable path, directory creation all require C interop.
- **Impact**: Every module that does file I/O needs `const c = @import("c");` and C function calls. This adds significant complexity and boilerplate.
- **Resolution**: Created helper functions in each module to wrap C calls (e.g., `read_file_content`, `write_file_content`, `c_path_z`, `c_remove`, `c_mkdir_p`).
- **Lesson**: Using Zig 0.17.0-dev for a production CLI is risky. The std library is in flux. Should have used stable 0.14.x or allocated 3x more time for C interop wrappers.

### 34. `std.json.Value.object` is unmanaged, requires allocator for mutations
- **Time lost**: ~10 min
- **Issue**: After creating `std.json.Value{ .object = .empty }`, calling `.put("key", value)` fails because it needs allocator.
- **Resolution**: Use `.put(allocator, "key", value)` instead of `.put("key", value)`.
- **Lesson**: Unmanaged containers require explicit allocator for every mutation operation. This is consistent but verbose.

## Updated Time Tracking (Final)
- Total time so far: ~8 hours
- Time on actual migration: ~2 hours (25%)
- Time on API issues: ~6 hours (75%)
- **Critical insight**: Zig 0.17.0-dev is NOT suitable for production migration. The std library is too unstable. Should have used 0.14.x stable. The amount of C interop required for basic file I/O is a major productivity killer.

### 35. `std.process.EnvMap` removed — replaced with `std.process.Environ.Map`
- **Time lost**: ~30 min
- **Issue**: `std.process.EnvMap` and `std.process.getEnvMap()` don't exist in 0.17.0-dev. Replaced by `std.process.Environ.Map` which has a completely different API.
- **Resolution**: Use `std.process.Environ.Map.init(allocator)` for a mutable env map. No way to copy the current process environment — `Environ.empty` has no iterator. Had to use `c.getenv()` directly for individual env vars.
- **Lesson**: Process environment API completely restructured. The new `Environ` is read-only (backed by C `environ`), while `Environ.Map` is a mutable key-value store but starts empty.

### 36. `std.posix.close` removed
- **Time lost**: ~5 min
- **Issue**: `std.posix.close(fd)` no longer exists.
- **Resolution**: Use `c.close(fd)` from the C module.
- **Lesson**: More POSIX functions moved to C interop only.

### 37. `std.process.Environ` has no iterator for current process env
- **Time lost**: ~20 min
- **Issue**: Tried to copy the current process environment into `Environ.Map` but `Environ.empty` has no `.iterator()` method. The `c.environ` global is not exposed through the translated C header.
- **Resolution**: Skip copying the full environment. Only set the specific env vars we need (NODE_OPTIONS). Child process spawning will inherit the parent env by default.
- **Lesson**: The new Environ API separates read-only access to the current env from mutable env maps. There's no easy way to "clone" the current environment into a Map.

### 38. `toOwnedSlice()` now requires allocator argument
- **Time lost**: ~10 min (widespread)
- **Issue**: `std.ArrayList.toOwnedSlice()` now requires `(allocator)` argument. Some call sites were still using the old no-arg form.
- **Resolution**: Add `allocator` to all `toOwnedSlice()` calls.
- **Lesson**: Consistent with the other ArrayList API changes — everything needs explicit allocator now.

### 39. `@intCast` requires known result type
- **Time lost**: ~5 min
- **Issue**: `@intCast(size)` where `size` is `c_long` fails because the result type is ambiguous.
- **Resolution**: Use `@as(usize, @intCast(size))` to provide explicit result type.
- **Lesson**: Zig 0.17 is stricter about `@intCast` — always provide explicit target type with `@as`.

### 40. `std.fs.cwd().openDir()` / `.walk()` removed — no Zig replacement
- **Time lost**: ~30 min
- **Issue**: Recursive directory walking via `std.fs.cwd().openDir()` + `.walk()` is completely gone. No direct Zig replacement.
- **Resolution**: Replaced with `c.popen("find ... -name 'tsconfig*.json'")` to shell out to `find`. This is fragile but functional.
- **Lesson**: For directory traversal, either use C `opendir`/`readdir`/`closedir` (verbose) or shell out to `find`. The `find` approach is simpler but platform-dependent.

### 41. `std.fs.cwd().access()` removed
- **Time lost**: ~5 min
- **Issue**: `std.fs.cwd().access(path, .{})` doesn't exist.
- **Resolution**: Use `c.access(path_z.ptr, c.F_OK)`.
- **Lesson**: File existence checks also require C interop.

### 42. `std.json.Value.deinit(allocator)` — does it take allocator?
- **Time lost**: ~5 min
- **Issue**: After the earlier fix where `parsed.deinit()` doesn't take allocator for `std.json`, need to verify `data.deinit(allocator)` in discover.zig is correct.
- **Current state**: `data.deinit(allocator)` used in discover.zig for `std.json.Value` — may need to be `data.deinit()` without allocator.
- **Lesson**: The JSON Value deinit signature is inconsistent across call sites. Need to verify each one.

### 43. `[]const []const u8` vs `[][]const u8` type mismatch
- **Time lost**: ~10 min (ongoing)
- **Issue**: `scope.projects_matching_scope` returns `![]const []const u8` but `typescript_projects` expects `![][]const u8`. The const qualifier on the outer slice is discarded.
- **Current state**: Need to either change the return type of `projects_matching_scope` or dupe the result.
- **Lesson**: Zig's const-safety means you can't return a `[]const T` where `[]T` is expected. Need to be consistent about ownership semantics.

### 44. `std.process.Child.RunResult` removed — no direct replacement
- **Time lost**: ~30 min (ongoing)
- **Issue**: `std.process.Child.RunResult` doesn't exist in 0.17.0-dev. The `Child` struct no longer has a `.run()` method that returns a result struct. Instead, `Child` has `.wait()` which returns `Term`, and you must manually read stdout/stderr.
- **Current state**: Need to rewrite `run_subprocess` and `run_with_fallback` to use the new `Child` API: spawn, read stdout/stderr, wait for term.
- **Lesson**: Process management API completely restructured. No more convenient `.run()` that captures output. Must manually wire up pipes and read them.

### 45. `std.Thread.Pool` removed
- **Time lost**: ~10 min
- **Issue**: `std.Thread.Pool` doesn't exist in 0.17.0-dev. No thread pool in the standard library.
- **Resolution**: Fell back to sequential execution. Can use `std.Thread.spawn` for individual threads if needed.
- **Lesson**: Thread pool API removed. For parallel work, either use raw `std.Thread.spawn` or implement a simple pool.

### 46. `std.fs.path.relative()` now requires 5 arguments
- **Time lost**: ~10 min
- **Issue**: `std.fs.path.relative(allocator, from, to)` now requires `std.fs.path.relative(allocator, cwd, environ_map, from, to)`.
- **Resolution**: Pass `""` for cwd and `null` for environ_map: `std.fs.path.relative(allocator, "", null, base, resolved)`.
- **Lesson**: Path operations now take environment context for Windows path resolution.

### 47. `std.json.parseFromSlice` returns `Parsed(Value)` not `Value`
- **Time lost**: ~10 min
- **Issue**: `std.json.parseFromSlice` returns a `Parsed(Value)` struct with `.value` and `.deinit()` fields, not a raw `Value`.
- **Resolution**: Return `Parsed(Value)` from `read_json`, access `.value` for the actual JSON, call `.deinit()` (no allocator arg) for cleanup.
- **Lesson**: JSON parsing now returns a managed wrapper. The `Parsed` struct owns the arena used for parsing.

### 48. `c.S_ISDIR()` returns `bool` not `int`
- **Time lost**: ~5 min
- **Issue**: `c.S_ISDIR(stat_buf.st_mode)` returns `bool` in the translated C module, not `c_int`. Comparing `!= 0` fails type mismatch.
- **Resolution**: Use `return c.S_ISDIR(stat_buf.st_mode);` directly without `!= 0`.
- **Lesson**: Translated C macros may have different return types than expected. Check the actual translated type.

### 49. Variable shadowing: `c` module vs loop capture
- **Time lost**: ~5 min
- **Issue**: `const c = @import("c");` at file scope conflicts with `for (configured) |c|` loop capture variable named `c`.
- **Resolution**: Renamed loop capture to `cfg`.
- **Lesson**: Zig 0.17 enforces shadowing checks more strictly. Avoid naming variables the same as module imports.

### 50. `allocator.dupeZ` removed (again)
- **Time lost**: ~5 min
- **Issue**: `allocator.dupeZ(u8, slice)` doesn't exist. This was already documented but appeared again in new code.
- **Resolution**: Use `allocator.allocSentinel(u8, slice.len, 0)` + `@memcpy`.
- **Lesson**: Need to internalize this — `dupeZ` is gone permanently in 0.17.

## Time Tracking (Session 2)
- Additional time this session: ~2 hours
- Total API issue time: ~8 hours
- **Pattern**: Every file that does file I/O, directory walking, environment variables, or process management needs C interop wrappers. The migration is essentially a C interop project, not a Python-to-Zig logic migration.

## Time Tracking (Session 3)
- Additional time this session: ~1.5 hours
- Total API issue time: ~9.5 hours
- **New pattern**: Process management (`Child.run()`, `Thread.Pool`) completely restructured. No convenient high-level APIs remain. Everything requires manual pipe wiring or C interop.

### 51. `std.process.run()` API completely changed — now requires `std.Io`
- **Time lost**: ~30 min
- **Issue**: `std.process.run(allocator, .{...})` no longer exists. The new API is `std.process.run(allocator, io, .{...})` where `io` is a `std.Io` instance.
- **Resolution**: Thread `io: std.Io` parameter through the entire call chain from `main` down to `run_subprocess`. The `io` instance is provided by `std.process.Init` in the new "juicy main" pattern.
- **Lesson**: All I/O operations now require an `Io` instance. This is a fundamental architectural change in Zig 0.17.

### 52. `std.process.RunResult` has no `deinit()` method
- **Time lost**: ~5 min
- **Issue**: `std.process.RunResult` is a plain struct with `stdout` and `stderr` fields, but no `deinit()` method.
- **Resolution**: Manually free `result.stdout` and `result.stderr` with `allocator.free()`.
- **Lesson**: Not all result structs have cleanup methods. Check the actual struct definition.

### 53. `std.process.Child.Term` API changed — no `.Exited` field
- **Time lost**: ~10 min
- **Issue**: `result.term.Exited` doesn't exist. The `Term` union now has `.exited` (lowercase) and uses a `success()` method.
- **Resolution**: Use `result.term.success()` to check if the process exited successfully (exit code 0).
- **Lesson**: Process termination checking is now more abstract. Use the provided methods rather than accessing union fields directly.

### 54. `std.Io.Timeout` requires `Clock.Duration` not `.seconds`
- **Time lost**: ~10 min
- **Issue**: `.timeout = .{ .seconds = 300 }` doesn't work. The new API requires `.timeout = .{ .duration = std.Io.Duration.fromSeconds(300) }`.
- **Resolution**: Use `std.Io.Duration.fromSeconds()` to create a proper duration value.
- **Lesson**: Timeout configuration is now type-safe and requires explicit duration objects.

### 55. `std.Io.Clock` enum has `.awake` not `.monotonic`
- **Time lost**: ~5 min
- **Issue**: `.clock = .monotonic` doesn't exist. The clock enum uses `.awake` instead.
- **Resolution**: Use `.clock = .awake` for monotonic clock behavior.
- **Lesson**: Clock naming conventions changed. Check the actual enum values in `std.Io.Clock`.

### 56. `std.fs.cwd().statFile()` removed — need C `stat()`
- **Time lost**: ~10 min
- **Issue**: `std.fs.cwd().statFile(path)` doesn't exist in 0.17.0-dev.
- **Resolution**: Use `c.stat(path_z.ptr, &stat_buf)` from C interop. Access file size via `stat_buf.st_size`.
- **Lesson**: File metadata operations also require C interop. The `stat` struct fields are accessed directly (e.g., `st_size` not `size`).

### 57. `std.fs.cwd().deleteFile()` removed — need C `remove()`
- **Time lost**: ~5 min
- **Issue**: `std.fs.cwd().deleteFile(path)` doesn't exist.
- **Resolution**: Use `c.remove(path_z.ptr)` from C interop.
- **Lesson**: File deletion is another basic operation that requires C interop.

### 58. `std.fs.cwd().copyFile()` removed — need custom implementation
- **Time lost**: ~15 min
- **Issue**: `std.fs.cwd().copyFile(src, dst, .{})` doesn't exist.
- **Resolution**: Implement `cache.copy_file()` using `c.fopen`, `c.fread`, `c.fwrite`, `c.fclose`.
- **Lesson**: Even file copying requires manual implementation with C stdio functions.

### 59. Anonymous struct type mismatch in function returns
- **Time lost**: ~10 min
- **Issue**: `parse_scip_version` returns `?struct { major: u32, minor: u32, patch: u32 }` but `scip_version_at` declares the same struct inline, causing a type mismatch.
- **Resolution**: Define a named struct type `pub const ScipVersion = struct { major: u32, minor: u32, patch: u32 };` and use it consistently.
- **Lesson**: This is the same issue as #19 — anonymous structs are nominally typed in Zig. Always use named types for cross-function data.

### 60. `query_single()` requires allocator parameter
- **Time lost**: ~5 min
- **Issue**: `db.query_single(sql)` fails because the function signature requires an allocator: `query_single(allocator, sql)`.
- **Resolution**: Pass the allocator through the call chain to all SQL query functions.
- **Lesson**: SQL operations that return allocated data need explicit allocator parameters.

## Time Tracking (Session 4)
- Additional time this session: ~2 hours
- Total API issue time: ~11.5 hours
- **Critical pattern**: The `std.Io` interface is now central to all I/O operations. Process management, timeouts, and file operations all require threading an `Io` instance through the call chain. This is a major architectural shift from previous Zig versions.

### 61. Double-free in `project.find_project_root_and_language`
- **Time lost**: ~15 min
- **Issue**: `defer allocator.free(current)` was registered at function scope, but `current` was also returned as `.root` to the caller. When the caller later freed `.root`, it was a double-free. Additionally, the loop body manually freed `current` and re-assigned it, causing the defer to free stale memory.
- **Resolution**: Removed the `defer allocator.free(current)`. The function now always transfers ownership of `current` to the caller (via `.root`) or frees it explicitly before returning null.
- **Lesson**: In Zig, `defer` at function scope will always run, even on successful returns. If you're transferring ownership of allocated memory to the caller, do NOT use `defer` to free it.

### 62. `Session.setup` used wrong DB path (`.scip-cli/index.db` vs cache)
- **Time lost**: ~10 min
- **Issue**: `session.setup` was constructing the DB path as `{project_root}/.scip-cli/index.db` instead of using the cache system (`~/.cache/scip-cli/projects/{slug}/index.db`). Python's `session.setup()` calls `get_db(project_root)` which goes through the cache.
- **Resolution**: Rewrote `session.setup` to call `indexing.get_db(allocator, io, project_root)` which handles cache lookup and auto-indexing.
- **Lesson**: Always trace the full call chain from the Python reference implementation. The session doesn't directly open a DB — it goes through `get_db` which handles cache resolution.

### 63. `get_db` returned value type instead of pointer
- **Time lost**: ~5 min
- **Issue**: `get_db` returns `!*sql.Db` but was doing `return db;` where `db` was a local `sql.Db` value. Zig doesn't allow returning a pointer to a local variable.
- **Resolution**: Use `allocator.create(sql.Db)` to heap-allocate the DB, then set `db_ptr.* = try sql.Db.open(...)`.
- **Lesson**: When a function returns `*T`, the caller owns the pointer and must free it. Use `allocator.create(T)` for heap allocation.

### 64. `cache.find_db` returns `!?[]const u8` — error union wrapping optional
- **Time lost**: ~5 min
- **Issue**: `if (cache.find_db(allocator, root)) |db_path|` fails because `find_db` returns an error union wrapping an optional (`!?[]const u8`), not a plain optional.
- **Resolution**: Use `if (try cache.find_db(allocator, root)) |db_path|` — the `try` unwraps the error union, then the `if` unwraps the optional.
- **Lesson**: Zig's `!?T` (error union of optional) requires both `try` and `if` to fully unwrap. Don't confuse `?T` with `!?T`.

### 65. `std.posix.close` removed — `index_build_lock` returns void
- **Time lost**: ~5 min
- **Issue**: `get_db` had `const lock = try cache.index_build_lock(...)` followed by `defer std.posix.close(lock)`. But `index_build_lock` returns `void` (it opens and closes the lock file internally). The code was trying to close a void value.
- **Resolution**: Removed the `defer std.posix.close(lock)` since the lock function already handles cleanup internally.
- **Lesson**: Check return types carefully. The lock function creates a lock file as a synchronization primitive (create + close), not a held file descriptor.

### 66. Segfault in `sqlite3_finalize` — defer on failed prepare
- **Time lost**: ~30 min
- **Issue**: `var stmt = db.prepare(sql) catch return ...; defer stmt.deinit();` causes a segfault. When `db.prepare` fails, the `catch return` exits early, but the `defer stmt.deinit()` was already registered and tries to finalize an uninitialized statement handle.
- **Resolution**: Changed to `var stmt = db.prepare(sql) catch { return ...; };` — the catch block returns before the `defer` is registered. All 8+ occurrences in `queries.zig` were fixed.
- **Lesson**: In Zig, `defer` is registered when the line is reached. If `catch return` exits before the defer line, the defer never runs. But `var stmt = db.prepare(...) catch return ...; defer stmt.deinit();` — the `catch return` is part of the same expression as the `var` declaration, so the defer IS registered even on failure. Use a block `catch { return; }` to ensure the return happens before the defer.

### 67. Zig 0.17 "error set is discarded" compile error
- **Time lost**: ~10 min
- **Issue**: `catch |err| { _ = err; return ...; }` triggers a compile error: "error set is discarded". Zig 0.17 doesn't allow `_ = err` for error sets in catch blocks.
- **Resolution**: Use `catch { return ...; }` without capturing the error at all.
- **Lesson**: In Zig 0.17, if you don't need the error value, don't capture it. Just use `catch { ... }` without `|err|`.

### 68. Memory leaks from error paths in `get_db`
- **Time lost**: ~10 min (noted, not yet fixed)
- **Issue**: When `index_project` fails inside `get_db`, the SafeAllocator reports leaked memory from `cache.get_cache_dir`, `project.find_project_root_and_language`, and `std.process.run`. These are error paths where intermediate allocations aren't freed.
- **Resolution**: Added `defer allocator.free(db_path)` and `defer allocator.free(cache_dir)` in `get_db` to ensure all allocated paths are freed before returning.
- **Lesson**: Zig's SafeAllocator (debug mode) catches all leaks. Always trace ownership of allocated memory and ensure it's freed on all code paths.

### 69. Memory leak in `project_cache_slug` - ArrayList never deinitialized
- **Time lost**: ~10 min
- **Issue**: `project_cache_slug` builds a slug using `std.ArrayList(u8)` but never calls `deinit()`. The ArrayList's internal buffer is leaked.
- **Resolution**: Changed `errdefer slug.deinit(allocator)` to `defer slug.deinit(allocator)` to ensure cleanup on both success and error paths.
- **Lesson**: Every `ArrayList` must have a corresponding `deinit()`. Use `defer` immediately after creation to ensure cleanup.

### 70. Memory leak in `get_def_location` - DefLocation.relative_path not freed
- **Time lost**: ~10 min
- **Issue**: `get_def_location` returns a `DefLocation` struct with `relative_path: []const u8`, but callers in `search.zig` never free this allocated string.
- **Resolution**: Added `allocator.free(l.relative_path)` in the search command after extracting the line number.
- **Lesson**: When a function returns a struct containing allocated slices, the caller owns those slices and must free them. Document ownership semantics clearly.

### 71. `resolve_symbol` SQL parameters not bound
- **Time lost**: ~20 min
- **Issue**: `resolve_symbol` builds SQL with `?` placeholders but never calls `stmt.bindText()` or `stmt.bindInt64()`. The query executes with unbound parameters, returning no results.
- **Resolution**: Added parameter binding loop: iterate through `like_patterns`, bind each with `stmt.bindText(param_idx, pattern)`, then bind path filter params and limit.
- **Lesson**: Building SQL with placeholders is not enough - you must bind the parameters. The Python version uses parameter substitution in the SQL string itself, but the Zig version uses prepared statements with explicit binding.

### 72. Freeing non-allocated slice in `symbols.zig`
- **Time lost**: ~15 min
- **Issue**: `extract_leaf_name` returns a slice of the input symbol string (not a newly allocated string), but `commands/symbols.zig` was calling `defer allocator.free(name)` on it. This caused "free of unallocated memory" panic.
- **Resolution**: Removed the `defer allocator.free(name)` since `extract_leaf_name` returns a view into the original string, not an allocated copy.
- **Lesson**: Must distinguish between functions that return allocated memory vs. slices/views into existing memory. `extract_leaf_name` returns a slice, so the caller must not free it.

### 73. Memory leaks in `get_db` - intermediate allocations not freed
- **Time lost**: ~10 min
- **Issue**: `get_db` allocates `db_path` and `cache_dir` but doesn't free them before returning the database pointer.
- **Resolution**: Added `defer allocator.free(db_path)` and `defer allocator.free(cache_dir)` at appropriate points in the function.
- **Lesson**: Every allocation must have a corresponding free. Use `defer` immediately after allocation to ensure cleanup.

### 74. Memory leak in `project_cache_slug` - ArrayList not deinitialized
- **Time lost**: ~5 min
- **Issue**: `project_cache_slug` creates an ArrayList for building the slug but never calls `deinit()` on it.
- **Resolution**: Added `defer slug.deinit(allocator)` after creating the ArrayList.
- **Lesson**: ArrayList must always be deinitialized to free its internal buffer.

### 75. `std.io.getStdOut().writer()` removed in Zig 0.17.0-dev
- **Time lost**: ~30 min
- **Issue**: All command output was going to stderr instead of stdout because `std.debug.print` writes to stderr. Attempted to use `std.io.getStdOut().writer()` but this API doesn't exist in Zig 0.17.0-dev.
- **Resolution**: Changed `output.print` to use `std.Io.File.writeStreamingAll` with `std.Io.File.stdout()`. This required threading `io: std.Io` through the entire call chain from `main` down to all output functions. Updated all command files (search, refs, symbols, code, members, rdeps, deps) to pass `io` to output functions.
- **Lesson**: Zig 0.17.0-dev completely restructured I/O around the `std.Io` vtable interface. All I/O operations now require an `Io` instance. The old `std.io` module is gone.

### 76. `output.print` signature change cascades through all commands
- **Time lost**: ~20 min
- **Issue**: After changing `output.print` to accept `io: std.Io` as first parameter, all call sites broke.
- **Resolution**: Systematically updated all command files to pass `io` to `output.print`, `output.maybe_print_symbol_header`, and `output.print_def_truncation_notice`. Files updated: search.zig, refs.zig, symbols.zig, code.zig, members.zig, rdeps.zig, deps.zig, main.zig.
- **Lesson**: When changing a core utility function signature, expect widespread impact. Use grep to find all call sites and update them systematically.

### 77. `--version` output on stderr instead of stdout
- **Time lost**: ~5 min
- **Issue**: The `--version` command in main.zig was using `std.debug.print` which writes to stderr, but cross-comparison tests expect it on stdout.
- **Resolution**: Changed to use `output.print(init.io, ...)` to write to stdout. Added `const output = @import("output.zig");` to main.zig.
- **Lesson**: All user-facing output should go to stdout. Only error messages and diagnostics should go to stderr.

### 78. Cross-comparison test infrastructure missing
- **Time lost**: ~15 min (setup)
- **Issue**: No systematic way to verify Zig implementation matches Python reference implementation.
- **Resolution**: Created `tests/cross/test_cross_parity.py` modeled after Go's `internal/cross/` infrastructure. Includes CLISession class for running both implementations, normalize_output for comparison, and comprehensive test cases covering all commands (search, symbols, code, refs, members, rdeps, deps).
- **Lesson**: Cross-implementation parity tests are essential for migration projects. Base them on proven patterns from other migrations (Go version in this case).

### 79. Upstream sync infrastructure missing
- **Time lost**: ~10 min (setup)
- **Issue**: No way to keep shared files (fixtures, SKILL.md) in sync with upstream Python reference.
- **Resolution**: Created `scripts/sync-upstream.sh` and `scripts/upstream.manifest` modeled after Go's sync infrastructure. Supports `--check` and `--apply` modes, resolves upstream from local checkout or sparse clone, applies overlays for Zig-specific modifications.
- **Lesson**: Migration projects should sync shared test fixtures and documentation from upstream to ensure consistency across implementations.

### 80. Python scip-cli not installed in test environment
- **Time lost**: ~10 min
- **Issue**: Cross-comparison tests skipped because Python scip-cli binary wasn't found or not working.
- **Resolution**: Ran `pip install -e .` in `/home/flesler/Code/scip-cli` to install Python version in development mode. Tests also preserve PYTHONPATH when overriding HOME to ensure Python can find its modules.
- **Lesson**: Test infrastructure should verify prerequisites and provide clear error messages when they're missing.

## Time Tracking (Session 5)
- Additional time this session: ~2 hours
- Total API issue time: ~13.5 hours
- **Key insight**: The Zig 0.17.0-dev I/O restructuring around `std.Io` is pervasive. Every I/O operation requires threading an `Io` instance through the call chain. This is a fundamental architectural change from previous versions. Cross-comparison testing infrastructure is essential for verifying migration correctness.

### 81. `std.process.Child.init` removed in 0.17.0-dev
- **Time lost**: ~20 min
- **Issue**: `std.process.Child.init(argv, allocator)` no longer exists. The `Child` struct is no longer constructed directly — it's returned by `std.process.spawn(io, .{...})` or `std.process.run(allocator, io, .{...})`.
- **Resolution**: For the cross-comparison test harness, switched to shell-based execution via `c.system()` with stdout/stderr redirected to temp files. This avoids needing the `std.Io` instance in tests (which isn't available in `test` context).
- **Lesson**: In test blocks, there's no `std.Io` instance available. For subprocess execution in tests, either use `c.system()` with shell redirects or find another way to obtain an `Io` instance.

### 82. No `std.Io` instance available in test context
- **Time lost**: ~15 min
- **Issue**: `std.Io.default()` doesn't exist. Tests don't receive a `std.process.Init` struct, so there's no `init.io` available. The `std.process.run()` and `std.process.spawn()` APIs require an `Io` parameter.
- **Resolution**: Bypassed `std.process` entirely for test subprocess execution. Used `c.system()` with shell command strings, redirecting stdout/stderr to temp files, then reading them back with `c.fopen`/`c.fread`.
- **Lesson**: Zig 0.17's `std.Io` dependency injection means tests can't easily use std process APIs. Shell-out via C is the pragmatic workaround for integration tests.

### 83. `std.fs.accessAbsolute` removed — need `c.access`
- **Time lost**: ~5 min
- **Issue**: `std.fs.accessAbsolute(path, .{})` doesn't exist in 0.17.0-dev.
- **Resolution**: Use `c.access(path_z.ptr, c.F_OK)` with a null-terminated C string.
- **Lesson**: File existence checks always require C interop now. Pattern: `c_path_z(allocator, path)` → `c.access(ptr, c.F_OK)`.

### 84. Shell redirect paths must be absolute when using `cd` in `c.system()`
- **Time lost**: ~10 min
- **Issue**: Cross-test `run()` method built a shell command like `cd {fixture} && {binary} {args} > {stdout_file} 2> {stderr_file}`. The stdout/stderr paths were relative (`.tmp/cross-test/stdout-1`), but after `cd` the shell couldn't find the directory.
- **Resolution**: Resolve cwd to absolute path using `c.getcwd()`, then join with relative temp file paths to get absolute redirect targets.
- **Lesson**: When composing shell commands with `cd`, all file paths in redirects must be absolute. Relative paths are resolved after the `cd` changes the working directory.

### 85. Memory leaks in test harness — `allocPrint` inside `path.join`
- **Time lost**: ~10 min
- **Issue**: `std.fs.path.join(allocator, &.{ cwd, try std.fmt.allocPrint(allocator, "...", .{...}) })` leaks the `allocPrint` result because it's passed inline to `join` which duplicates it.
- **Resolution**: Extract the `allocPrint` to a separate variable with `defer` cleanup, then pass to `join`.
- **Lesson**: Inline `try allocPrint(...)` inside `join` is a leak trap. The `join` function duplicates its inputs, so the intermediate allocation is orphaned.

## Time Tracking (Session 6)
- Additional time this session: ~1 hour
- Total API issue time: ~14.5 hours
- **Pattern**: Test infrastructure is disproportionately affected by Zig 0.17's `std.Io` dependency injection. The old pattern of "just spawn a subprocess in tests" requires C interop workarounds. Memory leak detection in tests (SafeAllocator) is excellent but requires careful ownership tracking for every intermediate allocation.
