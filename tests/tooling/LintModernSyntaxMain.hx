import cli.lint.ConstructorParamsLint;
import cli.lint.EscapingMetadataLint;
import cli.lint.LintCommand;
import cli.lint.ObjectInitShorthandLint;
import cli.lint.SingleArmSwitchLint;
import compiler.formatter.FormatToken.FormatTokenTools;
import haxe.Exception;
import haxe.io.Path;
import portable.io.FileTree;
import sys.FileSystem;
import sys.io.File;

/**
 * Verifies the four opt-in modern-syntax lint rules and their `--fix` auto-migrators:
 * - `escaping-metadata`
 * - `object-init-shorthand`
 * - `constructor-params`
 * - `single-arm-switch`
 *
 * Checks detection, exact rewritten source text, idempotency, opt-in isolation under default `haxeon lint`,
 * `// @lint:off <rule>`, and safe skipping of non-trivial / ambiguous edge cases.
 */
class LintModernSyntaxMain {
	static function main():Void {
		var base = Path.join([FileSystem.absolutePath("out"), "lint-modern-syntax-" + Std.random(0x7fffffff)]);
		FileSystem.createDirectory(base);
		try {
			testEscapingMetadata(base);
			testObjectInitShorthand(base);
			testConstructorParams(base);
			testSingleArmSwitch(base);
		} catch (e:haxe.Exception) {
			FileTree.remove(base);
			throw e;
		}
		FileTree.remove(base);
		Sys.println("PASS: modern-syntax lint rules detect, auto-fix idempotently, respect @lint:off, and skip unsafe cases");
	}

	static function testEscapingMetadata(base:String):Void {
		var path = Path.join([base, "Escaping.hx"]);
		var source = [
			'// @lint:off function-lambda',
			'class Escaping {',
			'\t// @:escaping ignored in comment',
			'\tpublic final note:String = "@:escaping ignored in string";',
			'\tpublic function keep(@:escaping handler:Void->Void, @:escaping ?cb:Int->Void):Void {',
			'\t\tvar fn = (@:escaping inner:Void->Void) -> inner();',
			'\t\tvar anon = function(@:escaping step:Int->Void) { step(1); };',
			'\t\tfn(handler);',
			'\t\tanon(cb);',
			'\t}',
			'\tpublic function run<T>(@:escaping f:T->Void):Void {}',
			'}',
			''
		].join("\n");
		File.saveContent(path, source);

		// Opt-in isolation: default lint must not fire.
		if (LintCommand.run([path]) != 0)
			throw new Exception("default lint reported opt-in rule escaping-metadata");

		if (LintCommand.run(["--only", "escaping-metadata", path]) != 1)
			throw new Exception("escaping-metadata reported nothing on @:escaping parameters");

		var findings = EscapingMetadataLint.find(FormatTokenTools.code(path, source));
		if (findings.length != 5)
			throw new Exception('expected 5 escaping-metadata findings, got ${findings.length}');

		if (LintCommand.run(["--fix", "--only", "escaping-metadata", path]) != 0)
			throw new Exception("escaping-metadata --fix returned non-zero");

		var fixed = File.getContent(path);
		for (expected in [
			'// @:escaping ignored in comment',
			'"@:escaping ignored in string"',
			'public function keep(escaping handler:Void->Void, escaping ?cb:Int->Void):Void',
			'var fn = (escaping inner:Void->Void) -> inner();',
			'var anon = function(escaping step:Int->Void) { step(1); };',
			'public function run<T>(escaping f:T->Void):Void {}'
		])
			if (fixed.indexOf(expected) < 0)
				throw new Exception('expected "$expected" in escaping-metadata fixed output:\n$fixed');

		// Idempotency.
		if (LintCommand.run(["--only", "escaping-metadata", path]) != 0)
			throw new Exception('escaping-metadata still flagged fixed file:\n$fixed');
		if (LintCommand.run(["--fix", "--only", "escaping-metadata", path]) != 0)
			throw new Exception("second escaping-metadata --fix returned non-zero");
		if (File.getContent(path) != fixed)
			throw new Exception('escaping-metadata --fix was not idempotent:\n${File.getContent(path)}');

		// @lint:off suppression.
		var offPath = Path.join([base, "EscapingOff.hx"]);
		File.saveContent(offPath, "// @lint:off escaping-metadata: kept for compat\n" + source);
		if (LintCommand.run(["--only", "escaping-metadata", offPath]) != 0)
			throw new Exception("escaping-metadata ignored @lint:off");

		// Safe skips: @:escaping on non-parameter positions or with arguments.
		var skipPath = Path.join([base, "EscapingSkip.hx"]);
		var skipSource = [
			'@:escaping',
			'class NotAParam {',
			'\t@:escaping public var x:Int = 0;',
			'\tpublic function f(@:escaping(true) cb:Void->Void):Void {}',
			'}',
			''
		].join("\n");
		File.saveContent(skipPath, skipSource);
		if (EscapingMetadataLint.find(FormatTokenTools.code(skipPath, skipSource)).length != 0)
			throw new Exception("escaping-metadata flagged non-parameter @:escaping");
		if (LintCommand.run(["--only", "escaping-metadata", skipPath]) != 0)
			throw new Exception("escaping-metadata returned non-zero on safe-skip file");
	}

