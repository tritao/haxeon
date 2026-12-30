import compiler.core.InternalError;
import compiler.core.Paths;
import lint.LintCommand;
import platform.HostFiles;
import runtime.SystemRandom;
import std.fs.FileTree;

/**
 * Verifies the Wave 2 & Wave 3 opt-in style, stdlib, bug-prevention, policy, and maintainability lint rules,
 * plus enhancements to `redundant-boolean`, `nan-comparison`, and `duplicate-branch`.
 */
class LintQualityRulesMain {
	static function main():Void {
		var base = Paths.join([HostFiles.absolutePath("out"), "lint-quality-rules-" + SystemRandom.next(0x7fffffff)]);
		HostFiles.createDirectory(base);
		try {
			testNullIdioms(base);
			testStyleIdioms(base);
			testStdlibIdioms(base);
			testBugPrevention(base);
			testPolicyAndMaintainability(base);
			testEnhancedExistingRules(base);
		} catch (e:Exception) {
			FileTree.removeAll(base).unwrap();
			throw e;
		}
		FileTree.removeAll(base).unwrap();
		println("PASS: LintQualityRulesMain");
	}

	static function assertOptIn(rule:String, dir:String, samplePath:String, source:String):String {
		var mockTyped = (_:String, _:Array<String>, _:Bool) -> 0;
		if (LintCommand.run([samplePath]) != 0)
			throw new Exception('default lint must not run opt-in rule "$rule"');
		if (LintCommand.run(["--all", samplePath], null, mockTyped) != 0)
			throw new Exception('--all must not run opt-in rule "$rule"');
		if (LintCommand.run(["--only", rule, samplePath]) != 1)
			throw new Exception('--only $rule did not report findings on $samplePath');
		var suppressed = Paths.join([dir, 'Suppressed_${rule.replace("-", "_")}.hx']);
		HostFiles.writeText(suppressed, '// @lint:off $rule\n$source');
		if (LintCommand.run(["--only", rule, suppressed]) != 0)
			throw new Exception('expected @lint:off $rule to suppress findings');
		return suppressed;
	}

	static function assertUnfixable(rule:String, filePath:String):Void {
		var threw = false;
		try {
			LintCommand.run(["--fix", "--only", rule, filePath]);
		} catch (e:InternalError) {
			threw = e.message.contains("has no fix");
		}
		if (!threw)
			throw new Exception('expected --fix --only $rule to throw InternalError');
	}

	static function assertFix(rule:String, dir:String, name:String, source:String, mustContain:Array<String>,
			mustNotContain:Array<String>):String {
		var path = Paths.join([dir, name]);
		HostFiles.writeText(path, source);
		assertOptIn(rule, dir, path, source);
		if (LintCommand.run(["--fix", "--only", rule, path]) != 0)
			throw new Exception('--fix --only $rule returned non-zero on $name');
		var after = HostFiles.readText(path);
		for (expected in mustContain)
			if (!after.contains(expected))
				throw new Exception('rule "$rule" fix output missing "$expected":\n$after');
		for (forbidden in mustNotContain)
			if (after.contains(forbidden))
				throw new Exception('rule "$rule" fix output still contains "$forbidden":\n$after');
		// Fix must be idempotent (0 findings on second check).
		if (LintCommand.run(["--only", rule, path]) != 0)
			throw new Exception('rule "$rule" still reported findings after --fix:\n$after');
		return after;
	}

