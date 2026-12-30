import compiler.CompileOptions;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrFunction;
import platform.HostFiles;
import runtime.SystemRandom;
import std.process.Environment;

/** Presence, deletion and copying do not inspect a tag field's logical value. */
class ReflectionTagProjectionMain {
	static function main():Void {
		checkHelpers();
		checkGuardOnlyCompaction();
		for (target in ["hl", "wasm32", "wasm-gc"])
			for (inlining in [false, true])
				checkExecution(target, inlining);
	}

	/** Guard-only HashLink setters/deleters chain own non-null checks and reuse parent guards. */
	static function checkGuardOnlyCompaction():Void {
		var objects:Array<IrObject> = [
			{
				name: "Base",
				isValue: false,
				base: null,
				interfaces: [],
				methods: [],
				fields: ([
					{name: "label", type: Bytes, nonNull: true},
					{name: "note", type: Bytes, nonNull: false}
				]: Array<IrObjectField>).concat(compiler.ir.passes.nullability.IrNullableScalarFlow.splitFields("score",
					Nullable(F64)))
			},
			{
				name: "Child",
				isValue: false,
				base: "Base",
				interfaces: [],
				methods: [],
				fields: [{name: "title", type: Bytes, nonNull: true}]
			},
			{
				name: "LeafNoNewNonNull",
				isValue: false,
				base: "Child",
				interfaces: [],
				methods: [],
				fields: [{name: "extra", type: Bytes, nonNull: false}]
			}
		];
		var natives:Array<IrNative> = [
			{
				name: "write",
				library: "haxeon_runtime",
				symbol: "__reflect_set_field",
				arguments: [Dyn, Bytes, Dyn],
				result: Void
			},
			{
				name: "del",
				library: "haxeon_runtime",
				symbol: "__reflect_delete_field",
				arguments: [Dyn, Bytes],
				result: Bool
			}
		];
		var generated:Array<IrFunction> = [];
		compiler.ir.passes.objects.IrObjectReflection.generate(compiler.ir.pipeline.ProgramFacts.empty(),
			natives, objects, ["Base", "Child", "LeafNoNewNonNull"], generated,
			compiler.ir.pipeline.TargetProfile.hashLink, compiler.ir.IrProgramIndex.ofTables(objects),
			null, true);
		var names = [for (fn in generated) fn.name => true];
		if (!names.exists("write.Base") || !names.exists("write.Child"))
			throw "Expected chained guard helpers for Base and Child";
		if (names.exists("write.LeafNoNewNonNull") || names.exists("del.LeafNoNewNonNull"))
			throw "Expected LeafNoNewNonNull to reuse Child's guard helper instead of emitting its own";
		for (fn in generated)
			if (fn.name.startsWith("write.") || fn.name.startsWith("del.")) {
				var body = fn.encodedBody();
				for (row in body.rows())
					if (body.opcode(row) == compiler.ir.IrOpcode.FieldSet)
						throw 'Guard-only reflection helper ${fn.name} must not emit FieldSet';
			}
		// Runtime check on HL: own/inherited non-null writes/deletes throw, split nullable scalar writes succeed.
		var session = new compiler.Compiler("stdlib");
		session.configure("reflection-guard-compaction-hl", "reflection-guard-compaction",
			compiler.backend.BackendTargets.defines("hl"));
		session.options = new CompileOptions({inlining: true});
		session.update("Main.hx",
			'class Base { public var label:String = "a"; public var note:Null<String> = null; public var score:Null<Float> = null; public function new() {} }\n'
			+ 'class Child extends Base { public var title:String = "b"; public function new() { super(); } }\n'
			+ 'class Leaf extends Child { public var extra:Null<String> = null; public function new() { super(); } }\n'
			+ 'function main():Int {\n'
			+ '  var objs:Array<Dynamic> = [new Base(), new Child(), new Leaf()];\n'
			+ '  var classes:Array<Class<Dynamic>> = [Base, Child, Leaf];\n'
			+ '  for (i in 0...3) {\n'
			+ '    if (!classes[i].isInstance(objs[i]) || !classes[i].isExactInstance(objs[i])) return 1;\n'
			+ '    if ((cast runtime.ClassOf.classOf(objs[i]) : Class<Dynamic>) != classes[i]) return 2;\n'
			+ '  }\n'
			+ '  var leaf:Dynamic = objs[2];\n'
			+ '  var caught = 0;\n'
			+ '  try { runtime.DynamicAccess.setField(leaf, "label", null); } catch (_:std.Exception) { caught++; }\n'
			+ '  try { runtime.DynamicAccess.setField(leaf, "title", null); } catch (_:std.Exception) { caught++; }\n'
			+ '  try { runtime.DynamicAccess.deleteField(leaf, "label"); } catch (_:std.Exception) { caught++; }\n'
			+ '  try { runtime.DynamicAccess.deleteField(leaf, "title"); } catch (_:std.Exception) { caught++; }\n'
			+ '  if (caught != 4) return 3;\n'
			+ '  runtime.DynamicAccess.setField(leaf, "score", 3.5);\n'
			+ '  if (runtime.DynamicAccess.field(leaf, "score") != 3.5) return 4;\n'
			+ '  runtime.DynamicAccess.setField(leaf, "score", null);\n'
			+ '  if (runtime.DynamicAccess.field(leaf, "score") != null) return 5;\n'
			+ '  runtime.DynamicAccess.setField(leaf, "extra", "ok");\n'
			+ '  if (runtime.DynamicAccess.field(leaf, "extra") != "ok") return 6;\n'
			+ '  runtime.DynamicAccess.setField(leaf, "extra", null);\n'
			+ '  if (runtime.DynamicAccess.field(leaf, "extra") != null) return 7;\n'
			+ '  return 42;\n'
			+ '}\n');
		var program = session.compile("Main").ir;
		var binary = new compiler.backend.hl.HlBackend().compile(program, {
			target: HashLink,
			debugNames: true,
			sources: session.sourceAnchors()
		}).bytes;
		var temp = Environment.variable("TMPDIR") ?? "out";
		var path = temp + "/reflection-guard-compaction-" + SystemRandom.next(0x7fffffff) + ".hl";
		HostFiles.writeBytes(path, binary);
		try {
			var child = new TestProcess(TestHashLink.vm(), [path]);
			var output = child.stdout.text(),
				error = child.stderr.text(),
				status = child.exitCode();
			child.close();
			if (status != 42)
				throw 'reflection guard compaction exited $status: $output$error';
		} catch (error:Exception) {
			HostFiles.deleteFile(path);
			throw error;
		}
		HostFiles.deleteFile(path);
		println("PASS: guard-only reflection helpers chain own non-null checks and preserve runtime semantics");
	}

