"use strict";

// The scopes the Haxeon grammar gives single lines: what an editor shows before the language server's colors arrive, which must
// not change them. Runs the grammar's own patterns as TextMate does (the leftmost match, the first pattern among equals), on
// JavaScript's regular expressions, which read these patterns as Oniguruma does.
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

const grammar = JSON.parse(
  fs.readFileSync(path.join(__dirname, "..", "syntaxes", "haxeon.tmLanguage.json"), "utf8"));

function flatten(patterns) {
  return patterns.flatMap((pattern) => {
    if (!pattern.include) return [pattern];
    if (pattern.include === "$self") return flatten(grammar.patterns);
    const target = grammar.repository[pattern.include.slice(1)];
    assert(target, `the grammar includes ${pattern.include}, which it lacks`);
    return target.match || target.begin ? [target] : flatten(target.patterns);
  });
}

function find(source, line, from) {
  const expression = new RegExp(source.replace(/\\A/g, "^"), "g");
  expression.lastIndex = from;
  return expression.exec(line);
}

/** The scopes of `line`'s text, as `[text, scope]` pairs: the innermost one of each piece. */
function scopes(line) {
  const found = [];
  const stack = [{patterns: grammar.patterns, end: null, scope: null}];
  let position = 0;
  while (position < line.length) {
    const top = stack[stack.length - 1];
    let best = top.end === null ? null : {match: find(top.end, line, position), rule: null};
    if (best && !best.match) best = null;
    for (const rule of flatten(top.patterns || [])) {
      const match = find(rule.match || rule.begin, line, position);
      if (match && (!best || match.index < best.match.index)) best = {match, rule};
    }
    const until = best ? best.match.index : line.length;
    if (until > position && top.scope) found.push([line.slice(position, until), top.scope]);
    if (!best) break;
    const {match, rule} = best;
    position = match.index + match[0].length;
    if (rule === null) {
      stack.pop();
      found.push([match[0], top.scope]);
    } else if (rule.begin) {
      stack.push({patterns: rule.patterns, end: rule.end, scope: rule.name});
      found.push([match[0], rule.name]);
    } else
      found.push([match[0], rule.name]);
    assert(match[0].length > 0, `an empty match in ${line}`);
  }
  return found;
}

function expect(line, wanted) {
  const found = scopes(line);
  let next = 0;
  for (const [text, scope] of wanted) {
    const at = found.findIndex(([piece], index) => index >= next && piece.trim() === text);
    assert(at >= 0, `${line}: no token "${text}" in ${JSON.stringify(found)}`);
    assert.equal(String(found[at][1]).replace(/\.haxe$/, ""), scope, `${line}: "${text}"`);
    next = at + 1;
  }
}

const TYPE = "entity.name.type", PRIMITIVE = "support.type.primitive", CALL = "entity.name.function";
const CONTROL = "keyword.control", MODIFIER = "storage.modifier", DECLARES = "storage.type", OTHER = "keyword.other";
const VARIABLE = "variable.other.readwrite", PROPERTY = "variable.other.property", META = "storage.type.annotation";

expect("internal final class Box<T> extends Base {", [
  ["internal", MODIFIER], ["final", MODIFIER], ["class", DECLARES], ["Box", TYPE], ["T", TYPE], ["extends", OTHER], ["Base", TYPE]]);
expect("struct Point {", [["struct", DECLARES], ["Point", TYPE]]);
expect("final point = new Point(1.5, y);", [
  ["final", MODIFIER], ["point", VARIABLE], ["new", OTHER], ["Point", TYPE], ["1.5", "constant.numeric"], ["y", VARIABLE]]);
expect("internal async function load(path:String):Result<Null<Texture>, IoError> {", [
  ["internal", MODIFIER], ["async", MODIFIER], ["function", DECLARES], ["load", CALL], ["path", VARIABLE], ["String", PRIMITIVE],
  ["Result", PRIMITIVE], ["Null", PRIMITIVE], ["Texture", TYPE], ["IoError", TYPE]]);
expect("var bytes = await file.read(limit);", [
  ["await", CONTROL], ["file", VARIABLE], ["read", CALL], ["limit", VARIABLE]]);
expect("defer handle.close();", [["defer", CONTROL], ["handle", VARIABLE], ["close", CALL]]);
expect("if (shape is Circle) paint(shape as? Circle);", [
  ["if", CONTROL], ["shape", VARIABLE], ["is", OTHER], ["Circle", TYPE], ["paint", CALL], ["shape", VARIABLE], ["as", OTHER], ["Circle", TYPE]]);
expect("@:noGc @:meta(name) static inline function tick():Void {", [
  ["@:noGc", META], ["@:meta", META], ["static", MODIFIER], ["inline", MODIFIER], ["function", DECLARES], ["tick", CALL], ["Void", PRIMITIVE]]);
expect("return owner?.name ?? this.labels.first(null);", [
  ["return", CONTROL], ["owner", VARIABLE], ["name", PROPERTY], ["this", OTHER], ["labels", PROPERTY], ["first", CALL],
  ["null", "constant.language"]]);
expect("case Guide: total += MAX_WIDTH;", [
  ["case", CONTROL], ["Guide", "variable.other.enummember"], ["total", VARIABLE], ["MAX_WIDTH", PROPERTY]]);
expect("case Style.Guide: paint();", [["Style", TYPE], ["paint", CALL]]);
expect("for (index in 0...count) sum += 12.5mm;", [
  ["for", CONTROL], ["index", VARIABLE], ["in", OTHER], ["count", VARIABLE], ["sum", VARIABLE], ["12.5mm", "constant.numeric"]]);
// Words of the language only where they are ones: elsewhere they are names.
expect("var from = copy.to; list.from(from, to);", [
  ["from", VARIABLE], ["copy", VARIABLE], ["to", PROPERTY], ["list", VARIABLE], ["from", CALL], ["from", VARIABLE], ["to", VARIABLE]]);
expect("abstract Meters(Float) from Float to Float {", [
  ["abstract", DECLARES], ["Meters", TYPE], ["Float", PRIMITIVE], ["from", OTHER], ["Float", PRIMITIVE], ["to", OTHER]]);
expect("import std.text.StringBuilder as Text;", [
  ["import", "keyword.control.import"], ["std", VARIABLE], ["text", PROPERTY], ["StringBuilder", TYPE], ["as", OTHER], ["Text", TYPE]]);
expect("var label = 'at ${point.x} of $count';", [
  ["label", VARIABLE], ["point", VARIABLE], ["x", PROPERTY], ["$count", "variable.other.interpolation"]]);
expect("// final class Box", [["// final class Box", "comment.line.double-slash"]]);

console.log("PASS: the grammar's scopes");
