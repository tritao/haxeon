"use strict";

const assert = require("node:assert/strict");
const {spawnSync} = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

function loadCli() {
  try {
    return require(path.join(__dirname, "..", "src", "cli.ts"));
  } catch (tsError) {
    try {
      return require(path.join(__dirname, "..", "dist", "cli.js"));
    } catch {
      throw tsError;
    }
  }
}

const {resolveCli, resolveSymlinkTarget} = loadCli();

function makeExists(files, caseInsensitive = false) {
  const normalized = new Set(files.map(file => (caseInsensitive ? file.toLowerCase() : file)));
  return candidate => normalized.has(caseInsensitive ? candidate.toLowerCase() : candidate);
}

let passed = 0;
function test(name, fn) {
  fn();
  passed += 1;
  console.log(`PASS: ${name}`);
}

test("Windows PATH with .exe (case-insensitive Path key, prefers .exe over .cmd)", () => {
  const env = {
    Path: "\"C:\\Program Files\\Haxeon\\bin\";C:\\Windows\\System32",
    PATHEXT: ".COM;.EXE;.BAT;.CMD"
  };
  const exists = makeExists([
    "C:\\Program Files\\Haxeon\\bin\\haxeon.cmd",
    "C:\\Program Files\\Haxeon\\bin\\haxeon.exe"
  ], true);
  const result = resolveCli("haxeon", [], env, "win32", exists);
  assert.equal(result.found, true);
  assert.equal(result.command, "C:\\Program Files\\Haxeon\\bin\\haxeon.exe");
  assert.equal(result.needsShell, false);
  assert.ok(result.searched.includes("C:\\Program Files\\Haxeon\\bin\\haxeon.exe"));
});

test("Windows PATH with .cmd sets needsShell: true", () => {
  const env = {
    Path: "C:\\tools\\haxeon",
    PATHEXT: ".EXE;.CMD;.BAT"
  };
  const exists = makeExists(["C:\\tools\\haxeon\\haxeon.cmd"], true);
  const result = resolveCli("haxeon", [], env, "win32", exists);
  assert.equal(result.found, true);
  assert.equal(result.command, "C:\\tools\\haxeon\\haxeon.cmd");
  assert.equal(result.needsShell, true);
});

test("Windows %LOCALAPPDATA%\\haxeon\\bin\\haxeon.exe fallback when not on PATH", () => {
  const env = {
    Path: "C:\\Windows\\System32",
    LocalAppData: "C:\\Users\\Alice\\AppData\\Local",
    UserProfile: "C:\\Users\\Alice"
  };
  const expected = "C:\\Users\\Alice\\AppData\\Local\\haxeon\\bin\\haxeon.exe";
  const exists = makeExists([expected], true);
  const result = resolveCli("haxeon", ["C:\\work\\proj"], env, "win32", exists);
  assert.equal(result.found, true);
  assert.equal(result.command, expected);
  assert.equal(result.needsShell, false);
});

test("Windows workspace-local scripts\\haxeon.cmd fallback sets needsShell: true", () => {
  const env = {
    Path: "C:\\Windows\\System32",
    LOCALAPPDATA: "C:\\Users\\Alice\\AppData\\Local",
    USERPROFILE: "C:\\Users\\Alice"
  };
  const expected = "C:\\work\\proj\\scripts\\haxeon.cmd";
  const exists = makeExists([expected], true);
  const result = resolveCli("haxeon", ["C:\\work\\proj"], env, "win32", exists);
  assert.equal(result.found, true);
  assert.equal(result.command, expected);
  assert.equal(result.needsShell, true);
});

test("Windows %USERPROFILE% expansion with and without extension", () => {
  const env = {
    USERPROFILE: "C:\\Users\\Alice"
  };
  const expected = "C:\\Users\\Alice\\.haxeon\\bin\\haxeon.exe";
  const exists = makeExists([expected], true);

  const exact = resolveCli("%USERPROFILE%\\.haxeon\\bin\\haxeon.exe", [], env, "win32", exists);
  assert.equal(exact.found, true);
  assert.equal(exact.command, expected);
  assert.equal(exact.needsShell, false);

  const withoutExt = resolveCli("%USERPROFILE%\\.haxeon\\bin\\haxeon", [], env, "win32", exists);
  assert.equal(withoutExt.found, true);
  assert.equal(withoutExt.command, expected);
  assert.equal(withoutExt.needsShell, false);
});

