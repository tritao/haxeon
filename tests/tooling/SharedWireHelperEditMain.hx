import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import platform.HostFiles;
import platform.ProcessStatus;
import runtime.SystemRandom;
import runtime.ValueText;
import std.process.Environment;

/** Re-requesting one root codec must preserve shared nested codecs of retained roots. */
class SharedWireHelperEditMain {
	static function main():Void {
		var root = HostFiles.fullPath(".") + "/out/shared-wire-helper-edit-" + SystemRandom.next(0x3fffffff);
		HostFiles.createDirectory(root);
		var files = [
			"Inner.hx" => "@:wire typedef Inner = { @:id(1) var value:Int; };",
			"Left.hx" => "@:wire typedef Left = { @:id(1) var inner:Inner; };",
			"Right.hx" => "@:wire enum Right { @:id(1) Item(inner:Inner); }",
			"P.hx"
				=> "class P { public static function round(v:Left):Left return std.wire.MessagePack.decode<Left>(std.wire.MessagePack.encode(v)).unwrap(); public static function bump():Int return 0; }",
			"Q.hx"
				=> "class Q { public static function round(v:Right):Right return std.wire.MessagePack.decode<Right>(std.wire.MessagePack.encode(v)).unwrap(); public static function bump():Int return 0; }",
			"Main.hx"
				=> "class Main { public static function main():Int { var l:Left = {inner: {value: 21}}; var r:Right = Right.Item({value: 21}); var value = switch Q.round(r) { case Item(i): i.value; }; return P.round(l).inner.value + value + P.bump() + Q.bump(); } }"
		];
		var args = [
			"--target=hl",
			"--entry=Main",
			"--root=" + root,
			"--root=stdlib",
			"--output=" + root + "/main.hl"
		];
		var paths = [for (name in files.keys()) root + "/" + name];
		function build(session:CompilerSession, expected:Int):Void {
			CompilerDriver.compile(CompilerArguments.parse(args.concat(paths)), _ -> {}, session);
			var actual = ProcessStatus.run(Environment.variable("HAXEON_SDK") + "/bin/hl", [root + "/main.hl"]);
			if (actual != expected)
				throw 'Shared wire helper: expected $expected, got $actual';
		}
		for (codec in ["MessagePack", "JsonWire"]) {
			var codecFiles = [
				for (name => text in files)
					name => text.replace("MessagePack", codec)
			];
			for (edited in ["P.hx", "Q.hx"]) {
				for (name => text in codecFiles)
					HostFiles.writeText(root + "/" + name, text);
				var session = new CompilerSession();
				build(session, 42);
				var editedSource = Needed.present(codecFiles.get(edited), edited),
					mainSource = Needed.present(codecFiles.get("Main.hx"), "Main.hx"),
					innerSource = Needed.present(codecFiles.get("Inner.hx"), "Inner.hx");
				HostFiles.writeText(root + "/" + edited,
					editedSource.replace("return 0;", "return 1;"));
				build(session, 43);
				var withoutCaller = mainSource.replace(edited == "P.hx"
					? "P.round(l).inner.value" : "switch Q.round(r)", edited == "P.hx" ? "21" : "switch r");
				withoutCaller = withoutCaller.replace(edited == "P.hx" ? "P.bump()" : "Q.bump()", "0");
				HostFiles.writeText(root + "/Main.hx", withoutCaller);
				build(session, 42);
				HostFiles.writeText(root + "/Main.hx", mainSource);
				HostFiles.writeText(root + "/" + edited,
					editedSource.replace("return std.wire." + codec + ".decode(std.wire." + codec + ".encode(v));",
					"return v;"));
				build(session, 42);
				HostFiles.writeText(root + "/" + edited, editedSource);
				build(session, 42);
				HostFiles.writeText(root + "/Inner.hx",
					innerSource.replace("value:Int", "value:String"));
				var rejected = false;
				try {
					CompilerDriver.compile(CompilerArguments.parse(args.concat(paths)), _ -> {}, session);
				} catch (error:Dynamic) {
					if (!ValueText.of(error).contains("Type mismatch"))
						throw error;
					rejected = true;
				}
				if (!rejected)
					throw "Changed wire schema incorrectly accepted stale integer values";
				HostFiles.writeText(root + "/Inner.hx", innerSource);
				build(session, 42);
			}
		}
		for (name in HostFiles.readDirectory(root))
			HostFiles.deleteFile(root + "/" + name);
		HostFiles.deleteDirectory(root);
		println("PASS: shared nested wire codecs survive caller edits and removal/restoration");
	}
}
