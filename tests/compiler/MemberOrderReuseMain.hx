import compiler.CompileOptions;
import compiler.Compiler;
import haxe.io.Bytes;

using compiler.compilation.BackendArtifact.BackendArtifacts;

/**
 * The order a class declares its members in is part of the program, as its runtime descriptor and its object table list them in
 * it: an edit that only moves members makes the program a fresh build makes.
 */
class MemberOrderReuseMain {
	static inline final USER =
		"import Holder; import std.Class; function main():Int { var held:Class<Holder> = Holder; "
		+ "var shape:Shape = new Holder(); return held.classFields().join(\",\").byteLength() + held.instanceFields().length "
		+ "+ Holder.a() + shape.x() + shape.y(); }";

	static function main():Void {
		var a = "public static function a():Int return 1;",
			b = "static function b():Int return 2;",
			f = "public static var f:Int = 3;",
			x = "public function x():Int return 1;",
			y = "public function y():Int return 2;",
			p = "var p:Int = 4;",
			q = "var q:Int = 5;",
			shapeX = "function x():Int;",
			shapeY = "function y():Int;";
		var written = holder([shapeX, shapeY], [a, b, f, x, y, p, q]);
		moves("static methods", written, holder([shapeX, shapeY], [b, a, f, x, y, p, q]));
		moves("a static field before a static method", written, holder([shapeX, shapeY], [f, a, b, x, y, p, q]));
		moves("methods", written, holder([shapeX, shapeY], [a, b, f, y, x, p, q]));
		moves("fields", written, holder([shapeX, shapeY], [a, b, f, x, y, q, p]));
		moves("interface methods", written, holder([shapeY, shapeX], [a, b, f, x, y, p, q]));
		Sys.println("PASS: an edit that moves a class's members makes the program a fresh build makes");
	}

	static function holder(shape:Array<String>, members:Array<String>):String
		return "interface Shape { " + shape.join(" ") + " } class Holder implements Shape { public function new() {} "
			+ members.join(" ") + " }";

	static function moves(what:String, before:String, after:String):Void {
		var fresh = build(session(after, false));
		for (check in [false, true]) {
			var warm = session(before, check);
			build(warm);
			warm.update("Holder.hx", after);
			if (build(warm).compare(fresh) != 0)
				throw 'Moving $what: the warm build differs from a fresh one';
		}
	}

	static function session(text:String, check:Bool):Compiler {
		var made = new Compiler("stdlib");
		made.livePatching = false;
		made.options = new CompileOptions({checkReuse: check});
		made.update("Holder.hx", text);
		made.update("Main.hx", USER);
		return made;
	}

	static function build(compiler:Compiler):Bytes
		return compiler.compile("Main", null, false).artifact.hashLink().hashLinkBytes().toBytes();
}
