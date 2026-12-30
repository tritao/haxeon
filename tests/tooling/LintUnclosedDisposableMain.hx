import compiler.core.Diagnostic.CompileError;
import compiler.core.Paths;
import compiler.core.Source.SourceFile;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import lint.LintCommand;
import lint.TypedLint;
import platform.HostFiles;
import runtime.SystemRandom;
import runtime.ValueText;

/**
 * `haxeon lint --only unclosed-disposable` flags local variables initialized from freshly constructed or call-returned
 * `std.Disposable` values that are never disposed/closed and never escape, with zero false positives on `dispose()`,
 * `close()`, `defer x.dispose()`, returns, field storage, array push, call arguments, aliasing, or borrowed locals.
 */
class LintUnclosedDisposableMain {
	static function main():Void {
		var base = Paths.join([
			HostFiles.absolutePath("out"),
			"lint-unclosed-disposable-" + SystemRandom.next(0x7fffffff)
		]);
		write(base, "app/haxeon.toml",
			'version = 1\nentry = "app.Main"\nsourceRoots = ["src"]\n\n[package]\nname = "app"\n');
		write(base, "app/src/app/Main.hx", [
			'package app;',
			'',
			'import std.Disposable;',
			'',
			'interface SubDisposable extends Disposable {}',
			'',
			'class Handle implements Disposable {',
			'	public var tag:Int;',
			'	public function new(tag:Int) {',
			'		this.tag = tag;',
			'	}',
			'	public function read():Int return tag;',
			'	public function close():Void {}',
			'	public function dispose():Void {}',
			'}',
			'',
			'class SubHandle extends Handle implements SubDisposable {',
			'	public function new(tag:Int) super(tag);',
			'}',
			'',
			'class Factory {',
			'	public function new() {}',
			'	public function open():Handle return new Handle(7);',
			'}',
			'',
			'function openHandle():Handle return new Handle(1);',
			'function consume(h:Handle):Int return h.read();',
			'',
			'class Owner {',
			'	public var saved:Handle;',
			'	public var list:Array<Handle> = [];',
			'	public function new(h:Handle) {',
			'		this.saved = h;',
			'	}',
			'',
			'	public function leaked():Void {',
			'		var a = new Handle(1);', // line 37 — leaked new
			'		trace(a.read());',
			'		final b = openHandle();', // line 39 — leaked call
			'		trace(b.tag);',
			'		var f = new Factory();',
			'		var c = f.open();', // line 42 — leaked factory method
			'		trace(c.read());',
			'		var d = new SubHandle(4);', // line 44 — leaked subclass/sub-interface
			'		trace(d.read());',
			'	}',
			'',
			'	public function allowed(borrowedParam:Handle):Handle {',
			'		var disposed = new Handle(1);',
			'		disposed.dispose();',
			'		var closed = new Handle(2);',
			'		closed.close();',
			'		var deferred = new Handle(3);',
			'		defer deferred.dispose();',
			'		var stored = new Handle(4);',
			'		this.saved = stored;',
			'		var pushed = new Handle(5);',
			'		list.push(pushed);',
			'		var passed = new Handle(6);',
			'		trace(consume(passed));',
			'		var aliased = new Handle(7);',
			'		var alias = aliased;',
			'		alias.dispose();',
			'		var borrowedField = this.saved;',
			'		var borrowedLocal = borrowedParam;',
			'		trace(borrowedField.read() + borrowedLocal.read());',
			'		final scope = new Scope();',
			'		defer scope.dispose();',
			'		var ownedByScope = new Handle(9);',
			'		scope.own(ownedByScope);',
			'		var addedToScope = new Handle(10);',
			'		scope.add(addedToScope);',
			'		var dynBoxed = new Handle(11);',
			'		var dynList:Array<Dynamic> = [];',
			'		dynList.push(dynBoxed);',
			'		var compList = [for (i in 0...2) {',
			'			var item = new Handle(12 + i);',
			'			item;',
			'		}];',
			'		for (item in compList) item.dispose();',
			'		trace(maybeHandle(true)?.read());',
			'		var returned = new Handle(8);',
			'		return returned;',
			'	}',
			'}',
			'',
			'function maybeHandle(present:Bool):Null<Handle> return present ? new Handle(2) : null;',
			'',
			'class Scope {',
			'	final items:Array<Disposable> = [];',
			'	public function new() {}',
			'	public function own(item:Disposable):Void items.push(item);',
			'	public function add(item:Disposable):Void items.push(item);',
			'	public function dispose():Void for (item in items) item.dispose();',
			'}',
			'',
			'function main():Void {',
			'	var root = new Handle(0);',
			'	defer root.dispose();',
			'	var o = new Owner(root);',
			'	o.leaked();',
			'	var r = o.allowed(root);',
			'	defer r.dispose();',
			'}',
			''
		].join("\n"));
		var mainPath = Paths.join([base, "app/src/app/Main.hx"]);

		var report = TypedLint.find("unclosed-disposable", [mainPath], "/");
		if (report.failed)
			throw 'Main.hx types, but the rule says it failed:\n${report.lines.join("\n")}';
		if (report.lines.length != 4)
			throw 'Expected 4 unclosed-disposable findings, got ${report.lines.length}:\n${report.lines.join("\n")}';
		var expected = [
			{line: 37, name: "a"},
			{line: 39, name: "b"},
			{line: 42, name: "c"},
			{line: 44, name: "d"}
		];
		for (i in 0...expected.length) {
			var line = report.lines[i];
			var prefix = '$mainPath:${expected[i].line}: local "${expected[i].name}" of Disposable type ';
			if (!line.startsWith(prefix))
				throw 'Finding $i expected prefix "$prefix", got "$line"';
		}

		// Opt-in: NOT enabled by default, `--only style`, `--only correctness`, or `--all`.
		var ran:Array<String> = [];
		function typedRules(rule:String, files:Array<String>, fix:Bool):Int {
			ran.push(rule);
			return 1;
		}
		if (LintCommand.run([mainPath], null, typedRules) != 0 || ran.length != 0)
			throw 'default lint must not run opt-in unclosed-disposable (ran $ran)';
		LintCommand.run(["--only", "style", mainPath], null, typedRules);
		if (ran.indexOf("unclosed-disposable") >= 0)
			throw '--only style must not run opt-in unclosed-disposable (ran $ran)';
		LintCommand.run(["--only", "correctness", mainPath], null, typedRules);
		if (ran.indexOf("unclosed-disposable") >= 0)
			throw '--only correctness must not run opt-in unclosed-disposable (ran $ran)';
		ran = [];
		LintCommand.run(["--all", mainPath], null, typedRules);
		if (ran.indexOf("unclosed-disposable") >= 0)
			throw '--all must not run opt-in unclosed-disposable (ran $ran)';
		ran = [];
		var status = LintCommand.run(["--only", "unclosed-disposable", mainPath], null, typedRules);
		if (status != 1 || ran.join(",") != "unclosed-disposable")
			throw '--only unclosed-disposable did not run the rule (status $status, ran $ran)';
		expectThrows(() -> LintCommand.run(["--fix", "--only", "unclosed-disposable", mainPath], null, typedRules),
			"has no fix");

		// Clean file passes.
		write(base, "clean/haxeon.toml",
			'version = 1\nentry = "clean.Main"\nsourceRoots = ["src"]\n\n[package]\nname = "clean"\n');
		write(base, "clean/src/clean/Main.hx", [
			'package clean;',
			'',
			'import std.Disposable;',
			'',
			'class Res implements Disposable {',
			'	public function new() {}',
			'	public function dispose():Void {}',
			'}',
			'',
			'function main():Void {',
			'	final r = new Res();',
			'	defer r.dispose();',
			'}',
			''
		].join("\n"));
		var cleanReport = TypedLint.find("unclosed-disposable", [Paths.join([base, "clean/src/clean/Main.hx"])], "/");
		if (cleanReport.failed || cleanReport.lines.length != 0)
			throw 'Expected clean file to pass, got failed=${cleanReport.failed}:\n${cleanReport.lines.join("\n")}';

		checkBorrowed(base);

		removeTree(base);
		println("PASS: haxeon lint --only unclosed-disposable flags leaked Disposables with zero false positives");
	}

