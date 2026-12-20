"use strict";

const assert = require("node:assert/strict");
const path = require("node:path");

function loadTestExplorer() {
  try {
    return require(path.join(__dirname, "..", "src", "testExplorer.ts"));
  } catch (tsError) {
    try {
      return require(path.join(__dirname, "..", "dist", "testExplorer.js"));
    } catch {
      throw tsError;
    }
  }
}

const {
  discoverTestsInText,
  parseTestOutput,
  findNearestProjectDir,
  matchFailureForTest
} = loadTestExplorer();

let passed = 0;
function test(name, fn) {
  fn();
  passed += 1;
  console.log(`PASS: ${name}`);
}

test("Discovers module-level @:test functions with package and exact 0-based line ranges", () => {
  const source = [
    "package parsing;",
    "",
    "import std.test.Expect;",
    "",
    "@:test function readsANumber():Void",
    "\tExpect.equal(42, 42);",
    "",
    "@:test",
    "function readsEveryLine():Void {",
    "\tvar lines = [1, 2, 3];",
    "\tExpect.equal(lines.length, 3);",
    "}"
  ].join("\n");

  const tests = discoverTestsInText(source, "/workspace/tests/src/parsing/Lines.hx");
  assert.equal(tests.length, 2);

  assert.equal(tests[0].name, "readsANumber");
  assert.equal(tests[0].qualifiedName, "parsing.Lines.readsANumber");
  assert.equal(tests[0].packageName, "parsing");
  assert.equal(tests[0].moduleName, "Lines");
  assert.equal(tests[0].className, undefined);
  assert.equal(tests[0].line, 4);
  assert.equal(tests[0].endLine, 5);

  assert.equal(tests[1].name, "readsEveryLine");
  assert.equal(tests[1].qualifiedName, "parsing.Lines.readsEveryLine");
  assert.equal(tests[1].line, 8);
  assert.equal(tests[1].endLine, 11);
});

test("Discovers class static @:test functions (static and public static)", () => {
  const source = [
    "package math;",
    "",
    "class MathTests {",
    "\t@:test static function adds():Void {",
    "\t\tExpect.equal(1 + 2, 3);",
    "\t}",
    "",
    "\t@:test",
    "\tpublic static function multiplies():Void {",
    "\t\tExpect.equal(2 * 3, 6);",
    "\t}",
    "",
    "\t// Non-static method should not be treated as a static @:test",
    "\t@:test public function instanceHelper():Void {}",
    "}",
    "",
    "class ExtraSuite {",
    "\t@:test public static function nested():Void {",
    "\t\tExpect.that(true, \"ok\");",
    "\t}",
    "}"
  ].join("\n");

  const tests = discoverTestsInText(source, "C:\\work\\tests\\src\\math\\MathTests.hx");
  assert.equal(tests.length, 3);

  assert.equal(tests[0].name, "adds");
  assert.equal(tests[0].qualifiedName, "math.MathTests.adds");
  assert.equal(tests[0].className, "MathTests");
  assert.equal(tests[0].line, 3);
  assert.equal(tests[0].endLine, 5);

  assert.equal(tests[1].name, "multiplies");
  assert.equal(tests[1].qualifiedName, "math.MathTests.multiplies");
  assert.equal(tests[1].className, "MathTests");
  assert.equal(tests[1].line, 8);
  assert.equal(tests[1].endLine, 10);

  assert.equal(tests[2].name, "nested");
  assert.equal(tests[2].qualifiedName, "math.MathTests.ExtraSuite.nested");
  assert.equal(tests[2].className, "ExtraSuite");
  assert.equal(tests[2].line, 17);
  assert.equal(tests[2].endLine, 19);
});

test("Ignores commented-out @:test, string literals, and similarly named metadata", () => {
  const source = [
    "// @:test function lineCommented():Void {}",
    "/*",
    " * @:test function blockCommented():Void {}",
    " */",
    "@:testHelper function notATest():Void {}",
    "",
    "#if !wasm",
    "@:test",
    "@:nullSafety(Off)",
    "function activeTest():Void {",
    "\tvar a = \"@:test function inDoubleString():Void {}\";",
    "\tvar b = '@:test function inSingleString():Void {}';",
    "}",
    "#end"
  ].join("\r\n");

  const tests = discoverTestsInText(source, "/repo/tests/src/Filters.hx");
  assert.equal(tests.length, 1);
  assert.equal(tests[0].name, "activeTest");
  assert.equal(tests[0].qualifiedName, "Filters.activeTest");
  assert.equal(tests[0].packageName, "");
  assert.equal(tests[0].line, 9);
  assert.equal(tests[0].endLine, 12);
});

