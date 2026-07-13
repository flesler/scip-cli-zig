# Migration Problems Log

**What this is:** Unexpected surprises that burned agent time — Zig 0.17.0-dev stdlib/API drift, tools behaving differently than training data, and traps that look like logic bugs but are plumbing.

**What this is NOT:** A TODO, backlog, or feature tracker. Do not add "port X next" or "blocked on Y" here.

---

## Zig 0.17.0-dev — stdlib removed or reshaped

### 1. `std.fs` / `std.posix` largely gone
- **Blindside:** Training assumes `std.fs.cwd().openFile`, `access`, `walk`, `selfExePath`, etc. In 0.17 most file and env ops need `@import("c")` (`fopen`, `access`, `getenv`, `stat`, `system("mkdir -p …")`).
- **Time sink:** ~2h across cache, scope, source, skill, project, discover.

### 2. `@cImport` removed — `addTranslateC` only
- **Blindside:** `@cImport(@cInclude(...))` fails at compile time. C interop must go through `build.zig` `addTranslateC` and `@import("c")`.
- **`std.c` is incomplete:** no `fopen`/`fseek`/`ftell` — use translated `c` module.

### 3. `std.process` / `std.Io` dependency injection
- **Blindside:** `std.process.run(allocator, .{…})` → `run(allocator, io, .{…})`. `Child.init`, `Child.run`, `RunResult.deinit`, `EnvMap`, `posix.getenv`, `posix.close` all gone or moved.
- **Tests:** no `std.Io` in `test` blocks — subprocess in tests needs `c.system()` + temp-file redirects, not `std.process.run`.
- **Later reversal:** indexing dropped `io` entirely and uses `c.system()` (see #40) because mimicking Python `subprocess.run` (inherit env, cwd) through `std.process` + `Environ.Map` was still wrong for `scip-typescript`.

### 4. `std.ArrayList` allocator everywhere
- **Blindside:** `.init(allocator)` → `var x: ArrayList(T) = .empty`. Every `.append`, `.deinit`, `.toOwnedSlice` needs `allocator`. Bulk sed misses nested `append(try alloc…)` and wrongly patches `stmt.deinit(allocator)`.

### 5. `std.mem` renames
- `split` → `splitScalar` / `splitSequence`
- `trimLeft` / `trimRight` removed — only `trim` (both sides); no `trimRight` in 0.17 (agent tried it for version parsing).

### 6. `std.json` API churn
- `parseFromSlice` returns `Parsed(T)` with `.value` + `.deinit()`, not raw `Value`.
- `ObjectMap` → `.empty` + `put(allocator, …)`; `Array` still `init(allocator)`.
- `stringify` removed / moved — custom serialization or hunt new API.

### 7. `std.fs.path.relative` needs 5 args
- `relative(allocator, "", null, from, to)` — cwd + environ_map slots added.

### 8. `std.Thread.Pool` removed
- Parallel indexing fell back to sequential / raw `std.Thread.spawn`.

### 9. `allocator.dupeZ` removed
- Pattern: `allocSentinel(u8, len, 0)` + `@memcpy`. Keeps reappearing in new code.

### 10. `@intCast` needs explicit result type
- `@as(usize, @intCast(x))` not bare `@intCast(x)`.

### 11. Error-set discard in catch
- `catch |err| { _ = err; … }` fails — use `catch { … }` if unused.

### 12. `std.io.getStdOut().writer()` gone
- User-facing output needs `std.Io` + `output.print(io, …)` threaded from `std.process.Init` — or `std.debug.print` (stderr only).

---

## Zig language traps (not Python-specific)

### 13. Anonymous structs are nominally typed
- Two inline `struct { id: i64, … }` in different functions are **different types**. Use named `pub const` types (`SymbolResult`, `ScipVersion`, etc.).

### 14. `defer` + ownership transfer
- `defer allocator.free(current)` at function scope + `return .{ .root = current }` → double-free. No defer on values handed to caller.

### 15. `defer` on failed `prepare`
- `var stmt = db.prepare(sql) catch return …; defer stmt.deinit();` — if `catch return` is on same line as `var`, defer may still register on failure → segfault in `sqlite3_finalize`. Use `catch { return; }` block so defer line is never reached on error.

### 16. `!?T` vs `?T`
- `if (try cache.find_db(…)) |path|` — need `try` before `if` for error-union-of-optional.

### 17. `lastIndexOf` returns `?usize`, not a slice
- Not Python `rfind` + slice.

### 18. `ArrayList.pop()` returns `?T`
- Must unwrap before field access.

### 19. `!bool` and operator precedence
- `if (!stmt.step() catch false)` — wrong; use `if (!(stmt.step() catch false))`.

### 20. Import name shadowing
- `const c = @import("c")` vs `for (…, |c|` — 0.17 enforces shadowing; rename loop vars.

### 21. `[]const []const u8` vs `[][]const u8`
- Const outer slice cannot satisfy `[]T` parameter without copy.

### 22. Returning `*T` from stack
- `get_db` must `allocator.create(sql.Db)` — cannot return pointer to local.

### 23. SQLite `bindText` index is `c_int`, not `usize`

### 24. `c.S_ISDIR()` returns `bool` in translate-c output
- Do not compare `!= 0`.

---

## C / shell / subprocess traps

### 25. `c.system()` + `cd` → redirect paths must be absolute
- `cd fixture && cmd > .tmp/out` resolves `.tmp` under fixture, not repo root. Build absolute paths with `getcwd` before redirects.

### 26. Inline `allocPrint` inside `path.join` leaks
- `join(allocator, &.{ cwd, try allocPrint(…) })` — join duplicates; inner alloc orphaned. Assign + `defer` first.

### 27. Subprocess cwd vs argv paths
- `run_subprocess` shells out with `cd {cwd} && {cmd}`. Passing full relative path `tmp/part-1/index.scip` to `scip expt-convert` fails (`no such file or directory`) because cwd is already `tmp/part-1`. **Use basename** for scip input/output when cwd is the work dir.

### 28. `std.process.run` could not match Python indexing behavior
- `scip-typescript` indexing failed under `std.process.run` (env, cwd). Python uses `subprocess.run` inheriting parent env. Fix: `c.system()` shell commands + temp stdout/stderr files — same approach as test harness (#25).
- `indexer_env` returning `Environ.Map` vs `?[]const u8` caused follow-on errors (`env.deinit()` on a string). With `c.system()`, only `NODE_OPTIONS` string prefix is needed; parent env inherited.

### 29. `scip --version` parsing trap
- Output: `scip version v0.8.1\n`. Splitting on `"v"` hits **`version`** first → version part `"ersion "`, parse fails, `ensure_scip_binary` rejects valid binary.
- Fix: split on `"version v"` (or trim + parse semver from tail), not bare `"v"`.

### 30. `scip_version_at` cannot use `try` in `?ScipVersion` function
- Use `catch return null` at each allocation site.

---

## SQL / queries traps

### 31. LIKE `ESCAPE` backslash in Zig SQL strings
- `get_members` returned **0 SQL rows** while identical query in `sqlite3` CLI returned rows. Pattern and data were correct; bug was `ESCAPE '\\'` vs `ESCAPE '\'` in the Zig multiline string — wrong escape character in emitted SQL.
- **Lesson:** When CLI works but bound prepared statement does not, diff the literal `ESCAPE` clause byte-for-byte.

### 32. Prepared statements need explicit binds
- Building `WHERE gs.symbol LIKE ?` without `stmt.bindText` → empty results. Python often interpolates; Zig port must bind every `?`.

### 33. `resolve_symbol` module import vs local `sql` variable
- `const sql = @import("sql.zig")` clashes with `const sql = try std.fmt.allocPrint(…)` for query text.

---

## Memory / ownership traps

### 34. SafeAllocator leaks on error paths in `get_db` / indexing
- Intermediate `cache_dir`, `db_path`, `node_options` strings need `defer free` on all paths.

### 35. `extract_leaf_name` returns a view, not an allocation
- `defer allocator.free(name)` on result → "free of unallocated memory".

### 36. `get_def_location` returns owned `relative_path`
- Callers must `allocator.free` after use.

### 37. `project_cache_slug` ArrayList
- `errdefer deinit` vs `defer deinit` — internal buffer leaked if only errdefer.

---

## Port logic mismatches (looked like Zig bugs, were wrong Python parity)

### 38. Session DB path bypassed cache
- Zig opened `{project_root}/.scip-cli/index.db`; Python `session.setup` → `get_db` → `~/.cache/scip-cli/projects/{slug}/index.db`.

### 39. `index_build_lock` returns `void`
- Code did `defer posix.close(lock)` on void.

### 40. Double-free in `find_project_root_and_language`
- `defer free(current)` while returning `current` as `.root`.

---

## Test / infra surprises

### 41. Cross-test harness: no `std.Io` in tests → `c.system()` + absolute redirect paths (see #25–26).

### 42. `--version` on stderr
- `std.debug.print` fails cross-comparison expecting stdout.

### 43. Fixture path rename (`sample-project` → `typescript-project`) — sync script / expectations drift, not Zig per se.

---

## Edit / merge accidents

### 44. Orphaned function body in `indexing.zig`
- `convert_scip_to_db` lost its `fn` line during refactor; body sat at file scope → compile errors. Grep for stray top-level statements after large edits.

### 45. Removing `io` from indexing/session cascaded compile errors
- `session.setup`, `get_db`, `index_project`, `analyze.main`, `reindex.main`, `main.zig` dispatch — all still passed `io` until updated. Not a stdlib surprise but high churn when pivoting subprocess strategy.

### 46. Cross-test shell: `HOME=` must be one argv token
- **Blindside:** `cmd_parts` like `.{ "HOME=", home_dir, binary, … }` makes the shell run `home_dir` as the command after `HOME=` assignment — reindex never runs, all parity tests skip or fail mysteriously.
- **Fix:** single token `try allocPrint("HOME={s}", .{home_dir})` before `binary` in the `c.system` command string.
- **Iterations:** 3+ before root cause found.

### 47. `symbol_matches_qualifier` typeLiteral branch used `simple_regex_match` → always false
- **Blindside:** Qualified search (`Options.verbose`) returned "No symbols found" while Python worked. Stub regex returned false for every typeLiteral field pattern.
- **Fix:** explicit `matches_type_literal_field` (digits + `:leaf.` suffix), no regex.
- **Iterations:** 2+ (regex stub, then def-location fallback, then qualifier fix).

### 48. Analyze `(none)` rows must be heap-allocated
- **Blindside:** `sections.run_checks` duplicated a stack `"(none)"` literal into output; `free_sections` called `allocator.free` on it → panic after successful stdout.
- **Fix:** `empty_lines()` allocates owned `"(none)"` string; never free string literals.
- **Iterations:** 3+ (output format, budget logic, then crash on teardown).

### 49. `code --snippet` parity: `trim` vs `trimEnd`
- **Blindside:** Python uses `lines[0].rstrip()` (keeps leading indent). Zig `std.mem.trim` stripped leading spaces → `run():` vs `  run():` mismatch in cross-test.
- **Fix:** `std.mem.trimEnd` only (0.17: no `trimRight` — see #5).
- **Iterations:** 2+.

### 50. `format_def_body` full mode joined lines without newlines
- **`--full` output** collapsed multi-line defs into one line; Python joins with embedded newlines from `readlines()`.
- **Fix:** insert `\n` between lines in `ml == 0 && mc == 0` branch.

### 51. `refs` exact line: `max_line` used `start_line` only
- **Blindside:** `Widget.run` refs showed `user.ts:1` vs Python `user.ts:5`. `all_single_line` stayed true when `end_line` was null; `max_line` ignored `end_line` for chunk span.
- **Fix:** `max_line` from `end_line`; `end_line == null` ⇒ not single-line; scan source for leaf in range.

### 52. `resolve_symbol` missing substring fallback
- **Blindside:** Short names like `io` match `Options` via substring in Python (`%io%` + tail filter). Zig only used structured LIKE patterns → `Symbol not found` for `deps io`.
- **Fix:** second query `LIKE '%escaped%'` + `symbol_matches_substring_search`.

### 53. `is_direct_member` typeLiteral suffix expected `#.` not `.`
- **Blindside:** `members Options` empty — pattern required `typeLiteral0:verbose#.` instead of `typeLiteral0:verbose.`.
- **Iterations:** 2+ (SQL ESCAPE was already fixed in #31; member filter was separate bug).

### 54. `search` def location: `get_def_location` alone misses typeLiteral fields
- **Blindside:** Qualified search found symbol but printed `?:?` — need `source.resolve_def_location` + `resolve_document_path` fallback like Python `search.py`.

### 55. `std.fs.cwd()` / `openDir` gone — analyze dir detection
- **Blindside:** `filesystem_dir_scope` used `std.fs.cwd().openDir` for analyze targets; 0.17 has no `cwd()` on `std.fs`. Fell back to SQL-only `indexed_dir_scope` (documents prefix match).
- **Iterations:** 2+ (`trimRight` → `trimEnd` in same file).

### 56. Cross-test `HOME` poisoned the persistent agent shell
- **Symptom:** `echo ~` → `.../tests/cross/py-fixture-home`; `git config` / `gh` broke despite real `~/.gitconfig`.
- **Cause:** Not Cursor magic — the path is `setupFixture(..., "py-fixture")` + `-home`. Prior agent debugging used multi-line shell with a **bare** `HOME=/path/to/py-fixture-home` line. In Cursor's **persistent** shell that assignment sticks for later commands. `zig build test-cross` via `c.system("cd … && HOME=… binary")` runs in a child shell and does **not** export to the parent; the leak is copy-paste / manual repro scripts, not the test binary.
- **Fix:** Cross harness uses `std.process.run` + `environ_map` (Go `exec.Command` style) — no shell `HOME=`. `scripts/dev-env.sh` resets `HOME` when it contains `/tests/cross/`; `cache_base()` honors `SCIP_CLI_CACHE`.
- **Lesson:** Never bare-assign `HOME=` in a persistent shell; use `env HOME=… cmd` or one-shot `( … )`. Hooks source `dev-env.sh`.


### 57. `zig build -Doptimize=ReleaseFast` is too slow for AI edit loops

- **Blindside:** A full ReleaseFast build is ~25s+ on this project. Agents verify every small change with `make build`, background the compile, lose the terminal on restart, and get far fewer feedback cycles than Go (`go build`) or Rust incremental `cargo check`.
- **Why it matters for the language experiment:** Iteration cost is a first-class AI-coding metric. Zig’s compile times punish the same TDD/port loop that stays snappy in the other ports.
- **Mitigation:** Prefer `zig build` / `zig build test` (or narrower check targets) while editing; reserve ReleaseFast for final smoke tests.


---

## Meta

| Pattern | Share of wasted time |
|--------|----------------------|
| 0.17 stdlib removed → C interop | ~40% |
| Slow full ReleaseFast builds (AI loop latency) | ~10% |
| `std.Io` / process API churn (then abandoned for `c.system` in indexing) | ~20% |
| Ownership / defer / leaks | ~15% |
| SQL string / bind / ESCAPE subtlety | ~10% |
| String parsing / path basename with shell cwd | ~10% |
| Anonymous struct / type mismatches | ~5% |

**Using 0.17.0-dev:** expect to read std source, not docs. Stable 0.14.x would have avoided much of §1–12; this project pinned 0.17 anyway.
