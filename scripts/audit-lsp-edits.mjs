#!/usr/bin/env node
/**
 * Deterministic mid-edit LSP diagnostic & completion auditor.
 *
 * Loads `out/web-lsp/haxeon-lsp.wasm` + `out/web-lsp/stdlib.hxpack` directly in Node.js (the exact
 * Wasm LSP running in the browser playground) and replays realistic incomplete-typing states across
 * real Haxeon programs, flagging:
 *   - RAW_TOKEN_LEAK          (internal TokenKind enum names like "Final", "Semicolon", "RightParen")
 *   - FALSE_CASCADE           (downstream "Unknown variable/type" errors on untouched later lines)
 *   - WRONG_LINE_SPAN         (syntax error landing on the next line instead of the incomplete line)
 *   - EMPTY_COMPLETIONS_ON_DOT (0 completion items immediately after `<expr>.` or `<expr>?.`)
 *   - DIAGNOSTIC_NOISE        (3+ diagnostics caused by a single incomplete edit)
 *   - CRASH / SLOW_EDIT       (worker error or > 200 ms latency)
 *
 * Usage:
 *   node scripts/audit-lsp-edits.mjs [--json]
 */
import fs from "node:fs";
import path from "node:path";
import vm from "node:vm";

const root = path.resolve(path.dirname(new URL(import.meta.url).pathname), "..");
const wasmPath = path.join(root, "out", "web-lsp", "haxeon-lsp.wasm");
const packPath = path.join(root, "out", "web-lsp", "stdlib.hxpack");
const hostJsPath = path.join(root, "site", "public", "playground", "app", "haxeon-host.js");
const jsonMode = process.argv.includes("--json");

for (const required of [wasmPath, packPath, hostJsPath]) {
  if (!fs.existsSync(required)) {
    console.error(`Missing ${path.relative(root, required)} — run site/scripts/build-playground.sh first.`);
    process.exit(2);
  }
}

// Load HaxeonWasmHost into an isolated sandbox object so we reuse the exact browser Wasm bridge.
const hostSandbox = {
  WebAssembly,
  TextEncoder,
  TextDecoder,
  console,
  performance,
  URL,
  Uint8Array,
  Int32Array,
  DataView,
  ArrayBuffer,
  Math,
  Date,
  Map,
  Set,
  Promise,
  Error,
  RangeError,
  TypeError,
  setTimeout,
  clearTimeout,
};
hostSandbox.globalThis = hostSandbox;
hostSandbox.self = hostSandbox;
vm.runInNewContext(fs.readFileSync(hostJsPath, "utf8"), hostSandbox, { filename: hostJsPath });
const HaxeonWasmHost = hostSandbox.HaxeonWasmHost;

const enc = new TextEncoder();
const dec = new TextDecoder();

function makeAllocator(getGuest) {
  const PAGE = 65536;
  const free = [];
  const sizes = new Map();
  return {
    allocate(size) {
      const guest = getGuest();
      if (!guest || !guest.memory || size <= 0) return 0;
      size = Math.ceil(size / 8) * 8;
      let index = free.findIndex((b) => b.size >= size);
      if (index < 0) {
        const pages = Math.ceil(size / PAGE);
        const base = guest.memory.grow(pages) * PAGE;
        index = free.push({ address: base, size: pages * PAGE }) - 1;
      }
      const block = free[index];
      const address = block.address;
      if (block.size > size) {
        block.address += size;
        block.size -= size;
      } else {
        free.splice(index, 1);
      }
      sizes.set(address, size);
      return address;
    },
    release(address) {
      const size = sizes.get(address);
      if (size === undefined) return;
      sizes.delete(address);
      free.push({ address, size });
      free.sort((a, b) => a.address - b.address);
      for (let i = free.length - 1; i > 0; i--) {
        if (free[i - 1].address + free[i - 1].size === free[i].address) {
          free[i - 1].size += free[i].size;
          free.splice(i, 1);
        }
      }
    },
  };
}

