import compiler.CompileOptions;
import compiler.Compiler;
import compiler.query.QueryStore.StoredQueries;

using compiler.compilation.BackendArtifact.BackendArtifacts;

/** Ordinary calls observe the specialization's contract. The inliner still observes its implementation. */
class GenericCallContractMain {
	static inline final STORE = "generic call contract";
	static final CALLERS = ["Left.run", "Right.run"];

	static function main():Void {
		iterationAlias();
		multipleReads();
		for (inlining in [false, true])
			exercise(inlining);
		for (inlining in [false, true])
			abstractMembers(inlining);
		for (inlining in [false, true])
			structures(inlining);
		Sys.println("PASS: generic implementation edits preserve ordinary callers and update emitted code");
	}

	/** Storing an iterable in an inferred local requires the erased protocol at the call site. */
	static function iterationAlias():Void {
		var c = new Compiler("stdlib");
		c.livePatching = false;
		c.options = new CompileOptions({checkReuse: true});
		c.update("Main.hx", "function main():Int return Lib.total([1, 2], v -> v);");
		function update(alias:Bool):Void {
			var local = alias ? "var items = values;" : "", source = alias ? "items" : "values";
			c.update("Lib.hx", "class Lib { public static function total<T>(values:Iterable<T>, weight:T->Int):Int {"
				+ '$local var sum = 0; for (v in $source) sum += weight(v); return sum; } }');
			var built = c.compile("Main");
			if (!built.retyped.contains("Main.main") || GeneratedProgramRunner.exitCode(built) != 3)
				throw 'iteration representation changed without refreshing main: ${built.retyped}';
		}
		update(false);
		update(true);
		update(false);
	}

	/** All changed reads must qualify, even when the first one can be replayed independently. */
	static function multipleReads():Void {
		var c = new Compiler("stdlib");
		c.livePatching = false;
		c.options = new CompileOptions({checkReuse: true});
		c.update("Main.hx", "function main():Int return Lib.first(1, 2) + Lib.second(10, 20);");
		function update(result:String, extra:String, expected:Int, retype:Bool):Void {
			c.update("Lib.hx", 'class Lib { public static function first<T>(a:T,b:T):T return $result;'
				+ ' public static function second<T>(a:T,b:T$extra):T return $result; }');
			var built = c.compile("Main");
			if (built.retyped.contains("Main.main") != retype || GeneratedProgramRunner.exitCode(built) != expected)
				throw 'incorrect invalidation for two generic calls: ${built.retyped}';
		}
		update("a", "", 11, true);
		update("b", "", 22, false);
		update("a", ", ?extra:Int", 11, true);
		update("b", ", ?extra:Int", 22, false);
	}

