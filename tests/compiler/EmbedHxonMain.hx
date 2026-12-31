import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTarget;
import compiler.backend.BackendTargets;
import compiler.backend.wasm.WasmBackend;
import compiler.core.Diagnostic.CompileError;
import compiler.core.EmbeddedText;
import compiler.core.Paths;
import platform.HostFiles;
import runtime.SystemRandom;
import std.Exception;
import std.bytes.Bytes;
import std.process.Environment;
import std.time.Clock;

using compiler.compilation.BackendArtifact.BackendArtifacts;

/**
 * End-to-end verification of `Embed.hxon<T>("path.hxon")` and type-inferred `final x:T = Embed.hxon("path.hxon")`:
 * schema annotations (`@:Block`, `@:Labels`, `BlockHeader`, `@:rename`, `@:Choice`, `@:Range`, `@:Quantity`,
 * `@:Reference`), optional/`Null<T>`/default fields, nested child blocks, arrays, records, typedefs, enums, constant
 * folding, transitive `import`, zero raw `.hxon` text in HL and Wasm-GC output, compile-time `file:line:col` errors,
 * and incremental cache invalidation when embedded or imported `.hxon` files change on disk.
 */
class EmbedHxonMain {
	static final BLOCK_HEADER = "package std.schema;\n"
		+ "struct BlockHeader {\n"
		+ "\tpublic final kind:String;\n"
		+ "\tpublic final labels:Array<String>;\n"
		+ "\tpublic final id:Null<String>;\n"
		+ "}\n";

	static final ANNOTATIONS = "package schema;\n"
		+ "@:annotation struct Block { public var kind:String; }\n"
		+ "@:annotation struct Labels { public var count:Int; }\n"
		+ "@:annotation struct Choice { public var values:String; }\n"
		+ "@:annotation struct Range { public var min:Float; public var max:Float; }\n"
		+ "@:annotation struct Quantity { public var dimension:String; }\n"
		+ "@:annotation struct Reference { public var kind:String; }\n";

	static final SHARED_TYPES = "import schema.*;\n"
		+ "import std.schema.BlockHeader;\n"
		+ "\n"
		+ "enum Material:String { Steel = \"steel\"; Aluminum = \"aluminum\"; }\n"
		+ "enum Axis:Int { X = 0; Y = 1; Z = 2; }\n"
		+ "enum Side { Left; Right; }\n"
		+ "\n"
		+ "abstract Length(Float) {\n"
		+ "\tpublic static inline final DIMENSION = \"length\";\n"
		+ "\tunit m = 1.0;\n"
		+ "\tunit mm = 0.001;\n"
		+ "\tinline function new(v:Float) this = v;\n"
		+ "\tpublic inline function toMeters():Float return this;\n"
		+ "}\n"
		+ "\n"
		+ "typedef Vec3 = {\n"
		+ "\tvar x:Float;\n"
		+ "\tvar y:Float;\n"
		+ "\t?z:Float;\n"
		+ "}\n"
		+ "\n"
		+ "@:Block(\"bolt\")\n"
		+ "@:Labels(1)\n"
		+ "struct Bolt {\n"
		+ "\tpublic final header:BlockHeader;\n"
		+ "\tpublic final diameter:Length;\n"
		+ "\t@:Choice(\"hex, socket\")\n"
		+ "\tpublic final head:String = \"hex\";\n"
		+ "\t@:Range(1, 100)\n"
		+ "\tpublic final count:Int;\n"
		+ "}\n"
		+ "\n"
		+ "@:Block(\"part\")\n"
		+ "@:Labels(1)\n"
		+ "struct Part {\n"
		+ "\tpublic final header:BlockHeader;\n"
		+ "\tpublic final material:Material;\n"
		+ "\tpublic final axis:Axis;\n"
		+ "\tpublic final side:Side;\n"
		+ "\t@:rename(\"part_density\")\n"
		+ "\t@:Quantity(\"density\")\n"
		+ "\tpublic final density:Float;\n"
		+ "\t@:Reference(\"bolt\")\n"
		+ "\tpublic final fastener:Null<String>;\n"
		+ "\tpublic final origin:Vec3;\n"
		+ "\tpublic final tags:Array<String>;\n"
		+ "\tpublic final note:Null<String>;\n"
		+ "\tpublic final scale:Float = 2.0;\n"
		+ "\tpublic final bolt:Array<Bolt>;\n"
		+ "}\n"
		+ "\n"
		+ "@:Block(\"assembly\")\n"
		+ "@:Labels(1)\n"
		+ "struct Assembly {\n"
		+ "\tpublic final header:BlockHeader;\n"
		+ "\tpublic final active:Bool;\n"
		+ "\tpublic final computed:Float;\n"
		+ "\tpublic final part:Array<Part>;\n"
		+ "}\n"
		+ "\n"
		+ "typedef SimpleItem = {\n"
		+ "\tvar title:String;\n"
		+ "\tvar weight:Int;\n"
		+ "\t?tag:String;\n"
		+ "}\n";

