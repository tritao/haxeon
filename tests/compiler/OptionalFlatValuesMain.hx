import compiler.Compiler;
import compiler.Frontend;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Source.SourceFile;
import compiler.ffi.clang.CHeaderEmitter;
import compiler.types.NativeTypeDescriptor.NativeTypeDescriptorData;
import compiler.types.NativeTypeDescriptor.NativeTypeDescriptorField;
import platform.HostFiles;
import runtime.SystemRandom;
import std.process.Environment;

/**
 * Verifies optional flat values (`Null<S>` where `S` is Flat):
 * - Flat & Portable inference, explicit assertions, generic bounds, and rejection of non-Flat inner types.
 * - Canonical C ABI layout `{ uint8_t present; <padding>; S value; }` across 32-bit, 64-bit, Wasm32, and i386 ABIs.
 * - NativeTypeDescriptor layout reporting for optional flat fields and structs containing them.
 * - Generated C header emission (`hx_optional_*`) verified with real C compiler `_Static_assert`s.
 */
class OptionalFlatValuesMain {
	static function main():Void {
		checkPropertiesAndDiagnostics();
		checkCrossTargetLayouts();
		checkGeneratedCHeaderAndStaticAsserts();
		println("PASS: Optional flat values: Flat/Portable constraints, cross-target C layout, descriptors, and C header static_asserts");
	}

	static function checkPropertiesAndDiagnostics():Void {
		expectSuccess("abstract RawPtr<T>(runtime.RawBytes) {}\n"
			+ "interface PortableRecord extends Portable {}\n"
			+ "@:flat @:portable struct Rect {\n"
			+ "\tpublic var x:Float32;\n\tpublic var y:Float32;\n\tpublic var w:Float32;\n\tpublic var h:Float32;\n"
			+ "\tpublic function new(x:Float32, y:Float32, w:Float32, h:Float32) { this.x = x; this.y = y; this.w = w; this.h = h; }\n}\n"
			+ "@:flat @:portable struct Node implements PortableRecord {\n"
			+ "\tpublic var tag:UInt8;\n\tpublic var bounds:Null<Rect>;\n\tpublic var count:Null<Int>;\n\tpublic var weight:Null<Float>;\n\tpublic var active:Null<Bool>;\n"
			+ "}\n"
			+ "@:flat struct PointerNode { public var ptr:Null<RawPtr<Int>>; }\n"
			+ "function requireFlat<T:Flat>(value:T):T return value;\n"
			+ "function requirePortable<T:Portable>(value:T):T return value;\n"
			+ "function relayOptionalFlat<T:Flat>(value:Null<T>):Null<T> return requireFlat(value);\n"
			+ "function relayOptionalPortable<T:Portable>(value:Null<T>):Null<T> return requirePortable(value);\n"
			+ "function main():Int {\n"
			+ "\tvar optRect:Null<Rect> = new Rect(1, 2, 3, 4);\n"
			+ "\tvar optInt:Null<Int> = 42;\n"
			+ "\tvar a = requireFlat(optRect);\n"
			+ "\tvar b = requirePortable(optRect);\n"
			+ "\tvar c = requirePortable(optInt);\n"
			+ "\tvar d = relayOptionalFlat(optRect);\n"
			+ "\tvar e = relayOptionalPortable(optInt);\n"
			+ "\tvar p:Null<RawPtr<Int>> = null;\n"
			+ "\tvar f = requireFlat(p);\n"
			+ "\treturn (a != null && b != null && c != null && d != null && e != null && f == null) ? 42 : 1;\n"
			+ "}\n");

		expectError("@:flat struct BadString { public var opt:Null<String>; } function main():Int return 0;",
			"BadString.opt");
		expectError("class RefObj { public var x:Int = 0; public function new() {} } @:flat struct BadClass { public var opt:Null<RefObj>; } function main():Int return 0;",
			"BadClass.opt");
		expectError("struct Managed { public var name:String; } @:flat struct BadNested { public var opt:Null<Managed>; } function main():Int return 0;",
			"BadNested.opt.name");
		expectError("abstract RawPtr<T>(runtime.RawBytes) {} @:portable struct BadPtr { public var opt:Null<RawPtr<Int>>; } function main():Int return 0;",
			"BadPtr.opt");
		expectError("class RefObj { public function new() {} } function requireFlat<T:Flat>(v:T):T return v; function main():Int { var x:Null<RefObj> = null; requireFlat(x); return 0; }",
			"Flat");
		expectError("abstract RawPtr<T>(runtime.RawBytes) {} function requirePortable<T:Portable>(v:T):T return v; function main():Int { var x:Null<RawPtr<Int>> = null; requirePortable(x); return 0; }",
			"Portable");
	}

