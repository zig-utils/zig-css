# Building and testing

zig-css needs Zig 0.17.1 or later. Its one dependency,
[zig-config](https://github.com/zig-utils/zig-config), is fetched by the build.

| Command | What it does |
| --- | --- |
| `zig build` | Debug build in `zig-out/bin/zig-css` |
| `zig build run -Drun-arg=build -Drun-arg=--minify` | Build and run with arguments |
| `zig build test` | All tests |
| `zig build test-lib`, `test-cli`, `test-conformance` | One of the suites |
| `zig build fmt` | Check formatting |
| `zig build bench` | Time generating and minifying |
| `zig build release`, `release-small` | Optimized for speed or size |
| `zig build build-all` | Every platform, in `zig-out/dist/<platform>` |
| `zig build build-linux-x86_64` | One platform; see `zig build --help` |

`-Dtest-filter=<text>` runs only the tests whose name contains the text.
`-Dstrip` leaves out debug information, which also makes compiling need less
memory; `-j1` limits it to one step at a time.

## Conformance

`test/conformance/ts-css.json` holds what
[ts-css](https://github.com/stacksjs/ts-css) generates for several thousand
class names. `zig build test-conformance` compares every one of them. Where
zig-css deliberately differs, the expected CSS is in
`test/conformance/ours.json`, and classes ts-css does not have are in
`additions.json` next to it. The differences:

- a class whose arbitrary `animation` names a known animation also emits its
  `@keyframes`;
- class names cut off in the middle, or with a modifier that means nothing,
  generate nothing;
- the colors of a gradient leave room for a position, as in `from-10%`;
- a length in brackets is a size, not a color, as in `border-[3px]`;
- a zero inside `calc()` has a unit, as in `space-x-0`: browsers reject it
  without one;
- two variants that each look at another element, as in
  `group-hover:group-focus:`, need not be about the same one.
