# zig-css

Utility classes to CSS, in one native binary. The Zig sibling of
[ts-css](https://github.com/stacksjs/ts-css): the same classes, the same config
and the same commands.

- Tailwind-compatible utilities, variants, arbitrary values and dark mode
- `@apply` and `theme()` in your own stylesheets
- Shortcuts, safelists, presets, attributify, bracket groups, compiled classes
- Iconify icons as plain CSS
- A CSS parser and minifier, as commands and as a library
- Compared with ts-css on over 5,000 classes in every test run

## Install

zig-css needs Zig 0.17.1 or later.

```bash
git clone https://github.com/zig-utils/zig-css
cd zig-css
zig build release
```

The program is `zig-out/bin/zig-css`. To use it from Zig code, see
[the library](docs/LIBRARY.md).

## Start

```bash
zig-css init
zig-css build
```

`init` writes `css.config.json`:

```json
{
  "content": ["./src/**/*.{html,js,ts,jsx,tsx,stx}"],
  "output": "./dist/styles.css",
  "minify": false
}
```

`build` finds the classes in those files and writes the CSS they need:

```html
<button class="px-4 py-2 rounded bg-blue-500 hover:bg-blue-600 md:px-6">Save</button>
```

`zig-css watch` rebuilds when a file or the config changes.
[Configuration](docs/CONFIGURATION.md) describes every setting, and
[the example](examples/basic-landing-page) is a complete page.

## Classes

```html
<!-- Variants, which can be combined -->
<a class="hover:underline md:dark:focus-visible:ring-2 group-hover/card:opacity-100">
<input class="peer"><p class="peer-invalid:block hidden">

<!-- Arbitrary values, properties and variants -->
<div class="w-[calc(100%-2rem)] bg-[#1da1f2]/50 [mask-type:luminance] [&>p]:mt-4">

<!-- (--x) is short for [var(--x)], as a value or as an opacity -->
<div class="bg-(--brand) p-(--gap) text-black/(--dim)">

<!-- Container queries, negative values, important -->
<div class="@container"><p class="@md:flex -mt-4 p-0!">
```

## Commands

| Command | |
| --- | --- |
| `build` | Build CSS from content files |
| `watch` | Build and watch for changes |
| `init` | Create a `css.config.json` |
| `check` | Validate the config without building |
| `analyze` | Show which utilities are used, also as `--json` |
| `clean` | Remove the output file |
| `preflight` | Write only the base styles |
| `minify <file>` | Minify a CSS file |
| `parse <file>` | Print its syntax tree as JSON |
| `format <file>` | Print it with uniform spacing, on one line |

`zig-css <command> --help` lists the options. `minify`, `parse` and `format`
print their result, or write it with `--output <path>`; a `-` in place of a file
reads standard input. Progress goes to standard output, warnings and errors to
standard error; the exit code is 1 when something failed and 2 when the command
line was wrong.

## Development

```bash
zig build test
```

[Building and testing](docs/BUILD.md) has the other steps. The code is in three
parts: `src/css` reads and writes CSS, `src/engine` turns classes into CSS, and
`src/project` deals with files and the config. `src/cli` is the command line.

## Community

[Discussions on GitHub](https://github.com/zig-utils/zig-css/discussions) for
anything worth finding again, and the
[zig-utils Discord server](https://discord.gg/f7wBym6JF2) for everything else.

## License

MIT, see [LICENSE](LICENSE).
