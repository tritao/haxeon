import compiler.core.Paths;
import lint.LintCommand;
import lint.TypedLint;
import platform.HostFiles;
import project.PackageManifest.LintManifest;
import runtime.SystemRandom;
import runtime.ValueText;
import std.Exception;
import std.fs.FileTree;
import std.regex.Regex;

/**
 * `haxeon lint --only undisposed-field` names the stored fields of a `std.Disposable` class that hold a `Disposable` (or a
 * `Null`, `Array` or `Map` of one) and that its `dispose()` never mentions, directly or through what it calls on `this`. It
 * leaves borrowed fields, fields that own nothing, and classes that are not `Disposable` or have no `dispose()` of their own.
 */
class LintUndisposedFieldMain {
	/** Ends the line of each field the rule must name in a fixture. */
	static inline final MARK = "// undisposed";

	static function main():Void {
		var base = Paths.join([HostFiles.absolutePath("out"),
			"lint-undisposed-field-" + SystemRandom.next(0x7fffffff)]);
		try {
			testDisposed(base);
			testForgotten(base);
			testNotJudged(base);
			testTraversal(base);
			testWorkspace(base);
			testSelection(base);
		} catch (error:Exception) {
			FileTree.removeAll(base).unwrap();
			throw error;
		}
		FileTree.removeAll(base).unwrap();
		println("PASS: haxeon lint --only undisposed-field names the Disposable fields dispose() forgets, and no others");
	}

	/** Every way a `dispose()` mentions its fields. */
	static function testDisposed(base:String):Void
		expectMarked(base, "disposed", [
			'class Direct implements Disposable {',
			'	final handle = new Handle();',
			'	final other:Handle = new Handle();',
			'	public function new() {}',
			'	public function dispose():Void {',
			'		handle.dispose();',
			'		this.other.close();',
			'	}',
			'}',
			'',
			'class ThroughHelper implements Disposable {',
			'	final handle:Handle = new Handle();',
			'	public function new() {}',
			'	private function cleanup():Void handle.dispose();',
			'	public function dispose():Void cleanup();',
			'}',
			'',
			'class Optional implements Disposable {',
			'	var handle:Null<Handle>;',
			'	public function new() {}',
			'	public function dispose():Void {',
			'		handle?.dispose();',
			'		handle = null;',
			'	}',
			'}',
			'',
			'class Borrower implements Disposable {',
			'	@:borrowed final ref:Handle;',
			'	@:unowned final shared:Handle;',
			'	@:weak var watched:Null<Handle>;',
			'	@:borrowed final all:Array<Handle> = [];',
			'	public function new(ref:Handle) {',
			'		this.ref = ref;',
			'		shared = ref;',
			'		watched = ref;',
			'	}',
			'	public function dispose():Void {}',
			'}',
			'',
			'class Many implements Disposable {',
			'	final list:Array<Handle> = [];',
			'	final named:Map<String, Handle> = [];',
			'	final each:Array<Handle> = [];',
			'	final passed:Array<Handle> = [];',
			'	public function new() {}',
			'	public function dispose():Void {',
			'		for (handle in list)',
			'			handle.dispose();',
			'		for (_ => handle in named)',
			'			handle.dispose();',
			'		defer releaseAll(passed);',
			'		final run = () -> for (handle in each)',
			'			handle.dispose();',
			'		run();',
			'	}',
			'}',
			'',
			'function releaseAll(handles:Array<Handle>):Void',
			'	for (handle in handles)',
			'		handle.dispose();'
		]);

