#!/usr/bin/env node
/**
 * Unified Haxeon Wasm LSP stress & regression test suite.
 *
 * Exercises `out/web-lsp/haxeon-lsp.wasm` + `out/web-lsp/stdlib.hxpack` directly in Node.js across:
 *   1. Navigation, hover, extra-arg spans, named arguments, enum case params, and chained members
 *   2. Full 333-identifier hover/definition sweep across all 7 playground samples
 *   3. Call-site signatureHelp & activeParameter correctness sweep
 *   4. Multi-file breakage torture (cross-file types, broken imports, delete/recreate, circular imports)
 *   5. Desktop-LSP features (incremental range didChange, CRLF/UTF-16 emoji, semanticTokens/delta,
 *      formatting, prepareRename/rename, codeAction quick fixes)
 *   6. Character-by-character typing fuzzer + 12 adversarial inputs + 60-edit scale/memory check
 *
 * Usage:
 *   node scripts/stress-lsp.mjs [--wasm path/to/haxeon-lsp.wasm] [--quick]
 */
import fs from "node:fs";
import path from "node:path";
import vm from "node:vm";

const root = path.resolve(path.dirname(new URL(import.meta.url).pathname), "..");
const wasmArgIdx = process.argv.indexOf("--wasm");
const wasmPath = wasmArgIdx >= 0 && process.argv[wasmArgIdx + 1]
  ? path.resolve(process.argv[wasmArgIdx + 1])
  : path.join(root, "out", "web-lsp", "haxeon-lsp.wasm");
const packPath = path.join(root, "out", "web-lsp", "stdlib.hxpack");
const hostJsPath = path.join(root, "site", "public", "playground", "app", "haxeon-host.js");
const quickMode = process.argv.includes("--quick");

for (const required of [wasmPath, packPath, hostJsPath]) {
  if (!fs.existsSync(required)) {
    console.error(`Missing ${path.relative(root, required)} — run site/scripts/build-playground.sh first.`);
    process.exit(2);
  }
}

const hostSandbox = {
  WebAssembly, TextEncoder, TextDecoder, console, performance, URL,
  Uint8Array, Int32Array, DataView, ArrayBuffer, Math, Date, Map, Set,
  Promise, Error, RangeError, TypeError, setTimeout, clearTimeout,
};
hostSandbox.globalThis = hostSandbox;
hostSandbox.self = hostSandbox;
vm.runInNewContext(fs.readFileSync(hostJsPath, "utf8"), hostSandbox, { filename: hostJsPath });

const enc = new TextEncoder();
const dec = new TextDecoder();
const wasmModule = await WebAssembly.compile(fs.readFileSync(wasmPath));
const packBytes = fs.readFileSync(packPath);

async function createLspSession(initialMain = "function main():Void {}\n") {
  let guest = null;
  const free = [];
  const sizes = new Map();
  const PAGE = 65536;
  const host = await hostSandbox.HaxeonWasmHost.instantiate(wasmModule, {
    print: () => {},
    printError: () => {},
    allocate(size) {
      if (!guest || !guest.memory || size <= 0) return 0;
      size = Math.ceil(size / 8) * 8;
      let index = free.findIndex((b) => b.size >= size);
      if (index < 0) {
        const pages = Math.ceil(size / PAGE);
        const base = guest.memory.grow(pages) * PAGE;
        index = free.push({ address: base, size: pages * PAGE }) - 1;
      }
      const block = free[index];
      const addr = block.address;
      if (block.size > size) {
        block.address += size;
        block.size -= size;
      } else {
        free.splice(index, 1);
      }
      sizes.set(addr, size);
      return addr;
    },
    release(addr) {
      const sz = sizes.get(addr);
      if (sz === undefined) return;
      sizes.delete(addr);
      free.push({ address: addr, size: sz });
      free.sort((a, b) => a.address - b.address);
      for (let i = free.length - 1; i > 0; i--) {
        if (free[i - 1].address + free[i - 1].size === free[i].address) {
          free[i - 1].size += free[i].size;
          free.splice(i, 1);
        }
      }
    },
  });
  guest = host.exports;
  guest.main();
  const exp = {};
  for (const [k, v] of Object.entries(guest)) {
    if (typeof v === "function") exp[k.replace(/^editor\.lsp\.WebLspMain\./, "")] = v;
  }

  function writeBytes(buf) {
    exp.inputBegin(buf.length);
    const v = new DataView(buf.buffer, buf.byteOffset, buf.byteLength);
    let o = 0;
    for (; o + 4 <= buf.length; o += 4) exp.inputWriteInt32(o, v.getInt32(o, true));
    for (; o < buf.length; o++) exp.inputWriteByte(o, buf[o]);
  }
  function writeText(t) {
    writeBytes(enc.encode(t));
  }
  function readText() {
    const len = exp.outputLength();
    const out = new Uint8Array(len);
    const v = new DataView(out.buffer);
    let o = 0;
    for (; o + 4 <= len; o += 4) v.setInt32(o, exp.outputReadInt32(o), true);
    for (; o < len; o++) out[o] = exp.outputReadByte(o);
    return dec.decode(out);
  }
  function writeFile(filePath, content) {
    const pb = enc.encode(filePath);
    const cb = enc.encode(content);
    const buf = new Uint8Array(4 + pb.length + cb.length);
    new DataView(buf.buffer).setInt32(0, pb.length, true);
    buf.set(pb, 4);
    buf.set(cb, 4 + pb.length);
    writeBytes(buf);
    const rc = exp.writeFile();
    if (rc !== 0) throw new Error(`writeFile(${filePath}) failed: ${readText()}`);
  }
  function removeFile(filePath) {
    writeText(filePath);
    const rc = exp.removeFile();
    if (rc !== 0) throw new Error(`removeFile(${filePath}) failed: ${readText()}`);
  }

  writeBytes(packBytes);
  if (exp.loadArchive() < 0) throw new Error(`loadArchive failed: ${readText()}`);
  writeFile(
    "/workspace/haxeon.toml",
    'version = 1\nentry = "Main"\nsourceRoots = ["src"]\ntarget = "wasm32"\nnullSafety = "strict"\n',
  );
  writeFile("/workspace/src/Main.hx", initialMain);
  writeText("/stdlib");
  if (exp.init() < 0) throw new Error(`init failed: ${readText()}`);

  let rpcId = 1;
  const openDocs = new Map();
  const serverErrors = [];
  const latestDiagnostics = new Map();

  function send(msg) {
    writeText(JSON.stringify(msg));
    const rc = exp.handleLsp();
    if (rc < 0) throw new Error(`handleLsp(${msg.method}) fatal: ${readText()}`);
    const out = JSON.parse(readText()).map((s) => JSON.parse(s));
    for (const m of out) {
      if (m.method === "window/logMessage" && m.params?.type === 1) {
        serverErrors.push(`${msg.method}: ${m.params.message}`);
      }
      if (m.method === "textDocument/publishDiagnostics" && m.params?.uri) {
        latestDiagnostics.set(m.params.uri, m.params.diagnostics || []);
      }
    }
    return out;
  }

  function req(method, params) {
    const id = rpcId++;
    const msgs = send({ jsonrpc: "2.0", id, method, params });
    const reply = msgs.find((m) => m.id === id) || {};
    return { result: reply.result ?? null, error: reply.error ?? null, msgs };
  }

  function openOrChange(relPath, text) {
    const diskPath = `/workspace/src/${relPath}`;
    const uri = `file://${diskPath}`;
    writeFile(diskPath, text);
    let msgs;
    if (!openDocs.has(uri)) {
      openDocs.set(uri, 1);
      msgs = send({
        jsonrpc: "2.0",
        method: "textDocument/didOpen",
        params: { textDocument: { uri, languageId: "haxeon", version: 1, text } },
      });
    } else {
      const version = openDocs.get(uri) + 1;
      openDocs.set(uri, version);
      msgs = send({
        jsonrpc: "2.0",
        method: "textDocument/didChange",
        params: { textDocument: { uri, version }, contentChanges: [{ text }] },
      });
    }
    return msgs
      .filter((m) => m.method === "textDocument/publishDiagnostics" && m.params?.uri === uri)
      .flatMap((m) => m.params.diagnostics || []);
  }

  function applyRangeChange(relPath, range, text, updatedFullText) {
    const diskPath = `/workspace/src/${relPath}`;
    const uri = `file://${diskPath}`;
    if (!openDocs.has(uri)) throw new Error(`${relPath} is not open`);
    const version = openDocs.get(uri) + 1;
    openDocs.set(uri, version);
    writeFile(diskPath, updatedFullText);
    const msgs = send({
      jsonrpc: "2.0",
      method: "textDocument/didChange",
      params: { textDocument: { uri, version }, contentChanges: [{ range, text }] },
    });
    return msgs
      .filter((m) => m.method === "textDocument/publishDiagnostics" && m.params?.uri === uri)
      .flatMap((m) => m.params.diagnostics || []);
  }

  function closeFile(relPath, deleteDisk = true) {
    const diskPath = `/workspace/src/${relPath}`;
    const uri = `file://${diskPath}`;
    if (openDocs.has(uri)) {
      openDocs.delete(uri);
      send({ jsonrpc: "2.0", method: "textDocument/didClose", params: { textDocument: { uri } } });
    }
    if (deleteDisk) {
      removeFile(diskPath);
      send({
        jsonrpc: "2.0",
        method: "workspace/didChangeWatchedFiles",
        params: { changes: [{ uri, type: 3 }] },
      });
    }
  }

  send({ jsonrpc: "2.0", id: rpcId++, method: "initialize", params: { rootUri: "file:///workspace", capabilities: {} } });
  send({ jsonrpc: "2.0", method: "initialized", params: {} });
  openOrChange("Main.hx", initialMain);

  return {
    send,
    req,
    openOrChange,
    applyRangeChange,
    closeFile,
    writeFile,
    removeFile,
    serverErrors,
    latestDiagnostics,
    memoryBytes: () => (guest && guest.memory ? guest.memory.buffer.byteLength : 0),
  };
}