	/** `@:borrowed` declarations, downcasts and fields handed on; each line of `leaks` that ends in `// leak: NAME` is reported. */
	static function checkBorrowed(base:String):Void {
		write(base, "borrowed/haxeon.toml",
			'version = 1\nentry = "borrowed.Main"\nsourceRoots = ["src"]\ncompat = ["haxe"]\n\n[package]\nname = "borrowed"\n');
		var path = Paths.join([base, "borrowed/src/borrowed/Main.hx"]);
		var source = [
			'package borrowed;',
			'',
			'import std.Disposable;',
			'',
			'class Handle implements Disposable {',
			'	public function new() {}',
			'	public function read():Int return 1;',
			'	public function reopen():Handle return new Handle();',
			'	public function dispose():Void {}',
			'}',
			'class SubHandle extends Handle {',
			'	public function new() super();',
			'}',
			'interface Source {',
			'	@:borrowed function current():Handle;',
			'	@:borrowed var active(get, never):Handle;',
			'}',
			'class Document implements Source {',
			'	final held:Handle = new SubHandle();',
			'	public function new() {}',
			'	@:borrowed public function feature(id:String):Null<Handle> return id == "" ? null : held;',
			'	@:borrowed public static function shared(document:Document):Handle return document.held;',
			'	@:borrowed public function generic<T>(value:T):Handle return held;',
			'	@:borrowed public var root(get, never):Handle;',
			'	function get_root():Handle return held;',
			'	public var marked(get, never):Handle;',
			'	@:borrowed function get_marked():Handle return held;',
			'	public var fresh(get, never):Handle;',
			'	function get_fresh():Handle return new SubHandle();',
			'	public function current():Handle return held;',
			'	public var active(get, never):Handle;',
			'	function get_active():Handle return held;',
			'	public function open():Handle return new SubHandle();',
			'}',
			'class SubDocument extends Document {',
			'	override public function feature(id:String):Null<Handle> return super.feature(id);',
			'}',
			'class Box<T> {',
			'	final value:T;',
			'	public function new(value:T) this.value = value;',
			'	@:borrowed public function get():T return value;',
			'}',
			'class Wrapper implements Disposable {',
			'	public final shape:Handle;',
			'	@:borrowed public final lent:Handle;',
			'	public final count:Int = 1;',
			'	public function new(shape:Handle) {',
			'		this.shape = shape;',
			'		this.lent = shape;',
			'	}',
			'	public function dispose():Void shape.dispose();',
			'}',
			'class Holder {',
			'	public var kept:Null<Handle> = null;',
			'	public function new() {}',
			'}',
			'enum Slot { Full(handle:Handle); }',
			'',
			'@:borrowed function lookup(document:Document):Handle return Document.shared(document);',
			'function take(handle:Handle):Int return handle.read();',
			'',
			'function borrowed(document:Document, source:Source, box:Box<Handle>, wrapper:Wrapper, handle:Handle, flag:Bool):Int {',
			'	final method = document.feature("a");',
			'	final overridden = new SubDocument().feature("a");',
			'	final isStatic = Document.shared(document);',
			'	final generic = document.generic(1);',
			'	final free = lookup(document);',
			'	final property = document.root;',
			'	final getter = document.marked;',
			'	final throughInterface = source.current();',
			'	final interfaceProperty = source.active;',
			'	final implementation = document.current();',
			'	final implementedProperty = document.active;',
			'	final genericOwner = box.get();',
			'	final field = wrapper.shape;',
			'	final alias = free;',
			'	final cast1 = cast(document.root, SubHandle);',
			'	final cast2 = cast(alias, SubHandle);',
			'	final down1 = Std.downcast(document.feature("a"), SubHandle);',
			'	final down2 = Std.downcast(free, SubHandle);',
			'	final down3 = (cast SubHandle:Class<SubHandle>).downcast(handle);',
			'	final down4 = (cast SubHandle:Class<SubHandle>).downcast(document.root);',
			'	final coalesced = document.feature("") ?? document.root;',
			'	final chosen = flag ? document.root : free;',
			'	@:borrowed final local = document.open();',
			'	return method == null ? 0 : method.read();',
			'}',
			'',
			'function returnsField():Handle {',
			'	final wrapper = new Wrapper(new Handle());',
			'	return wrapper.shape;',
			'}',
			'function returnsView():Handle {',
			'	final wrapper = new Wrapper(new Handle());',
			'	final shape = wrapper.shape;',
			'	return shape;',
			'}',
			'function transfers(holder:Holder):Array<Dynamic> {',
			'	final passed = new Wrapper(new Handle());',
			'	take(passed.shape);',
			'	final assigned = new Handle();',
			'	holder.kept = assigned;',
			'	final fieldAssigned = new Wrapper(new Handle());',
			'	holder.kept = fieldAssigned.shape;',
			'	final literal = new Handle();',
			'	final object = {shape: literal};',
			'	final constructed = new Handle();',
			'	final wrapper = new Wrapper(constructed);',
			'	defer wrapper.dispose();',
			'	final inEnum = new Handle();',
			'	final slot = Full(inEnum);',
			'	final inMap = new Handle();',
			'	final map = ["a" => inMap];',
			'	final viewed = new SubHandle();',
			'	final view = Std.downcast((viewed : Handle), SubHandle);',
			'	view?.dispose();',
			'	final closedView = new SubHandle();',
			'	Std.downcast((closedView : Handle), SubHandle)?.dispose();',
			'	return [object, slot, map];',
			'}',
			'',
			'function localFunctions(document:Document):Int {',
			'	final owned:Array<Handle> = [];',
			'	@:borrowed function make():Handle {',
			'		final made = new SubHandle();',
			'		owned.push(made);',
			'		return made;',
			'	}',
			'	@:borrowed function inferred(id:String) return owned[id.byteLength()];',
			'	@:borrowed function maybe(?id:String):Null<Handle> return id == null ? null : document.open();',
			'	@:borrowed function again(count:Int):Handle return count == 0 ? make() : again(count - 1);',
			'	@:borrowed function generic<T>(value:T):Handle return make();',
			'	@:borrowed inline function inlined():Handle {',
			'		final made = make();',
			'		return made;',
			'	}',
			'	@:privateAccess @:borrowed function annotated():Handle return make();',
			'	@:borrowed @:privateAccess function annotatedToo():Handle return make();',
			'	final called = make();',
			'	final calledInferred = inferred("");',
			'	final optional = maybe();',
			'	final recursive = again(2);',
			'	final ofGeneric = generic(1);',
			'	final ofInline = inlined();',
			'	final ofAnnotated = annotated();',
			'	final ofAnnotatedToo = annotatedToo();',
			'	final cast1 = cast(make(), SubHandle);',
			'	final down1 = Std.downcast(make(), SubHandle);',
			'	final down2 = Std.downcast(inlined(), SubHandle);',
			'	final down3 = (cast SubHandle:Class<SubHandle>).downcast(make());',
			'	@:privateAccess @:borrowed final annotatedLocal = document.open();',
			'	function open():Handle return document.open();',
			'	inline function openInline():Handle {',
			'		final made = document.open();',
			'		return made;',
			'	}',
			'	final unmarked = open(); // leak: unmarked',
			'	final unmarkedInline = openInline(); // leak: unmarkedInline',
			'	final unmarkedDown = Std.downcast(open(), SubHandle); // leak: unmarkedDown',
			'	final ofResult = make().reopen(); // leak: ofResult',
			'	{',
			'		function make():Handle return document.open();',
			'		final shadowed = make(); // leak: shadowed',
			'		Sys.println(shadowed.read());',
			'	}',
			'	for (handle in owned)',
			'		handle.dispose();',
			'	return called.read();',
			'}',
			'',
			'function leaks(document:Document):Int {',
			'	final opened = document.open(); // leak: opened',
			'	final fresh = document.fresh; // leak: fresh',
			'	final downcast = Std.downcast(document.open(), SubHandle); // leak: downcast',
			'	final classDowncast = (cast SubHandle:Class<SubHandle>).downcast(document.open()); // leak: classDowncast',
			'	final owner = document.open(); // leak: owner',
			'	final view = Std.downcast(owner, SubHandle);',
			'	final wrapper = new Wrapper(new Handle()); // leak: wrapper',
			'	final shape = wrapper.shape;',
			'	final lender = new Wrapper(new Handle()); // leak: lender',
			'	take(lender.lent);',
			'	final counted = new Wrapper(new Handle()); // leak: counted',
			'	final count = counted.count;',
			'	Sys.println(count);',
			'	return opened.read() + shape.read();',
			'}',
			'',
			'function main():Void {',
			'	final document = new Document();',
			'	final handle = new Handle();',
			'	defer handle.dispose();',
			'	final wrapper = new Wrapper(handle);',
			'	defer wrapper.dispose();',
			'	borrowed(document, document, new Box(handle), wrapper, handle, true);',
			'	returnsField().dispose();',
			'	returnsView().dispose();',
			'	transfers(new Holder());',
			'	leaks(document);',
			'	localFunctions(document);',
			'}',
			''
		];
		write(base, "borrowed/src/borrowed/Main.hx", source.join("\n"));
		var expected:Array<String> = [];
		for (index in 0...source.length) {
			var mark = source[index].splitOnce("// leak: ");
			if (mark != null)
				expected.push('$path:${index + 1}: local "${mark.after}"');
		}
		var report = TypedLint.find("unclosed-disposable", [path], "/"),
			found = [for (line in report.lines) line.split(" of Disposable type ")[0]];
		if (report.failed || found.join("\n") != expected.join("\n"))
			throw 'Borrowed handles: expected\n${expected.join("\n")}\ngot (failed=${report.failed})\n${report.lines.join("\n")}';

		for (declaration in [
			'class Main {\n	@:borrowed("owner") public static function f():Int return 1;\n}\nfunction main():Void {}\n',
			'class Main {\n	@:borrowed(1) public var field:Int = 1;\n	public function new() {}\n}\nfunction main():Void {}\n',
			'function main():Void {\n	@:borrowed(true) final value = 1;\n	Sys.println(value);\n}\n',
			'function main():Void {\n	@:borrowed("owner") function f():Int return 1;\n	f();\n}\n'
		]) {
			var message = "";
			try
				new Parser(new Lexer(new SourceFile("Borrowed.hx", declaration)).tokenize()).parseProgram()
			catch (error:CompileError)
				message = error.diagnostic.message;
			if (!message.contains("@:borrowed does not accept arguments"))
				throw 'Expected @:borrowed with an argument to be refused in\n$declaration\ngot "$message"';
		}
	}

	static function expectThrows(action:() -> Int, fragment:String):Void {
		var message:Null<String> = null;
		try
			action()
		catch (error:Dynamic)
			message = ValueText.of(error);
		if (message == null || !message.contains(fragment))
			throw 'Expected an error mentioning "$fragment", got ${message == null ? "none" : message}';
	}

	static function write(base:String, path:String, content:String):Void {
		var full = Paths.join([base, path]);
		HostFiles.createDirectory(Paths.directory(full));
		HostFiles.writeText(full, content);
	}

	static function removeTree(path:String):Void {
		if (!HostFiles.exists(path))
			return;
		if (HostFiles.isDirectory(path)) {
			for (entry in HostFiles.readDirectory(path))
				removeTree(Paths.join([path, entry]));
			HostFiles.deleteDirectory(path);
		} else {
			HostFiles.deleteFile(path);
		}
	}
}
