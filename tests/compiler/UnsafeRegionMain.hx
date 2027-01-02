import compiler.Compiler;
import compiler.core.Diagnostic.CompileError;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import compiler.formatter.FormatConfig.FormatConfigTools;
import compiler.formatter.Formatter;
import platform.HostFiles;
import runtime.SystemRandom;
import std.process.Environment;

/**
 * Verifies explicit `unsafe` regions for raw memory (`E1039`):
 * - `unsafe { ... }` block statements and block expressions (returning values, nested, definite assignment, null-safety init).
 * - `unsafe function` declarations (top-level, class/struct/abstract/interface/enum methods, constructors, overrides).
 * - Contextual keyword preservation (`unsafe` remains a valid variable/field/function identifier).
 * - Exact safe vs unsafe boundary for `RawPtr`, `Span`, `NativeSpan`, `CollectedBlocks`, and `unsafe` functions.
 * - Closures inside `unsafe` do not inherit `unsafe`, and `unsafe` functions cannot be torn off as function values.
 * - Formatter round-trip idempotency and incremental / query-store restart invalidation.
 */
class UnsafeRegionMain {
	static final PRELUDE = [
		"import runtime.memory.CollectedBlocks;",
		"import runtime.memory.NativeArena;",
		"import runtime.memory.NativeSpan;",
		"import runtime.memory.RawPtr;",
		"import runtime.memory.Span;",
		"struct Pair { public var a:Int32; public var b:Int32; }",
	].join("\n");

	static function main():Void {
		checkExecutionAndSyntax();
		checkUnsafeBoundaryErrors();
		checkClosuresAndTearOffs();
		checkOverridesAndInterfaces();
		checkContextualIdentifiersAndModifiers();
		checkFormatterRoundTrip();
		checkIncrementalAndQueryStore();
		println("PASS: Explicit unsafe regions (E1039), contextual syntax, closures, overrides, formatter, and query-store restart");
	}