	/**
	 * Every call of a generic abstract's member is a specialization, its constructor's too. Moving the abstract types those again
	 * and nothing that goes through them: a caller, a field's initializer, or what only reads that field. An edit of a body may
	 * change what its callers see, also when another member is between them.
	 */
	static function abstractMembers(inlining:Bool):Void {
		var files = [
			"Shared.hx" => "class Shared { public static var bag = new Bag<Int>(); }",
			"Reader.hx" => "class Reader { public static function run():Int return Shared.bag == null ? 1 : 0; }",
			"User.hx" => "class User { public static function run():Int { var b = new Bag<String>(); b.put('a');"
				+ " return b.size() + b.map(x -> 2).first(); } }",
			"Main.hx" => "function main():Int return Reader.run() + User.run() + Guess.run();",
			"Guess.hx"
				=> "import Bag.Pick; class Guess { public static function run():Int { var p = new Pick<Int>([0]); return p.first(); } }"
		],
			unmoved = [
				"Main.main",
				"User.run",
				"Reader.run", "Shared.__init.bag"
			];
		function setup(?store:StoredQueries):Compiler {
			var c = new Compiler("stdlib", null, null, store);
			c.livePatching = false;
			c.options = new CompileOptions({inlining: inlining, checkReuse: true});
			if (store != null && !c.storeLoaded)
				throw "abstract store did not load";
			for (path => text in files)
				c.update(path, text);
			return c;
		}
		// `Pick`'s results are inferred, so its callers go through its bodies: what they give is checked, not what is typed again.
		function bag(above:String, picked:String, constructor:String, first:String):String
			return above + "abstract Bag<T>(Array<T>) {\n"
				+ '	public function new() { $constructor }\n'
				+ "	public function put(v:T):Void { this.push(v); }\n"
				+ '	public function first():T { return $first; }\n'
				+ "	public function size():Int { return this.length; }\n"
				+ "	public function map<U>(f:T->U):Bag<U> { var r = new Bag<U>(); for (v in this) r.put(f(v)); return r; }\n}\n"
				+ "abstract Pick<T>(Array<T>) {\n	public function new(values:Array<T>) { this = values; }\n"
				+ '	public function top() { return $picked; }\n	public function first() { return top(); }\n}\n';
		final empty = "this = [];",
			filled = "var made:Array<T> = []; this = made;",
			head = "this[0]",
			last = "this[this.length - 1]";
		files.set("Bag.hx", bag("", head, empty, head));
		var c = setup();
		if (GeneratedProgramRunner.exitCode(c.compile("Main")) != 3)
			throw "bad cold abstract result";
		function edit(label:String, source:String, exit:Int, retyped:Array<String>):Void {
			files.set("Bag.hx", source);
			c.update("Bag.hx", source);
			var built = c.compile("Main"), fresh = setup().compile("Main");
			if (GeneratedProgramRunner.exitCode(built) != exit || built.artifact.hashLink().hashLinkBytes().flatten()
				.compare(fresh.artifact.hashLink().hashLinkBytes().flatten()) != 0)
				throw '$label (inlining=$inlining): emitted code differs from fresh or returned the wrong value';
			// Fields' initializers are not among the functions typed again, but among what the build invalidated.
			var again = [for (entry in built.invalidations) entry.artifact];
			for (name in unmoved)
				if (again.contains(name) != retyped.contains(name))
					throw '$label (inlining=$inlining): expected ${retyped} typed again, got $again';
		}
		edit("moved", bag("\n", head, empty, head), 3, []);
		c.state.storedModules.capture(c.state);
		var saved = c.state.queries.save(STORE, true).bytes();
		c = setup(new StoredQueries(STORE, [saved], true));
		edit("moved after restart", bag("\n\n", head, empty, head), 3, []);
		edit("another inferred result, through a member", bag("\n\n", "this.length + 6", empty, head), 10, []);
		edit("member's body", bag("\n\n", head, empty, last), 3, ["User.run"]);
		// `Reader` names no specialization, only a field whose initializer constructs one.
		edit("constructor's body", bag("\n\n", head, filled, last), 3, ["User.run", "Reader.run", "Shared.__init.bag"]);
		edit("moved again", bag("", head, filled, last), 3, []);
	}

	/**
	 * A specialization for a structure is typed again without its callers too, unless the structure contains itself: that one keeps
	 * its typedef's name when its fields change. A digest of the fields names the others, but not which of them are final.
	 */
	static function structures(inlining:Bool):Void {
		var files:Map<String, String> = [
			"PointUser.hx"
				=> "import Shapes; class PointUser { public static function run():Int { var c = new Cell<Point>({x: 3, y: 1});"
				+ " return c.get().x + c.pair(2).left.y; } }",
			"TreeUser.hx" => "import Shapes; class TreeUser { public static function run():Int {"
				+ " var c = new Cell<Tree>({kids: [{kids: []}]}); return c.get().kids.length; } }",
			"Main.hx" => "function main():Int return PointUser.run() + TreeUser.run();"
		];
		function shapes(point:String, tree:String):String
			return 'typedef Point = {$point}; typedef Tree = {kids:Array<Tree>$tree};';
		function cell(above:String):String
			return above + "abstract Cell<T>(Array<T>) {\n	public function new(v:T) { this = [v]; }\n"
				+ "	public function get():T { return this[0]; }\n"
				+ "	public function pair(b:Int):{left:T, right:Int} { return {left: this[0], right: b}; }\n}\n";
		function setup(?store:StoredQueries):Compiler {
			var c = new Compiler("stdlib", null, null, store);
			c.livePatching = false;
			c.options = new CompileOptions({inlining: inlining, checkReuse: true});
			if (store != null && !c.storeLoaded)
				throw "structure store did not load";
			for (path => text in files)
				c.update(path, text);
			return c;
		}
		files.set("Shapes.hx", shapes("x:Int, y:Int", ""));
		files.set("Cell.hx", cell(""));
		var c = setup();
		c.compile("Main");
		function edit(label:String, path:String, text:String, exit:Int, ?kept:String):Void {
			files.set(path, text);
			c.update(path, text);
			var built = c.compile("Main"), fresh = setup().compile("Main");
			if (GeneratedProgramRunner.exitCode(built) != exit || built.artifact.hashLink().hashLinkBytes().flatten()
				.compare(fresh.artifact.hashLink().hashLinkBytes().flatten()) != 0)
				throw '$label (inlining=$inlining): emitted code differs from fresh or returned the wrong value';
			if (kept != null && built.retyped.contains(kept))
				throw '$label (inlining=$inlining): typed $kept again: ${built.retyped}';
		}
		edit("moved", "Cell.hx", cell("\n"), 5, "PointUser.run");
		edit("a field made final", "Shapes.hx", shapes("final x:Int, y:Int", ""), 5);
		edit("moved after a field was made final", "Cell.hx", cell(""), 5, "PointUser.run");
		edit("a structure that contains itself changed", "Shapes.hx", shapes("final x:Int, y:Int", ", ?size:Int"), 5);
		edit("moved after it changed", "Cell.hx", cell("\n"), 5, "PointUser.run");
		// Both at once: the specializations are lost in the build that changes the structures their requests name.
		function editBoth(label:String, shape:String, above:String):Void {
			files.set("Shapes.hx", shape);
			c.update("Shapes.hx", shape);
			edit(label, "Cell.hx", cell(above), 5);
		}
		editBoth("moved as a structure that contains itself changed",
			shapes("final x:Int, y:Int", ", ?first:String, ?size:Int"), "");
		editBoth("moved as a field was made writable", shapes("x:Int, y:Int", ", ?size:Int"), "\n");
		c.state.storedModules.capture(c.state);
		var saved = c.state.queries.save(STORE, true).bytes();
		c = setup(new StoredQueries(STORE, [saved], true));
		edit("moved after restart", "Cell.hx", cell("\n\n"), 5, "PointUser.run");
	}

