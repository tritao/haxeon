import compiler.CompileOptions;
import compiler.Compiler;
import compiler.core.Diagnostic.CompileError;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.names.IrReferenceIdentity;
import compiler.ir.tools.IrInterpreter;
import compiler.ir.verify.IrVerifier;

class ReferenceIdentityMain {
	/** A compiler of `source` as module `Main`, beside stand-ins for the prelude's value capabilities. */
	static function make(source:String):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.update("std/Equatable.hx", "package std;\n\ninterface Equatable {}");
		compiler.update("std/Hashable.hx", "package std;\n\ninterface Hashable extends Equatable {}");
		compiler.update("Main.hx", source);
		return compiler;
	}
	static function rejects(source:String, message:String):Void {
		try {
			make(source).compile("Main");
			throw "expected value capability rejection";
		}
			catch (e:CompileError) if (e.diagnostic.message.indexOf(message) < 0) throw e;
	}
	static function invalidIdentity(type:IrType):Void {
		var b = new IrBuilder(), a = b.argument("a", type), z = b.argument("z", type);
		b.returnValue(b.call(IrReferenceIdentity.NAME, [a, z], Bool));
		var p = new IrProgram("main");
		p.functions = [new IrFunction("main", b.arguments, Bool, b.blocks, Ordinary)];
		p.objects = [{name: "Value", isValue: true, base: null, interfaces: [], fields: [], methods: []}];
		try {
			IrVerifier.verify(p);
			throw "reference identity accepted a value carrier";
		}
			catch (error:Dynamic)
			if (Std.string(error).indexOf("Reference identity requires class or interface references") < 0) throw error;
	}
	static function main():Void {
		var hashCompiler = new Compiler("stdlib");
		hashCompiler.update("std/reactive/ReactiveHash.hx",
			sys.io.File.getContent("stdlib/std/reactive/ReactiveHash.hx"));
		hashCompiler.update("std/reactive/ReactiveSource.hx", 'package std.reactive; class ReactiveSource { '
			+ 'public final hash:Int; public function new() hash = ReactiveHash.next(this); }');
		hashCompiler.update("Main.hx", 'import std.reactive.ReactiveSource; '
			+ 'function main():Int { var source = new ReactiveSource(); return source.hash == source.hash ? 42 : 1; }');
		if (new IrInterpreter(hashCompiler.compile("Main").ir).run("main") != 42)
			throw "interpreter object hash is unstable";
		for (inlineEnabled in [false, true]) {
			var compiler = make('interface View { function value():Int; } '
				+ 'class Box<T> { public function new() {} } '
				+ 'function sameBox(a:Box<Int>,b:Box<Int>):Bool return a==b; '
				+ 'function absentBox(a:Null<Box<Int>>):Bool return a==null; '
				+ 'class Item implements View { public function new() {} public function value():Int return 1; '
				+ 'public function equals(other:Item):Bool return true; public function __compare(other:Item):Int return 0; } '
				+ 'struct S implements Equatable { public final x:Int; public function new(x:Int) this.x=x; } '
				+ 'function main():Int { var a=new Item(), b=new Item(); var va:View=a; var vb:View=b; var alias:View=a; '
				+ 'var x:Equatable=new S(1), y:Equatable=new S(1), same=x; '
				+ 'var box=new Box<Int>(); if(!sameBox(box,box) || sameBox(box,new Box<Int>()) || !absentBox(null)) return 2; '
				+ 'return a!=b && a==a && a.equals(b) && va==alias && va!=vb && va==a && x==y && x==same ? 42 : 0; }');
			compiler.configure("reference-identity", "test", []);
			compiler.options = new CompileOptions({inlining: inlineEnabled});
			var p = compiler.compile("Main").ir;
			if (new IrInterpreter(p).run("main") != 42) throw 'class/interface identity failed (inline=$inlineEnabled)';
		}
		for (capability in ["Equatable", "Hashable"]) {
			rejects('class Bad implements ' + capability + ' {} function main():Int return 42;',
				"use a struct for value equality");
			rejects('class Bad implements ' + capability
				+ ' { public static var cache:Map<Bad,Int> = new Map(); } '
				+ 'function main():Int return 42;', "use a struct for value equality");
			rejects('interface ValueOnly extends ' + capability
				+ ' {} class Bad implements ValueOnly {} function main():Int return 42;',
				"use a struct for value equality");
			rejects('class Item { public function new() {} } class Box<T:' + capability
				+ '> { public function new() {} } '
				+ 'function main():Int { var box=new Box<Item>(); return 42; }', capability);
			rejects('class Item { public function new() {} } function accept<T:' + capability
				+ '>(value:T):Int return 42; '
				+ 'function main():Int return accept(new Item());', capability);
			// An interface that extends Equatable satisfies an Equatable bound (equality through an interface); no
			// interface satisfies Hashable, which has no such dispatch.
			if (capability == "Hashable")
				rejects('class Box<T:' + capability + '> { public function new() {} } '
					+ 'function main():Int { var box=new Box<' + capability + '>(); return 42; }', capability);
		}
		for (type in [I32, Obj("Value")]) invalidIdentity(type);
		Sys.println("PASS: classes and other interfaces compare by identity, Equatable interfaces by value; value bounds reject classes and identity rejects value carriers");
	}
}
