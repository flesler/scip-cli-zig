# Zig-port overlays applied after copying scip_cli/SKILL.md from upstream.
# Keep this small: upstream owns flags, commands, and agent workflows.

s#\*\*Contributors:\*\* keep `pip install -e .`.*#**Contributors:** `zig build` → `./zig-out/bin/scip-cli`. Do **not** replace `scip-cli` on PATH.#
s/`scip_cli`, `src\/pkg\/`/`src\/`, `src\/commands\/`/
s/analyze scip_cli` or `analyze scip_cli\/queries.py`/analyze src\/queries` or `analyze src\/commands\/code.zig`/