	static function testObjectInitShorthand(base:String):Void {
		var path = Path.join([base, "ObjInit.hx"]);
		var source = [
			'function demo(width:Int, height:Int, x:Int, y:Int):Void {',
			'\tvar a = LayoutStyle { width = width, height = height };',
			'\tvar b = new LayoutStyle { width = width, other = height };',
			'\tvar c = pack.Box<Int> { value = value, };',
			'\tvar d = Outer { inner = Inner { x = x }, y = y, onClick = () -> { x = x; } };',
			'\tvar e = LayoutStyle { width = width + 1, height = height.abs() };',
			'\twidth = width;',
			'}',
			''
		].join("\n");
		File.saveContent(path, source);

		if (LintCommand.run([path]) != 0)
			throw new Exception("default lint reported opt-in rule object-init-shorthand");

		if (LintCommand.run(["--only", "object-init-shorthand", path]) != 1)
			throw new Exception("object-init-shorthand reported nothing");

		var findings = ObjectInitShorthandLint.find(FormatTokenTools.code(path, source), source);
		if (findings.length != 6)
			throw new Exception('expected 6 object-init-shorthand findings, got ${findings.length}: $findings');

		if (LintCommand.run(["--fix", "--only", "object-init-shorthand", path]) != 0)
			throw new Exception("object-init-shorthand --fix returned non-zero");

		var fixed = File.getContent(path);
		for (expected in [
			'var a = LayoutStyle { width, height };',
			'var b = new LayoutStyle { width, other = height };',
			'var c = pack.Box<Int> { value, };',
			'var d = Outer { inner = Inner { x }, y, onClick = () -> { x = x; } };',
			'var e = LayoutStyle { width = width + 1, height = height.abs() };',
			'\twidth = width;'
		])
			if (fixed.indexOf(expected) < 0)
				throw new Exception('expected "$expected" in object-init-shorthand fixed output:\n$fixed');

		// Idempotency.
		if (LintCommand.run(["--only", "object-init-shorthand", path]) != 0)
			throw new Exception('object-init-shorthand still flagged fixed file:\n$fixed');
		if (LintCommand.run(["--fix", "--only", "object-init-shorthand", path]) != 0)
			throw new Exception("second object-init-shorthand --fix returned non-zero");
		if (File.getContent(path) != fixed)
			throw new Exception('object-init-shorthand --fix was not idempotent:\n${File.getContent(path)}');

		// @lint:off suppression.
		var offPath = Path.join([base, "ObjInitOff.hx"]);
		File.saveContent(offPath, "// @lint:off object-init-shorthand\n" + source);
		if (LintCommand.run(["--only", "object-init-shorthand", offPath]) != 0)
			throw new Exception("object-init-shorthand ignored @lint:off");

		// Safe skips: return type block, class body, regular assignment block.
		var skipPath = Path.join([base, "ObjInitSkip.hx"]);
		var skipSource = [
			'class LayoutStyle {',
			'\tpublic var width:Int = 0;',
			'\tpublic function build():LayoutStyle {',
			'\t\twidth = width;',
			'\t\treturn this;',
			'\t}',
			'}',
			''
		].join("\n");
		File.saveContent(skipPath, skipSource);
		if (ObjectInitShorthandLint.find(FormatTokenTools.code(skipPath, skipSource), skipSource).length != 0)
			throw new Exception("object-init-shorthand flagged non-initializer blocks");
		if (LintCommand.run(["--only", "object-init-shorthand", skipPath]) != 0)
			throw new Exception("object-init-shorthand returned non-zero on safe-skip file");
	}