	static function exercise(inlining:Bool):Void {
		function ops(flag:Bool):String
			return "class Ops { public static function left():Bool return true;"
				+ ' public static function right(flag:Bool = $flag):Bool return flag; }';
		var files = [
			"Ops.hx" => ops(true),
			"Left.hx" => "class Left { public static function run():Int return Lib.pick(1, 10); }",
			"Right.hx" => "class Right { public static function run():Int return Lib.pick(2, 20); }",
			"Main.hx" => "function main():Int return Left.run() + Right.run();"
		];
		function setup(?store:StoredQueries):Compiler {
			var c = new Compiler("stdlib", null, null, store);
			c.livePatching = false;
			c.options = new CompileOptions({inlining: inlining, checkReuse: true});
			if (store != null && !c.storeLoaded)
				throw "contract store did not load";
			for (path => text in files)
				c.update(path, text);
			return c;
		}
		function library(body:String, ?extra:String):String
			return 'class Lib { public static function pick<T>(a:T, b:T${extra ?? ""}):T $body }';
		files.set("Lib.hx", library("return a;"));
		var c = setup();
		if (GeneratedProgramRunner.exitCode(c.compile("Main")) != 3)
			throw "bad cold result";
		function edit(label:String, source:String, exit:Int, retype:Bool):Void {
			files.set("Lib.hx", source);
			c.update("Lib.hx", source);
			var built = c.compile("Main"), fresh = setup().compile("Main");
			if (GeneratedProgramRunner.exitCode(built) != exit || built.artifact.hashLink().hashLinkBytes().flatten()
				.compare(fresh.artifact.hashLink().hashLinkBytes().flatten()) != 0)
				throw '$label (inlining=$inlining): emitted code differs from fresh or returned the wrong value';
			for (name in CALLERS)
				if (built.retyped.contains(name) != retype)
					throw '$label (inlining=$inlining): expected retype=$retype for $name, got ${built.retyped}';
		}
		edit("body", library("return b;"), 30, false);
		function restart():Void {
			c.state.storedModules.capture(c.state);
			var saved = c.state.queries.save(STORE, true).bytes();
			c = setup(new StoredQueries(STORE, [saved], true));
		}
		restart();
		edit("body after restart", library("return a;"), 3, false);
		edit("read left", library("return Ops.left() ? a : b;"), 3, false);
		edit("switch read", library("return Ops.right() ? a : b;"), 3, false);
		restart();
		files.set("Ops.hx", ops(false));
		c.update("Ops.hx", ops(false));
		var changed = c.compile("Main");
		if (GeneratedProgramRunner.exitCode(changed) != 30)
			throw 'specialization lost its new default argument dependency after restart (inlining=$inlining)';
		edit("parameter write", library("{ a = b; return a; }"), 30, true);
		edit("remove write", library("return a;"), 3, true);
		edit("written type", library("{ var result:T = b; return result; }"), 30, true);
		edit("remove type", library("return a;"), 3, true);
		edit("signature", library("return b;", ", ?extra:Int"), 30, true);
	}
}