	static function testNullIdioms(base:String):Void {
		var dir = Paths.join([base, "null-idioms"]);
		HostFiles.createDirectory(dir);

		assertFix("prefer-null-coalesce", dir, "Coalesce.hx", [
			'function f(a:Null<String>, b:Null<Int>):String {',
			'\tfinal x = a == null ? "def" : a;',
			'\tfinal y = b != null ? b : 42;',
			'\tfinal z = (b != null) ? b : (1 + 2);',
			'\tfinal w = b != null ? b : (1 + 2) * 3;',
			'\tfinal ok = a ?? "already";',
			'\tfinal ok2 = b ?? (a == "" ? 1 : 2);',
			'\tfinal ok3 = a ?? "a:b?c";',
			'\treturn x + y + z + w + ok + ok2 + ok3;',
			'}',
			''
		].join("\n"), [
			'a ?? "def"',
			'b ?? 42',
			'final z = b ?? 1 + 2;',
			'final w = b ?? (1 + 2) * 3;',
			'a ?? "already"',
			'final ok2 = b ?? (a == "" ? 1 : 2);',
			'final ok3 = a ?? "a:b?c";'
		], [
			'a == null ?',
			'b != null ?',
			'1 + 2))',
			'$null-coalesce'
		]);

		assertFix("prefer-safe-navigation", dir, "SafeNav.hx", [
			'class Inner { public var label:String; }',
			'class Box {',
			'\tpublic var label:String;',
			'\tpublic var inner:Inner;',
			'\tpublic var items:Map<String, String>;',
			'\tpublic function ping():Void {}',
			'\tpublic function use(s:String):Void {}',
			'}',
			'function f(box:Null<Box>, key:{id:String}):Null<String> {',
			'\tfinal a = box == null ? null : box.label;',
			'\tfinal b = box == null ? "none" : box.label;',
			'\tfinal c = box == null ? null : box.inner.label;',
			'\tfinal d = box == null ? null : box.items.get(key.id);',
			'\tif (box != null) box.ping();',
			'\tif (box != null) box.use(box.label);',
			'\treturn a ?? b ?? c ?? d;',
			'}',
			''
		].join("\n"), [
			'final a = box?.label;',
			'final b = box == null ? "none" : box.label;',
			'box?.inner?.label',
			'box?.items?.get(key.id)',
			'box?.ping();',
			'if (box != null) box.use(box.label);'
		],
			[
				'box == null ? null',
				'box?.label ?? "none"',
				'if (box != null) box.ping',
				'box?.inner.label',
				'box?.items.get',
				'box?.use('
			]);
	}

	static function testStyleIdioms(base:String):Void {
		var dir = Paths.join([base, "style-idioms"]);
		HostFiles.createDirectory(dir);

		assertFix("single-declarator-per-var", dir, "MultiVar.hx", [
			'function f():Int {',
			'\tfinal a = 1, b = 2, c = 3;',
			'\treturn a + b + c;',
			'}',
			''
		].join("\n"), [
			'final a = 1;',
			'final b = 2;',
			'final c = 3;'
		], ['a = 1, b = 2']);

		// Verify splitting unlocks `prefer-final` in a combined `--fix` pass.
		var combined = Paths.join([dir, "SplitAndFinal.hx"]);
		HostFiles.writeText(combined,
			'function f():Int {\n\tvar kept = 1, changed = 2;\n\tchanged = 3;\n\treturn kept + changed;\n}\n');
		if (LintCommand.run(["--fix", "--only", "single-declarator-per-var,prefer-final", combined]) != 0)
			throw new Exception("expected combined single-declarator-per-var + prefer-final --fix to succeed");
		var combinedOut = HostFiles.readText(combined);
		if (!combinedOut.contains("final kept = 1;") || !combinedOut.contains("var changed = 2;"))
			throw new Exception('expected kept -> final and changed -> var, got:\n$combinedOut');

		assertFix("modern-function-type", dir, "FnTypes.hx", [
			'function f(cb:Void->Void, pred:Int->Bool, cmp:Int->Int->Int):Void {',
			'\tcb();',
			'\tpred(cmp(1, 2));',
			'}',
			''
		].join("\n"), [
			'cb:() -> Void',
			'pred:(Int) -> Bool',
			'cmp:(Int, Int) -> Int'
		], [
			'Void->Void',
			'Int->Bool'
		]);

		assertFix("prefer-inline-final", dir, "InlineFinal.hx", [
			'class Consts {',
			'\tpublic static inline var LIMIT = 10;',
			'\tinline static var OTHER = 20;',
			'}',
			''
		].join("\n"), [
			'static inline final LIMIT = 10;',
			'inline static final OTHER = 20;'
		], [
			'inline var',
			'static var'
		]);

		assertFix("redundant-optional-param", dir, "OptParam.hx", [
			'function f(?a:Null<Int>, ?b:Float = 1.5, ?c:Null<String> = null):Void {}',
			''
		].join("\n"), [
			'?a:Int',
			'b:Float = 1.5',
			'?c:String = null'
		], [
			'?a:Null<Int>',
			'?b:Float = 1.5'
		]);

		HostFiles.writeText(Paths.join([dir, "Helper.hx"]), 'package demo.sub;\nclass Helper {}\n');
		HostFiles.writeText(Paths.join([dir, "Multi.hx"]), 'package demo.sub;\nclass Multi {}\ntypedef Sub = Int;\n');
		HostFiles.writeText(Paths.join([dir, "Kind.hx"]), 'package demo.sub;\nenum Kind { A; B; }\n');
		assertFix("redundant-same-package-import", dir, "SamePkg.hx", [
			'package demo.sub;',
			'',
			'import demo.other.Keep;',
			'import demo.sub.Helper;',
			'import demo.sub.Kind;',
			'import demo.sub.Multi;',
			'',
			'class SamePkg {',
			'\tpublic var k:Keep;',
			'\tpublic var h:Helper;',
			'\tpublic var s:Sub;',
			'\tpublic var kind:Kind = A;',
			'}',
			''
		].join("\n"), [
			'import demo.other.Keep;',
			'import demo.sub.Multi;',
			'import demo.sub.Kind;'
		], ['import demo.sub.Helper;']);

		assertFix("redundant-qualified-name", dir, "QualName.hx", [
			'import demo.core.Key;',
			'',
			'@:allow(demo.core.Key)',
			'class QualName {',
			'\tpublic static final SLOT = demo.core.Key.make("a");',
			'\tpublic var sub:demo.core.Key.SubType;',
			'}',
			''
		].join("\n"), [
			'Key.make("a")',
			'@:allow(demo.core.Key)',
			'demo.core.Key.SubType'
		], ['demo.core.Key.make']);

		assertFix("redundant-else-after-jump", dir, "ElseJump.hx", [
			'function f(x:Int):Int {',
			'\tif (x < 0) {',
			'\t\treturn 0;',
			'\t} else {',
			'\t\treturn x;',
			'\t}',
			'}',
			''
		].join("\n"), [
			'return 0;',
			'return x;'
		], ['else']);
	}

