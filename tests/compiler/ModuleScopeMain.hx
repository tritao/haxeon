import compiler.Compiler;
import compiler.core.Diagnostic.CompileError;

/** What belongs to one module: its private types, its functions' own `@:access`, and one meaning for `Mod.f`. */
class ModuleScopeMain {
	static function failure(compiler:Compiler, module:String):Null<CompileError> {
		try
			compiler.analyze(module)
		catch (error:CompileError)
			return error;
		return null;
	}

	static function expectError(compiler:Compiler, module:String, code:String, message:String, what:String):Void {
		var error = failure(compiler, module);
		if (error == null || error.diagnostic.code != code || error.diagnostic.message.indexOf(message) < 0)
			throw '$what: expected $code "$message", got $error';
	}

	static function main():Void {
		// Two modules of one package each declare a private type of one name, and each reaches its own.
		var privateTypes = new Compiler("stdlib");
		privateTypes.update("pkg/A.hx",
			"package pkg; private class Items { public var n = 1; public function new() {} } class A { public static function f():Int return new Items().n; }");
		privateTypes.update("pkg/B.hx",
			"package pkg; private class Items { public var m = 2; public function new() {} } class B { public static function g():Int return new Items().m; }");
		privateTypes.update("Main.hx", "class Main { static function main() { trace(pkg.A.f() + pkg.B.g()); } }");
		var error = failure(privateTypes, "Main");
		if (error != null)
			throw 'private types of one name in two modules of a package: $error';
		Sys.println("PASS: each module of a package keeps a private type of one name");

		// Another module of the package does not reach a module's private type.
		var hidden = new Compiler("stdlib");
		hidden.update("pkg/A.hx", "package pkg; private class Items { public function new() {} } class A {}");
		hidden.update("pkg/C.hx", "package pkg; class C { public static function make():Dynamic return new Items(); }");
		hidden.update("Main.hx", "class Main { static function main() { trace(pkg.C.make()); } }");
		if (failure(hidden, "Main") == null)
			throw "a private type was reached from another module of its package";
		Sys.println("PASS: a private type is not reached from another module of its package");

		// A module-level function's `@:access` grants it what a method's grants the method.
		var granted = new Compiler("stdlib");
		granted.update("Secret.hx", "class Secret { static var hidden = 41; }");
		granted.update("Main.hx",
			"@:access(Secret) function peek():Int return Secret.hidden + 1; class Main { static function main() { trace(peek()); } }");
		error = failure(granted, "Main");
		if (error != null)
			throw '@:access on a module-level function: $error';
		var refused = new Compiler("stdlib");
		refused.update("Secret.hx", "class Secret { static var hidden = 41; }");
		refused.update("Main.hx",
			"function peek():Int return Secret.hidden + 1; class Main { static function main() { trace(peek()); } }");
		expectError(refused, "Main", "E1030", "Cannot access private field hidden",
			"a module-level function without @:access");
		Sys.println("PASS: a module-level function's @:access grants it private access, and only it");

		// A module-level function and a field of the module's class of the same name are an error where they are declared.
		var clash = new Compiler("stdlib");
		clash.update("Util.hx",
			"function check(x:Int):Int return x + 1; class Util { public static function check(x:Int):Int return x + 2; }");
		clash.update("Main.hx", "class Main { static function main() { trace(Util.check(1)); } }");
		expectError(clash, "Main", "E1020",
			'Module-level function "check" has the name of a field of its module\'s class Util',
			"a module-level function named like its module class's field");
		Sys.println("PASS: a module-level function may not share its name with a field of its module's class");
	}
}
