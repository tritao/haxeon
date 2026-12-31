import build.execution.ActionFingerprint;
import compiler.core.Paths;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import platform.HostFiles;
import runtime.SystemRandom;
import runtime.ValueText;
import std.crypto.Sha256;

/**
 * `--inputs-output`: the compile reports the modules it read with the digest of each module's text, and a module held by two
 * source roots is an error rather than a choice by root order.
 */
class CompilerInputsMain {
	static function main():Void {
		var root = HostFiles.fullPath(".") + "/out/compiler-inputs-test-" + SystemRandom.next(0x3fffffff);
		var early = root + "/early",
			late = root + "/late%09",
			output = root + "/main.hl",
			inputs = root + "/main.inputs.tsv";
		HostFiles.createDirectory(root);
		HostFiles.createDirectory(early);
		HostFiles.createDirectory(late);
		var main = late + "/Main.hx",
			value = late + "/Value.hx",
			shadow = early + "/Value.hx";
		HostFiles.writeText(main, "class Main { public static function main():Int { return Value.get(); } }");
		HostFiles.writeText(value, "class Value { public static function get():Int { return 7; } }");
		var session = new CompilerSession();
		function compile():Map<String, Array<String>> {
			CompilerDriver.compile(CompilerArguments.parse([
				"--target=hl",
				"--entry=Main",
				"--root=" + early,
				"--root=" + late,
				"--output=" + output,
				"--inputs-output=" + inputs,
				main
			]), _ -> {}, session);
			var byName:Map<String, Array<String>> = [];
			for (row in ActionFingerprint.compilerInputRows(HostFiles.readText(inputs))) {
				expect(row.length == 3, "each line has a name, a path and a digest: " + row.join("|"));
				byName.set(row[0], row);
			}
			return byName;
		}
		var first = compile();
		expect(first.exists("Main") && first.exists("Value"), "the report lists the program's modules");
		var firstMain = Needed.present(first.get("Main"), "Main input row"),
			firstValue = Needed.present(first.get("Value"), "Value input row");
		expect(firstMain[1] == HostFiles.fullPath(main),
			"explicit sources report physical paths rather than diagnostic paths");
		expect(firstValue[2] == Sha256.digest(HostFiles.readBytes(value)).toHex(), "the digest is the module text's");
		// Compared normalized: a module found under a root is reported by the root it was found under, and on Windows the
		// root's separators are back slashes.
		var valuePath = Paths.normalize(firstValue[1]);
		expect(valuePath == Paths.normalize(HostFiles.fullPath(value))
			|| valuePath.endsWith("/late%09/Value.hx"),
			"the path is the file read: " + firstValue[1]);
		var again = compile(),
			againValue = Needed.present(again.get("Value"), "second Value input row");
		expect(againValue[2] == firstValue[2], "an unchanged compile reports the same digests");
		HostFiles.writeText(value, "class Value { public static function get():Int { return 8; } }");
		var editedValue = Needed.present(compile().get("Value"), "edited Value input row");
		expect(editedValue[2] == Sha256.digest(HostFiles.readBytes(value)).toHex(), "an edit changes the digest");
		HostFiles.writeText(shadow, "class Value { public static function get():Int { return 9; } }");
		var message:Null<String> = null;
		try {
			session = new CompilerSession();
			compile();
		} catch (error:Dynamic)
			message = ValueText.of(error);
		expect(message != null && message.contains("two source roots"),
			"a module held by two source roots is rejected: " + message);
		println("Compiler inputs report passed");
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
