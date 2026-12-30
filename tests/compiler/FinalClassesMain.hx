import compiler.Compiler;
import compiler.Frontend;
import compiler.core.Diagnostic.CompileError;
import runtime.ValueText;

/**
 * Final classes, as Haxe 4 has them: no class may extend a `final class`, and the error is at the class that tries. An
 * abstract class cannot be final, and a struct is not declared final. A warm build reports the error when the base becomes
 * final in a module the subclass's edit leaves alone.
 */
class FinalClassesMain {
	static function main():Void {
		expectError("a class extending a final class",
			"final class Leaf { public function new() {} } class Sub extends Leaf {} ", "",
			'Class "Sub" cannot extend "Leaf", which is a final class', "class Sub");
		expectError("a final class lower down in a chain",
			"class Root { public function new() {} } final class Leaf extends Root {} class Sub extends Leaf {} ", "",
			'Class "Sub" cannot extend "Leaf", which is a final class', "class Sub");
		expectError("an abstract final class", "final abstract class Shape {} ", "",
			"An abstract class cannot be final: it is there to be extended", "final");
		expectError("a final struct", "final struct Point { var x:Int; } ", "",
			"A struct is not declared final: no struct can be extended", "final");
		expectError("a base that is not a class", "interface Shape {} class Square extends Shape {} ", "",
			'Unknown base class "Shape"', "class Square");
		// A final class is constructed, extends a class and is read as any other; `final` still declares module variables.
		Frontend.compile("class Root { public function new() {} } final class Leaf extends Root { public var v = 2; } "
			+ "private final class Hidden { public function new() {} } final seed = 1; "
			+ "function main():Int { new Hidden(); return new Leaf().v + seed; }");
		Frontend.compile("extern final class Native {} final extern class Other {} function main():Int return 0;");
		warmReject();
		println("PASS: no class extends a final class, warm or fresh");
	}

	/** Expects `message`, at the first occurrence of `at` in the source. */
	static function expectError(label:String, declarations:String, body:String, message:String, at:String):Void {
		var source = declarations + ' function main():Int { $body return 0; }';
		try {
			Frontend.compile(source);
		} catch (error:CompileError) {
			if (error.diagnostic.message != message)
				throw '$label: expected "$message", got ${error.diagnostic.format()}';
			if (error.diagnostic.span.start != source.utf8Bytes().indexOf(at))
				throw '$label: expected the error at "$at" (${source.utf8Bytes().indexOf(at)}), got ${error.diagnostic.format()}';
			return;
		}
		throw '$label: the source was expected not to compile';
	}

	/** The base becomes final in its own module: the warm build must report the subclass, as a fresh build does. */
	static function warmReject():Void {
		var files = [
			"Leaf.hx" => "class Leaf { public function new() {} }",
			"Sub.hx" => "class Sub extends Leaf { public function new() super(); }",
			"Main.hx" => "class Main { static function main():Int { new Sub(); return 0; } }"
		];
		var compiler = newCompiler(files);
		compiler.compile("Main");
		files.set("Leaf.hx", "final class Leaf { public function new() {} }");
		compiler.update("Leaf.hx", files.get("Leaf.hx") ?? "");
		var warm = failure(() -> compiler.compile("Main")),
			fresh = failure(() -> newCompiler(files).compile("Main"));
		if (fresh == null || !fresh.contains("which is a final class"))
			throw 'a fresh build should reject the subclass, got ${fresh ?? "no error"}';
		if (warm != fresh)
			throw 'the warm build reports ${warm ?? "no error"} where a fresh one reports "$fresh"';
	}

	static function failure(build:() -> Dynamic):Null<String> {
		try
			build()
		catch (error:CompileError)
			return ValueText.of(error);
		return null;
	}

	static function newCompiler(files:Map<String, String>):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.addSourceRoot("stdlib");
		for (path => text in files)
			compiler.update(path, text);
		return compiler;
	}
}