	static function checkHelpers():Void {
		var objects:Array<IrObject> = [
			{
				name: "Holder",
				isValue: false,
				base: null,
				interfaces: [],
				methods: [],
				fields: [{name: "mode", type: EnumTag(SymbolTable.intern("Mode"))}]
			}
		];
		var natives:Array<IrNative> = [
			{
				name: "read",
				library: "haxeon_runtime",
				symbol: "__reflect_field",
				arguments: [Dyn, Bytes],
				result: Dyn
			},
			{
				name: "write",
				library: "haxeon_runtime",
				symbol: "__reflect_set_field",
				arguments: [Dyn, Bytes, Dyn],
				result: Void
			},
			{
				name: "has",
				library: "haxeon_runtime",
				symbol: "__reflect_has_field",
				arguments: [Dyn, Bytes],
				result: Bool
			},
			{
				name: "delete",
				library: "haxeon_runtime",
				symbol: "__reflect_delete_field",
				arguments: [Dyn, Bytes],
				result: Bool
			},
			{
				name: "count",
				library: "haxeon_runtime",
				symbol: "__reflect_field_count",
				arguments: [Dyn],
				result: I32
			},
			{
				name: "name",
				library: "haxeon_runtime",
				symbol: "__reflect_field_name",
				arguments: [Dyn, I32],
				result: Bytes
			},
			{
				name: "copy",
				library: "haxeon_runtime",
				symbol: "__reflect_copy",
				arguments: [Dyn],
				result: Dyn
			}
		];
		var functions:Array<IrFunction> = [],
			remaining =
				compiler.ir.passes.objects.IrObjectReflection.generate(compiler.ir.pipeline.ProgramFacts.empty(),
				natives, objects,
				["Holder"], functions, compiler.ir.pipeline.TargetProfile.hashLink,
				compiler.ir.IrProgramIndex.ofTables(objects));
		var generated = [for (fn in functions) fn.name => true];
		for (name in ["read", "write", "count", "name", "has", "delete", "copy"])
			if (generated.exists(name)
				|| !Needed.present(remaining, "the remaining natives").any(native -> native.name == name))
				throw "Unnecessary tag layout adapter: " + name;
		// A non-null field requires a checked setter. Its nullable neighbor uses a split payload helper.
		objects[0].fields.push({name: "label", type: Bytes, nonNull: true});
		for (slot in compiler.ir.passes.nullability.IrNullableScalarFlow.splitFields("number", Nullable(I64)))
			objects[0].fields.push(slot);
		var checked:Array<IrFunction> = [];
		compiler.ir.passes.objects.IrObjectReflection.generate(compiler.ir.pipeline.ProgramFacts.empty(),
			natives, objects, ["Holder"], checked, compiler.ir.pipeline.TargetProfile.hashLink,
			compiler.ir.IrProgramIndex.ofTables(objects),
			null, true);
		if (!checked.any(fn -> fn.name == "write"))
			throw "Expected a checked setter for the split-field layout";
		println("PASS: tag-only layouts share native checked field operations and listing");
	}

