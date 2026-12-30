import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import platform.HostFiles;
import platform.ProcessStatus;
import runtime.SystemRandom;
import std.process.Environment;

/**
 * Editing an instance field initializer must reach the program in an incremental build. The initializer is typed
 * as part of the constructor, so the edit is reported as a change to `new`, but the expression is stored in the
 * field: an incremental build that only swaps method bodies kept running the old initializer.
 */
class FieldInitializerEditMain {
	static function main():Void {
		var root = HostFiles.fullPath(".") + "/out/field-initializer-edit-test-" + SystemRandom.next(0x3fffffff);
		HostFiles.createDirectory(root);
		var tool =
			"class Tool { public final flute:Int; public final shank:Int; public function new(flute:Int, shank:Int) { this.flute = flute; this.shank = shank; } }";
		var base = "class Base { public function new() {} }";
		var main =
			"class Main { public static function main():Int { var router = new Router(); return router.tool.flute + router.tool.shank; } }";
		var shapes = [
			"explicit constructor with a base class"
				=> (literal:String) -> 'class Router extends Base { public final tool = new Tool($literal); public function new() { super(); } }',
			"explicit constructor without a base class"
				=> (literal:String) -> 'class Router { public final tool = new Tool($literal); public function new() {} }',
			"implicit constructor with a base class"
				=> (literal:String) -> 'class Router extends Base { public final tool = new Tool($literal); }',
			"implicit constructor through two base classes"
				=> (literal:String) -> 'class Middle extends Base {} class Router extends Middle { public final tool = new Tool($literal); }'
		];
		var args = ["--target=hl", "--entry=Main", "--root=" + root];
		var paths = [for (name in ["Main", "Router", "Tool", "Base"]) root + "/" + name + ".hx"];
		function write(router:String):Void {
			HostFiles.writeText(root + "/Main.hx", main);
			HostFiles.writeText(root + "/Tool.hx", tool);
			HostFiles.writeText(root + "/Base.hx", base);
			HostFiles.writeText(root + "/Router.hx", router);
		}
		function build(session:CompilerSession, name:String):Int {
			var output = root + "/" + name + ".hl";
			CompilerDriver.compile(CompilerArguments.parse(args.concat(["--output=" + output]).concat(paths)), _ -> {},
				session);
			return ProcessStatus.run(Environment.variable("HAXEON_SDK") + "/bin/hl", [output]);
		}
		for (shape => router in shapes) {
			var session = new CompilerSession();
			write(router("6, 22"));
			expect(build(session, "first") == 28, '$shape: the first build must return 28');
			// Same-length and different-length edits, then an edit back.
			for (literal => expected in ["6, 15" => 21, "61, 150" => 211, "6, 22" => 28]) {
				write(router(literal));
				var actual = build(session, "edited");
				expect(actual == expected,
					'$shape: after editing the initializer to ($literal) the incremental build returned $actual, expected $expected');
			}
		}
		for (path in HostFiles.readDirectory(root))
			HostFiles.deleteFile(root + "/" + path);
		HostFiles.deleteDirectory(root);
		println("PASS: edits to instance field initializers reach incremental builds");
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
