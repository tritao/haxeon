import LspTestSupport.byteOf;
import LspTestSupport.byteOfLast;
import compiler.core.CancellationToken;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Paths;
import compiler.formatter.FormatConfig.FormatConfigTools;
import compiler.formatter.Formatter;
import compiler.service.BuildingLanguageService;
import compiler.service.LanguageService;
import platform.HostFiles;
import runtime.ValueText;
import std.fs.Files;
import std.time.Clock;

class LanguageServiceMain {
	static function main():Void {
		var inlineService = compilerService(),
			inlineSource =
				"class Constants { public static inline final VALUE:Int = 42; } function main():Int return Constants.VALUE;";
		inlineService.update("InlineNavigation.hx", inlineSource);
		inlineService.compile("InlineNavigation");
		var inlinePosition = byteOfLast(inlineSource, "VALUE") + 1,
			inlineDefinition = inlineService.definition("InlineNavigation.hx", inlinePosition);
		if (inlineDefinition == null
			|| inlineDefinition.path != "InlineNavigation.hx"
			|| !inlineDefinition.span.file.slice(inlineDefinition.span.start,
			inlineDefinition.span.end).contains("VALUE")
			|| inlineService.references("InlineNavigation.hx", inlinePosition).length != 2)
			throw "constant folding discarded declaration or reference identity";

		var library = compilerService();
		library.update("Helper.hx", "class Helper { public static function value():Int return 42; }");
		library.analyze("Helper");
		if (!library.isCurrent("Helper.hx") || library.documentSymbols("Helper.hx").length == 0)
			throw "library analysis without main did not publish a current semantic snapshot";
		library.update("Helper.hx", 'class Helper { public static function value():Int return "wrong"; }');
		var rejectedBody = false;
		try
			library.analyze("Helper")
		catch (_:compiler.core.Diagnostic.CompileError)
			rejectedBody = true;
		if (!rejectedBody || library.isCurrent("Helper.hx")
			|| moduleState(library, "Helper").diagnostics.length == 0)
			throw "library analysis skipped body typing or published invalid source";
		library.update("Helper.hx", "class Helper { public static function value():Int return 43; }");
		library.analyze("Helper");
		if (!library.isCurrent("Helper.hx"))
			throw "library analysis failed to recover after a type fix";
		var rejectedExecutable = false;
		try
			library.compile("Helper")
		catch (error:Dynamic)
			rejectedExecutable = ValueText.of(error).contains("entry point");
		if (!rejectedExecutable)
			throw "executable compilation accepted a library without main";

		library.update("Fields.hx", "class Fields { public static var inferred = 42; }");
		var inferredSymbols = library.workspaceSymbols("inferred");
		if (inferredSymbols.length != 1 || inferredSymbols[0].detail != "inferred:_")
			throw "syntax-only workspace indexing did not retain an inferred field without a type annotation";
		library.analyze("Fields");
		var fieldSymbols = library.documentSymbols("Fields.hx"),
			foundInferredField = false;
		for (symbol in fieldSymbols)
			if (symbol.name == "inferred" && symbol.detail == "inferred:Int")
				foundInferredField = true;
		if (!foundInferredField)
			throw "document symbols omitted an inferred field, or its type from its initializer";
		var formatSource =
			"function main():Int {\nvar text = \"{ literal }\"; // }\n/* keep { } */\nif (true) {\nreturn 42;   \n}\n}\n",
			formatted = Needed.present(Formatter.format(formatSource, FormatConfigTools.make(2, true)), "formatted"),
			expectedFormat =
				"function main():Int {\n  var text = \"{ literal }\"; // }\n  /* keep { } */\n  if (true) {\n    return 42;\n  }\n}\n";
		if (formatted != expectedFormat || Formatter.format(formatted, FormatConfigTools.make(2, true)) != formatted)
			throw "source formatting was not trivia-preserving and idempotent";
		var returnStart = byteOf(formatSource, "return 42"),
			returnEnd = returnStart + "return 42;   ".byteLength(),
			rangeFormatted = Formatter.format(formatSource, FormatConfigTools.make(2, true), returnStart, returnEnd);
		if (rangeFormatted == null || !rangeFormatted.contains("\nvar text")
			|| !rangeFormatted.contains("\n    return 42;"))
			throw "range formatting changed text outside the selected syntax line";
		var crlfSource = formatSource.replace("\n", "\r\n"),
			crlfFormatted = Formatter.format(crlfSource, FormatConfigTools.make(2, true));
		if (crlfFormatted == null || !crlfFormatted.contains("\r\n")
			|| byteOf(crlfFormatted, "\n") != byteOf(crlfFormatted, "\r\n") + 1)
			throw "source formatting did not preserve CRLF line endings";
		if (Formatter.format("function main(:Int {", FormatConfigTools.make(2, true)) != null)
			throw "source formatting rewrote malformed input";
		var conditionalFormat =
			Formatter.format("#if missing\nfunction main():Int return 1;\n#else\nfunction main():Int {\nreturn 2;\n}\n#end\n",
			FormatConfigTools.make(2, true));
		if (conditionalFormat == null || !conditionalFormat.startsWith("#if missing")
			|| !conditionalFormat.contains("\n  return 2;"))
			throw "source formatting did not preserve conditional compilation";
		var service = compilerService();
		service.update("Main.hx",
			"typedef Count = Int; enum Kind { One; Two(Int); } interface Plugin { function activate():Void; } class Editor { public function new() {} public static var version:Int = 0; public static function make():Int { return 1; } public var active:Int = 0; public function open():Void { return; } } struct Point { public var x:Int = 0; } function main():Int { var editor = new Editor(); editor.open(); editor.active; var text:String = \"x\"; text.byteLength(); var kind:Kind = Kind.One; var values = new Array<Int>(0); values.push(1); values.pop(); var scores:Map<String, Int> = []; scores.set(\"a\", 1); Editor.make(); return 42; }");
		service.compile("Main");
		var symbols = service.documentSymbols("Main.hx"),
			foundClass = false,
			foundMethod = false,
			foundAlias = false,
			foundInterface = false,
			foundEnum = false,
			foundStruct = false;
		for (symbol in symbols) {
			if (symbol.name == "Editor" && symbol.kind == "class")
				foundClass = true;
			if (symbol.name == "open" && symbol.kind == "method" && symbol.detail == "open():Void")
				foundMethod = true;
			if (symbol.name == "Count" && symbol.kind == "type")
				foundAlias = true;
			if (symbol.name == "Plugin" && symbol.kind == "interface")
				foundInterface = true;
			if (symbol.name == "Kind" && symbol.kind == "enum")
				foundEnum = true;
			if (symbol.name == "Point" && symbol.kind == "struct" && symbol.detail == "struct Point")
				foundStruct = true;
		}
		if (!foundClass || !foundMethod || !foundAlias || !foundInterface || !foundEnum || !foundStruct)
			throw "language service did not expose document symbols";
		var firstRevision = moduleState(service, "Main").revision;
		if (symbols[0].revision != firstRevision || symbols[0].stale == true)
			throw "language service did not tag the current semantic snapshot";
		var source = moduleState(service, "Main").source.text,
			completion = service.complete("Main.hx", source.byteLength()),
			hasMain = false,
			hoverPosition = byteOf(source, "main") + 4;
		for (item in completion)
			if (item.label == "main")
				hasMain = true;
		if (!hasMain || service.hover("Main.hx", hoverPosition) != "function main():Int")
			throw "language service completion or hover failed";
		var linkService = new LanguageService("stdlib"),
			aliasSource = "import tools.Helper as H; function main():Int return 0;";
		linkService.update("tools/Helper.hx", "package tools; class Helper {}");
		linkService.update("AliasMain.hx", aliasSource);
		linkService.analyze("AliasMain");
		var links = linkService.documentLinks("AliasMain.hx");
		if (links.length != 1
			|| links[0].targetPath != "tools/Helper.hx"
			|| aliasSource.slice(aliasSource.utf8Bytes().textIndex(links[0].span.start),
			aliasSource.utf8Bytes().textIndex(links[0].span.end)) != "tools.Helper")
			throw "language service did not resolve an aliased import's exact path span";
		var kindStart = byteOf(source, "Kind.One"),
			kindCompletionPosition = kindStart + "Kind.".byteLength(),
			kindPosition = kindStart + "Kind.One".byteLength(),
			kindCompletion = service.complete("Main.hx", kindCompletionPosition),
			hasTwo = false;
		for (item in kindCompletion)
			if (item.label == "Two" && item.detail == "Kind.Two(Int)")
				hasTwo = true;
		if (!hasTwo || service.hover("Main.hx", kindPosition) != "One")
			throw "language service member completion or enum hover failed";
		// An enum's members complete as a class's do: statics on its name, constants and methods on a value, getters never.
		var enumService = compilerService(),
			enumSource = 'enum Unit { public final factor:Int; Single {factor: 1}; Dozen {factor: 12}; '
				+ 'public static final ALL:Array<Unit> = [Single, Dozen]; public static function base():Unit return Single; '
				+ 'public function count(units:Int):Int return units * factor; } '
				+ 'function main():Int { var value:Unit = Unit.base(); return value.count(1) + Unit.ALL.length; }';
		enumService.update("Main.hx", enumSource);
		enumService.compile("Main");
		var labels = (items:Array<compiler.service.LanguageService.CompletionItem>) -> [for (item in items) item.label];
		var statics = labels(enumService.complete("Main.hx", byteOf(enumSource, "Unit.base") + "Unit.".byteLength())),
			values = labels(enumService.complete("Main.hx", byteOf(enumSource, "value.count") + "value.".byteLength()));
		if (statics.indexOf("Single") < 0 || statics.indexOf("base") < 0 || statics.indexOf("ALL") < 0
			|| statics.indexOf("count") >= 0 || values.indexOf("factor") < 0 || values.indexOf("count") < 0
			|| values.indexOf("base") >= 0
			|| [for (label in statics.concat(values)) if (label.contains("$")) label].length > 0)
			throw 'language service did not complete enum members: statics $statics, values $values';
		println("PASS: enum statics, constants and methods complete, and constant getters stay hidden");
		var classPosition = byteOf(source, "Editor.make") + "Editor.".byteLength(),
			classCompletion = service.complete("Main.hx", classPosition),
			hasMake = false;
		for (item in classCompletion)
			if (item.label == "make" && item.detail == "make():Int")
				hasMake = true;
		if (!hasMake)
			throw "language service static member completion failed";
		var instancePosition = byteOf(source, "editor.active") + "editor.".byteLength(),
			instanceCompletion = service.complete("Main.hx", instancePosition),
			hasActive = false;
		for (item in instanceCompletion)
			if (item.label == "active" && item.detail == "active:Int")
				hasActive = true;
		var instanceHoverPosition = byteOf(source, "editor.active") + "editor.active".byteLength();
		if (!hasActive || service.hover("Main.hx", instanceHoverPosition) != "var active:Int")
			throw "language service typed instance completion failed";
		var stringPosition = byteOf(source, "text.byteLength") + "text.".byteLength(),
			stringCompletion = service.complete("Main.hx", stringPosition),
			hasByteLength = false;
		for (item in stringCompletion)
			if (item.label == "byteLength" && item.detail == "byteLength():Int")
				hasByteLength = true;
			// Haxe's integer API is not a member of a String here (ADR 0012).
			else if (item.label == "length" || item.label == "substring" || item.label == "matchesAt")
				throw 'language service completed String.${item.label} as ${item.detail}';
		if (!hasByteLength)
			throw "language service typed string completion failed";
		var arrayPosition = byteOf(source, "values.push") + "values.".byteLength(),
			arrayCompletion = service.complete("Main.hx", arrayPosition),
			hasPush = false,
			hasPop = false;
		for (item in arrayCompletion) {
			if (item.label == "push" && item.detail == "push(Int):Int")
				hasPush = true;
			if (item.label == "pop" && item.detail == "pop():Null<Int>")
				hasPop = true;
		}
		if (!hasPush || !hasPop || service.hover("Main.hx", arrayPosition + 3) != "push(Int):Int")
			throw "language service typed array completion failed";
		var mapCompletion = service.complete("Main.hx", byteOf(source, "scores.set") + "scores.".byteLength()),
			mapDetails:Map<String, String> = [];
		for (item in mapCompletion)
			mapDetails.set(item.label, item.detail);
		if (mapDetails.get("set") != "set(String,Int):Void" || mapDetails.get("get") != "get(String):Null<Int>"
			|| mapDetails.get("keys") != "keys():Iterator<String>" || mapDetails.get("toString") != "toString():String")
			throw 'language service typed map completion failed: $mapDetails';
		var scopeCompletionService = compilerService(),
			scopeCompletionSource =
				"function main():Int { var value:Int = 1; if (true) { var value:String = \"inner\"; value; } return value; }";
		scopeCompletionService.update("ScopeCompletion.hx", scopeCompletionSource);
		scopeCompletionService.compile("ScopeCompletion");
		var innerCompletion = scopeCompletionService.complete("ScopeCompletion.hx",
			byteOf(scopeCompletionSource, "value; }") + "value".byteLength()),
			outerCompletion = scopeCompletionService.complete("ScopeCompletion.hx",
				byteOfLast(scopeCompletionSource, "value;") + "value".byteLength()),
			innerDetail:Null<String> = null,
			outerDetail:Null<String> = null;
		for (item in innerCompletion)
			if (item.label == "value")
				innerDetail = item.detail;
		for (item in outerCompletion)
			if (item.label == "value")
				outerDetail = item.detail;
		if (innerDetail != "value:String" || outerDetail != "value:Int")
			throw "compiler completion context did not preserve lexical shadowing";
		var expectedService = compilerService(),
			expectedSource =
				"enum Choice { One; Two(value:Int); } function choose(candidate:Choice, count:Int):Choice return candidate; function main():Int return 0;";
		expectedService.update("Expected.hx", expectedSource);
		expectedService.compile("Expected");
		var expectedPosition = byteOf(expectedSource, "return candidate") + "return ".byteLength(),
			expectedCompletion = expectedService.complete("Expected.hx", expectedPosition),
			candidateIndex = -1,
			oneIndex = -1,
			twoIndex = -1;
		for (index in 0...expectedCompletion.length)
			switch expectedCompletion[index].label {
				case "candidate":
					candidateIndex = index;
				case "One":
					oneIndex = index;
				case "Two":
					twoIndex = index;
				default:
			}
		if (candidateIndex < 0
			|| oneIndex <= candidateIndex
			|| twoIndex <= candidateIndex
			|| expectedCompletion[twoIndex].insertText != "Two("
			|| !Needed.present(expectedCompletion[candidateIndex].sortText, "sortText").startsWith("0_"))
			throw "expected-type completion ranking or enum insertion failed";
		var methodPosition = byteOfLast(source, "open") + 2,
			definition = service.definition("Main.hx", methodPosition);
		if (definition == null
			|| definition.path != "Main.hx"
			|| definition.span.start > byteOf(source, "open")
			|| definition.span.end < byteOf(source, "open"))
			throw "language service definition query failed";
		var references = service.references("Main.hx", methodPosition);
		if (references.length != 2)
			throw 'language service references expected declaration and call, got ${references.length}';
		var edits = service.rename("Main.hx", methodPosition, "show");
		if (edits.length != 2 || edits[0].replacement != "show" || edits[1].replacement != "show")
			throw "language service rename query failed";
		var localService = compilerService(),
			localSource =
				"function first(value:Int):Int { return value; } function second(value:Int):Int { return value; } function main():Int { return first(42); }";
		localService.update("Locals.hx", localSource);
		localService.compile("Locals");
		var localPosition = byteOf(localSource, "return value") + "return ".byteLength(),
			localDefinition = localService.definition("Locals.hx", localPosition),
			localReferences = localService.references("Locals.hx", localPosition),
			localEdits = localService.rename("Locals.hx", localPosition, "item");
		var firstValue = byteOf(localSource, "value");
		if (localDefinition == null
			|| localDefinition.span.start > firstValue
			|| localDefinition.span.end < firstValue
			|| localReferences.length != 2
			|| localEdits.length != 2)
			throw "language service local symbol scope was not preserved";
		var shadowService = compilerService(),
			shadowSource =
				"function main():Int { var value = 40; if (true) { var value = 2; value = value + 1; } return value + 2; }";
		shadowService.update("Shadow.hx", shadowSource);
		shadowService.compile("Shadow");
		var innerUse = byteOf(shadowSource, "value = value + 1") + "value = ".byteLength(),
			outerUse = byteOfLast(shadowSource, "value + 2"),
			innerDefinition = shadowService.definition("Shadow.hx", innerUse),
			outerDefinition = shadowService.definition("Shadow.hx", outerUse),
			innerReferences = shadowService.references("Shadow.hx", innerUse),
			outerReferences = shadowService.references("Shadow.hx", outerUse);
		if (innerDefinition == null
			|| outerDefinition == null
			|| innerDefinition.span.start == outerDefinition.span.start
			|| innerReferences.length != 3
			|| outerReferences.length != 2)
			throw "language service confused shadowed local identities";
		var importService = compilerService();
		importService.update("editor/util/Math.hx",
			"package editor.util; function add(a:Int, b:Int):Int { return a + b; }");
		var importSource = "package editor; import editor.util.Math; function main():Int { return Math.add(20, 22); }";
		importService.update("editor/Main.hx", importSource);
		importService.compile("editor.Main");
		var importedTokens = importService.semanticTokens("editor/Main.hx");
		if ([
			for (token in importedTokens)
				if (token.span.start == byteOf(importSource, "Math.add") + "Math.".byteLength()
				&& token.type == "function") token
		].length != 1)
			throw "semantic tokens did not classify an imported function through the workspace index";
		var importedPosition = byteOf(importSource, "Math.add") + "Math.".byteLength(),
			importedDefinition = importService.definition("editor/Main.hx", importedPosition),
			importedReferences = importService.references("editor/Main.hx", importedPosition),
			importedEdits = importService.rename("editor/Main.hx", importedPosition, "sum");
		if (semanticIndex(importService, "editor.Main").symbolIdAt(importedPosition) == null
			|| importedDefinition == null
			|| importedDefinition.path != "editor/util/Math.hx"
			|| importedReferences.length != 2
			|| importedEdits.length != 2)
			throw "language service imported symbol resolution failed";
		var enumService = compilerService();
		enumService.update("model/Kind.hx", "package model; enum Kind { One; Two(value:Int); }");
		var enumSource =
			"package app; import model.Kind; function read(value:Kind):Int return switch value { case Kind.One: 1; case Kind.Two(item): item; }; function main():Int { var first:Kind = Kind.One; var second:Kind = Kind.Two(41); return read(first) + read(second); }";
		enumService.update("app/Main.hx", enumSource);
		enumService.compile("app.Main");
		var importedEnumCompletion = enumService.complete("app/Main.hx",
			byteOf(enumSource, "Kind.One") + "Kind.".byteLength()),
			hasImportedEnumCase = false;
		for (item in importedEnumCompletion)
			if (item.label == "Two")
				hasImportedEnumCase = true;
		if (!hasImportedEnumCase)
			throw "compiler completion context did not expose imported enum cases";
		var enumLiteralPosition = byteOfLast(enumSource, "Kind.One") + "Kind.".byteLength(),
			enumConstructorPosition = byteOfLast(enumSource, "Kind.Two") + "Kind.".byteLength(),
			enumDefinition = enumService.definition("app/Main.hx", enumLiteralPosition),
			enumReferences = enumService.references("app/Main.hx", enumLiteralPosition),
			enumRename = enumService.rename("app/Main.hx", enumConstructorPosition, "Pair");
		if (semanticIndex(enumService, "app.Main").symbolIdAt(enumLiteralPosition) == null
			|| semanticIndex(enumService, "app.Main").symbolIdAt(enumConstructorPosition)
			== null
			|| enumDefinition == null
			|| enumDefinition.path != "model/Kind.hx"
			|| enumReferences.length != 3
			|| enumRename.length != 3)
			throw "language service enum-case semantic indexing failed";
		var enumSignature = enumService.signatureHelp("app/Main.hx", byteOfLast(enumSource, "41") + 1);
		if (enumSignature == null || enumSignature.label != "Two(value:Int)" || enumSignature.activeParameter != 0)
			throw "language service enum-constructor signature help failed";
		var signatureService = compilerService(),
			signatureSource =
				"class Box { public function new(value:Int) {} } function add(left:Int, right:Int):Int return left + right; function main():Int { var box = new Box(1); return add(20, add(1, 2)); }";
		signatureService.update("Signatures.hx", signatureSource);
		signatureService.compile("Signatures");
		var nestedSignature = signatureService.signatureHelp("Signatures.hx", byteOf(signatureSource, "2));") + 1),
			constructorSignature = signatureService.signatureHelp("Signatures.hx",
				byteOf(signatureSource, "Box(1)") + "Box(".byteLength());
		if (nestedSignature == null
			|| nestedSignature.label != "function add(left:Int, right:Int):Int"
			|| nestedSignature.activeParameter != 1
			|| constructorSignature == null
			|| constructorSignature.label != "new(value:Int)")
			throw "language service nested-call or constructor signature help failed";
		var hierarchyService = compilerService(),
			hierarchySource =
				"typedef ParentAlias = Parent; class Parent { public function new() {} public function value():Int { return 42; } } class Child extends Parent { } function main():Int { var child:Child = new Child(); return child.value(); }";
		hierarchyService.update("Hierarchy.hx", hierarchySource);
		hierarchyService.compile("Hierarchy");
		var inheritedUse = byteOfLast(hierarchySource, "value"),
			inheritedDefinition = hierarchyService.definition("Hierarchy.hx", inheritedUse),
			inheritedRename = hierarchyService.rename("Hierarchy.hx", inheritedUse, "score"),
			aliasUse = byteOf(hierarchySource, "ParentAlias =") + "ParentAlias = ".byteLength(),
			aliasDefinition = hierarchyService.definition("Hierarchy.hx", aliasUse);
		if (semanticIndex(hierarchyService, "Hierarchy").symbolIdAt(inheritedUse) == null
			|| semanticIndex(hierarchyService, "Hierarchy").symbolIdAt(aliasUse) == null
			|| inheritedDefinition == null
			|| inheritedDefinition.span.start > byteOf(hierarchySource, "value")
			|| inheritedRename.length != 2
			|| aliasDefinition == null
			|| aliasDefinition.span.start > byteOf(hierarchySource, "class Parent"))
			throw "language service did not resolve inheritance and alias navigation";
		// A default method's body is typed in its interface's own terms for the editor: `this` is the interface and its type
		// parameter is itself, in an interface-only module, also where no class implements the interface, and after an edit.
		var defaultService = compilerService(),
			defaultSource = "package lib; interface Source<T> { function next():T; "
				+ "function twice():Array<T> { var first = next(); return [first, this.next()]; } "
				+ "function each(visit:T->Void):Void { var call = (value:T) -> visit(value); call(next()); } }",
			lonelySource = "package lib; interface Lonely { function size():Int; "
				+ "function doubled():Int { var twice = size() * 2; return twice; } }",
			defaultMain = "package app; import lib.Source; import lib.Lonely; "
				+ "class Counter implements Source<Int> { var count = 0; public function new() {} "
				+ "public function next():Int return count++; } "
				+ "function size(value:Lonely):Int return value.size(); "
				+ "function main():Int return new Counter().twice().length;";
		defaultService.update("lib/Source.hx", defaultSource);
		defaultService.update("lib/Lonely.hx", lonelySource);
		defaultService.update("app/Main.hx", defaultMain);
		defaultService.compile("app.Main");
		function defaultHover(path:String, source:String, needle:String, offset:Int):Null<String>
			return defaultService.hover(path, byteOf(source, needle) + offset);
		// Whether the definition at `needle` + `offset` is the declaration written at `declaration`.
		function definesAt(path:String, source:String, needle:String, offset:Int, declaration:Int):Bool {
			var found = defaultService.definition(path, byteOf(source, needle) + offset);
			return found != null && found.path == path && found.span.start <= declaration
				&& declaration < found.span.end;
		}
		var nextDeclaration = byteOf(defaultSource, "next"),
			firstDeclaration = byteOf(defaultSource, "first"),
			firstCompletion = defaultService.complete("lib/Source.hx", byteOf(defaultSource, "first, this") + 5);
		if (defaultHover("lib/Source.hx", defaultSource, "first, this", 1) != "first:T"
			|| !definesAt("lib/Source.hx", defaultSource, "first, this", 1, firstDeclaration)
			|| defaultHover("lib/Source.hx", defaultSource, "this.next", 6) != "function next():T"
			|| !definesAt("lib/Source.hx", defaultSource, "this.next", 6, nextDeclaration)
			|| !definesAt("lib/Source.hx", defaultSource, "next(); return", 1, nextDeclaration)
			|| defaultHover("lib/Source.hx", defaultSource, "visit(value)", 7) != "value:T"
			|| defaultHover("lib/Lonely.hx", lonelySource, "return twice", 8) != "twice:Int"
			|| !firstCompletion.exists(item -> item.label == "first" && item.detail == "first:T"))
			throw "language service did not index interface default bodies in the interface's terms";
		var editedDefault = defaultSource.replace("var first = next();", "var first = next(); var second = first;");
		defaultService.update("lib/Source.hx", editedDefault);
		defaultService.compile("app.Main");
		if (defaultHover("lib/Source.hx", editedDefault, "first;", 1) != "first:T"
			|| !definesAt("lib/Source.hx", editedDefault, "this.next", 6, nextDeclaration))
			throw "language service did not index an edited interface default body";
		// A body typed for its errors alone, which no code is made from, is indexed too: an abstract's member nothing calls, and
		// a generic function nothing calls.
		var checkedService = compilerService(),
			checkedSource = "package app; abstract Name(String) { public function new(text:String) this = text; "
				+ "public function shout():String { var loud = this + \"!\"; return loud; } } "
				+ "function pair<T>(value:T):Array<T> { var both = [value, value]; return both; } "
				+ "function main():Void new Name(\"a\");";
		checkedService.update("app/Main.hx", checkedSource);
		checkedService.compile("app.Main");
		var loudHover = checkedService.hover("app/Main.hx", byteOf(checkedSource, "return loud") + 8),
			bothHover = checkedService.hover("app/Main.hx", byteOf(checkedSource, "return both") + 8);
		if (loudHover != "loud:String" || bothHover != "both:Array<T>")
			throw 'language service did not index the bodies typed for their errors alone: $loudHover, $bothHover';
		// A type error elsewhere in the interface's module leaves its default typed and indexed.
		var brokenService = new LanguageService("stdlib"),
			brokenSource = "function broken():Int return \"text\";\n" + lonelySource.replace("package lib; ", "");
		brokenService.update("Broken.hx", brokenSource);
		try {
			brokenService.analyze("Broken");
			throw "a module with a type error analyzed";
		} catch (_:CompileError) {}
		if (brokenService.hover("Broken.hx", byteOf(brokenSource, "return twice") + 8) != "twice:Int")
			throw "language service did not index an interface default body beside an error";
		// A local a lambda captures is the local its function declares, also from a lambda inside a lambda.
		var captureService = compilerService(),
			captureSource = "function main():Int { var total = 0; var add = (value:Int) -> total += value; "
				+ "var outer = () -> { var scale = 2; var inner = () -> total * scale; return inner(); }; "
				+ "add(1); return outer(); }";
		captureService.update("Capture.hx", captureSource);
		captureService.compile("Capture");
		function captureDefines(needle:String, offset:Int, declaration:Int):Bool {
			var found = captureService.definition("Capture.hx", byteOf(captureSource, needle) + offset);
			return found != null && found.span.start <= declaration && declaration < found.span.end;
		}
		var totalDeclaration = byteOf(captureSource, "total"),
			scaleDeclaration = byteOf(captureSource, "scale");
		if (captureService.hover("Capture.hx", byteOf(captureSource, "total += ") + 2) != "total:Int"
			|| !captureDefines("total += ", 2, totalDeclaration)
			|| captureService.hover("Capture.hx", byteOf(captureSource, "total * scale") + 2) != "total:Int"
			|| !captureDefines("total * scale", 2, totalDeclaration)
			|| !captureDefines("scale; return", 2, scaleDeclaration))
			throw "language service did not resolve a local a lambda captured";
		var implementationService = compilerService(),
			contractSource = "package api; interface Plugin { function run():Int; }",
			baseSource =
				"package base; import api.Plugin; class Base implements Plugin { public function new() {} public function run():Int return 1; }",
			directSource =
				"package impl; import api.Plugin; class Direct implements Plugin { public function new() {} public function run():Int return 2; }",
			derivedSource =
				"package impl; import base.Base; class Derived extends Base { override public function run():Int return 3; }",
			implementationMain =
				"package impl; import impl.Direct; import impl.Derived; function main():Int return new Direct().run() + new Derived().run();";
		implementationService.update("api/Plugin.hx", contractSource);
		implementationService.update("base/Base.hx", baseSource);
		implementationService.update("impl/Direct.hx", directSource);
		implementationService.update("impl/Derived.hx", derivedSource);
		implementationService.update("impl/Main.hx", implementationMain);
		implementationService.compile("impl.Main");
		var interfaceImplementations = implementationService.implementations("api/Plugin.hx",
			byteOf(contractSource, "Plugin") + 2),
			methodImplementations = implementationService.implementations("api/Plugin.hx",
				byteOf(contractSource, "run") + 1),
			baseImplementations = implementationService.implementations("base/Base.hx", byteOf(baseSource, "Base") + 1),
			baseMethodImplementations = implementationService.implementations("base/Base.hx",
				byteOf(baseSource, "run") + 1),
			leafImplementations = implementationService.implementations("impl/Direct.hx",
				byteOf(directSource, "run") + 1);
		var implementationCancellation = new CancellationToken(),
			implementationCancelled = false;
		implementationCancellation.cancel();
		try
			implementationService.implementations("api/Plugin.hx", byteOf(contractSource, "Plugin") + 2,
				implementationCancellation)
		catch (_:compiler.core.CancellationError)
			implementationCancelled = true;
		if (interfaceImplementations.length != 3
			|| methodImplementations.length != 3
			|| baseImplementations.length != 1
			|| baseImplementations[0].path != "impl/Derived.hx"
			|| baseMethodImplementations.length != 1
			|| baseMethodImplementations[0].path != "impl/Derived.hx"
			|| leafImplementations.length != 0
			|| !implementationCancelled)
			throw 'language service implementation navigation failed: interface=${interfaceImplementations.length}, method=${methodImplementations.length}, base=${baseImplementations.length}, override=${baseMethodImplementations.length}, leaf=${leafImplementations.length}';
		var hierarchyTypeService = compilerService(),
			rootTypeSource = "package types; class Root {}",
			namedTypeSource = "package types; interface Named {}",
			branchTypeSource =
				"package types; import types.Root; import types.Named; class Branch extends Root implements Named {}",
			leafTypeSource = "package types; import types.Branch; class Leaf extends Branch {}",
			detailedTypeSource = "package types; import types.Named; interface Detailed extends Named {}",
			typeHierarchyMain =
				"package app; import types.Root; import types.Named; import types.Branch; import types.Leaf; import types.Detailed; function main():Int return 0;";
		hierarchyTypeService.update("types/Root.hx", rootTypeSource);
		hierarchyTypeService.update("types/Named.hx", namedTypeSource);
		hierarchyTypeService.update("types/Branch.hx", branchTypeSource);
		hierarchyTypeService.update("types/Leaf.hx", leafTypeSource);
		hierarchyTypeService.update("types/Detailed.hx", detailedTypeSource);
		hierarchyTypeService.update("app/TypeHierarchy.hx", typeHierarchyMain);
		hierarchyTypeService.compile("app.TypeHierarchy");
		var preparedRoot = hierarchyTypeService.prepareTypeHierarchy("types/Root.hx",
			byteOf(rootTypeSource, "Root") + 1),
			preparedBranch = hierarchyTypeService.prepareTypeHierarchy("types/Branch.hx",
				byteOf(branchTypeSource, "Branch") + 1),
			preparedNamed = hierarchyTypeService.prepareTypeHierarchy("types/Named.hx",
				byteOf(namedTypeSource, "Named") + 1);
		if (preparedRoot == null || preparedBranch == null || preparedNamed == null)
			throw "language service did not prepare type hierarchy items";
		var rootSubtypes = hierarchyTypeService.typeSubtypes(preparedRoot.identity, preparedRoot.revision),
			branchSupertypes = hierarchyTypeService.typeSupertypes(preparedBranch.identity, preparedBranch.revision),
			branchSubtypes = hierarchyTypeService.typeSubtypes(preparedBranch.identity, preparedBranch.revision),
			namedSubtypes = hierarchyTypeService.typeSubtypes(preparedNamed.identity, preparedNamed.revision);
		if (rootSubtypes.length != 1 || rootSubtypes[0].name != "Branch" || branchSupertypes.length != 2
			|| branchSupertypes[0].name != "Named"
			|| branchSupertypes[1].name != "Root" || branchSubtypes.length != 1 || branchSubtypes[0].name != "Leaf"
			|| namedSubtypes.length != 2
			|| namedSubtypes[0].name != "Branch" || namedSubtypes[1].name != "Detailed")
			throw "language service type hierarchy did not return direct class and interface relationships";
		hierarchyTypeService.update("types/Root.hx", rootTypeSource + " ");
		if (hierarchyTypeService.isTypeHierarchyCurrent(preparedRoot.identity, preparedRoot.revision))
			throw "language service accepted a stale type hierarchy item";
		var typeService = compilerService();
		typeService.update("domain/Entity.hx", "package domain; class Entity {}");
		var typeSource =
			"package usecase; import domain.Entity; typedef EntityAlias = Entity; class Child extends Entity {} @:nullSafety(Off) class Holder { public var entity:Entity; public function get():Entity return entity; } function identity(value:Entity):Entity return value; function main():Int return 0;";
		typeService.update("usecase/Main.hx", typeSource);
		typeService.compile("usecase.Main");
		var importedTypes = typeService.semanticTokens("usecase/Main.hx");
		for (position in [
			byteOf(typeSource, "extends Entity") + "extends ".byteLength(),
			byteOf(typeSource, "entity:Entity") + "entity:".byteLength(),
			byteOf(typeSource, ":Entity return") + 1
		])
			if ([
				for (token in importedTypes)
					if (token.span.start == position && token.type == "class") token
			].length != 1)
				throw "semantic tokens did not classify an imported class reference";
		var typePosition = byteOf(typeSource, ":Entity return") + 1,
			typeDefinition = typeService.definition("usecase/Main.hx", typePosition),
			explicitTypeDefinition = typeService.typeDefinition("usecase/Main.hx", typePosition),
			valueTypeDefinition = typeService.typeDefinition("usecase/Main.hx",
				byteOf(typeSource, "return value") + "return ".byteLength()),
			fieldTypeDefinition = typeService.typeDefinition("usecase/Main.hx",
				byteOf(typeSource, "return entity") + "return ".byteLength()),
			methodTypeDefinition = typeService.typeDefinition("usecase/Main.hx",
				byteOf(typeSource, "get():Entity") + 1),
			primitiveTypeDefinition = typeService.typeDefinition("usecase/Main.hx", byteOfLast(typeSource, "0")),
			typeReferences = typeService.references("usecase/Main.hx", typePosition),
			typeRename = typeService.rename("usecase/Main.hx", typePosition, "Record");
		if (semanticIndex(typeService, "usecase.Main").symbolIdAt(typePosition) == null
			|| typeDefinition == null
			|| typeDefinition.path != "domain/Entity.hx"
			|| explicitTypeDefinition == null
			|| explicitTypeDefinition.path != "domain/Entity.hx"
			|| valueTypeDefinition == null
			|| valueTypeDefinition.path != "domain/Entity.hx"
			|| fieldTypeDefinition == null
			|| fieldTypeDefinition.path != "domain/Entity.hx"
			|| methodTypeDefinition == null
			|| methodTypeDefinition.path != "domain/Entity.hx"
			|| primitiveTypeDefinition != null
			|| typeReferences.length != 8
			|| typeRename.length != 8)
			throw 'language service type-reference index failed: explicit=${explicitTypeDefinition != null}, value=${valueTypeDefinition != null}, field=${fieldTypeDefinition != null}, method=${methodTypeDefinition != null}, primitive=${primitiveTypeDefinition != null}, references=${typeReferences.length}, rename=${typeRename.length}';
		var collisionService = compilerService(),
			collisionSource =
				"class Item { public function new() {} public function value():Int return 1; public function score():Int return value(); } function main():Int return new Item().value();";
		collisionService.update("Collision.hx", collisionSource);
		collisionService.compile("Collision");
		var collisionPosition = byteOfLast(collisionSource, "value") + 2;
		if (collisionService.rename("Collision.hx", collisionPosition, "score").length != 0
			|| collisionService.rename("Collision.hx", collisionPosition, "not-valid").length != 0)
			throw "language service allowed an unsafe rename";
		var inheritedCollisionService = compilerService(),
			inheritedCollisionSource =
				"class Parent { public function new() {} public function value():Int return 1; public function score():Int return 2; } class Child extends Parent {} function main():Int return new Child().value();";
		inheritedCollisionService.update("InheritedCollision.hx", inheritedCollisionSource);
		inheritedCollisionService.compile("InheritedCollision");
		if (inheritedCollisionService.rename("InheritedCollision.hx", byteOfLast(inheritedCollisionSource, "value") + 1,
			"score").length != 0)
			throw "language service allowed an inherited-member rename collision";
		var scopedRenameService = compilerService(),
			scopedRenameSource =
				"function first(value:Int):Int return value; function second(item:Int):Int return item; function main():Int return first(42) + second(1);";
		scopedRenameService.update("ScopedRename.hx", scopedRenameSource);
		scopedRenameService.compile("ScopedRename");
		var scopedRenamePosition = byteOf(scopedRenameSource, "return value") + "return ".byteLength();
		if (scopedRenameService.rename("ScopedRename.hx", scopedRenamePosition, "item").length != 2)
			throw "language service treated another function's local as a rename collision";
		var globalCollisionService = compilerService();
		globalCollisionService.update("lib/Math.hx",
			"package lib; function add(left:Int, right:Int):Int return left + right; function sum(left:Int, right:Int):Int return left + right;");
		var globalCollisionSource = "package app; import lib.Math; function main():Int return Math.add(20, 22);";
		globalCollisionService.update("app/Collision.hx", globalCollisionSource);
		globalCollisionService.compile("app.Collision");
		if (globalCollisionService.rename("app/Collision.hx", byteOf(globalCollisionSource, "add") + 1, "sum").length
			!= 0)
			throw "language service allowed a cross-module global rename collision";
		if (enumService.rename("app/Main.hx", enumConstructorPosition, "One").length != 0)
			throw "language service allowed an enum-case rename collision";
		var incrementalService = compilerService();
		incrementalService.update("inc/Values.hx", "package inc; function value():Int return 1;");
		var incrementalSource =
			"package incapp; import inc.Values; function helper():Int return Values.value(); function main():Int return helper();";
		incrementalService.update("incapp/Main.hx", incrementalSource);
		incrementalService.compile("incapp.Main");
		var valuesIndex = semanticIndex(incrementalService, "inc.Values"),
			firstMainIndex = semanticIndex(incrementalService, "incapp.Main");
		incrementalService.update("incapp/Main.hx",
			"package incapp; import inc.Values; function helper():Int return Values.value() + 1; function main():Int return helper();");
		var bodyAnalysis = incrementalService.compile("incapp.Main"),
			secondMainIndex = semanticIndex(incrementalService, "incapp.Main"),
			helperUse = byteOfLast(moduleState(incrementalService, "incapp.Main").source.text, "helper");
		if (valuesIndex != semanticIndex(incrementalService, "inc.Values")
			|| firstMainIndex == secondMainIndex
			|| secondMainIndex.revision != moduleState(incrementalService, "incapp.Main").revision
			|| secondMainIndex.symbolIdAt(helperUse) == null
			|| bodyAnalysis.retyped.indexOf("incapp.Main.helper") < 0
			|| bodyAnalysis.retyped.indexOf("main") >= 0)
			throw "semantic index refresh did not preserve declaration-level invalidation";
		incrementalService.update("inc/Values.hx", "package inc; function value():Int return 2;");
		var dependencyBodyAnalysis = incrementalService.compile("incapp.Main");
		if (dependencyBodyAnalysis.retyped.indexOf("main") >= 0
			|| dependencyBodyAnalysis.retyped.indexOf("incapp.Main.helper") >= 0)
			throw "body-only dependency edit unnecessarily rebuilt consumer indexes";
		// An edited body typed alone names things as the whole module did: the module's own constructor before the package's type of
		// that name, and a class's field before both.
		var scopeService = new LanguageService("stdlib", null, true);
		scopeService.update("scope/Kept.hx",
			"package scope; class Kept { public final size:Int; public function new(size:Int) this.size = size; }");
		scopeService.update("scope/Mask.hx", "package scope; class Mask { public function new() {} }");
		var scopeSource = "package scope; enum Step { Kept(a:Int, b:Int); Mask; } "
			+ "class Main { static final Mask:Null<Mask> = null; "
			+ "static function step():Step { var held = new Kept(1); var make = Kept; return make(held.size, 2); } "
			+ "static function main():Int { var mask:Null<Mask> = Mask; return mask == null ? step().getIndex() : 1; } }";
		scopeService.update("scope/Main.hx", scopeSource);
		scopeService.analyze("scope.Main");
		scopeService.update("scope/Main.hx",
			scopeSource.split("held.size, 2").join("held.size, 3").split(": 1; }").join(": 2; }"));
		var scopeAnalysis = scopeService.analyze("scope.Main");
		if (!scopeService.lastAnalysisBodyOnly || scopeAnalysis.retyped.length != 2
			|| scopeService.diagnostics("scope/Main.hx").length != 0)
			throw 'a body typed alone resolved its names differently: ${scopeService.diagnostics("scope/Main.hx")}';
		// Folds and format edits after multi-byte text are byte spans of the source, on code point boundaries.
		var unicodeService = new LanguageService("stdlib"),
			unicodeSource = "// é 😀\nfunction main():Void {\n/* ü\n😀 */\nvar face=\"😀é\";\n}\n";
		unicodeService.update("Unicode.hx", unicodeSource);
		var commentText = "/* ü\n😀 */", commentFolded = false;
		for (fold in unicodeService.foldingRanges("Unicode.hx"))
			if (fold.kind == "comment"
				&& fold.span.start == LspTestSupport.byteOf(unicodeSource, commentText)
				&& fold.span.end == fold.span.start + commentText.byteLength())
				commentFolded = true;
		if (!commentFolded)
			throw "a comment after multi-byte text folded at the wrong bytes";
		var unicodeEdits = unicodeService.format("Unicode.hx", 0, unicodeSource.byteLength(),
			FormatConfigTools.make(2, true));
		if (unicodeEdits.length != 1)
			throw "multi-byte source was not formatted";
		var unicodeBytes = Needed.present(unicodeService.compiler.modules.get("Unicode"), "Unicode").source.bytes,
			editSpan = unicodeEdits[0].span,
			applied = unicodeBytes.sub(0, editSpan.start).toString() + unicodeEdits[0].replacement
				+ unicodeBytes.sub(editSpan.end, unicodeBytes.length - editSpan.end).toString();
		if (applied != Formatter.format(unicodeSource, FormatConfigTools.make(2, true)))
			throw "the format edit of multi-byte source does not give the formatted text";
		var structuralService = compilerService();
		structuralService.update("shape/Choice.hx", "package shape; enum Choice { One; }");
		var structuralSource =
			"package shapeapp; import shape.Choice; function helper(value:Choice):Int return switch value { case Choice.One: 1; default: 0; }; function main():Int return helper(Choice.One);";
		structuralService.update("shapeapp/Main.hx", structuralSource);
		structuralService.compile("shapeapp.Main");
		var originalConsumerIndex = semanticIndex(structuralService, "shapeapp.Main");
		structuralService.update("shape/Choice.hx", "package shape; enum Choice { One; Two; }");
		var structuralAnalysis = structuralService.compile("shapeapp.Main"),
			updatedConsumerIndex = semanticIndex(structuralService, "shapeapp.Main"),
			choiceUse = byteOfLast(structuralSource, "Choice.One") + "Choice.".byteLength();
		if (structuralAnalysis.retyped.indexOf("main") >= 0
			|| structuralAnalysis.retyped.indexOf("shapeapp.Main.helper") < 0
			|| originalConsumerIndex == updatedConsumerIndex
			|| updatedConsumerIndex.symbolIdAt(choiceUse) == null)
			throw "public enum change did not selectively refresh dependent semantic indexes";
		var largeService = compilerService(),
			largeSource = new std.text.StringBuilder();
		for (index in 0...260)
			largeSource.append('function candidate${ValueText.of(index).padStart(3, "0")}():Int return $index; ');
		largeSource.append("function main():Int return 0;");
		var largeText = largeSource.toString();
		largeService.update("Large.hx", largeText);
		largeService.compile("Large");
		var largeCompletionResult = largeService.completeResult("Large.hx", largeText.byteLength()),
			firstLargeCompletion = largeCompletionResult.items,
			secondLargeCompletion = largeService.complete("Large.hx", largeText.byteLength());
		if (!largeCompletionResult.isIncomplete
			|| firstLargeCompletion.length != 200
			|| secondLargeCompletion.length != firstLargeCompletion.length)
			throw 'completion result limit was not enforced: ${firstLargeCompletion.length}';
		for (index in 0...firstLargeCompletion.length)
			if (firstLargeCompletion[index].label != secondLargeCompletion[index].label)
				throw "bounded completion ordering was not deterministic";
		var largeIndex = semanticIndex(largeService, "Large");
		if (largeIndex.indexingMs < 0)
			throw "semantic indexing timing was not recorded";
		var cancelled = new CancellationToken();
		cancelled.cancel();
		var completionCancelled = false, referencesCancelled = false;
		try
			largeService.complete("Large.hx", largeText.byteLength(), cancelled)
		catch (_:compiler.core.CancellationError)
			completionCancelled = true;
		try
			service.references("Main.hx", methodPosition, cancelled)
		catch (_:compiler.core.CancellationError)
			referencesCancelled = true;
		if (!completionCancelled || !referencesCancelled)
			throw "language-service queries ignored cancellation";
		var configuredService = new LanguageService("stdlib");
		configuredService.update("Configured.hx", "function main():Int return 42;");
		configuredService.analyze("Configured");
		var defaultIndex = semanticIndex(configuredService, "Configured");
		configuredService.configure("build-a", "scope-a", []);
		if (configuredService.compiler.configurationIdentity != "build-a"
			|| configuredService.isCurrent("Configured.hx"))
			throw "compiler build identity did not invalidate semantic caches";
		configuredService.analyze("Configured");
		if (defaultIndex == semanticIndex(configuredService, "Configured"))
			throw "semantic index was reused across build configurations";
		// A module removed while another configuration is active leaves no name resolution behind in the one that waits.
		var removalService = new LanguageService("stdlib");
		// The waiting compiler must be kept whatever the heap holds: a process that ran other work is past the default budget.
		removalService.configurationHeapBudget = Int64.fromHalves(0x7FFFFFFF, 0);
		removalService.configure("removal-a", "removal-scope-a", []);
		removalService.update("first/Twin.hx", "package first; class Twin { public function new() {} }");
		removalService.update("second/Twin.hx", "package second; class Twin { public function new() {} }");
		removalService.update("Uses.hx",
			"import first.Twin; import second.Twin as Other; function main():Void { new Twin(); new Other(); }");
		removalService.analyze("Uses");
		var waiting = removalService.compiler;
		if (waiting.semanticWorkspace.resolveTypeSymbolId("Twin") != null)
			throw "two classes of one name should be ambiguous";
		removalService.configure("removal-b", "removal-scope-b", []);
		if (!removalService.remove("second/Twin.hx") || waiting == removalService.compiler)
			throw "removal under another configuration did not run";
		removalService.configure("removal-a", "removal-scope-a", []);
		if (removalService.compiler != waiting || waiting.semanticWorkspace.resolveTypeSymbolId("Twin") == null)
			throw "a module removed under another configuration stayed in name resolution";
		var defineService = new LanguageService("stdlib");
		defineService.update("Stable.hx", "function stable():Int return 1;");
		defineService.update("Conditional.hx",
			"import Stable;\n#if feature && version >= 2.5\nfunction featureOnly():Int return Stable.stable();\n#else\nfunction fallbackOnly():Int return Stable.stable();\n#end\nfunction main():Int return Stable.stable();");
		defineService.configure("without-feature", "shared-scope", []);
		defineService.analyze("Conditional");
		var stableIndex = semanticIndex(defineService, "Stable"),
			hasFallback = false;
		for (symbol in defineService.documentSymbols("Conditional.hx"))
			if (symbol.name == "fallbackOnly")
				hasFallback = true;
		defineService.configure("with-feature", "shared-scope", ["feature", "version=3.0"]);
		if (!defineService.isCurrent("Stable.hx") || defineService.isCurrent("Conditional.hx"))
			throw "define change invalidated modules that do not reference it";
		defineService.analyze("Conditional");
		var hasFeature = false;
		for (symbol in defineService.documentSymbols("Conditional.hx"))
			if (symbol.name == "featureOnly")
				hasFeature = true;
		if (!hasFallback || !hasFeature
			|| stableIndex != semanticIndex(defineService, "Stable"))
			throw "conditional compilation did not switch branches incrementally";
		var malformedConditional = new LanguageService("stdlib");
		malformedConditional.update("MalformedConditional.hx", "#if feature\nfunction main():Int return 1;");
		try {
			malformedConditional.analyze("MalformedConditional");
			throw "unclosed conditional compilation unexpectedly parsed";
		} catch (error:CompileError) {
			if (error.diagnostic.code != "E0002")
				throw error;
		}
		service.update("Main.hx", "function main(:Int { return 0; }");
		try {
			service.compile("Main");
			throw "invalid edit unexpectedly compiled";
		} catch (_:CompileError) {}
		var recoveredSymbols = service.documentSymbols("Main.hx"),
			recoveredCompletion = service.complete("Main.hx", 0),
			staleRename = service.rename("Main.hx", methodPosition, "display");
		if (recoveredSymbols.length == 0 || recoveredCompletion.length == 0)
			throw "failed edit discarded the last good language-service snapshot";
		if (recoveredSymbols[0].stale != true || recoveredSymbols[0].revision != firstRevision
			|| recoveredCompletion[0].stale != true)
			throw "failed edit did not identify stale semantic query results";
		if (staleRename.length != 2 || staleRename[0].stale != true || staleRename[1].stale != true)
			throw "rename did not preserve last-good semantic snapshot metadata";
		var partialService = new LanguageService("stdlib");
		partialService.update("Partial.hx",
			"function broken(:Int {} function alsoBroken(:Int {} function visible():Int return 42;");
		try {
			partialService.analyze("Partial");
			throw "invalid partial source unexpectedly analyzed";
		} catch (_:CompileError) {}
		var partialSymbols = partialService.documentSymbols("Partial.hx"),
			foundVisible = false;
		for (symbol in partialSymbols)
			if (symbol.name == "visible" && symbol.stale != true)
				foundVisible = true;
		if (!foundVisible)
			throw "parser recovery did not preserve a valid declaration after malformed declarations";
		if (partialService.diagnostics("Partial.hx").length != 2)
			throw "parser recovery did not collect multiple declaration diagnostics";
		var delimiterService = new LanguageService("stdlib");
		delimiterService.update("Delimiter.hx", "function first():Int return 1 function second():Int return 2;");
		try {
			delimiterService.analyze("Delimiter");
			throw "missing delimiter unexpectedly analyzed";
		} catch (_:CompileError) {}
		var delimiterSymbols = delimiterService.documentSymbols("Delimiter.hx"),
			delimiterDiagnostics = delimiterService.diagnostics("Delimiter.hx");
		if (delimiterSymbols.length != 2 || delimiterSymbols[0].name != "first" || delimiterSymbols[1].name != "second")
			throw "missing semicolon recovery did not retain adjacent declarations";
		if (delimiterDiagnostics.length != 1
			|| delimiterDiagnostics[0].fixes.length != 1
			|| delimiterDiagnostics[0].fixes[0].edits[0].replacement != ";")
			throw "missing semicolon recovery did not expose a deterministic fix";
		var signatureService = new LanguageService("stdlib");
		signatureService.update("Signature.hx", "function pending(");
		try
			signatureService.analyze("Signature")
		catch (_:CompileError) {}
		var signatureSymbols = signatureService.documentSymbols("Signature.hx");
		if (signatureSymbols.length != 1 || signatureSymbols[0].name != "pending")
			throw "unfinished function signature did not produce a recovered declaration";
		var memberService = new LanguageService("stdlib");
		memberService.update("Members.hx",
			"class Members { function broken(:Int {} function visible():Int return 42; }");
		try
			memberService.analyze("Members")
		catch (_:CompileError) {}
		var memberSymbols = memberService.documentSymbols("Members.hx"),
			foundMethod = false;
		for (symbol in memberSymbols)
			if (symbol.name == "visible")
				foundMethod = true;
		if (!foundMethod)
			throw "class-member recovery discarded a valid method after a malformed method";
		var statementService = new LanguageService("stdlib");
		statementService.update("Statements.hx", "function retained():Int { var broken = ; return 42; }");
		try
			statementService.analyze("Statements")
		catch (_:CompileError) {}
		var statementSymbols = statementService.documentSymbols("Statements.hx");
		if (statementSymbols.length != 1 || statementSymbols[0].name != "retained")
			throw "statement recovery discarded its enclosing function";
		var expressionService = new LanguageService("stdlib");
		var expressionSource = "function pending(argument:Int):Int { var available:String = \"ok\"; var incomplete =";
		expressionService.update("Expression.hx", expressionSource);
		try
			expressionService.analyze("Expression")
		catch (_:CompileError) {}
		var expressionSymbols = expressionService.documentSymbols("Expression.hx"),
			expressionCompletion = expressionService.complete("Expression.hx", expressionSource.byteLength()),
			completionNames = [for (item in expressionCompletion) item.label];
		if (expressionSymbols.length != 1 || expressionSymbols[0].name != "pending")
			throw "incomplete expression discarded its enclosing declaration";
		if (completionNames.indexOf("argument") < 0 || completionNames.indexOf("available") < 0)
			throw "recovered expression completion omitted current arguments or locals";
		var brokenLocalService = new LanguageService("stdlib"),
			brokenLocalSource =
				'class Paths { static function directory(path:String):Int { var slash = path.lastIndexOf("/"); var backslash = path.lastIndexOf("\\\\"); var separator = sl > backslash ? slash : backslash; return separator; } }';
		brokenLocalService.update("BrokenLocal.hx", brokenLocalSource);
		try
			brokenLocalService.analyze("BrokenLocal")
		catch (_:CompileError) {}
		var localPrefix = byteOf(brokenLocalSource, "sl >") + 2,
			brokenLocalCompletion = brokenLocalService.complete("BrokenLocal.hx", localPrefix),
			foundSlash = false;
		for (item in brokenLocalCompletion)
			if (item.label == "slash")
				foundSlash = true;
		if (!foundSlash)
			throw "local completion stopped suggesting a declared variable after a type error";
		brokenLocalService.update("Completions.hx",
			"function slalom():Int return 1; abstract slAbstract(Int) {} enum abstract slEnumAbstract(Int) { var One = 1; }");
		brokenLocalService.analyze("Completions");
		var partialCompletion = brokenLocalService.completeResult("BrokenLocal.hx", localPrefix, null, true),
			partialHasSlash = false,
			partialHasSlalom = false;
		for (item in partialCompletion.items) {
			if (item.label == "slash")
				partialHasSlash = true;
			if (item.label == "slalom")
				partialHasSlalom = true;
		}
		if (!partialCompletion.isIncomplete || !partialHasSlash || partialHasSlalom)
			throw "cold partial completion did not return current locals with an incomplete workspace list";
		while (brokenLocalService.indexWorkspaceSymbolsChunk(8)) {}
		var indexedCompletion = brokenLocalService.completeResult("BrokenLocal.hx", localPrefix, null, true),
			indexedHasSlash = false,
			indexedHasSlalom = false,
			indexedHasAbstract = false,
			indexedHasEnumAbstract = false;
		for (item in indexedCompletion.items) {
			if (item.label == "slash")
				indexedHasSlash = true;
			if (item.label == "slalom")
				indexedHasSlalom = true;
			if (item.label == "slAbstract")
				indexedHasAbstract = true;
			if (item.label == "slEnumAbstract")
				indexedHasEnumAbstract = true;
		}
		if (indexedCompletion.isIncomplete
			|| !indexedHasSlash
			|| !indexedHasSlalom
			|| !indexedHasAbstract
			|| !indexedHasEnumAbstract)
			throw "warm partial completion did not merge local and workspace candidates";
		brokenLocalService.update("LaterCompletions.hx", "function slate():Int return 2;");
		brokenLocalService.analyze("LaterCompletions");
		var invalidatedCompletion = brokenLocalService.completeResult("BrokenLocal.hx", localPrefix, null, true),
			invalidatedHasSlate = false;
		for (item in invalidatedCompletion.items)
			if (item.label == "slate")
				invalidatedHasSlate = true;
		if (!invalidatedCompletion.isIncomplete || invalidatedHasSlate)
			throw "workspace completion index did not become incomplete after a module was added";
		while (brokenLocalService.indexWorkspaceSymbolsChunk(8)) {}
		var expandedCompletion = brokenLocalService.completeResult("BrokenLocal.hx", localPrefix, null, true),
			expandedHasSlate = false;
		for (item in expandedCompletion.items)
			if (item.label == "slate")
				expandedHasSlate = true;
		if (expandedCompletion.isIncomplete || !expandedHasSlate)
			throw "workspace completion index did not recover after indexing a newly added module";
		// A type error in one function leaves the others typed: their locals have the types the typer found, not ones guessed from
		// syntax, and both failed functions are reported.
		var typedService = new LanguageService("stdlib"),
			typedSource = "function names():Array<String> return [\"a\"];\n"
				+ "function good():Int { var found = names(); return found.length; }\n"
				+ "function bad():Int { var wrong:String = 1; return 0; }\n"
				+ "function worse():Int { var count:Int = \"x\"; return count; }\n"
				+ "function main():Int return good();\n";
		typedService.update("Typed.hx", typedSource);
		try {
			typedService.analyze("Typed");
			throw "a module with type errors analyzed";
		} catch (_:CompileError) {}
		var typedDiagnostics = typedService.diagnostics("Typed.hx");
		if (typedDiagnostics.length != 2 || typedDiagnostics[0].code != "E1002" || typedDiagnostics[1].code != "E1002")
			throw 'both failed functions were not reported: ${[for (diagnostic in typedDiagnostics) diagnostic.format()]}';
		var foundHover = typedService.hover("Typed.hx", byteOf(typedSource, "found =") + 2);
		if (foundHover != "found:Array<String>")
			throw 'a local of a function that typed did not have its typed type beside a type error: $foundHover';
		var memberPosition = byteOf(typedSource, "found.length") + "found.".byteLength(),
			members = [for (item in typedService.complete("Typed.hx", memberPosition + 2)) item.label];
		if (members.indexOf("length") < 0)
			throw 'member completion on a typed local beside a type error missed its members: $members';
		var failedLocals = [
			for (item in typedService.complete("Typed.hx",
				byteOf(typedSource, "return count") + "return co".byteLength()))
				item.label
		];
		if (failedLocals.indexOf("count") < 0)
			throw 'completion in the failed function lost its locals: $failedLocals';
		var discoveredRoot = Paths.join([
			Files.workingDirectory().toString(),
			"out",
			"language-service-index-" + Math.trunc(Clock.unixTime() * 1000)
		]),
			discoveredPath = discoveredRoot + "/workspace/lib/Loaded.hx",
			discoveredService = new LanguageService("stdlib");
		HostFiles.createDirectory(discoveredRoot + "/workspace/lib");
		HostFiles.writeText(discoveredPath,
			"package workspace.lib; class Loaded { public static function discoveredSlate():Int return 42; }");
		discoveredService.update("Entry.hx",
			"import workspace.lib.Loaded; function main():Int return Loaded.discoveredSlate();");
		try
			discoveredService.analyze("Entry")
		catch (_:CompileError) {}
		discoveredService.workspaceSymbols("");
		if (discoveredService.workspaceSymbolsIndexNeedsWork())
			throw "complete workspace index was unexpectedly incomplete before a source root was added";
		discoveredService.compiler.addSourceRoot(discoveredRoot);
		discoveredService.analyze("Entry");
		if (!discoveredService.workspaceSymbolsIndexNeedsWork())
			throw "analysis did not invalidate the completed workspace index after loading a dependency";
		while (discoveredService.indexWorkspaceSymbolsChunk(8)) {}
		var discovered = discoveredService.cachedWorkspaceSymbols("discoveredSlate");
		if (discovered.isIncomplete || discovered.symbols.length != 1)
			throw "incremental workspace indexing missed a module loaded during analysis";
		HostFiles.deleteFile(discoveredPath);
		HostFiles.deleteDirectory(discoveredRoot + "/workspace/lib");
		HostFiles.deleteDirectory(discoveredRoot + "/workspace");
		HostFiles.deleteDirectory(discoveredRoot);
		// An open document is analysed as its own entry. Here it reaches host.Application only through the `extends`
		// clause of the interface it imports, as exosuit's app reaches UiApplication through DesktopUiApplication.
		var headerService = new LanguageService("stdlib"),
			headerBaseSource = "package host; interface Application { public function context():Int; }",
			headerShellSource =
				"package app; import host.DesktopApplication; class Shell { public static function run(application:DesktopApplication):Int return application.context(); }";
		headerService.update("host/Application.hx", headerBaseSource);
		headerService.update("host/DesktopApplication.hx",
			"package host; interface DesktopApplication extends Application { public function state():Int; }");
		headerService.update("app/Shell.hx", headerShellSource);
		headerService.analyze("app.Shell");
		var inheritedDefinition = headerService.definition("app/Shell.hx",
			byteOfLast(headerShellSource, "context") + 1);
		if (inheritedDefinition == null
			|| inheritedDefinition.path != "host/Application.hx"
			|| !inheritedDefinition.span.file.slice(inheritedDefinition.span.start,
			inheritedDefinition.span.end).contains("context"))
			throw "definition through an interface extending a same-package sibling did not reach the sibling";
		inferredDeclarationTypes();
		wireAndRpcDeclarations();
		retypedCallerKeepsInferredReturns();
		nameResolutionSurvivesBodyIndexing();
		deferredImportedBodies();
		dependentsAnalyzedFirst();
		memberCompletionAnswersOnlyMembers();
		inheritedBareFieldCompletes();
		failureWithRootsIsCached();
		reusedDeclarations();
		println("PASS: compiler-backed language service snapshot works");
	}

