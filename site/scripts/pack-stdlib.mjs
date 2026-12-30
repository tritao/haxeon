#!/usr/bin/env node
/**
 * Packs Haxeon's `stdlib/` (.hx, runtime/wasm/*.hxi, *.hxmap, linear-runtime.wasm) into a compact
 * binary archive loaded into `MemoryFileSystem` by `WebLspMain.loadArchive()`.
 */
import fs from "node:fs";
import path from "node:path";

const [stdlibDir, outputPath, unitCacheDir] = process.argv.slice(2);
if (!stdlibDir || !outputPath) {
  console.error("Usage: node pack-stdlib.mjs <stdlib-dir> <output.hxpack> [unit-cache-dir]");
  process.exit(2);
}

const enc = new TextEncoder();
const files = [];

function walk(dir, virtPrefix, extraFilter = null) {
  const entries = fs.readdirSync(dir, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name));
  for (const entry of entries) {
    const full = path.join(dir, entry.name);
    const virt = `${virtPrefix}/${entry.name}`;
    if (entry.isDirectory()) {
      walk(full, virt, extraFilter);
    } else if (
      extraFilter
        ? extraFilter(entry.name)
        : (entry.name.endsWith(".hx") ||
          entry.name.endsWith(".hxi") ||
          entry.name.endsWith(".hxmap") ||
          entry.name === "linear-runtime.wasm")
    ) {
      files.push({ path: virt, data: fs.readFileSync(full) });
    }
  }
}

walk(stdlibDir, "/stdlib");
if (unitCacheDir && fs.existsSync(unitCacheDir)) {
  const stdlibUnitDir = path.join(unitCacheDir, "stdlib");
  if (fs.existsSync(stdlibUnitDir)) {
    walk(stdlibUnitDir, "/unit-cache/stdlib", (name) => name.endsWith(".hxcu"));
  }
}

let totalBytes = 4;
for (const file of files) {
  totalBytes += 4 + enc.encode(file.path).length + 4 + file.data.length;
}

const out = new Uint8Array(totalBytes);
const view = new DataView(out.buffer);
let pos = 0;
view.setInt32(pos, files.length, true);
pos += 4;
for (const file of files) {
  const pathBytes = enc.encode(file.path);
  view.setInt32(pos, pathBytes.length, true);
  pos += 4;
  out.set(pathBytes, pos);
  pos += pathBytes.length;
  view.setInt32(pos, file.data.length, true);
  pos += 4;
  out.set(file.data, pos);
  pos += file.data.length;
}

fs.mkdirSync(path.dirname(outputPath), { recursive: true });
fs.writeFileSync(outputPath, out);
console.log(`Packed ${files.length} stdlib files -> ${outputPath} (${(out.length / 1024).toFixed(0)} KiB)`);
