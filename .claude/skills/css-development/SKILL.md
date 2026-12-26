---
name: css-development
description: Develop zig-css (formerly zig-crosswind), the native Zig sibling of ts-css with Tailwind-compatible utilities, variants, @apply/theme(), Iconify icons, CSS parser/minifier, and 5,000+ class parity tests. Use when editing src/engine/, src/css/, src/project/, src/cli/, comparing utility output against ts-css, or building multi-platform releases.
---

# zig-css development

`zig-css` is the native Zig sibling of `stacksjs/ts-css` (same utility classes,
config via `zig-config`, and CLI commands), built with Zig `0.17.1` (pinned in
`build.zig.zon` and `deps.yaml`).

## 1. Architecture map

- Library entry & CLI: [`src/zig_css.zig`](../../../src/zig_css.zig), [`src/main.zig`](../../../src/main.zig), [`src/cli/`](../../../src/cli/) (`args.zig`, `commands.zig`)
- Utility engine: [`src/engine/`](../../../src/engine/) (`engine.zig`, `generator.zig`, `extract.zig`, `color.zig`, `attributes.zig`, `groups.zig`, `compile_class.zig`, `icons.zig`, `config.zig`, `data/`)
- CSS parser & minifier: [`src/css/`](../../../src/css/) (`tokenizer.zig`, `parser.zig`, `ast.zig`, `selectors.zig`, `printer.zig`, `css.zig`)
- Project scanner & watcher: [`src/project/`](../../../src/project/) (`scanner.zig`, `glob.zig`, `builder.zig`, `watcher.zig`, `settings.zig`, `evaluate.js`)
- Docs: [`docs/BUILD.md`](../../../docs/BUILD.md), [`docs/CONFIGURATION.md`](../../../docs/CONFIGURATION.md), [`docs/LIBRARY.md`](../../../docs/LIBRARY.md)

## 2. Parity and CSS-output invariants

- **`ts-css` parity:** Every test run compares output against `ts-css` across
  5,000+ utility classes. Whenever adding a utility or fixing a CSS formatting
  quirk (e.g. unit on `0` inside `calc()`/`space`/`divide`/`ring-0`, colors with
  spaces vs shadows, negative underline offsets, arbitrary pixel borders,
  invalid `inherit` or percentage values), record the new classes and expected
  differences in the engine test suite.
- Keep `zig build fmt` clean on every commit.

## 3. Build, test, and benchmark commands

```bash
zig build test                          # full test suite including ts-css parity
zig build test -Dtest-filter=<substr>   # filter tests by name substring
zig build fmt                           # check Zig formatting
zig build bench -Doptimize=ReleaseFast  # engine benchmark
zig build run -Drun-arg=--help          # run CLI (repeatable -Drun-arg)
zig build release                       # ReleaseFast binary
zig build release-small                 # ReleaseSmall binary
zig build build-all                     # cross-compile all release targets
```

## 4. Commit conventions

- Push small conventional commits directly to `origin/main` as the human author.
  Never create PRs or side branches, and never add `Co-Authored-By` trailers.