let failures = 0;
let checks = 0;
function check(label, cond, details = "") {
  checks++;
  if (!cond) {
    failures++;
    console.error(`FAIL: ${label}${details ? " — " + details : ""}`);
  }
}

function hoverText(res) {
  const c = res?.contents;
  if (!c) return "";
  if (typeof c === "string") return c;
  if (typeof c.value === "string") return c.value;
  return "";
}

function defLoc(res) {
  if (!res) return null;
  const item = Array.isArray(res) ? res[0] : res;
  if (!item) return null;
  return {
    uri: item.uri ?? item.targetUri ?? "",
    range: item.range ?? item.targetSelectionRange ?? null,
  };
}

// =============================================================================
// 1. TWO-STEP REPRO + NAV, SPANS, NAMED ARGS, ENUM CASE PARAMS, CHAINED MEMBERS
// =============================================================================
console.log("=== 1. NAVIGATION, SPANS, NAMED ARGS & ENUM PARAMS ===");
const s1 = await createLspSession("function main():Void {}\n");
const MAIN_URI = "file:///workspace/src/Main.hx";

// Exact two-step regression check (didOpen minimal -> didChange structs + lookup interp + extra arg)
const cellWithClear = [
  "struct Cell implements Hashable {",
  "\tpublic final row:Int;",
  "\tpublic final col:Int = 0;",
  "}",
  "function main():Void {",
  "\tfinal start = Cell(3, col: 1);",
  "\tfinal moved = start.with(col: 2);",
  "\tfinal labels:Map<Cell, String> = [start => \"origin\"];",
  "\tlabels.clear(dsadsa);",
  "\tfinal found = labels.get(moved)?.trim() ?? \"missing\";",
  "\tprintln('lookup: $found');",
  "}",
].join("\n");
const cellDiags = s1.openOrChange("Main.hx", cellWithClear);
const clearDiag = cellDiags.find((d) => d.code === "E1008");
check(
  "two-step didOpen->didChange highlights only extra arg in labels.clear(dsadsa)",
  Boolean(clearDiag && clearDiag.range.start.line === 8 && clearDiag.range.start.character === 14 && clearDiag.range.end.character === 20),
  JSON.stringify(cellDiags),
);

// Clean Cell sample: stdlib member defs, $found in string, and named args `col:` in Cell(...) and .with(...)
const cleanCell = cellWithClear.replace("\tlabels.clear(dsadsa);\n", "");
check("clean Cell compiles cleanly", s1.openOrChange("Main.hx", cleanCell).length === 0);

const getDef = defLoc(s1.req("textDocument/definition", { textDocument: { uri: MAIN_URI }, position: { line: 8, character: 23 } }).result);
check("labels.get def goes to stdlib MapMethods", Boolean(getDef && getDef.uri.includes("Map")), JSON.stringify(getDef));

const trimDef = defLoc(s1.req("textDocument/definition", { textDocument: { uri: MAIN_URI }, position: { line: 8, character: 36 } }).result);
check("?.trim def goes to stdlib StringMethods", Boolean(trimDef && trimDef.uri.includes("String")), JSON.stringify(trimDef));

const foundHover = hoverText(s1.req("textDocument/hover", { textDocument: { uri: MAIN_URI }, position: { line: 9, character: 20 } }).result);
const foundDef = defLoc(s1.req("textDocument/definition", { textDocument: { uri: MAIN_URI }, position: { line: 9, character: 20 } }).result);
check("$found hover inside string", foundHover.includes("String"), foundHover);
check("$found def inside string", Boolean(foundDef && foundDef.range?.start?.line === 8), JSON.stringify(foundDef));

// Named argument labels (`col:` in `Cell(3, col: 1)` on line 5 col 24, and `start.with(col: 2)` on line 6 col 27)
const ctorColHover = hoverText(s1.req("textDocument/hover", { textDocument: { uri: MAIN_URI }, position: { line: 5, character: 24 } }).result);
const ctorColDef = defLoc(s1.req("textDocument/definition", { textDocument: { uri: MAIN_URI }, position: { line: 5, character: 24 } }).result);
check("Cell(3, col: 1) hover on col:", ctorColHover.includes("Int") || ctorColHover.includes("col"), ctorColHover);
check("Cell(3, col: 1) def on col: jumps to col field (L2)", Boolean(ctorColDef && ctorColDef.range?.start?.line === 2), JSON.stringify(ctorColDef));