let lspGuest = null;
const wasmModule = await WebAssembly.compile(fs.readFileSync(wasmPath));
const host = await HaxeonWasmHost.instantiate(wasmModule, {
  print: () => {},
  printError: () => {},
  ...makeAllocator(() => lspGuest),
});
lspGuest = host.exports;
lspGuest.main();

const exp = {};
for (const [k, v] of Object.entries(lspGuest)) {
  if (typeof v === "function") exp[k.replace(/^editor\.lsp\.WebLspMain\./, "")] = v;
}

function writeInputBytes(buf) {
  exp.inputBegin(buf.length);
  const view = new DataView(buf.buffer, buf.byteOffset, buf.byteLength);
  let off = 0;
  for (; off + 4 <= buf.length; off += 4) exp.inputWriteInt32(off, view.getInt32(off, true));
  for (; off < buf.length; off++) exp.inputWriteByte(off, buf[off]);
}
function writeInputText(text) {
  writeInputBytes(enc.encode(text));
}
function readOutputText() {
  const len = exp.outputLength();
  const out = new Uint8Array(len);
  const view = new DataView(out.buffer);
  let off = 0;
  for (; off + 4 <= len; off += 4) view.setInt32(off, exp.outputReadInt32(off), true);
  for (; off < len; off++) out[off] = exp.outputReadByte(off);
  return dec.decode(out);
}
function writeVirtualFile(filePath, content) {
  const pb = enc.encode(filePath);
  const cb = enc.encode(content);
  const buf = new Uint8Array(4 + pb.length + cb.length);
  new DataView(buf.buffer).setInt32(0, pb.length, true);
  buf.set(pb, 4);
  buf.set(cb, 4 + pb.length);
  writeInputBytes(buf);
  const rc = exp.writeFile();
  if (rc !== 0) throw new Error(`writeFile(${filePath}) failed: ${readOutputText()}`);
}

const packBytes = fs.readFileSync(packPath);
writeInputBytes(packBytes);
if (exp.loadArchive() < 0) throw new Error(`loadArchive failed: ${readOutputText()}`);

const INITIAL_MAIN = "function main():Void {}\n";
writeVirtualFile("/workspace/haxeon.toml", 'version = 1\nentry = "Main"\nsourceRoots = ["src"]\ntarget = "wasm32"\nnullSafety = "strict"\n');
writeVirtualFile("/workspace/src/Main.hx", INITIAL_MAIN);
writeInputText("/stdlib");
if (exp.init() < 0) throw new Error(`init failed: ${readOutputText()}`);

let rpcId = 1;
let docVersion = 1;
const MAIN_URI = "file:///workspace/src/Main.hx";

function sendLsp(message) {
  writeInputText(JSON.stringify(message));
  const rc = exp.handleLsp();
  if (rc < 0) throw new Error(`handleLsp failed: ${readOutputText()}`);
  return JSON.parse(readOutputText()).map((s) => JSON.parse(s));
}

sendLsp({ jsonrpc: "2.0", id: rpcId++, method: "initialize", params: { rootUri: "file:///workspace", capabilities: {} } });
sendLsp({ jsonrpc: "2.0", method: "initialized", params: {} });
sendLsp({ jsonrpc: "2.0", method: "textDocument/didOpen", params: { textDocument: { uri: MAIN_URI, languageId: "haxeon", version: docVersion, text: INITIAL_MAIN } } });

function setMain(text) {
  docVersion++;
  writeVirtualFile("/workspace/src/Main.hx", text);
  const replies = sendLsp({
    jsonrpc: "2.0",
    method: "textDocument/didChange",
    params: { textDocument: { uri: MAIN_URI, version: docVersion }, contentChanges: [{ text }] },
  });
  let diags = [];
  for (const r of replies) {
    if (r.method === "textDocument/publishDiagnostics" && r.params?.uri === MAIN_URI) {
      diags = r.params.diagnostics || [];
    }
  }
  return diags;
}

