import compiler.Compiler;
import compiler.Frontend;
import compiler.core.Diagnostic.CompileError;
import compiler.ir.inspect.IrInterpreter;
import compiler.semantic.ImplicitConstructors;
import compiler.semantic.Invalidation.InvalidatedArtifact;
import compiler.semantic.Invalidation.InvalidationKind;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstType;
import runtime.ValueText;

/**
 * A class that declares no constructor has its base class's, arguments included. Compilation gives it one that calls
 * `super`, so it is typed, tracked and invalidated like a written one.
 */
class ImplicitConstructorMain {
	static function main():Void {
		// The forwarding constructor takes the base's arguments, with the base's type parameters replaced.
		var classes = [
			declared("Base", null, ["Int", "String"], []),
			declared("Middle", "Base", [], []),
			declared("Leaf", "Middle", [], []),
			declared("Box", null, ["T"], ["T"]),
			declared("IntBox", "Box<Int>", [], []),
			declared("Plain", null, [], [])
		];
		var added = ImplicitConstructors.add(classes);
		expect([for (entry in added) entry.owner].join(",") == "Middle,Leaf,IntBox",
			"constructors are added to derived classes without one, found: "
			+ [for (entry in added) entry.owner].join(","));
		expect(argumentTypes(classes, "Middle") == "Int,String", "Middle takes the arguments of Base");
		expect(argumentTypes(classes, "Leaf") == "Int,String", "and Leaf the ones Middle forwards");
		expect(argumentTypes(classes, "IntBox") == "Int",
			"a generic base's parameter is replaced by what the class extends it with");
		expect(argumentTypes(classes, "Plain") == "", "a class with no base gets nothing");

		// A base without a constructor does not give derived classes one, even when it has field initializers.
		var withInitializer = [declared("A", null, [], [], true), declared("B", "A", [], [])];
		expect(ImplicitConstructors.add(withInitializer).length == 0,
			"a base with only field initializers has no constructor to inherit");

		// Editing the base's constructor retypes the derived one.
		var compiler = new Compiler("stdlib");
		compiler.update("Base.hx", "class Base { public var n:Int; public function new(n:Int) { this.n = n; } }");
		compiler.update("Derived.hx", "class Derived extends Base {}");
		compiler.update("Main.hx", "function main():Int { var d = new Derived(40); return d.n + 2; }");
		compiler.compile("Main");
		compiler.update("Base.hx",
			"class Base { public var n:Int; public function new(n:Int, extra:Int = 0) { this.n = n + extra; } }");
		var changed = compiler.compile("Main");
		var retyped = false;
		for (entry in changed.invalidations)
			if (entry.artifact == "Derived.new")
				retyped = true;
		expect(retyped, "changing the base constructor must retype the derived one: " + changed.invalidations);
		compiler.update("Base.hx", "class Base { public var n:Int; public function new(n:String) { this.n = 1; } }");
		var incompatible = false;
		try {
			compiler.compile("Main");
		} catch (_:CompileError) {
			incompatible = true;
		}
		expect(incompatible, "a caller of the inherited constructor sees the new signature");

		// The same holds across edits: gaining, losing or changing the base constructor, and explicit constructors in between.
		var edits = new Compiler("stdlib");
		edits.update("Base.hx", "class Base { public var n:Int; }");
		edits.update("Derived.hx", "class Derived extends Base {}");
		edits.update("Main.hx", "function main():Int { var d = new Derived(); return 42; }");
		expectNoConstructor(edits, "a base without a constructor");
		edits.update("Base.hx", "class Base { public var n:Int = 0; public function new(n:Int) { this.n = n; } }");
		edits.update("Main.hx", "function main():Int { var d = new Derived(40); return d.n + 2; }");
		expectValue(edits, "a base that gains one");
		edits.update("Base.hx", "class Base { public var n:Int = 40; }");
		edits.update("Main.hx", "function main():Int { var d = new Derived(); return d.n + 2; }");
		expectNoConstructor(edits, "a base that loses it again, keeping an initializer");

		// Constructing a class with no constructor fails with E1008, even when it has field initializers or type parameters.
		var plain = new Compiler("stdlib");
		plain.update("Main.hx", "class Plain {} function main():Int { var p = new Plain(); return 42; }");
		expectNoConstructor(plain, "a plain class without a constructor");
		var initOnly = new Compiler("stdlib");
		initOnly.update("Main.hx",
			"class InitOnly { public var x:Int = 42; } function main():Int { var p = new InitOnly(); return p.x; }");
		expectNoConstructor(initOnly, "a class with only a field initializer");
		var genericExplicit = new Compiler("stdlib");
		genericExplicit.update("Main.hx",
			"class Box<T> { public var x:Null<T> = null; } function main():Int { var b = new Box<Int>(); return 42; }");
		expectNoConstructor(genericExplicit, "a generic class with explicit type arguments and no constructor");
		var genericInferred = new Compiler("stdlib");
		genericInferred.update("Main.hx",
			"class Box<T> { public var x:Null<T> = null; } function main():Int { var b:Box<Int> = new Box(); return 42; }");
		expectNoConstructor(genericInferred, "a generic class with inferred type arguments and no constructor");

		// An inherited private constructor is accepted when constructing a subclass without its own constructor.
		var inheritedPrivate = new Compiler("stdlib");
		inheritedPrivate.update("Base.hx",
			"class Base { public var n:Int; private function new(n:Int) { this.n = n; } }");
		inheritedPrivate.update("Derived.hx", "class Derived extends Base {}");
		inheritedPrivate.update("Main.hx", "function main():Int { var d = new Derived(40); return d.n + 2; }");
		expectValue(inheritedPrivate, "a subclass inheriting a private base constructor");
		var chain = new Compiler("stdlib");
		chain.update("Base.hx", "class Base { public var n:Int; public function new(n:Int) { this.n = n; } }");
		chain.update("Middle.hx", "class Middle extends Base {}");
		chain.update("Leaf.hx", "class Leaf extends Middle {}");
		chain.update("Main.hx", "function main():Int { var d = new Leaf(40); return d.n + 2; }");
		expectValue(chain, "a chain of implicit constructors");
		chain.update("Base.hx",
			"class Base { public var n:Int; public function new(n:Int, k:Int = 2) { this.n = n + k - 2; } }");
		expectValue(chain, "a base constructor that gains an optional argument");
		chain.update("Middle.hx", "class Middle extends Base { public function new(n:Int) { super(n, 2); } }");
		expectValue(chain, "a middle class that then writes its own constructor");
		var explicit = new Compiler("stdlib");
		explicit.update("Base.hx", "class Base { public var n:Int; public function new(n:Int) { this.n = n; } }");
		explicit.update("Derived.hx", "class Derived extends Base { public function new(n:Int) { super(n); } }");
		explicit.update("Main.hx", "function main():Int { var d = new Derived(40); return d.n + 2; }");
		expectValue(explicit, "an explicit derived constructor");
		explicit.update("Base.hx", "class Base { public var n:Int; public function new() { this.n = 40; } }");
		var stale = false;
		try {
			explicit.compile("Main");
		} catch (_:CompileError) {
			stale = true;
		}
		expect(stale, "an explicit constructor whose super call no longer matches is reported");

		println("PASS: implicit constructors");
	}

