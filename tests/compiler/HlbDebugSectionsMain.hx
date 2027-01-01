import compiler.Compiler;
import compiler.Frontend;
import compiler.backend.hl.HlModuleReader;
import compiler.backend.hl.HlStaticLink;
import compiler.backend.hl.HlWriter;
import compiler.backend.hl.lower.HlLower;
import compiler.ir.passes.IrInliner;
import compiler.ir.pipeline.TargetProfile;
import compiler.query.QueryStore.StoredQueries;
import std.bytes.Bytes;

using compiler.compilation.BackendArtifacts;

/**
 * The inline-frames debug section (HLB_DEBUG_SECTIONS.md, 5:1 and 5:2): nested inlined calls are an ordered chain with their
 * call sites and variables, in a module written whole, in a build of module sections, after warm edits, and after a restart
 * from the stored lowering.
 */
class HlbDebugSectionsMain {
	static inline final IDENTITY = "hlb-debug-sections";

	/** `outer` calls `middle`, which calls `innermost`; each is a declared `inline` function. */
	static final PROGRAM = [
		"inline function innermost(value:Int):Int {",
		"	var doubled = value * 2;",
		"	return doubled + 1;",
		"}",
		"inline function middle(amount:Int):Int {",
		"	var shifted = innermost(amount) + 3;",
		"	return shifted;",
		"}",
		"function seed():Int return 20;",
		"function main():Int {",
		"	var first = middle(seed());",
		"	var second = middle(seed() + 1);",
		"	return first + second == 92 ? 42 : first + second;",
		"}",
		""
	].join("\n");

	static function main():Void {
		var dense = denseFrames();
		expectNested("a module written whole", dense);
		println("PASS: a module written whole records nested inline frames and their variables");

		var sectioned = sectionedFrames(compiler([]), PROGRAM);
		expectNested("a module of sections", sectioned);
		println("PASS: a build of module sections records the same inline frames");

		var warm = compiler([]);
		expect(sectionedFrames(warm, PROGRAM) == sectioned, "a second build of the same text records the same frames");
		for (edited in ["// Moved.\n\n" + PROGRAM, PROGRAM.replace("doubled + 1", "doubled + 5"), PROGRAM]) {
			var cold = sectionedFrames(compiler([]), edited), again = sectionedFrames(warm, edited);
			expect(again == cold, 'a warm build records the frames a cold build does:\n$again\n---\n$cold');
		}
		println("PASS: warm builds record the inline frames cold builds do");

		var first = compiler([]);
		sectionedFrames(first, PROGRAM);
		var store = first.state.queries.save(IDENTITY, true).bytes(),
			edited = PROGRAM.replace("return 20", "return 19 + 1"),
			restarted = compiler([store]);
		expect(restarted.storeLoaded, "the store failed to load on restart");
		restarted.update("Main.hx", edited);
		var result = restarted.compile("Main"),
			reused = result.metrics.linkedFunctions,
			after = describe(HlStaticLink.link(result.artifact.hashLink().hashLinkBytes().toBytes())),
			cold = sectionedFrames(compiler([]), edited);
		expect(reused > 0, "the restarted build reused no stored lowering");
		expect(after == cold, 'a restarted build records the frames a cold build does:\n$after\n---\n$cold');
		println("PASS: stored lowering keeps inline frames across a restart");
	}

	static function compiler(segments:Array<Bytes>):Compiler {
		var made = new Compiler("stdlib", null, null,
			segments.length == 0 ? null : new StoredQueries(IDENTITY, segments));
		made.livePatching = false;
		return made;
	}

	static function denseFrames():String {
		var built = Frontend.compileWithSources(PROGRAM);
		IrInliner.run(built.program, TargetProfile.hashLink);
		return describe(HlWriter.encode(HlLower.lower(built.program, null, built.sources)));
	}

	static function sectionedFrames(session:Compiler, source:String):String {
		session.update("Main.hx", source);
		return describe(HlStaticLink.link(session.compile("Main").artifact.hashLink().hashLinkBytes().toBytes()));
	}

	/**
	 * The inline frames of `main`, as text: each run of opcodes by the chain of its frames, innermost first, with the line each
	 * was called at, then each frame's variables.
	 */
	static function describe(bytes:Bytes):String {
		var module = HlModuleReader.read(bytes), main = -1, frames = null;
		for (section in module.sections) {
			if (section.kind == HlWriter.FUNCTION_IDENTITIES)
				for (identity in HlModuleReader.functionIdentities(section.payload))
					if (identity.displayName == "main")
						main = identity.functionIndex;
			if (section.kind == HlWriter.INLINE_FRAMES && section.version == 1)
				frames = HlModuleReader.inlineFrames(section.payload);
		}
		if (frames == null)
			throw "the module has no inline frames section";
		var table = frames;
		for (entry in table.functions) {
			if (entry.functionIndex != main)
				continue;
			function chain(index:Int):String {
				var frame = entry.frames[index], call = frame.call;
				if (call == null)
					throw "an inline frame names no call site";
				return table.names[frame.name].replace("Main.", "") + "@" + call.line
					+ (frame.parent == 0 ? "" : " < " + chain(frame.parent - 1));
			}
			var lines:Array<String> = [], end = 0, registers = 0;
			for (fn in module.functions)
				if (fn.functionIndex == main) {
					end = fn.instructions.length;
					registers = fn.registers.length;
				}
			var previous = 0;
			for (range in entry.ranges) {
				expect(range.count > 0 && range.first >= previous && range.first + range.count <= end,
					"inline runs are ordered and within the function");
				previous = range.first + range.count;
				lines.push("run " + chain(range.frame));
			}
			var variables:Array<String> = [];
			for (variable in entry.variables) {
				expect(variable.register < registers && variable.position < end,
					"an inline variable names the function's own");
				variables.push(table.names[variable.name] + " of " + chain(variable.frame));
			}
			std.Comparison.sort(variables);
			return lines.concat(variables).join("\n");
		}
		throw "main has no inline frames";
	}

	static function expectNested(label:String, frames:String):Void {
		for (expected in [
			// The innermost frame first, then the call in `middle`, then the two calls in `main`.
			"run innermost@6 < middle@11",
			"run innermost@6 < middle@12",
			"run middle@11",
			"value of innermost@6 < middle@11",
			"doubled of innermost@6 < middle@11",
			"amount of middle@11",
			"shifted of middle@11",
			"amount of middle@12"
		])
			expect(frames.contains(expected), '$label misses "$expected":\n$frames');
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