function completeAt(line, character) {
  const id = rpcId++;
  const replies = sendLsp({
    jsonrpc: "2.0",
    id,
    method: "textDocument/completion",
    params: { textDocument: { uri: MAIN_URI }, position: { line, character } },
  });
  for (const r of replies) {
    if (r.id === id) {
      const res = r.result;
      if (Array.isArray(res)) return res;
      if (res && Array.isArray(res.items)) return res.items;
    }
  }
  return [];
}

// Base real programs mirroring the playground samples.
const PROGRAMS = {
  structs: [
    "struct Cell implements Hashable {",
    "\tpublic final row:Int;",
    "\tpublic final col:Int = 0;",
    "}",
    "",
    "function main():Void {",
    "\tfinal start = Cell(3, col: 1);",
    "\tfinal moved = start.with(col: 2);",
    "\tfinal labels:Map<Cell, String> = [",
    "\t\tstart => \"origin\",",
    "\t\tCell(3, col: 2) => \"target\"",
    "\t];",
    "\tfinal found = labels.get(moved)?.trim() ?? \"missing\";",
    "\tprintln('start == moved: ${start == moved}');",
    "\tprintln('lookup(3, 2): $found');",
    "}",
  ],
  enums: [
    "enum Shape {",
    "\tCircle(radius:Float);",
    "\tRect(w:Float, h:Float);",
    "}",
    "",
    "function area(shape:Shape):Float {",
    "\treturn switch shape {",
    "\t\tcase Circle(r): Math.PI * r * r;",
    "\t\tcase Rect(w, h): w * h;",
    "\t};",
    "}",
    "",
    "function main():Void {",
    "\tfinal shapes:Array<Shape> = [Circle(2.0), Rect(3.0, 4.0)];",
    "\tfor (s in shapes) {",
    "\t\tfinal a = area(s);",
    "\t\tprintln('area = $a');",
    "\t}",
    "}",
  ],
  result: [
    "import std.text.ParseError;",
    "",
    "function parsePort(text:String):Result<Int, ParseError> {",
    "\tfinal value = try Int.parse(text);",
    "\treturn Ok(value);",
    "}",
    "",
    "function main():Void {",
    "\tfinal raw = \"8080\";",
    "\tfinal parsed = parsePort(raw);",
    "\tswitch parsed {",
    "\t\tcase Ok(port): println('port = $port');",
    "\t\tcase Err(err): println('error = $err');",
    "\t}",
    "}",
  ],
};

// Verify every base program starts with 0 diagnostics.
for (const [name, lines] of Object.entries(PROGRAMS)) {
  const baseDiags = setMain(lines.join("\n") + "\n");
  if (baseDiags.length !== 0) {
    console.error(`Base program "${name}" had ${baseDiags.length} diagnostics:`, baseDiags);
    process.exit(1);
  }
}

const RAW_TOKEN_RE = /\b(Expected|got)\s+(Final|Var|Return|Defer|Throw|Try|Catch|If|Else|While|Do|For|In|Break|Continue|Switch|Case|Default|Function|Class|Struct|Interface|Enum|Typedef|Public|Private|Static|Inline|Import|Package|Semicolon|Comma|Colon|Dot|QuestionDot|LeftParen|RightParen|LeftBrace|RightBrace|LeftBracket|RightBracket|Assign|Arrow|Identifier|Integer|StringLiteral|Eof)\b/;
const CASCADE_RE = /\b(Unknown variable|Unknown type|Unknown identifier|Unknown field)\b/;

function insertLine(lines, atLine, inserted) {
  const copy = lines.slice();
  copy.splice(atLine, 0, inserted);
  return copy.join("\n") + "\n";
}

function replaceLine(lines, atLine, replacement) {
  const copy = lines.slice();
  copy[atLine] = replacement;
  return copy.join("\n") + "\n";
}

