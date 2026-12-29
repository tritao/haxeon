import compiler.Compiler;
import compiler.Frontend;
import compiler.backend.c.CBuildManifest;
import compiler.backend.hl.HlCode.HlTypeDef;
import compiler.backend.hl.HlModuleReader;
import compiler.backend.hl.HlWriter;
import compiler.backend.hl.lower.HlLower;
import compiler.compilation.BackendArtifact.BackendArtifacts;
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
		// Groups change no program: a grouped class, private class, generic class and enum compile and encode into HLB sections.
		var source =
			"@:lifetime(tree) class Node { public final next:Null<Node>; public function new(next) this.next = next; } "
			+ "@:lifetime(tree) private class Hidden { public final v:Int; public function new(v) this.v = v; } "
			+ "@:lifetime(tree) class Pair<T> { public final value:T; public function new(value:T) this.value = value; } "
			+ "@:lifetime(shape) enum Branch { Empty; Leaf(v:Int); } "
			+ "@:noInline function box(v:Int):Pair<Int> return new Pair(v); "
			+ "function main():Int { var node = new Node(new Node(null)); var hidden = new Hidden(3); "
			+ "var leaf = switch Branch.Leaf(4) { case Leaf(v): v; case Empty: 0; }; "
			+ "return box(2).value + hidden.v + leaf + (node.next == null ? 1 : 0); }";
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", source);
		var result = compiler.compile("Main");
		var hl = BackendArtifacts.hashLink(result.artifact);
		var groupsByName:Map<String, Array<String>> = [];
		function typeName(index:Int):String {
			return switch hl.module.types[index] {
				case Object(name, _, _, _, _, _, _, _) | Structure(name, _, _, _, _, _) | Enum(name, _, _):
					hl.module.strings[name];
				default: "";
			};
		}
		for (entry in hl.module.typeLifetimes)
			groupsByName.set(entry.group, [for (id in entry.types) typeName(id)]);
		var treeTypes = groupsByName.get("tree");
		var shapeTypes = groupsByName.get("shape");
		expect(treeTypes != null && treeTypes.indexOf("Node") >= 0, "public class carries its lifetime group");
		expect(treeTypes != null && treeTypes.indexOf("_Main.Hidden") >= 0,
			"private class carries its lifetime group");
		var hasPairSpec = treeTypes != null
			&& [for (name in treeTypes) if (GeneratedNames.ownerSpecializationDeclaration(name) == "Pair") name]
			.length > 0;
		expect(hasPairSpec || (treeTypes != null && treeTypes.indexOf("Pair") >= 0),
			"emitted generic specialization or class carries its declaration lifetime group");
		expect(shapeTypes != null && shapeTypes.indexOf("Branch") >= 0, "enum carries its lifetime group");
		var lowered = HlLower.lower(result.ir);
		lowered.assignLifetimes(name -> LifetimeGroups.groupOf(compiler.state.lifetimeGroups, name));
		var encoded = HlModuleReader.read(HlWriter.encode(lowered));
		expect([for (section in encoded.sections) if (section.kind == HlWriter.LIFETIME_GROUPS) section].length == 1,
			"dense HLB module carries LIFETIME_GROUPS debug section");
		var hlc = new Compiler("stdlib");
		hlc.configure("hlc", "hlc", ["target=hlc"]);
		hlc.update("Main.hx", source);
		var hlcResult = hlc.compile("Main");
		var hlcFiles = BackendArtifacts.c(hlcResult.artifact).files;
		expect(hlcFiles.length > 0, "HLC target builds with lifetime groups");
		var manifestA = CBuildManifest.computeDigest(result.ir, true, "sources", ["Node" => "tree"]);
		var manifestB = CBuildManifest.computeDigest(result.ir, true, "sources", ["Node" => "other"]);
		expect(manifestA.first != manifestB.first || manifestA.second != manifestB.second
			|| manifestA.third != manifestB.third || manifestA.fourth != manifestB.fourth,
			"CBuildManifest digest covers lifetimeGroups");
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
			if (error.diagnostic.span.start != source.utf8Bytes().indexOf(at))
				throw '$label: expected the error at "$at" (${source.utf8Bytes().indexOf(at)}), got ${error.diagnostic.format()}';
			return;
		}
		throw '$label: the source was expected not to compile';
	}
}
