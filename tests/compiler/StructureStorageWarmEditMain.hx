using compiler.compilation.BackendArtifacts;

import compiler.CompileOptions;
import compiler.Compiler;
import compiler.ir.IrSymbol;

/**
 * A structure field's access is read or written in place only when the shape's record stores the field as one slot of the
 * access's type (`IrStructureAccess`): a record stores a value object inline. An edit that makes the field's class a value type
 * changes that while the function accessing it is the same, so its rewrite is made again: the warm module is the fresh one's,
 * in a build as it is and in one checking its reuse.
 */
class StructureStorageWarmEditMain {
	static final innerClass = "class Inner { public var v:Int; public function new(v:Int) this.v = v; }";
	static final innerStruct = "struct Inner { public final v:Int; public function new(v:Int) this.v = v; }";
	static final mainSource = "typedef Holder = {p:Inner};\n"
		+ "function read(holder:Holder):Int return holder.p.v;\n"
		+ "function main():Int return read({p: new Inner(42)});\n";

	static function main():Void {
		edits("Inner", ["Inner.hx" => innerClass, "Main.hx" => mainSource], "Inner.hx", [innerStruct, innerClass]);
		// ADR 0040: flipping a structure between closed and open in another module must relower its unchanged readers, and only
		// them: each shape's openness is a fact of its own, which `other` (another shape) and `plain` (none) never read. So with the
		// boot functions: the probe of a static initialized with a Pair is made again, that of one initialized with an Int is not.
		var readers = "typedef Pair = {x:Int, y:Int};\ntypedef Other = {a:Int};\n"
			+ "function sum(p:Pair):Int return p.x + p.y;\n"
			+ "function other(o:Other):Int return o.a;\n"
			+ "function plain(v:Int):Int return v + 1;\n";
		var readerSource = readers + "class Statics { public static var origin:Pair = {x: 1, y: 2}; "
			+ "public static var count:Int = plain(2); }\n";
		function mains(statics:String):Array<String>
			return [
				"import Reader.Pair;\nimport Reader.Statics;\n"
					+ "function main():Int return Reader.sum({x: 20, y: 22}) + Reader.other({a: 1}) + Reader.plain(1) + "
					+ statics + ";\n",
				"import Reader.Pair;\nimport Reader.Statics;\n"
					+ "function main():Int { var d:Dynamic = {x: 20, y: 22}; var p:Pair = d; "
					+ "return Reader.sum(p) + Reader.other({a: 1}) + Reader.plain(1) + " + statics + "; }\n"
			];
		var pairMains = mains("Statics.origin.x + Statics.count");
		edits("Pair", ["Reader.hx" => readerSource, "Main.hx" => pairMains[0]], "Main.hx", [pairMains[1], pairMains[0]],
			(session, warm, index, check, before) -> {
				var state = index == 0 ? "open" : "closed";
				if (warm.regenerated.indexOf("Reader.sum") < 0)
					throw 'Reader.sum reads Pair\'s openness but was not lowered again after Pair became $state: ${warm.regenerated}';
				for (name in ["Reader.other", "Reader.plain"])
					if (warm.retyped.indexOf(name) >= 0 || warm.regenerated.indexOf(name) >= 0)
						throw '$name never reads Pair\'s openness but was made again after Pair became $state '
							+ '(retyped ${warm.retyped}, regenerated ${warm.regenerated}, check: $check)';
				var statics = staticsClass(session);
				if (!madeSince(session, "__init$probe:" + statics + ".origin", before))
					throw 'the boot probe of Statics.origin reads Pair\'s openness but was not made again after Pair became $state '
						+ '(check: $check)';
				if (madeSince(session, "__init$probe:" + statics + ".count", before))
					throw 'the boot probe of Statics.count never reads Pair\'s openness but was made again after Pair became $state '
						+ '(check: $check)';
			});
		// The conversion that opens Pair is in a generic another forwards its type parameter to, and the edit is there alone.
		var converting = "@:nullSafety(Off) function inner<U>(d:Dynamic):U return d;\n"
			+ "@:nullSafety(Off) function outer<T>(d:Dynamic):T return inner(d);\n",
			inert = "@:nullSafety(Off) function inner<U>(d:Dynamic):U return cast null;\n"
				+ "@:nullSafety(Off) function outer<T>(d:Dynamic):T return inner(d);\n";
		var forwardedMain = "import Reader.Pair;\nfunction main():Int { var d:Dynamic = {x: 20, y: 22}; "
			+ "var p:Pair = Conv.outer(d); return Reader.sum(p); }";
		edits("Pair opened through a forwarded type parameter",
			["Conv.hx" => inert, "Reader.hx" => readers, "Main.hx" => forwardedMain], "Conv.hx", [converting, inert],
			(_, warm, index, check, _) -> {
				if (warm.regenerated.indexOf("Reader.sum") < 0)
					throw 'Reader.sum was not lowered again after the forwarded conversion flipped Pair '
						+ '(edit $index, check: $check): ${warm.regenerated}';
			});
		// Only the nested closure reads Pair. Its unchanged factory still needs to regenerate it.
		var factory = readers + "function make():Void->(Void->Int) return () -> () -> sum({x: 1, y: 2});";
		var closed = "import Reader.Pair;\nfunction main():Int return Reader.make()()();",
			opened = "import Reader.Pair;\nfunction main():Int { var d:Dynamic = {x:1, y:2}; var p:Pair = d; "
				+ "return p.x + Reader.make()()(); }";
		edits("nested Pair reader", ["Reader.hx" => factory, "Main.hx" => closed], "Main.hx", [opened, closed]);
		// An edit can drop the old closure in the same step that changes the layout.
		var withClosure = "function main():Int { var f = () -> Reader.sum({x: 20, y: 22}); return f(); }";
		var withoutClosure = "import Reader.Pair;\nfunction main():Int { var d:Dynamic = {x: 20, y: 22}; "
			+ "var p:Pair = d; return Reader.sum(p); }";
		edits("removed Pair reader", ["Reader.hx" => readers, "Main.hx" => withClosure], "Main.hx",
			[withoutClosure, withClosure]);
		// Boot functions none of which reads Pair are kept as a whole (`StaticInitializationKept.boot`) when Pair flips.
		var otherSource = readers + "class Statics { public static var other:Other = {a: 3}; "
			+ "public static var count:Int = plain(2); }\n";
		var otherMains = mains("Statics.other.a + Statics.count");
		edits("Pair beside statics that do not read it", ["Reader.hx" => otherSource, "Main.hx" => otherMains[0]],
			"Main.hx",
			[otherMains[1], otherMains[0]], (session, warm, index, check, before) -> {
				var boot = session.sessionScope.stageMemos.staticInitialization.boot, slot = boot.slotOf(0);
				if (slot < 0)
					throw 'the session keeps no boot functions as a whole after edit $index (check: $check)';
				if (boot.computedIn(slot) > before)
					throw 'no boot function reads Pair\'s openness but they were made again as a whole after edit $index '
						+ '(check: $check)';
			});
		// A `@:generic` class's method specialized at Pair is a unit of its own, which a specialization kept whole keeps. A build that
		// does not index semantics, as the compile server's, lets go of its typed body, so Pair's flip must type it again rather
		// than lower it from the IR the database holds.
		var box = "@:generic class Box<T> { public var items:Array<T>; "
			+ "public function new(items:Array<T>) this.items = items; public function first():T return items[0]; }";
		var boxed = readers + "function boxed(p:Pair):Int return new Box([p]).first().x;\n";
		var boxedClosed = "import Reader.Pair;\nfunction main():Int return Reader.boxed({x: 20, y: 22});",
			boxedOpened = "import Reader.Pair;\nfunction main():Int { var d:Dynamic = {x: 20, y: 22}; var p:Pair = d; "
				+ "return Reader.boxed(p); }";
		var boxFiles = ["Box.hx" => box, "Reader.hx" => boxed, "Main.hx" => boxedClosed];
		edits("Pair in a generic class's specialization", boxFiles, "Main.hx", [boxedOpened, boxedClosed], null, false);
		// A helper taking a structure, inlined where a literal is passed, reads and writes the literal's record in place after
		// inlining (`IrPostInlineCleanup`) only for a field the record stores as one slot: an edit making the held class a value
		// type, or the literal one the helper does not see exactly, changes which accesses fold.
		var counterSource = "typedef Counter = {count:Int, item:Inner};\n"
			+ "function bump(c:Counter, by:Int):Int { c.count = c.count + by; return c.count + c.item.v; }\n";
		var literalMain = "function main():Int return Bump.bump({count: 1, item: new Inner(2)}, 39);\n";
		var dynamicMain =
			"function main():Int { var d:Dynamic = {count: 1, item: new Inner(2)}; var c:Bump.Counter = d; return Bump.bump(c, 39); }\n";
		var files = ["Inner.hx" => innerClass, "Bump.hx" => counterSource, "Main.hx" => literalMain];
		edits("Inner of an inlined helper's literal", files, "Inner.hx", [innerStruct, innerClass]);
		edits("the literal of an inlined helper", files, "Main.hx", [dynamicMain, literalMain]);
		println("PASS: a warm build reads a structure field again when an edit changes how its record stores it");
	}

