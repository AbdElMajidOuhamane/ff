---
title: Schema Validation
description: Native Schema validator and validate() helper for request payloads and structured data.
order: 27
---

# Schema Validation (`Schema`, `validate`)

Fairyfly provides a zero-dependency native validator via `Schema` and `validate(definition, value)` with no permission flags required.

## `new Schema(definition)`

```js
const UserSchema = new Schema({
  type: "object",
  additionalProperties: false,
  properties: {
    id: { type: "string", format: "uuid" },
    email: { type: "string", format: "email" },
    age: { type: "integer", min: 18, max: 120 },
    role: { type: "string", enum: ["admin", "user"] },
    tags: { type: "array", items: { type: "string" }, minItems: 1 },
    bio: { type: "string", optional: true, nullable: true },
  },
});

const result = UserSchema.safeParse(input);
if (result.ok) {
  console.log(result.data);
} else {
  // Array of { path, message }
  console.log(result.errors);
}
```

- `schema.safeParse(value)` → `{ ok: true, data }` or `{ ok: false, errors: [{ path, message }, ...] }`
- `schema.parse(value)` → returns `value` on success, or throws a `TypeError` on validation failure
- `validate(definition, value)` → one-shot helper returning the same `{ ok, data | errors }` shape

## Supported Rules

| Rule | Applies to | Description |
| --- | --- | --- |
| `type` | all | `"string"`, `"number"`, `"integer"`, `"boolean"`, `"object"`, `"array"`, `"any"` (`"any"` accepts `null` as well as every other value) |
| `optional` | object fields | Allow `undefined` / missing key |
| `nullable` | all | Allow `null` |
| `enum` | all | Array of allowed values |
| `min` / `max` | `number`, `integer` | Numeric inclusive bounds |
| `minLength` / `maxLength` | `string` | String length bounds |
| `format` | `string` | `"uuid"`, `"email"`, `"url"`, `"iso-date"`, `"date-time"` |
| `properties` | `object` | Map of nested field schemas |
| `additionalProperties` | `object` | Set `false` to reject unknown keys; enforcement requires a `properties` map (even `{}`) to be present |
| `items` | `array` | Schema applied to each element |
| `minItems` / `maxItems` | `array` | Array length bounds |

## Limits

- `MAX_SCHEMA_DEPTH = 16`, `MAX_SCHEMA_ERRORS = 32`, `MAX_PATH_BYTES = 256`
- `MAX_ENUM_ITEMS = 256`, `MAX_ARRAY_VALIDATE = 10_000`, `MAX_PROPS_VALIDATE = 256`
