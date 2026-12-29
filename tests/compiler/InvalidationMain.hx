import compiler.Compiler;
import compiler.core.Diagnostic.CompileError;
import compiler.semantic.Invalidation.InvalidatedArtifact;
import compiler.semantic.Invalidation.InvalidationKind;

class InvalidationMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Leaf.hx", "function value():Int return 42;");
		compiler.update("Middle.hx", "function value():Int return Leaf.value();");
		compiler.update("Main.hx", "function main():Int return Middle.value() + Inferring.value();");
		compiler.update("Inferred.hx", "function value():Int return 1;");
		compiler.update("Inferring.hx", "function value() return Inferred.value();");
		compiler.compile("Main");
		var noOp = compiler.compile("Main");
		expect(noOp.invalidations.length == 0, "no-op compilation reported invalidations");

		compiler.update("Leaf.hx", "function value(?offset:Int = 0):Int return 42 + offset;");
		var changed = compiler.compile("Main");
		expect(changed.metrics.invalidatedArtifacts == changed.invalidations.length,
			"invalidation artifact metric disagreed with details");
		expect(changed.metrics.invalidationReasons >= changed.metrics.invalidatedArtifacts,
			"invalidation reason metric was incomplete");
		expectReason(changed.invalidations, "Leaf.value", SignatureChanged, "Leaf.value");
		expectReason(changed.invalidations, "Middle.value", DependencySignature, "Leaf.value");
		// A caller is retyped with its callee's new signature, as Haxe types it again; its own signature stays, so its callers
		// are not.
		expectInvalidated(changed.invalidations, ["Leaf.value", "Middle.value"]);

		// A changed body leaves its callers alone.
		compiler.update("Middle.hx", "function value():Int return Leaf.value() + 1;");
		expectInvalidated(compiler.compile("Main").invalidations, ["Middle.value"]);

		// A signature changes with its callee's when it is inferred, and then its callers are retyped in turn.
		compiler.update("Inferred.hx", "function value(?offset:Int = 0):Int return 1 + offset;");
		var inferred = compiler.compile("Main");
		expectReason(inferred.invalidations, "Inferring.value", DependencySignature, "Inferred.value");
		expectReason(inferred.invalidations, "Main.main", DependencySignature, "Inferring.value");
		expectInvalidated(inferred.invalidations, ["Inferred.value", "Inferring.value", "Main.main"]);

		var structural = new Compiler("stdlib");
		structural.update("model/Value.hx",
			"package model; class Value { public var kept:Int; public function new() kept = 1; }");
		structural.update("Main.hx",
			"class Holder { public var value:model.Value; public function new() value = new model.Value(); }\n"
			+ "function kept(holder:Holder):Int return holder.value.kept;\n"
			+ "function main():Int return kept(new Holder()) + (Holds.holds(new Holder()) ? 1 : 0);");
		structural.update("Holds.hx", "function holds(holder:Main.Holder):Bool return holder.value != null;");
		structural.compile("Main");
		structural.update("model/Value.hx",
			"package model; class Value { public var kept:Int; public var changed:Int = 0; public function new() kept = 1; }");
		var layout = structural.compile("Main");
		// A field read depends on that name, even when the receiver comes from another field.
		expect(!layout.retyped.contains("Main.kept"), "an unrelated field retyped Main.kept: " + layout.retyped);
		for (entry in layout.invalidations)
			expect(entry.artifact != "Holds.holds", "a function that reads none of a class's members was typed again: "
				+ layout.invalidations);

		structural.update("model/Value.hx",
			"package model; class Value { public final kept:Int; public var changed:Int = 0; public function new() kept = 1; }");
		expectReason(structural.compile("Main").invalidations, "Main.kept", StructuralDependency, "model.Value.kept");

		// Upcasting the result of a call reads the class hierarchy and its type arguments.
		var hierarchy = new Compiler("stdlib");
		hierarchy.update("Base.hx", "class Base<T> { public function new() {} }");
		hierarchy.update("Child.hx", "class Child<T> extends Base<T> { public function new() { super(); } }");
		hierarchy.update("Source.hx", "function child():Child<Int> return new Child<Int>();");
		hierarchy.update("Casts.hx", "function up():Base<Int> return Source.child();");
		hierarchy.update("Main.hx", "function main():Int return Casts.up() == null ? 0 : 42;");
		hierarchy.compile("Main");
		hierarchy.update("Child.hx",
			"class Child<T> extends Base<T> { public var other:Int = 0; public function new() { super(); } }");
		var added = hierarchy.compile("Main");
		expect(!added.retyped.contains("Casts.up"), "adding a field retyped a pure upcast");
		hierarchy.update("Child.hx", "class Child<T> { public var other:Int = 0; public function new() {} }");
		try {
			hierarchy.compile("Main");
			throw "removing a base class left a stale upcast";
		} catch (error:CompileError) {
			expect(error.diagnostic.code == "E1003", "expected an invalid upcast, got " + error.diagnostic.message);
		}

		// A call through a local still reads the method it resolves to: a change to its signature retypes the caller.
		var methods = new Compiler("stdlib");
		methods.update("demo/Box.hx",
			"package demo; class Box { public var value:Int = 1; public function new() {} public function read():Int return value; }");
		methods.update("Main.hx",
			"import demo.Box; function main():Int { var box:Box = new Box(); return box.read(); }");
		methods.compile("Main");
		methods.update("demo/Box.hx",
			"package demo; class Box { public var value:Int = 1; public function new() {} public function read(?unused:Int = 0):Int return value; }");
		var methodEdit = methods.compile("Main");
		expect(methodEdit.retyped.indexOf("Main.main") >= 0, "a method's signature change did not retype its caller: "
			+ methodEdit.retyped);

		// A class's members name its methods; each method's signature is a fact of its own. A signature edit retypes the callers of
		// that method, not the readers of the class's other members.
		var members = new Compiler("stdlib");
		members.update("Box.hx",
			"class Box { public function new() {} public function a():Int return 1; public function b():Int return 2; }");
		members.update("UsesA.hx", "function useA(box:Box):Int return box.a();");
		members.update("UsesB.hx", "function useB(box:Box):Int return box.b();");
		members.update("Main.hx", "function main():Int return UsesA.useA(new Box()) + UsesB.useB(new Box());");
		members.compile("Main");
		members.update("Box.hx",
			"class Box { public function new() {} public function a():Int return 1; public function b(?extra:Int = 0):Int return 2 + extra; }");
		var memberEdit = members.compile("Main");
		expect(memberEdit.retyped.indexOf("UsesB.useB") >= 0 && memberEdit.retyped.indexOf("UsesA.useA") < 0,
			"a method's signature edit retyped readers of the class's other members: " + memberEdit.retyped);

		// Same-named declarations in other packages are other facts: a change to one retypes none of the other's readers.
		var collision = new Compiler("stdlib");
		collision.update("left/Box.hx", "package left; class Box { public function new() {} }");
		collision.update("right/Box.hx", "package right; class Box {}");
		collision.update("LeftUse.hx", "function consume(box:left.Box):Int return 42;");
		collision.update("RightUse.hx", "function unused(box:right.Box):Int return 0;");
		collision.update("Main.hx", "import RightUse; function main():Int return LeftUse.consume(new left.Box());");
		collision.compile("Main");
		collision.update("right/Box.hx", "package right; class Box { public var added:Int = 0; }");
		var unrelated = collision.compile("Main");
		expect(unrelated.retyped.indexOf("LeftUse.consume") < 0 && unrelated.retyped.indexOf("Main.main") < 0,
			"a change to one Box retyped the readers of another: " + unrelated.retyped);

		// An argument renamed with its uses is a signature change: a build that kept the validated signature would type the new
		// body against the old name.
		var renamed = new Compiler("stdlib");
		renamed.update("Lib.hx", "function twice(value:Int):Int return value * 2;");
		renamed.update("Main.hx", "function main():Int return Lib.twice(21);");
		renamed.compile("Main");
		renamed.update("Lib.hx", "function twice(input:Int):Int return input * 2;");
		renamed.compile("Main");

		compiler.update("Leaf.hx", "function value(:Int return 0;");
		try {
			compiler.compile("Main");
			throw "broken edit compiled";
		} catch (_:CompileError) {}
		compiler.update("Leaf.hx", "function value(?offset:Int = 0):Int return 42 + offset;");
		var recovered = compiler.compile("Main");
		for (artifact in recovered.invalidations)
			for (reason in artifact.reasons)
				expect(!reason.cause.contains("broken"), "failed candidate leaked an invalidation reason");

		// An edit that changes no meaning retypes nothing. Purity is inferred twice: over the signature table typing resolves
		// calls against, and by the drift check that compares a cached body's answers with a fresh inference. Inferred over
		// a different table, the second called functions pure that the first did not (`MessagePackReader.readFloat` among
		// them), so cached bodies looked drifted on every edit.
		var wire = new Compiler("stdlib");
		var wireSource = sys.io.File.getContent("tests/programs/messagepack-wire.hx");
		wire.update("messagepack-wire.hx", wireSource);
		wire.compile("messagepack-wire");
		wire.update("messagepack-wire.hx", wireSource + "\n// a comment\n");
		var commented = wire.compile("messagepack-wire");
		expect(commented.retyped.length == 0,
			"a comment-only edit retyped " + commented.retyped + ": " + commented.invalidations);
		// A codec is placed at its type's declaration and holds its members' positions: text appended after it leaves it, a field
		// it encodes moving inside the declaration makes it again.
		var movedField = StringTools.replace(wireSource, "\t@:id(2)\n", "\n\t@:id(2)\n");
		expect(movedField != wireSource, "the wire fixture no longer has the field the move test shifts");
		wire.update("messagepack-wire.hx", movedField);
		var moved = wire.compile("messagepack-wire");
		for (codec in [
			"$wire:value-encode:class_WireNumbers",
			"$wire:value-decode:class_WireNumbers",
			"$wire:encode:class_WireNumbers",
			"$wire:decode:class_WireNumbers"
		])
			expect(moved.retyped.contains(codec), "moving a wire field kept " + codec + ": " + moved.retyped);
		expect(!moved.retyped.contains("$wire:value-encode:int64"),
			"moving a wire field retyped a codec placed at no declaration: " + moved.retyped);

		// The typer counts a generated flags helper as pure. The drift check must count it the same way, or a body that calls one
		// looks drifted whenever purity is inferred again: on every edit anywhere.
		var flags = new Compiler("stdlib");
		flags.update("Perm.hx", "enum abstract Perm(Int) implements Flags { var Read = 1; var Write = 2; }");
		// A call the typer knows is pure keeps what a check narrowed: `name` stays a String across `contains`.
		flags.update("Uses.hx", "class Uses { var name:Null<String> = \"a\"; public function new() {}\n"
			+ "public function allowed(p:Perm):Int { if (name != null && p.contains(Perm.Read)) return name.byteLength(); return 0; } }");
		var flagsMain = (value:Int) -> "function other():Int return " + value + ";\n"
			+ "function main():Int return new Uses().allowed(Perm.Read) + other();";
		flags.update("Main.hx", flagsMain(1));
		flags.compile("Main");
		flags.update("Main.hx", flagsMain(2));
		var flagsEdit = flags.compile("Main");
		for (name in flagsEdit.retyped)
			expect(!StringTools.startsWith(name, "Uses."), "an edit elsewhere retyped a caller of a flags helper: "
				+ flagsEdit.retyped);

		// A lambda is retyped with the function it is written in, and only then: editing `run` retypes the lambda inside it, while
		// editing `other` leaves it alone.
		var closures = new Compiler("stdlib");
		var closureSource = (body:String, otherValue:Int) -> "function apply(f:Int->Int, x:Int):Int return f(x);\n"
			+ "function run(a:Int):Int { return apply(function(v:Int):Int return "
			+ body
			+ ", 1); }\n"
			+ "function other():Int return "
			+ otherValue
			+ ";\n"
			+ "function main():Int return run(1) + other();";
		closures.update("Main.hx", closureSource("v + a", 1));
		closures.compile("Main");
		closures.update("Main.hx", closureSource("v * a", 1));
		var lambdaEdit = closures.compile("Main");
		expect(Lambdas.among(lambdaEdit.retyped, "Main.run") == 1,
			"editing a function retypes the lambda inside it: " + lambdaEdit.retyped);
		closures.update("Main.hx", closureSource("v * a", 2));
		var otherEdit = closures.compile("Main");
		expect(Lambdas.among(otherEdit.retyped, "Main.run") == 0,
			"editing another function leaves the lambda alone: " + otherEdit.retyped);

		// Package code is typed when the program reaches it. A copy of an interface default in a class nothing reaches is never
		// typed, which must not make it new on every edit elsewhere.
		var library = new Compiler("stdlib");
		library.update("lib/Reader.hx",
			"package lib; interface Reader { function next():Int; function twice():Int return next() * 2; }", null,
			null, true);
		library.update("lib/Source.hx", "package lib; class Source { public static function one():Int return 1; }\n"
			+ "private class Unread implements Reader { public function new() {} public function next():Int return 3; }",
			null, null, true);
		var librarySource = (value:Int) -> "function other():Int return " + value + ";\n"
			+ "function main():Int return lib.Source.one() + other();";
		library.update("Main.hx", librarySource(1));
		library.compile("Main");
		for (value in [2, 3]) {
			library.update("Main.hx", librarySource(value));
			var edited = library.compile("Main");
			for (entry in edited.invalidations)
				expect(!StringTools.startsWith(entry.artifact, "lib."),
					"an edit elsewhere invalidated package code nothing reaches: "
					+ edited.invalidations);
		}

		Sys.println("PASS: structured invalidation reasons");
	}

	static function expectReason(invalidations:Array<InvalidatedArtifact>, artifact:String, kind:InvalidationKind,
			cause:String):Void {
		for (entry in invalidations)
			if (entry.artifact == artifact)
				for (reason in entry.reasons)
					if (reason.kind == kind && reason.cause == cause)
						return;
		throw 'Missing invalidation $artifact <- $kind($cause): $invalidations';
	}

	/** That `invalidations` are of exactly the artifacts `expected`. */
	static function expectInvalidated(invalidations:Array<InvalidatedArtifact>, expected:Array<String>):Void {
		var names = [for (entry in invalidations) entry.artifact];
		names.sort(Reflect.compare);
		expected.sort(Reflect.compare);
		expect(names.join(",") == expected.join(","), 'invalidated $names, expected $expected: $invalidations');
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}

/** Counts the lambdas written in a function among `names`. */
private class Lambdas {
	public static function among(names:Array<String>, owner:String):Int {
		var count = 0;
		for (name in names)
			if (compiler.semantic.LambdaName.enclosing(name) == owner)
				count++;
		return count;
	}
}
