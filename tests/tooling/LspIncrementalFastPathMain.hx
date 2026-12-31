import LspTestClient.handle;
import LspTestClient.request;
import LspTestSupport.byteOf;
import LspTestSupport.byteOfLast;
import compiler.core.DynamicJson;
import compiler.service.LanguageService;
import editor.lsp.ByteOffset;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.LspProtocol;

/**
 * Regression tests for warm LSP incremental fast paths:
 * 1. In-place `DeclarationIndex` / class-member patching (add/remove/change fields & methods,
 *    closed-dependent deferred invalidation, invalid field initializers, and fallback on
 *    superclass / generic / import changes with stale symbol eviction).
 * 2. Single-function body re-typing with byte-shifted unchanged functions.
 * 3. Fast-path dot completion (`b.`, `b.prefix`, dependency/earlier-line invalidation, string/comment guards).
 */
class LspIncrementalFastPathMain {
	static function main():Void {
		testClassMemberFastPatch();
		testMethodChangesAndStructuralFallback();
		testBodyRetypeAndShiftedFunction();
		testFastDotCompletion();
	}

	static function assert(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function analyzeExpectOk(service:LanguageService, entryModule:String):Void {
		service.analyze(entryModule);
	}

	static function analyzeExpectError(service:LanguageService, entryModule:String):String {
		try {
			service.analyze(entryModule);
		} catch (error:compiler.core.Diagnostic.CompileError) {
			return error.formatAll();
		}
		throw 'expected compile error analyzing "$entryModule"';
	}

	static function testClassMemberFastPatch():Void {
		var service = new LanguageService("stdlib", null, true);
		var holderPath = "Holder.hx";
		var openConsumerPath = "OpenConsumer.hx";
		var closedConsumerPath = "ClosedConsumer.hx";
		var mainPath = "Main.hx";

		var holderBase = "class Holder<T> {\n"
			+ "\tpublic var value:T;\n"
			+ "\tpublic var kept:Int = 1;\n"
			+ "\tpublic function new(value:T) {\n"
			+ "\t\tthis.value = value;\n"
			+ "\t}\n"
			+ "\tpublic function map<U>(f:T->U):Holder<U> {\n"
			+ "\t\treturn new Holder(f(value));\n"
			+ "\t}\n"
			+ "}\n";
		var openBase = "class OpenConsumer {\n"
			+ "\tpublic static function run(seed:Int):Int {\n"
			+ "\t\tvar b = new Holder(seed).map(x -> x + 1);\n"
			+ "\t\treturn b.value + b.kept;\n"
			+ "\t}\n"
			+ "}\n";
		var closedBase = "class ClosedConsumer {\n"
			+ "\tpublic static function readKept(seed:Int):Int {\n"
			+ "\t\tvar h = new Holder(seed);\n"
			+ "\t\treturn h.kept;\n"
			+ "\t}\n"
			+ "}\n";
		var mainSrc = "class Main {\n"
			+ "\tpublic static function main():Int {\n"
			+ "\t\treturn OpenConsumer.run(1) + ClosedConsumer.readKept(2);\n"
			+ "\t}\n"
			+ "}\n";

		service.update(holderPath, holderBase);
		service.update(openConsumerPath, openBase);
		service.update(closedConsumerPath, closedBase);
		service.update(mainPath, mainSrc);
		analyzeExpectOk(service, "Main");
		analyzeExpectOk(service, "OpenConsumer");

		var initialSemantic = service.compiler.state.semanticProgram;
		if (initialSemantic == null)
			throw "expected warm SemanticProgram";
		var initialDeclRev = initialSemantic.declarations.revision;

		// 1. Consumer references a not-yet-declared field `revision1` -> fails via body fast path.
		var openUsesRev1 = "class OpenConsumer {\n"
			+ "\tpublic static function run(seed:Int):Int {\n"
			+ "\t\tvar b = new Holder(seed).map(x -> x + 1);\n"
			+ "\t\treturn b.value + b.kept + b.revision1;\n"
			+ "\t}\n"
			+ "}\n";
		service.update(openConsumerPath, openUsesRev1);
		var missingErr = analyzeExpectError(service, "OpenConsumer");
		assert(missingErr.contains("revision1"), 'expected revision1 error, got: $missingErr');

		// 2. Add `revision1:Int = 0;` to Holder<T> -> in-place patch clears error in OpenConsumer.
		var holderWithRev1 = "class Holder<T> {\n"
			+ "\tpublic var value:T;\n"
			+ "\tpublic var kept:Int = 1;\n"
			+ "\tpublic var revision1:Int = 0;\n"
			+ "\tpublic function new(value:T) {\n"
			+ "\t\tthis.value = value;\n"
			+ "\t}\n"
			+ "\tpublic function map<U>(f:T->U):Holder<U> {\n"
			+ "\t\treturn new Holder(f(value));\n"
			+ "\t}\n"
			+ "}\n";
		service.update(holderPath, holderWithRev1);
		analyzeExpectOk(service, "OpenConsumer");
		assert(service.compiler.state.semanticProgram == initialSemantic,
			"expected in-place SemanticProgram patch when adding field to Holder<T>");
		assert(initialSemantic.declarations.revision > initialDeclRev,
			"expected DeclarationIndex revision to advance on in-place field patch");
		assert(!service.lastAnalysisBodyOnly,
			"signature patch must set lastAnalysisBodyOnly=false so dependents re-check");

		// Verify definition on `b.revision1` resolves to Holder.hx immediately after in-place patch.
		var revOffset = byteOfLast(openUsesRev1, "revision1") + 2;
		var def = service.definition(openConsumerPath, revOffset);
		assert(def != null && def.path == holderPath,
			"expected go-to-definition on newly added field b.revision1 to point to Holder.hx");

		// 3. Change field type `revision1:Int` -> `revision1:String` -> type mismatch in OpenConsumer.
		var holderRev1String = "class Holder<T> {\n"
			+ "\tpublic var value:T;\n"
			+ "\tpublic var kept:Int = 1;\n"
			+ "\tpublic var revision1:String = \"s\";\n"
			+ "\tpublic function new(value:T) {\n"
			+ "\t\tthis.value = value;\n"
			+ "\t}\n"
			+ "\tpublic function map<U>(f:T->U):Holder<U> {\n"
			+ "\t\treturn new Holder(f(value));\n"
			+ "\t}\n"
			+ "}\n";
		service.update(holderPath, holderRev1String);
		var typeErr = analyzeExpectError(service, "OpenConsumer");
		assert(typeErr.contains("String") || typeErr.contains("Int") || typeErr.contains("mismatch"),
			'expected type mismatch error after changing field type, got: $typeErr');

		// 4. Invalid field initializer in Holder.hx -> rolls back and reports error cleanly, then recovers.
		var holderBadInit = "class Holder<T> {\n"
			+ "\tpublic var value:T;\n"
			+ "\tpublic var kept:Int = 1;\n"
			+ "\tpublic var revision1:Int = \"not_an_int\";\n"
			+ "\tpublic function new(value:T) {\n"
			+ "\t\tthis.value = value;\n"
			+ "\t}\n"
			+ "\tpublic function map<U>(f:T->U):Holder<U> {\n"
			+ "\t\treturn new Holder(f(value));\n"
			+ "\t}\n"
			+ "}\n";
		service.update(holderPath, holderBadInit);
		var initErr = analyzeExpectError(service, "OpenConsumer");
		assert(initErr.contains("String") || initErr.contains("Int"),
			'expected initializer type error in Holder, got: $initErr');
		service.update(holderPath, holderWithRev1);
		analyzeExpectOk(service, "OpenConsumer");

		// 5. Remove `kept` from Holder.hx -> error in open consumer AND later in closed consumer!
		var holderNoKept = "class Holder<T> {\n"
			+ "\tpublic var value:T;\n"
			+ "\tpublic var revision1:Int = 0;\n"
			+ "\tpublic function new(value:T) {\n"
			+ "\t\tthis.value = value;\n"
			+ "\t}\n"
			+ "\tpublic function map<U>(f:T->U):Holder<U> {\n"
			+ "\t\treturn new Holder(f(value));\n"
			+ "\t}\n"
			+ "}\n";
		service.update(holderPath, holderNoKept);
		var openRemovedErr = analyzeExpectError(service, "OpenConsumer");
		assert(openRemovedErr.contains("kept"), 'expected removed field error in OpenConsumer, got: $openRemovedErr');
		var closedRemovedErr = analyzeExpectError(service, "ClosedConsumer");
		assert(closedRemovedErr.contains("kept"),
			'expected removed field error in closed dependent ClosedConsumer, got: $closedRemovedErr');
	}

	static function testMethodChangesAndStructuralFallback():Void {
		var service = new LanguageService("stdlib", null, true);
		var basePath = "Base.hx";
		var widgetPath = "Widget.hx";
		var appPath = "App.hx";

		service.update(basePath, "class Base {\n\tpublic var baseVal:Int = 10;\n\tpublic function new() {}\n}\n");
		var widgetV1 = "class Widget extends Base {\n"
			+ "\tpublic function new() {\n\t\tsuper();\n\t}\n"
			+ "\tpublic function compute(x:Int):Int {\n\t\tbaseVal = x;\n\t\treturn x + 1;\n\t}\n"
			+ "}\n";
		var appSource = "class App {\n"
			+ "\tpublic static function main():Int {\n"
			+ "\t\tvar w = new Widget();\n"
			+ "\t\tw.baseVal = 11;\n"
			+ "\t\treturn w.baseVal + w.compute(5);\n"
			+ "\t}\n"
			+ "}\n";
		service.update(widgetPath, widgetV1);
		service.update(appPath, appSource.replace(" + w.compute(5)", ""));
		analyzeExpectOk(service, "App");

		// Only the body edit reads compute. Its new dependency must survive the next signature patch.
		service.update(appPath, appSource);
		analyzeExpectOk(service, "App");
		assert(service.lastAnalysisBodyOnly, "expected body-only edit introducing the call to compute");

		// Change method signature: compute(x:Int) -> compute(x:String)
		var beforeSignature = service.compiler.state.semanticProgram;
		var widgetBadSig = "class Widget extends Base {\n"
			+ "\tpublic function new() {\n\t\tsuper();\n\t}\n"
			+ "\tpublic function compute(x:String):Int {\n\t\treturn 1;\n\t}\n"
			+ "}\n";
		service.update(widgetPath, widgetBadSig);
		var sigErr = analyzeExpectError(service, "App");
		assert(service.compiler.state.semanticProgram == beforeSignature, "expected in-place signature patch");
		assert(sigErr.contains("String") || sigErr.contains("Int"),
			'expected argument mismatch after method signature change, got: $sigErr');

		// Remove method: compute deleted -> unknown field/method error
		var widgetNoCompute = "class Widget extends Base {\n"
			+ "\tpublic function new() {\n\t\tsuper();\n\t}\n"
			+ "}\n";
		service.update(widgetPath, widgetNoCompute);
		var removedErr = analyzeExpectError(service, "App");
		assert(removedErr.contains("compute"),
			'expected unknown method error after removing compute, got: $removedErr');

		// Restore method -> clean again
		service.update(widgetPath, widgetV1);
		analyzeExpectOk(service, "App");

		// Structural change: remove `extends Base` -> falls back and evicts inherited `baseVal`!
		var widgetNoBase = "class Widget {\n"
			+ "\tpublic function new() {}\n"
			+ "\tpublic function compute(x:Int):Int {\n\t\treturn x + 1;\n\t}\n"
			+ "}\n";
		service.update(widgetPath, widgetNoBase);
		var baseErr = analyzeExpectError(service, "App");
		assert(baseErr.contains("baseVal"),
			'expected evicted inherited field error after removing extends Base, got: $baseErr');

		// Structural change: add generic type parameter `class Widget<T>` -> falls back cleanly.
		var widgetGeneric = "class Widget<T> extends Base {\n"
			+ "\tpublic function new() {\n\t\tsuper();\n\t}\n"
			+ "\tpublic function compute(x:Int):Int {\n\t\treturn x + 1;\n\t}\n"
			+ "}\n";
		service.update(widgetPath, widgetGeneric);
		// Re-check App (Widget<T> without type arg or with error must not crash and must update declarations).
		try {
			service.analyze("App");
		} catch (_:compiler.core.Diagnostic.CompileError) {}

		// Restore Widget -> clean!
		service.update(widgetPath, widgetV1);
		analyzeExpectOk(service, "App");
	}

	static function testBodyRetypeAndShiftedFunction():Void {
		var service = new LanguageService("stdlib", null, true);
		var modPath = "BodyShift.hx";
		var v1 = "class BodyShift {\n"
			+ "\tpublic static function helper(x:Int):Int {\n"
			+ "\t\treturn x + 1;\n"
			+ "\t}\n"
			+ "\tpublic static function run(seed:Int):Int {\n"
			+ "\t\tvar localVal = helper(seed);\n"
			+ "\t\treturn localVal * 2;\n"
			+ "\t}\n"
			+ "}\n";
		service.update(modPath, v1);
		analyzeExpectOk(service, "BodyShift");

		// Edit `helper` with an error AND extra lines shifting `run` down cleanly.
		var v2 = "class BodyShift {\n"
			+ "\tpublic static function helper(x:Int):Int {\n"
			+ "\t\tvar a = x + 1;\n"
			+ "\t\tvar b = a + 2;\n"
			+ "\t\treturn \"bad\";\n"
			+ "\t}\n"
			+ "\tpublic static function run(seed:Int):Int {\n"
			+ "\t\tvar localVal = helper(seed);\n"
			+ "\t\treturn localVal * 2;\n"
			+ "\t}\n"
			+ "}\n";
		service.update(modPath, v2);
		var err = analyzeExpectError(service, "BodyShift");
		assert(err.contains("String") || err.contains("Int"), 'expected body error in helper, got: $err');

		// Verify hover on shifted `localVal` inside unchanged `run` works at the NEW shifted offset!
		var shiftedLocalOffset = byteOfLast(v2, "localVal") + 2;
		var hover = service.hover(modPath, shiftedLocalOffset);
		assert(hover != null && hover.contains("Int"),
			'expected shifted unchanged function hover to report Int, got: ${hover == null ? "null" : hover}');

		// Revert `helper` to valid multi-line body -> clears error cleanly, shifted `run` still valid.
		var v3 = "class BodyShift {\n"
			+ "\tpublic static function helper(x:Int):Int {\n"
			+ "\t\tvar a = x + 1;\n"
			+ "\t\tvar b = a + 2;\n"
			+ "\t\treturn b;\n"
			+ "\t}\n"
			+ "\tpublic static function run(seed:Int):Int {\n"
			+ "\t\tvar localVal = helper(seed);\n"
			+ "\t\treturn localVal * 2;\n"
			+ "\t}\n"
			+ "}\n";
		service.update(modPath, v3);
		analyzeExpectOk(service, "BodyShift");
		var hoverAfter = service.hover(modPath, byteOfLast(v3, "localVal") + 2);
		assert(hoverAfter != null && hoverAfter.contains("Int"),
			"expected hover on shifted localVal to remain Int after clearing error");
	}

	static function testFastDotCompletion():Void {
		var service = new LanguageService("stdlib", null, true);
		var protocol = LspProtocol.over(service);
		request(protocol, '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}');

		var boxUri = "file:///workspace/Box.hx";
		var boxPath = "/workspace/Box.hx";
		var boxV1 = "class Box<T> {\n"
			+ "\tpublic var value:T;\n"
			+ "\tpublic function new(value:T) { this.value = value; }\n"
			+ "\tpublic function map<U>(f:T->U):Box<U> { return new Box(f(value)); }\n"
			+ "}\n";
		var otherUri = "file:///workspace/Other.hx";
		var otherSrc = "class Other {\n\tpublic var otherField:Int = 7;\n\tpublic function new() {}\n}\n";
		var userUri = "file:///workspace/BoxUser.hx";
		var userPath = "/workspace/BoxUser.hx";
		var userBase = "class BoxUser {\n"
			+ "\tpublic static function run(seed:Int):Int {\n"
			+ "\t\tvar b = new Box(seed);\n"
			+ "\t\tvar note = \"hello\";\n"
			+ "\t\t// comment\n"
			+ "\t\treturn b.value;\n"
			+ "\t}\n"
			+ "}\n";

		handle(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {textDocument: {uri: boxUri, languageId: "haxe", version: 1, text: boxV1}}
		}));
		handle(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {textDocument: {uri: otherUri, languageId: "haxe", version: 1, text: otherSrc}}
		}));
		handle(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {textDocument: {uri: userUri, languageId: "haxe", version: 1, text: userBase}}
		}));

		// 1. Insert `\t\tb.\n` right after `var b = new Box(seed);\n` -> fast dot completion MUST hit!
		var userDot = "class BoxUser {\n"
			+ "\tpublic static function run(seed:Int):Int {\n"
			+ "\t\tvar b = new Box(seed);\n"
			+ "\t\tb.\n"
			+ "\t\tvar note = \"hello\";\n"
			+ "\t\t// comment\n"
			+ "\t\treturn b.value;\n"
			+ "\t}\n"
			+ "}\n";
		service.update(userPath, userDot);
		var dotPos = byteOf(userDot, "b.\n") + 2;
		var fastResult = service.tryFastDotComplete(userPath, dotPos);
		if (fastResult == null)
			throw "expected tryFastDotComplete fast path to hit on simple b. insertion";
		var fastLabels = [for (item in fastResult.items) item.label];
		assert(fastLabels.contains("value") && fastLabels.contains("map"),
			'expected value & map in fast dot completion, got: ${fastLabels.join(", ")}');

		// 2. Prefix `b.val` -> filters to `value`.
		var userPrefix = "class BoxUser {\n"
			+ "\tpublic static function run(seed:Int):Int {\n"
			+ "\t\tvar b = new Box(seed);\n"
			+ "\t\tb.val\n"
			+ "\t\tvar note = \"hello\";\n"
			+ "\t\t// comment\n"
			+ "\t\treturn b.value;\n"
			+ "\t}\n"
			+ "}\n";
		service.update(userPath, userPrefix);
		var prefResult = service.tryFastDotComplete(userPath, byteOf(userPrefix, "b.val") + 5);
		if (prefResult == null)
			throw "expected tryFastDotComplete to hit on b.val prefix";
		var prefLabels = [for (item in prefResult.items) item.label];
		assert(prefLabels.contains("value") && !prefLabels.contains("map"),
			'expected only value for b.val prefix, got: ${prefLabels.join(", ")}');

		// 3. String literal & comment guards -> must NOT fire fast path!
		var userInString = "class BoxUser {\n"
			+ "\tpublic static function run(seed:Int):Int {\n"
			+ "\t\tvar b = new Box(seed);\n"
			+ "\t\tvar note = \"helb.lo\";\n"
			+ "\t\t// comment\n"
			+ "\t\treturn b.value;\n"
			+ "\t}\n"
			+ "}\n";
		service.update(userPath, userInString);
		assert(service.tryFastDotComplete(userPath, byteOf(userInString, "b.") + 2) == null,
			"tryFastDotComplete must not fire inside a string literal");

		var userInComment = "class BoxUser {\n"
			+ "\tpublic static function run(seed:Int):Int {\n"
			+ "\t\tvar b = new Box(seed);\n"
			+ "\t\tvar note = \"hello\";\n"
			+ "\t\t// com b.ment\n"
			+ "\t\treturn b.value;\n"
			+ "\t}\n"
			+ "}\n";
		service.update(userPath, userInComment);
		assert(service.tryFastDotComplete(userPath, byteOf(userInComment, "b.") + 2) == null,
			"tryFastDotComplete must not fire inside a line comment");

		// 4. Earlier-line edit shadowing `b` -> must NOT fire fast path, and full completion returns `otherField`!
		var userShadowed = "class BoxUser {\n"
			+ "\tpublic static function run(seed:Int):Int {\n"
			+ "\t\tvar b = new Other();\n"
			+ "\t\tb.\n"
			+ "\t\tvar note = \"hello\";\n"
			+ "\t\t// comment\n"
			+ "\t\treturn 0;\n"
			+ "\t}\n"
			+ "}\n";
		service.update(userPath, userShadowed);
		assert(service.tryFastDotComplete(userPath, byteOf(userShadowed, "b.\n") + 2) == null,
			"tryFastDotComplete must bail when an earlier statement changed");
		handle(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {textDocument: {uri: userUri, version: 2}, contentChanges: [{text: userShadowed}]}
		}));
		var shadowDoc = new LspDocument(userUri, userPath, 2, userShadowed);
		var shadowResp = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 10,
			method: "textDocument/completion",
			params: {
				textDocument: {uri: userUri},
				position: shadowDoc.position(ByteOffset.of(byteOf(userShadowed, "b.\n") + 2)),
				context: {triggerKind: 2, triggerCharacter: "."}
			}
		}));
		var shadowLabels = [for (item in cast(shadowResp.result.items, Array<Dynamic>))(item.label:String)];
		assert(shadowLabels.contains("otherField"),
			'expected shadowed completion to include otherField, got: ${shadowLabels.join(", ")}');

		// 5. Dependency edit (`Box.hx` adds `extra:Int = 0;`) -> must invalidate fast path and show `extra`!
		handle(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {textDocument: {uri: userUri, version: 3}, contentChanges: [{text: userBase}]}
		}));
		analyzeExpectOk(service, "workspace.BoxUser");
		var boxV2 = "class Box<T> {\n"
			+ "\tpublic var value:T;\n"
			+ "\tpublic var extra:Int = 0;\n"
			+ "\tpublic function new(value:T) { this.value = value; }\n"
			+ "\tpublic function map<U>(f:T->U):Box<U> { return new Box(f(value)); }\n"
			+ "}\n";
		handle(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {textDocument: {uri: boxUri, version: 2}, contentChanges: [{text: boxV2}]}
		}));
		// Now update BoxUser to insert `b.` BEFORE analyzing BoxUser -> Box is dirty or Box changed, check LSP completion sees `extra`!
		handle(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {textDocument: {uri: userUri, version: 4}, contentChanges: [{text: userDot}]}
		}));
		var dotDoc = new LspDocument(userUri, userPath, 4, userDot);
		var depResp = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 11,
			method: "textDocument/completion",
			params: {
				textDocument: {uri: userUri},
				position: dotDoc.position(ByteOffset.of(byteOf(userDot, "b.\n") + 2)),
				context: {triggerKind: 2, triggerCharacter: "."}
			}
		}));
		var depLabels = [for (item in cast(depResp.result.items, Array<Dynamic>))(item.label:String)];
		assert(depLabels.contains("extra") && depLabels.contains("value"),
			'expected dependency edit completion to include extra & value, got: ${depLabels.join(", ")}');
	}
}