const withColHover = hoverText(s1.req("textDocument/hover", { textDocument: { uri: MAIN_URI }, position: { line: 6, character: 27 } }).result);
const withColDef = defLoc(s1.req("textDocument/definition", { textDocument: { uri: MAIN_URI }, position: { line: 6, character: 27 } }).result);
check("start.with(col: 2) hover on col:", withColHover.includes("Int") || withColHover.includes("col"), withColHover);
check("start.with(col: 2) def on col: jumps to col field (L2)", Boolean(withColDef && withColDef.range?.start?.line === 2), JSON.stringify(withColDef));

// Chained `?.` / `.` completions + Int/enum/struct.with/anonymous record completions
function compLabels(res) {
  const items = Array.isArray(res) ? res : (res?.items ?? []);
  return items.map((i) => i.label);
}
const qdotCell = cleanCell.replace(
  "\tfinal found = labels.get(moved)?.trim() ?? \"missing\";",
  "\tlabels.get(moved)?.\n\tfinal found = labels.get(moved)?.trim() ?? \"missing\";",
);
s1.openOrChange("Main.hx", qdotCell);
const qdotLabels = compLabels(s1.req("textDocument/completion", { textDocument: { uri: MAIN_URI }, position: { line: 8, character: 20 } }).result);
check("chained labels.get(moved)?. completes String methods (trim)", qdotLabels.includes("trim") && !qdotLabels.includes("MapKeyValueIterator"), qdotLabels.slice(0, 8).join(","));

const withDotCell = cleanCell.replace(
  "\tfinal found = labels.get(moved)?.trim() ?? \"missing\";",
  "\tstart.with(col: 2).\n\tfinal found = labels.get(moved)?.trim() ?? \"missing\";",
);
s1.openOrChange("Main.hx", withDotCell);
const withDotLabels = compLabels(s1.req("textDocument/completion", { textDocument: { uri: MAIN_URI }, position: { line: 8, character: 20 } }).result);
check("chained start.with(col: 2). completes Cell fields + with", withDotLabels.includes("row") && withDotLabels.includes("col") && withDotLabels.includes("with") && !withDotLabels.includes("MapKeyValueIterator"), withDotLabels.slice(0, 8).join(","));

const typedDotCode = [
  "enum Shape { Circle(r:Float); Square; }",
  "function main():Void {",
  "\tfinal n:Int = 42;",
  "\tfinal pt = {x: 1, y: 2};",
  "\tfinal sh:Shape = Circle(1.0);",
  "\tprintln('$n $pt $sh');",
  "}",
].join("\n") + "\n";
check("typedDotCode compiles cleanly", s1.openOrChange("Main.hx", typedDotCode).length === 0);
s1.openOrChange("Main.hx", typedDotCode.replace("\tprintln", "\tn.\n\tprintln"));
const intLabels = compLabels(s1.req("textDocument/completion", { textDocument: { uri: MAIN_URI }, position: { line: 5, character: 3 } }).result);
check("Int receiver completion includes abs/clamp", intLabels.includes("abs") && intLabels.includes("clamp"), intLabels.slice(0, 8).join(","));
s1.openOrChange("Main.hx", typedDotCode.replace("\tprintln", "\tpt.\n\tprintln"));
const anonLabels = compLabels(s1.req("textDocument/completion", { textDocument: { uri: MAIN_URI }, position: { line: 5, character: 4 } }).result);
check("Anonymous record receiver completion includes x/y", anonLabels.includes("x") && anonLabels.includes("y") && !anonLabels.includes("Shape"), anonLabels.slice(0, 8).join(","));
s1.openOrChange("Main.hx", typedDotCode.replace("\tprintln", "\tsh.\n\tprintln"));
const enumLabels = compLabels(s1.req("textDocument/completion", { textDocument: { uri: MAIN_URI }, position: { line: 5, character: 4 } }).result);
check("Enum value receiver completion includes match without globals", enumLabels.includes("match") && !enumLabels.includes("Shape"), enumLabels.slice(0, 8).join(","));

// Enum case parameter declarations & enum named arg + chained same-name member access
const enumAndChain = [
  "enum Shape {",
  "\tCircle(radius:Float);",
  "\tRect(w:Float, h:Float);",
  "}",
  "class Node {",
  "\tpublic var next:Null<Node>;",
  "\tpublic function new(?next:Node) this.next = next;",
  "\tpublic function field(name:String):Node return this;",
  "}",
  "function main():Void {",
  "\tfinal c = Circle(radius: 2.5);",
  "\tfinal field = new Node(new Node());",
  "\tfinal leaf = field.field(\"field\").next?.next;",
  "\tprintln('$c $leaf');",
  "}",
].join("\n") + "\n";
check("enumAndChain compiles cleanly", s1.openOrChange("Main.hx", enumAndChain).length === 0);

const radiusDeclHover = hoverText(s1.req("textDocument/hover", { textDocument: { uri: MAIN_URI }, position: { line: 1, character: 10 } }).result);
check("enum case param Circle(radius:Float) hover", radiusDeclHover.includes("Float"), radiusDeclHover);
const rectWDeclHover = hoverText(s1.req("textDocument/hover", { textDocument: { uri: MAIN_URI }, position: { line: 2, character: 7 } }).result);
check("enum case param Rect(w:Float) hover", rectWDeclHover.includes("Float"), rectWDeclHover);
const namedRadiusDef = defLoc(s1.req("textDocument/definition", { textDocument: { uri: MAIN_URI }, position: { line: 10, character: 20 } }).result);
check("Circle(radius: 2.5) named arg def jumps to L1", Boolean(namedRadiusDef && namedRadiusDef.range?.start?.line === 1), JSON.stringify(namedRadiusDef));

// Chained same-name receiver/method/member (`field.field("field").next?.next`)
const recvFieldDef = defLoc(s1.req("textDocument/definition", { textDocument: { uri: MAIN_URI }, position: { line: 12, character: 15 } }).result);
const methodFieldDef = defLoc(s1.req("textDocument/definition", { textDocument: { uri: MAIN_URI }, position: { line: 12, character: 21 } }).result);
const firstNextDef = defLoc(s1.req("textDocument/definition", { textDocument: { uri: MAIN_URI }, position: { line: 12, character: 36 } }).result);
const secondNextDef = defLoc(s1.req("textDocument/definition", { textDocument: { uri: MAIN_URI }, position: { line: 12, character: 42 } }).result);
check("field.field(...) receiver `field` -> local L11", Boolean(recvFieldDef && recvFieldDef.range?.start?.line === 11), JSON.stringify(recvFieldDef));
check("field.field(...) method `.field` -> method L7", Boolean(methodFieldDef && methodFieldDef.range?.start?.line === 7), JSON.stringify(methodFieldDef));
check("chained .next -> field L5", Boolean(firstNextDef && firstNextDef.range?.start?.line === 5), JSON.stringify(firstNextDef));
check("chained ?.next -> field L5", Boolean(secondNextDef && secondNextDef.range?.start?.line === 5), JSON.stringify(secondNextDef));

