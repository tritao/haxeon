using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.NullSafetyRule;
import platform.HostFiles;
import std.process.Environment;

/**
 * A type named only as a cast's target loads its module, even when nothing else references it and
 * the casting module imports others; a cast to `Dynamic` or a type parameter names no module.
 */
class CastTypeMain {
	static final SHAPE = "package app; class Shape { public function new() {} public function size():Int return 0; }";
	static final CIRCLE =
		"package app; class Circle extends Shape { public function new() super(); override public function size():Int return 42; }";
	static final MEASURE =
		"package app; import app.Shape; class Measure { public static function of(shape:Shape):Int { var circle = (cast shape:Circle); var loose:Dynamic = (cast shape:Dynamic); return circle == null ? same(42) : circle.size() - 1; } static function same<T>(value:T):T return (cast value:T); }";
	static final MAIN = "package app; function main():Int return Measure.of(null);";

	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.options = new CompileOptions({nullSafety: [new NullSafetyRule("", Off)]});
		compiler.update("app/Shape.hx", SHAPE);
		compiler.update("app/Circle.hx", CIRCLE);
		compiler.update("app/Measure.hx", MEASURE);
		compiler.update("app/Main.hx", MAIN);
		var result = compiler.compile("app.Main");
		HostFiles.writeBytes(Environment.arguments()[0], result.artifact.hashLink().hashLinkBytes().toBytes());
	}
}