	static final MAIN_SOURCE = "import Types.*;\n"
		+ "final EXPLICIT = Embed.hxon<Assembly>(\"data/assembly.hxon\");\n"
		+ "final INFERRED:Assembly = Embed.hxon(\"data/assembly.hxon\");\n"
		+ "final ITEMS:Array<SimpleItem> = Embed.hxon(\"data/items.hxon\");\n"
		+ "\n"
		+ "function approx(a:Float, b:Float):Bool return Math.abs(a - b) < 1e-6;\n"
		+ "\n"
		+ "function main():Int {\n"
		+ "\t// Explicit and inferred root headers\n"
		+ "\tif (EXPLICIT.header.kind != \"assembly\") return 1;\n"
		+ "\tif (EXPLICIT.header.labels.length != 1 || EXPLICIT.header.labels[0] != \"frame\") return 2;\n"
		+ "\tif (EXPLICIT.header.id != \"asm-1\") return 3;\n"
		+ "\tif (INFERRED.header.kind != \"assembly\" || INFERRED.header.labels[0] != \"frame\") return 4;\n"
		+ "\t// Constant folding + boolean/conditional/unit arithmetic\n"
		+ "\tif (!EXPLICIT.active) return 5;\n"
		+ "\tif (!approx(EXPLICIT.computed, 15.0)) return 6;\n"
		+ "\t// Imported child blocks (main -> data/assembly.hxon -> parts/arm.hxon -> ../shared/bolt.hxon)\n"
		+ "\tif (EXPLICIT.part.length != 1) return 7;\n"
		+ "\tfinal p = EXPLICIT.part[0];\n"
		+ "\tif (p.header.labels[0] != \"arm\") return 8;\n"
		+ "\tif (p.material != Material.Steel) return 9;\n"
		+ "\tif (p.axis != Axis.Y) return 10;\n"
		+ "\tif (!p.side.match(Right)) return 11;\n"
		+ "\tif (!approx(p.density, 7850.0)) return 12;\n"
		+ "\tif (p.fastener != \"b1\") return 13;\n"
		+ "\tif (!approx(p.origin.x, 1.0) || !approx(p.origin.y, 2.5) || p.origin.z != null) return 14;\n"
		+ "\tif (p.tags.length != 2 || p.tags[0] != \"structural\" || p.tags[1] != \"cnc\") return 15;\n"
		+ "\tif (p.note != null) return 16;\n"
		+ "\tif (!approx(p.scale, 2.0)) return 17;\n"
		+ "\t// Transitive nested bolt block\n"
		+ "\tif (p.bolt.length != 1) return 18;\n"
		+ "\tfinal b = p.bolt[0];\n"
		+ "\tif (b.header.id != \"b1\" || b.header.labels[0] != \"m6\") return 19;\n"
		+ "\tif (!approx(b.diameter.toMeters(), 0.006)) return 20;\n"
		+ "\tif (b.head != \"socket\") return 21;\n"
		+ "\tif (b.count != 12) return 22;\n"
		+ "\t// Root Array<SimpleItem> typedef embedding\n"
		+ "\tif (ITEMS.length != 2) return 23;\n"
		+ "\tif (ITEMS[0].title != \"alpha\" || ITEMS[0].weight != 10 || ITEMS[0].tag != \"first\") return 24;\n"
		+ "\tif (ITEMS[1].title != \"beta\" || ITEMS[1].weight != 20 || ITEMS[1].tag != null) return 25;\n"
		+ "\treturn 42;\n"
		+ "}\n";

