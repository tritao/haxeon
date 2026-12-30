using compiler.compilation.BackendArtifact.BackendArtifacts;

import compiler.CompileOptions;
import compiler.Compiler;
import compiler.types.typing.TypeReflection;
import platform.HostFiles;
import platform.ProcessStatus;
import std.process.Environment;

/**
 * A class's creators, which make objects of the class held as a value (`Type.createInstance` and `Type.createEmptyInstance` on
 * a `Class<T>`), are typed only in a program whose code calls the natives that make them, which ask for the creators of all
 * the program's classes (`TypeReflection.requestCreators`); naming a class as a value, or making one named where the call is
 * written, asks for none. A warm build that starts making objects of a held class types the creators, one that edits the
 * held class's constructor or declares another class meanwhile types them again, and one that stops drops them; one that finds
 * a class by its path (`Type.resolveClass`) finds the classes of the modules it loads by then, one only a signature names
 * included. At each edit the warm module is the fresh one's, in a build as it is and in one checking its reuse.
 */
class HeldClassCreationWarmEditMain {
	static function main():Void {
		var temp = Environment.variable("TMPDIR");
		if (temp == null || temp == "")
			temp = "out";
		for (check in [false, true])
			edits(check, temp + "/held-class-creation-warm-edit.hl");
		println("PASS: a warm build types the class creators exactly when its code makes objects of a held class");
	}

	static function edits(check:Bool, path:String):Void {
		var holding = expect("Hold.held() == Point && new Point(2).x == 2"),
			making =
				expect("runtime.ClassOf.createInstance(Hold.held(), [4]).x == 4 && runtime.ClassOf.createEmptyInstance(Hold.held()).x == 0");
		var files = [
			"Point.hx" => "class Point { public var x:Int; public function new(x:Int) this.x = x; }",
			"Hold.hx" => "class Hold { public static function held():Class<Point> return Point; }",
			"Main.hx" => holding
		];
		var compiler = newCompiler(files, check);
		var steps:Array<{label:String, changes:Map<String, String>, creators:Bool}> = [
			{label: "cold, holding the class and making one named", changes: [], creators: false},
			{label: "making an object of the held class", changes: ["Main.hx" => making], creators: true},
			{
				label: "the held class's constructor edited",
				changes: [
					"Point.hx"
						=> "class Point { public var x:Int; public function new(x:Int, ?y:Int) this.x = x + (y ?? 0); }",
					"Main.hx" => expect("runtime.ClassOf.createInstance(Hold.held(), [4, 1]).x == 5")
				],
				creators: true
			},
			{
				label: "another class declared, found by its path and made",
				changes: [
					"Circle.hx"
						=> "class Circle { public var radius:Float; public function new(radius:Float) this.radius = radius; }",
					// The program loads `Circle`'s module through a signature alone: nothing names the class as a value.
					"Hold.hx" => "class Hold { public static function held():Class<Point> return Point; "
						+ "public static function radius(circle:Circle):Float return circle.radius; }",
					"Main.hx" => expect("{ var circles:Null<Class<Dynamic>> = cast runtime.ClassOf.resolve('Circle'); "
						+ "circles != null && Hold.radius(cast runtime.ClassOf.createInstance(circles, [1.5])) == 1.5; }")
				],
				creators: true
			},
			{
				label: "finding classes by path without making objects",
				changes: ["Main.hx"
					=> expect("runtime.ClassOf.resolve('Circle') != null && (cast runtime.ClassOf.resolve('Point') : Class<Point>) == Hold.held()")],
				creators: false
			},
			{
				label: "finding both a class and an enum",
				changes: ["Main.hx" => "class Plugin {} enum Color { Red; } "
					+ expect("runtime.ClassOf.resolve('Plugin') != null && runtime.EnumOf.resolve('Color') != null")],
				creators: false
			},
			{
				label: "renaming a class and an enum without changing the number of paths",
				changes: ["Main.hx" => "class Addon {} enum Shade { Red; } "
					+ expect("runtime.ClassOf.resolve('Addon') != null && runtime.EnumOf.resolve('Shade') != null"
					+ " && runtime.ClassOf.resolve('Plugin') == null && runtime.EnumOf.resolve('Color') == null")],
				creators: false
			},
			{label: "no longer making objects", changes: ["Main.hx" => holding], creators: false}
		];
		for (step in steps) {
			for (file => text in step.changes) {
				files.set(file, text);
				compiler.update(file, text);
			}
			var where = '${step.label} (check: $check)';
			var result = compiler.compile("Main"), freshResult = newCompiler(files, false).compile("Main");
			if (typedCreators(freshResult.retyped) != step.creators)
				throw 'a fresh build ${step.creators ? "has no" : "types a"} class creator: $where';
			var warm = result.artifact.hashLink().hashLinkBytes().toBytes(),
				fresh = freshResult.artifact.hashLink().hashLinkBytes().toBytes();
			if (warm.compare(fresh) != 0)
				throw 'the warm module differs from a fresh one: $where';
			HostFiles.writeBytes(path, warm);
			if (ProcessStatus.run(TestHashLink.vm(), [path]) != 42)
				throw 'the warm module makes the wrong objects: $where';
		}
	}

	static function typedCreators(typed:Array<String>):Bool {
		for (name in typed)
			if (name.startsWith(TypeReflection.CREATE_PREFIX)
				|| name.startsWith(TypeReflection.CREATE_EMPTY_PREFIX))
				return true;
		return false;
	}

	static function expect(condition:String):String
		return 'function main():Int return $condition ? 42 : 1;';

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
