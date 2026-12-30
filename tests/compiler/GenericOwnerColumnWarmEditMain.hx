using compiler.compilation.BackendArtifact.BackendArtifacts;

import compiler.CompileOptions;
import compiler.Compiler;

/**
 * A specialization of a generic class types every instance method, whether or not the method decides how the class holds its
 * type parameter, and its IR positions name columns. So an edit that only moves a column inside such a method, on the same line,
 * must type the specialization's method again: a kept one has the old positions. `--check-reuse` compares what the warm build
 * kept with a fresh frontend run.
 */
class GenericOwnerColumnWarmEditMain {
	static function main():Void {
		var files = [
			"Box.hx" => box(" ", " ", "1"),
			"Point.hx" => "struct Point { public final a:Int; }",
			"Main.hx" => "function main():Int { var box = new Box<Point>(); box.add(new Point(40)); "
				+ "return box.count(1) + box.seed == 2 && box.later() == 6 ? 42 : 1; }"
		];
		var compiler = newCompiler(files, true);
		compiler.compile("Main");
		var steps = [
			{label: "a column moved in a method", text: box("   ", " ", "1")},
			{label: "a column moved in a field initializer", text: box("   ", "   ", "1")},
			{label: "text earlier in the file grew on its own line", text: box("   ", "   ", "1000")}
		];
		for (step in steps) {
			files.set("Box.hx", step.text);
			compiler.update("Box.hx", step.text);
			var warm = compiler.compile("Main").artifact.hashLink().hashLinkBytes().toBytes(),
				fresh = newCompiler(files, false).compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
			if (warm.compare(fresh) != 0)
				throw 'the warm module differs from a fresh one: ${step.label}';
		}
		println("PASS: a column-only edit types a generic class's specialized members again");
	}

	/**
	 * `count` and `later` do not mention `T`, so they decide nothing about how `Box` holds it. `later` is after `count`, whose
	 * text moves it, and holds what the compiler names by where it is written.
	 */
	static function box(method:String, initializer:String, constant:String):String
		return "enum Kind { One; Two(value:Int); }\n" + "class Box<T> {\n" + "\tvar items:Array<T> = [];\n"
			+ '\tpublic var seed:Int =${initializer}Box.one();\n' + "\tpublic function new() {}\n"
			+ "\tpublic function add(item:T):Void items.push(item);\n" + "\tpublic function count(extra:Int):Int {\n"
			+ '\t\treturn${method}items.length + extra - ${constant} + ${constant} - 1;\n' + "\t}\n"
			+ "\tpublic function later():Int {\n" + "\t\tvar values = [2, 1];\n" + "\t\tvalues.sort((a, b) -> a - b);\n"
			+ "\t\tvar make:Int->Kind = Kind.Two;\n" + "\t\tvar pair = {left: values[0], right: values[1]};\n"
			+ "\t\tvar sum = switch pair { case {left: 1, right: r}: r; default: 0; };\n"
			+ "\t\tvar name = runtime.EnumOf.enumConstructor(make(1));\n"
			+ "\t\tvar index = runtime.EnumOf.enumIndex(make(sum));\n"
			+ "\t\treturn name.byteLength() + index + sum;\n" + "\t}\n" + "\tstatic function one():Int return 1;\n"
			+ "}\n";

	static function newCompiler(files:Map<String, String>, check:Bool):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.options = new CompileOptions({checkReuse: check});
		compiler.addSourceRoot("stdlib");
		for (file => text in files)
			compiler.update(file, text);
		return compiler;
	}
}