	static function testForgotten(base:String):Void
		expectMarked(base, "forgotten", [
			'class Forgetful implements Disposable {',
			'	final kept = new Handle();',
			'	final written:Handle = new Handle(); $MARK',
			'	final inferred = new Handle(); $MARK',
			'	var optional:Null<Handle>; $MARK',
			'	final list:Array<Handle> = []; $MARK',
			'	final named:Map<String, Handle> = []; $MARK',
			'	final nested:Map<Int, Array<Null<Handle>>> = []; $MARK',
			'	final contract:Disposable = new Handle(); $MARK',
			'	public var stored(default, null):Handle = new Handle(); $MARK',
			'	public function new() {}',
			'	public function dispose():Void kept.dispose();',
			'}',
			'',
			// Fields a constructor declares are fields too.
			'class Declared implements Disposable {',
			'	public function new(final kept:Handle, @:borrowed final lent:Handle, plain:Handle,',
			'		final given:Handle, $MARK',
			'		@:borrowed final all:Array<Handle>) {}',
			'	public function dispose():Void kept.dispose();',
			'}',
			'',
			// The base is Disposable, and the class disposes for itself.
			'class Derived extends Forgetful {',
			'	final added = new Handle(); $MARK',
			'	public function new() super();',
			'	override public function dispose():Void super.dispose();',
			'}',
			'',
			'class Typed<T:Disposable> implements Disposable {',
			'	final item:T; $MARK',
			'	final items:Array<T> = []; $MARK',
			'	public function new(item:T) this.item = item;',
			'	public function dispose():Void {}',
			'}',
			'',
			// A field of the same name on another object, and a helper dispose() does not call, are no mention.
			'class Elsewhere implements Disposable {',
			'	public final handle = new Handle(); $MARK',
			'	@:borrowed final other:Null<Elsewhere> = null;',
			'	public function new() {}',
			'	public function reset():Void handle.close();',
			'	public function dispose():Void other?.handle?.close();',
			'}'
		]);

	static function testNotJudged(base:String):Void
		expectMarked(base, "notjudged", [
			'class Plain {',
			'	final handle = new Handle();',
			'	public function new() {}',
			'	public function dispose():Void {}',
			'}',
			'',
			'class NoOwnDispose extends Handle {',
			'	final handle = new Handle();',
			'	public function new() super();',
			'}',
			'',
			'abstract class Unfinished implements Disposable {',
			'	final handle = new Handle();',
			'	public function dispose():Void {}',
			'}',
			'',
			'class Unrelated implements Disposable {',
			'	static final shared = new Handle();',
			'	public var computed(get, never):Handle;',
			'	final count = 1;',
			'	final name:Null<String> = null;',
			'	final names:Array<String> = [];',
			'	final anything:Dynamic = null;',
			'	final make:() -> Handle = () -> new Handle();',
			'	final plain = new Plain();',
			'	public function new() {}',
			'	function get_computed():Handle return shared;',
			'	public function dispose():Void {}',
			'}'
		]);

	/** What `dispose()` reaches through helpers, bases, overrides and accessors, and helpers that call each other. */
	static function testTraversal(base:String):Void
		expectMarked(base, "traversal", [
			'class Cyclic implements Disposable {',
			'	final far = new Handle();',
			'	final lost = new Handle(); $MARK',
			'	public function new() {}',
			'	function first(depth:Int):Void this.second(depth);',
			'	function second(depth:Int):Void {',
			'		if (depth > 0)',
			'			first(depth - 1);',
			'		third();',
			'	}',
			'	function third():Void far.dispose();',
			'	public function dispose():Void first(2);',
			'}',
			'',
			'class Template implements Disposable {',
			'	public function new() {}',
			'	function release():Void {}',
			'	function closeShared(handle:Handle):Void handle.close();',
			'	public function dispose():Void release();',
			'}',
			'',
			// Template's dispose() calls this class's release().
			'class Filled extends Template {',
			'	final handle = new Handle();',
			'	final given = new Handle();',
			'	final lost = new Handle(); $MARK',
			'	public function new() super();',
			'	override function release():Void handle.dispose();',
			'	override public function dispose():Void {',
			'		closeShared(given);',
			'		super.dispose();',
			'	}',
			'}',
			'',
			'class Accessors implements Disposable {',
			'	final backing = new Handle();',
			'	var replaced:Null<Handle>;',
			'	public var handle(get, never):Handle;',
			'	public var current(get, set):Null<Handle>;',
			'	public function new() {}',
			'	function get_handle():Handle return backing;',
			'	function get_current():Null<Handle> return null;',
			'	function set_current(value:Null<Handle>):Null<Handle> {',
			'		replaced?.dispose();',
			'		return replaced = value;',
			'	}',
			'	public function dispose():Void {',
			'		handle.dispose();',
			'		current = null;',
			'	}',
			'}'
		]);

