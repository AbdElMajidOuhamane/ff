---
title: TypeScript
description: Native .ts, .mts, and .cts execution, zero-dependency type stripping, and bytecode compilation.
order: 16
---

# TypeScript

Fairyfly executes `.ts`, `.mts`, and `.cts` files directly with **no external transpiler or `node_modules` dependency**. Before passing source to QuickJS-ng, the runtime runs a single-pass, in-place type stripper (`src/util/ts_strip.zig`) that blanks TypeScript-only syntax with ASCII spaces—preserving line and column numbers for stack traces.

## Running `.ts` files

```sh
ff server.ts --allow-net=0.0.0.0:3000
```

Watch mode works identically (note: `ff test` currently discovers `*.test.js` files only, and `ff start` does **not** strip TypeScript from `ff.json`'s `"main"` — use `ff <file.ts>`, `ff --watch <file.ts>`, or `ff compile <file.ts>`):

```sh
ff --watch server.ts --allow-net
```

## Supported syntax

- Type annotations on variables, parameters, and return types (including function types `() => boolean` and object return type literals `(): { ok: boolean }`)
- `interface`, `type` aliases (single-line and multi-line), `declare`, `import type`, `export type`, `export interface`
- Generics (`<T>`), `as`, `satisfies`, `implements`, optional parameter `?`, and postfix non-null `!`
- Standard ESM `import` / `export` with `.js` specifiers resolving to `.ts` files (`import { greet } from "./mod.js"` resolves `./mod.ts` when `./mod.js` is absent)

## Compiling TypeScript

`ff compile` strips types before compiling to QuickJS bytecode (`.ffbc`) or packaging a standalone executable:

```sh
ff compile app.ts -o app.ffbc
ff compile app.ts --standalone -o app
```

Standalone binaries reject files that contain runtime `import` statements; `import type` and `interface` declarations are stripped prior to that check.

## Scope & type checking

`ff` performs **type stripping only** (like Node's `--experimental-strip-types`)—it does not perform static type checking or emit `enum` / `namespace` runtime transforms. Run `tsc --noEmit` in CI or your editor for full type checking.
