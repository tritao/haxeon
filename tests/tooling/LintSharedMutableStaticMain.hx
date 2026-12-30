import compiler.core.Paths;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.service.SharedMutableStatics;
import lint.LintCommand;
import lint.TypedLint;
import platform.HostFiles;
import runtime.SystemRandom;
import std.Exception;
import std.fs.FileTree;

/**
 * `haxeon lint --only shared-mutable-static` names each static that can change and does not say why it may be shared:
 * in token-only mode (`SharedMutableStatics`), a `static var` with storage, a module-level `var`, and a `static final`
 * or module-level `final` that starts as an empty or new container; in typed mode (`TypedLint` / `TypedSharedMutableStatics`),
 * also any `static final` (or module-level `final`) whose resolved type or concrete initializer type transitively holds
 * mutable state (`var` fields, mutable containers, mutable structs, or mutable enum payloads). It leaves constants,
 * immutable classes/structs/enums, read-only collections of immutable elements, stateless singletons, properties without
 * storage, fields, locals, declarations with a reason, and files that turn the rule off, reporting each finding once.
 * A `std.thread.Once<T>` is judged by `T` alone: left when `T` is immutable, and named for what `T` holds when it is not.
 */
class LintSharedMutableStaticMain {
	static function main():Void {
		testTokenPass();
		testTypedPass();
		println("PASS: lint names the statics that can change (token and type-aware) without duplicates, and leaves the rest");
	}

	static function testTokenPass():Void {
		var reported = names([
			"var counter = 0;",
			"final registry = new Map<String, Int>();",
			"class Store {",
			"\tstatic var count = 0;",
			"\tpublic static var hooks:Array<Int>;",
			"\t@:keep static var kept:Int;",
			"\tstatic final cache:Map<String, Int> = [];",
			"\tstatic final buffer = new StringBuf();",
			"\tstatic final byName = new haxe.ds.StringMap<Int>();",
			"\tstatic var stored(default, null):Int = 0;",
			"\t@:isVar static var backed(get, set):Int;",
			"\t#if haxeon static final cells = new Array<Int>(); #else static final rows = []; #end",
			"\t@:processWide(\"\") static var emptyReason:Int;",
			"\tstatic function get_backed() return backed;",
			"\tstatic function set_backed(value) return backed = value;",
			"}"
		]);
		expect(reported, [
			"var counter", "final registry", "var count", "var hooks", "var kept", "final cache", "final buffer",
			"final byName", "var stored",
			"var backed", "final cells", "final rows", "var emptyReason"
		]);
		var kept = names([
			"inline final LIMIT = 4;",
			"final names = [\"a\", \"b\"];",
			"class Store {",
			"\tstatic inline var MAX = 8;",
			"\tstatic final TABLE = [1, 2, 3];",
			"\tstatic final pattern = ~/a+/;",
			"\tstatic final origin = new Span(0, 0);",
			"\tstatic final empty:haxe.ds.ReadOnlyArray<Int> = [];",
			"\tstatic final none:ReadOnlyMap<String, Int> = new Map();",
			"\tstatic var size(get, never):Int;",
			"\t@:processWide(\"interned for the process\") static final table = new Map<String, Int>();",
			"\t@:threadScoped(\"set and cleared by each job\")",
			"\t@:keep",
			"\tstatic var current:Null<Int>;",
			"\tvar field = 0;",
			"\tfinal items:Array<Int> = [];",
			"\tstatic function get_size() return 0;",
			"\tfunction run() {",
			"\t\tvar local = [];",
			"\t\tfinal made = new Map<String, Int>();",
			"\t}",
			"}",
			"typedef Shape = {",
			"\tvar width:Int;",
			"}"
		]);
		expect(kept, []);

		var base = Paths.join([
			HostFiles.absolutePath("out"),
			"lint-shared-mutable-static-" + SystemRandom.next(0x7fffffff)
		]);
		HostFiles.createDirectory(base);
		try {
			var path = Paths.join([base, "Store.hx"]);
			HostFiles.writeText(path, "class Store {\n\tstatic var count = 0;\n}\n");
			if (LintCommand.run(["--only", "shared-mutable-static", path]) != 1)
				throw new Exception("lint did not report a shared static var");
			if (LintCommand.run([path]) != 0)
				throw new Exception("the opt-in rule ran without --only");
			var refused = try {
				LintCommand.run(["--fix", "--only", "shared-mutable-static", path]);
				false;
			} catch (_:compiler.core.InternalError) true;
			if (!refused)
				throw new Exception("lint --fix accepted a rule that has no fix");
			var off = Paths.join([base, "Off.hx"]);
			HostFiles.writeText(off,
				"// @lint:off shared-mutable-static: the subject of this test\nclass Off {\n\tstatic var count = 0;\n}\n");
			if (LintCommand.run(["--only", "shared-mutable-static", off]) != 0)
				throw new Exception("lint reported a static in a file that turns the rule off");
		} catch (error:Exception) {
			FileTree.removeAll(base).unwrap();
			throw error;
		}
		FileTree.removeAll(base).unwrap();
	}

