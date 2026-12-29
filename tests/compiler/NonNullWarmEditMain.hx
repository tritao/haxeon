using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.NullSafetyRule;
import compiler.backend.hl.HlCode;
import compiler.backend.hl.HlFunction.HlInstruction;

/**
 * A field never null once constructed, or an argument never null on entry (`IrNonNullFields`), lets a reader drop the null check
 * of the value. An edit of another function that stores null in the field, or passes null for the argument, makes it nullable: a
 * warm build must lower the reader again, though the reader did not change, because the fact it read (`HlLoweringView.nonNull`,
 * `HlLoweringView.nonNullArguments`) has another print, and give the bytes of a fresh build.
 */
class NonNullWarmEditMain {
	static final nodeSource =
		"class Node { public var label:String; public var count:Int; public function new() { label = \"n\"; count = 0; } }";

	/** `read` is recursive so it is not inlined: the reader stays a function of its own that the edit does not touch. */
	static final readerSource =
		"class Reader { public static function read(node:Node, n:Int):Int return n > 0 ? read(node, n - 1) : node.label.byteLength(); }";

	/** The second store's receiver is proven by the first, so the edit adds no null check of its own. */
	static final writerSource =
		"class Writer { public static function write(node:Node):Void { node.count = node.count + 1; } }";

	static final mainSource =
		"class Main { static function main():Int { var node = new Node(); Writer.write(node); return Reader.read(node, 1) == 1 ? 42 : 1; } }";

	/** `Reader.read`'s only callers pass a fresh node or its own argument, until the edit passes one that may be null. */
	static final callerSource =
		"class Caller { public static function call(fresh:Bool):Int return Reader.read(new Node(), fresh ? 1 : 2); }";

	static final callerMainSource =
		"class Main { static function main():Int return Caller.call(true) == 1 ? 42 : 1; }";

	static function main():Void {
		for (check in [false, true]) {
			edit([
				"Node.hx" => nodeSource,
				"Reader.hx" => readerSource,
				"Writer.hx" => writerSource,
				"Main.hx" => mainSource
			],
				"Writer.hx", "node.count = node.count + 1;", "node.count = node.count + 1; node.label = null;", check,
				"field");
			edit([
				"Node.hx" => nodeSource,
				"Reader.hx" => readerSource,
				"Caller.hx" => callerSource,
				"Main.hx" => callerMainSource
			], "Caller.hx", "new Node()", "fresh ? new Node() : null", check, "argument");
		}
		Sys.println("PASS: an edit that makes a field or an argument nullable lowers its unchanged readers again");
	}

	/** Builds `files`, replaces `from` by `to` in `path`, and compares the warm build with a fresh one. */
	static function edit(files:Map<String, String>, path:String, from:String, to:String, check:Bool, what:String):Void {
		var compiler = newCompiler(files);
		compiler.options = new CompileOptions({checkReuse: check, nullSafety: [new NullSafetyRule("", Off)]});
		var first = compiler.compile("Main").artifact.hashLink().module;
		// First change only a literal. The lowering facts carry over until the next edit changes nullability.
		var main = StringTools.replace(files.get("Main.hx") ?? "", "? 42 :", "? 43 :");
		files.set("Main.hx", main);
		compiler.update("Main.hx", main);
		compiler.addSourceRoot("stdlib");
		var unchangedFacts = compiler.compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
		if (unchangedFacts.compare(newCompiler(files).compile("Main").artifact.hashLink().hashLinkBytes().toBytes())
			!= 0)
			throw 'a literal edit with unchanged $what facts differs from a fresh build';
		files.set(path, StringTools.replace(files.get(path) ?? "", from, to));
		compiler.update(path, files.get(path) ?? "");
		compiler.addSourceRoot("stdlib");
		var warmBuild = compiler.compile("Main").artifact.hashLink(),
			freshBuild = newCompiler(files).compile("Main").artifact.hashLink(),
			warm = warmBuild.module,
			fresh = freshBuild.module;
		var label = ' ($what${check ? ", checked" : ""})';
		if (nullChecks(fresh) <= nullChecks(first))
			throw 'the edit made no read checked$label: ${nullChecks(first)} null checks before, ${nullChecks(fresh)} after';
		if (nullChecks(warm) != nullChecks(fresh))
			throw 'the warm build kept the reader lowered with the value never null$label: ${nullChecks(warm)} null checks, a fresh build has ${nullChecks(fresh)}';
		var warmBytes = warmBuild.hashLinkBytes().toBytes(), freshBytes = freshBuild.hashLinkBytes().toBytes();
		if (warmBytes.compare(freshBytes) != 0)
			throw 'the warm module differs from a fresh one$label (${warmBytes.length} and ${freshBytes.length} bytes)';
	}

	static function nullChecks(code:HlCode):Int {
		var count = 0;
		for (fn in code.functions)
			for (instruction in fn.opcodes)
				switch instruction {
					case NullCheck(_):
						count++;
					default:
				}
		return count;
	}

	static function newCompiler(files:Map<String, String>):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.options = new CompileOptions({nullSafety: [new NullSafetyRule("", Off)]});
		compiler.addSourceRoot("stdlib");
		for (path => text in files)
			compiler.update(path, text);
		return compiler;
	}
}
