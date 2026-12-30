using compiler.compilation.BackendArtifact.BackendArtifacts;

import compiler.CompileOptions;
import compiler.Compiler;
import platform.HostFiles;
import platform.ProcessStatus;
import std.process.Environment;

/**
 * An enum's text helper asks for the helpers of the enums it holds while it is made (`EnumTextGenerator`), not from the code
 * that prints. A warm build that keeps the outer helper keeps the inner one with it: after the printing module is edited,
 * after nothing prints the inner enum directly any more, after either enum changes, and after an edit moves an enum's declaration
 * in its file, the warm module is the fresh one's and prints the same text, in a build as it is and in one checking its reuse.
 */
class EnumTextWarmEditMain {
	static function main():Void {
		var temp = Environment.variable("TMPDIR");
		if (temp == null || temp == "")
			temp = "out";
		for (check in [false, true])
			for (inlining in [false, true])
				edits(check, inlining, temp + "/enum-text-warm-edit.hl");
		println("PASS: a warm build keeps the text helper of an enum another enum's helper prints");
	}

	static function edits(check:Bool, inlining:Bool, path:String):Void {
		var files = [
			"Color.hx" => "enum Color { Red; Green; }",
			"Shape.hx" => "enum Shape { Named(name:String, color:Color); Nested(inner:Shape); }",
			"Show.hx" => "class Show { public static function shape(s:Shape):String return '$s'; "
				+ "public static function color(c:Color):String return '$c'; }",
			"Main.hx"
				=> expect("Show.shape(Nested(Named('x', Red))) == 'Nested(Named(x,Red))' && Show.color(Green) == 'Green'")
		];
		var compiler = newCompiler(files, check, inlining);
		var steps:Array<{label:String, changes:Map<String, String>}> = [{label: "cold", changes: []},
			{
				label: "printing module edited",
				changes: [
					"Show.hx" => "class Show { public static function shape(s:Shape):String return '<$s>'; "
						+ "public static function color(c:Color):String return '$c'; }",
					"Main.hx"
						=> expect("Show.shape(Nested(Named('x', Red))) == '<Nested(Named(x,Red))>' && Show.color(Green) == 'Green'")
				]
			},
			{
				label: "inner enum no longer printed directly",
				changes: [
					"Show.hx" => "class Show { public static function shape(s:Shape):String return '[$s]'; }",
					"Main.hx" => expect("Show.shape(Nested(Named('y', Green))) == '[Nested(Named(y,Green))]'")
				]
			},
			{
				label: "outer enum edited",
				changes: [
					"Shape.hx"
						=> "enum Shape { Named(name:String, color:Color); Nested(inner:Shape); Pair(a:Color, b:Color); }",
					"Main.hx" => expect("Show.shape(Nested(Pair(Red, Green))) == '[Nested(Pair(Red,Green))]'")
				]
			},
			{
				label: "inner enum edited",
				changes: [
					"Color.hx" => "enum Color { Red; Green; Blue(level:Int); }",
					"Main.hx" => expect("Show.shape(Pair(Blue(3), Green)) == '[Pair(Blue(3),Green)]'")
				]
			},
			{
		// Neither the enum nor any printer changes, but the helper sits at the enum's declaration, which moved.
		label: "inner enum's file edited before it",
			changes: ["Color.hx" => "typedef Level = Int; enum Color { Red; Green; Blue(level:Int); }"]}];
		for (step in steps) {
			for (file => text in step.changes) {
				files.set(file, text);
				compiler.update(file, text);
			}
			var where = '${step.label} (check: $check, inline: $inlining)';
			var warm = compiler.compile("Main").artifact.hashLink().hashLinkBytes().toBytes(),
				fresh = newCompiler(files, false,
					inlining).compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
			if (warm.compare(fresh) != 0)
				throw 'the warm module differs from a fresh one: $where';
			HostFiles.writeBytes(path, warm);
			if (ProcessStatus.run(TestHashLink.vm(), [path]) != 42)
				throw 'the warm module prints the wrong text: $where';
		}
	}

	static function expect(condition:String):String
		return 'function main():Int return $condition ? 42 : 1;';

	static function newCompiler(files:Map<String, String>, check:Bool, inlining:Bool):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.options = new CompileOptions({checkReuse: check, inlining: inlining});
		compiler.addSourceRoot("stdlib");
		for (file => text in files)
			compiler.update(file, text);
		return compiler;
	}
}