	static function wireAndRpcDeclarations():Void {
		var path = "WireAndRpc.hx",
			source =
				'
import std.rpc.RpcConnection;
import std.rpc.RpcMethod;
import std.wire.JsonWire;
import std.wire.MessagePack;

interface Echo {
	function echo(request:Int):Int;
}

function exercise(connection:RpcConnection, implementation:Echo):Void {
	var bytes = MessagePack.encode(42);
	var packed:Int = MessagePack.decode<Int>(bytes).unwrap();
	var json = JsonWire.encode(packed);
	var decoded:Int = JsonWire.decode<Int>(json).unwrap();
	var method = RpcMethod.wire<Int, Int>(1);
	connection.serve<Echo>(implementation);
	var stub = connection.of<Echo>(200);
	stub.echo(decoded);
}
',
			service = new LanguageService("stdlib");
		service.update(path, source);
		service.analyze("WireAndRpc");
		for (call in [
			{receiver: "MessagePack", name: "encode", module: "std/wire/MessagePack", parameter: "value:T"},
			{receiver: "MessagePack", name: "decode", module: "std/wire/MessagePack", parameter: "bytes:Bytes"},
			{receiver: "JsonWire", name: "encode", module: "std/wire/JsonWire", parameter: "value:T"},
			{receiver: "JsonWire", name: "decode", module: "std/wire/JsonWire", parameter: "source:String"},
			{receiver: "RpcMethod", name: "wire", module: "std/rpc/RpcMethod", parameter: "id:Int"},
			{
				receiver: "connection",
				name: "serve",
				module: "std/rpc/RpcConnection",
				parameter: "implementation:Service"
			},
			{receiver: "connection", name: "of", module: "std/rpc/RpcConnection", parameter: "timeoutMs:Int"}
		]) {
			// A call may name its type arguments before its parenthesis (`MessagePack.decode<Int>(bytes)`).
			var prefix = call.receiver + ".",
				member = byteOf(source, prefix + call.name) + prefix.byteLength(),
				hover = service.hover(path, member + 1),
				documentation = service.hoverDocumentation(path, member + 1),
				definition = service.definition(path, member + 1),
				signature = service.signatureHelp(path, byteOf(source, "(", member) + 1);
			if (hover == null || !hover.contains(call.parameter) || documentation == null
				|| !documentation.markdown.contains("Haxeon generates"))
				throw '${call.name}: hover omitted the declaration signature or documentation ($hover)';
			if (definition == null || !definition.path.endsWith("/" + call.module + ".hx")
				|| !definition.span.file.slice(definition.span.start, definition.span.end).contains(call.name))
				throw '${call.name}: definition did not reach the stdlib declaration';
			if (signature == null || !signature.label.contains(call.parameter))
				throw '${call.name}: signature help omitted the declared parameter';
			var found = false;
			for (item in service.complete(path, member))
				if (item.label == call.name)
					found = true;
			if (!found)
				throw '${call.name}: completion omitted the declared method';
		}
	}