test("Parses passing haxeon test output", () => {
  const output = "5 passed, 0 failed\n";
  const parsed = parseTestOutput(output);
  assert.equal(parsed.hasSummary, true);
  assert.equal(parsed.passed, 5);
  assert.equal(parsed.failed, 0);
  assert.equal(parsed.failures.size, 0);
});

test("Parses failing haxeon test output with file:line locations, exceptions, and timeouts", () => {
  const output = [
    "\x1b[31mFAIL parsing.Lines.rejectsAnEmptyLine\x1b[0m",
    "  tests/src/parsing/Lines.hx:9: expected Empty, got Truncated",
    "  threw Exception: unexpected EOF",
    "FAIL slow.Suite.hangs",
    "  timed out after 120 s; the run stops here",
    "2 passed, 2 failed"
  ].join("\n");

  const parsed = parseTestOutput(output);
  assert.equal(parsed.hasSummary, true);
  assert.equal(parsed.passed, 2);
  assert.equal(parsed.failed, 2);
  assert.equal(parsed.failures.size, 2);

  const f1 = parsed.failures.get("parsing.Lines.rejectsAnEmptyLine");
  assert.ok(f1);
  assert.equal(f1.timedOut, false);
  assert.equal(f1.messages.length, 2);
  assert.equal(f1.locations.length, 1);
  assert.equal(f1.locations[0].file, "tests/src/parsing/Lines.hx");
  assert.equal(f1.locations[0].line, 9);
  assert.equal(f1.locations[0].message, "expected Empty, got Truncated");

  const f2 = parsed.failures.get("slow.Suite.hangs");
  assert.ok(f2);
  assert.equal(f2.timedOut, true);
  assert.equal(f2.locations.length, 0);

  const matched = matchFailureForTest(parsed.failures, {
    qualifiedName: "parsing.Lines.rejectsAnEmptyLine",
    moduleName: "Lines",
    name: "rejectsAnEmptyLine"
  });
  assert.equal(matched, f1);
});

test("Parses Windows failure locations and build errors without summary", () => {
  const winFail = [
    "FAIL MathTests.adds",
    "  C:\\repo\\tests\\src\\MathTests.hx:14: expected 3, got 4",
    "0 passed, 1 failed"
  ].join("\r\n");
  const parsedWin = parseTestOutput(winFail);
  const f = parsedWin.failures.get("MathTests.adds");
  assert.ok(f);
  assert.equal(f.locations.length, 1);
  assert.equal(f.locations[0].file, "C:\\repo\\tests\\src\\MathTests.hx");
  assert.equal(f.locations[0].line, 14);
  assert.equal(f.locations[0].message, "expected 3, got 4");

  const buildErr = parseTestOutput("src/Lines.hx:12:4: E1001: Unknown identifier foo\n");
  assert.equal(buildErr.hasSummary, false);
  assert.equal(buildErr.failures.size, 0);
});

test("findNearestProjectDir finds nearest haxeon.toml or haxeon.json", () => {
  const files = new Set([
    "/workspace/haxeon.toml",
    "/workspace/tests/haxeon.toml",
    "/workspace/legacy/haxeon.json"
  ]);
  const exists = p => files.has(p);

  assert.equal(
    findNearestProjectDir("/workspace/tests/src/parsing/Lines.hx", "/workspace", exists),
    "/workspace/tests"
  );
  assert.equal(
    findNearestProjectDir("/workspace/src/Main.hx", "/workspace", exists),
    "/workspace"
  );
  assert.equal(
    findNearestProjectDir("/workspace/legacy/src/Old.hx", "/workspace", exists),
    "/workspace/legacy"
  );
  assert.equal(
    findNearestProjectDir("/other/src/Orphan.hx", "/other", exists),
    undefined
  );
});

console.log(`All ${passed} tests passed.`);