	static final ASSEMBLY_HXON = "// UNIQUE_HXON_COMMENT_MARKER_94827\n"
		+ "let base_tags = [\"structural\", \"legacy\", \"cnc\"]\n"
		+ "let scale_factor = 3\n"
		+ "assembly \"frame\" #asm-1 {\n"
		+ "\tlet allowed_sizes = [0.3cm, 1m]\n"
		+ "\tactive = (3mm in allowed_sizes) && !(false || false)\n"
		+ "\tcomputed = (true ? (2 + 3) : 99) * (if (1 < 2) scale_factor else 0)\n"
		+ "\timport \"parts/arm.hxon\"\n"
		+ "}\n";

	static final ARM_HXON = "// IMPORTED_ARM_COMMENT_88312\n"
		+ "part \"arm\" {\n"
		+ "\tlet cleaned_tags = base_tags - [\"legacy\"]\n"
		+ "\tmaterial = \"steel\"\n"
		+ "\taxis = 1\n"
		+ "\tside = \"Right\"\n"
		+ "\tpart_density = 7850kg/m3\n"
		+ "\tfastener = #b1\n"
		+ "\torigin = { x = 1, y = 2.5 }\n"
		+ "\ttags = cleaned_tags - [\"cnc\"] + [\"cnc\"]\n"
		+ "\tnote = null\n"
		+ "\timport \"../shared/bolt.hxon\"\n"
		+ "}\n";

	static final BOLT_HXON = "// TRANSITIVE_BOLT_COMMENT_55219\n"
		+ "bolt \"m6\" #b1 {\n"
		+ "\tdiameter = 6mm\n"
		+ "\thead = \"socket\"\n"
		+ "\tcount = 3 * 4\n"
		+ "}\n";

	static final ITEMS_HXON = "item {\n"
		+ "\ttitle = \"alpha\"\n"
		+ "\tweight = 10\n"
		+ "\ttag = \"first\"\n"
		+ "}\n"
		+ "item {\n"
		+ "\ttitle = \"beta\"\n"
		+ "\tweight = 20\n"
		+ "}\n";

	static function main():Void {
		var work = makeTempDir("haxeon-embed-hxon-test");
		try {
			verifySuccessTargets(work);
			verifyDiagnostics(work);
			verifyIncrementalInvalidation(work);
			println("PASS: Embed.hxon");
		} catch (err:Exception) {
			removeTree(work);
			throw err;
		}
		removeTree(work);
	}

	static function verifySuccessTargets(work:String):Void {
		var root = Paths.join([work, "ok"]);
		write(root, "data/assembly.hxon", ASSEMBLY_HXON);
		write(root, "data/parts/arm.hxon", ARM_HXON);
		write(root, "data/shared/bolt.hxon", BOLT_HXON);
		write(root, "data/items.hxon", ITEMS_HXON);
		var mainPath = Paths.join([root, "Main.hx"]);

		// HashLink execution + zero-raw-HXON verification
		var hlCompiler = newCompiler(root, HashLink);
		hlCompiler.update("Main.hx", MAIN_SOURCE, null, mainPath);
		var hlResult = hlCompiler.compile("Main");
		var exit = GeneratedProgramRunner.exitCode(hlResult);
		expect(exit == 42, 'Embed.hxon HashLink test failed with exit code $exit');
		var hlBytes = hlResult.artifact.hashLink().sections.toBytes();
		assertNoRawHxon(hlBytes, "HashLink");

		// Wasm-GC compilation + zero-raw-HXON verification
		var wasmCompiler = newCompiler(root, WasmGc);
		wasmCompiler.update("Main.hx", MAIN_SOURCE, null, mainPath);
		var wasmResult = wasmCompiler.compile("Main");
		var wasmBytes = new WasmBackend().compile(wasmResult.ir, {target: WasmGc, debugNames: true}).bytes;
		expect(wasmBytes.length > 0, "Embed.hxon Wasm-GC emitted empty module");
		assertNoRawHxon(wasmBytes, "Wasm-GC");
	}