	static function checkExecutionAndSyntax():Void {
		var source = PRELUDE + "\n"
			+ "unsafe function writePair(ptr:RawPtr<Pair>, a:Int32, b:Int32):Void {\n"
			+ "\tptr.ref.a = a;\n"
			+ "\tptr.ref.b = b;\n"
			+ "}\n"
			+ "unsafe inline function readSum(ptr:RawPtr<Pair>):Int32 {\n"
			+ "\treturn ptr.ref.a + ptr.ref.b;\n"
			+ "}\n"
			+ "class Box {\n"
			+ "\tpublic var ptr:RawPtr<Int32>;\n"
			+ "\tpublic unsafe function new(p:RawPtr<Int32>, initial:Int32) {\n"
			+ "\t\tunsafe {\n"
			+ "\t\t\tptr = p;\n"
			+ "\t\t}\n"
			+ "\t\tptr.store(initial);\n"
			+ "\t}\n"
			+ "\tpublic function read():Int32 return unsafe { ptr.load() };\n"
			+ "\tpublic static unsafe function readAt(p:RawPtr<Int32>, i:Int):Int32 return p.offset(i).load();\n"
			+ "}\n"
			+ "interface RawReader {\n"
			+ "\tunsafe function peek(p:RawPtr<Int32>):Int32;\n"
			+ "\tunsafe function peekPlus(p:RawPtr<Int32>):Int32 { return peek(p) + 1; }\n"
			+ "}\n"
			+ "class SafeReader implements RawReader {\n"
			+ "\tpublic function new() {}\n"
			+ "\tpublic function peek(p:RawPtr<Int32>):Int32 return unsafe { p.load() };\n"
			+ "}\n"
			+ "enum Mode {\n"
			+ "\tRead;\n"
			+ "\tpublic unsafe function read(p:RawPtr<Int32>):Int32 return p.load();\n"
			+ "}\n"
			+ "function main():Int {\n"
			+ "\tvar arena = new NativeArena(128);\n"
			+ "\tvar pair:RawPtr<Pair> = arena.alloc(1);\n"
			+ "\t// Safe pointer inspection and layout queries outside unsafe.\n"
			+ "\tvar none:RawPtr<Int32> = RawPtr.nullPtr();\n"
			+ "\tif (!none.isNull() || pair.isNull() || sizeof<Pair>() != 8) return 1;\n"
			+ "\t// Block statement form + definite assignment.\n"
			+ "\tvar assigned:Int32;\n"
			+ "\tunsafe {\n"
			+ "\t\twritePair(pair, 10, 12);\n"
			+ "\t\tassigned = readSum(pair);\n"
			+ "\t}\n"
			+ "\tif (assigned != 22) return 2;\n"
			+ "\t// Multi-statement block expression yielding a value.\n"
			+ "\tvar ints:RawPtr<Int32> = arena.alloc(3);\n"
			+ "\tvar box = unsafe { new Box(ints, 5) };\n"
			+ "\tvar exprVal = unsafe {\n"
			+ "\t\tvar next = ints.offset(1);\n"
			+ "\t\tnext.store(7);\n"
			+ "\t\tBox.readAt(ints, 1) + box.read();\n"
			+ "\t};\n"
			+ "\tif (exprVal != 12) return 3;\n"
			+ "\t// Safe checked NativeSpan access outside unsafe.\n"
			+ "\tvar span = unsafe { new NativeSpan<Int32>(ints, 2) };\n"
			+ "\tvar checkedSum = span.get(0) + span.get(1) + span.slice(0, 2).length();\n"
			+ "\tvar borrowed = span.borrow(s -> s.get(0) + s.get(1));\n"
			+ "\tif (checkedSum != 14 || borrowed != 12) return 4;\n"
			+ "\t// Interface + enum unsafe methods.\n"
			+ "\tvar reader:RawReader = new SafeReader();\n"
			+ "\tvar fromIface = unsafe { reader.peekPlus(ints) };\n"
			+ "\tvar fromEnum = unsafe { Mode.Read.read(ints) };\n"
			+ "\tif (fromIface != 6 || fromEnum != 5) return 5;\n"
			+ "\t// Closure containing its own unsafe block.\n"
			+ "\tvar getter = () -> unsafe { ints.load() };\n"
			+ "\tvar fromClosure = getter();\n"
			+ "\t// Empty unsafe block expression & nested unsafe.\n"
			+ "\tunsafe {}\n"
			+ "\tvar nested = unsafe { unsafe { ints.offset(0).load() } };\n"
			+ "\tarena.dispose();\n"
			+ "\treturn (assigned + exprVal + fromClosure + nested - 2) == 42 ? 42 : 6;\n"
			+ "}\n";
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", source);
		var exit = GeneratedProgramRunner.exitCode(compiler.compile("Main"));
		if (exit != 42)
			throw 'unsafe region execution returned $exit, expected 42';
	}

	static function checkUnsafeBoundaryErrors():Void {
		reject("function f(p:RawPtr<Int32>):Int32 return p.load();", "RawPtr.load");
		reject("function f(p:RawPtr<Int32>):Void p.store(1);", "RawPtr.store");
		reject("function f(p:RawPtr<Int32>):RawPtr<Int32> return p.offset(1);", "RawPtr.offset");
		reject("function f(p:RawPtr<Int32>):RawPtr<Int32> return p.byteOffset(4);", "RawPtr.byteOffset");
		reject("function f(p:RawPtr<Int32>):RawPtr<UInt8> return p.castTo();", "RawPtr.castTo");
		reject("function f(p:RawPtr<Pair>):Int32 return p.ref.a;", "RawPtr.ref");
		reject("function f(p:RawPtr<Pair>):Void p.ref.a = 1;", "RawPtr.ref");
		reject("function f():RawPtr<Int32> return RawPtr.frameBytes(8);", "RawPtr.frameBytes");
		reject("function f(p:RawPtr<Int32>):Span<Int32> return new Span<Int32>(p, 1, RawPtr.nullPtr());",
			"runtime.memory.Span.new");
		reject("function f(p:RawPtr<Int32>):NativeSpan<Int32> return new NativeSpan<Int32>(p, 1);",
			"runtime.memory.NativeSpan.new");
		reject("function f(s:NativeSpan<Int32>):Span<Int32> return s.asSpan();", "runtime.memory.NativeSpan.asSpan");
		reject("function f(s:NativeSpan<Int32>):RawPtr<Int32> return s.data();", "runtime.memory.NativeSpan.data");
		reject("function f(p:RawPtr<UInt8>):Void CollectedBlocks.free(p);",
			"runtime.memory.CollectedBlocks.free");
		reject("unsafe function danger():Int return 1; function caller():Int return danger();",
			'Calling unsafe function "Main.danger"');
		reject("class A { public static unsafe function danger():Int return 1; } function caller():Int return A.danger();",
			'Calling unsafe function "A.danger"');
		reject("class A { public function new() {} unsafe function inner():Int return 1; public function caller():Int return inner(); }",
			'Calling unsafe function "A.inner"');
		reject("class A { public unsafe function new() {} } function caller():A return new A();",
			'Calling unsafe function "A.new"');
		// Postfix outside `unsafe { ... }` is still checked.
		reject("function f(p:RawPtr<Int32>):Int32 return unsafe { p.offset(1) }.load();", "RawPtr.load");
	}