	static function testStdlibIdioms(base:String):Void {
		var dir = Paths.join([base, "stdlib-idioms"]);
		HostFiles.createDirectory(dir);

		assertFix("prefer-stdlib-methods", dir, "StdlibMethods.hx", [
			'function f(xs:Array<String>, s:String):Bool {',
			'\tfinal a = xs.indexOf("x") >= 0;',
			'\tfinal b = xs.indexOf("y") < 0;',
			'\tfinal c = StringTools.startsWith(s, "pre");',
			'\tfinal d = StringTools.trim(s);',
			'\tfinal e = (a ? xs : ["z"]).indexOf("z") < 0;',
			'\treturn a && b && c && d.length > 0 && e;',
			'}',
			''
		].join("\n"), [
			'xs.contains("x")',
			'!xs.contains("y")',
			's.startsWith("pre")',
			's.trim()',
			'!(a ? xs : ["z"]).contains("z")'
		],
			['indexOf', 'StringTools.startsWith', 'StringTools.trim']);

		assertFix("prefer-array-predicate-helpers", dir, "ArrayPreds.hx", [
			'function f(xs:Array<Int>):Int {',
			'\tfinal none = xs.filter(x -> x > 0).length == 0;',
			'\tfinal some = xs.filter(x -> x < 0).length > 0;',
			'\tfinal total = xs.filter(x -> x == 0).length;',
			'\treturn (none || some) ? total : 0;',
			'}',
			''
		].join("\n"), [
			'!xs.any(x -> x > 0)',
			'xs.any(x -> x < 0)',
			'xs.count(x -> x == 0)'
		], ['.filter(']);

		assertFix("prefer-std-comparison", dir, "SortCmp.hx", [
			'function f(xs:Array<Float>, ys:Array<Int>):Void {',
			'\txs.sort((a, b) -> (a < b ? -1 : a > b ? 1 : 0));',
			'\tys.sort((a, b) -> a - b);',
			'}',
			''
		].join("\n"), ['xs.sort((a, b) -> std.Comparison.compare(a, b));'], [
			'a < b ? -1',
			'a - b',
			'compare(a, b)))'
		]);

		assertFix("prefer-math-sqrt", dir, "MathSqrt.hx", [
			'function f(x:Float, a:Float, b:Float):Float {',
			'\tfinal s1 = Math.pow(x, 0.5);',
			'\tfinal s2 = Math.pow(x * x + (a * b) * (a * b), 0.5);',
			'\treturn s1 + s2;',
			'}',
			''
		].join("\n"), [
			'Math.sqrt(x)',
			'Math.sqrt(x * x + (a * b) * (a * b));'
		], ['Math.pow(']);

		var mapKvPath = Paths.join([dir, "MapKv.hx"]);
		var mapKvSrc = [
			'function f(m:Map<String, Int>):Int {',
			'\tvar sum = 0;',
			'\tfor (k in m.keys()) {',
			'\t\tfinal v = m.get(k);',
			'\t\tif (v != null) sum += v;',
			'\t}',
			'\treturn sum;',
			'}',
			''
		].join("\n");
		HostFiles.writeText(mapKvPath, mapKvSrc);
		assertOptIn("prefer-map-key-value-iter", dir, mapKvPath, mapKvSrc);
		// Safe `for (k in m.keys()) { final v = m.get(k); ... }` without null check or reassignment auto-fixes.
		assertFix("prefer-map-key-value-iter", dir, "MapKvFix.hx", [
			'function f(m:Map<String, Int>):Int {',
			'\tvar sum = 0;',
			'\tfor (k in m.keys()) {',
			'\t\tfinal v = m.get(k);',
			'\t\tsum += v;',
			'\t}',
			'\treturn sum;',
			'}',
			''
		].join("\n"), [
			'for (k => v in m)'
		], [
			'm.keys()',
			'm.get(k)'
		]);

		// std.collections.HashMap and SortedMap do not implement keyValueIterator(), so keys()+get() must not be flagged.
		var hashMapPath = Paths.join([dir, "HashMapKv.hx"]);
		var hashMapSrc = [
			'function f(m:std.collections.HashMap<String, Int>):Int {',
			'\tvar local = new HashMap<String, Int>();',
			'\tvar sum = 0;',
			'\tfor (k in m.keys()) {',
			'\t\tfinal v = m.get(k);',
			'\t\tif (v != null) sum += v;',
			'\t}',
			'\tfor (k in local.keys()) {',
			'\t\tfinal v = local.get(k);',
			'\t\tif (v != null) sum += v;',
			'\t}',
			'\treturn sum;',
			'}',
			''
		].join("\n");
		HostFiles.writeText(hashMapPath, hashMapSrc);
		if (LintCommand.run(["--only", "prefer-map-key-value-iter", hashMapPath]) != 0)
			throw new Exception("prefer-map-key-value-iter should skip HashMap (no keyValueIterator)");

		var dblLookupPath = Paths.join([dir, "DoubleLookup.hx"]);
		var dblLookupSrc = [
			'function f(m:Map<String, Int>, k:String):Null<Int> {',
			'\tif (!m.exists(k)) return null;',
			'\treturn m.get(k);',
			'}',
			''
		].join("\n");
		HostFiles.writeText(dblLookupPath, dblLookupSrc);
		var supDbl = assertOptIn("map-double-lookup", dir, dblLookupPath, dblLookupSrc);
		assertUnfixable("map-double-lookup", supDbl);
		var dblCacheOk = Paths.join([dir, "DoubleLookupCache.hx"]);
		HostFiles.writeText(dblCacheOk, [
			'function f(cache:Map<String, Null<Int>>, k:String, compute:() -> Null<Int>):Null<Int> {',
			'\tif (!cache.exists(k)) cache.set(k, compute());',
			'\treturn cache.get(k);',
			'}',
			''
		].join("\n"));
		if (LintCommand.run(["--only", "map-double-lookup", dblCacheOk]) != 0)
			throw new Exception("expected nullable memoization cache to pass map-double-lookup");

		assertFix("inline-array-contains", dir, "InlineArr.hx", [
			'function f(s:String):Bool {',
			'\tfinal a = ["a", "b", "c"].contains(s);',
			'\tfinal b = !["x", "y"].contains(s);',
			'\treturn a && b;',
			'}',
			''
		].join("\n"), [
			'case "a" | "b" | "c": true;',
			'case "x" | "y": false;'
		], ['.contains(s)']);
	}