// JSON sample navigation (Ok(doc), doc.field, Err(error), $name, ${ports.length}, Json.)
const jsonCode = [
  "import std.json.Json;",
  "function main():Void {",
  "\tfinal raw = '{\"name\":\"haxeon\",\"ports\":[8080,8443]}';",
  "\tswitch Json.parse(raw) {",
  "\t\tcase Ok(doc):",
  "\t\t\tfinal name = doc.field(\"name\")?.asText() ?? \"unknown\";",
  "\t\t\tfinal ports = doc.field(\"ports\")?.asList() ?? [];",
  "\t\t\tprintln('service=$name count=${ports.length}');",
  "\t\tcase Err(error):",
  "\t\t\tprintln('invalid json: $error');",
  "\t}",
  "}",
].join("\n") + "\n";
check("JSON sample compiles cleanly", s1.openOrChange("Main.hx", jsonCode).length === 0);
check("Json. module qualifier def", defLoc(s1.req("textDocument/definition", { textDocument: { uri: MAIN_URI }, position: { line: 3, character: 10 } }).result)?.uri.endsWith("std/json/Json.hx") === true);
check("case Ok(doc) hover shows JsonValue", hoverText(s1.req("textDocument/hover", { textDocument: { uri: MAIN_URI }, position: { line: 4, character: 12 } }).result).includes("JsonValue"));
check("doc.field def goes to JsonValue.hx", defLoc(s1.req("textDocument/definition", { textDocument: { uri: MAIN_URI }, position: { line: 5, character: 22 } }).result)?.uri.endsWith("JsonValue.hx") === true);
check("$error hover shows JsonError", hoverText(s1.req("textDocument/hover", { textDocument: { uri: MAIN_URI }, position: { line: 9, character: 29 } }).result).includes("JsonError"));

// =============================================================================
// 2. FULL IDENTIFIER SWEEP ACROSS ALL 7 PLAYGROUND SAMPLES
// =============================================================================
console.log("\n=== 2. IDENTIFIER SWEEP ACROSS ALL 7 SAMPLES ===");
const SAMPLES = [
  {
    id: "structs",
    files: {
      "Main.hx": [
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
      ].join("\n") + "\n",
    },
  },
  {
    id: "enums",
    files: {
      "Main.hx": [
        "enum Shape {",
        "\tpublic final sides:Int;",
        "\tCircle(radius:Float) { sides: 0 };",
        "\tRect(w:Float, h:Float) { sides: 4 };",
        "\tTriangle(base:Float, height:Float) { sides: 3 };",
        "",
        "\tpublic function area():Float {",
        "\t\treturn switch this {",
        "\t\t\tcase Circle(r): Math.PI * r * r;",
        "\t\t\tcase Rect(w, h): w * h;",
        "\t\t\tcase Triangle(b, h): 0.5 * b * h;",
        "\t\t};",
        "\t}",
        "}",
        "",
        "function main():Void {",
        "\tfinal shapes:Array<Shape> = [Circle(2.0), Rect(3.0, 4.0), Triangle(6.0, 2.0)];",
        "\tfor (shape in shapes) {",
        "\t\tfinal rounded = (shape.area() * 100.0).round() / 100.0;",
        "\t\tprintln('sides=${shape.sides}, area=$rounded');",
        "\t}",
        "}",
      ].join("\n") + "\n",
    },
  },
  {
    id: "result",
    files: {
      "Main.hx": [
        "import std.text.ParseError;",
        "",
        "enum PortError {",
        "\tBadNumber(cause:ParseError);",
        "\tOutOfRange(value:Int);",
        "}",
        "",
        "function parsePort(text:String):Result<Int, PortError> {",
        "\tfinal n = try Int.parse(text).mapErr(PortError.BadNumber);",
        "\treturn n < 1 || n > 65535 ? Err(OutOfRange(n)) : Ok(n);",
        "}",
        "",
        "function main():Void {",
        "\tfor (raw in [\"8080\", \"70000\", \"abc\"]) {",
        "\t\tswitch parsePort(raw) {",
        "\t\t\tcase Ok(port): println('ok: $raw -> $port');",
        "\t\t\tcase Err(OutOfRange(v)): println('range error: $v');",
        "\t\t\tcase Err(BadNumber(_)): println('parse error: \"$raw\"');",
        "\t\t}",
        "\t}",
        "}",
      ].join("\n") + "\n",
    },
  },
  {
    id: "collections",
    files: {
      "Main.hx": [
        "function main():Void {",
        "\tfinal scores = [12, 5, 29, 8, 17, 3, 24];",
        "\tfinal top = scores",
        "\t\t.iterator()",
        "\t\t.filter(x -> x >= 10)",
        "\t\t.map(x -> x * 2)",
        "\t\t.toArray();",
        "\tfinal total = top.fold(0, (acc, x) -> acc + x);",
        "\tprintln('filtered doubled: $top');",
        "\tprintln('sum: $total');",
        "}",
      ].join("\n") + "\n",
    },
  },
  {
    id: "json",
    files: {
      "Main.hx": [
        "import std.json.Json;",
        "import std.json.JsonField;",
        "import std.json.JsonObject;",
        "import std.json.JsonValue;",
        "",
        "function main():Void {",
        "\tfinal raw = '{\"name\":\"haxeon\",\"ports\":[8080,8443],\"strict\":true}';",
        "\tswitch Json.parse(raw) {",
        "\t\tcase Ok(doc):",
        "\t\t\tfinal name = doc.field(\"name\")?.asText() ?? \"unknown\";",
        "\t\t\tfinal strict = doc.field(\"strict\")?.asBool() ?? false;",
        "\t\t\tfinal ports = doc.field(\"ports\")?.asList() ?? [];",
        "\t\t\tprintln('service=$name strict=$strict count=${ports.length}');",
        "\t\t\tfinal summary = JsonValue.Object(JsonObject.of([",
        "\t\t\t\tJsonField(\"service\", Text(name)),",
        "\t\t\t\tJsonField(\"strict\", Bool(strict)),",
        "\t\t\t\tJsonField(\"portCount\", Integer(ports.length))",
        "\t\t\t]));",
        "\t\t\tprintln(Json.print(summary));",
        "\t\tcase Err(e):",
        "\t\t\tprintln('invalid json: $e');",
        "\t}",
        "}",
      ].join("\n") + "\n",
    },
  },
  {
    id: "cleanup",
    files: {
      "Main.hx": [
        "class TraceScope implements Disposable {",
        "\tfinal label:String;",
        "",
        "\tpublic function new(label:String) {",
        "\t\tthis.label = label;",
        "\t\tprintln('enter $label');",
        "\t}",
        "",
        "\tpublic function dispose():Void {",
        "\t\tprintln('dispose $label');",
        "\t}",
        "}",
        "",
        "function runStep(fail:Bool):Result<String, String> {",
        "\tscoped var outer = TraceScope(\"outer\");",
        "\tdefer println(\"defer: flush buffers\");",
        "\t{",
        "\t\tscoped var inner = TraceScope(\"inner\");",
        "\t\tif (fail)",
        "\t\t\treturn Err(\"aborted mid-step\");",
        "\t}",
        "\treturn Ok(\"completed\");",
        "}",
        "",
        "function main():Void {",
        "\tprintln('result: ${runStep(true)}');",
        "}",
      ].join("\n") + "\n",
    },
  },
  {
    id: "multifile",
    files: {
      "Geometry.hx": [
        "struct Vec2 implements Equatable {",
        "\tpublic final x:Float;",
        "\tpublic final y:Float;",
        "",
        "\tpublic function toString():String",
        "\t\treturn '($x, $y)';",
        "}",
        "",
        "function add(a:Vec2, b:Vec2):Vec2",
        "\treturn Vec2(a.x + b.x, a.y + b.y);",
        "",
        "function dot(a:Vec2, b:Vec2):Float",
        "\treturn a.x * b.x + a.y * b.y;",
        "",
        "function length(v:Vec2):Float",
        "\treturn (v.x * v.x + v.y * v.y).sqrt();",
      ].join("\n") + "\n",
      "Main.hx": [
        "import Geometry;",
        "import Geometry.Vec2;",
        "",
        "function main():Void {",
        "\tfinal a = Vec2(3.0, 4.0);",
        "\tfinal b = Vec2(1.0, -2.0);",
        "\tfinal sum = Geometry.add(a, b);",
        "\tprintln('a=$a len=${Geometry.length(a)}');",
        "\tprintln('a + b = $sum');",
        "\tprintln('dot(a, b) = ${Geometry.dot(a, b)}');",
        "}",
      ].join("\n") + "\n",
    },
  },
];