	/** The rule over a workspace's projects finds what it finds in the file. */
	static function testWorkspace(base:String):Void {
		var path = project(base, "forgotten"), root = Paths.join([base, "forgotten"]);
		write(root, "demo.workspace.toml", 'version = 1\n\n[[projects]]\nname = "forgotten"\npath = "haxeon.toml"\n');
		var alone = TypedLint.find("undisposed-field", [path], "/"),
			whole = TypedLint.findWorkspace("undisposed-field", Paths.join([root, "demo.workspace.toml"]), [], root,
				"stdlib");
		expectEqual("the workspace's findings", [ValueText.of(whole.failed)].concat(whole.lines).join("\n"),
			["false"].concat(alone.lines).join("\n"));
	}

	/** The rule runs only where it is named: on the command line, or in a manifest. */
	static function testSelection(base:String):Void {
		var path = project(base, "forgotten"), ran:Array<String> = [];
		function run(arguments:Array<String>):String {
			ran = [];
			LintCommand.run(arguments.concat([path]), null, (rule, _, _) -> {
				ran.push(rule);
				return 0;
			});
			return ran.join(",");
		}
		expectEqual("the rules run by default", run([]), "");
		for (group in LintManifest.PRESETS)
			expectEqual('whether "$group" holds the rule',
				ValueText.of((LintManifest.expandRuleOrGroup(group) ?? []).indexOf("undisposed-field") >= 0), "false");
		expectEqual("the rule named", run(["--only", "undisposed-field"]), "undisposed-field");
		var message = "";
		try
			run(["--fix", "--only", "undisposed-field"])
		catch (error:Exception)
			message = error.message;
		expectEqual("whether --fix is refused", ValueText.of(message.contains("has no fix")), "true");
		var manifest = Paths.join([base, "forgotten/haxeon.toml"]), text = HostFiles.readText(manifest);
		HostFiles.writeText(manifest, text + '\n[lint]\nenable = ["undisposed-field"]\n');
		expectEqual("the rule enabled in a manifest", run([]), "undisposed-field");
		HostFiles.writeText(manifest, text);
	}

	static function project(base:String, name:String):String
		return Paths.join([base, name, "src", name, "Main.hx"]);

	/** Lints `source`, after a `Handle` to hold, and expects a finding on each line that ends in `MARK` and on no other. */
	static function expectMarked(base:String, name:String, source:Array<String>):Void {
		var path = project(base, name);
		write(base, '$name/haxeon.toml',
			'version = 1\nentry = "$name.Main"\nsourceRoots = ["src"]\n\n[package]\nname = "$name"\n');
		var lines = [
			'package $name;',
			'',
			'import std.Disposable;',
			'',
			'class Handle implements Disposable {',
			'	public function new() {}',
			'	public function close():Void {}',
			'	public function dispose():Void close();',
			'}',
			''
		].concat(source).concat([
			'',
			'function main():Void {}',
			''
		]);
		write(base, '$name/src/$name/Main.hx', lines.join("\n"));
		var declared = Regex.compile("(?:var|final) (\\w+)").unwrap(), expected:Array<String> = [];
		for (index => line in lines)
			if (line.endsWith(MARK)) {
				var field = declared.find(line);
				if (field == null)
					throw new Exception('No field on the marked line "$line"');
				expected.push('$path:${index + 1}: field "${field.group(1) ?? ""}" implements Disposable but is not disposed in '
					+ 'dispose(); dispose it or mark it @:borrowed if not owned');
			}
		var report = TypedLint.find("undisposed-field", [path], "/");
		expectEqual('$name does not type', ValueText.of(report.failed), "false");
		expectEqual(name, report.lines.join("\n"), expected.join("\n"));
	}

	static function expectEqual(what:String, actual:String, expected:String):Void
		if (actual != expected)
			throw new Exception('$what: expected\n$expected\ngot\n$actual');

	static function write(base:String, path:String, content:String):Void {
		var full = Paths.join([base, path]);
		HostFiles.createDirectory(Paths.directory(full));
		HostFiles.writeText(full, content);
	}
}