	/**
	 * Builds `files`, then sets `path` to each of `texts` in turn: each warm build is a fresh one's bytes, in a build as it is and
	 * in one checking its reuse. The session's builds index semantics unless `indexSemantics` is false.
	 */
	static function edits(what:String, files:Map<String, String>, path:String, texts:Array<String>,
			?after:(session:Compiler, warm:CompileResult, index:Int, check:Bool,
		before:Int) -> Void, indexSemantics = true):Void {
		var initial = Needed.present(files.get(path), 'initial $path');
		for (check in [false, true]) {
			files.set(path, initial);
			var session = newCompiler(files, check);
			session.compile("Main", null, indexSemantics);
			for (index in 0...texts.length) {
				files.set(path, texts[index]);
				session.update(path, texts[index]);
				var before = session.state.queries.revision;
				var warm = session.compile("Main", null, indexSemantics),
					fresh = newCompiler(files, false).compile("Main");
				var warmBytes = warm.artifact.hashLink().hashLinkBytes().toBytes(),
					freshBytes = fresh.artifact.hashLink().hashLinkBytes().toBytes();
				if (warmBytes.compare(freshBytes) != 0)
					throw 'the warm module differs from a fresh one after edit $index of $what '
						+ '(${warmBytes.length} and ${freshBytes.length} bytes, check: $check)';
				if (after != null)
					after(session, warm, index, check, before);
			}
		}
		files.set(path, initial);
	}

	/** The name of the typed class `Statics`. */
	static function staticsClass(session:Compiler):String {
		var typed = session.state.lastTypedProgram;
		if (typed != null)
			for (classDecl in typed.classes)
				if (classDecl.name == "Statics" || classDecl.name.endsWith(".Statics"))
					return classDecl.name;
		throw "the program has no class Statics";
	}

	/** Whether the boot function `name` was made (not taken from its memo) after revision `before`. */
	static function madeSince(session:Compiler, name:String, before:Int):Bool {
		var generation = session.state.irGeneration, slot = generation.slotOf(IrSymbol.of(name).id);
		if (slot < 0)
			throw 'the session holds no boot function $name';
		return generation.computedIn(slot) > before;
	}

	static function newCompiler(files:Map<String, String>, check:Bool):Compiler {
		var session = new Compiler("stdlib");
		session.livePatching = false;
		session.options = new CompileOptions({checkReuse: check});
		session.addSourceRoot("stdlib");
		for (path => text in files)
			session.update(path, text);
		return session;
	}
}
