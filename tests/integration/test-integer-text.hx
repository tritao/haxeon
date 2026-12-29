#!/usr/bin/env haxeon
/**
 * `haxeon lint --only integer-text` over the code that follows the text model (ADR 0012): the standard library's `std`, the
 * compiler and its tools (`src`, whose project is `src/haxeon.toml`) and every package's own modules (the `src` of each), but
 * the modules that implement the model on integer positions. The integer-text suite runs it, and the pre-push hook when a push changes a file under one of
 * its roots.
 *
 * The lint reads typed bodies, where `StringTools.fastCodeAt` and `unsafeCodeAt` are already inlined into the compatibility
 * package's own `charCodeAt`, so their names are searched for as written.
 */
import std.Comparison;
import std.fs.Files;
import std.fs.Path;
import std.script.Script;

final ROOTS = ["stdlib/std", "src"];
final IMPLEMENTATION = ["stdlib/std/text/Storage.hx", "stdlib/std/text/Utf16.hx"];
final HIDDEN = ["StringTools.fastCodeAt", "StringTools.unsafeCodeAt"];

function excluded(path:String):Bool
	return IMPLEMENTATION.indexOf(path) >= 0 || path.contains("/vendor/");

function main() {
	final parent = Path.of(Script.directory()).parent();
	final root = parent != null ? parent.parent() : null;
	if (root != null)
		_ = Files.setWorkingDirectory(root);
	var roots = ROOTS.concat([
		for (entry in Files.list(Path.of("packages")).unwrap())
			if (Files.metadata(Path.of('packages/${entry.name}/src')).isOk()) 'packages/${entry.name}/src'
	]);
	var files = [
		for (root in roots)
			for (file in Script.files(root, ".hx"))
			if (!excluded('$root/$file')) '$root/$file'
	];
	Comparison.sort(files);
	var hidden:Array<String> = [];
	for (file in files) {
		if (file.startsWith("stdlib/"))
			continue;
		var text = Files.readText(Path.of(file)).unwrap();
		for (name in HIDDEN)
			if (text.contains(name))
				hidden.push('$file: $name reads a String by integer position');
	}
	if (hidden.length > 0)
		Script.fail("FAIL: " + hidden.join("\n"));
	// `src` apart: its project types its modules together, `build`'s among them.
	var compiler = [for (file in files) if (file.startsWith("src/")) file],
		others = [for (file in files) if (!file.startsWith("src/")) file];
	for (group in [compiler, others])
		if (Script.run(Script.haxeon(), ["lint", "--only", "integer-text"].concat(group)) != 0)
			Script.fail("FAIL: code under the text model reads a String by integer position or size");
}
