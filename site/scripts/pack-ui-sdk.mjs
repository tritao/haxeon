#!/usr/bin/env node
/**
 * Packs the UI packages (sources, HXI bindings and the web host's memory contract) into the archive the Playground's
 * worker loads with `WebLspMain.loadArchive()` once a program imports them. Each package's sources are laid out by the
 * compiler path its build gives them, so `/ui-sdk/packages/<pkg>` is a plain source root; `/ui-sdk/config.json` says
 * the rest of what `haxeon build` would read from the manifests.
 */
import fs from "node:fs";
import path from "node:path";

const [repoDir, contractPath, outputPath] = process.argv.slice(2);
if (!repoDir || !contractPath || !outputPath) {
  console.error("Usage: node pack-ui-sdk.mjs <repo-dir> <haxeon_memory_contract.json> <output.hxpack>");
  process.exit(2);
}

// Walk transitive local dependencies of `packages/ui/haxeon.toml` in dependency-first order so new UI deps
// (such as `plugin-core`) are picked up automatically without maintaining a hardcoded package list.
function resolveUiPackages(rootName) {
  const packagesRoot = path.join(repoDir, "packages");
  const visited = new Set();
  const ordered = [];
  function visit(dir) {
    const abs = path.resolve(dir);
    if (visited.has(abs)) return;
    visited.add(abs);
    const manifestPath = path.join(abs, "haxeon.toml");
    if (!fs.existsSync(manifestPath)) return;
    const manifest = fs.readFileSync(manifestPath, "utf8");
    const depsBlock = /\[dependencies\]([\s\S]*?)(?:\n\[|$)/.exec(manifest)?.[1] ?? "";
    for (const match of depsBlock.matchAll(/path\s*=\s*"([^"]+)"/g)) {
      visit(path.resolve(abs, match[1]));
    }
    const rel = path.relative(packagesRoot, abs).split(path.sep).join("/");
    if (fs.existsSync(path.join(abs, "src")) || fs.existsSync(path.join(abs, "bindings"))) {
      ordered.push(rel);
    }
  }
  visit(path.join(packagesRoot, rootName));
  return ordered;
}

const PACKAGES = resolveUiPackages("ui");

const enc = new TextEncoder();
const files = [];
const config = {
  packages: [],
  interfaces: [],
  projections: [],
  memoryContract: "/ui-sdk/memory-contract.json",
};

/**
 * The string items of `key = [...]`, leaving out `{ path, platforms }` items that exclude the web, which go to
 * `excluded`.
 */
function manifestList(manifest, key, excluded = []) {
  const match = new RegExp(`^${key}\\s*=\\s*\\[((?:[^\\[\\]]|\\[[^\\]]*\\])*)\\]`, "m").exec(manifest);
  if (!match) return [];
  const items = [];
  for (const item of match[1].matchAll(/\{([^}]*)\}|"([^"]*)"/g)) {
    if (item[2] !== undefined) {
      items.push(item[2]);
      continue;
    }
    const platforms = /platforms\s*=\s*\[([^\]]*)\]/.exec(item[1]);
    const itemPath = /path\s*=\s*"([^"]*)"/.exec(item[1]);
    if (itemPath) (!platforms || platforms[1].includes('"web"') ? items : excluded).push(itemPath[1]);
  }
  return items;
}

function sourceFiles(dir) {
  return fs.readdirSync(dir, { withFileTypes: true })
    .sort((a, b) => a.name.localeCompare(b.name))
    .flatMap((entry) => {
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) return sourceFiles(full);
      return entry.name.endsWith(".hx") ? [full] : [];
    });
}

/** `SourceManifestLoader.packagePath`: where a file of a scoped source root stands as a module. */
function packagePath(relative, rootPackage, source) {
  const prefix = rootPackage.replaceAll(".", "/") + "/";
  if (relative.startsWith(prefix)) return relative;
  const declared = /^\s*package\s+([\w.]+)\s*;/m.exec(source)?.[1];
  const packaged = declared === rootPackage || declared?.startsWith(rootPackage + ".");
  return packaged ? prefix + relative : relative;
}

function add(virtualPath, data) {
  files.push({ path: virtualPath, data });
}

// The interfaces the web leaves out. A build never compiles a module that imports one, being unreachable there, but the
// language server types every source it holds, and one missing module stops its typing of the rest.
const absent = PACKAGES.flatMap((name) => {
  const packageDir = path.join(repoDir, "packages", name);
  const excluded = [];
  manifestList(fs.readFileSync(path.join(packageDir, "haxeon.toml"), "utf8"), "interfaces", excluded);
  return excluded.map((binding) =>
    /^interface\s+(\w+)/m.exec(fs.readFileSync(path.join(packageDir, binding), "utf8"))[1]);
});

for (const name of PACKAGES) {
  const packageDir = path.join(repoDir, "packages", name);
  const manifest = fs.readFileSync(path.join(packageDir, "haxeon.toml"), "utf8");
  const rootPackage = /^rootPackage\s*=\s*"([^"]+)"/m.exec(manifest)?.[1];
  const packageName = /^\[package\]\s*\nname\s*=\s*"([^"]+)"/m.exec(manifest)?.[1];
  if (!rootPackage || !packageName) throw new Error(`${name}/haxeon.toml: no rootPackage or package name`);
  const virtualRoot = `/ui-sdk/packages/${name}`;
  config.packages.push({ name: packageName, root: virtualRoot, friends: manifestList(manifest, "friends") });
  const sourceRoot = path.join(packageDir, "src");
  for (const file of sourceFiles(sourceRoot)) {
    const data = fs.readFileSync(file);
    if (absent.some((module) => new RegExp(`^import\\s+[\\w.]*\\b${module}\\b`, "m").test(data.toString("utf8"))))
      continue;
    const relative = path.relative(sourceRoot, file).split(path.sep).join("/");
    add(`${virtualRoot}/${packagePath(relative, rootPackage, data.toString("utf8"))}`, data);
  }
  for (const [key, extension] of [["interfaces", ".hxi"], ["projections", ".hxmap"]]) {
    for (const binding of manifestList(manifest, key)) {
      if (!binding.endsWith(extension)) continue;
      // A projection goes with its interface: one the web leaves out names nothing.
      if (key === "projections" && !config.interfaces.includes(`${virtualRoot}/${binding.replace(/\.hxmap$/, ".hxi")}`))
        continue;
      const virtualPath = `${virtualRoot}/${binding}`;
      add(virtualPath, fs.readFileSync(path.join(packageDir, binding)));
      config[key].push(virtualPath);
    }
  }
}

add(config.memoryContract, fs.readFileSync(contractPath));
add("/ui-sdk/config.json", Buffer.from(JSON.stringify(config)));

let totalBytes = 4;
for (const file of files) totalBytes += 4 + enc.encode(file.path).length + 4 + file.data.length;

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
console.log(`Packed ${files.length} UI SDK files -> ${outputPath} (${(out.length / 1024).toFixed(0)} KiB)`);