	static function testTypedPass():Void {
		var base = Paths.join([
			HostFiles.absolutePath("out"),
			"lint-typed-shared-mutable-static-" + SystemRandom.next(0x7fffffff)
		]);
		try {
			write(base, "demo.workspace.toml", [
				'version = 1',
				'',
				'[[projects]]',
				'name = "app"',
				'path = "app/haxeon.toml"',
				'',
				'[[projects]]',
				'name = "clean"',
				'path = "clean/haxeon.toml"',
				''
			].join("\n"));
			write(base, "app/haxeon.toml", [
				'version = 1',
				'entry = "app.Main"',
				'sourceRoots = ["src"]',
				'',
				'[package]',
				'name = "app"',
				''
			].join("\n"));
			var mainPath = write(base, "app/src/app/Main.hx", [
				'package app;',
				'',
				'import std.collections.Deque;',
				'import std.collections.HashMap;',
				'import std.collections.ReadonlyArray;',
				'import std.collections.ReadonlyMap;',
				'import std.collections.Set;',
				'import std.thread.Once;',
				'',
				'class MutableBox {',
				'	public var count:Int = 0;',
				'	public function new() {}',
				'}',
				'',
				'class Registry {',
				'	public final items:Array<String> = [];',
				'	public function new() {}',
				'}',
				'',
				'class Inner {',
				'	public final tags:Set<String> = Set();',
				'	public function new() {}',
				'}',
				'',
				'class Outer {',
				'	public final inner:Inner;',
				'	public function new(inner:Inner) {',
				'		this.inner = inner;',
				'	}',
				'}',
				'',
				'class MutableNode {',
				'	public final next:Null<MutableNode>;',
				'	public var count:Int = 0;',
				'	public function new(?next:MutableNode) {',
				'		this.next = next;',
				'	}',
				'}',
				'',
				'class ImmutableNode {',
				'	public final next:Null<ImmutableNode>;',
				'	public final id:Int;',
				'	public function new(id:Int, ?next:ImmutableNode) {',
				'		this.id = id;',
				'		this.next = next;',
				'	}',
				'}',
				'',
				'class CycleA {',
				'	public final b:Null<CycleB>;',
				'	public var dirty:Bool = false;',
				'	public function new(?b:CycleB) {',
				'		this.b = b;',
				'	}',
				'}',
				'',
				'class CycleB {',
				'	public final a:Null<CycleA>;',
				'	public function new(?a:CycleA) {',
				'		this.a = a;',
				'	}',
				'}',
				'',
				'class Key {',
				'	public final name:String;',
				'	public final fn:(Int) -> Int;',
				'	public function new(name:String, escaping fn:(Int) -> Int) {',
				'		this.name = name;',
				'		this.fn = fn;',
				'	}',
				'}',
				'',
				'class GenericKey<T> {',
				'	public final id:String;',
				'	final decode:(Any) -> Null<T>;',
				'	public function new(id:String, escaping decode:(Any) -> Null<T>) {',
				'		this.id = id;',
				'		this.decode = decode;',
				'	}',
				'}',
				'',
				'class Empty {',
				'	public function new() {}',
				'}',
				'',
				'struct Point {',
				'	public final x:Float;',
				'	public final y:Float;',
				'}',
				'',
				'struct MutablePoint {',
				'	public var x:Float;',
				'	public var y:Float;',
				'}',
				'',
				'enum Color {',
				'	Red;',
				'	Rgb(r:Int, g:Int, b:Int);',
				'}',
				'',
				'enum Holding {',
				'	Empty;',
				'	Items(list:Array<Int>);',
				'}',
				'',
				'interface Provider {',
				'	function id():String;',
				'}',
				'',
				'class StatelessProvider implements Provider {',
				'	public function new() {}',
				'	public function id():String return "stateless";',
				'}',
				'',
				'class StatefulProvider implements Provider {',
				'	var calls:Int = 0;',
				'	public function new() {}',
				'	public function id():String {',
				'		calls++;',
				'		return "stateful";',
				'	}',
				'}',
				'',
				'class Holder<T> {',
				'	public final value:T;',
				'	public function new(value:T) {',
				'		this.value = value;',
				'	}',
				'}',
				'',
				'class MutableBase {',
				'	var version:Int = 0;',
				'	public function new() {}',
				'}',
				'',
				'class DerivedFromMutable extends MutableBase {',
				'	public final label:String;',
				'	public function new(label:String) {',
				'		super();',
				'		this.label = label;',
				'	}',
				'}',
				'',
				'class LazyTags {',
				'	public final tags = Once<Array<String>>();',
				'	public function new() {}',
				'}',
				'',
				'class LazyOrigin {',
				'	public final origin = Once<Point>();',
				'	public function new() {}',
				'}',
				'',
				'class Lazy<T> {',
				'	public final value = Once<T>();',
				'	public function new() {}',
				'}',
				'',
				'final modRegistry = Registry();',
				'final modKey = Key("ok", x -> x + 1);',
				'final modOnce = Once<ReadonlyArray<String>>();',
				'',
				'class Cases {',
				'	static final badBox = MutableBox();',
				'	static final badRegistry = Registry();',
				'	static final badOuter = Outer(Inner());',
				'	static final badCycle = MutableNode();',
				'	static final badCycleB = CycleB(CycleA());',
				'	static final badStruct = MutablePoint(1.0, 2.0);',
				'	static final badEnum:Holding = Items([1]);',
				'	static final badProvider:Provider = StatefulProvider();',
				'	static final badGeneric:Holder<Array<Int>> = Holder([1]);',
				'	static final badDerived = DerivedFromMutable("v");',
				'	static final badHashMap = HashMap<String, Int>();',
				'	static final badDeque = Deque<Int>();',
				'	static final dedupArrayLit = [1, 2];',
				'	static final dedupEmptyArray:Array<Int> = [];',
				'	static final dedupMap = Map<String, Int>();',
				'	static var dedupVar = 0;',
				'	@:processWide("") static final badEmptyReason = Registry();',
				'	static final badOnceArray = new Once<Array<Int>>();',
				'	static final badOnceBox = new Once<MutableBox>();',
				'	static final badOnceDeclared:Once<Registry> = Once();',
				'	static final badOnceStruct = Once<MutablePoint>();',
				'	static final badOnceNullable = Once<Null<MutableBox>>();',
				'	static final badOnceElement = Once<ReadonlyArray<MutableBox>>();',
				'	static final badOnceNested = Once<Once<Set<Int>>>();',
				'	static final badOnceField = LazyTags();',
				'	static final badOnceGeneric = Lazy<Array<Int>>();',
				'	static var badOnceVar = Once<Int>();',
				'',
				'	static final okKey = Key("k", x -> x * 2);',
				'	static final okGenericKey = GenericKey<Int>("n", raw -> raw is Int ? cast raw : null);',
				'	static final okEmpty = Empty();',
				'	static final okReadonly:ReadonlyArray<String> = ["a", "b"];',
				'	static final okReadonlyMap:ReadonlyMap<String, Int> = ["a" => 1];',
				'	static final okPoint = Point(1.0, 2.0);',
				'	static final okColor:Color = Rgb(1, 2, 3);',
				'	static final okImmNode = ImmutableNode(1, ImmutableNode(2));',
				'	static final okProvider:Provider = StatelessProvider();',
				'	static final okGeneric:Holder<Int> = Holder(42);',
				'	static final okOnceReadonly = new Once<ReadonlyArray<Int>>();',
				'	static final okOnceStruct = new Once<Point>();',
				'	static final okOnceClass = new Once<Key>();',
				'	static final okOnceDeclared:Once<ReadonlyMap<String, Int>> = Once();',
				'	static final okOnceScalar = Once<Int>();',
				'	static final okOnceNullable = Once<Null<Color>>();',
				'	static final okOnceNested = Once<Once<String>>();',
				'	static final okOnceField = LazyOrigin();',
				'	static final okOnceGeneric = Lazy<Float>();',
				'	static inline final OK_INLINE = 7;',
				'	@:processWide("shared registry by design") static final okProcessWide = Registry();',
				'	@:threadScoped("cleared per job") static final okThreadScoped = MutableBox();',
				'}',
				'',
				'function main():Void {',
				'	_ = modRegistry;',
				'	_ = modKey;',
				'	_ = modOnce;',
				'}',
				''
			].join("\n"));

			var offPath = write(base, "app/src/app/Suppressed.hx", [
				'// @lint:off shared-mutable-static: intentionally suppressed in test',
				'package app;',
				'',
				'import app.Main.Registry;',
				'',
				'class Suppressed {',
				'	static final reg = Registry();',
				'}',
				''
			].join("\n"));

			write(base, "clean/haxeon.toml", [
				'version = 1',
				'entry = "clean.Main"',
				'sourceRoots = ["src"]',
				'',
				'[package]',
				'name = "clean"',
				''
			].join("\n"));
			var cleanPath = write(base, "clean/src/clean/Main.hx", [
				'package clean;',
				'',
				'import std.collections.ReadonlyArray;',
				'import std.thread.Once;',
				'',
				'struct Vec2 {',
				'	public final x:Float;',
				'	public final y:Float;',
				'}',
				'',
				'class PureKey {',
				'	public final name:String;',
				'	public final fn:(Int) -> Int;',
				'	public function new(name:String, escaping fn:(Int) -> Int) {',
				'		this.name = name;',
				'		this.fn = fn;',
				'	}',
				'}',
				'',
				'class Clean {',
				'	static final ORIGIN = Vec2(0.0, 0.0);',
				'	static final KEY = PureKey("id", n -> n);',
				'	static final NAMES:ReadonlyArray<String> = ["a", "b"];',
				'	static final TABLE = new Once<ReadonlyArray<Int>>();',
				'	static final CENTER = new Once<Vec2>();',
				'}',
				'',
				'function main():Void {}',
				''
			].join("\n"));

			var expectedNames = [
				"modRegistry",
				"badBox",
				"badRegistry",
				"badOuter",
				"badCycle",
				"badCycleB",
				"badStruct",
				"badEnum",
				"badProvider",
				"badGeneric",
				"badDerived",
				"badHashMap",
				"badDeque",
				"dedupArrayLit",
				"dedupEmptyArray",
				"dedupMap",
				"dedupVar",
				"badEmptyReason",
				"badOnceArray",
				"badOnceBox",
				"badOnceDeclared",
				"badOnceStruct",
				"badOnceNullable",
				"badOnceElement",
				"badOnceNested",
				"badOnceField",
				"badOnceGeneric",
				"badOnceVar"
			];

			var report = TypedLint.find("shared-mutable-static", [mainPath, offPath], "/");
			assertTypedFindings("TypedLint.find", mainPath, report, expectedNames);
			// The reason is what the value holds, never the lock, flag or slot `Once` makes it with.
			expectReason(report, "badOnceArray", "(Array)");
			expectReason(report, "badOnceBox", '(mutable field "count" on MutableBox)');
			expectReason(report, "badOnceNested", "(Set)");
			expectReason(report, "badOnceField", "(Array)");

			var wsReport = TypedLint.findWorkspace("shared-mutable-static", Paths.join([base, "demo.workspace.toml"]),
				[], base, "stdlib");
			assertTypedFindings("TypedLint.findWorkspace", mainPath, wsReport, expectedNames);

			var cleanReport = TypedLint.find("shared-mutable-static", [cleanPath], "/");
			if (cleanReport.failed || cleanReport.lines.length != 0)
				throw new Exception('Expected clean file to pass, got failed=${cleanReport.failed}:\n${cleanReport.lines.join("\n")}');

			// Verify LintCommand.run delegates to typedRules cleanly and produces no duplicate findings.
			var typedCalls = 0;
			var status = LintCommand.run(["--only", "shared-mutable-static", mainPath], "stdlib",
				(rule, files, fix) -> {
					typedCalls++;
					if (rule != "shared-mutable-static" || fix)
						throw new Exception('Unexpected typed call: $rule fix=$fix');
					var r = TypedLint.find(rule, files, "/", "stdlib");
					assertTypedFindings("LintCommand->TypedLint", mainPath, r, expectedNames);
					return r.lines.length > 0 || r.failed ? 1 : 0;
				});
			if (status != 1 || typedCalls != 1)
				throw new Exception('Expected LintCommand status=1 and typedCalls=1, got status=$status calls=$typedCalls');
		} catch (error:Exception) {
			FileTree.removeAll(base).unwrap();
			throw error;
		}
		FileTree.removeAll(base).unwrap();
	}