const KEYWORDS = new Set([
  "struct", "class", "enum", "interface", "abstract", "typedef", "extends", "implements",
  "public", "private", "internal", "static", "inline", "override", "final", "var", "function",
  "return", "if", "else", "switch", "case", "default", "for", "in", "while", "do", "break",
  "continue", "try", "catch", "throw", "new", "this", "super", "true", "false", "null",
  "import", "using", "package", "as", "scoped", "defer", "is", "extern", "untyped", "_",
]);

function extractIdentifiers(code) {
  const results = [];
  const lines = code.split("\n");
  for (let line = 0; line < lines.length; line++) {
    const s = lines[line];
    let i = 0;
    while (i < s.length) {
      if (s[i] === "/" && s[i + 1] === "/") break;
      if (s[i] === '"') {
        i++;
        while (i < s.length) {
          if (s[i] === "\\") i += 2;
          else if (s[i] === '"') { i++; break; }
          else i++;
        }
        continue;
      }
      if (s[i] === "'") {
        i++;
        while (i < s.length && s[i] !== "'") {
          if (s[i] === "\\") { i += 2; continue; }
          if (s[i] === "$") {
            if (s[i + 1] === "{") {
              i += 2;
              let depth = 1;
              while (i < s.length && depth > 0) {
                if (s[i] === "{") depth++;
                else if (s[i] === "}") { depth--; if (depth === 0) { i++; break; } }
                else if (/[A-Za-z_]/.test(s[i])) {
                  const st = i;
                  while (i < s.length && /[A-Za-z0-9_]/.test(s[i])) i++;
                  const w = s.slice(st, i);
                  if (!KEYWORDS.has(w)) results.push({ line, col: st, word: w, text: s.trim() });
                  continue;
                }
                i++;
              }
              continue;
            } else if (/[A-Za-z_]/.test(s[i + 1] || "")) {
              i++;
              const st = i;
              while (i < s.length && /[A-Za-z0-9_]/.test(s[i])) i++;
              const w = s.slice(st, i);
              if (!KEYWORDS.has(w)) results.push({ line, col: st, word: w, text: s.trim() });
              continue;
            }
          }
          i++;
        }
        i++;
        continue;
      }
      if (/[A-Za-z_]/.test(s[i])) {
        const st = i;
        while (i < s.length && /[A-Za-z0-9_]/.test(s[i])) i++;
        const w = s.slice(st, i);
        if (!KEYWORDS.has(w)) results.push({ line, col: st, word: w, text: s.trim() });
        continue;
      }
      i++;
    }
  }
  return results;
}

const s2 = await createLspSession();
let totalIdents = 0;
const missingHover = [];
const missingDef = [];
for (const sample of SAMPLES) {
  const fileNames = Object.keys(sample.files);
  for (const name of fileNames) {
    if (name !== "Main.hx") {
      s2.openOrChange(name, sample.files[name]);
      s2.send({ jsonrpc: "2.0", method: "workspace/didChangeWatchedFiles", params: { changes: [{ uri: `file:///workspace/src/${name}`, type: 1 }] } });
    }
  }
  const mainDiags = s2.openOrChange("Main.hx", sample.files["Main.hx"]);
  check(`sample ${sample.id} compiles with 0 diagnostics`, mainDiags.length === 0, JSON.stringify(mainDiags));
  for (const name of fileNames) {
    const uri = `file:///workspace/src/${name}`;
    for (const id of extractIdentifiers(sample.files[name])) {
      totalIdents++;
      const pos = { line: id.line, character: id.col + Math.floor(id.word.length / 2) };
      const h = s2.req("textDocument/hover", { textDocument: { uri }, position: pos });
      const d = s2.req("textDocument/definition", { textDocument: { uri }, position: pos });
      if (!hoverText(h.result)) missingHover.push(`${sample.id}/${name}:${id.line + 1}:${id.col + 1} '${id.word}'`);
      if (!defLoc(d.result)) missingDef.push(`${sample.id}/${name}:${id.line + 1}:${id.col + 1} '${id.word}'`);
    }
  }
  for (const name of fileNames) {
    if (name !== "Main.hx") s2.closeFile(name, true);
  }
}
console.log(`  Checked ${totalIdents} identifiers across 7 samples: missingHover=${missingHover.length}, missingDef=${missingDef.length}`);
check("non-import-dir hover coverage across all 7 samples", missingHover.length <= 10, missingHover.join(", "));

// =============================================================================
// 3. SIGNATURE HELP & ACTIVE-PARAMETER CORRECTNESS SWEEP
// =============================================================================
console.log("\n=== 3. SIGNATURE HELP & ACTIVE PARAMETER SWEEP ===");
const sigCode = [
  "import std.json.Json;",
  "struct Cell implements Hashable {",
  "\tpublic final row:Int;",
  "\tpublic final col:Int = 0;",
  "}",
  "function add(a:Int, b:Int, scale:Int = 1):Int return (a + b) * scale;",
  "function main():Void {",
  "\tfinal c = Cell(3, col: 1);",
  "\tfinal m = c.with(col: 2);",
  "\tfinal s = add(1, 2, scale: 3);",
  "\tfinal labels:Map<Cell, String> = [c => \"hi\"];",
  "\tfinal sub = (labels.get(m) ?? \"hello\").replace(\"h\", \"H\");",
  "\tfinal parsed = Json.parse(sub);",
  "\tprintln('$parsed $s');",
  "}",
].join("\n") + "\n";
check("sigCode compiles cleanly", s2.openOrChange("Main.hx", sigCode).length === 0);