	static function checkClosuresAndTearOffs():Void {
		// Closures inside unsafe block or unsafe function do NOT inherit unsafe.
		reject("function f(p:RawPtr<Int32>):() -> Int32 return unsafe { () -> p.load() };", "RawPtr.load");
		reject("unsafe function f(p:RawPtr<Int32>):() -> Int32 return () -> p.load();", "RawPtr.load");
		reject("unsafe function f(p:RawPtr<Int32>):() -> Int32 return function():Int32 return p.load();",
			"RawPtr.load");
		// Unsafe function tear-offs are rejected even inside `unsafe { ... }`.
		reject("unsafe function danger():Int return 1; function f():() -> Int return unsafe { danger };",
			"cannot be used as a function value");
		reject("class A { public function new() {} public unsafe function danger():Int return 1; }"
			+ " function f(a:A):() -> Int return unsafe { a.danger };",
			"cannot be used as a function value");
		// Explicit closure with its own unsafe block is accepted.
		accept("unsafe function danger():Int return 1; function f():() -> Int return () -> unsafe { danger() };");
	}

	static function checkOverridesAndInterfaces():Void {
		// Safe override of unsafe base method is allowed.
		accept("class Base { public function new() {} public unsafe function op():Int return 1; }\n"
			+ "class Child extends Base { public function new() super(); override public function op():Int return 2; }");
		// Unsafe override of safe base method is rejected.
		rejectCode("class Base { public function new() {} public function op():Int return 1; }\n"
			+ "class Child extends Base { public function new() super(); override public unsafe function op():Int return 2; }",
			"E1020", "is unsafe");
		// Safe implementation of unsafe interface method is allowed.
		accept("interface Raw { unsafe function op():Int; }\n"
			+ "class Impl implements Raw { public function new() {} public function op():Int return 1; }");
		// Unsafe implementation of safe interface method is rejected.
		rejectCode("interface Safe { function op():Int; }\n"
			+ "class Impl implements Safe { public function new() {} public unsafe function op():Int return 1; }",
			"E1003", "is unsafe");
	}

	static function checkContextualIdentifiersAndModifiers():Void {
		// `unsafe` remains a normal identifier everywhere it is not `unsafe { ... }` or `unsafe function`.
		accept("class Holder {\n"
			+ "\tpublic var unsafe:Int = 1;\n"
			+ "\tpublic function new() {}\n"
			+ "\tpublic function call():Int {\n"
			+ "\t\tvar unsafe = false;\n"
			+ "\t\tfinal x:Null<String> = null;\n"
			+ "\t\tif (unsafe && x == null) return 0;\n"
			+ "\t\treturn this.unsafe;\n"
			+ "\t}\n"
			+ "}\n"
			+ "function unsafe():Int return 42;");
		// `unsafe` on a variable declaration is rejected cleanly.
		rejectCode("class Bad { public unsafe var x:Int = 1; public function new() {} }", "E1007",
			"Invalid modifier 'unsafe'");
	}