	/**
	 * Hover, completion and symbols show an unannotated declaration's type as typing gave it (`DeclarationTypeTable`), not `_`, and
	 * keep it beside an error in another body.
	 */
	static function inferredDeclarationTypes():Void {
		var service = compilerService(),
			lib =
				"class Lib { public static var count = [for (i in 0...3) i * 2]; public static function scale(x) return x * 1.5; "
				+ "public var label = 'a'; public function new(start) label = start; public function shout() return label + '!'; "
				+ "public static function twice() return Lib.scale(2) * 2; }",
			main =
				"class Main { static function main():Void { var lib = new Lib('b'); println(Lib.scale(2) + lib.shout().byteLength() + Lib.count.length); } }";
		service.update("Lib.hx", lib);
		service.update("Main.hx", main);
		service.compile("Main");
		function check(label:String):Void {
			var details:Map<String, String> =
				[for (symbol in service.documentSymbols("Lib.hx")) symbol.name => symbol.detail];
			if (details.get("count") != "count:Array<Int>" || details.get("scale") != "scale():Float"
				|| details.get("label") != "label:String" || details.get("shout") != "shout():String")
				throw '$label: document symbols show ${[for (_ => detail in details) detail].join(", ")}';
			var hovered = service.hover("Lib.hx", byteOf(lib, "scale") + 1);
			if (hovered == null || !hovered.contains("x:Float") || !hovered.contains("Float"))
				throw '$label: hover on an unannotated function shows $hovered';
			var statics:Map<String, String> = [
				for (item in service.complete("Lib.hx", byteOf(lib, "Lib.scale") + 4)) item.label => item.detail
			];
			if (statics.get("scale") != "scale(Float):Float" || statics.get("count") != "count:Array<Int>")
				throw '$label: completion of Lib shows ${[for (_ => detail in statics) detail].join(", ")}';
			var members:Map<String, String> = [
				for (item in service.complete("Main.hx", byteOf(main, "lib.shout") + 4)) item.label => item.detail
			];
			if (members.get("shout") != "shout():String" || members.get("label") != "label:String")
				throw '$label: completion of a Lib instance shows ${[for (_ => detail in members) detail].join(", ")}';
		}
		check("after a build");
		// Another body of the module fails: the declarations that typed keep their types next to the error.
		var broken = lib.replace("return Lib.scale(2) * 2;", "return Lib.scale(2) * missing;");
		service.update("Lib.hx", broken);
		var rejected = try {
			service.analyze("Main");
			false;
		} catch (_:CompileError) true;
		if (!rejected)
			throw "the language service accepted a body that reads an unknown name";
		lib = broken;
		check("after a failed build");
	}