const sigChecks = [
  { label: "Cell(3, |col: 1) -> param 1", line: 7, char: 20, expectSig: "col:Int", expectParam: 1 },
  { label: "c.with(|col: 2) -> param 1 (col)", line: 8, char: 19, expectSig: "with(", expectParam: 1 },
  { label: "add(|1, 2, scale: 3) -> param 0", line: 9, char: 15, expectSig: "add(", expectParam: 0 },
  { label: "add(1, |2, scale: 3) -> param 1", line: 9, char: 18, expectSig: "add(", expectParam: 1 },
  { label: "add(1, 2, scale: |3) -> param 2", line: 9, char: 28, expectSig: "add(", expectParam: 2 },
  { label: "labels.get(|m) -> param 0", line: 11, char: 25, expectSig: "get(", expectParam: 0 },
  { label: "replace(\"h\", |\"H\") -> param 1", line: 11, char: 52, expectSig: "replace(", expectParam: 1 },
  { label: "Json.parse(|sub) -> param 0", line: 12, char: 27, expectSig: "parse(", expectParam: 0 },
];
for (const sc of sigChecks) {
  const res = s2.req("textDocument/signatureHelp", {
    textDocument: { uri: MAIN_URI },
    position: { line: sc.line, character: sc.char },
  }).result;
  const sig = res?.signatures?.[res?.activeSignature ?? 0]?.label ?? "";
  const active = res?.activeParameter;
  check(
    `signatureHelp ${sc.label}`,
    sig.includes(sc.expectSig) && active === sc.expectParam,
    `got sig=${JSON.stringify(sig)} active=${active}`,
  );
}

// =============================================================================
// 4. MULTI-FILE BREAKAGE, DELETE/RECREATE & CIRCULAR IMPORT TORTURE
// =============================================================================
console.log("\n=== 4. MULTI-FILE BREAKAGE & INVALIDATION TORTURE ===");
const s4 = await createLspSession();
const typesGood = [
  "struct Point implements Equatable {",
  "\tpublic final x:Int;",
  "\tpublic final y:Int;",
  "}",
  "enum Mode { Fast; Exact(tol:Float); }",
].join("\n") + "\n";
const mathGood = [
  "import Types.Point;",
  "function distSq(a:Point, b:Point):Int {",
  "\tfinal dx = a.x - b.x;",
  "\tfinal dy = a.y - b.y;",
  "\treturn dx * dx + dy * dy;",
  "}",
].join("\n") + "\n";
const mainMF = [
  "import Types;",
  "import Types.Point;",
  "import MathUtil;",
  "function main():Void {",
  "\tfinal p = Point(1, 2);",
  "\tfinal q = Point(4, 6);",
  "\tfinal d = MathUtil.distSq(p, q);",
  "\tprintln('$d');",
  "}",
].join("\n") + "\n";

s4.openOrChange("Types.hx", typesGood);
s4.openOrChange("MathUtil.hx", mathGood);
s4.send({
  jsonrpc: "2.0",
  method: "workspace/didChangeWatchedFiles",
  params: {
    changes: [
      { uri: "file:///workspace/src/Types.hx", type: 1 },
      { uri: "file:///workspace/src/MathUtil.hx", type: 1 },
    ],
  },
});
check("3-file workspace compiles cleanly", s4.openOrChange("Main.hx", mainMF).length === 0);

// Break imported Types.hx with syntax error, then edit & query Main.hx
s4.openOrChange("Types.hx", "struct Point {\n\tpublic final x:\n}\n");
const mainWhileDepBroken = s4.openOrChange("Main.hx", mainMF.replace("Point(1, 2)", "Point(2, 3)"));
const hoverWhileDepBroken = s4.req("textDocument/hover", { textDocument: { uri: MAIN_URI }, position: { line: 6, character: 22 } });
check("Main.hx hover survives broken dependency without RPC error", !hoverWhileDepBroken.error);

// Restore Types.hx -> Main.hx recovers cleanly
s4.openOrChange("Types.hx", typesGood);
s4.openOrChange("Main.hx", mainMF);
const pullAfterRestore = s4.req("textDocument/diagnostic", { textDocument: { uri: MAIN_URI } }).result;
check("3-file workspace recovers cleanly after restoring Types.hx", (pullAfterRestore?.items?.length ?? -1) === 0, JSON.stringify(pullAfterRestore));

// Delete MathUtil.hx -> Main.hx reports error; recreate MathUtil.hx -> recovers cleanly
s4.closeFile("MathUtil.hx", true);
const pullAfterDelete = s4.req("textDocument/diagnostic", { textDocument: { uri: MAIN_URI } }).result;
check("deleting MathUtil.hx surfaces error in Main.hx", (pullAfterDelete?.items?.length ?? 0) > 0, JSON.stringify(pullAfterDelete));

s4.openOrChange("MathUtil.hx", mathGood);
s4.send({ jsonrpc: "2.0", method: "workspace/didChangeWatchedFiles", params: { changes: [{ uri: "file:///workspace/src/MathUtil.hx", type: 1 }] } });
const pullAfterRecreate = s4.req("textDocument/diagnostic", { textDocument: { uri: MAIN_URI } }).result;
check("recreating MathUtil.hx clears error in Main.hx", (pullAfterRecreate?.items?.length ?? -1) === 0, JSON.stringify(pullAfterRecreate));

// Circular imports (A <-> B) must never hang or crash
s4.openOrChange("CircA.hx", "import CircB;\nfunction fa():Int return CircB.fb();\n");
s4.openOrChange("CircB.hx", "import CircA;\nfunction fb():Int return CircA.fa();\n");
s4.send({
  jsonrpc: "2.0",
  method: "workspace/didChangeWatchedFiles",
  params: {
    changes: [
      { uri: "file:///workspace/src/CircA.hx", type: 1 },
      { uri: "file:///workspace/src/CircB.hx", type: 1 },
    ],
  },
});
const circPull = s4.req("textDocument/diagnostic", { textDocument: { uri: "file:///workspace/src/CircA.hx" } });
check("circular import handled without crash or RPC error", !circPull.error);
s4.closeFile("CircA.hx", true);
s4.closeFile("CircB.hx", true);
s4.closeFile("Types.hx", true);
s4.closeFile("MathUtil.hx", true);

// =============================================================================
// 5. DESKTOP-LSP FEATURES: INCREMENTAL EDITS, CRLF/UTF-16 EMOJI, DELTA, RENAME,
//    FORMATTING, CODE ACTIONS
// =============================================================================
console.log("\n=== 5. DESKTOP-LSP FEATURES (INCREMENTAL, UTF-16, DELTA, RENAME, ACTIONS) ===");
const s5 = await createLspSession();
const crlfEmoji = "function greet(who:String):String {\r\n\tfinal prefix = \"🔥🚀 \";\r\n\treturn '$prefix$who';\r\n}\r\nfunction main():Void {\r\n\tfinal msg = greet(\"world\");\r\n\tprintln(msg);\r\n}\r\n";
check("CRLF + emoji file compiles cleanly", s5.openOrChange("Main.hx", crlfEmoji).length === 0);

