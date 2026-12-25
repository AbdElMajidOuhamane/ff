---
title: Modules
description: ESM imports that resolve — relative paths, bare packages, and the lookup rules.
order: 12
---

# Modules

Files ending in `.mjs` or `.mts` always run as ES modules. For `.js` (and `.ts` / `.cts`) files, Fairyfly tries classic-script compilation and falls back to ES module evaluation when `import`, `export`, or top-level `await` is present (`ff -e` code always runs as a classic script — no `import`/`export` or top-level `await`). `import` is the only loader — there is no `require()`, no CommonJS, and no URL imports. Three specifier shapes resolve: relative (`./`, `../`), absolute (`/`), and bare (`marked`).

## Quick look

```js
// main.js
import { greet } from "./greet.js";
import { marked } from "marked";

console.log(greet("ada"));
console.log(marked.parse("# hi"));
```

```js
// greet.js
export function greet(name) {
  return `hello, ${name}`;
}
```

```sh
ff imprint marked@18.0.11
ff main.js
# hello, ada
# <h1>hi</h1>
```

Top-level `await` works in every **module** — no async wrapper needed:

```js
const res = await fetch("https://example.com/");
console.log(res.status);
```

## Relative imports: `./` and `../`

Joined onto the importer's directory. An extensionless specifier probes
`X.ts`, `X.js`, `X/index.ts`, then `X/index.js`; an explicit `.js` specifier
falls back to `X.ts` when `X.js` does not exist, and other extensions load
literally:

```js
import { router } from "./router.js";     // ./router.js (or ./router.ts if missing)
import { legacy } from "./legacy";        // probes ./legacy.ts, ./legacy.js, ./legacy/index.ts, ./legacy/index.js
import { check } from "./lib.mjs";        // .mjs works too — any literal name
import { db } from "../shared/db.js";     // up one, then down
```

> **Note:** Extensionless probing tries `X.ts`, `X.js`, `X/index.ts`, and `X/index.js` — other
> extensions (`.mjs`, `.mts`, `.json`, …) must be written out. If none
> hits, the loader error names `X.js`.

`..` segments normalize against the importer dir (`./a/../b.js` → `./b.js`); leading `/` on absolute paths is preserved so excess `..` segments clamp cleanly at `/`.

## Bare imports: packages

Anything not starting with `.`, `/`, or containing `://` is bare, and walks **up** the directory tree through `node_modules/<pkg>`:

```js
import { marked } from "marked";            // node_modules/marked/…
import Button from "@scope/ui/button.js";   // scoped: node_modules/@scope/ui/…
```

For each level (starting at the importer's dir, then each parent), the first `node_modules/<pkg>` hit wins via these rules, in order:

| Step | Rule |
|------|------|
| 1 | `package.json` `exports` — string form, `import`/`default` conditions, or the `"."` root entry for subpath maps |
| 2 | `package.json` `module` field |
| 3 | `package.json` `main` field |
| 4 | Subpath passthrough — `pkg/rest` loads `node_modules/pkg/rest` when that file exists |
| 5 | Root fallback — bare `pkg` loads `node_modules/pkg/index.js` when it exists |

Then the walk continues to the parent directory. Misses everywhere and the loader prints its standard filename error for the first candidate.

Three sharp edges, all fail **loud**:

- A manifest entry naming a file that isn't on disk is a broken install: `could not load module filename '…'` and a hard error. It never silently falls through to a higher copy (same strictness as npm).
- Subpath imports (`pkg/feature`) need an `exports` map entry (`"./feature"`) or a matching literal file. No map + no file = keep walking, then fail.
- **Directory containment security:** Manifest targets (`main`, `module`, `exports`) and bare subpaths containing `..` or attempting to escape the package directory are rejected. A package cannot use relative escapes to read arbitrary host files.

Install packages first — resolution needs the files:

```sh
ff imprint marked@18.0.11
```

## Absolute paths

A leading `/` resolves from the filesystem root (`..` segments normalize cleanly and clamp at `/`). Extensionless absolute specifiers probe `X.ts`, `X.js`, `X/index.ts`, then `X/index.js` just like relative imports:

```js
import { cfg } from "/etc/myapp/config.js";
```

Missing file = load error.

## `import.meta.url`

Inside any imported ES module, `import.meta.url` is populated as `file://<resolved_path>`. *(In entry modules executed directly by `ff <file>` or `ff start`, `import.meta.url` is currently `undefined`.)*

## Practical example: tiny multi-file API

```sh
ff init -y shop && cd shop
ff imprint marked@18.0.11
```

```js
// products.js
export const products = [
  { id: 1, name: "Boots", price: 120 },
  { id: 2, name: "Hat", price: 35 },
];
```

```js
// views.js
import { marked } from "marked";

export function productList(items) {
  const md = items.map((p) => `- **${p.name}** — $${p.price}`).join("\n");
  return marked.parse(md);
}
```

```js
// main.js
import { products } from "./products.js";
import { productList } from "./views.js";

http.serve({ port: 3000 }, (url) => {
  const path = new URL(url, "http://localhost").pathname;
  if (path === "/") {
    return new Response(productList(products), {
      headers: { "content-type": "text/html" },
    });
  }
  if (path === "/api/products") return Response.json(products);
  return new Response("not found", { status: 404 });
});
```

```sh
ff start --allow-net=0.0.0.0:3000
curl http://127.0.0.1:3000/              # rendered list
curl http://127.0.0.1:3000/api/products  # JSON
```

## Dynamic `import()`

`await import(specifier)` works with the same resolution rules as static `import`:

- Relative specifiers (`./`, `../`) resolve against the **calling module's** directory, not `process.cwd()`.
- Absolute paths (`/abs/path.js`) resolve directly.
- `import.meta.url` is `undefined` in entry scripts launched via `ff <file>` or `ff start` (it is populated for imported modules). When building dynamic paths from the project root, resolve against `process.cwd()` or compute a relative specifier from the calling module.

## Reference

| Specifier | Resolves to |
|-----------|-------------|
| `./x.js`, `../x.js` | Literal join onto importer dir (falls back to `.ts` if `.js` is missing) |
| `./x` (extensionless) | Probes `./x.ts`, `./x.js`, `./x/index.ts`, then `./x/index.js` |
| `pkg`, `pkg/sub` | `node_modules` walk-up via exports → module → main → passthrough → index.js |
| `@scope/pkg` (+ `/sub`) | Same, with scoped directory handling |
| `/abs/path.js` | Literal filesystem path |
| `https://…` / `require()` | Not supported — loader error |

## Troubleshooting

**`could not load module filename '…'`** — the specifier resolved to a path with no file. For relative imports: check the spelling and the extension. For bare imports: run `ff imprint <pkg>` and confirm `node_modules/<pkg>` exists from the importer's directory upward.

**Extensionless relative import fails** — the probe tries `X.ts`, `X.js`, `X/index.ts`, and `X/index.js`. For `.mjs` or `.mts` (or any other extension), write it out.

**`require is not defined`** — ESM only. Convert to `import`, or pick an ESM package.

**Works locally, fails after move** — bare resolution walks up from the *importer's* dir. Moving the importer without its `node_modules` ancestry breaks it; keep project files under the installed root.

**Wrong file loaded from a package** — the manifest's `exports`/`module`/`main` chain picked it. Inspect `node_modules/<pkg>/package.json` to see which entry won.