const CASES = [
  // Dot completion before statement keywords & expressions
  { name: "structs/dot-before-final", base: "structs", editLine: 12, text: insertLine(PROGRAMS.structs, 12, "\tlabels."), cursor: [12, 8], expectDotCompletion: true },
  { name: "structs/dot-before-println", base: "structs", editLine: 13, text: insertLine(PROGRAMS.structs, 13, "\tstart."), cursor: [13, 7], expectDotCompletion: true },
  { name: "structs/dot-before-close-brace", base: "structs", editLine: 15, text: insertLine(PROGRAMS.structs, 15, "\tstart."), cursor: [15, 7], expectDotCompletion: true },
  { name: "structs/qdot-before-final", base: "structs", editLine: 12, text: insertLine(PROGRAMS.structs, 12, "\tlabels.get(moved)?."), cursor: [12, 20], expectDotCompletion: true },
  { name: "enums/dot-before-for", base: "enums", editLine: 14, text: insertLine(PROGRAMS.enums, 14, "\tshapes."), cursor: [14, 8], expectDotCompletion: true },
  { name: "enums/dot-before-return", base: "enums", editLine: 6, text: insertLine(PROGRAMS.enums, 6, "\tshape."), cursor: [6, 7], expectDotCompletion: true },
  { name: "result/dot-before-switch", base: "result", editLine: 10, text: insertLine(PROGRAMS.result, 10, "\tparsed."), cursor: [10, 8], expectDotCompletion: true },
  { name: "result/dot-before-return", base: "result", editLine: 4, text: insertLine(PROGRAMS.result, 4, "\ttext."), cursor: [4, 6], expectDotCompletion: true },

  // Unclosed delimiters / calls before next statement
  { name: "structs/unclosed-call-before-final", base: "structs", editLine: 12, text: insertLine(PROGRAMS.structs, 12, "\tlabels.get("), cursor: [12, 12], expectDotCompletion: false },
  { name: "structs/unclosed-call-arg-before-final", base: "structs", editLine: 12, text: insertLine(PROGRAMS.structs, 12, "\tlabels.get(moved"), cursor: [12, 17], expectDotCompletion: false },
  { name: "structs/unclosed-bracket-before-final", base: "structs", editLine: 12, text: insertLine(PROGRAMS.structs, 12, "\tlabels["), cursor: [12, 8], expectDotCompletion: false },
  { name: "structs/missing-semicolon-before-final", base: "structs", editLine: 7, text: replaceLine(PROGRAMS.structs, 7, "\tfinal moved = start.with(col: 2)"), cursor: [7, 33], expectDotCompletion: false },
  { name: "structs/missing-semicolon-before-println", base: "structs", editLine: 12, text: replaceLine(PROGRAMS.structs, 12, "\tfinal found = labels.get(moved)?.trim() ?? \"missing\""), cursor: [12, 53], expectDotCompletion: false },

  // Incomplete declarations / control flow
  { name: "structs/incomplete-final-eq", base: "structs", editLine: 12, text: insertLine(PROGRAMS.structs, 12, "\tfinal tmp ="), cursor: [12, 12], expectDotCompletion: false },
  { name: "structs/incomplete-final-colon", base: "structs", editLine: 12, text: insertLine(PROGRAMS.structs, 12, "\tfinal tmp:"), cursor: [12, 11], expectDotCompletion: false },
  { name: "structs/incomplete-var-name-only", base: "structs", editLine: 12, text: insertLine(PROGRAMS.structs, 12, "\tfinal "), cursor: [12, 7], expectDotCompletion: false },
  { name: "structs/incomplete-if-paren", base: "structs", editLine: 12, text: insertLine(PROGRAMS.structs, 12, "\tif ("), cursor: [12, 5], expectDotCompletion: false },
  { name: "structs/incomplete-if-cond", base: "structs", editLine: 12, text: insertLine(PROGRAMS.structs, 12, "\tif (start == moved"), cursor: [12, 19], expectDotCompletion: false },
  { name: "structs/incomplete-interp-dot", base: "structs", editLine: 13, text: replaceLine(PROGRAMS.structs, 13, "\tprintln('row: ${start.}');"), cursor: [13, 23], expectDotCompletion: true },
  { name: "enums/incomplete-for-in", base: "enums", editLine: 14, text: insertLine(PROGRAMS.enums, 14, "\tfor (item in )"), cursor: [14, 14], expectDotCompletion: false },
  { name: "enums/incomplete-switch-case", base: "enums", editLine: 8, text: insertLine(PROGRAMS.enums, 8, "\t\tcase "), cursor: [8, 7], expectDotCompletion: false },
  { name: "result/incomplete-binary-plus", base: "result", editLine: 4, text: insertLine(PROGRAMS.result, 4, "\tfinal n = value +"), cursor: [4, 18], expectDotCompletion: false },
  { name: "structs/incomplete-struct-field", base: "structs", editLine: 2, text: insertLine(PROGRAMS.structs, 2, "\tpublic final "), cursor: [2, 14], expectDotCompletion: false },
  { name: "structs/incomplete-struct-field-colon", base: "structs", editLine: 2, text: insertLine(PROGRAMS.structs, 2, "\tpublic final z:"), cursor: [2, 16], expectDotCompletion: false },
];

