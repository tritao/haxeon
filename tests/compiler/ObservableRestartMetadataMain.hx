import compiler.CompileOptions;
import compiler.Compiler;
import compiler.ir.inspect.IrInterpreter;

/** A class implementing `Observable` brings the reactive runtime its field access calls, and an edit of its metadata is kept. */
class ObservableRestartMetadataMain {
	static function main():Void {
		for (inlineEnabled in [false, true]) {
			var c = new Compiler("stdlib");
			c.update("std/Observable.hx", "package std;\n\ninterface Observable {}\n");
			c.update("std/reactive/ObservableSource.hx", 'package std.reactive; class ObservableSource { '
				+ 'public static var mask:Int = 0; public function new(count:Int) {} '
				+ 'public function recordFieldRead(bit:Int):Void mask = mask | (1 << bit); '
				+ 'public function hasFieldReaders(bit:Int):Bool return false; public function invalidateField(bit:Int):Void {} }');
			c.update("std/reactive/ReactiveRuntime.hx", 'package std.reactive; class ReactiveRuntime { '
				+ 'public static function isTracking():Bool return true; '
				+ 'public static function createObservableSource(count:Int):ObservableSource return new ObservableSource(count); '
				+ 'public static function recordObservableRead(s:ObservableSource, bit:Int):Void s.recordFieldRead(bit); '
				+ 'public static function recordObservableCreation(object:Dynamic):Void {} '
				+ 'public static function observableWriteStatus(s:ObservableSource, bit:Int, owner:Dynamic):Int return 0; '
				+ 'public static function invalidateObservable(s:ObservableSource, bit:Int):Void {} }');
			c.update("Base.hx", 'class Base implements Observable { public var a:Int; public function new() a = 1; }');
			c.update("Reader.hx", 'class Reader { public static function read(value:Base):Int return value.a; }');
			c.update("Main.hx",
				'function main():Int { var b = new Base(); Reader.read(b); return std.reactive.ObservableSource.mask; }');
			c.configure("observable-restart", "test", []);
			c.options = new CompileOptions({inlining: inlineEnabled});
			if (new IrInterpreter(c.compile("Main").ir).run("Main.main") != 1) throw "initial field was not tracked";
			c.update("Base.hx",
				'class Base implements Observable { @:unobservable public var a:Int; public function new() a = 1; }');
			var edited = c.compile("Main");
			var result = new IrInterpreter(edited.ir).run("Main.main");
			if (result != 0) throw 'metadata edit kept stale field tracking: $result';
		}
		Sys.println("PASS: the reactive runtime comes with Observable and metadata edits are kept");
	}
}
