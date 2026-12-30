#!/usr/bin/env node
/**
 * Compiles the Playground's built-in UI samples ahead of time, so running one unchanged costs no compile in the browser.
 *
 * The samples are read out of `Samples.hx` itself and compiled by the checked-in compiler against the very UI SDK archive
 * the worker loads, with the flags `WebLspMain.compileWasm` sets for a `"ui": true` program. `samples/manifest.json`
 * records what each module was built from; `compiler-worker.js` serves it only for a run that matches.
 */
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { gzipSync } from "node:zlib";

const [repoDir, sdkPath, appDir] = process.argv.slice(2).map((arg) => path.resolve(arg));
if (!repoDir || !sdkPath || !appDir) {
  console.error("Usage: node build-playground-samples.mjs <repo-dir> <ui-sdk.hxpack> <staged-app-dir>");
  process.exit(2);
}

const UI_IMPORT = /^\s*(?:import|using)\s+haxeon\.(?:ui|canvas|platform)\b/m;
const ENTRY = "Main";
const NULL_SAFETY = "strict";

/** The UI samples of `Samples.hx`: each file there is an array of double-quoted lines joined by newlines. */
function uiSamples() {
  const source = fs.readFileSync(path.join(repoDir, "packages/ui/examples/playground/src/Samples.hx"), "utf8");
  const samples = [];
  for (const block of source.split(/PlaygroundSample\((?=")/).slice(1)) {
    const id = /^"([^"]+)"/.exec(block)[1];
    const files = [];
    for (const match of block.matchAll(/SampleFile\("([^"]+)",\s*\[\n([\s\S]*?)\n\s*\]\.join\("\\n"\) \+ "\\n"\)/g)) {
      const lines = match[2].split("\n").map((line) => JSON.parse(line.trim().replace(/,$/, "")));
      files.push({ path: match[1], text: lines.join("\n") + "\n" });
    }
    if (files.length !== block.split("SampleFile(").length - 1 || files.length === 0)
      throw new Error(`Samples.hx: cannot read the files of sample "${id}"`);
    if (files.some((file) => UI_IMPORT.test(file.text))) samples.push({ id, files });
  }
  if (samples.length === 0) throw new Error("Samples.hx: no UI sample found");
  return samples;
}

/** Writes the archive `pack-ui-sdk.mjs` made back to disk, under `directory`. */
function unpack(archive, directory) {
  const bytes = fs.readFileSync(archive);
  let pos = 4;
  const next = () => {
    const length = bytes.readInt32LE(pos);
    pos += 4 + length;
    return bytes.subarray(pos - length, pos);
  };
  for (let count = bytes.readInt32LE(0); count > 0; count--) {
    const file = path.join(directory, next().toString("utf8"));
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file, next());
  }
}

const work = fs.mkdtempSync(path.join(os.tmpdir(), "playground-samples-"));
try {
  unpack(sdkPath, work);
  const inWork = (virtualPath) => path.join(work, virtualPath);
  const config = JSON.parse(fs.readFileSync(inWork("/ui-sdk/config.json"), "utf8"));
  const sdkArguments = [
    ...config.packages.flatMap((pkg) => [
      `--root=${inWork(pkg.root)}`,
      `--source-package=${pkg.name}=${inWork(pkg.root)}`,
      ...pkg.friends.map((friend) => `--package-friend=${pkg.name}=${friend}`),
    ]),
    ...config.interfaces.map((file) => `--ffi-interface=${inWork(file)}`),
    ...config.projections.map((file) => `--ffi-projection=${inWork(file)}`),
    `--wasm-memory-contract=${inWork(config.memoryContract)}`,
    "--wasm-import-memory",
    ...["tick", "wakeDelay", "frameCount"].map((name) => `--export=haxeon.platform.app.BrowserHost.${name}`),
  ];
  const sdk = path.join(repoDir, "out/sdk");
  const libraryPath = [path.join(sdk, "lib"), path.join(sdk, "bin"), process.env.LD_LIBRARY_PATH].filter(Boolean);

  const output = path.join(appDir, "samples");
  fs.rmSync(output, { recursive: true, force: true });
  fs.mkdirSync(output, { recursive: true });
  const manifest = {};
  for (const { id, files } of uiSamples()) {
    const sourceRoot = path.join(work, id, "src");
    for (const file of files) {
      fs.mkdirSync(path.dirname(path.join(sourceRoot, file.path)), { recursive: true });
      fs.writeFileSync(path.join(sourceRoot, file.path), file.text);
    }
    const wasm = path.join(work, id, `${id}.wasm`);
    execFileSync(path.join(sdk, "bin/hl"), [
      path.join(repoDir, "bootstrap/compiler.hl"),
      "--target=wasm32",
      "--build-mode=release",
      "--no-inline",
      `--null-safety=${NULL_SAFETY}`,
      `--entry=${ENTRY}`,
      `--root=${sourceRoot}`,
      `--escaping-closures=${sourceRoot}`,
      "--stdlib=stdlib",
      ...sdkArguments,
      `--output=${wasm}`,
      path.join(sourceRoot, `${ENTRY}.hx`),
    ], {
      cwd: repoDir,
      stdio: "inherit",
      env: { ...process.env, LD_LIBRARY_PATH: libraryPath.join(path.delimiter) },
    });
    const compressed = gzipSync(fs.readFileSync(wasm), { level: 9 });
    fs.writeFileSync(path.join(output, `${id}.wasm.gz`), compressed);
    // `compiler-worker.js` hashes a run's files the same way.
    const sources = files.map((f) => [f.path, f.text]).sort((a, b) => (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0));
    manifest[id] = {
      sha256: createHash("sha256").update(JSON.stringify(sources), "utf8").digest("hex"),
      entry: ENTRY,
      nullSafety: NULL_SAFETY,
      warningsAsErrors: false,
      file: `samples/${id}.wasm.gz`,
    };
    console.log(`Prebuilt sample ${id}.wasm.gz: ${compressed.length} bytes (${(compressed.length / 1024).toFixed(0)} KiB)`);
  }
  fs.writeFileSync(path.join(output, "manifest.json"), JSON.stringify(manifest) + "\n");
} finally {
  fs.rmSync(work, { recursive: true, force: true });
}
