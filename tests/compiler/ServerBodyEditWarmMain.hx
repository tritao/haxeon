using compiler.compilation.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.NullSafetyRule;
import compiler.core.OverlayMap;
import compiler.query.NarrowColumn;
import compiler.query.QueryStore.StoredQueries;
import compiler.types.NativeTypeDescriptorCodec;
import runtime.NumberText;
import runtime.ValueText;

/**
 * One warm edit after another in a session gives the bytes of a fresh build of the same sources. A body edit keeps what the
 * session knows of the functions it does not change (the on-demand assembly's functions, the values of the whole-program steps);
 * the edits after it change which functions are reached, a signature, what a closure and a generic call make, the names
 * modules see, fail to compile, and go back. Under `--check-reuse` each kept answer is also compared with one made anew.
 *
 * A second program puts what the warm paths keep in one session: generic specializations, struct equality helpers, interface
 * dispatch, the doc comments a JSON Schema copies and the anchors of source snapshots, across failed builds, an editor analysis
 * that parses closed modules as headers, and restarts from the query store.
 */
class ServerBodyEditWarmMain {
	static final MAIN =
		"class Main { static function main():Int { var total = 0; for (i in 0...3) total += Work.run(i) + Other.run(i) + Reader.run(i); return total; } }";

	/** Reads what `Shapes` infers from its bodies and initializers, and compares its structures. */
	static final READER =
		"class Reader { public static function run(seed:Int):Int { var held = new Shapes(); var cell = new Cell(seed, 1); var same = cell == new Cell(1, 1) ? 1 : 0; return ('' + Shapes.pick() + held.tag + Shapes.first + held.twice()).byteLength() + same; } }";

	static final INFERRED_SHAPES =
		"class Shapes { public static var first = 3; public var tag = 4; public function new() {} public static function pick() return 7; public function twice() return tag; }";

	static final CELL = "struct Cell implements Equatable { public final row:Int; public final column:Int; }";

	static final OTHER =
		"class Other { public static function run(seed:Int):Int { var box = new Box<String>('s' + seed); var f = (x:Int) -> x + seed; return f(box.get().byteLength()); } }";

	static final BOX =
		"class Box<T> { final value:T; public function new(value:T) this.value = value; public function get():T return value; }";

	static final SPARE = "class Spare { public static function twice(x:Int):Int return x * 2; }";

	static function work(body:String):String
		return "class Work { public static function run(seed:Int):Int {\n" + body + "\n} }";

	static final PLAIN = work("var k = 15;\nreturn seed + k;");

	static final EDITS:Array<{name:String, file:String, text:String}> = [
		{name: "a constant", file: "Work.hx", text: work("var k = 16;\nreturn seed + k;")},
		{name: "the constant again", file: "Work.hx", text: work("var k = 17;\nreturn seed + k;")},
		{name: "a line more", file: "Work.hx", text: work("var k = 17;\n\nreturn seed + k;")},
		{
			name: "a closure",
			file: "Work.hx",
			text: work("var k = 17;\nvar add = (x:Int) -> x + k + seed;\nreturn add(seed);")
		},
		{name: "a generic call", file: "Work.hx", text: work("return new Box<Int>(seed).get() + 1;")},
		{name: "a function reached anew", file: "Work.hx", text: work("return Spare.twice(seed);")},
		{name: "it is no longer reached", file: "Work.hx", text: work("var k = 3;\nreturn seed + k;")},
		{name: "the program as it was", file: "Work.hx", text: PLAIN},
		{
			name: "a body of another module",
			file: "Other.hx",
			text: OTHER.replace("f(box.get().byteLength())", "f(box.get().byteLength()) + 1")
		},
		{name: "a body of the first again", file: "Work.hx", text: work("var k = 18;\nreturn seed + k;")},
		{name: "a parameter more", file: "Work.hx", text: PLAIN.replace("seed:Int", "seed:Int, step:Int = 2")},
		{
			name: "and its body",
			file: "Work.hx",
			text: work("return seed + step;").replace("seed:Int", "seed:Int, step:Int = 4")
		},
		{name: "the signature taken back", file: "Work.hx", text: PLAIN},
		{
			name: "a generic body",
			file: "Box.hx",
			text: BOX.replace("return value;", "{ var held = value;\n\nreturn held; }")
		},
		// The names every module sees change, then are kept again by the body edit after it.
		{
			name: "a type more",
			file: "Spare.hx",
			text: SPARE + "\nclass Extra { public static function one():Int return 1; }"
		},
		{name: "it is used", file: "Work.hx", text: work("return seed + Spare.twice(1);")},
		{name: "a body under the new names", file: "Work.hx", text: work("return seed + Spare.twice(2);")},
		// A build that fails leaves what the session kept of the last one as it was.
		{name: BROKEN, file: "Work.hx", text: work("return seed + missing;")},
		{name: "a body after the failure", file: "Work.hx", text: work("\n\nreturn seed + Spare.twice(3);")},
		{name: "a file whose code is all gone", file: "Work.hx", text: work("return seed;")},
		{name: "everything as at the start", file: "Work.hx", text: PLAIN},
		// What a body or an initializer infers changes, which the module that reads it is typed again for.
		{
			name: "an inferred return type",
			file: "Shapes.hx",
			text: INFERRED_SHAPES.replace("return 7;", "return 7.25;")
		},
		{name: "an inferred field type", file: "Shapes.hx", text: INFERRED_SHAPES.replace("tag = 4", "tag = 'four'")},
		{
			name: "an inferred static type",
			file: "Shapes.hx",
			text: INFERRED_SHAPES.replace("first = 3", "first = 'three'")
		},
		// The generated equality of `Cell` is placed at its declaration, which moves.
		{name: "a structure that moves", file: "Cell.hx", text: "\n\n" + CELL},
		{
			name: "a body beside the moved structure",
			file: "Reader.hx",
			text: READER.replace("new Cell(1, 1)", "new Cell(2, 1)")
		},
		{
			name: "a field more",
			file: "Shapes.hx",
			text: INFERRED_SHAPES.replace("public var tag", "public var other = 0; public var tag")
		},
		{name: "the shapes as they were", file: "Shapes.hx", text: INFERRED_SHAPES}
	];