	static function testBugPrevention(base:String):Void {
		var dir = Paths.join([base, "bug-prevention"]);
		HostFiles.createDirectory(dir);

		var docPath = Paths.join([dir, "OrphanDoc.hx"]);
		var docSrc = '/** Detached doc. */\n/** Attached doc. */\nclass Foo {}\n';
		HostFiles.writeText(docPath, docSrc);
		var supDoc = assertOptIn("orphaned-doc-comment", dir, docPath, docSrc);
		assertUnfixable("orphaned-doc-comment", supDoc);

		var unusedPath = Paths.join([dir, "UnusedParam.hx"]);
		var unusedSrc = 'function helper(used:Int, unused:Int, _ignored:Int):Int {\n\treturn used + 1;\n}\n';
		HostFiles.writeText(unusedPath, unusedSrc);
		var supUnused = assertOptIn("unused-parameter", dir, unusedPath, unusedSrc);
		assertUnfixable("unused-parameter", supUnused);
		var unusedOk = Paths.join([dir, "UnusedParamOk.hx"]);
		HostFiles.writeText(unusedOk, [
			'function mutateField(opts:{x:Int}, reason:String):Void {',
			'\topts.x = 1;',
			'\t#if wasm',
			'\ttrace(reason);',
			'\t#end',
			'}',
			''
		].join("\n"));
		if (LintCommand.run(["--only", "unused-parameter", unusedOk]) != 0)
			throw new Exception("expected dotted field write and #if-guarded use to pass unused-parameter");

		var mutPath = Paths.join([dir, "MutateIter.hx"]);
		var mutSrc = 'function f(m:Map<String, Int>):Void {\n\tfor (k in m.keys()) {\n\t\tm.remove(k);\n\t}\n}\n';
		HostFiles.writeText(mutPath, mutSrc);
		var supMut = assertOptIn("mutate-collection-during-iteration", dir, mutPath, mutSrc);
		assertUnfixable("mutate-collection-during-iteration", supMut);
		var mutExit = Paths.join([dir, "MutateExit.hx"]);
		HostFiles.writeText(mutExit,
			'function f(xs:Array<Int>):Void {\n\tfor (x in xs) {\n\t\txs.remove(x);\n\t\tbreak;\n\t}\n}\n');
		if (LintCommand.run(["--only", "mutate-collection-during-iteration", mutExit]) != 0)
			throw new Exception("expected remove followed immediately by break to pass mutate-collection-during-iteration");

		var idTernPath = Paths.join([dir, "IdTernary.hx"]);
		var idTernSrc = 'function f(a:Int):Int return a == -1 ? -1 : a;\n';
		HostFiles.writeText(idTernPath, idTernSrc);
		var supId = assertOptIn("identity-ternary", dir, idTernPath, idTernSrc);
		assertUnfixable("identity-ternary", supId);
		var negZero = Paths.join([dir, "NegZero.hx"]);
		HostFiles.writeText(negZero, 'function f(v:Float):Float return v == 0.0 ? 0.0 : v;\n');
		if (LintCommand.run(["--only", "identity-ternary", negZero]) != 0)
			throw new Exception("expected v == 0.0 ? 0.0 : v to pass identity-ternary");

		assertFix("mixed-logical-operators", dir, "MixLogic.hx", [
			'function f(a:Bool, b:Bool, c:Bool):Int {',
			'\tfinal x = a || b && c;',
			'\tfinal y = a',
			'\t\t|| b ? 1 : 0;',
			'\treturn x ? y : 0;',
			'}',
			''
		].join("\n"), [
			'a || (b && c)',
			'(a\n\t\t|| b) ? 1 : 0'
		], ['a || b && c']);
		var cleanMix = Paths.join([dir, "CleanMix.hx"]);
		HostFiles.writeText(cleanMix, 'function f(a:Bool, b:Bool, c:Bool):Bool return a || (b && c);\n');
		if (LintCommand.run(["--only", "mixed-logical-operators", cleanMix]) != 0)
			throw new Exception("expected parenthesized a || (b && c) to pass mixed-logical-operators");

		assertFix("consistent-control-braces", dir, "Braces.hx", [
			'function f(a:Bool, xs:Array<Int>):Int {',
			'\tvar total = 0;',
			'\tif (a) for (x in xs) total += x;',
			'\treturn total;',
			'}',
			''
		].join("\n"), [
			'if (a) {',
			'total += x;'
		], ['if (a) for']);

		// Edge cases: Result propagation `try expr;` (not a try/catch block), `try expr catch (...) {}` before next
		// statement, `for (...) if (...) { ... } else { ... }`, and expression-position `if ... else if ... else`.
		assertFix("consistent-control-braces", dir, "BracesEdge.hx", [
			'function f(a:Bool, b:Bool, xs:Array<Int>):Int {',
			'\tif (a) try step();',
			'\tif (a) try cleanup() catch (_:haxe.Exception) {}',
			'\tfinal v = if (a) 1 else if (b) 2 else {',
			'\t\t3;',
			'\t};',
			'\tfor (x in xs) if (x > 0) {',
			'\t\tstep();',
			'\t} else {',
			'\t\tcleanup();',
			'\t}',
			'\treturn v;',
			'}',
			''
		].join("\n"), [
			'if (a) try step();',
			'if (a) {',
			'try cleanup() catch (_:haxe.Exception) {}',
			'final v = if (a) 1 else if (b) 2 else {',
			'for (x in xs) {'
		], []);
		// Ensure `final v = ...` was NOT swallowed into the `if (a)` block wrapping `try cleanup() catch`.
		var edgeAfter = HostFiles.readText(Paths.join([dir, "BracesEdge.hx"]));
		if (!edgeAfter.contains("try cleanup() catch (_:haxe.Exception) {}\n\t}\n\tfinal v"))
			throw new Exception('consistent-control-braces swallowed statement after try/catch:\n$edgeAfter');
	}