	static function expectValue(compiler:Compiler, label:String):Void {
		var value = new IrInterpreter(compiler.compile("Main").ir).run("Main.main");
		expect(value == 42, label + " returned " + value + " instead of 42");
	}

	static function expectNoConstructor(compiler:Compiler, label:String):Void {
		var code:Null<String> = null;
		var message = "";
		try {
			compiler.compile("Main");
		} catch (error:CompileError) {
			code = error.diagnostic.code;
			message = error.diagnostic.message;
		}
		expect(code == "E1008" && message.contains("does not have a constructor"),
			label + " expected E1008 no-constructor error, got " + code + ": " + message);
	}

	static function declared(name:String, base:Null<String>, arguments:Array<String>, typeParameters:Array<String>,
			initializer:Bool = false):AstClass {
		var source = "class "
			+ name
			+ (typeParameters.length > 0 ? "<" + typeParameters.join(", ") + ">" : "")
			+ (base == null ? "" : " extends " + base)
			+ " {"
			+ (initializer ? " public var items:Array<Int> = [1];" : "")
			+ (arguments.length > 0 ? " public function new("
			+ [for (index in 0...arguments.length) "a" + index + ":" + arguments[index]].join(", ") + ") {}" : "")
			+ " }";
		return new compiler.syntax.Parser(new compiler.syntax.Lexer(new compiler.core.Source.SourceFile(name + ".hx",
			source)).tokenize()).parseProgram()
			.classes[0];
	}

	static function argumentTypes(classes:Array<AstClass>, name:String):String {
		for (declaration in classes)
			if (declaration.name == name)
				for (method in declaration.methods)
					if (method.name == "new")
						return [for (argument in method.arguments) spelled(argument.type)].join(",");
		return "";
	}

	static function spelled(type:AstType):String
		return switch type {
			case IntType: "Int";
			case StringType: "String";
			case NamedType(name): name;
			default: ValueText.of(type);
		};

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