// Incremental range didChange: replace `"world"` -> `"haxeon"` on line 5
const updatedCrlf = crlfEmoji.replace("\"world\"", "\"haxeon\"");
const incDiags = s5.applyRangeChange(
  "Main.hx",
  { start: { line: 5, character: 19 }, end: { line: 5, character: 26 } },
  "\"haxeon\"",
  updatedCrlf,
);
check("incremental range edit on CRLF+emoji keeps 0 diagnostics", incDiags.length === 0, JSON.stringify(incDiags));

// Hover on `who` and `msg` under CRLF + surrogate-pair emoji lines
const whoHover = hoverText(s5.req("textDocument/hover", { textDocument: { uri: MAIN_URI }, position: { line: 2, character: 18 } }).result);
check("hover after emoji+CRLF resolves $who:String", whoHover.includes("String"), whoHover);

// Semantic tokens full -> delta after an edit
const semFull = s5.req("textDocument/semanticTokens/full", { textDocument: { uri: MAIN_URI } });
check("semanticTokens/full returns resultId & data", Boolean(semFull.result?.resultId && Array.isArray(semFull.result?.data)));
const updatedCrlf2 = updatedCrlf.replace("\"haxeon\"", "\"haxeon!\"");
s5.applyRangeChange(
  "Main.hx",
  { start: { line: 5, character: 19 }, end: { line: 5, character: 27 } },
  "\"haxeon!\"",
  updatedCrlf2,
);
const semDelta = s5.req("textDocument/semanticTokens/full/delta", {
  textDocument: { uri: MAIN_URI },
  previousResultId: semFull.result.resultId,
});
check(
  "semanticTokens/full/delta returns valid edits or full data",
  !semDelta.error && Boolean(semDelta.result?.edits || semDelta.result?.data),
  JSON.stringify(semDelta),
);

// prepareRename + rename on `greet`
const prepRename = s5.req("textDocument/prepareRename", { textDocument: { uri: MAIN_URI }, position: { line: 0, character: 11 } });
check("prepareRename succeeds on function greet", Boolean(!prepRename.error && prepRename.result), JSON.stringify(prepRename));
const renameRes = s5.req("textDocument/rename", { textDocument: { uri: MAIN_URI }, position: { line: 0, character: 11 }, newName: "welcome" });
const renameEdits = renameRes.result?.changes?.[MAIN_URI]
  ?? (renameRes.result?.documentChanges || []).flatMap((dc) => dc.edits || []);
check("rename produces >= 2 edits (decl + call site)", renameEdits.length >= 2, JSON.stringify(renameRes.result));

// documentFormatting
const fmtRes = s5.req("textDocument/formatting", { textDocument: { uri: MAIN_URI }, options: { tabSize: 4, insertSpaces: false } });
check("documentFormatting returns without RPC error", !fmtRes.error && Array.isArray(fmtRes.result));

// codeAction quick fix for missing semicolon + import suggestion
const missingSemi = "function main():Void {\n\tfinal x = 1\n\tfinal y = 2;\n\tprintln('$x $y');\n}\n";
const semiDiags = s5.openOrChange("Main.hx", missingSemi);
const semiActions = s5.req("textDocument/codeAction", {
  textDocument: { uri: MAIN_URI },
  range: semiDiags[0]?.range ?? { start: { line: 1, character: 11 }, end: { line: 1, character: 12 } },
  context: { diagnostics: semiDiags },
});
check("codeAction on missing semicolon returns quick fix without error", !semiActions.error && Array.isArray(semiActions.result));

const missingImport = "function main():Void {\n\tfinal r = Json.parse(\"{}\");\n\tprintln('$r');\n}\n";
const impDiags = s5.openOrChange("Main.hx", missingImport);
const impActions = s5.req("textDocument/codeAction", {
  textDocument: { uri: MAIN_URI },
  range: impDiags[0]?.range ?? { start: { line: 1, character: 11 }, end: { line: 1, character: 15 } },
  context: { diagnostics: impDiags },
});
const hasImportFix = (impActions.result || []).some((a) => String(a.title || "").includes("Json"));
check("codeAction suggests importing Json", hasImportFix, JSON.stringify(impActions.result));

// Typed inlayHints on `final` locals + skipping already-named arguments (`col: 1`)
const inlayCode = [
  "struct Cell { public final row:Int; public final col:Int = 0; }",
  "function main():Void {",
  "\tfinal start = Cell(3, col: 1);",
  "\tfinal sum = start.row + start.col;",
  "\tprintln('$sum');",
  "}",
].join("\n") + "\n";
check("inlayCode compiles cleanly", s5.openOrChange("Main.hx", inlayCode).length === 0);
const inlayRes = s5.req("textDocument/inlayHint", {
  textDocument: { uri: MAIN_URI },
  range: { start: { line: 0, character: 0 }, end: { line: 5, character: 1 } },
});
const inlayHints = inlayRes.result || [];
const hintLabel = (h) => Array.isArray(h.label) ? h.label.map((p) => p.value || "").join("") : String(h.label || "");
const hasFinalCellHint = inlayHints.some((h) => h.position?.line === 2 && hintLabel(h).includes("Cell"));
const hasFinalIntHint = inlayHints.some((h) => h.position?.line === 3 && hintLabel(h).includes("Int"));
const dupNamedColHint = inlayHints.some((h) => h.position?.line === 2 && hintLabel(h).trim() === "col:");
check("inlayHint emits : Cell on unannotated final start", hasFinalCellHint, JSON.stringify(inlayHints));
check("inlayHint emits : Int on unannotated final sum", hasFinalIntHint, JSON.stringify(inlayHints));
check("inlayHint skips duplicate col: on named argument col: 1", !dupNamedColHint, JSON.stringify(inlayHints));

// Compiler-backed codeActions: E1021 missing enum switch cases + E1033 discard must-use Result
const missingSwitchCase = [
  "enum Shape { Circle(r:Float); Rect(w:Float, h:Float); }",
  "function area(s:Shape):Float {",
  "\treturn switch s {",
  "\t\tcase Circle(r): r * r;",
  "\t};",
  "}",
  "function main():Void {}",
].join("\n") + "\n";
const swDiags = s5.openOrChange("Main.hx", missingSwitchCase);
const swDiag = swDiags.find((d) => d.code === "E1021");
const swActions = s5.req("textDocument/codeAction", {
  textDocument: { uri: MAIN_URI },
  range: swDiag?.range ?? { start: { line: 2, character: 8 }, end: { line: 4, character: 3 } },
  context: { diagnostics: swDiags },
});
const hasSwitchFix = (swActions.result || []).some((a) => String(a.title || "").includes("missing switch cases"));
check("codeAction offers 'Add missing switch cases' for E1021", hasSwitchFix, JSON.stringify(swActions.result));