test("Windows relative configured path resolves against workspace folder", () => {
  const expected = "C:\\work\\repo\\scripts\\haxeon.bat";
  const exists = makeExists([expected], true);
  const result = resolveCli("scripts\\haxeon", ["C:\\work\\repo"], {}, "win32", exists);
  assert.equal(result.found, true);
  assert.equal(result.command, expected);
  assert.equal(result.needsShell, true);
});

test("POSIX PATH lookup", () => {
  const env = {
    PATH: "/usr/bin:/opt/haxeon/bin",
    HOME: "/home/alice"
  };
  const expected = "/opt/haxeon/bin/haxeon";
  const exists = makeExists([expected]);
  const result = resolveCli("haxeon", [], env, "linux", exists);
  assert.equal(result.found, true);
  assert.equal(result.command, expected);
  assert.equal(result.needsShell, false);
});

test("POSIX ~/.local/bin/haxeon fallback when not on PATH", () => {
  const env = {
    PATH: "/usr/bin:/bin",
    HOME: "/home/alice"
  };
  const expected = "/home/alice/.local/bin/haxeon";
  const exists = makeExists([expected]);
  const result = resolveCli("haxeon", ["/workspace/app"], env, "linux", exists);
  assert.equal(result.found, true);
  assert.equal(result.command, expected);
  assert.equal(result.needsShell, false);
});

test("POSIX ~, $VAR, and ${VAR} expansion", () => {
  const env = {
    HOME: "/home/alice",
    CUSTOM_BIN: "/srv/tools"
  };
  const tildeTarget = "/home/alice/bin/haxeon";
  const varTarget = "/srv/tools/haxeon";
  const exists = makeExists([tildeTarget, varTarget]);

  const r1 = resolveCli("~/bin/haxeon", [], env, "linux", exists);
  assert.equal(r1.found, true);
  assert.equal(r1.command, tildeTarget);
  assert.equal(r1.needsShell, false);

  const r2 = resolveCli("$CUSTOM_BIN/haxeon", [], env, "darwin", exists);
  assert.equal(r2.found, true);
  assert.equal(r2.command, varTarget);
  assert.equal(r2.needsShell, false);

  const r3 = resolveCli("${CUSTOM_BIN}/haxeon", [], env, "linux", exists);
  assert.equal(r3.found, true);
  assert.equal(r3.command, varTarget);
  assert.equal(r3.needsShell, false);
});

test("Missing binary returns found: false with searched paths", () => {
  const winEnv = {
    Path: "C:\\Windows\\System32",
    LOCALAPPDATA: "C:\\Users\\Alice\\AppData\\Local",
    USERPROFILE: "C:\\Users\\Alice"
  };
  const winMissing = resolveCli("haxeon", ["C:\\work\\proj"], winEnv, "win32", () => false);
  assert.equal(winMissing.found, false);
  assert.equal(winMissing.command, "haxeon");
  assert.equal(winMissing.needsShell, false);
  assert.ok(winMissing.searched.length > 0);
  assert.ok(winMissing.searched.includes("C:\\Users\\Alice\\AppData\\Local\\haxeon\\bin\\haxeon.exe"));

  const winCmdMissing = resolveCli("haxeon.cmd", [], winEnv, "win32", () => false);
  assert.equal(winCmdMissing.found, false);
  assert.equal(winCmdMissing.command, "haxeon.cmd");
  assert.equal(winCmdMissing.needsShell, true);

  const posixEnv = {PATH: "/usr/bin", HOME: "/home/alice"};
  const posixMissing = resolveCli("haxeon", ["/work/proj"], posixEnv, "linux", () => false);
  assert.equal(posixMissing.found, false);
  assert.equal(posixMissing.command, "haxeon");
  assert.equal(posixMissing.needsShell, false);
  assert.ok(posixMissing.searched.includes("/home/alice/.local/bin/haxeon"));
});

