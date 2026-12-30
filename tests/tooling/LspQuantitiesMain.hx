import LspTestClient.handle;
import LspTestClient.request;
import LspTestSupport.byteOf;
import LspTestSupport.hasSemanticToken;
import LspTestSupport.semanticTokenLength;
import compiler.core.DynamicJson;
import editor.lsp.ByteOffset;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.LspProtocol;
import runtime.ValueText;

/** Hovers, semantic tokens and diagnostics of physical quantities. */
class LspQuantitiesMain {
	static function main():Void {
		var protocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true)),
			uri = "file:///workspace/QuantitiesLsp.hx",
			source = [
				"import std.units.*;",
				"",
				"/** Screen pixel base dimension. */",
				"dimension Pixel;",
				"",
				"/** Screen pixels. */",
				"abstract Pixels(Float) dimension Pixel {",
				"\t/** Canonical screen pixel (`1 px`). */",
				"\tunit px = 1.0;",
				"\t/** Half pixel (`0.5 px`). */",
				"\tunit halfpx = 0.5;",
				"}",
				"",
				"function beam(width:Length, height:Length):Float {",
				"\tfinal bore = 14mm;",
				"\tfinal power = 400W;",
				"\tfinal sweep = 30deg;",
				"\tfinal torque = 1.27Nm;",
				"\tfinal inertia = width * height * height * height / 12.0;",
				"\tfinal dpi = 96px / 25.4mm;",
				"\treturn (bore / 1m) + (power / 1W) + (sweep / 1rad) + (torque / 1Nm) + (inertia / (1m * 1m * 1m * 1m)) + (dpi / (1px / 1m));",
				"}"
			].join("\n"),
			document = new LspDocument(uri, "/workspace/QuantitiesLsp.hx", 1, source);
		request(protocol, '{"jsonrpc":"2.0","id":910,"method":"initialize","params":{}}');
		handle(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {textDocument: {uri: uri, languageId: "haxe", version: 1, text: source}}
		}));
		var nextId = 911;
		function hoverAt(needle:String, offsetInNeedle:Int = 1):String {
			var idx = byteOf(source, needle);
			if (idx < 0)
				throw 'Missing needle "$needle"';
			var response = request(protocol, DynamicJson.stringify({
				jsonrpc: "2.0",
				id: nextId++,
				method: "textDocument/hover",
				params: {
					textDocument: {uri: uri},
					position: document.position(ByteOffset.of(idx + offsetInNeedle))
				}
			}));
			if (response.result == null || response.result.contents == null)
				throw 'Expected hover for "$needle", got null';
			return ValueText.of(response.result.contents.value);
		}
		function expectContains(label:String, actual:String, expected:String):Void
			if (!actual.contains(expected))
				throw 'Quantity hover "$label": expected "$expected" in:\n$actual';

		// 1. Quantity literal hovers show resolved type, canonical SI value, and unit doc comment.
		var boreHover = hoverAt("14mm");
		expectContains("14mm type+value", boreHover, "Length (0.014 m)");
		expectContains("14mm doc", boreHover, "Millimetre");
		expectContains("400W", hoverAt("400W"), "Power (400 W)");
		expectContains("30deg", hoverAt("30deg"), "Angle (0.523599 rad)");
		expectContains("1.27Nm", hoverAt("1.27Nm"), "Torque (1.27 Nm)");

		// 2. Anonymous sparse TQuantity(dims) expressions show readable canonical dimension notation.
		var inertiaHover = hoverAt("inertia =");
		expectContains("inertia local", inertiaHover, "inertia:Length^4 (m^4)");
		if (inertiaHover.contains("TQuantity"))
			throw 'Inertia hover leaked internal TQuantity enum: $inertiaHover';
		var dpiHover = hoverAt("dpi =");
		expectContains("dpi local", dpiHover, "dpi:Pixel / Length (px / m)");
		var exprSlashHover = hoverAt("96px / 25.4mm", 5);
		expectContains("px / mm expr", exprSlashHover, "Pixel / Length (px / m)");

		// 3. dimension declarations, unit members, and dimension clauses show clean signature + doc comment.
		var dimDeclHover = hoverAt("dimension Pixel;", 11);
		expectContains("dimension Pixel sig", dimDeclHover, "dimension Pixel");
		expectContains("dimension Pixel doc", dimDeclHover, "Screen pixel base dimension.");
		var dimClauseHover = hoverAt("dimension Pixel {", 11);
		expectContains("dimension clause sig", dimClauseHover, "dimension Pixel");
		expectContains("dimension clause doc", dimClauseHover, "Screen pixel base dimension.");
		var unitDeclHover = hoverAt("unit px = 1.0;", 6);
		expectContains("unit px sig", unitDeclHover, "unit px = 1.0 (1 px)");
		expectContains("unit px doc", unitDeclHover, "Canonical screen pixel");
		var halfUnitHover = hoverAt("unit halfpx = 0.5;", 6);
		expectContains("unit halfpx sig", halfUnitHover, "unit halfpx = 0.5 (0.5 px)");
		expectContains("unit halfpx doc", halfUnitHover, "Half pixel");

		// 4. Semantic tokens classify quantity literals as "number" (index 19), dimension/unit keywords as "keyword" (15),
		// dimension name as "type" (1) + declaration (1), and unit name as "property" (9) + declaration|readonly (5).
		var tokensResponse = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: nextId++,
			method: "textDocument/semanticTokens/full",
			params: {textDocument: {uri: uri}}
		}));
		var tokenData:Dynamic = tokensResponse.result.data;
		function expectToken(needle:String, expectedType:Int, expectedModifiers:Int, expectedLen:Int):Void {
			var idx = byteOf(source, needle);
			if (idx < 0)
				throw 'Missing token needle "$needle"';
			var pos:Dynamic = document.position(ByteOffset.of(idx));
			if (!hasSemanticToken(tokenData, pos.line, pos.character, expectedType, expectedModifiers))
				throw 'Expected semantic token for "$needle" at ${pos.line}:${pos.character} type=$expectedType mods=$expectedModifiers';
			var actualLen = semanticTokenLength(tokenData, pos.line, pos.character, expectedType);
			if (actualLen != expectedLen)
				throw 'Expected semantic token length $expectedLen for "$needle", got $actualLen';
		}
		expectToken("14mm", 19, 0, 4);
		expectToken("400W", 19, 0, 4);
		expectToken("30deg", 19, 0, 5);
		expectToken("1.27Nm", 19, 0, 6);
		expectToken("dimension Pixel;", 15, 0, 9);
		var pixelNameIdx = byteOf(source, "dimension Pixel;") + 10;
		var pixelNamePos:Dynamic = document.position(ByteOffset.of(pixelNameIdx));
		if (!hasSemanticToken(tokenData, pixelNamePos.line, pixelNamePos.character, 1, 1))
			throw "Expected semantic token type+declaration for dimension Pixel";
		expectToken("unit px = 1.0;", 15, 0, 4);
		var pxNameIdx = byteOf(source, "unit px = 1.0;") + 5;
		var pxNamePos:Dynamic = document.position(ByteOffset.of(pxNameIdx));
		if (!hasSemanticToken(tokenData, pxNamePos.line, pxNamePos.character, 9, 5))
			throw "Expected semantic token property+declaration+readonly for unit px";

		// 5. Dimensional mismatch diagnostics show clear human-readable names (Length, Torque, Energy, Length^4).
		function expectDiagnostic(label:String, badBody:String, expectedParts:Array<String>):Void {
			var badUri = 'file:///workspace/BadQuant_$nextId.hx',
				badSource = "import std.units.*;\nfunction bad(w:Length, h:Length):Void {\n" + badBody + "\n}\n";
			handle(protocol, DynamicJson.stringify({
				jsonrpc: "2.0",
				method: "textDocument/didOpen",
				params: {textDocument: {uri: badUri, languageId: "haxe", version: 1, text: badSource}}
			}));
			var report = request(protocol, DynamicJson.stringify({
				jsonrpc: "2.0",
				id: nextId++,
				method: "textDocument/diagnostic",
				params: {textDocument: {uri: badUri}}
			}));
			var items:Array<Dynamic> = cast report.result.items;
			if (items.length == 0)
				throw 'Expected diagnostic for "$label", got none';
			var message = ValueText.of(items[0].message);
			for (part in expectedParts)
				if (!message.contains(part))
					throw 'Diagnostic for "$label" missing "$part": $message';
			if (message.contains("Length^4 (Length^4)"))
				throw 'Diagnostic for "$label" duplicated dimension text: $message';
		}
		expectDiagnostic("Length + Angle", "\tfinal x = 14mm + 30deg;", ["Length", "Angle"]);
		expectDiagnostic("Torque + Energy", "\tfinal x = 1.27Nm + 1.27J;", ["Torque", "Energy"]);
		expectDiagnostic("Length^4 + Length",
			"\tfinal inertia = w * h * h * h / 12.0;\n\tfinal x = inertia + 14mm;", ["Length^4", "Length"]);
		println("PASS: LSP answers for physical quantities");
	}
}
