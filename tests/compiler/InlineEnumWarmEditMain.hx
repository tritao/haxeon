using compiler.compilation.BackendArtifact.BackendArtifacts;

import compiler.CompileOptions;
import compiler.Compiler;
import compiler.Compiler.CompileResult;
import compiler.ir.IrSymbol;
import compiler.ir.passes.enums.IrInlineEnumLowering.IrInlineEnumLoweringPass;

/**
 * Inline enum storage is a summary (which enums are stored inline, and each one's layout) and a rewrite of each function that
 * reads the summary of the enums it names, one by one (`IrInlineEnumLoweringPass`). So a warm build after an edit that changes no
 * enum's storage lowers only the edited function again, and one after an edit of one enum's cases lowers again the functions
 * that name that enum but not those that name only another. What the lowering reads of the declarations (`IrInlineEnumSetup`) is
 * last build's after the first edit, and made again after the second. Each warm module is a fresh build's, as it is and checking
 * its reuse.
 */
class InlineEnumWarmEditMain {
	static final shapeSource = "enum Shape { Circle(radius:Int); Square(side:Int); }";
	static final toneSource = "enum Tone { Soft(level:Int); Loud(level:Int, echo:Int); }";
	static final areaSource =
		"class Area { public static function of(shape:Shape):Int return switch shape { case Circle(radius): 3 * radius * radius; case Square(side): side * side; }; }";
	static final volumeSource =
		"class Volume { public static function of(tone:Tone):Int return switch tone { case Soft(level): level; case Loud(level, echo): level + echo; }; }";
	static final plainSource = "class Plain { public static function next(n:Int):Int return n + 1; }";
	static final mainSource =
		"class Main { static function main():Int return Area.of(Circle(2)) + Area.of(Square(3)) + Volume.of(Loud(1, 2)) + Plain.next(4); }";

	static function initialSources():Map<String, String>
		return [
			"Shape.hx" => shapeSource,
			"Tone.hx" => toneSource,
			"Area.hx" => areaSource,
			"Volume.hx" => volumeSource,
			"Plain.hx" => plainSource,
			"Main.hx" => mainSource
		];

	static function main():Void {
		var failures:Array<String> = [];
		edit(failures, "a body edit that changes no enum", files -> files.set("Plain.hx",
			StringTools.replace(plainSource, "n + 1", "n + 2")), ["Plain.next"], [
				"Area.of",
				"Volume.of"
			], true);
		edit(failures, "an edit of one enum's cases", files -> {
			files.set("Tone.hx", StringTools.replace(toneSource, "echo:Int); }", "echo:Int); Muted(echo:Int); }"));
			files.set("Volume.hx",
				StringTools.replace(volumeSource, "level + echo; }", "level + echo; case Muted(echo): echo; }"));
		}, ["Volume.of"], ["Area.of", "Plain.next"], false);
		if (failures.length > 0)
			throw failures.join("\n");
		Sys.println("PASS: a warm build lowers again only the functions that read an inline enum summary that changed, against last build's setup while the declarations are the same");
	}

	/**
	 * Builds the sources, applies `change` and builds again in the same session: the lowering of each function of `lowered` is
	 * made again, and that of each of `kept` is last build's, and the setup is last build's when `keepsSetup`. Then the same
	 * checking its reuse, comparing only the bytes.
	 */
	static function edit(failures:Array<String>, label:String, change:Map<String, String>->Void, lowered:Array<String>,
			kept:Array<String>, keepsSetup:Bool):Void {
		for (check in [false, true])
			try {
				var files = initialSources(), session = newCompiler(files, check), first = session.compile("Main");
				for (name in ["Shape", "Tone"])
					if (!Lambda.exists(first.ir.enums, entry -> entry.name == name && entry.inlineStorage != null))
						throw 'the enum $name is not stored inline';
				var setup = session.sessionScope.stageMemos.inlineEnumSetup.value(0);
				if (setup == null)
					throw 'the session keeps no inline enum setup';
				change(files);
				for (path => text in files)
					session.update(path, text);
				session.addSourceRoot("stdlib");
				var before = session.state.queries.revision,
					warm = session.compile("Main"),
					fresh = newCompiler(files, false).compile("Main");
				var warmBytes = warm.artifact.hashLink().hashLinkBytes().flatten(),
					freshBytes = fresh.artifact.hashLink().hashLinkBytes().flatten();
				if (warmBytes.compare(freshBytes) != 0)
					throw 'the warm module differs from a fresh one (${warmBytes.length} and ${freshBytes.length} bytes)';
				if (!check) {
					if ((session.sessionScope.stageMemos.inlineEnumSetup.value(0) == setup) != keepsSetup)
						throw keepsSetup ? 'the inline enum setup was made again, though no declaration changed'
							: 'the inline enum setup was kept, though an enum changed';
					for (name in lowered)
						if (!loweredSince(session, warm, name, before))
							throw '$name was not lowered again';
					for (name in kept)
						if (loweredSince(session, warm, name, before))
							throw '$name was lowered again, though no inline enum it names changed';
				}
			} catch (error:Dynamic) {
				failures.push(label + (check ? ", checked" : "") + ": " + Std.string(error));
			}
	}

	/** Whether the inline enum lowering of the function of `warm`'s program named `name` was made after revision `before`. */
	static function loweredSince(session:Compiler, warm:CompileResult, name:String, before:Int):Bool {
		var fn = Lambda.find(warm.ir.functions,
			fn -> fn.name == name || StringTools.endsWith(fn.name, "." + name)
			|| StringTools.endsWith(fn.name, ":" + name));
		if (fn == null)
			throw 'the program has no function $name';
		var memos = session.sessionScope.stageMemos.stage(IrInlineEnumLoweringPass.STAGE).functions,
			slot = memos.slotOf(IrSymbol.of(name).functionKey());
		if (slot < 0)
			slot = memos.slotOf(IrSymbol.of(fn.name).functionKey());
		if (slot < 0)
			throw 'the inline enum lowering keeps no memo of $name';
		return memos.computedIn(slot) > before;
	}

	/** Inlining is off, so each function keeps its own body and reads the summary of the enums it names itself. */
	static function newCompiler(files:Map<String, String>, check:Bool):Compiler {
		var session = new Compiler("stdlib");
		session.livePatching = false;
		session.options = new CompileOptions({inlining: false, checkReuse: check});
		session.addSourceRoot("stdlib");
		for (path => text in files)
			session.update(path, text);
		return session;
	}
}