test("Real OS resolve + spawn in path with spaces (no ENOENT)", () => {
  const base = fs.mkdtempSync(path.join(os.tmpdir(), "haxeon-cli-spawn-"));
  const binDir = path.join(base, "dir with spaces");
  fs.mkdirSync(binDir, {recursive: true});
  try {
    if (process.platform === "win32") {
      const shim = path.join(binDir, "haxeon.cmd");
      fs.writeFileSync(shim, "@echo off\r\necho spawned:%*\r\n", "utf8");
      const resolved = resolveCli("haxeon", [], {Path: binDir, PATHEXT: ".EXE;.CMD;.BAT"}, "win32", fs.existsSync);
      assert.equal(resolved.found, true);
      assert.equal(resolved.command, shim);
      assert.equal(resolved.needsShell, true);
      // Quote command when shell:true and path contains spaces, matching how vscode-languageclient/child_process handles it.
      const res = spawnSync(`"${resolved.command}"`, ["lsp"], {shell: true, encoding: "utf8"});
      assert.equal(res.error, undefined, `Expected no spawn error, got: ${res.error}`);
      assert.equal(res.status, 0);
      assert.ok((res.stdout || "").includes("spawned:lsp"), `Unexpected stdout: ${res.stdout}`);
    } else {
      const shim = path.join(binDir, "haxeon");
      fs.writeFileSync(shim, "#!/bin/sh\necho \"spawned:$*\"\n", {mode: 0o755});
      const resolved = resolveCli("haxeon", [], {PATH: binDir}, process.platform, fs.existsSync);
      assert.equal(resolved.found, true);
      assert.equal(resolved.command, shim);
      assert.equal(resolved.needsShell, false);
      const res = spawnSync(resolved.command, ["lsp"], {shell: resolved.needsShell, encoding: "utf8"});
      assert.equal(res.error, undefined, `Expected no spawn error, got: ${res.error}`);
      assert.equal(res.status, 0);
      assert.ok((res.stdout || "").includes("spawned:lsp"), `Unexpected stdout: ${res.stdout}`);
    }
  } finally {
    fs.rmSync(base, {recursive: true, force: true});
  }
});

test("POSIX ~ inside PATH and darwin Homebrew fallback", () => {
  const env = {
    PATH: "~/.local/bin:/usr/bin:/bin",
    HOME: "/Users/alice"
  };
  const localHit = resolveCli("haxeon", [], env, "darwin", makeExists(["/Users/alice/.local/bin/haxeon"]));
  assert.equal(localHit.found, true);
  assert.equal(localHit.command, "/Users/alice/.local/bin/haxeon");

  const brewHit = resolveCli("haxeon", [], {PATH: "/usr/bin:/bin", HOME: "/Users/alice"}, "darwin", makeExists(["/opt/homebrew/bin/haxeon"]));
  assert.equal(brewHit.found, true);
  assert.equal(brewHit.command, "/opt/homebrew/bin/haxeon");
  assert.equal(brewHit.needsShell, false);
});

test("POSIX does not expand Windows %VAR% or ~\\ syntax", () => {
  const env = {HOME: "/Users/alice", FOO: "bar"};
  const literalPercent = resolveCli("/tmp/%FOO%/haxeon", [], env, "darwin", makeExists(["/tmp/%FOO%/haxeon"]));
  assert.equal(literalPercent.found, true);
  assert.equal(literalPercent.command, "/tmp/%FOO%/haxeon");

  const missingBackslash = resolveCli("~\\bin\\haxeon", [], env, "darwin", () => false);
  assert.equal(missingBackslash.found, false);
  assert.ok(!missingBackslash.searched.some(candidate => candidate.startsWith("/Users/alice")));
});

test("POSIX skips non-executable files and reports them when missing", () => {
  if (process.platform === "win32") return;
  const base = fs.mkdtempSync(path.join(os.tmpdir(), "haxeon-cli-perm-"));
  const badDir = path.join(base, "bad");
  const goodDir = path.join(base, "good");
  fs.mkdirSync(badDir, {recursive: true});
  fs.mkdirSync(goodDir, {recursive: true});
  try {
    const badBin = path.join(badDir, "haxeon");
    fs.writeFileSync(badBin, "#!/bin/sh\necho no\n", {mode: 0o644});

    const missing = resolveCli("haxeon", [], {PATH: badDir}, process.platform);
    assert.equal(missing.found, false);
    assert.deepEqual(missing.nonExecutable, [badBin]);

    const goodBin = path.join(goodDir, "haxeon");
    fs.writeFileSync(goodBin, "#!/bin/sh\necho ok\n", {mode: 0o755});
    const linkBin = path.join(goodDir, "haxeon-link");
    fs.symlinkSync(goodBin, linkBin);

    const found = resolveCli("haxeon", [], {PATH: `${badDir}:${goodDir}`}, process.platform);
    assert.equal(found.found, true);
    assert.equal(found.command, goodBin);

    const realTarget = resolveSymlinkTarget(linkBin);
    assert.equal(realTarget, fs.realpathSync(goodBin));
    assert.equal(resolveSymlinkTarget(goodBin), fs.realpathSync(goodBin) !== goodBin ? fs.realpathSync(goodBin) : undefined);
  } finally {
    fs.rmSync(base, {recursive: true, force: true});
  }
});

console.log(`All ${passed} tests passed.`);
