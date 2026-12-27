import std.fs.Files;
import std.test.Expect;

// Reads the project's sources from disk; a Wasm test run has no native libraries.
#if !wasm
/**
 * Every module in src/ holds tests, and helpers live in support/: a module whose tests were all unmarked or converted
 * away would otherwise stop running with nothing failing.
 */
@:test function everySourceModuleHasTests():Void {
	var entries = Expect.ok(Files.list("src"));
	if (entries == null)
		return;
	for (entry in entries) {
		if (!entry.name.endsWith(".hx"))
			continue;
		var text = Expect.ok(Files.readText('src/${entry.name}'));
		if (text != null) {
			Expect.that(text.contains("\n@:test function ") || text.startsWith("@:test function "),
				'src/${entry.name} has no @:test function; a module of helpers belongs in support/');
		}
	}
}
#end
