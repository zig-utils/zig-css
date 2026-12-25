# Configuration

zig-css reads the first of `css.config.ts`, `css.config.js`, `css.config.mjs`,
`css.config.json` and `css.config.jsonc` in the current directory, or the file
given with `--config`. Scripts are evaluated with `bun`, or `node` when bun is
not installed; JSON needs neither and may contain comments.

```jsonc
{
  "content": ["./src/**/*.{html,js,ts,jsx,tsx,stx}"],
  "output": "./dist/styles.css",
  "minify": true
}
```

A wrong value is an error that names the setting. An unknown one is a warning.

## Files

| Setting | Default | |
| --- | --- | --- |
| `content` | `["./src/**/*.{html,js,ts,jsx,tsx,stx}"]` | Files to look for classes in |
| `output` | `"./dist/styles.css"` | |
| `input` | none | A stylesheet to process and append; not the same file as `output` |
| `minify` | `true` | |
| `watch` | `false` | Make `build` behave like `watch` |
| `verbose` | `false` | |

Patterns support `*`, `?`, `[a-z]`, `{a,b}` and `**`. One that starts with `!`
excludes files. Wildcards skip names that start with a dot, and `**` skips
`node_modules`; a pattern that names such a directory looks inside it.

## Classes

| Setting | Default | |
| --- | --- | --- |
| `shortcuts` | `{}` | `"btn": "px-4 py-2"`; a list works too, and they may nest |
| `safelist` | `[]` | Always generated: `"bg-{red,blue}-500"`, or `{ "pattern": "bg-*", "variants": ["hover"] }` to add variants to classes that are found |
| `blocklist` | `[]` | Never generated; `*` matches anything |
| `variants` | all on | `{ "print": false }` switches one off |
| `darkMode` | `"class"` | `"media"` follows the system |
| `darkClass` | `"dark"` | The class for the `"class"` strategy |

## Theme

`theme` takes `colors`, `spacing`, `fontSize`, `fontFamily`, `lineHeight`,
`screens`, `containers`, `borderRadius`, `boxShadow`, `animation`, `keyframes`
and `modes`. It is merged with the default theme, with or without `extend`.

```json
{
  "theme": {
    "colors": {
      "brand": { "DEFAULT": "#4f46e5", "dark": "#3730a3" },
      "surface": { "light": "#ffffff", "dark": "#0b0b0f" }
    },
    "modes": { "dark": ".dark" },
    "keyframes": { "pop": { "from": { "scale": "0.9" }, "to": { "scale": "1" } } },
    "animation": { "pop": "pop 150ms ease-out" }
  }
}
```

A color whose keys are the names of `modes` (and `light`) becomes a CSS
variable that changes with the mode, so `bg-surface` needs no `dark:`.

| Setting | Default | |
| --- | --- | --- |
| `cssVariables` | `false` | Emit your own colors as variables on `:root` |
| `colorVariables` | `[]` | Palettes read through `var(--color-name-500, ...)` |
| `fonts` | none | `{ "google": ["Inter:wght@400;700"], "display": "swap", "faces": ["@font-face { ... }"] }` |

## Base styles

`preflights` lists what goes in front of the utilities: `tailwind` (the
default), `forms`, `select`, `typography`, `minimal`, `modern`, `normalize`,
`sanitize` or `meyer`, the path of a CSS file, or `{ "css": "..." }`.
`includePreflight: false` or `--no-preflight` leaves all of it out.

`layers` declares cascade layers: `["reset", "tc-base", "tc-utilities"]`. The
utilities are then placed in `tc-utilities`; without it they are in no layer.

## Presets

`presets` is a list of objects with a `theme`, `shortcuts`, `variants` and
`preflights`. Later ones win over earlier ones, and the config over all.

## Your own stylesheet

In the `input` stylesheet, `@apply` stands for the styles of utilities and
`theme()` for a theme value. Everything else is copied as it is.

```css
.btn {
  @apply px-4 py-2 rounded hover:bg-blue-600 md:px-6;
  margin: calc(theme(spacing.4) * -1);
  border-color: theme(colors.blue.500 / 50%);
  color: theme(colors.accent, rebeccapurple);
}
```

`theme()` also works in the brackets of a class, as in
`w-[calc(100%-theme(spacing.4))]`.

Variants become nested rules, which every current browser supports. Names that
do not exist are reported with their line and column.

## Other ways to write classes

`attributify` reads utilities from attributes, `<div tc-p="4" tc-flex>`:
`{ "enabled": true, "prefix": "tc-", "ignoreAttributes": [] }`.

`bracketSyntax` reads groups, `flex[col jc-center]`:
`{ "enabled": true, "colonSyntax": false, "aliases": {} }`. With `colonSyntax`,
`p:4` means `p-4`.

## Where classes are found

- in `class` and `className` attributes, quoted or not, and in others whose name
  ends in `class`, `Class`, `ClassName` or `ClassNames`;
- in what frameworks add to them: `:class`, `x-class`, `ng-class`, `[class]`,
  `[ngClass]`, `class:list` and `class={...}` with strings, lists and conditions
  such as `{ hidden: !open }`, and `class:hidden={!open}` and `[class.hidden]`
  for a single class;
- in the template code inside an attribute: `{{ }}`, `{% %}`, `<% %>`, `<? ?>`;
- in `class: "..."` and `:class => "..."`, and in `className` and `classList` in
  scripts;
- in the arguments of `cn`, `cx`, `clsx`, `classnames`, `cva`, `tv`, `twMerge`
  and `twJoin`, and in `` tw`...` ``;
- in every other string of a script, but only names with a `-`, `:`, `/` or `[`,
  since single words are too common there.

`codeStrings` turns the last two off with `{ "enabled": false }`. Names that are
put together from pieces, as in `` `p-${size}` ``, cannot be found: write them
in full or add them to `safelist`.

`compileClass` turns `class=":tc: px-4 py-2"` into one generated class:
`{ "enabled": true, "trigger": ":tc:", "classPrefix": "tc-", "outDir": "./dist" }`.
The changed files are written to `outDir`, by default the directory of
`output`; the originals are never touched.

## Icons

`i-<collection>-<name>` draws an icon of an
[Iconify](https://iconify.design) collection installed as
`@iconify-json/<collection>`.

## Environment

Every setting can be overridden: `ZIG_CSS_OUTPUT`, `ZIG_CSS_MINIFY`,
`ZIG_CSS_INCLUDEPREFLIGHT`, `ZIG_CSS_ATTRIBUTIFY_ENABLED`.

## Differences from ts-css

The format is that of ts-css. What cannot be expressed as data has to be
written differently: `rules` are functions and only available through the
[library](LIBRARY.md), `safelist` takes patterns instead of regular
expressions, and `styles` does not exist.
