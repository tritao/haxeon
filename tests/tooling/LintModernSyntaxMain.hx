import compiler.Compiler;
import compiler.core.Paths;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.formatter.Formatter;
import compiler.formatter.ProjectFormat;
import lint.ConstructorParamsLint;
import lint.EscapingMetadataLint;
import lint.LintCommand;
import lint.ObjectInitShorthandLint;
import lint.SingleArmSwitchLint;
import platform.HostFiles;
import runtime.SystemRandom;
import std.Exception;
import std.fs.FileTree;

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
		var base = Paths.join([HostFiles.absolutePath("out"), "lint-modern-syntax-" + SystemRandom.next(0x7fffffff)]);
		HostFiles.createDirectory(base);
		try {
			testEscapingMetadata(base);
			testObjectInitShorthand(base);
			testConstructorParams(base);
			testSingleArmSwitch(base);
			testSingleArmNested(base);
			testSingleArmComments(base);
			testSingleArmPayloadless(base);
			testSingleArmSubjectPrecedence(base);
			testSingleArmBeforeElse(base);
		} catch (e:Exception) {
			FileTree.removeAll(base).unwrap();
			throw e;
		}
		FileTree.removeAll(base).unwrap();
		println("PASS: modern-syntax lint rules detect, auto-fix idempotently, respect @lint:off, and skip unsafe cases");
	}

	static function testEscapingMetadata(base:String):Void {
		var path = Paths.join([base, "Escaping.hx"]);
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
		HostFiles.writeText(path, source);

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

		var fixed = HostFiles.readText(path);
		for (expected in [
			'// @:escaping ignored in comment',
			'"@:escaping ignored in string"',
			'public function keep(escaping handler:Void->Void, escaping ?cb:Int->Void):Void',
			'var fn = (escaping inner:Void->Void) -> inner();',
			'var anon = function(escaping step:Int->Void) { step(1); };',
			'public function run<T>(escaping f:T->Void):Void {}'
		])
			if (!fixed.contains(expected))
				throw new Exception('expected "$expected" in escaping-metadata fixed output:\n$fixed');

		// Idempotency.
		if (LintCommand.run(["--only", "escaping-metadata", path]) != 0)
			throw new Exception('escaping-metadata still flagged fixed file:\n$fixed');
		if (LintCommand.run(["--fix", "--only", "escaping-metadata", path]) != 0)
			throw new Exception("second escaping-metadata --fix returned non-zero");
		if (HostFiles.readText(path) != fixed)
			throw new Exception('escaping-metadata --fix was not idempotent:\n${HostFiles.readText(path)}');

		// @lint:off suppression.
		var offPath = Paths.join([base, "EscapingOff.hx"]);
		HostFiles.writeText(offPath, "// @lint:off escaping-metadata: kept for compat\n" + source);
		if (LintCommand.run(["--only", "escaping-metadata", offPath]) != 0)
			throw new Exception("escaping-metadata ignored @lint:off");

		// Safe skips: @:escaping on non-parameter positions or with arguments.
		var skipPath = Paths.join([base, "EscapingSkip.hx"]);
		var skipSource = [
			'@:escaping',
			'class NotAParam {',
			'\t@:escaping public var x:Int = 0;',
			'\tpublic function f(@:escaping(true) cb:Void->Void):Void {}',
			'}',
			''
		].join("\n");
		HostFiles.writeText(skipPath, skipSource);
		if (EscapingMetadataLint.find(FormatTokenTools.code(skipPath, skipSource)).length != 0)
			throw new Exception("escaping-metadata flagged non-parameter @:escaping");
		if (LintCommand.run(["--only", "escaping-metadata", skipPath]) != 0)
			throw new Exception("escaping-metadata returned non-zero on safe-skip file");
	}

	static function testObjectInitShorthand(base:String):Void {
		var path = Paths.join([base, "ObjInit.hx"]);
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
		HostFiles.writeText(path, source);

		if (LintCommand.run([path]) != 0)
			throw new Exception("default lint reported opt-in rule object-init-shorthand");

		if (LintCommand.run(["--only", "object-init-shorthand", path]) != 1)
			throw new Exception("object-init-shorthand reported nothing");

		var findings = ObjectInitShorthandLint.find(FormatTokenTools.code(path, source), source);
		if (findings.length != 6)
			throw new Exception('expected 6 object-init-shorthand findings, got ${findings.length}: $findings');

		if (LintCommand.run(["--fix", "--only", "object-init-shorthand", path]) != 0)
			throw new Exception("object-init-shorthand --fix returned non-zero");

		var fixed = HostFiles.readText(path);
		for (expected in [
			'var a = LayoutStyle { width, height };',
			'var b = new LayoutStyle { width, other = height };',
			'var c = pack.Box<Int> { value, };',
			'var d = Outer { inner = Inner { x }, y, onClick = () -> { x = x; } };',
			'var e = LayoutStyle { width = width + 1, height = height.abs() };',
			'\twidth = width;'
		])
			if (!fixed.contains(expected))
				throw new Exception('expected "$expected" in object-init-shorthand fixed output:\n$fixed');

		// Idempotency.
		if (LintCommand.run(["--only", "object-init-shorthand", path]) != 0)
			throw new Exception('object-init-shorthand still flagged fixed file:\n$fixed');
		if (LintCommand.run(["--fix", "--only", "object-init-shorthand", path]) != 0)
			throw new Exception("second object-init-shorthand --fix returned non-zero");
		if (HostFiles.readText(path) != fixed)
			throw new Exception('object-init-shorthand --fix was not idempotent:\n${HostFiles.readText(path)}');

		// @lint:off suppression.
		var offPath = Paths.join([base, "ObjInitOff.hx"]);
		HostFiles.writeText(offPath, "// @lint:off object-init-shorthand\n" + source);
		if (LintCommand.run(["--only", "object-init-shorthand", offPath]) != 0)
			throw new Exception("object-init-shorthand ignored @lint:off");

		// Safe skips: return type block, class body, regular assignment block.
		var skipPath = Paths.join([base, "ObjInitSkip.hx"]);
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
		HostFiles.writeText(skipPath, skipSource);
		if (ObjectInitShorthandLint.find(FormatTokenTools.code(skipPath, skipSource), skipSource).length != 0)
			throw new Exception("object-init-shorthand flagged non-initializer blocks");
		if (LintCommand.run(["--only", "object-init-shorthand", skipPath]) != 0)
			throw new Exception("object-init-shorthand returned non-zero on safe-skip file");
	}

	static function testConstructorParams(base:String):Void {
		var path = Paths.join([base, "CtorParams.hx"]);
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
		HostFiles.writeText(path, source);

		if (LintCommand.run([path]) != 0)
			throw new Exception("default lint reported opt-in rule constructor-params");

		if (LintCommand.run(["--only", "constructor-params", path]) != 1)
			throw new Exception("constructor-params reported nothing");

		var findings = ConstructorParamsLint.find(path, source, FormatTokenTools.code(path, source));
		if (findings.length != 6)
			throw new Exception('expected 6 constructor-params findings, got ${findings.length}');

		if (LintCommand.run(["--fix", "--only", "constructor-params", path]) != 0)
			throw new Exception("constructor-params --fix returned non-zero");

		var fixed = HostFiles.readText(path);
		for (expected in [
			'public final computed:Int;',
			'public final x:Int, public var y:String = "ok", public private(set) var z:Bool,',
			'private final w:Float) {',
			'this.computed = x + 1;',
			'public function new(public final left:Int, public final right:Int) {}'
		])
			if (!fixed.contains(expected))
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
			if (fixed.contains(removed))
				throw new Exception('expected "$removed" to be removed in constructor-params fixed output:\n$fixed');

		// Idempotency.
		if (LintCommand.run(["--only", "constructor-params", path]) != 0)
			throw new Exception('constructor-params still flagged fixed file:\n$fixed');
		if (LintCommand.run(["--fix", "--only", "constructor-params", path]) != 0)
			throw new Exception("second constructor-params --fix returned non-zero");
		if (HostFiles.readText(path) != fixed)
			throw new Exception('constructor-params --fix was not idempotent:\n${HostFiles.readText(path)}');

		// @lint:off suppression.
		var offPath = Paths.join([base, "CtorParamsOff.hx"]);
		HostFiles.writeText(offPath, "// @lint:off constructor-params\n" + source);
		if (LintCommand.run(["--only", "constructor-params", offPath]) != 0)
			throw new Exception("constructor-params ignored @lint:off");

		// Safe skips: doc comment, metadata, mismatched type, extern, abstract, #if, conditional/complex assignment, mutated param.
		var skipPath = Paths.join([base, "CtorParamsSkip.hx"]);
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
		HostFiles.writeText(skipPath, skipSource);
		var skipFindings = ConstructorParamsLint.find(skipPath, skipSource,
			FormatTokenTools.code(skipPath, skipSource));
		if (skipFindings.length != 0)
			throw new Exception('expected 0 findings on constructor-params safe-skip file, got $skipFindings');
		if (LintCommand.run(["--only", "constructor-params", skipPath]) != 0)
			throw new Exception("constructor-params flagged safe-skip file");
		if (LintCommand.run(["--fix", "--only", "constructor-params", skipPath]) != 0)
			throw new Exception("constructor-params --fix returned non-zero on safe-skip file");
		if (HostFiles.readText(skipPath) != skipSource)
			throw new Exception('constructor-params --fix modified safe-skip file:\n${HostFiles.readText(skipPath)}');
	}

	static function testSingleArmSwitch(base:String):Void {
		var path = Paths.join([base, "SingleArm.hx"]);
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
		HostFiles.writeText(path, source);

		if (LintCommand.run([path]) != 0)
			throw new Exception("default lint reported opt-in rule single-arm-switch");

		if (LintCommand.run(["--only", "single-arm-switch", path]) != 1)
			throw new Exception("single-arm-switch reported nothing");

		var findings = SingleArmSwitchLint.find(path, source, FormatTokenTools.code(path, source));
		if (findings.length != 3)
			throw new Exception('expected 3 single-arm-switch findings, got ${findings.length}');

		if (LintCommand.run(["--fix", "--only", "single-arm-switch", path]) != 0)
			throw new Exception("single-arm-switch --fix returned non-zero");

		var fixed = HostFiles.readText(path);
		var expected = [
			'function demo(result:Result<Int, String>, status:Status):Void {',
			'\tif (result is Ok(value)) {',
			'\t\tuse(value);',
			'\t}',
			'\tif (result is Ok(value)) {',
			'\t\tvar doubled = value * 2;',
			'\t\tuse(doubled);',
			'\t}',
			'\tif (status == Ready) {',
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
		if (HostFiles.readText(path) != fixed)
			throw new Exception('single-arm-switch --fix was not idempotent:\n${HostFiles.readText(path)}');

		// @lint:off suppression.
		var offPath = Paths.join([base, "SingleArmOff.hx"]);
		HostFiles.writeText(offPath, "// @lint:off single-arm-switch\n" + source);
		if (LintCommand.run(["--only", "single-arm-switch", offPath]) != 0)
			throw new Exception("single-arm-switch ignored @lint:off");

		// Safe skips: switch expressions, or-patterns, guards, non-empty second arm, tuple switch, comments in empty arm.
		var skipPath = Paths.join([base, "SingleArmSkip.hx"]);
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
		HostFiles.writeText(skipPath, skipSource);
		var skipFindings = SingleArmSwitchLint.find(skipPath, skipSource, FormatTokenTools.code(skipPath, skipSource));
		if (skipFindings.length != 0)
			throw new Exception('expected 0 findings on single-arm-switch safe-skip file, got $skipFindings');
		if (LintCommand.run(["--only", "single-arm-switch", skipPath]) != 0)
			throw new Exception("single-arm-switch flagged safe-skip file");
		if (LintCommand.run(["--fix", "--only", "single-arm-switch", skipPath]) != 0)
			throw new Exception("single-arm-switch --fix returned non-zero on safe-skip file");
		if (HostFiles.readText(skipPath) != skipSource)
			throw new Exception('single-arm-switch --fix modified safe-skip file:\n${HostFiles.readText(skipPath)}');
	}

	static final SINGLE_ARM_TYPES = [
		'enum State {',
		'\tFree;',
		'\tBusy(n:Int);',
		'}',
		'',
		'enum abstract Level(Int) {',
		'\tvar Low = 1;',
		'\tvar High = 2;',
		'}',
		'',
		'function use(n:Int):Void {}',
		'',
		''
	].join("\n");

	/**
	 * `--fix` turns `lines`, statements of a function, into `wanted`: `count` findings are reported before and none after, the
	 * second run changes nothing, and the result compiles and, where rewritten, is formatted.
	 */
	static function checkSingleArmFix(base:String, name:String, count:Int, lines:Array<String>,
			wanted:Array<String>):Void {
		function program(body:Array<String>):String
			return SINGLE_ARM_TYPES
				+ 'function demo(state:State, other:State, cond:Bool, level:Level, all:Result<State, String>):Void {\n'
				+ [for (line in body) '\t$line\n'].join("")
				+ '}\n\nfunction main():Void {}\n';
		var path = Paths.join([base, name + ".hx"]), source = program(lines), expected = program(wanted);
		HostFiles.writeText(path, source);
		var found = SingleArmSwitchLint.find(path, source, FormatTokenTools.code(path, source));
		if (found.length != count)
			throw new Exception('$name: expected $count findings, got ${found.length}');
		for (item in found)
			if (!item.replacement.startsWith('if (${item.condition}) {'))
				throw new Exception('$name: the message says "${item.condition}", the fix writes:\n${item.replacement}');
		if (LintCommand.run(["--fix", "--only", "single-arm-switch", path]) != 0)
			throw new Exception('$name: --fix returned non-zero');
		var fixed = HostFiles.readText(path);
		if (fixed != expected)
			throw new Exception('$name: --fix wrote:\n$fixed\nwanted:\n$expected');
		if (LintCommand.run(["--only", "single-arm-switch", path]) != 0)
			throw new Exception('$name: still reported after --fix:\n$fixed');
		if (LintCommand.run(["--fix", "--only", "single-arm-switch", path]) != 0 || HostFiles.readText(path) != fixed)
			throw new Exception('$name: --fix is not idempotent');
		if (count > 0 && Formatter.format(fixed, new ProjectFormat().forFile(path)) != fixed)
			throw new Exception('$name: --fix is not formatted:\n$fixed');
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", fixed);
		compiler.compile("Main");
	}

	/** Switches inside a single-arm switch, whose edits would overlap, are rewritten in the same run, three deep. */
	static function testSingleArmNested(base:String):Void
		checkSingleArmFix(base, "Nested", 4, [
			'switch all {',
			'\tcase Ok(inner):',
			'\t\tuse(0);',
			'\t\tswitch inner {',
			'\t\t\tcase Busy(n):',
			'\t\t\t\tswitch state {',
			'\t\t\t\t\tcase Free:',
			'\t\t\t\t\t\t// deep',
			'\t\t\t\t\t\tuse(n);',
			'\t\t\t\t\tcase _:',
			'\t\t\t\t}',
			'\t\t\tcase _:',
			'\t\t}',
			'\tcase Err(_):',
			'}',
			'switch other {',
			'\tcase Busy(n):',
			'\t\tuse(n);',
			'\tdefault:',
			'}'
		], [
			'if (all is Ok(inner)) {',
			'\tuse(0);',
			'\tif (inner is Busy(n)) {',
			'\t\tif (state == Free) {',
			'\t\t\t// deep',
			'\t\t\tuse(n);',
			'\t\t}',
			'\t}',
			'}',
			'if (other is Busy(n)) {',
			'\tuse(n);',
			'}'
		]);

	/** Every comment that is not the empty arm's moves into the `if`; a switch whose empty arm has one is left as it is. */
	static function testSingleArmComments(base:String):Void {
		checkSingleArmFix(base, "Comments", 4, [
			'// above',
			'switch /* subject */ state { // opens',
			'\t// before the case',
			'\tcase Busy(n): // on the case',
			'\t\t// before the body',
			'\t\tuse(n); // on the body',
			'\t\t/*',
			'\t\t * after the body',
			'\t\t */',
			'\tcase _:',
			'} // closes',
			'switch state {',
			'\tcase _:',
			'\tcase Free: {',
			'\t\t// in the block',
			'\t\tuse(1);',
			'\t\t// ends the block',
			'\t}',
			'\t// ends the switch',
			'}',
			'switch state {',
			'\tcase Busy( /* count */n):',
			'\t\tfinal text = "one',
			'\t\t\ttwo // not a comment";',
			'\t\tuse(n + text.byteLength());',
			'\tcase _:',
			'}',
			'switch state {',
			'\tcase Free: {',
			'\t\t// nothing yet',
			'\t}',
			'\tcase _:',
			'}'
		], [
			'// above',
			'if (state is Busy(n)) {',
			'\t/* subject */',
			'\t// opens',
			'\t// before the case',
			'\t// on the case',
			'\t// before the body',
			'\tuse(n); // on the body',
			'\t/*',
			'\t * after the body',
			'\t */',
			'} // closes',
			'if (state == Free) {',
			'\t// in the block',
			'\tuse(1);',
			'\t// ends the block',
			'\t// ends the switch',
			'}',
			'if (state is Busy( /* count */n)) {',
			'\tfinal text = "one',
			'\t\t\ttwo // not a comment";',
			'\tuse(n + text.byteLength());',
			'}',
			'if (state == Free) {',
			'\t// nothing yet',
			'}'
		]);
		for (arms in [
			['\tcase Busy(n):', '\t\tuse(n);', '\t// others wait', '\tcase _:'],
			['\tcase Busy(n):', '\t\tuse(n);', '\tcase _: // others wait'],
			['\tcase Busy(n):', '\t\tuse(n);', '\tcase _:', '\t\t// others wait'],
			['\tcase Busy(n):', '\t\tuse(n);', '\tcase /* others wait */ _:'],
			['\t// others wait', '\tcase Free:', '\tcase Busy(n):', '\t\tuse(n);'],
			['\tcase Free:', '\t\t// others wait', '\tcase Busy(n):', '\t\tuse(n);']
		]) {
			var lines = ['switch state {'].concat(arms).concat(['}']);
			checkSingleArmFix(base, "EmptyArmComment", 0, lines, lines);
		}
	}

	/** A pattern without a payload, qualified or not, of an enum or an enum abstract, is compared: after `is` it would be a type. */
	static function testSingleArmPayloadless(base:String):Void
		checkSingleArmFix(base, "Payloadless", 4, [
			'switch state {',
			'\tcase Free:',
			'\t\tuse(1);',
			'\tcase _:',
			'}',
			'switch state {',
			'\tcase State.Free:',
			'\t\tuse(2);',
			'\tcase _:',
			'}',
			'switch level {',
			'\tcase High:',
			'\t\tuse(3);',
			'\tcase _:',
			'}',
			'switch state {',
			'\tcase State.Busy(n):',
			'\t\tuse(n);',
			'\tcase _:',
			'}'
		], [
			'if (state == Free) {',
			'\tuse(1);',
			'}',
			'if (state == State.Free) {',
			'\tuse(2);',
			'}',
			'if (level == High) {',
			'\tuse(3);',
			'}',
			'if (state is State.Busy(n)) {',
			'\tuse(n);',
			'}'
		]);

	/** A subject that binds looser than the condition's operator is parenthesized, once; any other is not. */
	static function testSingleArmSubjectPrecedence(base:String):Void {
		var lines:Array<String> = [], wanted:Array<String> = [], count = 0;
		for (subject in [
			{written: "(cond ? state : other)", operand: "(cond ? state : other)"},
			{written: "cond ? state : other", operand: "(cond ? state : other)"},
			{written: "((cond ? state : other))", operand: "(cond ? state : other)"},
			{written: "(state = other)", operand: "(state = other)"},
			{written: "([state].pop() ?? other)", operand: "([state].pop() ?? other)"},
			{written: "(state)", operand: "state"},
			{written: "([state, other][0])", operand: "[state, other][0]"},
			{written: "all.unwrapOr(cond ? state : other)", operand: "all.unwrapOr(cond ? state : other)"}
		])
			for (arm in [
				{pattern: "Busy(_)", test: "is Busy(_)"},
				{pattern: "Free", test: "== Free"}
			]) {
				lines = lines.concat([
					'switch ${subject.written} {',
					'\tcase ${arm.pattern}:',
					'\t\tuse(1);',
					'\tcase _:',
					'}'
				]);
				wanted = wanted.concat(['if (${subject.operand} ${arm.test}) {', '\tuse(1);', '}']);
				count++;
			}
		checkSingleArmFix(base, "Precedence", count, lines, wanted);
	}

	/** The `else` after a switch is that of the `if` around it; an `if` in the switch's place would take it. */
	static function testSingleArmBeforeElse(base:String):Void {
		var lines = [
			'if (cond)',
			'\tswitch state {',
			'\t\tcase Busy(n):',
			'\t\t\tuse(n);',
			'\t\tcase _:',
			'\t}',
			'else',
			'\tuse(0);'
		];
		checkSingleArmFix(base, "BeforeElse", 0, lines, lines);
	}
}
