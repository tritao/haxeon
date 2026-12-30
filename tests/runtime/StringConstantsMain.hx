using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import compiler.types.Type.CompilerType;
import platform.HostFiles;
import std.process.Environment;

/**
 * A literal is a String object created once when the module loads, not a new one at each evaluation. A live module holds
 * its literals the same way (a patch adds the global of a literal it introduces; LiveStringConstantsPatchMain runs that).
 */
class StringConstantsMain {
	static final source = 'function main():Int { var phase = "target"; var total = 0; var before = allocated(); '
		+ 'for (i in 0...1000) { if (phase == "target") total++; if (phase != "bubble") total++; } '
		+ 'var used = allocated() - before; return used < 1000.0 && total == 2000 ? 42 : 1; }';

	static function main():Void {
		var fixed = new Compiler("stdlib");
		fixed.livePatching = false;
		fixed.registerNative("allocated", "std", "gc_total_allocated", [], CompilerType.TFloat);
		fixed.update("Main.hx", source);
		var fixedResult = fixed.compile("Main");
		if (fixedResult.artifact.hashLink().module.constants.length < 2)
			throw 'A build nothing patches should hold each literal as a constant, got ${fixedResult.artifact.hashLink().module.constants.length}';
		for (constant in fixedResult.artifact.hashLink().module.constants)
			if (constant.fields.length != 3)
				throw "A String constant has three fields (HlSymbolTable): its UTF-8 data, their byte length and its hash "
					+ "(0 until a map computes it)";
		var live = new Compiler("stdlib");
		live.livePatching = true;
		live.registerNative("allocated", "std", "gc_total_allocated", [], CompilerType.TFloat);
		live.update("Main.hx", source);
		var liveResult = live.compile("Main");
		// A live module also keeps the runtime helpers a fixed build prunes, with their messages: each literal the program's own
		// code holds is one constant in both.
		function texts(module:compiler.backend.hl.HlCode):Array<String>
			return [for (constant in module.constants) module.strings[constant.fields[0]]];
		var liveTexts = texts(liveResult.artifact.hashLink().module);
		for (text in texts(fixedResult.artifact.hashLink().module))
			if (liveTexts.filter(other -> other == text).length != 1)
				throw 'A live module should hold the literal "$text" as one constant, as a fixed one does: $liveTexts';
		HostFiles.writeBytes(Environment.arguments()[0], fixedResult.artifact.hashLink().hashLinkBytes().toBytes());
	}
}