	static inline final BROKEN = "an edit that does not compile";

	static inline final IDENTITY = "warm interaction matrix";

	/** A struct with documented fields and its own equality, and enough documented types for the comments to be indexed. */
	static function model():String {
		var text =
			"/** Where a robot stands. */\nstruct Point implements Equatable {\n\t/** Metres east. */\n\tpublic final x:Int;\n"
			+ "\t/** Metres north. */\n\tpublic final y:Int;\n\tpublic function new(x:Int, y:Int) { this.x = x; this.y = y; }\n}\n",
			fields = "",
			values:Array<String> = [];
		for (index in 0...10) {
			text +=
				'/** Tag number $index. */\nstruct Tag$index implements Equatable { public final n:Int; public function new(n:Int) this.n = n; }\n';
			fields += '\t/** The tag $index. */\n\tpublic final tag$index:Tag$index;\n';
			values.push('tag$index = new Tag$index($index);');
		}
		return text + "/** What a robot reports. */\nstruct Reading implements Equatable {\n\t/** Where it was. */\n"
			+ "\tpublic final at:Point;\n\t/** What it saw. */\n\tpublic final label:Null<String>;\n" + fields
			+ "\tpublic function new(at:Point, label:Null<String>) { this.at = at; this.label = label; "
			+ values.join(" ") + " }\n}\n";
	}

	static final HOLDER = "class Holder<T> {\n\tfinal value:T;\n\tpublic function new(value:T) this.value = value;\n"
		+ "\tpublic function get():T { return value; }\n}";

	static final SHAPES =
		"interface Measured { function measure():Int; }\n" + "class Square implements Measured {\n\tfinal side:Int;\n"
		+ "\tpublic function new(side:Int) this.side = side;\n\tpublic function measure():Int { return side * side; }\n}";

	static final CHECKS =
		"import Model.Point;\nimport Model.Reading;\nclass Checks {\n\tpublic static function same(n:Int):Int {\n"
		+ "\t\tvar left = new Reading(new Point(n, 2), 'a'), right = new Reading(new Point(n, 2), 'a');\n"
		+ "\t\treturn left == right ? 1 : 0;\n\t}\n}";

	static final SCHEMA = "import std.wire.JsonSchema;\nimport Model.Reading;\nclass Schema {\n"
		+ "\tpublic static function size():Int { return JsonSchema.of<Reading>().toString().byteLength(); }\n}";

	static final RUNNER = "import Model.Point;\nimport Shapes.Measured;\nimport Shapes.Square;\nclass Runner {\n"
		+ "\tpublic static function run(seed:Int):Int {\n\t\tvar shape:Measured = new Square(seed);\n"
		+ "\t\tvar held = new Holder<Int>(shape.measure());\n\t\tvar name = new Holder<String>('s' + seed);\n"
		+ "\t\treturn held.get() + name.get().byteLength() + Checks.same(seed) + Schema.size();\n\t}\n}";

	static final ENTRY =
		"class Main { static function main():Int { var total = 0; for (i in 0...3) total += Runner.run(i); return total; } }";