	static function testPolicyAndMaintainability(base:String):Void {
		var dir = Paths.join([base, "policy"]);
		HostFiles.createDirectory(dir);

		var cases:Array<{rule:String, name:String, src:String}> = [
			{
				rule: "no-private-access",
				name: "Priv.hx",
				src: 'class Box { var a:Int = 0; }\nfunction f(x:Box):Int return @:privateAccess x.a;\n'
			},
			{rule: "no-access-escape", name: "Acc.hx", src: '@:access(foo.Bar)\nclass A {}\n'},
			{rule: "no-allow-escape", name: "Allow.hx", src: '@:allow(foo.Bar)\nclass A {}\n'},
			{rule: "no-unwrap", name: "Unwrap.hx", src: 'function f(r:Result<Int, String>):Int return r.unwrap();\n'},
			{rule: "no-checked-cast", name: "Cast.hx", src: 'class A {}\nfunction f(x:Any):A return cast(x, A);\n'},
			{
				rule: "no-nested-ternary",
				name: "NestedT.hx",
				src: 'function f(a:Bool, b:Bool):Int return a ? 1 : b ? 2 : 3;\n'
			},
			{
				rule: "max-parameters",
				name: "MaxP.hx",
				src: 'function big(a:Int, b:Int, c:Int, d:Int, e:Int, f:Int, g:Int, h:Int):Int return a;\n'
			},
			{
				rule: "max-function-lines",
				name: "MaxLines.hx",
				src: 'function longFn():Int {\n\tvar x = 0;\n' + [for (_ in 0...122) '\tx++;'].join("\n")
					+ '\n\treturn x;\n}\n'
			},
			{
				rule: "max-nesting-depth",
				name: "MaxNest.hx",
				src: 'function deep(a:Bool):Int {\n\tif (a) { if (a) { if (a) { if (a) { if (a) { if (a) { return 1; } } } } } }\n\treturn 0;\n}\n'
			},
			{rule: "sentinel-extrema-literal", name: "Extrema.hx", src: 'function f():Float return 1e300;\n'}
		];
		for (c in cases) {
			var p = Paths.join([dir, c.name]);
			HostFiles.writeText(p, c.src);
			var sup = assertOptIn(c.rule, dir, p, c.src);
			assertUnfixable(c.rule, sup);
		}
		// `no-allow-escape` ignores comments/strings and respects [lint] enable and [lint.excludeFilesByRule].
		var allowClean = Paths.join([dir, "AllowClean.hx"]);
		HostFiles.writeText(allowClean,
			'// @:allow(foo.Bar)\nclass AllowClean { static final s = "@:allow(foo.Bar)"; }\n');
		if (LintCommand.run(["--only", "no-allow-escape", allowClean]) != 0)
			throw new Exception("no-allow-escape must ignore comments and string literals");
		var wsDir = Paths.join([base, "allow-escape-ws"]);
		var wsSrc = Paths.join([wsDir, "pkg", "src"]);
		HostFiles.createDirectory(wsSrc);
		HostFiles.writeText(Paths.join([wsDir, "pkg", "haxeon.toml"]),
			'version = 1\n[package]\nname = "pkg"\n[lint]\nenable = ["no-allow-escape"]\n');
		HostFiles.writeText(Paths.join([wsSrc, "Hit.hx"]), '@:allow(foo.Bar)\nclass Hit {}\n');
		var wsFile = Paths.join([wsDir, "demo.workspace.toml"]);
		HostFiles.writeText(wsFile, 'version = 1\n[[projects]]\npath = "pkg/haxeon.toml"\n');
		if (LintCommand.run(["--workspace", wsFile]) != 1)
			throw new Exception("expected [lint] enable = [\"no-allow-escape\"] to report @:allow");
		HostFiles.writeText(wsFile,
			'version = 1\n[lint.excludeFilesByRule]\nno-allow-escape = ["pkg/src/Hit.hx"]\n'
			+ '[[projects]]\npath = "pkg/haxeon.toml"\n');
		if (LintCommand.run(["--workspace", wsFile]) != 0)
			throw new Exception("expected [lint.excludeFilesByRule] to exclude Hit.hx from no-allow-escape");

		// `else if` chains must stay flat and NOT trip `max-nesting-depth`.
		var flatElseIf = Paths.join([dir, "FlatElseIf.hx"]);
		HostFiles.writeText(flatElseIf, [
			'function pick(x:Int):Int {',
			'\tif (x == 0) return 0;',
			'\telse if (x == 1) return 1;',
			'\telse if (x == 2) return 2;',
			'\telse if (x == 3) return 3;',
			'\telse if (x == 4) return 4;',
			'\telse if (x == 5) return 5;',
			'\telse if (x == 6) return 6;',
			'\telse return 7;',
			'}',
			''
		].join("\n"));
		if (LintCommand.run(["--only", "max-nesting-depth", flatElseIf]) != 0)
			throw new Exception("expected flat else-if chain to pass max-nesting-depth");

		// `no-wildcard-import`: expands resolvable wildcard package imports into explicit imports.
		var wildRoot = Paths.join([dir, "wildpkg"]);
		var wildPkg = Paths.join([wildRoot, "demo", "geo"]);
		HostFiles.createDirectory(wildPkg);
		HostFiles.writeText(Paths.join([wildPkg, "Vec.hx"]), 'package demo.geo;\nclass Vec {}\n');
		HostFiles.writeText(Paths.join([wildPkg, "Mat.hx"]), 'package demo.geo;\nclass Mat {}\nclass Extra {}\n');
		HostFiles.writeText(Paths.join([wildPkg, "Guarded.hx"]),
			'package demo.geo;\n#if true\nclass Guarded {}\n#end\n');
		HostFiles.writeText(Paths.join([wildPkg, "Unused.hx"]), 'package demo.geo;\nclass Unused {}\n');
		var wildUser = Paths.join([wildRoot, "UseWild.hx"]);
		var wildSrc = 'import demo.geo.*;\nclass UseWild { var v:Vec; var e:Extra; var g:Guarded; }\n';
		HostFiles.writeText(wildUser, wildSrc);
		assertOptIn("no-wildcard-import", dir, wildUser, wildSrc);
		if (LintCommand.run(["--fix", "--only", "no-wildcard-import", wildUser]) != 0)
			throw new Exception("expected no-wildcard-import --fix to succeed");
		var wildOut = HostFiles.readText(wildUser);
		if (!wildOut.contains("import demo.geo.Vec;") || !wildOut.contains("import demo.geo.Mat.Extra;")
			|| !wildOut.contains("import demo.geo.Guarded;")
			|| wildOut.contains("demo.geo.*") || wildOut.contains("Unused"))
			throw new Exception('expected explicit wildcard expansion, got:\n$wildOut');
		if (LintCommand.run(["--only", "no-wildcard-import", wildUser]) != 0)
			throw new Exception("expected no-wildcard-import clean after --fix");
		assertFix("no-chained-assignment", dir, "Chain.hx", [
			'function f():Int {',
			'\tvar a = 0;',
			'\tvar b = 0;',
			'\ta = b = 1;',
			'\treturn a + b;',
			'}',
			''
		].join("\n"), [
			'a = 1;',
			'b = 1;'
		], ['a = b = 1']);
	}

