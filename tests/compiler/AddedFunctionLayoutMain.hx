using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import compiler.backend.hl.HlCode;
import runtime.ValueText;

/**
 * A function an edit adds takes the slot after every slot the running module has, and never moves a native: code the edit
 * leaves alone still calls natives by the slots it was compiled with, direct C functions and C call dispatchers included.
 */
class AddedFunctionLayoutMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = true;
		compiler.addFfiInterface("fixture.hxi",
			'interface Fixture @target("x86_64-linux-gnu") @library("fixture") {\n'
			+ '\textern fn add(left: i32, right: i32) -> i32 @symbol("native_fixture_add");\n'
			+ '\textern fn length(text: utf8) -> i32 @symbol("native_fixture_length");\n' + '}\n');
		var program = (extra:String, use:String) -> "import Fixture;\n"
			+ extra
			+ "function main():Int { return Fixture.add(1, Fixture.length(\"ab\"))"
			+ use
			+ "; }\n";
		compiler.update("Main.hx", program("", ""));
		var before = compiler.compile("Main").artifact.hashLink().module;
		if (natives(before).get("native_fixture_add") == null || natives(before).get("native_invoke_1") == null)
			throw "The program does not call C both directly and through a dispatch native";
		compiler.update("Main.hx", program("function helper():Int { return 39; }\n", " + helper()"));
		var after = compiler.compile("Main");
		if (after.requiresReload || after.artifact.hashLink().patchBytes == null)
			throw 'Adding a function required a reload: ${[for (reason in after.reloadReasons) ValueText.of(reason)].join(", ")}';
		for (name => slot in natives(before))
			if (natives(after.artifact.hashLink().module).get(name) != slot)
				throw 'Adding a function moved native $name from slot $slot to ${natives(after.artifact.hashLink().module).get(name)}';
		var module = after.artifact.hashLink().module,
			slot = module.functions[module.functionNames.indexOf("Main.helper")].functionIndex;
		if (module.functions.length != before.functions.length + 1
			|| slot != before.natives.length + before.functions.length)
			throw 'The added function does not take the next free slot ${before.natives.length + before.functions.length}: $slot';
		println("PASS: added functions take the next free slot and leave natives in place");
	}

	static function natives(code:HlCode):Map<String, Int>
		return [for (native in code.natives) code.strings[native.name] => native.functionIndex];
}
