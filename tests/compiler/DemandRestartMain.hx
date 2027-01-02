import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import platform.HostFiles;
import runtime.SystemRandom;

/**
 * Verifies that `DemandBodiesNeeded` lazy-restart retries converge in a single pass via transitive demand closure:
 * 1. Opening the program's first structure shape (ADR 0040) pulls in `runtime.DynamicAccess.field`, reflection over
 *    compiled objects, and transitive stdlib helpers in one retry rather than cascading level-by-level (~8 retries).
 * 2. Reaching a multi-level deferred call chain across modules with a virtual override and a lambda converges in one retry
 *    while leaving unrelated restored modules unparsed or header-only.
 */
class DemandRestartMain {
	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function main():Void {
		var directory = HostFiles.fullPath(".") + "/out/demand-restart-test-" + SystemRandom.next(0x3fffffff);
		HostFiles.createDirectory(directory);
		firstShapeOpeningConvergesInOnePass(directory + "/shape");
		deepDeferredChainConvergesInOnePass(directory + "/chain");
		println("PASS: a restart types demanded bodies with all they call in one pass");
	}

	static function firstShapeOpeningConvergesInOnePass(directory:String):Void {
		var stores = directory + "/stores";
		HostFiles.createDirectory(directory);
		var main = directory + "/Main.hx", reader = directory + "/Reader.hx";
		HostFiles.writeText(reader, "class Reader {\n"
			+ "  public static function read(value:{name:String}):String {\n"
			+ "    return value.name;\n"
			+ "  }\n"
			+ "}\n");
		function build(opens:Bool, stored:Bool):compiler.Compiler.CompileResult {
			HostFiles.writeText(main, "import Reader;\n"
				+ "function main():Void {\n"
				+ "  println(Reader.read({name: \"a\"}));\n"
				+ (opens ? "  var wide = {name: \"b\", other: 1};\n  println(Reader.read(wide));\n" : "")
				+ "}\n");
			var arguments = ["--target=hl", "--entry=Main", "--root=" + directory,
				"--output=" + directory + "/main.hl"];
			if (stored)
				arguments.push("--build-cache=" + stores);
			var session = new CompilerSession(),
				request = CompilerArguments.parse(arguments.concat([main, reader])),
				result = CompilerDriver.compile(request, _ -> {}, session);
			if (stored)
				session.saveQueryStore(request);
			return result;
		}
		build(false, true);
		var restarted = build(true, true).metrics, written = HostFiles.readBytes(directory + "/main.hl");
		expect(restarted.demandRestarts == 1,
			'a restarted edit that opens the first shape started again ${restarted.demandRestarts} times for demanded bodies, where it starts again once');
		build(true, false);
		expect(HostFiles.readBytes(directory + "/main.hl").compare(written) == 0,
			"a restarted edit that opens the first shape writes another module than a fresh build of the same sources");
	}

	static function deepDeferredChainConvergesInOnePass(directory:String):Void {
		var stores = directory + "/stores";
		HostFiles.createDirectory(directory);
		var main = directory + "/Main.hx",
			stepA = directory + "/StepA.hx",
			stepB = directory + "/StepB.hx",
			stepC = directory + "/StepC.hx",
			stepD = directory + "/StepD.hx",
			unrelated = directory + "/Unrelated.hx";
		HostFiles.writeText(stepD, "class BaseOp {\n"
			+ "  public function new() {}\n"
			+ "  public function compute(x:Int):Int { return x + 1; }\n"
			+ "}\n"
			+ "class SubOp extends BaseOp {\n"
			+ "  public function new() { super(); }\n"
			+ "  override public function compute(x:Int):Int { return x * 3 + leaf(x); }\n"
			+ "  static function leaf(x:Int):Int { return x + 7; }\n"
			+ "}\n");
		HostFiles.writeText(stepC, "import StepD;\n"
			+ "class StepC {\n"
			+ "  public static function apply(op:BaseOp, x:Int):Int {\n"
			+ "    var fn = (v:Int) -> op.compute(v);\n"
			+ "    return fn(x + 2);\n"
			+ "  }\n"
			+ "}\n");
		HostFiles.writeText(stepB, "import StepC;\nimport StepD;\n"
			+ "class StepB {\n"
			+ "  public static function run(x:Int):Int { return StepC.apply(new SubOp(), x); }\n"
			+ "}\n");
		HostFiles.writeText(stepA, "import StepB;\n"
			+ "class StepA {\n"
			+ "  public static function used(x:Int):Int { return x + 1; }\n"
			+ "  public static function deferred(x:Int):Int { return StepB.run(x); }\n"
			+ "}\n");
		HostFiles.writeText(unrelated, "class Unrelated {\n"
			+ "  public static function untouched(x:Int):Int { return x * 42; }\n"
			+ "}\n");
		var sources = [main, stepA, stepB, stepC, stepD, unrelated];
		function build(callDeferred:Bool, stored:Bool):{
			result:compiler.Compiler.CompileResult,
			compiler:compiler.Compiler
		} {
			HostFiles.writeText(main, "import StepA;\n"
				+ "function main():Void {\n"
				+ "  println(StepA.used(1));\n"
				+ (callDeferred ? "  println(StepA.deferred(4));\n" : "")
				+ "}\n");
			var arguments = ["--target=hl", "--entry=Main", "--root=" + directory,
				"--output=" + directory + "/main.hl"];
			if (stored)
				arguments.push("--build-cache=" + stores);
			var session = new CompilerSession(),
				request = CompilerArguments.parse(arguments.concat(sources)),
				result = CompilerDriver.compile(request, _ -> {}, session);
			if (stored)
				session.saveQueryStore(request);
			return {result: result, compiler: session.prepare(request, _ -> {})};
		}
		build(false, true);
		var restarted = build(true, true),
			written = HostFiles.readBytes(directory + "/main.hl");
		expect(restarted.result.metrics.demandRestarts == 1,
			'a restarted edit reaching a multi-level deferred chain started again ${restarted.result.metrics.demandRestarts} times for demanded bodies, where it starts again once');
		build(true, false);
		expect(HostFiles.readBytes(directory + "/main.hl").compare(written) == 0,
			"a restarted edit reaching a multi-level deferred chain writes another module than a fresh build of the same sources");
		var unrelatedState = restarted.compiler.modules.get("Unrelated");
		expect(unrelatedState == null || unrelatedState.ast == null || unrelatedState.headerOnly,
			"transitive demand closure must keep unrelated Unrelated module unparsed or header-only");
	}
}
