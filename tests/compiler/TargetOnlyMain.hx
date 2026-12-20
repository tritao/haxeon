import compiler.Compiler;
import compiler.backend.BackendTargets;
import compiler.core.Diagnostic.CompileError;

/**
 * `@:only` (ADR 0021): a declaration exists on the targets it names. On any other target it is left out before anything reads
 * it, so its body may use what only its targets have, and a use of it says where it is available. A session that changes
 * target parses the module again.
 */
class TargetOnlyMain {
	static final DEVICE = "class Device {\n"
		+ "\t// std.process.Environment is an #error on Wasm: the body is read only where the method is there.\n"
		+ "\t@:only(hl) public static function collections():Int return std.process.Environment.arguments().length >= 0 ? 1 : 0;\n"
		+ "\t@:only(hl, wasm32) public static function linear():Int return 2;\n"
		+ "\tpublic static function shared():Int return 40;\n"
		+ "\t@:only(hl) public var handle = 3;\n"
		+ "\tpublic function new() {}\n"
		+ "}\n"
		+ "@:only(hl) class Native {}\n"
		+ "@:only(hl) class Cell<T> {}\n"
		+ "@:only(hl) function ticks():Int return 1;\n";

	static function main():Void {
		var session = new Compiler("stdlib");
		function compile(target:String, body:String):Null<String> {
			session.configure("target-only-" + target, "target-only", BackendTargets.defines(target));
			session.update("Main.hx", DEVICE + "function main():Int {\n" + body + "\n}\n");
			return try {
				session.compile("Main");
				null;
			} catch (error:CompileError) error.diagnostic.message;
		}
		function expect(target:String, body:String, error:Null<String>):Void {
			var actual = compile(target, body);
			if (actual != error)
				throw 'On $target, `$body` gave ${actual == null ? "no error" : '"$actual"'}, not ${error == null ? "none" : '"$error"'}';
		}
		var shared = "return Device.shared() + 2;";
		for (target in ["hl", "wasm32", "wasm-gc"])
			expect(target, shared, null);
		expect("hl", "return Device.collections() + Device.linear() + Device.shared() - 1;", null);
		expect("wasm32", "return Device.collections();", "Device.collections is only available on hl");
		expect("wasm32", "return Device.linear() + Device.shared();", null);
		expect("wasm-gc", "return Device.linear();", "Device.linear is only available on hl and wasm32");
		expect("wasm-gc", "return new Device().handle;", "Device.handle is only available on hl");
		expect("wasm32", "var native:Null<Native> = null; return 42;", "Native is only available on hl");
		// A module-level function called bare is named by its module.
		expect("hl", "return ticks() + 41;", null);
		expect("wasm32", "return ticks() + 41;", "Main.ticks is only available on hl");
		// A type with parameters is named with its arguments, and the error is the same.
		expect("wasm32", "var cell:Null<Cell<Int>> = null; return 42;", "Cell is only available on hl");
		expect("hl", "var cell:Null<Cell<Int>> = null; return 42;", null);
		session.configure("target-only-wasm32", "target-only", BackendTargets.defines("wasm32"));
		session.update("Main.hx", DEVICE + "class Sub extends Cell<Int> {}\nfunction main():Int return 42;\n");
		var extended = try {
			session.compile("Main");
			null;
		} catch (error:CompileError) error.diagnostic.message;
		if (extended != "Cell is only available on hl")
			throw 'On wasm32, extending Cell<Int> gave ${extended == null ? "no error" : '"$extended"'}';
		// A member the main class keeps to hl is no module-level name: module code calling `twice` reaches the imported one.
		session.update("Helpers.hx", "function twice(value:Int):Int return value * 2;\n");
		session.update("Main.hx",
			"import Helpers.twice;\nclass Main {\n\t@:only(hl) public static function twice(value:Int):Int return value;\n}\n"
			+ "function main():Int return twice(21);\n");
		var imported = try {
			session.compile("Main");
			null;
		} catch (error:CompileError) error.diagnostic.message;
		if (imported != null)
			throw 'On wasm32, a module function calling an imported twice beside an hl-only Main.twice gave "$imported"';
		// Back on hl, the same session has the declarations again.
		expect("hl", "return new Device().handle + Device.collections() + 38;", null);
		Sys.println("PASS: @:only leaves declarations out of other targets and names where they are");

		for (written => error in [
			"@:only(wasm33)"
				=> 'Unknown target "wasm33" in @:only; the targets are hl, hlc, wasm, wasm32, wasm64, wasmgc',
			"@:only" => "@:only names the targets a declaration is on: hl, hlc, wasm, wasm32, wasm64, wasmgc",
			"@:only(hl, hl)" => '@:only names "hl" twice',
			"@:only(\"hl\")" => "@:only takes target names (hl, hlc, wasm, wasm32, wasm64, wasmgc), not an expression"
		]) {
			var source =
				'class Odd {\n\t$written public static function value():Int return 42;\n}\nfunction main():Int return 42;\n';
			for (target in ["hl", "wasm32"]) {
				session.configure("target-only-" + target, "target-only", BackendTargets.defines(target));
				session.update("Main.hx", source);
				var actual = try {
					session.compile("Main");
					null;
				} catch (error:CompileError) error.diagnostic.message;
				if (actual != error)
					throw 'On $target, $written gave ${actual == null ? "no error" : '"$actual"'}, not "$error"';
			}
		}
		Sys.println("PASS: a malformed @:only is an error on every target");
	}
}
