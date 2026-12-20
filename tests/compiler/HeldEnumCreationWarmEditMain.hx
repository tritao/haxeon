using compiler.compilation.BackendArtifact.BackendArtifacts;

import compiler.CompileOptions;
import compiler.Compiler;
import compiler.types.typing.enums.EnumEqualityGenerator;

/**
 * An enum's creator, which makes values of the enum held as a value (`Type.createEnum` on an `Enum<T>`), is typed only in a
 * program whose code calls the native that makes them, which asks for the creators of all the program's enums
 * (`EnumEqualityGenerator.requestCreators`); naming an enum as a value, putting its values in `Dynamic` or calling `Type`'s
 * functions on the enum named asks for none. A warm build that starts making held values types the creators, one that declares
 * another enum meanwhile types its creator too, and one that stops drops them: the warm module is the fresh one's at each edit,
 * in a build as it is and in one checking its reuse.
 */
class HeldEnumCreationWarmEditMain {
	static function main():Void {
		var temp = Sys.getEnv("TMPDIR");
		if (temp == null || temp == "")
			temp = "out";
		for (check in [false, true])
			edits(check, temp + "/held-enum-creation-warm-edit.hl");
		Sys.println("PASS: a warm build types the enum creators exactly when its code makes values of a held enum");
	}

	static function edits(check:Bool, path:String):Void {
		var holding = expect("Hold.held() != null && '${Hold.boxed()}' == 'Green(3)'"),
			// `Type`'s functions are written out on an enum named where they are called, and have no body to reach.
			naming =
				expect("'${Type.createEnum(Color, \"Green\", [4])}' == 'Green(4)' && Type.allEnums(Color).length == 2 "
				+ "&& Type.enumIndex(Type.createEnumIndex(Color, 2)) == 2 && '${Hold.boxed()}' == 'Green(3)'"),
			making =
				expect("'${Type.createEnum(Hold.held(), \"Green\", [4])}' == 'Green(4)' && '${Hold.boxed()}' == 'Green(3)'");
		var files = [
			"Color.hx" => "enum Color { Red; Green(level:Int); Blue; }",
			"Hold.hx" => "class Hold { public static function held():Enum<Color> return Color; "
				+ "public static function boxed():Dynamic return Color.Green(3); }",
			"Main.hx" => holding
		];
		var compiler = newCompiler(files, check);
		var steps:Array<{label:String, changes:Map<String, String>, creators:Bool}> = [
			{label: "cold, holding the enum only", changes: [], creators: false},
			{label: "making values of the enum named", changes: ["Main.hx" => naming], creators: false},
			{label: "making a value of the held enum", changes: ["Main.hx" => making], creators: true},
			{
				label: "the held enum's declaration edited",
				changes: ["Color.hx" => "enum Color { Red; Green(level:Int); Blue; Pink; }"],
				creators: true
			},
			{
				label: "another enum declared and made",
				changes: [
					"Shape.hx" => "enum Shape { Dot; Circle(radius:Float); }",
					"Main.hx"
						=> expect("'${Type.createEnumIndex(Hold.shapes(), 1, [1.5])}' == 'Circle(1.5)' && '${Hold.boxed()}' == 'Green(3)'"),
					"Hold.hx" => "class Hold { public static function held():Enum<Color> return Color; "
						+ "public static function shapes():Enum<Shape> return Shape; "
						+ "public static function boxed():Dynamic return Color.Green(3); }"
				],
				creators: true
			},
			{label: "no longer making values", changes: ["Main.hx" => holding], creators: false}
		];
		for (step in steps) {
			for (file => text in step.changes) {
				files.set(file, text);
				compiler.update(file, text);
			}
			var where = '${step.label} (check: $check)';
			var result = compiler.compile("Main"), freshResult = newCompiler(files, false).compile("Main");
			if (typedCreators(freshResult.retyped) != step.creators)
				throw 'a fresh build ${step.creators ? "has no" : "types an"} enum creator: $where';
			var warm = result.artifact.hashLink().hashLinkBytes().flatten(),
				fresh = freshResult.artifact.hashLink().hashLinkBytes().flatten();
			if (warm.compare(fresh) != 0)
				throw 'the warm module differs from a fresh one: $where';
			sys.io.File.saveBytes(path, warm);
			if (Sys.command(TestHashLink.vm(), [path]) != 42)
				throw 'the warm module makes the wrong values: $where';
		}
	}

	static function typedCreators(typed:Array<String>):Bool {
		for (name in typed)
			if (StringTools.startsWith(name, EnumEqualityGenerator.CREATE_PREFIX))
				return true;
		return false;
	}

	static function expect(condition:String):String
		return 'function main():Int return $condition ? 42 : 1;';

	static function newCompiler(files:Map<String, String>, check:Bool):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.options = new CompileOptions({checkReuse: check, compatHaxe: true});
		compiler.addSourceRoot("stdlib");
		for (file => text in files)
			compiler.update(file, text);
		return compiler;
	}
}