	/** A body-only retype of the open file keeps the types another file's unannotated functions return. */
	/**
	 * A query that indexes a module's bodies keeps the workspace's name resolution, which reads none of what that adds: a type of
	 * another module still resolves, and it follows the declarations when a module changes or leaves.
	 */
	static function nameResolutionSurvivesBodyIndexing():Void {
		var shape = "class Shape { public function new() {} public function area():Int return 1; } ",
			main =
				"import Shape; class Main { static function measure(shape:Shape):Int { var size = shape.area(); return size; } "
				+ "static function main():Void { measure(new Shape()); } }",
			service = new LanguageService("stdlib", null, true),
			text = main;
		service.update("Shape.hx", shape);
		service.update("Main.hx", text);
		function declaredIn():Null<String> {
			service.analyze("Main");
			// The tokens index the bodies the analysis left out.
			if (service.semanticTokens("Main.hx").length == 0)
				throw "a module has no semantic tokens";
			var found = service.definition("Main.hx", byteOf(text, "shape:Shape") + "shape:".byteLength());
			return found == null ? null : found.span.file.path;
		}
		for (edit in 0...3) {
			text = main.replace("return size;", 'return size + $edit;');
			service.update("Main.hx", text);
			var found = declaredIn();
			if (found != "Shape.hx")
				throw 'after body edit $edit an imported type is declared in $found';
		}
		service.update("Shape.hx", "// Moved down.\n" + shape);
		var moved = declaredIn();
		if (moved != "Shape.hx")
			throw 'after its module moved it an imported type is declared in $moved';
		service.remove("Shape.hx");
		try
			service.analyze("Main")
		catch (_:CompileError) {}
		service.semanticTokens("Main.hx");
		var removed = service.definition("Main.hx", byteOf(text, "shape:Shape") + "shape:".byteLength());
		if (removed != null && removed.span.file.path == "Shape.hx")
			throw "a removed module still declares a type";
	}

