using compiler.compilation.BackendArtifact.BackendArtifacts;

import compiler.Compiler;
import runtime.ValueText;
import std.Exception;
import std.code.LoadedModule;
import std.code.Patch;
import std.memory.Collector;

/**
 * Patched functions store new blocks into objects older than the patch, in every way compiled code stores one: a field, an
 * array element, a structure's field in an array, a closure and the variable it captures, an enum's payload, a field added by
 * the patch, and an exception a handler keeps. Garbage between the stores and the reads makes collections run, so a store the
 * new code makes without the write barrier loses its value to a young collection (tests/integration/test-gc-young-jit.sh runs
 * this with young collections switching on and off and each checked against a full mark).
 */
class YoungPatchedStoresMain {
	static final ROUNDS = 40;

	static function program(version:Int, added:Bool):String
		return "enum Held { None; Some(leaf:Leaf, count:Int); }\n"
			+ "class Leaf {\n  public final text:String;\n  public function new(text:String) this.text = text;\n}\n"
			+ "struct Slot { public var leaf:Leaf; public var number:Int; }\n"
			+ "class Node {\n"
			+ "  public var leaf:Leaf = new Leaf(\"\");\n"
			+ "  public var leaves:Array<Leaf> = [new Leaf(\"\"), new Leaf(\"\")];\n"
			+ "  public var slots:Array<Slot> = [new Slot(new Leaf(\"\"), 0)];\n"
			+ "  public var held:Held = None;\n"
			+ "  public var failure:Null<std.Exception> = null;\n"
			+ "  public var read:Void->String = () -> \"\";\n"
			+ "  public var write:String->Void = text -> {};\n"
			+ (added ? "  public var extra:Array<Leaf> = [new Leaf(\"extra\")];\n" : "")
			+ "  public function new() {}\n"
			+ "}\n"
			+ "class State {\n  public static final nodes:Array<Node> = [for (_ in 0...200) new Node()];\n  public static var garbage:Array<Leaf> = [];\n}\n"
			+ "function fail(text:String):Void throw new std.Exception(text);\n"
			+ "function store(round:Int):Void {\n"
			+ "  for (i in 0...State.nodes.length) {\n"
			+ '    final node = State.nodes[i], tag = "v$version " + round + " " + i;\n'
			+ "    node.leaf = new Leaf(\"field \" + tag);\n"
			+ "    node.leaves[i % 2] = new Leaf(\"array \" + tag);\n"
			+ "    node.slots[0].leaf = new Leaf(\"slot \" + tag);\n"
			+ "    node.held = Some(new Leaf(\"enum \" + tag), i);\n"
			+ "    var captured = new Leaf(\"\");\n"
			+ "    node.read = () -> captured.text;\n"
			+ "    node.write = text -> captured = new Leaf(text);\n"
			+ "    try fail(\"error \" + tag) catch (error:std.Exception) node.failure = error;\n"
			+ (added ? "    node.extra[0] = new Leaf(\"extra \" + tag);\n" : "")
			+ "  }\n"
			+ "}\n"
			+ "function waste():Void State.garbage = [for (i in 0...6000) new Leaf(\"garbage \" + i)];\n"
			+ "function same(got:Null<String>, want:String):Int return got == want ? 0 : 1;\n"
			+ "function check(round:Int):Int {\n"
			+ "  var wrong = 0;\n"
			+ "  for (i in 0...State.nodes.length) {\n"
			+ '    final node = State.nodes[i], tag = "v$version " + round + " " + i;\n'
			+ "    wrong += same(node.leaf.text, \"field \" + tag);\n"
			+ "    wrong += same(node.leaves[i % 2].text, \"array \" + tag);\n"
			+ "    wrong += same(node.slots[0].leaf.text, \"slot \" + tag);\n"
			+ "    wrong += switch node.held { case Some(leaf, _): same(leaf.text, \"enum \" + tag); case None: 1; };\n"
			+ "    wrong += same(node.read(), \"captured \" + tag);\n"
			+ "    wrong += same(node.failure?.message, \"error \" + tag);\n"
			+ (added ? "    wrong += same(node.extra[0].text, \"extra \" + tag);\n" : "")
			+ "  }\n"
			+ "  return wrong;\n"
			+ "}\n"
			+ "function run():Int {\n"
			+ '  var wrong = 0;\n  for (round in 0...$ROUNDS) {\n'
			+ "    store(round);\n    waste();\n"
			+ '    for (i in 0...State.nodes.length) State.nodes[i].write("captured v$version " + round + " " + i);\n'
			+ "    waste();\n    wrong += check(round);\n  }\n"
			+ "  return wrong;\n"
			+ "}\n"
			+ "function main():Int return run();\n";

	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = true;
		compiler.update("Main.hx", program(0, false));
		var build = compiler.compile("Main"),
			live = LoadedModule.load(build.artifact.hashLink().hashLinkBytes().toBytes(),
				build.artifact.hashLink().runtimeIdentity).unwrap(),
			before = Collector.collections();
		check(live, "loading");
		for (version in 1...5) {
			// The third edit adds a field: the patch migrates the objects made before it.
			compiler.update("Main.hx", program(version, version >= 3));
			var changed = compiler.compile("Main");
			if (changed.requiresReload || changed.artifact.hashLink().patchBytes == null)
				throw new Exception('Edit $version required a reload: ${[for (reason in changed.reloadReasons) ValueText.of(reason)].join(", ")}');
			live.apply(new Patch(build.revision, changed.revision,
				Needed.present(changed.artifact.hashLink().patchBytes, "patch bytes"),
				changed.changedFunctions)).unwrap();
			build = changed;
			check(live, 'patch $version');
		}
		if (Collector.collections() == before)
			throw new Exception("No collection ran, so nothing was tested");
		live.dispose();
		println("PASS: values patched code stored into older objects survive collections");
	}

	static function check(live:LoadedModule, label:String):Void {
		var wrong = live.callInt(live.requireFunctionId("Main.run"));
		if (wrong != 0)
			throw new Exception('After $label $wrong stored values were lost');
	}
}
