import compiler.core.Diagnostic.CompileError;
import compiler.core.Source.SourceSpan;
import compiler.service.LanguageService;
import std.time.Clock;

class ParserRecoveryFuzzMain {
	static inline final CASES = 72;
	// A mutation may take this many times the analysis of the valid source after a declaration edit, so the bound follows the
	// machine it runs on: a recovery that runs away still fails, while a slow or busy runner does not. The source a mutation
	// leaves is typed as the parser repairs it, as a declaration edit's is typed, not reused as a comment edit's is.
	static inline final MAX_CASE_FACTOR = 200.0;

	static function main():Void {
		var source =
			"class Box { public var value:Int = 0; public function new() {} public function read(scale:Int):Int { if (scale > 0) return value * scale; return 0; } } function helper(value:Int):Int return value; function main():Int { var box:Box = new Box(); var values = [1, 2]; var callback = (item:Int) -> item + 1; box.value; return switch (values[0]) { case 1: callback(helper(41)); default: box.read(1); }; }",
			service = new LanguageService("stdlib");
		service.update("Main.hx", source);
		service.analyze("Main");
		var baselineMs = bestAnalysisMs(service, source, true);
		var maxCaseMs = MAX_CASE_FACTOR * baselineMs;
		var fragments = [";", ")", "}", ",", ".", ":", "=", "(", "[", "?"], totalMs = 0.0, maxMs = 0.0;
		for (caseIndex in 0...CASES) {
			var position = (caseIndex * 37 + 11) % source.byteLength(),
				width = 1 + caseIndex % 3,
				end = Math.trunc(Math.min(source.byteLength(), position + width)),
				mutated = switch caseIndex % 3 {
					case 0: source.utf8Bytes().slice(0, position) + source.utf8Bytes().drop(end);
					case 1: source.utf8Bytes().slice(0,
						position) + fragments[caseIndex % fragments.length] + source.utf8Bytes().drop(position);
					default: source.utf8Bytes().slice(0,
						position) + fragments[caseIndex % fragments.length] + source.utf8Bytes().drop(end);
				};
			// The best of a few analyses: one run can take a collection or a scheduler pause, which says nothing about recovery.
			var elapsed = bestAnalysisMs(service, mutated);
			service.update("Main.hx", mutated);
			try
				service.analyze("Main")
			catch (_:CompileError) {}
			assertQueries(service, mutated, caseIndex);
			totalMs += elapsed;
			if (elapsed > maxMs)
				maxMs = elapsed;
			if (elapsed > maxCaseMs)
				throw 'recovery mutation $caseIndex took ${elapsed}ms, over ${MAX_CASE_FACTOR} times the valid source\'s ${baselineMs}ms';
		}
		service.update("Main.hx", source);
		service.analyze("Main");
		if (service.diagnostics("Main.hx").length != 0 || service.documentSymbols("Main.hx").length == 0)
			throw "restoring valid source did not clear recovery state";
		for (symbol in service.documentSymbols("Main.hx"))
			if (symbol.stale == true)
				throw "restored valid source retained stale symbols";
		println('PASS: $CASES deterministic recovery mutations averaged ${totalMs / CASES}ms, max ${maxMs}ms (valid source ${baselineMs}ms)');
	}

	/**
	 * The shortest of a few analyses of `source`, each with a different trailing declaration (`declared`) or comment so none is a
	 * no-op.
	 */
	static function bestAnalysisMs(service:LanguageService, source:String, declared = false):Float {
		var best = Math.POSITIVE_INFINITY;
		for (round in 0...5) {
			var started = Clock.unixTime();
			service.update("Main.hx",
				source + (declared ? '\nfunction extra$round():Int return $round;' : "\n// " + round));
			try
				service.analyze("Main")
			catch (_:CompileError) {}
			best = Math.min(best, (Clock.unixTime() - started) * 1000.0);
		}
		return best;
	}

	static function assertQueries(service:LanguageService, source:String, caseIndex:Int):Void {
		var length = source.byteLength(),
			diagnostics = service.diagnostics("Main.hx");
		if (diagnostics.length > 20)
			throw 'mutation $caseIndex exceeded the diagnostic budget';
		for (diagnostic in diagnostics)
			assertSpan(diagnostic.span, length, "diagnostic", caseIndex);
		for (symbol in service.documentSymbols("Main.hx"))
			assertSpan(symbol.span, length, "document symbol", caseIndex);
		for (token in service.semanticTokens("Main.hx"))
			assertSpan(token.span, length, "semantic token", caseIndex);
		for (fold in service.foldingRanges("Main.hx"))
			assertSpan(fold.span, length, "fold", caseIndex);
		for (ranges in service.selectionRanges("Main.hx",
			[Math.trunc(Math.min(length, length == 0 ? 0 : (caseIndex * 13) % length))]))
			for (range in ranges)
				assertSpan(range, length, "selection", caseIndex);
		service.complete("Main.hx", length);
		service.hover("Main.hx", length);
		var probe = source.utf8Bytes().lastIndexOf("box");
		if (probe < 0)
			return;
		var definition = service.definition("Main.hx", probe + 1);
		if (definition != null)
			assertSpan(definition.span, length, "definition", caseIndex);
		for (reference in service.references("Main.hx", probe + 1))
			assertSpan(reference.span, length, "reference", caseIndex);
		for (edit in service.rename("Main.hx", probe + 1, "renamed"))
			assertSpan(edit.span, length, "rename", caseIndex);
		for (highlight in service.documentHighlights("Main.hx", probe + 1))
			assertSpan(highlight.span, length, "highlight", caseIndex);
	}

	static function assertSpan(span:SourceSpan, length:Int, kind:String, caseIndex:Int):Void {
		if (span.start < 0 || span.end < span.start || span.end > length)
			throw '$kind span ${span.start}-${span.end} is outside mutation $caseIndex length $length';
	}
}