	static function main():Void {
		columns();
		var failures:Array<String> = [];
		for (check in [false, true]) {
			var files = [
				"Main.hx" => MAIN,
				"Work.hx" => PLAIN,
				"Other.hx" => OTHER,
				"Box.hx" => BOX,
				"Spare.hx" => SPARE,
				"Reader.hx" => READER,
				"Shapes.hx" => INFERRED_SHAPES,
				"Cell.hx" => CELL
			],
				session = compilerOf(files, check);
			session.compile("Main");
			for (edit in EDITS) {
				var label = edit.name + (check ? ", checked" : "");
				if (edit.name == BROKEN) {
					session.update(edit.file, edit.text);
					var failed = false;
					try
						session.compile("Main")
					catch (error:Dynamic)
						failed = true;
					if (!failed)
						failures.push('$label: compiled');
					continue;
				}
				try {
					files.set(edit.file, edit.text);
					session.update(edit.file, edit.text);
					var expected = compilerOf(files,
						false).compile("Main").artifact.hashLink().hashLinkBytes().toBytes(),
						warm = session.compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
					if (warm.compare(expected) != 0)
						failures.push('$label: the warm module differs from a fresh one');
				} catch (error:Dynamic)
					failures.push('$label: $error');
			}
		}
		for (check in [false, true]) {
			interactions(check, failures);
			buildsAfterAnalysis(check, failures);
			keepsHelpersAfterAnalysis(check, failures);
			keepsPurityAfterAnalysis(check, failures);
			keepsLibraryReachAfterAnalysis(check, failures);
			manyBodyEdits(check, failures);
			keptHeaders(check, failures);
		}
		if (failures.length > 0)
			throw failures.join("\n");
		println("OK");
	}

	/**
	 * More distinct body edits than a program's signature tables take over their shared base (`OverlayMap.MAX_DELTA`), so that
	 * they are folded into a new one on the way, with a build that fails over such a change and edits taken back. The entry
	 * module's generic types are what retention keeps while the same module is typed again and again, which one of its edits
	 * adds to and takes from. The program of the first build keeps its own tables throughout.
	 */
	static function manyBodyEdits(check:Bool, failures:Array<String>):Void {
		var count = OverlayMap.MAX_DELTA + 6,
			bodies = [for (index in 0...count) 'return seed + $index;'],
			extra = "";
		// A module each: an edit types its module's functions again, so it changes one entry of the tables.
		function many(index:Int):String
			return 'class Many$index { public static function f(seed:Int):Int { ${bodies[index]} } }';
		function user():String
			return "class User { public static function run(seed:Int):Int { var box = new Box<String>('a'); " + extra
				+ "return box.get().byteLength() + seed; } }";
		var calls = [for (index in 0...count) 'total += Many$index.f(1);'].join(" "),
			files = [
				"Main.hx" => "class Main { static function main():Int { var total = User.run(1) + Keeper.run(); "
					+ calls
					+ " return total; } }",
				"User.hx" => user(),
				"Keeper.hx" => "class Keeper { public static function run():Int return new Box<Int>(2).get(); }",
				"Box.hx" => BOX
			];
		for (index in 0...count)
			files.set('Many$index.hx', many(index));
		var session = compilerOf(files, check);

		function label(name:String):String
			return 'many edits, $name' + (check ? ", checked" : "");

		function change(path:String, text:String):Void {
			files.set(path, text);
			session.update(path, text);
		}

		function edit(index:Int, body:String):Void {
			bodies[index] = body;
			change('Many$index.hx', many(index));
		}

		// The session's build, compared with a fresh compiler's when `compare`.
		function build(name:String, compare:Bool):Void {
			try {
				var warm = session.compile("Main");
				if (compare && bytes(warm).compare(bytes(compilerOf(files, false).compile("Main"))) != 0)
					failures.push(label(name) + ": the warm module differs from a fresh one");
			} catch (error:Dynamic)
				failures.push(label(name) + ": " + ValueText.of(error));
		}

		build("the first build", true);
		var first = session.state.semanticProgram;
		if (first == null) {
			failures.push(label("the first build") + ": no program");
			return;
		}
		var original = first.signatures.get("Many0.f"), layered = false, folded = false;
		for (index in 0...count) {
			edit(index, 'return seed + ${index + 100};');
			// Every build where the tables are folded, and some on either side.
			build('body $index',
				index % 8 == 0 || (index >= OverlayMap.MAX_DELTA - 2 && index <= OverlayMap.MAX_DELTA + 2));
			var current = session.state.semanticProgram;
			if (current != null) {
				if (current.signatures.delta != null)
					layered = true;
				else if (layered)
					folded = true;
			}
		}
		if (!layered || !folded)
			failures.push(label("the body edits") + ": the signature tables were not layered and folded");

		edit(1, "return missing;");
		var failed = false;
		try
			session.compile("Main")
		catch (error:Dynamic)
			failed = true;
		if (!failed)
			failures.push(label("an unknown name") + ": compiled");
		edit(1, "return seed * 3;");
		build("fixed after the failure", true);
		edit(1, "return seed + 101;");
		build("a body taken back", true);
		for (index in 0...count)
			edit(index, 'return seed + $index;');
		build("every body taken back", true);

		for (step in [
			{name: "a specialization more", extra: "var more = new Box<Float>(1.5); "},
			{name: "the module typed again", extra: "var more = new Box<Float>(2.5); "},
			{name: "the specialization another module keeps", extra: "var more = new Box<Int>(3); "},
			{name: "it is gone", extra: ""},
			{name: "a specialization again", extra: "var more = new Box<Bool>(true); "},
			{name: "and gone again", extra: ""}
		]) {
			extra = step.extra;
			change("User.hx", user());
			build(step.name, true);
		}

		if (first.signatures.get("Many0.f") != original || first.signatures.delta != null)
			failures.push(label("the first program") + ": its signature table changed");
	}

