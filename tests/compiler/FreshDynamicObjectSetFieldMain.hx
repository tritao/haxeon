import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTargets;
import compiler.backend.hl.HlBackend;
import compiler.ir.Ir;
import compiler.ir.IrOpcode;
import compiler.ir.passes.IrTargetLowering;
import compiler.ir.passes.objects.IrObjectReflection;
import platform.HostFiles;
import runtime.SystemRandom;
import std.process.Environment;

/**
 * Verifies that `runtime.DynamicAccess.setField` on a provably fresh dynamic object literal (`{}`) lowers to
 * `__dynamic_object_set_field` without enabling whole-program object reflection, while stores on possibly-class targets
 * keep `__reflect_set_field` and its non-null guards.
 */
class FreshDynamicObjectSetFieldMain {
	static function main():Void {
		checkFreshDynamicObject();
		checkPhiOfFreshDynamicObjects();
		checkParameterGuardKept();
		checkConditionalReassignGuardKept();
		println("PASS: fresh dynamic object setField lowering and soundness");
	}

	static function checkFreshDynamicObject():Void {
		// Write-only loop on fresh `{}`: must keep IrObjectReflection.usedByProgram == false and emit zero __reflect_set_field* helpers.
		var writeOnlySource = 'class Box {\n'
			+ '  public var label:String = "ok";\n'
			+ '  public function new() {}\n'
			+ '}\n'
			+ 'function build(keys:Array<String>, values:Array<Dynamic>):Dynamic {\n'
			+ '  var o:Dynamic = {};\n'
			+ '  for (i in 0...keys.length)\n'
			+ '    runtime.DynamicAccess.setField(o, keys[i], values[i]);\n'
			+ '  return o;\n'
			+ '}\n'
			+ 'function main():Int {\n'
			+ '  var b = new Box();\n'
			+ '  var o = build(["a", "b"], [1, b.label]);\n'
			+ '  return o != null ? 42 : 1;\n'
			+ '}\n';
		var writeSession = compileSession("fresh-dynamic-object-setfield-write", writeOnlySource);
		var writeProgram = writeSession.compile("Main").ir;
		if (IrObjectReflection.usedByProgram(writeProgram))
			throw "Expected IrObjectReflection.usedByProgram == false for fresh {} setField loop";
		assertNoReflectSetFieldHelpers(writeProgram, "fresh {} setField loop");
		if (!callsNative(writeProgram, IrTargetLowering.DYNAMIC_OBJECT_SET_FIELD))
			throw "Expected __dynamic_object_set_field call for fresh {} setField loop";
		if (callsNative(writeProgram, "__reflect_set_field"))
			throw "Expected no __reflect_set_field call for fresh {} setField loop";
		runHl("fresh-dynamic-object-setfield-write", writeSession, writeProgram);

		// Runtime readback check: fields written by the lowered __dynamic_object_set_field store are readable via Dynamic access,
		// and `$haxeonObservableState` is still skipped for both dynamic and constant field names.
		var readbackSource = 'class Box {\n'
			+ '  public var label:String = "ok";\n'
			+ '  public function new() {}\n'
			+ '}\n'
			+ 'function build(keys:Array<String>, values:Array<Dynamic>):Dynamic {\n'
			+ '  var o:Dynamic = {};\n'
			+ '  for (i in 0...keys.length)\n'
			+ '    runtime.DynamicAccess.setField(o, keys[i], values[i]);\n'
			+ '  runtime.DynamicAccess.setField(o, "$$haxeonObservableState", 99);\n'
			+ '  runtime.DynamicAccess.setField(o, "constKey", 7);\n'
			+ '  return o;\n'
			+ '}\n'
			+ 'function main():Int {\n'
			+ '  var b = new Box();\n'
			+ '  var o = build(["a", "b", "$$haxeonObservableState"], [1, b.label, 123]);\n'
			+ '  if (o.a != 1 || o.b != "ok" || o.constKey != 7) return 1;\n'
			+ '  if (runtime.DynamicAccess.fields(o).length != 3) return 2;\n'
			+ '  return 42;\n'
			+ '}\n';
		var readSession = compileSession("fresh-dynamic-object-setfield-read", readbackSource);
		var readProgram = readSession.compile("Main").ir;
		assertNoReflectSetFieldHelpers(readProgram, "fresh {} setField loop with readback");
		if (!callsNative(readProgram, IrTargetLowering.DYNAMIC_OBJECT_SET_FIELD))
			throw "Expected __dynamic_object_set_field call for fresh {} setField loop with readback";
		if (callsNative(readProgram, "__reflect_set_field"))
			throw "Expected no __reflect_set_field call for fresh {} setField loop with readback";
		runHl("fresh-dynamic-object-setfield-read", readSession, readProgram);
	}