	static function checkFormatterRoundTrip():Void {
		var sample = "import runtime.memory.RawPtr;\n\n"
			+ "class Sample {\n"
			+ "\tpublic static unsafe function read(ptr:RawPtr<Int32>):Int32 {\n"
			+ "\t\treturn ptr.load();\n"
			+ "\t}\n\n"
			+ "\tpublic static function wrap(ptr:RawPtr<Int32>):Int32 {\n"
			+ "\t\tunsafe {\n"
			+ "\t\t\tptr.store(42);\n"
			+ "\t\t}\n"
			+ "\t\tvar value = unsafe {\n"
			+ "\t\t\tvar next = ptr.offset(0);\n"
			+ "\t\t\tnext.load();\n"
			+ "\t\t};\n"
			+ "\t\tvar fn = () -> unsafe { ptr.load(); };\n"
			+ "\t\treturn value + fn();\n"
			+ "\t}\n"
			+ "}\n";
		var config = FormatConfigTools.make(4, false),
			once = Formatter.format(sample, config),
			twice = once == null ? null : Formatter.format(once, config);
		if (once == null || once != twice)
			throw 'Formatter was not idempotent on unsafe syntax:\n--- once ---\n$once\n--- twice ---\n$twice';
		var compiler = new Compiler("stdlib");
		compiler.update("Sample.hx", once + "\nfunction main():Int return 0;\n");
		compiler.compile("Sample");
	}

	static function checkIncrementalAndQueryStore():Void {
		// Warm edit: marking a callee `unsafe` must invalidate and reject its safe caller.
		var inc = new Compiler("stdlib");
		inc.update("Api.hx", "class Api { public static function op():Int return 1; }");
		inc.update("Main.hx", "import Api; function main():Int return Api.op();");
		inc.compile("Main");
		inc.update("Api.hx", "class Api { public static unsafe function op():Int return 1; }");
		try {
			inc.compile("Main");
			throw "Expected warm edit adding `unsafe` to callee to reject safe caller";
		} catch (error:CompileError) {
			if (error.diagnostic.code != "E1039")
				throw 'expected E1039 after warm edit, got ${error.diagnostic.format()}';
		}

		// Query-store restart round-trip: persist `unsafe function`, reload into a fresh session, and verify E1039.
		var temp = Environment.variable("TMPDIR") ?? "out",
			root = temp + "/unsafe-store-" + SystemRandom.next(0x7fffffff),
			apiPath = root + "/Api.hx",
			mainPath = root + "/Main.hx";
		HostFiles.createDirectory(root);
		defer std.fs.Files.removeTree(root).unwrap();
		HostFiles.writeText(apiPath, "class Api { public static unsafe function op():Int return 42; }\n");
		HostFiles.writeText(mainPath, "import Api; function main():Int return unsafe { Api.op() };\n");
		var arguments = [
			"--target=hl",
			"--entry=Main",
			"--no-output",
			"--root=" + root,
			"--build-cache=" + root + "/store",
			"--verbosity=quiet",
			apiPath,
			mainPath
		];
		var request1 = CompilerArguments.parse(arguments),
			session1 = new CompilerSession("unsafe-test");
		defer session1.reset();
		CompilerDriver.check(request1, _ -> {}, session1, null, _ -> {});
		session1.saveQueryStore(request1);

		HostFiles.writeText(mainPath, "import Api; function main():Int return Api.op();\n");
		var request2 = CompilerArguments.parse(arguments),
			session2 = new CompilerSession("unsafe-test");
		defer session2.reset();
		try {
			CompilerDriver.check(request2, _ -> {}, session2, null, _ -> {});
			throw "Expected restarted compiler from query store to reject safe call to persisted unsafe function";
		} catch (error:CompileError) {
			if (error.diagnostic.code != "E1039")
				throw 'expected E1039 after query-store restart, got ${error.diagnostic.format()}';
		}
	}

	static function sourceOf(declarations:String):String
		return PRELUDE + "\n" + declarations + "\nfunction main():Int return 0;";

	static function accept(declarations:String):Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", sourceOf(declarations));
		compiler.compile("Main");
	}

	static function reject(declarations:String, fragment:String):Void
		rejectCode(declarations, "E1039", fragment);

	static function rejectCode(declarations:String, code:String, ?fragment:String):Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", sourceOf(declarations));
		try
			compiler.compile("Main")
		catch (error:CompileError) {
			if (error.diagnostic.code != code || (fragment != null && !error.diagnostic.message.contains(fragment)))
				throw 'expected $code${fragment == null ? "" : ' "$fragment"'} for $declarations, got ${error.diagnostic.format()}';
			return;
		}
		throw 'accepted unexpectedly: $declarations';
	}
}