	/**
	 * Body edits one after another in one class and then another: each finds what it types again from what the last build kept
	 * of the declarations (`WarmLineage`), without reading every class. The classes have a specialized base and fields whose
	 * types are left out, and the struct's descriptor copies the doc comment of an enum beside an edited body.
	 */
	static function keptHeaders(check:Bool, failures:Array<String>):Void {
		function modes(doc:String, value:Int)
			return '/** $doc */\nenum Mode { Slow; Fast; }\nclass Modes { public static function pick():Int return $value; }';
		function sub(body:String, extra:String)
			return 'class Sub extends Base<Int> { var seen = 0; public function new() { super(3); } $extra'
				+ 'public function run(seed:Int):Int { $body } }';
		function plain(body:String)
			return 'class Plain { public static var total = 5; var held = "x"; public function new() {} public function run(seed:Int):Int { $body } }';
		var files = [
			"Main.hx" => "class Main { static function main():Int { var config = typeInfo<Config>().hash.byteLength(); "
				+ "return new Sub().run(1) + new Plain().run(2) + Modes.pick() + config; } }",
			"Base.hx" => "class Base<T> { public final value:T; public function new(value:T) this.value = value; }",
			"Sub.hx" => sub("seen++; return value + seed + seen;", ""),
			"Plain.hx" => plain("return seed + total + held.byteLength();"),
			"Modes.hx" => modes("How fast.", 1),
			"Config.hx" => "struct Config { /** How many. */ public var count:Int; public var mode:Mode; "
				+ "public function new() { count = 1; mode = Mode.Slow; } }"
		];
		// `Mode` is declared in the module `Modes`.
		files.set("Config.hx", "import Modes.Mode;\n" + files.get("Config.hx"));
		var session = compilerOf(files, check);

		function build(name:String):Void {
			var label = 'kept headers, $name' + (check ? ", checked" : "");
			try {
				var fresh = compilerOf(files, false),
					expected = bytes(fresh.compile("Main")),
					warm = bytes(session.compile("Main"));
				if (warm.compare(expected) != 0)
					failures.push(label + ": the warm module differs from a fresh one");
				var kept = session.lastTypedProgram, made = fresh.lastTypedProgram;
				if (kept == null || made == null)
					failures.push(label + ": no typed program");
				else if (NativeTypeDescriptorCodec.toJson(kept.nativeTypeDescriptors)
					!= NativeTypeDescriptorCodec.toJson(made.nativeTypeDescriptors))
					failures.push(label + ": the native type descriptors differ from a fresh build's");
			} catch (error:Dynamic)
				failures.push(label + ": " + ValueText.of(error));
		}

		function change(name:String, path:String, text:String):Void {
			files.set(path, text);
			session.update(path, text);
			build(name);
		}

		build("the first build");
		change("a body", "Sub.hx", sub("seen++; return value + seed + seen + 1;", ""));
		change("the same class again", "Sub.hx", sub("seen++; return value + seed + seen + 2;", ""));
		change("another class", "Plain.hx", plain("return seed + total + held.byteLength() + 1;"));
		change("the first class after it", "Sub.hx", sub("seen++;\n\nreturn value + seed + seen + 3;", ""));
		change("a body beside an enum", "Modes.hx", modes("How fast.", 2));
		change("the enum's doc comment", "Modes.hx", modes("How quickly.", 3));
		files.set("Sub.hx", sub("return missing;", ""));
		session.update("Sub.hx", files.get("Sub.hx"));
		var failed = false;
		try
			session.compile("Main")
		catch (error:Dynamic)
			failed = true;
		if (!failed)
			failures.push("kept headers, an unknown name: compiled");
		change("a body after the failure", "Sub.hx", sub("return value + seed;", ""));
		change("a method more", "Sub.hx",
			sub("return value + seed + twice();", "function twice():Int return seen * 2; "));
		change("a body after the new method", "Plain.hx", plain("return seed + total;"));
		change("its body", "Sub.hx", sub("return value + twice();", "function twice():Int return seen * 2; "));
		change("an inferred field's type", "Plain.hx",
			plain("return seed + total.byteLength();").replace("total = 5", 'total = "five"'));
		change("everything as at the start", "Plain.hx", plain("return seed + total + held.byteLength();"));
	}