	static function testConstructorParams(base:String):Void {
		var path = Path.join([base, "CtorParams.hx"]);
		var source = [
			'class Point {',
			'\tpublic final x:Int;',
			'\tpublic var y:String;',
			'\tpublic private(set) var z:Bool;',
			'\tprivate final w:Float;',
			'\tpublic final computed:Int;',
			'\tpublic function new(x:Int, y:String = "ok", z:Bool, w:Float) {',
			'\t\tthis.x = x;',
			'\t\tthis.y = y;',
			'\t\tthis.z = z;',
			'\t\tthis.w = w;',
			'\t\tthis.computed = x + 1;',
			'\t}',
			'}',
			'struct Pair {',
			'\tpublic final left:Int;',
			'\tpublic final right:Int;',
			'\tpublic function new(left:Int, right:Int) {',
			'\t\tthis.left = left;',
			'\t\tthis.right = right;',
			'\t}',
			'}',
			''
		].join("\n");
		File.saveContent(path, source);

		if (LintCommand.run([path]) != 0)
			throw new Exception("default lint reported opt-in rule constructor-params");

		if (LintCommand.run(["--only", "constructor-params", path]) != 1)
			throw new Exception("constructor-params reported nothing");

		var findings = ConstructorParamsLint.find(path, source, FormatTokenTools.code(path, source));
		if (findings.length != 6)
			throw new Exception('expected 6 constructor-params findings, got ${findings.length}');

		if (LintCommand.run(["--fix", "--only", "constructor-params", path]) != 0)
			throw new Exception("constructor-params --fix returned non-zero");

		var fixed = File.getContent(path);
		for (expected in [
			'public final computed:Int;',
			'public final x:Int, public var y:String = "ok", public private(set) var z:Bool,',
			'private final w:Float) {',
			'this.computed = x + 1;',
			'public function new(public final left:Int, public final right:Int) {}'
		])
			if (fixed.indexOf(expected) < 0)
				throw new Exception('expected "$expected" in constructor-params fixed output:\n$fixed');

		for (removed in [
			'public final x:Int;',
			'public var y:String;',
			'public private(set) var z:Bool;',
			'private final w:Float;',
			'this.x = x;',
			'this.y = y;',
			'this.z = z;',
			'this.w = w;',
			'public final left:Int;',
			'public final right:Int;',
			'this.left = left;',
			'this.right = right;'
		])
			if (fixed.indexOf(removed) >= 0)
				throw new Exception('expected "$removed" to be removed in constructor-params fixed output:\n$fixed');

		// Idempotency.
		if (LintCommand.run(["--only", "constructor-params", path]) != 0)
			throw new Exception('constructor-params still flagged fixed file:\n$fixed');
		if (LintCommand.run(["--fix", "--only", "constructor-params", path]) != 0)
			throw new Exception("second constructor-params --fix returned non-zero");
		if (File.getContent(path) != fixed)
			throw new Exception('constructor-params --fix was not idempotent:\n${File.getContent(path)}');

		// @lint:off suppression.
		var offPath = Path.join([base, "CtorParamsOff.hx"]);
		File.saveContent(offPath, "// @lint:off constructor-params\n" + source);
		if (LintCommand.run(["--only", "constructor-params", offPath]) != 0)
			throw new Exception("constructor-params ignored @lint:off");

		// Safe skips: doc comment, metadata, mismatched type, extern, abstract, #if, conditional/complex assignment, mutated param.
		var skipPath = Path.join([base, "CtorParamsSkip.hx"]);
		var skipSource = [
			'extern class Ext {',
			'\tpublic final x:Int;',
			'\tpublic function new(x:Int) { this.x = x; }',
			'}',
			'abstract class Abs {',
			'\tpublic final x:Int;',
			'\tpublic function new(x:Int) { this.x = x; }',
			'}',
			'class Conditional {',
			'\t#if hl',
			'\tpublic final x:Int;',
			'\t#end',
			'\tpublic function new(x:Int) {',
			'\t\tthis.x = x;',
			'\t}',
			'}',
			'class Tricky {',
			'\t/** Documented field. */',
			'\tpublic final docField:Int;',
			'\t@:id(1)',
			'\tpublic final metaField:Int;',
			'\tpublic final diffType:Float;',
			'\tpublic final mutated:Int;',
			'\tpublic final cond:Int;',
			'\tpublic final opt:Null<Int>;',
			'\tpublic function new(docField:Int, metaField:Int, diffType:Int, mutated:Int, cond:Int, ?opt:Int) {',
			'\t\tthis.docField = docField;',
			'\t\tthis.metaField = metaField;',
			'\t\tthis.diffType = diffType;',
			'\t\tmutated++;',
			'\t\tthis.mutated = mutated;',
			'\t\tif (cond > 0) this.cond = cond;',
			'\t\tthis.opt = opt;',
			'\t}',
			'}',
			''
		].join("\n");
		File.saveContent(skipPath, skipSource);
		var skipFindings = ConstructorParamsLint.find(skipPath, skipSource,
			FormatTokenTools.code(skipPath, skipSource));
		if (skipFindings.length != 0)
			throw new Exception('expected 0 findings on constructor-params safe-skip file, got $skipFindings');
		if (LintCommand.run(["--only", "constructor-params", skipPath]) != 0)
			throw new Exception("constructor-params flagged safe-skip file");
		if (LintCommand.run(["--fix", "--only", "constructor-params", skipPath]) != 0)
			throw new Exception("constructor-params --fix returned non-zero on safe-skip file");
		if (File.getContent(skipPath) != skipSource)
			throw new Exception('constructor-params --fix modified safe-skip file:\n${File.getContent(skipPath)}');
	}

