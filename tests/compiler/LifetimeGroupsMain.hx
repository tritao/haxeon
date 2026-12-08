import compiler.Frontend;
import compiler.core.Diagnostic.CompileError;
import compiler.semantic.GeneratedNames;
import compiler.semantic.LifetimeGroups;

/**
 * Lifetime groups (docs/adr/0037): `@:lifetime(group)` on a declaration is checked (one group name, one group a
 * declaration, at most `LifetimeGroups.LIMIT` groups), and a generic class's specializations take its group.
 */
class LifetimeGroupsMain {
	static function main():Void {
		expectError("a group that is not a name", "@:lifetime(1) class Node { public function new() {} } ",
			"@:lifetime takes one group name, as in @:lifetime(syntax)", "@:lifetime(1)");
		expectError("two groups on one declaration",
			"@:lifetime(tree) @:lifetime(scratch) class Node { public function new() {} } ",
			"`Node` names two lifetime groups, `tree` and `scratch`", "@:lifetime(scratch)");
		var nine = [for (i in 0...LifetimeGroups.LIMIT + 1) '@:lifetime(g$i) class C$i { public function new() {} } ']
			.join("");
		expectError("one group past the limit", nine,
			"A program names at most 8 lifetime groups; it names 9 (`g0`, `g1`, `g2`, `g3`, `g4`, `g5`, `g6`, `g7`, `g8`)",
			"@:lifetime(g8)");
		// Groups change no program: a grouped class, generic and not, compiles and runs as any other.
		Frontend.compile("@:lifetime(tree) class Node { public final next:Null<Node>; public function new(next) this.next = next; } "
			+ "@:lifetime(tree) class Pair<T> { public final value:T; public function new(value:T) this.value = value; } "
			+ "function main():Int { var node = new Node(new Node(null)); return new Pair(2).value + (node.next == null ? 1 : 0); }");
		var groups = ["Pair" => "tree"],
			specialization =
				GeneratedNames.specialization(GeneratedNames.specializationKey(GeneratedNames.ownerOrigin("Pair"),
				"legacy", "Int"));
		expect(LifetimeGroups.groupOf(groups, specialization) == "tree",
			"a specialization takes its declaration's group");
		expect(LifetimeGroups.groupOf(groups, "Pairs") == null, "a type names a group only by its own declaration");
		Sys.println("PASS: lifetime groups are checked, and a generic class's specializations take its group");
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	/** Expects `message` at the first occurrence of `at` in the source. */
	static function expectError(label:String, declarations:String, message:String, at:String):Void {
		var source = declarations + "function main():Int return 0;";
		try {
			Frontend.compile(source);
		} catch (error:CompileError) {
			if (error.diagnostic.message != message)
				throw '$label: expected "$message", got ${error.diagnostic.format()}';
			if (error.diagnostic.span.start != source.indexOf(at))
				throw '$label: expected the error at "$at" (${source.indexOf(at)}), got ${error.diagnostic.format()}';
			return;
		}
		throw '$label: the source was expected not to compile';
	}
}