	static function interactions(check:Bool, failures:Array<String>):Void {
		var files = [
			"Main.hx" => ENTRY,
			"Model.hx" => model(),
			"Holder.hx" => HOLDER,
			"Shapes.hx" => SHAPES,
			"Checks.hx" => CHECKS,
			"Schema.hx" => SCHEMA,
			"Runner.hx" => RUNNER
		],
			session = compilerOf(files, check);

		function label(name:String):String
			return 'interactions, $name' + (check ? ", checked" : "");

		function change(path:String, from:String, to:String):Void {
			var text = files.get(path);
			if (text == null || !text.contains(from))
				throw label('$path does not contain "$from"');
			var next = text.replace(from, to);
			files.set(path, next);
			session.update(path, next);
		}

		// The session's build of `files`, which must have a fresh compiler's bytes; null when either build fails.
		function build(name:String):Null<compiler.Compiler.CompileResult> {
			try {
				var expected = compilerOf(files, false).compile("Main"), warm = session.compile("Main");
				if (bytes(warm).compare(bytes(expected)) != 0)
					failures.push(label(name) + ": the warm module differs from a fresh one");
				return warm;
			} catch (error:Dynamic) {
				failures.push(label(name) + ": " + ValueText.of(error));
				return null;
			}
		}

		function fails(name:String):Void {
			var failed = false;
			try
				session.compile("Main")
			catch (error:Dynamic)
				failed = true;
			if (!failed)
				failures.push(label(name) + ": compiled");
		}

		// A build of an edit that must reach the output, so that the step tests what it names.
		function reaches(name:String,
				previous:Null<compiler.Compiler.CompileResult>):Null<compiler.Compiler.CompileResult> {
			var next = build(name);
			if (previous != null && next != null && bytes(previous).compare(bytes(next)) == 0)
				failures.push(label(name) + ": the edit left the module as it was");
			return next;
		}

		var last = build("the first build");

		// 1. Lines move above the structures and their equality helpers, then a comment changes alone.
		change("Model.hx", "/** Where a robot stands. */\n", "\n\n/** Where a robot stands. */\n");
		change("Checks.hx", "return left == right", "\n\t\treturn left == right");
		change("Runner.hx", "var held", "\n\t\tvar held");
		last = reaches("lines above the structures", last);
		change("Model.hx", "Metres east.", "Metres west, by the door.");
		last = reaches("a field's comment alone", last);
		change("Model.hx", "Tag number 9.", "The last tag, described at more length.");
		change("Schema.hx", "return JsonSchema", "var more = 1;\n\t\treturn more + JsonSchema");
		last = reaches("a comment and the body that reads it", last);

		// 2. A generic body, with specializations, equality helpers and interface calls that come and go.
		change("Holder.hx", "{ return value; }", "{\n\t\tvar kept = value;\n\t\treturn kept;\n\t}");
		last = reaches("a generic body", last);
		change("Runner.hx", "return held.get()",
			"var spot = new Holder<Point>(new Point(seed, 1));\n\t\tvar other:Measured = new Square(spot.get().x);\n"
			+ "\t\treturn (spot.get() == new Point(seed, 1) ? other.measure() : 0) + held.get()");
		last = reaches("a new specialization, equality and interface call", last);
		change("Shapes.hx", "return side * side;", "var area = side * side;\n\t\treturn area;");
		change("Holder.hx", "return kept;", "\n\t\treturn kept;");
		last = reaches("an implementation and the generic body together", last);

		// 3. Builds that fail, each with a good edit beside the bad one, which the next build must still take.
		change("Shapes.hx", "return area;", "return area + 1;");
		change("Holder.hx", "var kept = value;", "var kept:Int = missing;");
		fails("a generic body that does not type");
		change("Model.hx", "Metres north.", "Metres south.");
		change("Checks.hx", "left == right", "left == ");
		fails("a module that does not parse");

		// 4. The errors taken back, then every body back to lines it had before.
		change("Holder.hx", "var kept:Int = missing;", "var kept = value;");
		change("Checks.hx", "left == ", "left != right");
		last = reaches("the failures fixed", last);
		change("Checks.hx", "left != right", "left == right");
		change("Shapes.hx", "return area + 1;", "return area;");
		change("Holder.hx", "return kept;", "return value;");
		last = reaches("bodies taken back", last);

		// 5. An editor analysis parses closed modules as headers; the full build after it reads their bodies again.
		function analyzes(name:String, headers:Array<String>):Void {
			try
				session.analyze("Main", null, {
					tolerateUnresolved: true,
					indexedBodyModules: ["Main" => true],
					bodyLoading: HeaderOnlyImports
				})
			catch (error:Dynamic)
				failures.push(label(name) + ": " + ValueText.of(error));
			for (module in headers) {
				var state = session.modules.get(module);
				if (state == null || !state.headerOnly)
					failures.push(label(name) + ': $module was not left a header');
			}
		}
		change("Shapes.hx", "var area = side * side;", "var area = side * side + 1;");
		change("Holder.hx", "return value;", "var again = kept;\n\t\treturn again;");
		change("Model.hx", "Metres south.", "Metres north again.");
		change("Schema.hx", "var more = 1;", "\n\t\tvar more = 2;");
		analyzes("an analysis of closed edits", ["Shapes", "Schema"]);
		last = reaches("the build after the analysis", last);
		change("Checks.hx", "return left == right", "var equal = left == right;\n\t\treturn equal");
		analyzes("an analysis before an entry edit", ["Checks"]);
		change("Main.hx", "var total = 0;", "var total = 1;");
		last = reaches("an entry edit over the headers", last);
		change("Runner.hx", "seed:Int", "seed:Int, step:Int = 1");
		analyzes("an analysis of a new signature", []);
		change("Runner.hx", "new Square(seed)", "new Square(seed + step)");
		last = reaches("a signature and body after analysis", last);

		// 6. A session restarted from the store goes on editing, as does one restarted from that one's second segment.
		var segments = [save(session, true)];
		function restarts(name:String):Void {
			session = new Compiler("stdlib", null, null, new StoredQueries(IDENTITY, segments, true));
			configure(session, check);
			for (path => text in files)
				session.update(path, text);
			if (!session.storeLoaded)
				failures.push(label(name) + ": the store did not load");
			var result = build(name);
			if (result != null && restored(result) == 0)
				failures.push(label(name) + ": no module was restored");
			last = result;
		}
		restarts("an unchanged restart");
		change("Holder.hx", "var again = kept;", "\n\t\tvar again = kept;");
		change("Model.hx", "Metres west, by the door.", "Metres east of the door.");
		last = reaches("a body and comment after a restart", last);
		segments.push(save(session, false));
		restarts("a restart from two segments");
		change("Shapes.hx", "var area = side * side + 1;", "\n\t\tvar area = side * side + 2;");
		change("Checks.hx", "var equal", "\n\t\tvar equal");
		last = reaches("bodies after the second restart", last);
		change("Holder.hx", "return again;", "return missing;");
		fails("a failure after the restart");
		change("Holder.hx", "return missing;", "return value;");
		reaches("fixed after the restart", last);
	}