const results = [];
for (const c of CASES) {
  const t0 = performance.now();
  let diags = [];
  let completions = [];
  let crash = null;
  try {
    diags = setMain(c.text);
    completions = completeAt(c.cursor[0], c.cursor[1]);
  } catch (err) {
    crash = String(err && err.message || err);
  }
  const elapsedMs = Math.round(performance.now() - t0);

  const flags = [];
  if (crash) flags.push(`CRASH:${crash}`);
  if (elapsedMs > 200) flags.push(`SLOW_EDIT:${elapsedMs}ms`);
  if (diags.length >= 3) flags.push(`DIAGNOSTIC_NOISE:${diags.length}`);
  if (c.expectDotCompletion && completions.length === 0) flags.push("EMPTY_COMPLETIONS_ON_DOT");

  const formattedDiags = diags.map((d) => ({
    line: d.range.start.line + 1,
    col: d.range.start.character + 1,
    code: d.code,
    message: d.message,
  }));

  for (const d of formattedDiags) {
    if (RAW_TOKEN_RE.test(d.message)) flags.push(`RAW_TOKEN_LEAK:${d.message}`);
    if (d.line > c.editLine + 2 && CASCADE_RE.test(d.message)) {
      flags.push(`FALSE_CASCADE:L${d.line}:${d.message}`);
    }
  }
  const syntaxDiags = formattedDiags.filter((d) => d.code === "E0002");
  if (syntaxDiags.length > 0 && syntaxDiags.every((d) => d.line !== c.editLine + 1)) {
    flags.push(`WRONG_LINE_SPAN:edit=L${c.editLine + 1},got=L${syntaxDiags[0].line}`);
  }

  results.push({
    name: c.name,
    editLine: c.editLine + 1,
    elapsedMs,
    completionCount: completions.length,
    sampleCompletions: completions.slice(0, 5).map((x) => x.label),
    diagnostics: formattedDiags,
    flags,
  });
}

if (jsonMode) {
  console.log(JSON.stringify(results, null, 2));
} else {
  const flagged = results.filter((r) => r.flags.length > 0);
  const counts = {};
  for (const r of flagged) {
    for (const f of r.flags) {
      const key = f.split(":")[0];
      counts[key] = (counts[key] || 0) + 1;
    }
  }
  console.log(`Audited ${results.length} mid-edit cases: ${results.length - flagged.length} clean, ${flagged.length} flagged.`);
  console.log("Flag counts:", counts);
  console.log("");
  for (const r of results) {
    const status = r.flags.length === 0 ? "PASS" : "FLAG";
    console.log(`[${status}] ${r.name} (edit L${r.editLine}, ${r.elapsedMs}ms, ${r.completionCount} completions: [${r.sampleCompletions.join(", ")}])`);
    for (const d of r.diagnostics) {
      console.log(`   ${d.code} L${d.line}:${d.col} ${d.message}`);
    }
    if (r.flags.length > 0) {
      console.log(`   FLAGS: ${r.flags.join(" | ")}`);
    }
  }
}