	static function assertNoRawHxon(bytes:Bytes, targetLabel:String):Void {
		for (marker in [
			"UNIQUE_HXON_COMMENT_MARKER_94827",
			"IMPORTED_ARM_COMMENT_88312",
			"TRANSITIVE_BOLT_COMMENT_55219",
			"parts/arm.hxon",
			"../shared/bolt.hxon",
			"$embed-hxon",
			"7850kg/m3"
		]) {
			expect(!containsAscii(bytes, marker),
				'$targetLabel output must not embed raw HXON text or intrinsic marker "$marker"');
		}
	}

	static function verifyDiagnostics(work:String):Void {
		var root = Paths.join([work, "diag"]);
		// 1. Missing root file
		expectError("missing file", root,
			"typedef Cfg = { var n:Int; }\nfunction main():Void { final c = Embed.hxon<Cfg>(\"nope.hxon\"); }",
			"Could not read embedded text");

		// 2. Missing imported file
		write(root, "bad_import.hxon", "cfg {\n\tn = 1\n\timport \"missing.hxon\"\n}\n");
		expectError("missing import", root,
			"typedef Cfg = { var n:Int; }\nfunction main():Void { final c = Embed.hxon<Cfg>(\"bad_import.hxon\"); }",
			"Could not read embedded text", "bad_import.hxon", 3);

		// 3. Syntax error (unclosed block)
		write(root, "syntax.hxon", "cfg {\n\tn = 1\n");
		expectError("syntax error", root,
			"typedef Cfg = { var n:Int; }\nfunction main():Void { final c = Embed.hxon<Cfg>(\"syntax.hxon\"); }",
			"Unclosed", "syntax.hxon", 1);

		// 4. Unknown field
		write(root, "unknown.hxon", "cfg {\n\tn = 1\n\textra = 2\n}\n");
		expectError("unknown field", root,
			"typedef Cfg = { var n:Int; }\nfunction main():Void { final c = Embed.hxon<Cfg>(\"unknown.hxon\"); }",
			'Unknown field "extra"', "unknown.hxon", 3);

		// 5. Missing required field
		write(root, "missing_field.hxon", "cfg {\n}\n");
		expectError("missing required field", root,
			"typedef Cfg = { var n:Int; }\nfunction main():Void { final c = Embed.hxon<Cfg>(\"missing_field.hxon\"); }",
			'Missing required field "n"', "missing_field.hxon", 1);

		// 6. Type mismatch
		write(root, "mismatch.hxon", "cfg {\n\tn = \"oops\"\n}\n");
		expectError("type mismatch", root,
			"typedef Cfg = { var n:Int; }\nfunction main():Void { final c = Embed.hxon<Cfg>(\"mismatch.hxon\"); }",
			"Expected an integer", "mismatch.hxon", 2);

		// 7. Wrong @:Block kind
		write(root, "wrong_kind.hxon", "other {\n\tn = 1\n}\n");
		expectError("wrong block kind", root,
			"import schema.*;\n@:Block(\"cfg\") struct Cfg { public final n:Int; }\nfunction main():Void { final c = Embed.hxon<Cfg>(\"wrong_kind.hxon\"); }",
			'Expected block "cfg", found "other"', "wrong_kind.hxon", 1);

		// 8. Wrong @:Labels count
		write(root, "wrong_labels.hxon", "cfg {\n\tn = 1\n}\n");
		expectError("wrong labels count", root,
			"import schema.*;\n@:Block(\"cfg\") @:Labels(1) struct Cfg { public final n:Int; }\nfunction main():Void { final c = Embed.hxon<Cfg>(\"wrong_labels.hxon\"); }",
			"expects 1 label", "wrong_labels.hxon", 1);

		// 9. @:Choice violation
		write(root, "bad_choice.hxon", "cfg {\n\tmode = \"turbo\"\n}\n");
		expectError("choice violation", root,
			"import schema.*;\nstruct Cfg { @:Choice(\"fast, safe\") public final mode:String; }\nfunction main():Void { final c = Embed.hxon<Cfg>(\"bad_choice.hxon\"); }",
			"not allowed", "bad_choice.hxon", 2);

		// 10. @:Range violation (below min & above max)
		write(root, "low_range.hxon", "cfg {\n\tcount = 0\n}\n");
		expectError("range below min", root,
			"import schema.*;\nstruct Cfg { @:Range(1, 10) public final count:Int; }\nfunction main():Void { final c = Embed.hxon<Cfg>(\"low_range.hxon\"); }",
			"below minimum", "low_range.hxon", 2);
		write(root, "high_range.hxon", "cfg {\n\tcount = 11\n}\n");
		expectError("range above max", root,
			"import schema.*;\nstruct Cfg { @:Range(1, 10) public final count:Int; }\nfunction main():Void { final c = Embed.hxon<Cfg>(\"high_range.hxon\"); }",
			"exceeds maximum", "high_range.hxon", 2);

		// 11. @:Quantity dimension mismatch
		write(root, "bad_qty.hxon", "cfg {\n\tlen = 5s\n}\n");
		expectError("quantity dimension mismatch", root,
			"import schema.*;\nstruct Cfg { @:Quantity(\"length\") public final len:Float; }\nfunction main():Void { final c = Embed.hxon<Cfg>(\"bad_qty.hxon\"); }",
			"dimension mismatch", "bad_qty.hxon", 2);

		// 12. Import cycle
		write(root, "cycle_a.hxon", "root {\n\timport \"cycle_b.hxon\"\n}\n");
		write(root, "cycle_b.hxon", "child {\n\timport \"cycle_a.hxon\"\n}\n");
		expectError("import cycle", root,
			"typedef Cfg = {}\nfunction main():Void { final c = Embed.hxon<Cfg>(\"cycle_a.hxon\"); }",
			"Import cycle", "cycle_b.hxon", 2);

		// 13. Non-static expressions (bare path and call)
		write(root, "nonstatic_path.hxon", "cfg {\n\tn = someVar\n}\n");
		expectError("non-static path", root,
			"typedef Cfg = { var n:Int; }\nfunction main():Void { final c = Embed.hxon<Cfg>(\"nonstatic_path.hxon\"); }",
			"not a constant", "nonstatic_path.hxon", 2);
		write(root, "nonstatic_call.hxon", "cfg {\n\tn = foo(1)\n}\n");
		expectError("non-static call", root,
			"typedef Cfg = { var n:Int; }\nfunction main():Void { final c = Embed.hxon<Cfg>(\"nonstatic_call.hxon\"); }",
			"not a constant", "nonstatic_call.hxon", 2);

		// 14. Missing target type
		write(root, "valid.hxon", "cfg {\n\tn = 1\n}\n");
		expectError("missing target type", root,
			"function main():Void { final c = Embed.hxon(\"valid.hxon\"); }",
			"needs a target type");

		// 15. Invalid enum:String value
		write(root, "bad_enum.hxon", "cfg {\n\tkind = \"bronze\"\n}\n");
		expectError("invalid enum string", root,
			"enum Kind:String { Gold = \"gold\"; Silver = \"silver\"; }\nstruct Cfg { public final kind:Kind; }\nfunction main():Void { final c = Embed.hxon<Cfg>(\"bad_enum.hxon\"); }",
			'Invalid value "bronze"', "bad_enum.hxon", 2);

		// 16. Wrong @:Reference block kind
		write(root, "bad_ref.hxon", "cfg {\n\ttarget = #w1\n\twrong #w1 {\n\t}\n}\n");
		expectError("wrong reference kind", root,
			"import schema.*;\n@:Block(\"wrong\") struct Wrong { public final header:std.schema.BlockHeader; }\nstruct Cfg { @:Reference(\"right\") public final target:String; public final wrong:Array<Wrong>; }\nfunction main():Void { final c = Embed.hxon<Cfg>(\"bad_ref.hxon\"); }",
			'expects block kind "right"', "bad_ref.hxon", 2);

		// 17. Cyclic let binding
		write(root, "cyclic_let.hxon", "let a = b\nlet b = a\ncfg {\n\tn = a\n}\n");
		expectError("cyclic let", root,
			"typedef Cfg = { var n:Int; }\nfunction main():Void { final c = Embed.hxon<Cfg>(\"cyclic_let.hxon\"); }",
			'Cyclic reference to let "a"', "cyclic_let.hxon");

		// 18. Duplicate let binding
		write(root, "dup_let.hxon", "cfg {\n\tlet x = 1\n\tlet x = 2\n\tn = x\n}\n");
		expectError("duplicate let", root,
			"typedef Cfg = { var n:Int; }\nfunction main():Void { final c = Embed.hxon<Cfg>(\"dup_let.hxon\"); }",
			'Duplicate let "x"', "dup_let.hxon", 3);

		// 19. Non-list RHS for `in`
		write(root, "bad_in.hxon", "cfg {\n\ton = \"a\" in \"abc\"\n}\n");
		expectError("non-list in", root,
			"typedef Cfg = { var on:Bool; }\nfunction main():Void { final c = Embed.hxon<Cfg>(\"bad_in.hxon\"); }",
			"Expected a list for in", "bad_in.hxon", 2);

		// 20. Incompatible dimensions in `in` and list `-`
		write(root, "bad_in_dim.hxon", "cfg {\n\ton = 1mm in [1]\n}\n");
		expectError("mismatched dimension in", root,
			"typedef Cfg = { var on:Bool; }\nfunction main():Void { final c = Embed.hxon<Cfg>(\"bad_in_dim.hxon\"); }",
			"Cannot compare a quantity of length with a number for in", "bad_in_dim.hxon", 2);
		write(root, "bad_list_sub.hxon", "cfg {\n\titems = [1mm] - [1]\n}\n");
		expectError("mismatched dimension list -", root,
			"typedef Cfg = { var items:Array<Float>; }\nfunction main():Void { final c = Embed.hxon<Cfg>(\"bad_list_sub.hxon\"); }",
			"Cannot compare a quantity of length with a number for -", "bad_list_sub.hxon", 2);
	}