	/**
	 * A build after an editor's analysis that parsed a closed module as a header rejects what a fresh build rejects: the purity
	 * found over the skipped body is found again over the whole one, and the build keeps none of the declarations of an analysis
	 * that goes on past errors.
	 */
	static function buildsAfterAnalysis(check:Bool, failures:Array<String>):Void {
		var holder = "class Holder { public var item:Null<String>; public function new() this.item = 'a'; }",
			reads = "class Closed { public static function touch(h:Holder):Int { return 0; } }",
			writes = "class Closed { public static function touch(h:Holder):Int { h.item = null; return 0; } }";
		function entry(body:String):String
			return "class Main { static function main():Int { var h = new Holder(); " + body + " } }";
		var valid = entry("var a = Closed.touch(h); return (h.item == null ? 40 : 1) + a;");
		for (broken in [
			{
				name: "a narrowing the edited callee ends",
				body: "if (h.item != null) { Closed.touch(h); return h.item.byteLength(); } return 0;"
			},
			{name: "a type mismatch", body: "var text:String = Closed.touch(h); return 0;"},
			{name: "an unknown name", body: "return Closed.touch(h) + missing;"}
		]) {
			var label = 'after an analysis, ${broken.name}' + (check ? ", checked" : ""),
				files = ["Holder.hx" => holder, "Closed.hx" => reads, "Main.hx" => valid],
				// Null safety is on here, unlike `compilerOf`'s: the narrowing is what it rejects.
				session = new Compiler("stdlib");
			session.options = new CompileOptions({checkReuse: check});
			for (path => text in files)
				session.update(path, text);
			try {
				session.compile("Main");
				files.set("Closed.hx", writes);
				session.update("Closed.hx", writes);
				session.analyze("Main", null, {
					tolerateUnresolved: true,
					indexedBodyModules: ["Main" => true],
					bodyLoading: HeaderOnlyImports
				});
				if (session.modules.get("Closed")?.headerOnly != true)
					failures.push('$label: Closed was not left a header');
				// The build of the valid program first: it is the fresh one's, with the callee's whole body.
				if (broken.name == "a type mismatch"
					&& bytes(session.compile("Main")).compare(bytes(fresh(files).compile("Main"))) != 0)
					failures.push('$label: the valid build differs from a fresh one');
				session.update("Main.hx", entry(broken.body));
			} catch (error:Dynamic) {
				failures.push('$label: ${ValueText.of(error)}');
				continue;
			}
			try {
				session.compile("Main");
				failures.push('$label: compiled');
			} catch (error:compiler.core.Diagnostic.CompileError) {} catch (error:Dynamic)
				failures.push('$label: ${ValueText.of(error)}');
		}
	}

