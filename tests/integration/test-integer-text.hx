#!/usr/bin/env haxeon
/**
 * `haxeon lint --only integer-text` over the code that follows the text model: the standard library's `std` and the UI and
 * editor packages, but the two modules that implement the model on integer positions. The integer-text suite runs it, and the
 * pre-push hook when a push changes a file under one of its roots.
 */
import std.Comparison;
import std.fs.Files;
import std.fs.Path;
import std.script.Script;

final ROOTS = ["stdlib/std", "packages/ui/src", "packages/editor/src"];
final IMPLEMENTATION = [
	"stdlib/std/text/Storage.hx",
	"stdlib/std/builtin/StringMethods.hx",
	"stdlib/std/builtin/StringSpanMethods.hx"
];

function main() {
	final parent = Path.of(Script.directory()).parent();
	final root = parent != null ? parent.parent() : null;
	if (root != null)
		_ = Files.setWorkingDirectory(root);
	var files = [
		for (root in ROOTS)
			for (file in Script.files(root, ".hx"))
			if (IMPLEMENTATION.indexOf('$root/$file') < 0) '$root/$file'
	];
	Comparison.sort(files);
	if (Script.run(Script.haxeon(), ["lint", "--only", "integer-text"].concat(files)) != 0)
		Script.fail("FAIL: code under the text model reads a String by integer position or size");
}