	static function verifyIncrementalInvalidation(work:String):Void {
		var root = Paths.join([work, "inc"]);
		var childPath = Paths.join([root, "data/child.hxon"]);
		var rootHxonPath = Paths.join([root, "data/root.hxon"]);
		write(root, "data/root.hxon", "root {\n\tbase = 10\n\timport \"child.hxon\"\n}\n");
		write(root, "data/child.hxon", "child {\n\tvalue = 5\n}\n");
		var source = "import std.schema.BlockHeader;\n"
			+ "struct Child { public final header:BlockHeader; public final value:Int; }\n"
			+ "struct Root { public final base:Int; public final child:Array<Child>; }\n"
			+ "function main():Int {\n"
			+ "\tfinal data:Root = Embed.hxon(\"data/root.hxon\");\n"
			+ "\treturn data.base + data.child[0].value;\n"
			+ "}\n";
		var mainPath = Paths.join([root, "Main.hx"]);
		var compiler = newCompiler(root, HashLink);
		compiler.update("Main.hx", source, null, mainPath);
		var first = compiler.compile("Main");
		expect(GeneratedProgramRunner.exitCode(first) == 15, "initial incremental embed must return 15");

		// Confirm EmbeddedText digest tracking detects changes to the root and transitive imported file.
		var rootDigestBefore = EmbeddedText.currentDigest(rootHxonPath);
		var childDigestBefore = EmbeddedText.currentDigest(childPath);

		// Edit only the transitively imported child `.hxon` file on disk.
		write(root, "data/child.hxon", "child {\n\tvalue = 25\n}\n");
		expect(EmbeddedText.changed({path: childPath, digest: childDigestBefore}),
			"EmbeddedText.changed must detect edits to imported .hxon files");
		var second = compiler.compile("Main");
		expect(GeneratedProgramRunner.exitCode(second) == 35,
			"warm rebuild after editing imported .hxon must return 35");

		// Edit only the root `.hxon` file on disk.
		write(root, "data/root.hxon", "root {\n\tbase = 100\n\timport \"child.hxon\"\n}\n");
		expect(EmbeddedText.changed({path: rootHxonPath, digest: rootDigestBefore}),
			"EmbeddedText.changed must detect edits to root .hxon files");
		var third = compiler.compile("Main");
		expect(GeneratedProgramRunner.exitCode(third) == 125,
			"warm rebuild after editing root .hxon must return 125");
	}