	static function testEnhancedExistingRules(base:String):Void {
		var dir = Paths.join([base, "enhanced"]);
		HostFiles.createDirectory(dir);

		// Enhanced `redundant-boolean`: `if (cond) return true; return false;` and `cond ? false : true`.
		var rbPath = Paths.join([dir, "RedBool.hx"]);
		HostFiles.writeText(rbPath, [
			'function f(a:Bool):Bool {',
			'\tif (a) return true;',
			'\treturn false;',
			'}',
			'function g(a:Bool):Bool return a ? false : true;',
			''
		].join("\n"));
		if (LintCommand.run(["--fix", "--only", "redundant-boolean", rbPath]) != 0)
			throw new Exception("expected enhanced redundant-boolean --fix to succeed");
		var rbOut = HostFiles.readText(rbPath);
		if (!rbOut.contains("return a;") || !rbOut.contains("return !a;"))
			throw new Exception('expected enhanced redundant-boolean rewrite, got:\n$rbOut');
		// Guard: `redundant-boolean` must NOT collapse unbraced loop/branch `if (c) return bool; return !bool;`.
		var rbSafePath = Paths.join([dir, "RedBoolSafe.hx"]);
		var rbSafeSrc = [
			'function anyZero(xs:Array<Int>):Bool {',
			'\tfor (x in xs) if (x == 0) return true;',
			'\treturn false;',
			'}',
			'function allPos(xs:Array<Int>):Bool {',
			'\tvar i = 0;',
			'\twhile (i < xs.length) if (xs[i++] <= 0) return false;',
			'\treturn true;',
			'}',
			'function nested(a:Bool, b:Bool):Bool {',
			'\tif (a) if (b) return true;',
			'\treturn false;',
			'}',
			'function chained(a:Bool, b:Bool):Bool {',
			'\tif (a) return false;',
			'\telse if (b) return true;',
			'\treturn false;',
			'}',
			''
		].join("\n");
		HostFiles.writeText(rbSafePath, rbSafeSrc);
		if (LintCommand.run(["--only", "redundant-boolean", rbSafePath]) != 0)
			throw new Exception("redundant-boolean falsely flagged unbraced loop/branch return-bool");

		// Enhanced `nan-comparison`: `x != x` self-comparison.
		var nanPath = Paths.join([dir, "SelfCmp.hx"]);
		HostFiles.writeText(nanPath, 'function f(x:Float):Bool return x != x;\n');
		if (LintCommand.run(["--only", "nan-comparison", nanPath]) != 1)
			throw new Exception("expected nan-comparison to flag self-comparison x != x");

		// Enhanced `duplicate-branch`: chained ternary duplicating fallback.
		var dupPath = Paths.join([dir, "DupTern.hx"]);
		HostFiles.writeText(dupPath,
			'function f(role:String):String return role == "cap" ? "out" : role == "gland" ? "sleeve" : "out";\n');
		if (LintCommand.run(["--only", "duplicate-branch", dupPath]) != 1)
			throw new Exception("expected duplicate-branch to flag chained ternary duplicating fallback");
		var guardTern = Paths.join([dir, "GuardTern.hx"]);
		HostFiles.writeText(guardTern, 'function f(a:Bool, b:Bool):Int return a ? -1 : b ? 1 : -1;\n');
		if (LintCommand.run(["--only", "duplicate-branch", guardTern]) != 0)
			throw new Exception("expected non-exclusive guard ternary to pass duplicate-branch");
	}
}
