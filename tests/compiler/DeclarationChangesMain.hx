import compiler.Compiler;
import compiler.core.InternalError;

/**
 * Which edits change a declaration, as the facts record it (`DeclarationFacts.declarationsChangedAt`): a build reuses the last
 * semantic program only while none did. A body or a comment changes none; a signature, a typedef, an enum's cases, an
 * abstract's representation or conversions, and a wire field's id each change one.
 */
@:access(compiler.Compiler)
class DeclarationChangesMain {
	static function main():Void {
		expectChange("a body edit", "function value():Int return 1; function main():Int return value();",
			"function value():Int return 2; function main():Int return value();", false);
		expectChange("a body edit of a function whose result is inferred",
			"function value() return 1; function main():Int return value();",
			"function value() return 2; function main():Int return value();", true);
		expectChange("a signature edit", "function value():Int return 1; function main():Int return 0;",
			"function value():Float return 1.0; function main():Int return 0;", true);
		expectChange("a typedef edit", "typedef Count = Int; function main():Int { var count:Count = 1; return 0; }",
			"typedef Count = Float; function main():Int { var count:Count = 1; return 0; }", true);
		var color = "enum Color { Red; Green(shade:Int); } function main():Int { var color = Red; return 0; }";
		expectChange("an enum case edit",
			"enum Color { Red; Green; } function main():Int { var color = Red; return 0; }",
			color, true);
		expectChange("a comment after an enum", color, color + " // a comment", false);
		var meters = "abstract Meters(Float) {} function main():Int return 0;";
		expectChange("an abstract's representation", "abstract Meters(Int) {} function main():Int return 0;", meters,
			true);
		expectChange("an abstract's conversion", "abstract Meters(Float) from Int {} function main():Int return 0;",
			meters,
			true);
		expectChange("a new line after an abstract", meters, meters + "\n", false);
		expectChange("a wire field's id",
			"@:wire class Wire { @:id(1) public var value:Int = 0; public function new() {} } function main():Int return new Wire().value;",
			"@:wire class Wire { @:id(2) public var value:Int = 0; public function new() {} } function main():Int return new Wire().value;",
			true);
		Sys.println("PASS: declaration changes");
	}

	/** Builds `before`, then `after`, and checks whether the second build changed a declaration. */
	static function expectChange(what:String, before:String, after:String, changes:Bool):Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", before);
		compiler.compile("Main");
		var built = compiler.state.declarationFacts.revision;
		compiler.update("Main.hx", after);
		compiler.compile("Main");
		if ((compiler.state.declarationFacts.declarationsChangedAt > built) != changes)
			throw new InternalError(what + (changes ? " changed no declaration" : " changed a declaration"));
	}
}
