using compiler.compilation.BackendArtifact.BackendArtifacts;

import compiler.CompileOptions;
import compiler.Compiler;
import compiler.abi.PatchPlanner.AbiChange;

/**
 * A warm build after an edit that changes an inferred declaration type gives the bytes of a fresh build of the same sources.
 *
 * An unannotated function's result and an unannotated field's type come from its body or initializer, so an edit there can change
 * the type every reader was typed against, though no annotation changed. The readers live in other modules, which the edit leaves
 * alone: only the compiler's invalidation can find them (step 2.5, `LAZY_DECLARATION_TYPING.md`, "Invalidation").
 */
class InferredTypeWarmEditMain {
	static final libSource =
		"class Lib {
		public static function value() return 1;
		public static function same() return 2;
		public static function annotated():Int return 3;
		public static function scale() return 2;
		public static function count() return 4;
		public static function take(x) return x * 2;
		public static function wrap<T>(x:T) return [x];
		public static var prop(get, never):Int;
		static function get_prop() return 1;
		public static function twice() return take(5);
		public static var plain:Null<Int>;
	}";

	static final otherSource = "class Other { public static var x = 1; }";
	static final boxSource = "class Box { public var v = 1; public var pair = new Pair(2); public function new() {} }";
	static final baseSource = "class Base { public function new() {} public function value() return 1; }";
	static final childSource =
		"class Child extends Base { public function new() super(); override public function value():Int return 2; }";
	// The file's classes are typed again with `RecordUser`, whose base an edit changes.
	static final recordSource =
		"class Record { public static final NONE = new Record(); public final list = [1]; function new() {} public function size() return list.length; } class RecordUser extends Base { public function new() super(); }";
	static final pairSource = "@:value class Pair { public final a:Int; public function new(seed:Int) a = seed; }";
	static final middleSource =
		"class Middle { public static var y = Other.x; public static var a = Lib.annotated(); public static var z = Lib.count(); public static var list = [for (i in 0...2) i * 2]; public static function viaLib() return Lib.count() * 2; }";

	static final mainSource =
		"class Main {
		static function main():Int {
			var v = Lib.value();
			var s = Lib.same();
			var y = Middle.y;
			var a = Middle.a;
			var z = Middle.z;
			var list = Middle.list;
			var scaleOf = Lib.scale;
			var g = scaleOf();
			var b = new Box().v;
			var paired = new Box().pair.a;
			var child:Base = new Child();
			println(child.value());
			println(paired);
			println(Record.NONE.size() + new Record.RecordUser().value());
			println(Shapes.sum({x: 3, y: 4}));
			var via = Middle.viaLib();
			var taken = Lib.take(3);
			var prop = Lib.prop;
			var twice = Lib.twice();
			var plain = Lib.plain;
			println(plain);
			println('$prop $twice');
			println('$v $s $y $a $g $b $z $list ${0.5} $via $taken');
			return 0;
		}
	}";

	static function initialSources():Map<String, String>
		return [
			"Lib.hx" => libSource,
			"Other.hx" => otherSource,
			"Middle.hx" => middleSource,
			"Box.hx" => boxSource,
			"Pair.hx" => pairSource,
			"Base.hx" => baseSource,
			"Child.hx" => childSource,
			"Record.hx" => recordSource,
			"Shapes.hx" => "typedef Point = {x:Int, y:Int};\nfunction sum(point:Point):Int return point.x + point.y;\n",
			"Main.hx" => mainSource
		];

	/**
	 * An edit to one method's body leaves the class as the declarations have it, while its other methods are parsed again. The shape
	 * of a specialization made for its argument (a class that holds an iterator of its parameter) is made of the methods the
	 * program has now, which the inferred result of an unchanged one is found by.
	 */
	static function checkSpecializedOwner():Void {
		var compiler = new Compiler("stdlib"),
			main =
				"class Main { static function main():Int { var held = new Held([\"a\"].iterator()); return held.count() + new Held([1].iterator()).first(); } }";
		compiler.update("Main.hx", main);
		for (body in ["return 1;", "return 2;", "var two = 2; return two + 1;"]) {
			var held =
				"class Held<T> { final items:Iterator<T>; public function new(items:Iterator<T>) this.items = items; "
				+ "public function first():T return items.next(); public function count():Int { " + body + " } "
				+ "public function inferred() return 1.5; public function item() return items.next(); }";
			compiler.update("Held.hx", held);
			var warm = compiler.compile("Main", null, false), fresh = new Compiler("stdlib");
			fresh.update("Main.hx", main);
			fresh.update("Held.hx", held);
			if (warm.artifact.hashLink().hashLinkBytes().flatten()
				.compare(fresh.compile("Main", null, false).artifact.hashLink().hashLinkBytes().flatten()) != 0)
				throw 'a specialized class whose method became "$body" differs from a fresh build';
		}
	}

	static function main():Void {
		checkSpecializedOwner();
		var failures:Array<String> = [];
		edit(failures, "an unannotated function's body changes its result, read from another module",
			files -> files.set("Lib.hx", StringTools.replace(libSource, "value() return 1;", "value() return 1.5;")));
		edit(failures, "an unannotated function's body changes, its result stays the same",
			files -> files.set("Lib.hx", StringTools.replace(libSource, "same() return 2;", "same() return 3;")));
		edit(failures, "a field initialized from another field changes type, read from a third module",
			files -> files.set("Other.hx", "class Other { public static var x = 1.5; }"));
		edit(failures, "the change goes back", files -> {
			files.set("Lib.hx", StringTools.replace(libSource, "value() return 1;", "value() return 1.5;"));
			files.set("Other.hx", "class Other { public static var x = 1.5; }");
		}, files -> {
			files.set("Lib.hx", libSource);
			files.set("Other.hx", otherSource);
		});
		edit(failures, "a field initialized from an annotated function whose result type changes",
			files -> files.set("Lib.hx",
			StringTools.replace(libSource, "annotated():Int return 3;", "annotated():Float return 3.5;")));
		edit(failures, "an unannotated function read as a value changes its result",
			files -> files.set("Lib.hx", StringTools.replace(libSource, "scale() return 2;", "scale() return 2.5;")));
		// `Base` changes, so `Record.hx` is typed again with it; it opens `Point` too (ADR 0040), whose readers are then typed in a second
		// typing of the same build.
		edit(failures, "a class typed again, twice in one build, beside the one that changed has unannotated fields",
			files -> files.set("Base.hx",
			"import Shapes.Point;\n" + StringTools.replace(baseSource, "public function value()",
			"public function open():Int { var any:Dynamic = {x: 1, y: 2}; var point:Point = any; return point.x; } public function value()")));
		edit(failures, "an instance field's initializer changes its type",
			files -> files.set("Box.hx", StringTools.replace(boxSource, "v = 1;", "v = 1.5;")));
		edit(failures, "a field initialized from an unannotated function whose body changes its result",
			files -> files.set("Lib.hx", StringTools.replace(libSource, "count() return 4;", "count() return 4.5;")));
		edit(failures,
			"an unannotated function's result changes, read through an unannotated function of another module",
			files -> files.set("Lib.hx", StringTools.replace(libSource, "count() return 4;", "count() return 0.5;")));
		edit(failures, "an unannotated function's result changes with the edit that deletes a function reading it",
			files -> {
				files.set("Lib.hx", StringTools.replace(libSource, "count() return 4;", "count() return 4.5;"));
				files.set("Middle.hx", StringTools.replace(middleSource,
					" public static function viaLib() return Lib.count() * 2;", ""));
				files.set("Main.hx", StringTools.replace(mainSource, "Middle.viaLib()", "1"));
			});
		edit(failures, "an argument its body fixes changes type",
			files -> files.set("Lib.hx", StringTools.replace(libSource, "x * 2;", "x * 2.5;")));
		edit(failures, "a comprehension field's element type changes",
			files -> files.set("Middle.hx", StringTools.replace(middleSource, "i * 2]", "i * 0.5]")));
		// The readers' edits leave the unannotated functions they read alone: the warm build gives those the signatures the earlier
		// build typed them with, and `--check-reuse` types them again to compare.
		edit(failures, "a reader of unannotated functions of another module changes",
			files -> files.set("Main.hx", StringTools.replace(mainSource, "var taken = Lib.take(3);",
			"var taken = Lib.take(4);")));
		edit(failures, "an annotated static field without an initializer changes type, read from another module",
			files -> files.set("Lib.hx", StringTools.replace(libSource, "plain:Null<Int>;", "plain:Null<Float>;")));
		edit(failures, "a value class held by an unannotated field gains a field",
			files -> files.set("Pair.hx",
			"@:value class Pair { public final a:Int; public final b:Float; public function new(seed:Int) { a = seed; b = 0.5; } }"));
		edit(failures, "a property's type changes, its unannotated getter takes it",
			files -> files.set("Lib.hx",
			StringTools.replace(libSource, "prop(get, never):Int;", "prop(get, never):Float;")));
		// An unannotated argument is typed from its own function's body: an edit to a caller in the same class leaves it alone.
		edit(failures, "a method calling an unannotated argument's function in the same class changes",
			files -> files.set("Lib.hx", StringTools.replace(libSource, "return take(5);", "return take(6) + 1;")));
		// Typed while a reader exists, then edited while none does, the function is selected but not typed: its earlier signature
		// must not be given to it when a reader comes back.
		final reading = StringTools.replace(mainSource, "var taken = Lib.take(3);",
			"var taken = Lib.take(3) + Lib.wrap(1)[0];");
		final wrapped = StringTools.replace(libSource, "return [x];", "return x;");
		edit(failures,
			"an unannotated generic function changes its result while nothing reads it, then a reader comes back",
			files -> files.set("Main.hx", reading), files -> {
				files.set("Main.hx", mainSource);
				files.set("Lib.hx", wrapped);
			}, files -> files.set("Main.hx", StringTools.replace(reading, "Lib.wrap(1)[0]", "Lib.wrap(1)")));
		breakThenFix(failures, "an edit makes two fields need each other's type, the next removes the cycle",
			files -> files.set("Other.hx", "class Other { public static var x = Middle.y + 1; }"),
			files -> files.set("Other.hx", "class Other { public static var x = 1.5; }"));
		breakThenFix(failures, "an edit makes two functions need each other's type, the next removes the cycle",
			files -> files.set("Lib.hx",
			StringTools.replace(libSource, "count() return 4;", "count() return Middle.viaLib();")),
			files -> files.set("Lib.hx", StringTools.replace(libSource, "count() return 4;", "count() return 4.5;")));
		// The override check reads the base method's inferred signature: an edit that changes it checks the child again, though the
		// child's module is unchanged.
		breakThenFix(failures, "a base method's inferred result changes under an annotated override, then changes back",
			files -> files.set("Base.hx", StringTools.replace(baseSource, "return 1;", "return 'one';")),
			files -> files.set("Base.hx", baseSource));
		breakThenFix(failures, "an edit breaks an unannotated field, the next fixes it with another type",
			files -> files.set("Other.hx", "class Other { public static var x = missing; }"),
			files -> files.set("Other.hx", "class Other { public static var x = 1.5; }"));
		breakThenFix(failures, "an edit breaks an unannotated function, the next fixes it with another result type",
			files -> files.set("Lib.hx",
			StringTools.replace(libSource, "value() return 1;", "value() return missing;")),
			files -> files.set("Lib.hx", StringTools.replace(libSource, "value() return 1;", "value() return 1.5;")));
		// Live: an inferred type that changes behaves as if its annotation had been edited.
		live(failures, "live: an inferred result changes", files -> files.set("Lib.hx",
			StringTools.replace(libSource, "value() return 1;", "value() return 1.5;")), null);
		live(failures, "live: an inferred static field type changes",
			files -> files.set("Other.hx", "class Other { public static var x = 1.5; }"),
			GlobalLayoutChanged("Middle.y"));
		live(failures, "live: an inferred instance field type changes",
			files -> files.set("Box.hx", StringTools.replace(boxSource, "v = 1;", "v = 1.5;")),
			ObjectFieldTypeChanged("Box.v"));
		inheritedInterfaceBreakThenFix(failures);
		if (failures.length > 0)
			throw failures.join("\n");
		Sys.println("PASS: a warm build after an edit that changes an inferred type equals a fresh one");
	}

	/**
	 * Builds the program, applies `change` (then `again` and `third`, if given, each as a further warm build) in the same session and
	 * builds again; each warm module must be the fresh one's bytes.
	 */
	static function edit(failures:Array<String>, label:String, @:escaping change:Map<String, String>->Void,
			@:escaping ?again:Map<String, String>->Void, @:escaping ?third:Map<String, String>->Void):Void {
		// A command-line build keeps no semantic index, so the readers of a declaration are known only from what typing recorded.
		for (indexSemantics in [true, false])
			editBuilds(failures, label + (indexSemantics ? "" : " (no semantic index)"),
				[for (step in [change, again, third]) if (step != null) step], indexSemantics);
	}

	static function editBuilds(failures:Array<String>, label:String, steps:Array<Map<String, String>->Void>,
			indexSemantics:Bool):Void {
		try {
			var files = initialSources(), compiler = newCompiler(files);
			compiler.compile("Main", null, indexSemantics);
			for (step in steps) {
				step(files);
				for (path => text in files)
					compiler.update(path, text);
				// A session asked to build again registers its source roots again, which is what makes it build rather than return
				// its last result.
				compiler.addSourceRoot("stdlib");
				var warm = compiler.compile("Main", null, indexSemantics).artifact.hashLink().hashLinkBytes()
					.flatten(),
					fresh = newCompiler(files).withClassIdsOf(compiler).compile("Main").artifact.hashLink()
						.hashLinkBytes().flatten();
				if (warm.compare(fresh) != 0)
					throw 'the warm module differs from a fresh one (${warm.length} and ${fresh.length} bytes)';
			}
		} catch (error:Dynamic) {
			failures.push('$label: ${Std.string(error)}');
		}
	}

	/** `broken` makes the program fail, warm as fresh; `fixed` then gives the fresh build's bytes. */
	static function breakThenFix(failures:Array<String>, label:String, broken:Map<String, String>->Void,
			fixed:Map<String, String>->Void):Void {
		try {
			var files = initialSources(), compiler = newCompiler(files);
			compiler.compile("Main");
			broken(files);
			for (path => text in files)
				compiler.update(path, text);
			compiler.addSourceRoot("stdlib");
			var rejected = try {
				compiler.compile("Main");
				false;
			} catch (_:compiler.core.Diagnostic.CompileError) true;
			if (!rejected)
				throw "the warm build accepts the broken edit";
			fixed(files);
			for (path => text in files)
				compiler.update(path, text);
			compiler.addSourceRoot("stdlib");
			var warm = compiler.compile("Main").artifact.hashLink().hashLinkBytes().flatten(),
				fresh = newCompiler(files).withClassIdsOf(compiler).compile("Main").artifact.hashLink().hashLinkBytes()
					.flatten();
			if (warm.compare(fresh) != 0)
				throw 'the warm module differs from a fresh one (${warm.length} and ${fresh.length} bytes)';
		} catch (error:Dynamic) {
			failures.push('$label: ${Std.string(error)}');
		}
	}

	/**
	 * A live session: the edit patches, with the readers of the changed type among the changed functions, or reloads for `reload`
	 * when the changed type is part of the runtime layout.
	 */
	static function live(failures:Array<String>, label:String, change:Map<String, String>->Void,
			reload:Null<AbiChange>):Void {
		try {
			var files = initialSources(), compiler = newCompiler(files);
			compiler.livePatching = true;
			compiler.compile("Main");
			change(files);
			for (path => text in files)
				compiler.update(path, text);
			var result = compiler.compile("Main");
			if (reload == null) {
				if (result.requiresReload || result.artifact.hashLink().patchBytes == null)
					throw 'expected a patch, got a reload (${result.reloadReasons})';
				if (result.regenerated.indexOf("Main.main") < 0)
					throw 'the reader Main.main was not regenerated: ${result.regenerated}';
			} else {
				var found = false;
				for (reason in result.reloadReasons)
					if (Type.enumEq(reason, reload))
						found = true;
				if (!result.requiresReload || !found)
					throw 'expected a reload for $reload, got ${result.requiresReload ? Std.string(result.reloadReasons) : "a patch"}';
			}
		} catch (error:Dynamic) {
			failures.push('$label: ${Std.string(error)}');
		}
	}

	static function inheritedInterfaceBreakThenFix(failures:Array<String>):Void {
		try {
			var files:Map<String, String> = [
				"Iface.hx" => "interface Iface { function value():Int; }",
				"IfaceBase.hx" => "class IfaceBase { public function new() {} public function value() return 1; }",
				"IfaceChild.hx"
					=> "class IfaceChild extends IfaceBase implements Iface { public function new() super(); }",
				"Main.hx"
					=> "class Main { static function main():Int { var item:Iface = new IfaceChild(); return item.value(); } }"
			];
			var compiler = newCompiler(files);
			compiler.compile("Main");
			files.set("IfaceBase.hx",
				"class IfaceBase { public function new() {} public function value() return \"oops\"; }");
			compiler.update("IfaceBase.hx", files.get("IfaceBase.hx"));
			var rejected = try {
				compiler.compile("Main");
				false;
			} catch (_:compiler.core.Diagnostic.CompileError) true;
			if (!rejected)
				throw "the warm build accepts an inherited inferred method whose signature broke an interface";
			files.set("IfaceBase.hx", "class IfaceBase { public function new() {} public function value() return 2; }");
			compiler.update("IfaceBase.hx", files.get("IfaceBase.hx"));
			var warm = compiler.compile("Main").artifact.hashLink().hashLinkBytes().flatten(),
				fresh = newCompiler(files).withClassIdsOf(compiler).compile("Main").artifact.hashLink().hashLinkBytes()
					.flatten();
			if (warm.compare(fresh) != 0)
				throw 'the warm module differs from a fresh one (${warm.length} and ${fresh.length} bytes)';
		} catch (error:Dynamic) {
			failures.push('interface met through inherited inferred method: ${Std.string(error)}');
		}
	}

	static function newCompiler(files:Map<String, String>):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.options = new CompileOptions({checkReuse: true});
		compiler.addSourceRoot("stdlib");
		for (path => text in files)
			compiler.update(path, text);
		return compiler;
	}
}