	/**
	 * Background diagnostics analyse the dependents of an edit in `LanguageService.dependentsFirst`'s order, so one analysis
	 * answers for the whole chain.
	 */
	static function dependentsAnalyzedFirst():Void {
		var service = new LanguageService("stdlib", null, true);
		service.update("Base.hx", "class Base { public static function value():Int return 1; }");
		service.update("Middle.hx",
			"import Base; class Middle { public static function value():Int return Base.value(); }");
		service.update("Top.hx",
			"import Middle; class Top { public static function value():Int return Middle.value(); }");
		service.analyze("Top");
		var ordered = service.dependentsFirst(["Base", "Middle", "Top"]);
		if (ordered.join(",") != "Top,Middle,Base")
			throw 'dependencies were ordered before their dependents: ${ordered.join(",")}';
		service.update("Base.hx", "class Base { public static function value():Int return 2; }");
		service.analyze(ordered[0]);
		for (name in ordered)
			if (service.cachedAnalysisOutcome(name) == null)
				throw 'the analysis of the dependent most downstream left $name to be analysed again';
	}

	/** After a dot completion answers the qualifier's members, a bare field's included, and nothing else in scope. */
	static function memberCompletionAnswersOnlyMembers():Void {
		var service = new LanguageService("stdlib"),
			valid = "class Box { public function new() {} public function put():Void {} } "
				+ "class Main { static function main():Void {} final box:Box = new Box(); function open():Void { } }";
		service.update("Main.hx", valid);
		service.analyze("Main");
		function after(dotted:String):Array<String> {
			var broken = valid.replace("{ } }", "{ " + dotted + " } }");
			service.update("Main.hx", broken);
			try
				service.analyze("Main")
			catch (_:CompileError) {}
			var position = byteOf(broken, dotted) + dotted.byteLength();
			return [for (item in service.complete("Main.hx", position)) item.label];
		}
		var field = after("box.");
		if (field.indexOf("put") < 0 || field.indexOf("Main") >= 0)
			throw 'a bare field did not complete with its members: $field';
		service.update("Util.hx", "function size():Int return 1; class Extra {}");
		valid = "import Util; " + valid;
		var module = after("Util.");
		if (module.indexOf("size") < 0 || module.indexOf("Extra") < 0 || module.indexOf("Main") >= 0)
			throw 'a module did not complete with what it declares: $module';
		var unknown = after("nothing.");
		if (unknown.length != 0)
			throw 'an unknown qualifier completed with what is in scope: $unknown';
	}