	static function checkExecution(target:String, inlining:Bool):Void {
		var session = new compiler.Compiler("stdlib");
		session.configure("reflection-tag-projection-" + target + inlining, "reflection-tag-projection",
			compiler.backend.BackendTargets.defines(target));
		// Reflect's field operations on tag layouts are what is checked.
		session.options = new CompileOptions({inlining: inlining});
		session.update("Main.hx",
			'enum Mode { First; Second; } '
			+ '\nclass Holder { public var mode:Mode; public var number:Int; public var callback:Mode->Mode; public function new() {mode=Second;number=17;callback=function(value:Mode):Mode return value;} } '
			+ '\nfunction main():Int { var h=new Holder(), d:Dynamic=h; '
			+ '\nif (!runtime.DynamicAccess.hasField(d,"mode") || runtime.DynamicAccess.hasField(d,"absent") || runtime.DynamicAccess.fields(d).length!=3) return 1; '
			+ '\nif (runtime.DynamicAccess.field(d,"mode")!=Second) return 2; '
			+ '\nruntime.DynamicAccess.setField(d,"mode",First); if(h.mode!=First) return 3; '
			+ '\nvar c:Dynamic=runtime.DynamicAccess.copy(d); runtime.DynamicAccess.setField(d,"mode",Second); '
			+ '\nvar callback:Mode->Mode=runtime.DynamicAccess.field(c,"callback"); if(callback(Second)!=Second) return 6; '
			+ '\nif(runtime.DynamicAccess.field(c,"mode")!=First || runtime.DynamicAccess.field(c,"number")!=17) return 4; '
			+ '\nif(!runtime.DynamicAccess.deleteField(d,"mode") || runtime.DynamicAccess.deleteField(d,"absent") || runtime.DynamicAccess.field(d,"mode")!=null || !runtime.DynamicAccess.hasField(d,"mode")) return 5; '
			+ '\nreturn 42; }');
		var program = session.compile("Main").ir;
		var binary = target == "hl" ? new compiler.backend.hl.HlBackend().compile(program, {
			target: HashLink,
			debugNames: true,
			sources: session.sourceAnchors()
		})
			.bytes : new compiler.backend.wasm.WasmBackend().compile(program, {
				target: target == "wasm32" ? Wasm32 : WasmGc,
				debugNames: true
			}).bytes;
		var temp = Environment.variable("TMPDIR");
		if (temp == null)
			temp = "out";
		var path = temp
			+ "/reflection-tag-projection-"
			+ target
			+ inlining
			+ "-"
			+ SystemRandom.next(0x7fffffff)
			+ (target == "hl" ? ".hl" : ".wasm");
		HostFiles.writeBytes(path, binary);
		try {
			var script =
				'const e=new WebAssembly.Instance(new WebAssembly.Module(require("fs").readFileSync(process.argv[1]))).exports;'
				+ '\nif(e.main()!==42)throw Error("tag reflection");';
			var child = new TestProcess(target == "hl" ? TestHashLink.vm() : "node", target == "hl" ? [path] : [
				"-e",
				script,
				path
			]);
			var output = child.stdout.text(),
				error = child.stderr.text(),
				status = child.exitCode();
			child.close();
			if (status != (target == "hl" ? 42 : 0))
				throw target + " inline=" + inlining + ": " + output + error;
		} catch (error:Dynamic) {
			HostFiles.deleteFile(path);
			throw error;
		}
		HostFiles.deleteFile(path);
		println("PASS: tag reflection " + target + " inline=" + inlining);
	}
}
