import compiler.CompileOptions;
import compiler.Compiler;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.UsageError;
import compiler.driver.CompilerArguments;
import compiler.ir.inspect.IrInterpreter;
import project.PackageManifest;

/**
 * ADR 0047: legacy Haxe 4 compatibility APIs (`haxe.*`, `sys.*`, and gated top-level compat modules) are opt-in via
 * `--compat=haxe` / `compat = ["haxe"]`.
 */
class CompatHaxeMain {
	static function main():Void {
		testRejectedWithoutCompat("import haxe.Json;\nfunction main():Void { Json.parse(\"{}\"); }\n", "std.json.Json");
		testRejectedWithoutCompat("import sys.FileSystem;\nfunction main():Bool return FileSystem.exists(\".\");\n",
			"std.fs.Files");
		testRejectedWithoutCompat("function main():Void { haxe.Json.parse(\"{}\"); }\n", "std.json.Json");
		testRejectedWithoutCompat("function main():Bool return new EReg(\"a+\", \"\").match(\"aaa\");\n",
			"std.regex.Regex");
		testRejectedWithoutCompat("import EReg;\nfunction main():Bool return new EReg(\"a+\", \"\").match(\"aaa\");\n",
			"std.regex.Regex");
		testRejectedWithoutCompat("function main():Float return Date.now().getTime();\n",
			"std.time.DateTime or std.time.Clock");
		testRejectedWithoutCompat("import Date;\nfunction main():Float return Date.now().getTime();\n",
			"std.time.DateTime or std.time.Clock");
		testRejectedWithoutCompat("function main():Float return DateTools.seconds(1.0);\n", "std.time.*");
		testRejectedWithoutCompat("function main():Void { Xml.parse(\"<a/>\"); }\n", "std.*");
		testRejectedWithoutCompat("function main():Int { var xs:List<Int> = []; return xs.length; }\n",
			"Array or std.collections.Deque");
		testRejectedWithoutCompat("import List;\nfunction main():Int { var xs:List<Int> = []; return xs.length; }\n",
			"Array or std.collections.Deque");
		testRejectedWithoutCompat("function main():String { var b = new StringBuf(); b.add(\"hi\"); return b.toString(); }\n",
			"std.text.StringBuilder or std.bytes.BytesBuffer");
		testRejectedWithoutCompat("import haxe.ds.ObjectMap;\nclass Key { public function new() {} }\nfunction main():Void { var m = new ObjectMap<Key, Int>(); }\n",
			"std.*");
		testRejectedWithoutCompat("import haxe.StringCodes;\nfunction main():Void {}\n", "std.*");
		testRejectedWithoutCompat("import haxe.EnumTools;\nfunction main():Void {}\n", "std.*");
		testRejectedWithoutCompat("using haxe.EnumTools;\nenum Color { Red; }\nfunction main():String return Color.getName();\n",
			"std.*");
		testRejectedWithoutCompat("import haxe.PosInfos;\nfunction f(?p:PosInfos):Void {}\nfunction main():Void f();\n",
			"std.SourceLocation");
		testRejectedWithoutCompat("import haxe.CallStack;\nfunction main():Int return CallStack.callStack().length;\n",
			"std.StackTrace");
		testRejectedWithoutCompat("import haxe.Int64;\nfunction main():Int return Int64.toInt(Int64.ofInt(1));\n",
			"Int64 or std.Int64");
		testRejectedWithoutCompat("import haxe.Exception;\nfunction main():Void { throw new Exception(\"x\"); }\n",
			"Exception (std.Exception)");
		testRejectedWithoutCompat("import haxe.ValueException;\nfunction main():Void { throw new ValueException(1); }\n",
			"ValueException (std.ValueException)");
		testRejectedWithoutCompat("import haxe.Rest;\nfunction main():Int return Rest.of([1, 2]).length;\n",
			"std.Rest");
		testRejectedWithoutCompat("function main():Bool return Lambda.exists([1, 2], x -> x == 2);\n",
			"Array methods or std.iter.*");
		testRejectedWithoutCompat("import Lambda;\nfunction main():Int return Lambda.count([1, 2]);\n",
			"Array methods or std.iter.*");
		testRejectedWithoutCompat("function main():Bool return StringTools.startsWith(\"abc\", \"a\");\n",
			"String methods or std.text.*");
		testRejectedWithoutCompat("import StringTools;\nfunction main():String return StringTools.trim(\" a \");\n",
			"String methods or std.text.*");
		testRejectedWithoutCompat("function main():Void { Sys.println(\"hi\"); }\n",
			"println, std.process.*, std.io.Stdio, or std.fs.*");
		testRejectedWithoutCompat("import Sys;\nfunction main():Int return Sys.args().length;\n",
			"println, std.process.*, std.io.Stdio, or std.fs.*");
		testRejectedWithoutCompat("function main():String return Std.string(42);\n",
			"'$value', Math.trunc, is, Int.parse/Float.parse, or std.random.*");
		testRejectedWithoutCompat("import Std;\nfunction main():Int return Std.int(3.9);\n",
			"'$value', Math.trunc, is, Int.parse/Float.parse, or std.random.*");
		testRejectedWithoutCompat("function main():String return Type.getClassName(String);\n",
			"is, std.Class, std.Enum, or pattern matching");
		testRejectedWithoutCompat("import Type;\nenum Color { Red; }\nfunction main():String return Type.enumConstructor(Red);\n",
			"is, std.Class, std.Enum, or pattern matching");
		testRejectedWithoutCompat("function main():Int return Reflect.compare(1, 2);\n",
			"std.Comparison, std.json.JsonValue, or typed fields");
		testRejectedWithoutCompat("import Reflect;\nfunction main():Bool return Reflect.hasField({a: 1}, \"a\");\n",
			"std.Comparison, std.json.JsonValue, or typed fields");
		testRejectedWithoutCompat("function main():Float return hl.Gc.collections();\n", "std.memory.Collector");
		testRejectedWithoutCompat("import hl.Gc;\nfunction main():Float return Gc.collections();\n",
			"std.memory.Collector");
		testRejectedWithoutCompat("function id(b:hl.Bytes):hl.Bytes return b;\nfunction main():Void {}\n",
			"runtime.RawBytes or runtime.memory.RawPtr");
		testRejectedWithoutCompat("import hl.Bytes;\nfunction id(b:Bytes):Bytes return b;\nfunction main():Void {}\n",
			"runtime.RawBytes or runtime.memory.RawPtr");
		testRejectedWithoutCompat('function id(h:hl.Abstract<"m">):hl.Abstract<"m"> return h;\nfunction main():Void {}\n',
			"runtime.NativeHandle");
		testRejectedWithoutCompat('import hl.Abstract;\nfunction id(h:Abstract<"m">):Abstract<"m"> return h;\nfunction main():Void {}\n',
			"runtime.NativeHandle");
		testStringIntegerApiNeedsCompat();
		testAllowedWithCompat();
		testLegacyNamesFreeWithoutCompat();
		testCompatPrefixNotExposed();
		testPureStdAllowedByDefault();
		testRuntimeInternalsAllowedByDefault();
		testStdStackTraceAllowedByDefault();
		testStdInt64AndRestAllowedByDefault();
		testArgumentsAndCacheKeys();
		testManifestParsing();
		Sys.println("PASS: --compat=haxe and compat = [\"haxe\"] gate legacy haxe.*/sys.* and top-level compat classes cleanly");
	}

