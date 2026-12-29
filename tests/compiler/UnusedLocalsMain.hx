import compiler.Compiler;
import compiler.core.Diagnostic;
import compiler.service.LanguageService;

/**
 * W1005: the parser warns about each local a body never reads (`LocalBindingChecker`). Each kind of binding is reported at its
 * name, writing is not reading, and parameters, `_` names and names an inactive `#if` branch of their own function reads
 * are not reported (a comment that names one does not count). The warning comes from the parse, so it stays while the module is unchanged and goes once the local is read.
 */
class UnusedLocalsMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", [
			"enum Shape { Circle(radius:Int); Square(side:Int); Pair(a:Int, b:Int); Swapped(a:Int, b:Int); }",
			"function main():Int {",
			"  var unused = 1;",
			"  var assigned;",
			"  assigned = 2;",
			"  var counter = 0;",
			"  counter += 1;",
			"  var bumped = 0;",
			"  bumped++;",
			"  for (index in 0...2) {}",
			"  function helper():Int return 1;",
			"  try throw 'x' catch (error:String) {}",
			"  var total = 0;",
			"  switch (Pair(1, 2)) {",
			"    case Pair(a, b) | Swapped(a, b): total += a;",
			"    case Circle(radius): {}",
			"    default:",
			"  }",
			// A comment is not code another configuration compiles, nor is another function's `#if` branch.
			"  var commented = 6; // commented",
			"  var later = 8;",
			// Not reported: read, read again by itself, read by a lambda, opted out, read only under `#if`.
			"  var grown = 0;",
			"  grown = grown + 1;",
			"  var captured = 3;",
			"  var read = () -> captured;",
			"  var _skipped = 4;",
			"  var elsewhere = 5;",
			"  #if never_defined",
			"  trace(elsewhere);",
			"  #end",
			"  return total + grown + read() + other(7);",
			"}",
			"function other(unusedParameter:Int):Int return 0;",
			"function after():Void {",
			"  #if never_defined",
			"  trace(later);",
			"  #end",
			"}"
		].join("\n"));
		// The case's strict `throw 'x'` also warns throw-non-exception (W1010); only the unused-local warnings are compared.
		var warnings = [for (warning in compile(compiler)) if (warning.code != "W1010") warning],
			source = sourceOf(warnings);
		var expected = [
			"Unused local unused",
			"Local assigned is assigned but never read",
			"Local counter is assigned but never read",
			"Local bumped is assigned but never read",
			"Unused local index",
			"Unused local function helper",
			"Unused local error",
			"Unused local b",
			"Unused local radius",
			"Unused local commented",
			"Unused local later"
		];
		var messages = [for (warning in warnings) warning.message];
		if (messages.join("; ") != expected.join("; "))
			throw 'expected ${expected.join("; ")}, got ${describe(warnings)}';
		for (warning in warnings) {
			if (warning.code != "W1005" || !warning.severity.match(Warning))
				throw 'expected W1005 warnings, got ${describe(warnings)}';
			var name = warning.message.split(" ")[warning.message.startsWith("Local ")
				? 1 : warning.message.split(" ").length - 1];
			if (TextOffsets.slice(source, warning.span.start, warning.span.end) != name)
				throw 'the warning for $name is not at its name: ${warning.format()}';
		}
		// A name bound by each alternative of a case is renamed in all of them, which must bind the same names.
		var alternatives = warnings[7].fixes[0].edits;
		if (alternatives.length != 2 || alternatives[0].replacement != "_b" || alternatives[1].replacement != "_b")
			throw 'the fix for b should rename both alternatives, got ${alternatives.length} edits';

		// Reading the local is what the warning asks for, and silences it.
		compiler.update("Main.hx", "function main():Int { var value = 1; return value; }");
		warnings = compile(compiler);
		if (warnings.length != 0)
			throw 'a read local still warned: ${describe(warnings)}';

		// The warning belongs to the module's parse: another module's edit keeps it, and the module's own fix drops it.
		compiler.update("Main.hx", "function main():Int { var value = 1; return Other.get(); }");
		compiler.update("Other.hx", "class Other { public static function get():Int return 1; }");
		if (compile(compiler).length != 1)
			throw "the unused local was not reported";
		compiler.update("Other.hx", "class Other { public static function get():Int return 2; }");
		warnings = compile(compiler);
		if (warnings.length != 1)
			throw 'an edit of another module lost the warning: ${describe(warnings)}';
		compiler.update("Main.hx", "function main():Int { var value = 1; return Other.get() + value; }");
		warnings = compile(compiler);
		if (warnings.length != 0)
			throw 'the fixed module kept its warning: ${describe(warnings)}';

		// The language service publishes it with the document's diagnostics.
		var service = new LanguageService("stdlib");
		service.update("Main.hx", "function main():Int { var value = 1; return 0; }");
		service.analyze("Main");
		var published = [
			for (diagnostic in service.diagnostics("Main.hx"))
				if (diagnostic.code == "W1005") diagnostic
		];
		if (published.length != 1 || !published[0].severity.match(Warning))
			throw 'the language service did not publish the warning: ${describe(service.diagnostics("Main.hx"))}';
		Sys.println("PASS: unused locals warn at their names, writes are not reads, and the warning follows the module's parse");
	}

	static function compile(compiler:Compiler):Array<Diagnostic>
		return compiler.warnings(compiler.compile("Main").moduleNames);

	static function sourceOf(warnings:Array<Diagnostic>):String
		return warnings.length == 0 ? "" : warnings[0].span.file.text;

	static function describe(diagnostics:Array<Diagnostic>):String
		return '[' + [for (diagnostic in diagnostics) diagnostic.format()].join("; ") + ']';
}