	static function checkCrossTargetLayouts():Void {
		var source = "abstract RawPtr<T>(runtime.RawBytes) {}\n"
			+ "struct Rect { public var x:Float32; public var y:Float32; public var w:Float32; public var h:Float32; }\n"
			+ "struct Pair<A, B> { public var first:A; public var second:B; }\n"
			+ "@:assertLayout(48, \"tag\", 0, \"bounds\", 4, \"count\", 24, \"weight\", 32)\n"
			+ "struct Node {\n"
			+ "\tpublic var tag:UInt8;\n"
			+ "\tpublic var bounds:Null<Rect>;\n"
			+ "\tpublic var count:Null<Int>;\n"
			+ "\tpublic var weight:Null<Float>;\n"
			+ "}\n"
			+ "function optU8Size():Int return sizeof<Null<UInt8>>();\n"
			+ "function optU8Align():Int return alignof<Null<UInt8>>();\n"
			+ "function optBoolSize():Int return sizeof<Null<Bool>>();\n"
			+ "function optI16Size():Int return sizeof<Null<Int16>>();\n"
			+ "function optI16Align():Int return alignof<Null<Int16>>();\n"
			+ "function optIntSize():Int return sizeof<Null<Int>>();\n"
			+ "function optIntAlign():Int return alignof<Null<Int>>();\n"
			+ "function optF32Size():Int return sizeof<Null<Float32>>();\n"
			+ "function optF64Size():Int return sizeof<Null<Float>>();\n"
			+ "function optF64Align():Int return alignof<Null<Float>>();\n"
			+ "function optI64Size():Int return sizeof<Null<Int64>>();\n"
			+ "function optRectSize():Int return sizeof<Null<Rect>>();\n"
			+ "function optRectAlign():Int return alignof<Null<Rect>>();\n"
			+ "function optPairSize():Int return sizeof<Null<Pair<UInt8, Int>>>();\n"
			+ "function optPtrSize():Int return sizeof<Null<RawPtr<Int>>>();\n"
			+ "function optPtrAlign():Int return alignof<Null<RawPtr<Int>>>();\n"
			+ "function nodeSize():Int return sizeof<Node>();\n"
			+ "function nodeAlign():Int return alignof<Node>();\n"
			+ "function nodeBoundsOffset():Int return offsetof<Node>(\"bounds\");\n"
			+ "function nodeCountOffset():Int return offsetof<Node>(\"count\");\n"
			+ "function nodeWeightOffset():Int return offsetof<Node>(\"weight\");\n"
			+ "function genericOptSize<T:Flat>():Int return sizeof<Null<T>>();\n"
			+ "function genericOptRectSize():Int return genericOptSize<Rect>();\n"
			+ "function main():Int return nodeSize();";

		for (target in [
			"portable-abi32",
			"portable-abi64",
			"wasm32-wasi",
			"x86_64-pc-linux-gnu",
			"aarch64-unknown-linux-gnu"
		]) {
			var typed = typeLibrary(source, target);
			var is32 = target == "portable-abi32" || target == "wasm32-wasi";
			expectEq(constantReturn(typed.functions, "optU8Size"), 2, '$target optU8Size');
			expectEq(constantReturn(typed.functions, "optU8Align"), 1, '$target optU8Align');
			expectEq(constantReturn(typed.functions, "optBoolSize"), 2, '$target optBoolSize');
			expectEq(constantReturn(typed.functions, "optI16Size"), 4, '$target optI16Size');
			expectEq(constantReturn(typed.functions, "optI16Align"), 2, '$target optI16Align');
			expectEq(constantReturn(typed.functions, "optIntSize"), 8, '$target optIntSize');
			expectEq(constantReturn(typed.functions, "optIntAlign"), 4, '$target optIntAlign');
			expectEq(constantReturn(typed.functions, "optF32Size"), 8, '$target optF32Size');
			expectEq(constantReturn(typed.functions, "optF64Size"), 16, '$target optF64Size');
			expectEq(constantReturn(typed.functions, "optF64Align"), 8, '$target optF64Align');
			expectEq(constantReturn(typed.functions, "optI64Size"), 16, '$target optI64Size');
			expectEq(constantReturn(typed.functions, "optRectSize"), 20, '$target optRectSize');
			expectEq(constantReturn(typed.functions, "optRectAlign"), 4, '$target optRectAlign');
			expectEq(constantReturn(typed.functions, "optPairSize"), 12, '$target optPairSize');
			expectEq(constantReturn(typed.functions, "optPtrSize"), is32 ? 8 : 16, '$target optPtrSize');
			expectEq(constantReturn(typed.functions, "optPtrAlign"), is32 ? 4 : 8, '$target optPtrAlign');
			expectEq(constantReturn(typed.functions, "nodeSize"), 48, '$target nodeSize');
			expectEq(constantReturn(typed.functions, "nodeAlign"), 8, '$target nodeAlign');
			expectEq(constantReturn(typed.functions, "nodeBoundsOffset"), 4, '$target nodeBoundsOffset');
			expectEq(constantReturn(typed.functions, "nodeCountOffset"), 24, '$target nodeCountOffset');
			expectEq(constantReturn(typed.functions, "nodeWeightOffset"), 32, '$target nodeWeightOffset');

			var nodeDesc = requireDescriptor(typed.nativeTypeDescriptors, "Node");
			if (!nodeDesc.flat || !nodeDesc.portable || nodeDesc.size != 48 || nodeDesc.alignment != 8)
				throw '$target Node descriptor mismatch: flat=${nodeDesc.flat} portable=${nodeDesc.portable} size=${nodeDesc.size} align=${nodeDesc.alignment}';
			var boundsField = requireField(nodeDesc.fields, "bounds"),
				countField = requireField(nodeDesc.fields, "count"),
				weightField = requireField(nodeDesc.fields, "weight");
			if (!boundsField.flat || !boundsField.portable || boundsField.size != 20 || boundsField.alignment != 4
				|| boundsField.offset != 4)
				throw '$target bounds descriptor mismatch';
			if (!countField.flat || !countField.portable || countField.size != 8 || countField.alignment != 4
				|| countField.offset != 24)
				throw '$target count descriptor mismatch';
			if (!weightField.flat || !weightField.portable || weightField.size != 16 || weightField.alignment != 8
				|| weightField.offset != 32)
				throw '$target weight descriptor mismatch';
		}

		// System V i386 aligns 64-bit scalars to 4 bytes, so Null<Float> is 12 bytes with alignment 4.
		var i386Source = "function optF64Size():Int return sizeof<Null<Float>>();\n"
			+ "function optF64Align():Int return alignof<Null<Float>>();\n"
			+ "function main():Int return optF64Size();";
		var typedI386 = typeLibrary(i386Source, "i686-linux-gnu");
		expectEq(constantReturn(typedI386.functions, "optF64Size"), 12, "i386 optF64Size");
		expectEq(constantReturn(typedI386.functions, "optF64Align"), 4, "i386 optF64Align");

		// Invalid @:assertLayout on a struct with optional fields must fail with the computed layout.
		expectError('@:assertLayout(40) struct BadSize { public var tag:UInt8; public var weight:Null<Float>; } function main():Int return 0;',
			"sizeof<BadSize>() is 24, expected 40");
		expectError('@:assertLayout(24, "weight", 4) struct BadOff { public var tag:UInt8; public var weight:Null<Float>; } function main():Int return 0;',
			'offsetof<BadOff>("weight") is 8, expected 4');
	}