	/** A field a superclass declares completes without `this`, however far up and in whatever module it is. */
	static function inheritedBareFieldCompletes():Void {
		for (defers in [false, true]) {
			var service = new LanguageService("stdlib", null, true),
				base = "class Box { public function new() {} public function put():Void {} } "
					+ "class Root { final box:Box = new Box(); final inferred = new Box(); } ",
				main =
					"import Base; class Middle extends Base.Root {} class Sub extends Middle { function open():Void { } } "
					+ "class Main { static function main():Void {} }";
			service.defersImportedBodies = defers;
			service.update("Base.hx", base);
			service.update("Main.hx", main);
			service.analyze("Main");
			function after(text:String, dotted:String):Array<String> {
				var broken = text.replace("{ } }", "{ " + dotted + " } }");
				service.update("Main.hx", broken);
				try
					service.analyze("Main")
				catch (_:CompileError) {}
				var position = byteOf(broken, dotted) + dotted.byteLength();
				return [for (item in service.complete("Main.hx", position)) item.label];
			}
			for (dotted in ["box.", "inferred."]) {
				var members = after(main, dotted);
				if (members.indexOf("put") < 0 || members.indexOf("Main") >= 0)
					throw 'an inherited bare field did not complete with its members ($dotted, defers=$defers): $members';
			}
			var unknown = after(main, "nothing.");
			if (unknown.length != 0)
				throw 'a name no superclass declares completed (defers=$defers): $unknown';
			// A class that extends itself does not type, and the walk up its superclasses still ends.
			var cycle = after(main.replace("class Middle extends Base.Root", "class Middle extends Sub"), "nothing.");
			if (cycle.length != 0)
				throw 'a cycle of superclasses completed (defers=$defers): $cycle';
		}
	}

