import { check, done } from "./lib.mjs";

// ── TOML ─────────────────────────────────────────────────────────────

const sampleToml = `
# Application config
title = "fairyfly"
port = 8_080
hex = 0x2a
ratio = 1.5
enabled = true
created = 2026-12-25T10:00:00Z
a.b.c = 'literal'
multi = """
hello \\
  world"""

[server]
hosts = ["localhost", "127.0.0.1",]
inline = { x = 1, y = "ok" }

[[routes]]
path = "/health"
[[routes]]
path = "/users"
`;

const parsedToml = TOML.parse(sampleToml);
check("TOML string", parsedToml.title === "fairyfly");
check("TOML int with underscore", parsedToml.port === 8080);
check("TOML hex int", parsedToml.hex === 42);
check("TOML float", parsedToml.ratio === 1.5);
check("TOML bool", parsedToml.enabled === true);
check("TOML datetime string", parsedToml.created === "2026-12-25T10:00:00Z");
check("TOML dotted key", parsedToml.a.b.c === "literal");
check("TOML multiline backslash trim", parsedToml.multi === "hello world");
check("TOML array + trailing comma", parsedToml.server.hosts.length === 2 && parsedToml.server.hosts[1] === "127.0.0.1");
check("TOML inline table", parsedToml.server.inline.x === 1 && parsedToml.server.inline.y === "ok");
check("TOML array of tables", parsedToml.routes.length === 2 && parsedToml.routes[1].path === "/users");

const tomlText = TOML.stringify({ name: "ff", db: { port: 5432 }, items: [{ id: 1 }, { id: 2 }] });
const reparsed = TOML.parse(tomlText);
check("TOML stringify roundtrip", reparsed.name === "ff" && reparsed.db.port === 5432 && reparsed.items[1].id === 2);

let tomlSyntaxErr = false;
try { TOML.parse('bad = "unclosed\n'); } catch (e) { tomlSyntaxErr = e instanceof SyntaxError; }
check("TOML invalid throws SyntaxError", tomlSyntaxErr);

const protoToml = TOML.parse('__proto__ = { polluted = true }\n');
check("TOML __proto__ safe", ({}).polluted === undefined && Object.getOwnPropertyDescriptor(protoToml, "__proto__").value.polluted === true);

let tomlCycleErr = false;
try {
  const cyc = {};
  cyc.self = cyc;
  TOML.stringify(cyc);
} catch (e) {
  tomlCycleErr = e instanceof TypeError;
}
check("TOML.stringify rejects circular reference", tomlCycleErr);

// ── CSV (batch + stringify + streaming) ──────────────────────────────

const rawCsv = '\uFEFFname,role,note\r\n"alice",admin,"hello, ""world""\nline2"\r\nbob,user,plain\r\n';
const rowsObj = CSV.parse(rawCsv, { headers: true });
check("CSV headers: true row count", rowsObj.length === 2);
check("CSV BOM + quotes + embedded newline", rowsObj[0].name === "alice" && rowsObj[0].note === 'hello, "world"\nline2');
check("CSV second row", rowsObj[1].name === "bob" && rowsObj[1].role === "user");

const rowsArr = CSV.parse("1; 2 ; 3\n# skip\n4;5;6\n", { delimiter: ";", trim: true, comment: "#" });
check("CSV custom delimiter + trim + comment", rowsArr.length === 2 && rowsArr[0][1] === "2" && rowsArr[1][2] === "6");

const csvOut = CSV.stringify(rowsObj, { headers: true });
const csvBack = CSV.parse(csvOut, { headers: true });
check("CSV stringify roundtrip", csvBack.length === 2 && csvBack[0].note === rowsObj[0].note);

// Streaming 1-byte chunked parser
const parser = new CSV.Parser({ headers: true });
const te = new TextEncoder();
const bytes = te.encode(rawCsv);
const streamed = [];
for (let i = 0; i < bytes.length; i += 1) {
  const out = parser.push(bytes.subarray(i, i + 1));
  for (const r of out) streamed.push(r);
}
for (const r of parser.finish()) streamed.push(r);
check("CSV.Parser 1-byte streaming matches batch", JSON.stringify(streamed) === JSON.stringify(rowsObj));

let csvErr = false;
try { CSV.parse('a,"unclosed'); } catch (e) { csvErr = e instanceof SyntaxError; }
check("CSV unterminated quote throws SyntaxError", csvErr);

done("toml_csv");