	/**
	 * A library function keeps the shared helper it calls (here `Result.unwrap` of `JsonSchema`'s parse) across an editor's
	 * analysis that leaves the one body reaching it untyped.
	 */
	static function keepsHelpersAfterAnalysis(check:Bool, failures:Array<String>):Void {
		var label = "a library helper after an analysis" + (check ? ", checked" : ""),
			files = [
				"Schema.hx"
					=> "import std.wire.JsonSchema; struct Item { public final n:Int; public function new(n:Int) this.n = n; } "
					+ "class Schema { public static function size():Int { return JsonSchema.of<Item>().toString().byteLength(); } }",
				"Runner.hx" => "class Runner { public static function run(n:Int):Int { return n + Schema.size(); } }",
				"Main.hx" => "class Main { static function main():Int { return Runner.run(1); } }"
			],
			session = compilerOf(files, check);
		try {
			session.compile("Main");
			var edited = "class Runner { public static function run(n:Int):Int { return 1 + n + Schema.size(); } }";
			files.set("Runner.hx", edited);
			session.update("Runner.hx", edited);
			session.analyze("Main", null, {
				tolerateUnresolved: true,
				indexedBodyModules: ["Main" => true],
				bodyLoading: HeaderOnlyImports
			});
			if (bytes(session.compile("Main")).compare(bytes(compilerOf(files, false).compile("Main"))) != 0)
				failures.push('$label: the warm module differs from a fresh one');
		} catch (error:Dynamic)
			failures.push('$label: ${ValueText.of(error)}');
	}

	/**
	 * An unchanged body the analysis parsed as a header keeps no purity found over its placeholder: the signature of a function it
	 * calls changes, so the analysis walks it again, and the build after finds what the whole body does, not that it does nothing.
	 */
	static function keepsPurityAfterAnalysis(check:Bool, failures:Array<String>):Void {
		var label = "purity of a skipped body" + (check ? ", checked" : ""),
			closed = "class Closed { public static function touch(h:Holder):Int { return Closed.clear(h); } ",
			files = [
				"Holder.hx" => "class Holder { public var item:Null<String>; public function new() this.item = 'a'; }",
				"Closed.hx" => closed + "public static function clear(h:Holder):Int { h.item = null; return 0; } }",
				"Main.hx" => "class Main { static function main():Int { var h = new Holder(); "
					+ "var a = Closed.touch(h); return (h.item == null ? 40 : 1) + a; } }"
			],
			session = new Compiler("stdlib");
		session.options = new CompileOptions({checkReuse: check});
		for (path => text in files)
			session.update(path, text);
		try {
			session.compile("Main");
			session.update("Closed.hx",
				closed + "public static function clear(h:Holder, step:Int = 0):Int { h.item = null; return step; } }");
			session.analyze("Main", null, {
				tolerateUnresolved: true,
				indexedBodyModules: ["Main" => true],
				bodyLoading: HeaderOnlyImports
			});
			if (session.modules.get("Closed")?.headerOnly != true)
				failures.push('$label: Closed was not left a header');
			session.update("Main.hx", "class Main { static function main():Int { var h = new Holder(); "
				+ "if (h.item != null) { Closed.touch(h); return h.item.byteLength(); } return 0; } }");
		} catch (error:Dynamic) {
			failures.push('$label: ${ValueText.of(error)}');
			return;
		}
		try {
			session.compile("Main");
			failures.push('$label: compiled');
		} catch (error:compiler.core.Diagnostic.CompileError) {} catch (error:Dynamic)
			failures.push('$label: ${ValueText.of(error)}');
	}