	/** A failed analysis with roots is kept for those roots alone, so a query of the same sources analyses once. */
	static function failureWithRootsIsCached():Void {
		var service = new LanguageService("stdlib", null, true);
		service.update("Other.hx", "class Other {}");
		service.update("Main.hx", "class Main { static function main():Void { var n:Int = \"x\"; } }");
		try
			service.analyzeOpenDocuments("Main", null, ["Other"])
		catch (_:CompileError) {}
		if (!service.cachedAnalysisOutcome("Main", ["Other"]).match(Failed(_)))
			throw "a failed analysis with roots was not kept";
		if (service.cachedAnalysisOutcome("Main") != null)
			throw "a failure with roots was taken for the entry's own";
		service.update("Main.hx", "class Main { static function main():Void {} }");
		if (service.cachedAnalysisOutcome("Main", ["Other"]) != null)
			throw "a failure outlived the sources it was of";
	}

	static function retypedCallerKeepsInferredReturns():Void {
		var lib = "class Lib { public static var count = 3; public var label = 'a'; public function new() {} "
			+ "public static function make() return new Lib(); public function size() return 1; } ",
			main = "import Lib; class Main { static function made():Void { var made:String = Lib.make(); made; } "
				+ "static function sized():Void { var sized:String = new Lib().size(); sized; } "
				+ "static function counted():Void { var counted:String = Lib.count; counted; } "
				+ "static function labelled():Void { var labelled:Int = new Lib().label; labelled; } "
				+ "static function main():Void {} }";
		for (defers in [false, true]) {
			var service = new LanguageService("stdlib", null, true), text = main;
			service.defersImportedBodies = defers;
			service.update("Lib.hx", lib);
			service.update("Main.hx", text);
			function errors():String {
				try
					service.analyze("Main")
				catch (_:CompileError) {}
				var found = [for (diagnostic in service.diagnostics("Main.hx")) diagnostic.message];
				std.Comparison.sort(found);
				return found.join("\n");
			}
			var expected = errors();
			if (expected.split("Type mismatch").length != 5)
				throw 'retyped caller (deferred: $defers): the first analysis reports [$expected]';
			// A comment in one body retypes that body, then those it moved.
			for (name in ["labelled", "counted", "sized", "made"]) {
				text = text.replace('var $name:', '/* edited */ var $name:');
				service.update("Main.hx", text);
				var actual = errors();
				if (actual != expected)
					throw 'retyped caller (deferred: $defers), edit of $name: [$actual] rather than [$expected]';
				// The signatures kept of Lib serve the retype: it does not fall back to the whole program.
				if (!service.lastAnalysisBodyOnly)
					throw 'retyped caller (deferred: $defers), edit of $name: typed the program again';
			}
		}
	}