	/** Without compatibility a legacy module's names are free: a program may declare its own `List` or `Lambda`. */
	static function testLegacyNamesFreeWithoutCompat():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", [
			"struct List implements Equatable { public final items:Array<Int>; }",
			"class Lambda { public final value = 40; public function new() {} }",
			"function main():Int {",
			"  var list = new List([1, 1]);",
			"  return list == new List([1, 1]) ? new Lambda().value + list.items.length : 0;",
			"}"
		].join("\n"));
		var result:Dynamic = new IrInterpreter(compiler.compile("Main").ir).run("Main.main");
		if (result != 42)
			throw new haxe.Exception('Expected a program declaring List and Lambda to return 42, got $result');
	}

	static function testRejectedWithoutCompat(source:String, expectedReplacement:String):Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", source);
		var failed = false;
		try {
			compiler.compile("Main");
		} catch (error:CompileError) {
			failed = true;
			var diag = error.diagnostic;
			if (diag.code != DiagnosticCode.MISSING_MODULE)
				throw new haxe.Exception('Expected ${DiagnosticCode.MISSING_MODULE}, got ${diag.code}: ${diag.message}');
			if (!diag.message.contains("compat"))
				throw new haxe.Exception('Expected diagnostic to mention compat, got: ${diag.message}');
			if (!diag.message.contains(expectedReplacement))
				throw new haxe.Exception('Expected diagnostic to mention $expectedReplacement, got: ${diag.message}');
		}
		if (!failed)
			throw new haxe.Exception('Expected compile without --compat=haxe to fail for:\n$source');
	}

	/** ADR 0012: `String`'s UTF-16 members are Haxe's, so a program built without the compat profile does not have them. */
	static function testStringIntegerApiNeedsCompat():Void {
		var uses = [
			{name: "length", body: "return text.length;"},
			{name: "charCodeAt", body: "return text.charCodeAt(0) ?? 0;"},
			{name: "charAt", body: "return text.charAt(0).byteLength();"},
			{name: "substr", body: "return text.substr(1).byteLength();"},
			{name: "substring", body: "return text.substring(1).byteLength();"},
			{name: "indexOf", body: "return text.indexOf(\"b\");"},
			{name: "lastIndexOf", body: "return text.lastIndexOf(\"b\");"},
			{name: "charCodeAt", body: "var read = text.charCodeAt; return read(0) ?? 0;"}
		];
		for (use in uses) {
			var source = "function measure(text:String):Int { " + use.body
				+ " }\nfunction main():Int return measure(\"ab\");\n";
			var compiler = new Compiler("stdlib");
			compiler.update("Main.hx", source);
			var message:Null<String> = null;
			try {
				compiler.compile("Main");
			} catch (error:CompileError) {
				if (error.diagnostic.code != DiagnosticCode.NAME_OR_MEMBER)
					throw new haxe.Exception('Expected ${DiagnosticCode.NAME_OR_MEMBER}, got ${error.diagnostic.message}');
				message = error.diagnostic.message;
			}
			if (message == null || !message.contains('String has no field ${use.name}')
				|| !message.contains("--compat=haxe"))
				throw new haxe.Exception('Expected String.${use.name} to need --compat=haxe, got: $message\n$source');

			var compatible = new Compiler("stdlib");
			compatible.options = new CompileOptions({compatHaxe: true});
			compatible.update("Main.hx", source);
			compatible.compile("Main");
		}
		// What every program has: the views and searches, which answer the same without the profile.
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", [
			"function main():Int {",
			"  var text = \" h\u00E9llo \".trim();",
			"  return text.byteLength() == 6 && text.codePointCount() == 5 && !text.isEmpty() && text.contains(\"ll\")",
			"    && text.padStart(7, \".\").startsWith(\"..\") && text.replace(\"l\", \"L\").endsWith(\"LLo\") ? 0 : 1;",
			"}"
		].join("\n"));
		compiler.compile("Main");
	}

	static function testAllowedWithCompat():Void {
		var compiler = new Compiler("stdlib");
		compiler.options = new CompileOptions({compatHaxe: true});
		compiler.update("Main.hx", [
			"import haxe.Json;",
			"import haxe.ds.ObjectMap;",
			"import sys.FileSystem;",
			"import hl.Gc;",
			"using haxe.EnumTools;",
			"class Key { public function new() {} }",
			"enum Color { Red; Blue(v:Int); }",
			"function rawId(b:hl.Bytes):hl.Bytes return b;",
			"function handleId(h:hl.Abstract<\"m\">):hl.Abstract<\"m\"> return h;",
			"function main():Int {",
			"  var parsed = Json.parse(\"{\\\"ok\\\":true}\");",
			"  var re = new EReg(\"a+\", \"\");",
			"  var now = Date.now().getTime();",
			"  var sec = DateTools.seconds(1.0);",
			"  var xml = Xml.parse(\"<a/>\");",
			"  var list = new List<Int>();",
			"  list.add(1);",
			"  var buf = new StringBuf();",
			"  buf.add(\"ok\");",
			"  var hasTwo = Lambda.exists([1, 2], x -> x == 2);",
			"  var trimmed = StringTools.trim(\" ok \");",
			"  var objMap = new ObjectMap<Key, Int>();",
			"  var key = new Key();",
			"  objMap.set(key, 7);",
			"  var enumName = Color.getName();",
			"  var caseName = haxe.EnumTools.EnumValueTools.getName(Red);",
			"  var argCount = Sys.args().length;",
			"  var asText = Std.string(42);",
			"  var ctorName = Type.enumConstructor(Red);",
			"  var cmp = Reflect.compare(1, 2);",
			"  var gcCols = Gc.collections();",
			"  return parsed != null && FileSystem.exists(\".\") && re.match(\"aaa\") && now > 0 && sec > 0 && xml != null && list.length == 1 && buf.toString() == \"ok\" && hasTwo && trimmed == \"ok\" && objMap.get(key) == 7 && enumName == \"Color\" && caseName == \"Red\" && argCount >= 0 && asText == \"42\" && ctorName == \"Red\" && cmp < 0 && gcCols >= 0 ? 0 : 1;",
			"}"
		].join("\n"));
		compiler.compile("Main");
	}

	static function testCompatPrefixNotExposed():Void {
		for (source in [
			"import compat.EReg;\nfunction main():Void {}\n",
			"import compat.haxe.Json;\nfunction main():Void {}\n",
			"import compat.hl.Gc;\nfunction main():Void {}\n"
		]) {
			var compiler = new Compiler("stdlib");
			compiler.options = new CompileOptions({compatHaxe: true});
			compiler.update("Main.hx", source);
			var failed = false;
			try {
				compiler.compile("Main");
			} catch (_:CompileError) {
				failed = true;
			}
			if (!failed)
				throw new haxe.Exception('Expected compat.* prefix not to be resolvable for:\n$source');
		}
	}

	static function testPureStdAllowedByDefault():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", [
			"import std.json.Json;",
			"function main():Int {",
			"  return switch Json.parse(\"{\\\"ok\\\":true}\") {",
			"    case Ok(v): v.field(\"ok\") != null ? 0 : 1;",
			"    case Err(_): 1;",
			"  };",
			"}"
		].join("\n"));
		compiler.compile("Main");
	}

	static function testRuntimeInternalsAllowedByDefault():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", [
			"class Key { public function new() {} }",
			"enum Color { Red; Blue(v:Int); }",
			"function rawId(b:runtime.RawBytes):runtime.RawBytes return b;",
			"function handleId(h:runtime.NativeHandle<\"m\">):runtime.NativeHandle<\"m\"> return h;",
			"function main():Int {",
			"  var map = new Map<Key, Int>();",
			"  var k = new Key();",
			"  map.set(k, 42);",
			"  var ch = String.fromCharCode(65);",
			"  var c:Color = Blue(3);",
			"  return map.get(k) == 42 && ch == \"A\" && c.getName() == \"Blue\" && c.getIndex() == 1 && c.equals(Blue(3)) ? 0 : 1;",
			"}"
		].join("\n"));
		compiler.compile("Main");
	}

	static function testStdStackTraceAllowedByDefault():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", [
			"import std.StackTrace;",
			"function helper():StackTrace return StackTrace.callStack();",
			"function main():Int {",
			"  var trace = helper();",
			"  var text = StackTrace.format(trace);",
			"  var ex = new Exception(\"boom\");",
			"  var exText = StackTrace.toString(ex.stackTrace);",
			"  var thrown = StackTrace.exceptionStack();",
			"  return trace.length >= 0 && text != null && exText != null && thrown.length >= 0 ? 0 : 1;",
			"}"
		].join("\n"));
		compiler.compile("Main");
	}

	static function testStdInt64AndRestAllowedByDefault():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", [
			"import std.Int64;",
			"import std.Rest;",
			"function sum(...values:Int):Int {",
			"  var total = 0;",
			"  for (v in values) total += v;",
			"  return total;",
			"}",
			"function main():Int {",
			"  var wide = std.Int64.make(0, 40);",
			"  var rest = Rest.of([1, 1]);",
			"  var dynamicWide:Dynamic = wide;",
			"  return (dynamicWide is Int64) && (dynamicWide is std.Int64) && sum(...rest) == 2 ? std.Int64.toInt(wide) + 2 : 0;",
			"}"
		].join("\n"));
		compiler.compile("Main");
	}

	static function testArgumentsAndCacheKeys():Void {
		var defaultReq = CompilerArguments.parse(["--entry=Main", "Main.hx"]);
		if (defaultReq.compatHaxe == true || defaultReq.options.compatHaxe)
			throw new haxe.Exception("Default CompilerArguments should have compatHaxe == false");

		var enabledReq = CompilerArguments.parse(["--compat=haxe", "--entry=Main", "Main.hx"]);
		if (enabledReq.compatHaxe != true || !enabledReq.options.compatHaxe)
			throw new haxe.Exception("--compat=haxe should set compatHaxe == true");

		var spacedReq = CompilerArguments.parse(["--compat", "haxe", "--entry=Main", "Main.hx"]);
		if (spacedReq.compatHaxe != true || !spacedReq.options.compatHaxe)
			throw new haxe.Exception("--compat haxe should set compatHaxe == true");

		var disabledReq = CompilerArguments.parse(["--compat=haxe", "--no-compat=haxe", "--entry=Main", "Main.hx"]);
		if (disabledReq.compatHaxe == true || disabledReq.options.compatHaxe)
			throw new haxe.Exception("--no-compat=haxe should override earlier --compat=haxe");

		if (defaultReq.options.key() == enabledReq.options.key())
			throw new haxe.Exception("CompileOptions.key() must differ when compatHaxe changes");
		if (defaultReq.options.baseKey() == enabledReq.options.baseKey())
			throw new haxe.Exception("CompileOptions.baseKey() must differ when compatHaxe changes");

		var rejected = false;
		try {
			CompilerArguments.parse(["--compat=unknown", "--entry=Main", "Main.hx"]);
		} catch (_:UsageError) {
			rejected = true;
		}
		if (!rejected)
			throw new haxe.Exception("Unknown --compat= value should throw UsageError");
	}

	static function testManifestParsing():Void {
		var defaultManifest = PackageManifest.parse("demo/haxeon.toml", 'version = 1\nentry = "Main"\n');
		if (defaultManifest.compatHaxe)
			throw new haxe.Exception("Manifest without compat should default to compatHaxe == false");

		var compatManifest = PackageManifest.parse("demo/haxeon.toml",
			'version = 1\nentry = "Main"\ncompat = ["haxe"]\n');
		if (!compatManifest.compatHaxe)
			throw new haxe.Exception('Manifest with compat = ["haxe"] should set compatHaxe == true');

		if (compatManifest.withCompatHaxe(false).compatHaxe)
			throw new haxe.Exception("withCompatHaxe(false) should disable compatHaxe");

		var rejected = false;
		try {
			PackageManifest.parse("demo/haxeon.toml", 'version = 1\nentry = "Main"\ncompat = ["bogus"]\n');
		} catch (_:UsageError) {
			rejected = true;
		}
		if (!rejected)
			throw new haxe.Exception('Unknown compat profile in haxeon.toml should throw UsageError');
	}
}