	static function assertTypedFindings(label:String, mainPath:String, report:TypedLint.TypedLintReport,
			expectedNames:Array<String>):Void {
		if (report.failed)
			throw new Exception('$label failed to type:\n${report.lines.join("\n")}');
		var actualNames:Array<String> = [];
		var seenLines:Map<String, Bool> = [];
		for (line in report.lines) {
			if (!line.startsWith(mainPath + ":"))
				throw new Exception('$label reported unexpected file: $line');
			var rest = line.removePrefix(mainPath + ":");
			var located = Needed.present(rest.splitOnce(":"), rest);
			var lineNo = located.before;
			var msg = located.after.trim();
			var name = extractStaticName(msg);
			var lineKey = lineNo + ":" + name;
			if (seenLines.exists(lineKey))
				throw new Exception('$label produced duplicate finding on line $lineNo for "$name": $line');
			seenLines.set(lineKey, true);
			actualNames.push(name);
		}
		expect(actualNames, expectedNames);
	}

	static function expectReason(report:TypedLint.TypedLintReport, name:String, reason:String):Void {
		for (line in report.lines)
			if (line.contains('static final $name ')) {
				if (!line.contains('holds mutable state $reason '))
					throw new Exception('expected "$name" to be reported for $reason, got: $line');
				return;
			}
		throw new Exception('"$name" was not reported');
	}

	static function extractStaticName(message:String):String {
		var parts = message.split(" ");
		// "static final <name> ..." or "static var <name> ..."
		if (parts.length >= 3 && parts[0] == "static")
			return parts[2];
		return message;
	}

	static function write(base:String, rel:String, content:String):String {
		var full = Paths.join([base, rel]);
		var dir = Paths.directory(full);
		if (!HostFiles.exists(dir))
			HostFiles.createDirectory(dir);
		HostFiles.writeText(full, content);
		return full;
	}

	static function names(lines:Array<String>):Array<String>
		return [
			for (found in SharedMutableStatics.find(FormatTokenTools.code("Test.hx", lines.join("\n") + "\n")))
				'${found.kind} ${found.name}'
		];

	static function expect(actual:Array<String>, expected:Array<String>):Void
		if (actual.join(", ") != expected.join(", "))
			throw new Exception('found [${actual.join(", ")}], expected [${expected.join(", ")}]');
}
