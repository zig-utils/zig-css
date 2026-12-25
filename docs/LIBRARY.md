# Using the library

```bash
zig fetch --save git+https://github.com/zig-utils/zig-css
```

```zig
// build.zig
const zig_css = b.dependency("zig_css", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zig_css", zig_css.module("zig_css"));
```

## Classes to CSS

```zig
const zig_css = @import("zig_css");

const sheet = try zig_css.generate(gpa, &.{ "flex", "hover:bg-blue-500" });
defer gpa.free(sheet);
```

With a theme of your own, `Config` and `Generator` give more control. Nothing
here touches the file system.

```zig
const overrides = try std.json.parseFromSliceLeaky(std.json.Value, arena,
    \\{ "colors": { "brand": "#4f46e5" } }
, .{});
const config: zig_css.Config = .{
    .theme = try .init(arena, overrides),
    .dark_mode = .media,
    .rules = &.{stack},
};

var generator: zig_css.Generator = .init(gpa, &config);
defer generator.deinit();
if (!try generator.add("bg-brand")) std.log.warn("not a utility", .{});
const sheet = try generator.toCss(gpa, .{ .preflight = false });
```

Utilities that combine, such as `translate-x-2` and `rotate-45`, share their
values through variables. The stylesheet ends with an `@property` rule for each
one used, which keeps it from reaching the children; `.properties = false`
leaves them out.

A rule looks at a parsed class and says whether it is meant:

```zig
const rules = zig_css.engine.rules;

/// `stack-4`
fn stack(ctx: *rules.Context) rules.Error!bool {
    if (!ctx.is("stack")) return false;
    return ctx.maybe("row-gap", try ctx.spacing(ctx.value() orelse return false));
}
```

## CSS tools

```zig
const short = try zig_css.css.minify(gpa, source, .important);
const tree = try zig_css.css.parse(arena, source);
```

`.important` keeps `/*! ... */` comments, `.none` removes them too. Parsing
never fails: what is not understood is kept as raw text.

`ast.walk` visits every node of a tree, and `ast.clone` copies one so that it
can be changed.

```zig
const selector = try zig_css.css.parseSelector(arena, "ul > li:nth-child(odd)") orelse return error.NotASelector;
const weight = zig_css.css.selectors.specificity(selector); // .ids, .classes, .types
if (zig_css.css.selectors.matches(selector, element, .{})) { ... }
```

`matches`, `selectOne` and `selectAll` work on elements of any type that has the
few functions listed at the top of `src/css/selectors.zig`.

## Projects

`zig_css.project` is what the command line uses: `settings.Loader` reads a
config, `build` scans the files and returns the stylesheet with its warnings,
and `watcher.Watcher` waits for changes.