	static function checkGeneratedCHeaderAndStaticAsserts():Void {
		var source =
			"struct Rect { public var x:Float32; public var y:Float32; public var w:Float32; public var h:Float32; }\n"
			+ "struct Inner { public var flag:Null<Bool>; public var tiny:Null<UInt8>; public var half:Null<Int16>; }\n"
			+ "struct Node {\n"
			+ "\tpublic var tag:UInt8;\n"
			+ "\tpublic var bounds:Null<Rect>;\n"
			+ "\tpublic var clip:Null<Rect>;\n"
			+ "\tpublic var count:Null<Int>;\n"
			+ "\tpublic var weight:Null<Float>;\n"
			+ "\tpublic var inner:Null<Inner>;\n"
			+ "}\n"
			+ "struct Managed { public var label:String; }\n"
			+ "function main():Int return 42;\n";
		var compiler = new Compiler("stdlib");
		compiler.update("Records.hx", source);
		var compiled = compiler.compile("Records"),
			descriptors = Needed.present(compiler.lastTypedProgram, "lastTypedProgram").nativeTypeDescriptors;

		var header = CHeaderEmitter.emitRecords(descriptors, "OPTIONAL_FLAT_TEST");
		// Verify named optional types and deduplication (bounds + clip both use hx_optional_rect).
		for (expected in [
			"typedef struct hx_rect {",
			"typedef struct hx_optional_rect {\n\tuint8_t present;\n\thx_rect value;\n} hx_optional_rect;",
			"typedef struct hx_optional_int {\n\tuint8_t present;\n\tint32_t value;\n} hx_optional_int;",
			"typedef struct hx_optional_float {\n\tuint8_t present;\n\tdouble value;\n} hx_optional_float;",
			"typedef struct hx_optional_bool {\n\tuint8_t present;\n\tbool value;\n} hx_optional_bool;",
			"typedef struct hx_optional_uint8 {\n\tuint8_t present;\n\tuint8_t value;\n} hx_optional_uint8;",
			"typedef struct hx_optional_int16 {\n\tuint8_t present;\n\tint16_t value;\n} hx_optional_int16;",
			"typedef struct hx_inner {",
			"typedef struct hx_optional_inner {\n\tuint8_t present;\n\thx_inner value;\n} hx_optional_inner;",
			"typedef struct hx_node {"
		])
			if (!header.contains(expected))
				throw 'Generated C header missing expected declaration:\n$expected\n--- got ---\n$header';
		if (header.contains("hx_managed"))
			throw 'Generated C header must not emit non-flat struct Managed:\n$header';
		if (countOccurrences(header, "typedef struct hx_optional_rect {") != 1)
			throw 'Expected exactly one hx_optional_rect typedef, got:\n$header';

		// Also verify CHeaderEmitter.emit(natives, library, descriptors) integrates record typedefs cleanly.
		var ffiHeader = CHeaderEmitter.emit([
			{
				name: "optlib.touch",
				library: "optlib",
				symbol: "touch",
				arguments: [RawPtr],
				result: Void
			}
		], "optlib", descriptors);
		if (!ffiHeader.contains("typedef struct hx_optional_rect {")
			|| !ffiHeader.contains("HL_PRIM void optlib_touch(void * arg0);"))
			throw 'FFI C header missing record typedefs or primitive:\n$ffiHeader';

		// Verify with the host C compiler that C sizeof/alignof/offsetof match Haxeon descriptors bit-for-bit.
		var rectDesc = requireDescriptor(descriptors, "Rect"),
			innerDesc = requireDescriptor(descriptors, "Inner"),
			nodeDesc = requireDescriptor(descriptors, "Node");
		var boundsField = requireField(nodeDesc.fields, "bounds"),
			clipField = requireField(nodeDesc.fields, "clip"),
			countField = requireField(nodeDesc.fields, "count"),
			weightField = requireField(nodeDesc.fields, "weight"),
			innerField = requireField(nodeDesc.fields, "inner");
		var checks = [
			'_Static_assert(sizeof(hx_rect) == ${rectDesc.size}, "hx_rect size");',
			'_Static_assert(_Alignof(hx_rect) == ${rectDesc.alignment}, "hx_rect align");',
			'_Static_assert(sizeof(hx_optional_rect) == ${boundsField.size}, "hx_optional_rect size");',
			'_Static_assert(_Alignof(hx_optional_rect) == ${boundsField.alignment}, "hx_optional_rect align");',
			'_Static_assert(offsetof(hx_optional_rect, present) == 0, "hx_optional_rect present");',
			'_Static_assert(offsetof(hx_optional_rect, value) == ${rectDesc.alignment}, "hx_optional_rect value");',
			'_Static_assert(sizeof(hx_optional_int) == ${countField.size}, "hx_optional_int size");',
			'_Static_assert(offsetof(hx_optional_int, value) == 4, "hx_optional_int value");',
			'_Static_assert(sizeof(hx_optional_float) == ${weightField.size}, "hx_optional_float size");',
			'_Static_assert(offsetof(hx_optional_float, value) == ${weightField.alignment}, "hx_optional_float value");',
			'_Static_assert(sizeof(hx_inner) == ${innerDesc.size}, "hx_inner size");',
			'_Static_assert(_Alignof(hx_inner) == ${innerDesc.alignment}, "hx_inner align");',
			'_Static_assert(sizeof(hx_optional_inner) == ${innerField.size}, "hx_optional_inner size");',
			'_Static_assert(offsetof(hx_optional_inner, value) == ${innerDesc.alignment}, "hx_optional_inner value");',
			'_Static_assert(sizeof(hx_node) == ${nodeDesc.size}, "hx_node size");',
			'_Static_assert(_Alignof(hx_node) == ${nodeDesc.alignment}, "hx_node align");',
			'_Static_assert(offsetof(hx_node, bounds) == ${boundsField.offset}, "hx_node.bounds offset");',
			'_Static_assert(offsetof(hx_node, clip) == ${clipField.offset}, "hx_node.clip offset");',
			'_Static_assert(offsetof(hx_node, count) == ${countField.offset}, "hx_node.count offset");',
			'_Static_assert(offsetof(hx_node, weight) == ${weightField.offset}, "hx_node.weight offset");',
			'_Static_assert(offsetof(hx_node, inner) == ${innerField.offset}, "hx_node.inner offset");'
		];
		var temp = Environment.variable("TMPDIR") ?? "out",
			stem = temp + "/optional-flat-c-check-" + SystemRandom.next(0x7fffffff),
			headerPath = stem + ".h",
			sourcePath = stem + ".c",
			objectPath = stem + ".o";
		HostFiles.writeText(headerPath, header);
		HostFiles.writeText(sourcePath,
			'#include "$headerPath"\n' + checks.join("\n") + "\nint ok(void) { return 0; }\n");
		try {
			var child = new TestProcess("cc", [
				"-std=c11",
				"-Wall",
				"-Wextra",
				"-Werror",
				"-c",
				sourcePath,
				"-o",
				objectPath
			]);
			var out = child.stdout.text(), err = child.stderr.text(), code = child.exitCode();
			child.close();
			if (code != 0)
				throw 'C static_assert verification failed (exit $code):\n$out\n$err\n--- header ---\n$header';
		} catch (error:Dynamic) {
			cleanup([headerPath, sourcePath, objectPath]);
			throw error;
		}
		cleanup([headerPath, sourcePath, objectPath]);
	}