	/**
	 * A library function reached only through a body the analysis parsed as a header stays in the program: the build after the
	 * analysis is a fresh one's, whether the analysis saw that body changed or left as it was.
	 */
	static function keepsLibraryReachAfterAnalysis(check:Bool, failures:Array<String>):Void {
		var lib =
			"class Lib { public static function shallow():Int { return 1; } public static function deep():Int { return 2; } }";
		function closed(called:String, other:Int):String
			return 'class Closed { public static function touch():Int { return Lib.$called(); } '
				+ 'public static function other():Int { return $other; } }';
		function main(value:Int):String
			return 'class Main { static function main():Int { return $value + Closed.touch() + Closed.other(); } }';
		for (change in [
			{name: "a new callee", before: "shallow", after: "deep"},
			{name: "a callee dropped", before: "deep", after: "shallow"},
			{name: "the callee left", before: "deep", after: "deep"}
		]) {
			var label = 'library reach after an analysis, ${change.name}' + (check ? ", checked" : ""),
				session = new Compiler("stdlib"),
				source = closed(change.before, 1),
				entry = main(0);
			configure(session, check);
			function write(target:Compiler):Void {
				target.update("Lib.hx", lib, null, null, true);
				target.update("Closed.hx", source);
				target.update("Main.hx", entry);
			}
			try {
				write(session);
				session.compile("Main");
				for (step in 1...4) {
					source = closed(change.after, step + 1);
					session.update("Closed.hx", source);
					session.analyze("Main", null, {
						tolerateUnresolved: true,
						indexedBodyModules: ["Main" => true],
						bodyLoading: HeaderOnlyImports
					});
					entry = main(step);
					session.update("Main.hx", entry);
					var expected = new Compiler("stdlib");
					configure(expected, false);
					write(expected);
					if (bytes(session.compile("Main")).compare(bytes(expected.compile("Main"))) != 0)
						failures.push('$label, step $step: the warm module differs from a fresh one');
				}
			} catch (error:Dynamic)
				failures.push('$label: ${ValueText.of(error)}');
		}
	}

	static function fresh(files:Map<String, String>):Compiler {
		var compiler = new Compiler("stdlib");
		for (path => text in files)
			compiler.update(path, text);
		return compiler;
	}

	static function bytes(result:compiler.Compiler.CompileResult)
		return result.artifact.hashLink().hashLinkBytes().toBytes();

	static function save(compiler:Compiler, whole:Bool):std.bytes.Bytes {
		compiler.state.storedModules.capture(compiler.state);
		return compiler.state.queries.save(IDENTITY, whole).bytes();
	}

	static function restored(result:compiler.Compiler.CompileResult):Int {
		var report = result.metrics.storedModulesRestored;
		return report == null ? 0 : NumberText.parseIntPrefix(report.split(" ")[0]) ?? 0;
	}

	/** The scans by entry (`NarrowColumn.nextUsedBelow`, `nextUsedSet`) of columns held wide, narrow and in runs. */
	static function columns():Void {
		for (count in [3, 100, 5000])
			for (narrow in [false, true]) {
				var used = new NarrowColumn(), values = new NarrowColumn();
				for (index in 0...count) {
					used.push(index % 3 == 0 ? 0 : 7);
					values.push(index % 5 == 0 ? 0 : 1000 + (index >> 6));
				}
				if (narrow) {
					used.narrow();
					values.narrow();
				}
				for (limit in [0, 1, 1001, 100000]) {
					var below = values.nextUsedBelow(used, limit, 0), set = values.nextUsedSet(used, 0);
					for (index in 0...count) {
						if (used[index] != 0 && values[index] < limit) {
							if (below != index)
								throw 'nextUsedBelow($limit) of $count gives $below for $index';
							below = values.nextUsedBelow(used, limit, index + 1);
						}
						if (used[index] != 0 && values[index] != 0) {
							if (set != index)
								throw 'nextUsedSet of $count gives $set for $index';
							set = values.nextUsedSet(used, index + 1);
						}
					}
					if (below != -1 || set != -1)
						throw 'a scan of $count entries goes past them';
				}
			}
	}

	static function compilerOf(files:Map<String, String>, check:Bool):Compiler {
		var compiler = new Compiler("stdlib");
		configure(compiler, check);
		for (path => text in files)
			compiler.update(path, text);
		return compiler;
	}

	static function configure(compiler:Compiler, check:Bool):Void {
		compiler.options = new CompileOptions({
			checkReuse: check,
			nullSafety: [new NullSafetyRule("", Off)]
		});
		compiler.addSourceRoot("stdlib");
	}
}