	static function testSingleArmSwitch(base:String):Void {
		var path = Path.join([base, "SingleArm.hx"]);
		var source = [
			'function demo(result:Result<Int, String>, status:Status):Void {',
			'\tswitch result {',
			'\t\tcase Ok(value):',
			'\t\t\tuse(value);',
			'\t\tcase Err(_):',
			'\t}',
			'\tswitch (result) {',
			'\t\tcase Ok(value):',
			'\t\t\tvar doubled = value * 2;',
			'\t\t\tuse(doubled);',
			'\t\tdefault:',
			'\t}',
			'\tswitch status {',
			'\t\tcase Idle:',
			'\t\tcase Ready:',
			'\t\t\tstart();',
			'\t}',
			'}',
			''
		].join("\n");
		File.saveContent(path, source);

		if (LintCommand.run([path]) != 0)
			throw new Exception("default lint reported opt-in rule single-arm-switch");

		if (LintCommand.run(["--only", "single-arm-switch", path]) != 1)
			throw new Exception("single-arm-switch reported nothing");

		var findings = SingleArmSwitchLint.find(path, source, FormatTokenTools.code(path, source));
		if (findings.length != 3)
			throw new Exception('expected 3 single-arm-switch findings, got ${findings.length}');

		if (LintCommand.run(["--fix", "--only", "single-arm-switch", path]) != 0)
			throw new Exception("single-arm-switch --fix returned non-zero");

		var fixed = File.getContent(path);
		var expected = [
			'function demo(result:Result<Int, String>, status:Status):Void {',
			'\tif (result is Ok(value)) {',
			'\t\tuse(value);',
			'\t}',
			'\tif (result is Ok(value)) {',
			'\t\tvar doubled = value * 2;',
			'\t\tuse(doubled);',
			'\t}',
			'\tif (status is Ready) {',
			'\t\tstart();',
			'\t}',
			'}',
			''
		].join("\n");
		if (fixed != expected)
			throw new Exception('unexpected single-arm-switch fixed output:\n--- expected ---\n$expected\n--- got ---\n$fixed');

		// Idempotency.
		if (LintCommand.run(["--only", "single-arm-switch", path]) != 0)
			throw new Exception('single-arm-switch still flagged fixed file:\n$fixed');
		if (LintCommand.run(["--fix", "--only", "single-arm-switch", path]) != 0)
			throw new Exception("second single-arm-switch --fix returned non-zero");
		if (File.getContent(path) != fixed)
			throw new Exception('single-arm-switch --fix was not idempotent:\n${File.getContent(path)}');

		// @lint:off suppression.
		var offPath = Path.join([base, "SingleArmOff.hx"]);
		File.saveContent(offPath, "// @lint:off single-arm-switch\n" + source);
		if (LintCommand.run(["--only", "single-arm-switch", offPath]) != 0)
			throw new Exception("single-arm-switch ignored @lint:off");

		// Safe skips: switch expressions, or-patterns, guards, non-empty second arm, tuple switch, comments in empty arm.
		var skipPath = Path.join([base, "SingleArmSkip.hx"]);
		var skipSource = [
			'function skips(result:Result<Int, String>, a:Status, b:Status):Int {',
			'\tvar expr = switch result {',
			'\t\tcase Ok(v): v;',
			'\t\tcase Err(_): 0;',
			'\t};',
			'\tswitch a {',
			'\t\tcase Ready | Running:',
			'\t\t\tstart();',
			'\t\tdefault:',
			'\t}',
			'\tswitch result {',
			'\t\tcase Ok(v) if (v > 0):',
			'\t\t\tuse(v);',
			'\t\tcase Err(_):',
			'\t}',
			'\tswitch result {',
			'\t\tcase Ok(v):',
			'\t\t\tuse(v);',
			'\t\tcase Err(e):',
			'\t\t\tlog(e);',
			'\t}',
			'\tswitch [a, b] {',
			'\t\tcase [Ready, Idle]:',
			'\t\t\tstart();',
			'\t\tdefault:',
			'\t}',
			'\tswitch result {',
			'\t\tcase Ok(v):',
			'\t\t\tuse(v);',
			'\t\tcase Err(_):',
			'\t\t\t// intentionally ignored',
			'\t}',
			'\treturn switch result {',
			'\t\tcase Ok(v): v;',
			'\t\tdefault: expr;',
			'\t};',
			'}',
			''
		].join("\n");
		File.saveContent(skipPath, skipSource);
		var skipFindings = SingleArmSwitchLint.find(skipPath, skipSource, FormatTokenTools.code(skipPath, skipSource));
		if (skipFindings.length != 0)
			throw new Exception('expected 0 findings on single-arm-switch safe-skip file, got $skipFindings');
		if (LintCommand.run(["--only", "single-arm-switch", skipPath]) != 0)
			throw new Exception("single-arm-switch flagged safe-skip file");
		if (LintCommand.run(["--fix", "--only", "single-arm-switch", skipPath]) != 0)
			throw new Exception("single-arm-switch --fix returned non-zero on safe-skip file");
		if (File.getContent(skipPath) != skipSource)
			throw new Exception('single-arm-switch --fix modified safe-skip file:\n${File.getContent(skipPath)}');
	}
}