	static function countOccurrences(text:String, needle:String):Int {
		var count = 0, parts = text.split(needle);
		return parts.length - 1;
	}

	static function cleanup(files:Array<String>):Void
		for (file in files)
			if (HostFiles.exists(file))
				HostFiles.deleteFile(file);

	static function expectEq(actual:Int, expected:Int, label:String):Void
		if (actual != expected)
			throw '$label: expected $expected, got $actual';

	static function requireDescriptor(descriptors:Array<NativeTypeDescriptorData>,
			name:String):NativeTypeDescriptorData {
		for (d in descriptors)
			if (d.name == name)
				return d;
		throw 'Missing descriptor "$name"';
	}

	static function requireField(fields:Array<NativeTypeDescriptorField>, name:String):NativeTypeDescriptorField {
		for (f in fields)
			if (f.name == name)
				return f;
		throw 'Missing descriptor field "$name"';
	}

	static function constantReturn(functions:Array<compiler.types.TypedAst.TypedFunction>, name:String):Int {
		for (fn in functions) {
			var body = fn.body;
			if (fn.name == Frontend.functionName(name) && body != null) {
				var stmts = body.decode();
				if (stmts.length == 1)
					switch stmts[0] {
						case compiler.types.TypedAst.TypedStatement.TReturn(expression, _):
							switch expression.expression {
								case compiler.types.TypedAst.TypedExpressionKind.TIntLiteral(value): return value;
								case _: throw 'Function "$name" did not fold to an integer literal';
							}
						case _:
					}
			}
		}
		throw 'Missing constant-returning function "$name"';
	}

	static function expectSuccess(source:String):Void
		typeLibrary(source);

	static function expectError(source:String, fragment:String):Void {
		try {
			typeLibrary(source);
			throw 'expected a type diagnostic containing "$fragment"';
		} catch (error:CompileError) {
			if (!error.diagnostic.message.contains(fragment))
				throw 'expected "$fragment", got "${error.diagnostic.message}"';
		}
	}

	static function typeLibrary(source:String, ?nativeAbi:String):compiler.types.TypedAst.TypedProgram
		return Frontend.typeFile(new SourceFile("OptionalFlatValues.hx", source), Frontend.DEFAULT_TARGET, true,
			nativeAbi);
}
