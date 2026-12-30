import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import platform.HostFiles;
import platform.ProcessStatus;
import runtime.SystemRandom;
import runtime.ValueText;
import std.process.Environment;

/**
 * A structural equality helper reached from two comparisons is needed by both helpers that call it, though it has
 * the origin of only one request. When that comparison is edited away, the helper must stay while the other
 * comparison's helper still calls it: pruning by origin alone dropped it, and the next verification failed on the
 * unknown `$equality` call (so did every later build in that session until the worker started over).
 */
class SharedEqualityHelperEditMain {
	static function main():Void {
		var root = HostFiles.fullPath(".") + "/out/shared-equality-helper-edit-test-" + SystemRandom.next(0x3fffffff);
		HostFiles.createDirectory(root);
		// Left and Right both contain an Inner, so the helper for Inner is shared by the helpers for Left and Right.
		var files = [
			"Inner.hx"
				=> "struct Inner implements Equatable { public var a:Int; public var b:Int; public function new(a:Int, b:Int) { this.a = a; this.b = b; } }",
			"Left.hx"
				=> "struct Left implements Equatable { public var inner:Inner; public var x:Int; public function new(inner:Inner, x:Int) { this.inner = inner; this.x = x; } }",
			"Right.hx"
				=> "struct Right implements Equatable { public var inner:Inner; public var y:Int; public function new(inner:Inner, y:Int) { this.inner = inner; this.y = y; } }",
			"P.hx"
				=> "class P { public static function same(a:Left, b:Left):Bool return std.Equality.equals(a, b); }",
			"Q.hx"
				=> "class Q { public static function same(a:Right, b:Right):Bool return std.Equality.equals(a, b); }",
			"Main.hx" => "class Main { public static function main():Int {\n"
				+ "var l = new Left(new Inner(1, 2), 3); var r = new Right(new Inner(1, 2), 3); var other = new Right(new Inner(1, 9), 3);\n"
				+ "return (P.same(l, l) ? 1 : 0) + (Q.same(r, r) ? 10 : 0) + (Q.same(r, other) ? 100 : 0); } }"
		];
		var args = ["--target=hl", "--entry=Main", "--root=" + root, "--output=" + root + "/main.hl"];
		var paths = [for (name in files.keys()) root + "/" + name];
		function build(session:CompilerSession, label:String):Int {
			try {
				CompilerDriver.compile(CompilerArguments.parse(args.concat(paths)), _ -> {}, session);
			} catch (error:Dynamic) {
				throw '$label: ${ValueText.of(error).split("\n")[0]}';
			}
			return ProcessStatus.run(Environment.variable("HAXEON_SDK") + "/bin/hl", [root + "/main.hl"]);
		}
		// Whichever of the two comparisons has the shared helper's origin, stop comparing in each in turn.
		for (edited in ["P.hx", "Q.hx"]) {
			for (name => text in files)
				HostFiles.writeText(root + "/" + name, text);
			var session = new CompilerSession();
			var first = build(session, '$edited, first build');
			if (first != 11)
				throw '$edited: the first build returned $first, expected 11';
			HostFiles.writeText(root + "/" + edited,
				Needed.present(files.get(edited), edited).replace("return std.Equality.equals(a, b);", "return true;"));
			// P.same(l, l) is true either way; Q.same(r, other) is false until Q stops comparing.
			var expected = edited == "Q.hx" ? 111 : 11;
			var second = build(session, '$edited stops comparing');
			if (second != expected)
				throw '$edited stops comparing: the build returned $second, expected $expected';
		}
		for (path in HostFiles.readDirectory(root))
			HostFiles.deleteFile(root + "/" + path);
		HostFiles.deleteDirectory(root);
		println("PASS: an equality helper shared by two comparisons survives an edit of one of them");
	}
}
