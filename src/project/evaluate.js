// Prints a JavaScript or TypeScript config as JSON. Run by `settings.zig`
// with the path of the config as its last argument.
import { pathToFileURL } from 'node:url'

// Whatever the config logs must not end up in the JSON.
console.log = console.info = console.debug = console.error

const fail = (message) => {
  process.stderr.write(message)
  process.exit(1)
}

const module = await import(pathToFileURL(process.argv.at(-1)).href)
const config = await (module.default ?? module)
if (config === null || typeof config !== 'object')
  fail('it has to export an object')

for (const source of [config, ...(config.presets ?? [])]) {
  if (source.rules?.length > 0)
    fail('`rules` holds functions, which only a program can use: add them to `Config.rules` through the Zig library, or use `shortcuts`')
}

const json = JSON.stringify(config, (key, value) => {
  if (value instanceof RegExp)
    return fail(`${value} is a regular expression: write a pattern such as "bg-*-500" instead`)
  if (typeof value?.getCSS === 'function')
    return { css: value.getCSS() }
  return value
})
process.stdout.write(json)