	static function checkPhiOfFreshDynamicObjects():Void {
		var source = 'class Box {\n'
			+ '  public var label:String = "ok";\n'
			+ '  public function new() {}\n'
			+ '}\n'
			+ 'function build(flag:Bool, keys:Array<String>):Dynamic {\n'
			+ '  var o:Dynamic = {};\n'
			+ '  if (flag) o = {};\n'
			+ '  for (k in keys)\n'
			+ '    runtime.DynamicAccess.setField(o, k, "v");\n'
			+ '  return o;\n'
			+ '}\n'
			+ 'function main():Int {\n'
			+ '  var b = new Box();\n'
			+ '  var o = build(true, ["x", "y"]);\n'
			+ '  return (b.label == "ok" && o != null) ? 42 : 1;\n'
			+ '}\n';
		var session = compileSession("fresh-dynamic-object-phi", source);
		var program = session.compile("Main").ir;
		if (IrObjectReflection.usedByProgram(program))
			throw "Expected IrObjectReflection.usedByProgram == false for phi of fresh {} objects";
		assertNoReflectSetFieldHelpers(program, "phi of fresh {} objects");
		if (!callsNative(program, IrTargetLowering.DYNAMIC_OBJECT_SET_FIELD))
			throw "Expected __dynamic_object_set_field call for phi of fresh {} objects";
		runHl("fresh-dynamic-object-phi", session, program);
	}

	static function checkParameterGuardKept():Void {
		var source = 'class Box {\n'
			+ '  public var label:String = "ok";\n'
			+ '  public function new() {}\n'
			+ '}\n'
			+ 'function mutate(target:Dynamic):Void {\n'
			+ '  runtime.DynamicAccess.setField(target, "label", null);\n'
			+ '}\n'
			+ 'function main():Int {\n'
			+ '  var b = new Box();\n'
			+ '  var caught = 0;\n'
			+ '  try { mutate(b); } catch (_:std.Exception) { caught++; }\n'
			+ '  return caught == 1 ? 42 : 1;\n'
			+ '}\n';
		var session = compileSession("param-setfield-guard", source);
		var program = session.compile("Main").ir;
		if (!IrObjectReflection.usedByProgram(program))
			throw "Expected IrObjectReflection.usedByProgram == true when setField targets a parameter";
		runHl("param-setfield-guard", session, program);
	}

	static function checkConditionalReassignGuardKept():Void {
		var source = 'class Box {\n'
			+ '  public var label:String = "ok";\n'
			+ '  public function new() {}\n'
			+ '}\n'
			+ 'function mutate(flag:Bool, fallback:Dynamic):Void {\n'
			+ '  var o:Dynamic = {};\n'
			+ '  if (flag) o = fallback;\n'
			+ '  runtime.DynamicAccess.setField(o, "label", null);\n'
			+ '}\n'
			+ 'function main():Int {\n'
			+ '  var b = new Box();\n'
			+ '  var caught = 0;\n'
			+ '  mutate(false, b);\n'
			+ '  try { mutate(true, b); } catch (_:std.Exception) { caught++; }\n'
			+ '  return caught == 1 ? 42 : 1;\n'
			+ '}\n';
		var session = compileSession("reassign-setfield-guard", source);
		var program = session.compile("Main").ir;
		if (!IrObjectReflection.usedByProgram(program))
			throw "Expected IrObjectReflection.usedByProgram == true when fresh {} may be reassigned to parameter";
		runHl("reassign-setfield-guard", session, program);
	}

	static function compileSession(name:String, source:String):Compiler {
		var session = new Compiler("stdlib");
		session.configure(name + "-hl", name, BackendTargets.defines("hl"));
		session.options = new CompileOptions({inlining: true});
		session.update("Main.hx", source);
		return session;
	}

	static function assertNoReflectSetFieldHelpers(program:IrProgram, context:String):Void {
		for (fn in program.functions)
			if (fn.name.startsWith("__reflect_set_field."))
				throw 'Unexpected per-class helper ${fn.name} for $context';
	}

	static function callsNative(program:IrProgram, name:String):Bool {
		for (fn in program.functions) {
			var body = fn.encodedBody();
			for (row in body.rows())
				if (body.opcode(row) == IrOpcode.Call && body.symbol(row).name == name)
					return true;
		}
		return false;
	}

	static function runHl(name:String, session:Compiler, program:IrProgram):Void {
		var binary = new HlBackend().compile(program, {
			target: HashLink,
			debugNames: true,
			sources: session.sourceAnchors()
		}).bytes;
		var temp = Environment.variable("TMPDIR") ?? "out";
		var path = temp + "/" + name + "-" + SystemRandom.next(0x7fffffff) + ".hl";
		HostFiles.writeBytes(path, binary);
		try {
			var child = new TestProcess(TestHashLink.vm(), [path]);
			var output = child.stdout.text(),
				error = child.stderr.text(),
				status = child.exitCode();
			child.close();
			if (status != 42)
				throw '$name exited $status: $output$error';
		} catch (error:Exception) {
			if (HostFiles.exists(path)) HostFiles.deleteFile(path);
			throw error;
		}
		HostFiles.deleteFile(path);
	}
}
