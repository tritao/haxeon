import compiler.Compiler;

/**
 * A constructor runs its class's field initializers, so an edit of an initializer rebuilds the constructor. A class needs a
 * constructor of its own or an inherited one to be constructed (E1008, ImplicitConstructorMain), initializers or not. Box
 * is not strict, so it may leave its field to the default.
 */
class InstanceInitializerMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		function source(field:String, main:String):String
			return '@:nullSafety(Off) class Box { public var value:Int$field; public function new() {} } function main():Int { $main }';
		compiler.update("Main.hx", source(" = 40", "return new Box().value;"));
		var first = compiler.compile("Main");
		if (!first.regenerated.contains("Box.new"))
			throw "The constructor of a class with an instance initializer was not generated";
		compiler.update("Main.hx", source("", "var box = new Box(); return box.value;"));
		var removed = compiler.compile("Main");
		if (!removed.regenerated.contains("Box.new"))
			throw "Removing an instance initializer did not rebuild the constructor that ran it";
		compiler.update("Main.hx", source(" = 41", "var box = new Box(); return box.value;"));
		var added = compiler.compile("Main");
		if (!added.regenerated.contains("Box.new"))
			throw "Adding an instance initializer did not rebuild the constructor that runs it";
		Sys.println("PASS: instance initializer constructor invalidation");
	}
}