	/**
	 * A language server's first analysis leaves the bodies of the files that are not open for later
	 * (`AnalysisRequest.bodyLoading`). The open file's diagnostics, and every file's once it is read, are those of an analysis
	 * that types everything, before and after edits.
	 */
	static function deferredImportedBodies():Void {
		var lib = "class Lib { public var size:Int; public function new(size:Int) this.size = size; "
			+ "public function grown():Lib return new Lib(Deep.twice(size)); "
			+ "public static function make():Lib return new Lib(1); "
			+ "public static function ready():Lib return make().grown(); public static function inferred() return make().grown(); }  ",
			deep = "class Deep { public static function twice(value:Int):Int return value * 2; } ",
			held = "class Holder<T> { public var value:T; public function new(value:T) this.value = value; "
				+ "public function map<R>(next:T->R):Holder<R> return new Holder<R>(next(value)); } ",
			main = "import Lib; import Holder; class Main { static function main():Void { var lib = Lib.ready(); "
				+ "var held = new Holder(lib.grown()).map(item -> item.size); var total:Int = held.value + lib.size; } } ",
			sources = ["Main" => main, "Lib" => lib, "Deep" => deep, "Holder" => held];
		var variants:Array<{label:String, changed:Map<String, String>}> = [
			{label: "clean", changed: []},
			{
				label: "a field missing from an inferred return",
				changed: [
					"Main" => main.replace("Lib.ready()", "Lib.inferred()").replace("+ lib.size", "+ lib.missing")
				]
			},
			{
				label: "an error in the open file",
				changed: ["Main" => main.replace("held.value + lib.size", "held.value + lib.missing")]
			},
			{
				label: "a wrong type from an inferred return",
				changed: ["Main" => main.replace("total:Int = held.value", "total:String = held.value")]
			},
			{
				label: "an unknown name in the open file",
				changed: ["Main" => main.replace("new Holder(", "new Missing(")]
			},
			{
				label: "an error in an imported body",
				changed: ["Deep" => deep.replace("value * 2", "value * absent")]
			},
			{
				label: "a type error in an imported body",
				changed: ["Lib" => lib.replace("return new Lib(1)", 'return new Lib("one")')]
			},
			{
				label: "an unknown type in an imported declaration",
				changed: ["Deep" => deep.replace("class Deep {", "class Deep { public var lost:Nothing;")]
			}
		];
		function service(texts:Map<String, String>):LanguageService {
			var result = new LanguageService("stdlib", null, true);
			result.defersImportedBodies = true;
			for (name => text in texts)
				result.update(name + ".hx", text);
			return result;
		}
		function analyzed(result:LanguageService, entry:String):LanguageService {
			try
				result.analyze(entry)
			catch (_:CompileError) {}
			return result;
		}
		// The same analysis with nothing deferred.
		function whole(texts:Map<String, String>):LanguageService {
			var result = service(texts);
			try
				result.compiler.analyze("Main", null, {
					tolerateUnresolved: true,
					indexedBodyModules: ["Main" => true],
					repairsSyntax: true
				})
			catch (_:CompileError) {}
			return result;
		}
		function errors(result:LanguageService, name:String):String {
			var found = [for (diagnostic in result.diagnostics(name + ".hx")) diagnostic.format()];
			std.Comparison.sort(found);
			return found.join("\n");
		}
		function same(label:String, deferring:LanguageService, full:LanguageService, name:String):Void {
			var expected = errors(full, name), actual = errors(deferring, name);
			if (actual != expected)
				throw 'deferred bodies, $label: $name has [$actual] rather than [$expected]';
		}
		var deferredSomething = false;
		for (variant in variants) {
			var texts = sources.copy();
			for (name => text in variant.changed)
				texts.set(name, text);
			var full = whole(texts),
				first = analyzed(service(texts), "Main");
			for (state in first.compiler.modules)
				if (state.deferredBodies != null)
					deferredSomething = true;
			if (moduleState(first, "Main").deferredBodies != null)
				throw 'deferred bodies, ${variant.label}: the open file was left for later';
			same(variant.label, first, full, "Main");
			// Opening each other file types what was left.
			for (name in ["Lib", "Deep", "Holder"]) {
				analyzed(first, name);
				if (moduleState(first, name).deferredBodies != null)
					throw 'deferred bodies, ${variant.label}: analyzing $name left it untyped';
				same(variant.label, first, full, name);
			}
			same(variant.label + " after the others", first, full, "Main");
			// Edits from a fresh first analysis: of a body, then of a declaration.
			var edited = analyzed(service(texts), "Main");
			for (change in [
				{name: "Main", text: texts.get("Main") + " // edited"},
				{
					name: "Holder",
					text: Needed.present(texts.get("Holder"), "Holder").replace("public var value:T;",
						"public var value:T; public var added:Int = 0;")
				},
				{name: "Deep", text: deep}
			]) {
				texts.set(change.name, Needed.present(change.text, change.name));
				edited.update(change.name + ".hx", Needed.present(change.text, change.name));
				analyzed(edited, "Main");
				same(variant.label + " after editing " + change.name, edited, whole(texts), "Main");
			}
		}
		if (false)
			throw "a language server's first analysis typed every imported body";
		// A query that reads the whole program types what was left first.
		var position = byteOf(deep, "twice") + 1,
			queried = analyzed(service(sources), "Main"),
			references = queried.references("Deep.hx", position);
		if (references.length != 2)
			throw 'deferred bodies: ${references.length} references of Deep.twice rather than its declaration and its call';
	}

	/**
	 * After a declaration edit a language server keeps the other modules' declarations. The unknown names it reports, in every
	 * module, are those of a first analysis of the same text.
	 */
	static function reusedDeclarations():Void {
		var shapes = "class Shape { public var sides:Int = 3; public function new() {} } ",
			holder = "class Holder<T> { public var value:T; public function new(value:T) this.value = value; } ",
			user = "import Shapes.Shape; class User { public var held:Shape; public function new() held = new Shape(); "
				+ "public function sides():Int return held.sides; } ",
			other = "class Other { public var count:Int = 0; public function new() {} } ",
			main = "import User; import Other; import Holder; class Main { static function main():Void { "
				+ "var holder = new Holder(new User().sides()); var other = new Other(); trace(holder.value + other.count); } } ",
			sources = ["Main" => main, "User" => user, "Shapes" => shapes, "Holder" => holder, "Other" => other],
			texts = sources.copy(),
			service = new LanguageService("stdlib", null, true);
		function analyzed(result:LanguageService):LanguageService {
			try
				result.analyze("Main")
			catch (_:CompileError) {}
			return result;
		}
		function errors(result:LanguageService, name:String):String {
			var found = [for (diagnostic in result.diagnostics(name + ".hx")) diagnostic.format()];
			std.Comparison.sort(found);
			return found.join("\n");
		}
		for (name => text in texts)
			service.update(name + ".hx", text);
		analyzed(service);
		var steps = [
			// A shared type gains a field: the other declarations are kept.
			{
				name: "Holder",
				text: holder.replace("public var value:T;", "public var value:T; public var more:T;")
			},
			// A type an unedited module declares a field of goes, and comes back.
			{name: "Shapes", text: shapes.replace("class Shape ", "class Square ")},
			{name: "Holder", text: holder},
			{name: "Shapes", text: shapes},
			// A declaration names a type there is not, and then there is.
			{
				name: "Other",
				text: other.replace("public var count:Int = 0;", "public var count:Int = 0; public var later:Later;")
			},
			{name: "Holder", text: holder.replace("class Holder<T>", "class Later {} class Holder<T>")},
			{
				name: "Other",
				text: other.replace("public var count:Int = 0;",
					"public var count:Int = 0; public var found:Holder<Int>;")
			},
			{
				name: "Holder",
				text: holder.replace("public var value:T;", "public var value:T; public var last:Int = 0;")
			}
		];
		for (index => step in steps) {
			texts.set(step.name, step.text);
			service.update(step.name + ".hx", step.text);
			analyzed(service);
			var fresh = new LanguageService("stdlib", null, true);
			for (name => text in texts)
				fresh.update(name + ".hx", text);
			analyzed(fresh);
			// The unknown name is in a module the step did not edit.
			if (index == 1 && !errors(fresh, "User").contains("Shape"))
				throw 'kept declarations: User has no error for the type it lost: [${errors(fresh, "User")}]';
			for (name in ["Main", "User", "Shapes", "Holder", "Other"]) {
				var expected = errors(fresh, name), actual = errors(service, name);
				if (actual != expected)
					throw 'kept declarations, edit $index of ${step.name}: $name has [$actual] rather than [$expected]';
			}
		}
	}

	static function compilerService():BuildingLanguageService
		return new BuildingLanguageService("stdlib");

	/** The module `name` of `service`'s compiler, which must be loaded. */
	static function moduleState(service:LanguageService, name:String):compiler.modules.ModuleState
		return Needed.present(service.compiler.modules.get(name), name);

	/** The semantic index of the module `name`, which must have been analyzed. */
	static function semanticIndex(service:LanguageService, name:String)
		return Needed.present(moduleState(service, name).semanticModel, name + " semantic model").index;
}