	static function newCompiler(root:String, target:BackendTarget):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.options = new CompileOptions({checkIrBody: true});
		if (target != HashLink) {
			var name = target == WasmGc ? "wasm-gc" : "wasm32";
			compiler.configure('embed-hxon-$name', 'embed-hxon-$name', BackendTargets.defines(name));
		}
		compiler.update("std/schema/BlockHeader.hx", BLOCK_HEADER, null, Paths.join([root, "BlockHeader.hx"]));
		compiler.update("schema/Annotations.hx", ANNOTATIONS, null, Paths.join([root, "Annotations.hx"]));
		compiler.update("Types.hx", SHARED_TYPES, null, Paths.join([root, "Types.hx"]));
		return compiler;
	}

	static function expectError(label:String, root:String, source:String, expectedMessage:String,
			?expectedFile:String, ?expectedLine:Int):Void {
		var compiler = newCompiler(root, HashLink);
		compiler.update("Main.hx", source, null, Paths.join([root, "Main.hx"]));
		try {
			compiler.compile("Main");
			throw new Exception('Expected compile error for "$label", but compilation succeeded');
		} catch (err:CompileError) {
			var msg = err.diagnostic.message;
			expect(msg.contains(expectedMessage),
				'Diagnostic for "$label" expected "$expectedMessage", got "$msg"');
			if (expectedFile != null)
				expect(err.diagnostic.span.file.path.contains(expectedFile),
					'Diagnostic for "$label" expected file "$expectedFile", got "${err.diagnostic.span.file.path}"');
			if (expectedLine != null) {
				var loc = err.diagnostic.span.file.lineColumnAt(err.diagnostic.span.start);
				expect(loc.line == expectedLine,
					'Diagnostic for "$label" expected line $expectedLine, got line ${loc.line} (${err.diagnostic.span.file.path})');
			}
		}
	}

	static function containsAscii(haystack:Bytes, needle:String):Bool {
		var wanted = Bytes.ofString(needle), n = wanted.length;
		if (n == 0 || haystack.length < n)
			return false;
		var first = wanted.get(0);
		var limit = haystack.length - n;
		for (i in 0...limit + 1) {
			if (haystack.get(i) != first)
				continue;
			var match = true;
			for (j in 1...n)
				if (haystack.get(i + j) != wanted.get(j)) {
					match = false;
					break;
				}
			if (match)
				return true;
		}
		return false;
	}

	static function write(root:String, rel:String, content:String):Void {
		var full = Paths.join([root, rel]);
		var dir = Paths.directory(full);
		if (!HostFiles.exists(dir))
			HostFiles.createDirectory(dir);
		HostFiles.writeText(full, content);
	}

	static function makeTempDir(prefix:String):String {
		var base = Environment.variable("TMPDIR");
		if (base == null || base == "")
			base = "/tmp";
		var dir = Paths.join([base, '$prefix-${Math.trunc(Clock.unixTime() * 1000)}-${SystemRandom.next(100000)}']);
		HostFiles.createDirectory(dir);
		return dir;
	}

	static function removeTree(path:String):Void {
		if (!HostFiles.exists(path))
			return;
		if (HostFiles.isDirectory(path)) {
			for (entry in HostFiles.readDirectory(path))
				removeTree(Paths.join([path, entry]));
			HostFiles.deleteDirectory(path);
		} else {
			HostFiles.deleteFile(path);
		}
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw new Exception(message);
	}
}
