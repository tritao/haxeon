import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import haxe.Json;
import portable.ContentDigest;
import sys.FileSystem;
import sys.io.File;

/**
 * `--inputs-output`: the compile reports the modules it read with the digest of each module's text, and a module held by two
 * source roots is an error rather than a choice by root order.
 */
class CompilerInputsMain {
	static function main():Void {
		var root = FileSystem.fullPath(".") + "/out/compiler-inputs-test-" + Std.random(0x3fffffff);
		var early = root + "/early",
			late = root + "/late",
			output = root + "/main.hl",
			inputs = root + "/inputs.json";
		FileSystem.createDirectory(root);
		FileSystem.createDirectory(early);
		FileSystem.createDirectory(late);
		var main = late + "/Main.hx",
			value = late + "/Value.hx",
			shadow = early + "/Value.hx";
		File.saveContent(main, "class Main { public static function main():Int { return Value.get(); } }");
		File.saveContent(value, "class Value { public static function get():Int { return 7; } }");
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
			var rows:Array<Array<String>> = Json.parse(File.getContent(inputs)),
				byName:Map<String, Array<String>> = [];
			for (row in rows)
				byName.set(row[0], row);
			return byName;
		}
		var first = compile();
		expect(first.exists("Main") && first.exists("Value"), "the report lists the program's modules");
		var firstMain = Needed.present(first.get("Main"), "Main input row"),
			firstValue = Needed.present(first.get("Value"), "Value input row");
		expect(firstMain[1] == FileSystem.fullPath(main),
			"explicit sources report physical paths rather than diagnostic paths");
		expect(firstValue[2] == ContentDigest.makeHex(File.getBytes(value)), "the digest is the module text's");
		// Compared normalized: a module found under a root is reported by the root it was found under, and on Windows the
		// root's separators are back slashes.
		var valuePath = haxe.io.Path.normalize(firstValue[1]);
		expect(valuePath == haxe.io.Path.normalize(FileSystem.fullPath(value))
			|| StringTools.endsWith(valuePath, "/late/Value.hx"),
			"the path is the file read: " + firstValue[1]);
		var again = compile(),
			againValue = Needed.present(again.get("Value"), "second Value input row");
		expect(againValue[2] == firstValue[2], "an unchanged compile reports the same digests");
		File.saveContent(value, "class Value { public static function get():Int { return 8; } }");
		var editedValue = Needed.present(compile().get("Value"), "edited Value input row");
		expect(editedValue[2] == ContentDigest.makeHex(File.getBytes(value)), "an edit changes the digest");
		File.saveContent(shadow, "class Value { public static function get():Int { return 9; } }");
		var message:Null<String> = null;
		try {
			session = new CompilerSession();
			compile();
		} catch (error:Dynamic)
			message = Std.string(error);
		expect(message != null && message.indexOf("two source roots") >= 0,
			"a module held by two source roots is rejected: " + message);
		Sys.println("Compiler inputs report passed");
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