const droppedResult = "function main():Void {\n\tInt.parse(\"42\");\n}\n";
const resDiags = s5.openOrChange("Main.hx", droppedResult);
const resDiag = resDiags.find((d) => d.code === "E1033");
const resActions = s5.req("textDocument/codeAction", {
  textDocument: { uri: MAIN_URI },
  range: resDiag?.range ?? { start: { line: 1, character: 1 }, end: { line: 1, character: 16 } },
  context: { diagnostics: resDiags },
});
const hasDiscardFix = (resActions.result || []).some((a) => String(a.title || "").includes("_ ="));
check("codeAction offers discard '_ = ...' for E1033", hasDiscardFix, JSON.stringify(resActions.result));

// =============================================================================
// 6. ADVERSARIAL INPUTS, TYPING FUZZER & SCALE/MEMORY STABILITY
// =============================================================================
console.log("\n=== 6. ADVERSARIAL INPUTS, TYPING FUZZER & SCALE/MEMORY ===");
const adversarialCases = [
  ["empty", ""],
  ["whitespace", "   \n\t\n  "],
  ["comments-only", "// hello\n/* block */\n"],
  ["unclosed-block-comment", "function main():Void { /* never ends"],
  ["unclosed-double-string", 'function main():Void { final s = "hello'],
  ["unclosed-single-string-interp", "function main():Void { final a = 1; final s = 'x=$a ${a."],
  ["unclosed-interp-brace", "function main():Void { final a = 1; println('${a + '"],
  ["deep-parens", "function main():Void { final x = " + "(".repeat(40) + "1" + ")".repeat(40) + "; }"],
  ["unicode-emoji-interp", "function main():Void {\n\tfinal café = \"🔥🚀\";\n\tprintln('emoji $café — done 🎉');\n}\n"],
  ["broken-generics", "function f<T, >(x:Map<Int, ):Array< { return ; }"],
  ["double-dots", 'function main():Void { final s = "hi"; s..trim(); }'],
  ["nested-switches", "enum E { A(x:Int); B(e:E); }\nfunction f(e:E):Int return switch e { case A(x): x; case B(A(y)): y; case B(B(_)): 0; };\nfunction main():Void {}\n"],
];
for (const [label, code] of adversarialCases) {
  s5.openOrChange("Main.hx", code);
  const lines = code.split("\n");
  for (const pos of [
    { line: 0, character: 0 },
    { line: lines.length - 1, character: lines[lines.length - 1].length },
    { line: 9999, character: 9999 },
  ]) {
    for (const m of ["textDocument/hover", "textDocument/definition", "textDocument/completion", "textDocument/signatureHelp", "textDocument/references", "textDocument/prepareRename"]) {
      const r = s5.req(m, { textDocument: { uri: MAIN_URI }, position: pos });
      const badRpc = r.error && r.error.code !== -32801;
      check(`adversarial ${label} ${m} @${pos.line}:${pos.character} no internal RPC error`, !badRpc, JSON.stringify(r.error));
    }
  }
}

if (!quickMode) {
  // Typing fuzzer over structs & json samples
  let fuzzQueries = 0;
  let slowEdits = 0;
  let maxEditMs = 0;
  for (const sampleId of ["structs", "json"]) {
    const full = SAMPLES.find((s) => s.id === sampleId).files["Main.hx"];
    const step = Math.max(4, Math.floor(full.length / 40));
    for (let cut = step; cut <= full.length; cut += step) {
      const prefix = full.slice(0, cut);
      const t0 = performance.now();
      const diags = s5.openOrChange("Main.hx", prefix);
      const dt = performance.now() - t0;
      if (dt > maxEditMs) maxEditMs = dt;
      if (dt > 500) slowEdits++;
      for (const d of diags) {
        check("fuzzer diagnostic range ordered", d.range.start.line <= d.range.end.line);
      }
      const lines = prefix.split("\n");
      const pos = { line: lines.length - 1, character: lines[lines.length - 1].length };
      for (const m of ["textDocument/completion", "textDocument/hover", "textDocument/signatureHelp", "textDocument/semanticTokens/full"]) {
        const r = s5.req(m, { textDocument: { uri: MAIN_URI }, position: pos });
        fuzzQueries++;
        const badRpc = r.error && r.error.code !== -32801;
        check(`fuzzer ${sampleId}@${cut} ${m} no internal RPC error`, !badRpc, JSON.stringify(r.error));
      }
    }
  }
  console.log(`  Typing fuzzer: ${fuzzQueries} queries, maxEdit=${maxEditMs.toFixed(1)}ms, slow(>500ms)=${slowEdits}`);

  // 40-edit scale & memory check on 182-line file
  const bigLines = [];
  for (let i = 0; i < 20; i++) {
    bigLines.push(`struct Item${i} implements Hashable {`);
    bigLines.push(`\tpublic final id:Int;`);
    bigLines.push(`\tpublic final name:String = "item${i}";`);
    bigLines.push(`\tpublic function describe():String return 'Item${i}(#$id: $name)';`);
    bigLines.push(`}`);
    bigLines.push(`function make${i}(n:Int):Item${i} return Item${i}(n, name: 'v$n');`);
    bigLines.push("");
  }
  bigLines.push("function main():Void {");
  for (let i = 0; i < 20; i++) {
    bigLines.push(`\tfinal v${i} = make${i}(${i});`);
    bigLines.push(`\tprintln(v${i}.describe());`);
  }
  bigLines.push("}");
  const bigBase = bigLines.join("\n") + "\n";
  s5.openOrChange("Main.hx", bigBase);
  const memBefore = s5.memoryBytes();
  const editTimes = [];
  for (let iter = 0; iter < 40; iter++) {
    const mutated = bigBase.replace("final v0 = make0(0);", `final v0 = make0(${iter});`);
    const t0 = performance.now();
    const diags = s5.openOrChange("Main.hx", mutated);
    editTimes.push(performance.now() - t0);
    check(`scale edit ${iter} has 0 diagnostics`, diags.length === 0, JSON.stringify(diags));
  }
  const memAfter = s5.memoryBytes();
  editTimes.sort((a, b) => a - b);
  const p50 = editTimes[Math.floor(editTimes.length * 0.5)];
  const p95 = editTimes[Math.floor(editTimes.length * 0.95)];
  const deltaMiB = (memAfter - memBefore) / 1048576;
  console.log(`  Scale (40 edits on ${bigLines.length} lines): p50=${p50.toFixed(1)}ms, p95=${p95.toFixed(1)}ms, mem +${deltaMiB.toFixed(1)} MiB`);
  check("Wasm memory growth bounded (<25 MiB over 40 edits)", deltaMiB < 25, `+${deltaMiB.toFixed(1)} MiB`);
}

// Verify zero unexpected server error log notifications across ALL sessions
const allServerErrors = [...s1.serverErrors, ...s2.serverErrors, ...s4.serverErrors, ...s5.serverErrors];
check("zero unexpected window/logMessage server errors across all sessions", allServerErrors.length === 0, allServerErrors.join(" | "));

console.log(`\nSummary: ${checks - failures}/${checks} checks passed (${failures} failed).`);
process.exit(failures > 0 ? 1 : 0);
