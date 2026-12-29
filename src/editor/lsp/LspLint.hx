package editor.lsp;

import compiler.core.CancellationError;
import compiler.core.CancellationToken;
import compiler.core.Source.SourceFile;
import compiler.formatter.FormatToken;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.modules.ModulePath;
import compiler.service.FunctionLambdas;
import compiler.service.ImportOrder;
import compiler.service.ObjectInitializers;
import compiler.service.RedundantArgumentNames;
import compiler.service.RedundantBooleans;
import compiler.service.ResizeToEmpty;
import compiler.service.SharedMutableStatics;
import compiler.service.SourceEdits;
import compiler.service.UnusedImports;
import compiler.service.UnusedImports.ImportTarget;
import compiler.syntax.Ast.AstImport;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.ConditionalCompilation;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import compiler.syntax.Token;
import compiler.syntax.TokenTable;
import editor.lsp.DocumentStore.LspDocument;
import haxe.io.Path;
import lint.BugPreventionLint;
import lint.ClassViewLint;
import lint.ConstructorParamsLint;
import lint.DuplicateBranchLint;
import lint.EscapingMetadataLint;
import lint.LegacyPropertyLint;
import lint.LintCommand;
import lint.LocalBindingLint;
import lint.NanComparisonLint;
import lint.NoUnsafeCastLint;
import lint.NullIdiomsLint;
import lint.ObjectInitShorthandLint;
import lint.PolicyAndMaintainabilityLint;
import lint.PolicyAndMaintainabilityLint.PolicyAstWalker;
import lint.RedundantNewLint;
import lint.ResultTryLint;
import lint.SingleArmSwitchLint;
import lint.StdlibIdiomsLint;
import lint.StdlibIdiomsLint.StdlibFinding;
import lint.StyleIdiomsLint;
import lint.StyleIdiomsLint.StyleFinding;
import lint.UnwrapInTryLint;
import project.PackageManifest;
import project.PackageManifest.LintManifest;
import sys.FileSystem;
import sys.io.File;

/** One byte-offset text edit belonging to a lint quick fix. */
typedef LintEdit = {
	final start:Int;
	final end:Int;
	final newText:String;
}

/** One syntax lint finding for an open LSP document, with its optional quick-fix edits. */
typedef LintFinding = {
	final rule:String;
	final start:Int;
	final end:Int;
	final severity:Int;
	final unnecessary:Bool;
	final message:String;
	final fixTitle:Null<String>;
	final edits:Array<LintEdit>;

	/** False for a fix that changes a type or is one choice among others, which an editor must not apply unasked. */
	final ?preferred:Bool;

	/** False for a rewrite that is offered where nothing is wrong: `haxeon lint` does not report it either. */
	final ?reported:Bool;
}

/** What `LspLint.allFindings` found in one text of a document: `snapshot`, which each edit makes anew. */
private typedef CachedFindings = {
	final uri:String;
	final snapshot:SourceFile;
	final findings:Array<LintFinding>;
}

private typedef LintRoot = {
	final path:String;
	final packagePrefix:Null<String>;
}

private class RecordingEdits extends SourceEdits {
	public final recorded:Array<LintEdit> = [];

	public function new(file:SourceFile)
		super(file);

	public override function replace(start:Int, end:Int, text:String):Void {
		super.replace(start, end, text);
		recorded.push({start: start, end: end, newText: text});
	}
}

/**
 * Live fast syntax linting and quick-fix code actions for the Haxeon LSP server.
 *
 * Respects `[lint]` in the nearest `haxeon.toml` (falling back to `LintManifest.DEFAULT_RULES`) and per-file
 * `// @lint:off RULE` directives. Never throws on partial or unparseable buffers while typing.
 */
@:allow(editor.lsp)
class LspLint {
	public static final EMPTY_FINDINGS:Array<LintFinding> = [];

	/** How many documents' findings are kept: those an editor shows side by side, and a few it goes back to. */
	static inline final CACHED_DOCUMENTS = 16;

	/** The findings of the documents asked for last, the latest at the end (`allFindings`). */
	final cached:Array<CachedFindings> = [];

	/** How many times the rules ran, for the tests of the cache. */
	public var analyses(default, null) = 0;

	/** Called as a pass starts, for the tests of its cancelling. */
	var beforeRules:Null<() -> Void> = null;

	final stdlib:Null<String>;
	final openText:Null<(String) -> Null<String>>;

	public function new(?stdlib:String, ?openText:(String) -> Null<String>) {
		this.stdlib = stdlib;
		this.openText = openText;
	}

	/**
	 * Runs all active fast syntax lint rules on `document`'s current text (including unsaved buffer text). Cancelling `token` gives
	 * the pass up between two rules (`CancellationError`), and nothing of it is kept.
	 */
	public function findings(document:LspDocument, ?token:CancellationToken):Array<LintFinding>
		return allFindings(document, token).filter(finding -> finding.reported != false);

	/**
	 * Drops the findings kept, for `allFindings` to find them again: what they were found from changed. Findings read the
	 * document, the manifests above it and the modules it imports, open or on disk, so an edit of any file drops them all.
	 */
	public function invalidate():Void
		cached.truncate(0);

	/**
	 * `findings`, and the rewrites offered without one, kept for the document's text until `invalidate`: the editor asks for the
	 * code actions at each move of the cursor.
	 */
	function allFindings(document:LspDocument, ?token:CancellationToken):Array<LintFinding> {
		for (index in 0...cached.length)
			if (cached[index].uri == document.uri) {
				var known = cached[index];
				cached.splice(index, 1);
				if (known.snapshot != document.snapshot)
					break;
				cached.push(known);
				return known.findings;
			}
		var findings = findAll(document, token);
		cached.push({uri: document.uri, snapshot: document.snapshot, findings: findings});
		if (cached.length > CACHED_DOCUMENTS)
			cached.shift();
		return findings;
	}

	function findAll(document:LspDocument, ?token:CancellationToken):Array<LintFinding> {
		proceed(token);
		analyses++;
		var started = beforeRules;
		if (started != null)
			started();
		// Lint rules only return Int byte offsets; discard transient SourceFiles registered while lexing/parsing.
		var mark = SourceFile.registrationMark();
		try {
			var found = analyze(document.path, document.source, document.snapshot, token);
			SourceFile.discardRegistrationsSince(mark, document.snapshot);
			return found;
		} catch (cancelled:CancellationError) {
			SourceFile.discardRegistrationsSince(mark, document.snapshot);
			throw cancelled;
		} catch (_:haxe.Exception) {
			SourceFile.discardRegistrationsSince(mark, document.snapshot);
			return [];
		}
	}

	/**
	 * Returns `quickfix` CodeAction JSON objects for fixable lint findings overlapping `[start, end]`, and for the rewrites the
	 * active rules offer without a finding.
	 */
	public function codeActions(document:LspDocument, start:Int, end:Int, ?token:CancellationToken):Array<Dynamic> {
		var result:Array<Dynamic> = [];
		for (finding in allFindings(document, token)) {
			if (finding.fixTitle == null || finding.edits.length == 0)
				continue;
			if (finding.start <= end && finding.end >= start)
				result.push(codeActionJson(document.snapshot, document.uri, finding));
		}
		return result;
	}

	/** Converts a `LintFinding` into an LSP `Diagnostic` JSON object. */
	public static function diagnosticJson(file:SourceFile, finding:LintFinding):Dynamic {
		var json:Dynamic = {
			range: LspProtocol.sourceRange(file, finding.start, finding.end),
			severity: finding.severity,
			code: finding.rule,
			source: "haxeon-lint",
			message: finding.message
		};
		if (finding.unnecessary)
			json.tags = [1];
		return json;
	}

	/** Converts a fixable `LintFinding` into an LSP `CodeAction` (`quickfix`) JSON object. */
	public static function codeActionJson(file:SourceFile, uri:String, finding:LintFinding):Dynamic {
		var textEdits = [
			for (edit in finding.edits)
				{
					range: LspProtocol.sourceRange(file, edit.start, edit.end),
					newText: edit.newText
				}
		];
		var changes:Dynamic = {};
		Reflect.setField(changes, uri, textEdits);
		return {
			title: finding.fixTitle,
			kind: "quickfix",
			diagnostics: finding.reported == false ? [] : [diagnosticJson(file, finding)],
			isPreferred: finding.preferred != false,
			edit: {changes: changes}
		};
	}

	function analyze(path:String, source:String, file:SourceFile, ?token:CancellationToken):Array<LintFinding> {
		var active = activeRulesFor(path);
		for (rule in LintCommand.rulesOff(source).keys())
			active.remove(rule);
		if (!active.keys().hasNext())
			return [];
		var checkUnused = active.exists("unused-imports"),
			checkOrder = active.exists("import-order"),
			checkArguments = active.exists("redundant-argument-name"),
			checkLambdas = active.exists("function-lambda"),
			checkResize = active.exists("resize-to-empty"),
			checkBooleans = active.exists("redundant-boolean"),
			checkInitializers = active.exists("object-initializer"),
			checkStatics = active.exists("shared-mutable-static"),
			checkClassViews = active.exists("class-view"),
			checkFinals = active.exists("prefer-final"),
			checkShadows = active.exists("shadowed-local"),
			checkLegacyProperties = active.exists("legacy-property"),
			checkRedundantNew = active.exists("redundant-new"),
			checkEscapingMetadata = active.exists("escaping-metadata"),
			checkObjectInitShorthand = active.exists("object-init-shorthand"),
			checkConstructorParams = active.exists("constructor-params"),
			checkSingleArmSwitch = active.exists("single-arm-switch"),
			checkResultTry = active.exists("result-try"),
			checkUnsafeCasts = active.exists("no-unsafe-cast"),
			checkNanComparison = active.exists("nan-comparison"),
			checkDuplicateBranch = active.exists("duplicate-branch"),
			checkNullCoalesce = active.exists("prefer-null-coalesce"),
			checkSafeNav = active.exists("prefer-safe-navigation"),
			checkSingleVar = active.exists("single-declarator-per-var"),
			checkModernFnType = active.exists("modern-function-type"),
			checkStdlibMethods = active.exists("prefer-stdlib-methods"),
			checkInlineFinal = active.exists("prefer-inline-final"),
			checkRedundantOptParam = active.exists("redundant-optional-param"),
			checkSamePkgImport = active.exists("redundant-same-package-import"),
			checkQualifiedName = active.exists("redundant-qualified-name"),
			checkArrayPredicates = active.exists("prefer-array-predicate-helpers"),
			checkStdComparison = active.exists("prefer-std-comparison"),
			checkMapKvIter = active.exists("prefer-map-key-value-iter"),
			checkMapDoubleLookup = active.exists("map-double-lookup"),
			checkRedundantElse = active.exists("redundant-else-after-jump"),
			checkMathSqrt = active.exists("prefer-math-sqrt"),
			checkInlineArrayContains = active.exists("inline-array-contains"),
			checkOrphanedDoc = active.exists("orphaned-doc-comment"),
			checkUnusedParam = active.exists("unused-parameter"),
			checkMutateIter = active.exists("mutate-collection-during-iteration"),
			checkIdentityTernary = active.exists("identity-ternary"),
			checkControlBraces = active.exists("consistent-control-braces"),
			checkMixedLogical = active.exists("mixed-logical-operators"),
			checkNoPrivateAccess = active.exists("no-private-access"),
			checkNoAccessEscape = active.exists("no-access-escape"),
			checkNoAllowEscape = active.exists("no-allow-escape"),
			checkNoUnwrap = active.exists("no-unwrap"),
			checkNoCheckedCast = active.exists("no-checked-cast"),
			checkNoNestedTernary = active.exists("no-nested-ternary"),
			checkNoWildcardImport = active.exists("no-wildcard-import"),
			checkNoChainedAssign = active.exists("no-chained-assignment"),
			checkMaxParams = active.exists("max-parameters"),
			checkMaxFnLines = active.exists("max-function-lines"),
			checkMaxNesting = active.exists("max-nesting-depth"),
			checkSentinelExtrema = active.exists("sentinel-extrema-literal");
		var result:Array<LintFinding> = [];
		var programs:Map<String, Null<AstProgram>> = [];
		var roots = (checkUnused || checkOrder || checkUnsafeCasts) ? rootsFor(path, source) : [];
		var resolve = (importPath:String) -> resolveImport(roots, programs, importPath, token);

		proceed(token);
		if (checkUnused) {
			var tokens:Null<Array<Token>> = try new Lexer(file).tokenize() catch (_:haxe.Exception) null;
			if (tokens != null) {
				var unused = try UnusedImports.find(TokenTable.ofTokens(tokens), resolve) catch (_:haxe.Exception) [];
				for (item in unused) {
					var recorder = new RecordingEdits(file);
					try
						recorder.removeStatement(item.start, item.end)
					catch (_:haxe.Exception) {}
					result.push({
						rule: "unused-imports",
						start: item.start,
						end: item.end,
						severity: 4,
						unnecessary: true,
						message: 'unused import ${item.path}',
						fixTitle: recorder.recorded.length > 0 ? 'Remove unused import ${item.path}' : null,
						edits: recorder.recorded
					});
				}
			}
		}

		proceed(token);
		if (checkOrder) {
			var orderTokens:Null<Array<Token>> = try ImportOrder.tokens(path, source) catch (_:haxe.Exception) null;
			if (orderTokens != null) {
				var unordered = try ImportOrder.find(source, orderTokens, resolve)
					.filter(block -> block.sorted != null) catch (_:haxe.Exception) [];
				for (block in unordered) {
					var sorted = block.sorted;
					result.push({
						rule: "import-order",
						start: block.start,
						end: block.end,
						severity: 2,
						unnecessary: false,
						message: "imports not in order",
						fixTitle: sorted != null ? "Sort imports" : null,
						edits: sorted != null ? [{start: block.start, end: block.end, newText: sorted}] : []
					});
				}
			}
		}

		var needsCode = checkArguments || checkResize || checkBooleans || checkInitializers || checkStatics
			|| checkClassViews
			|| checkLegacyProperties || checkRedundantNew || checkEscapingMetadata || checkObjectInitShorthand
			|| checkConstructorParams || checkSingleArmSwitch || checkResultTry || checkUnsafeCasts
			|| checkSingleVar || checkModernFnType || checkInlineFinal || checkRedundantOptParam
			|| checkSamePkgImport || checkQualifiedName || checkRedundantElse || checkControlBraces
			|| checkNoPrivateAccess || checkNoAccessEscape || checkNoAllowEscape || checkNoWildcardImport;
		proceed(token);
		var code:Null<Array<FormatToken>> = needsCode
			? (try FormatTokenTools.code(path, source) catch (_:haxe.Exception) null) : null;

		if (code != null) {
			proceed(token);
			if (checkArguments)
				for (item in (try RedundantArgumentNames.find(code) catch (_:haxe.Exception) []))
					result.push({
						rule: "redundant-argument-name",
						start: item.start,
						end: item.removeEnd,
						severity: 2,
						unnecessary: false,
						message: 'argument "${item.name}: ${item.name}" is "${item.name}:"',
						fixTitle: 'Use shorthand "${item.name}:"',
						edits: [{start: item.removeStart, end: item.removeEnd, newText: ""}]
					});

			proceed(token);
			if (checkResize)
				for (call in (try ResizeToEmpty.find(code) catch (_:haxe.Exception) []))
					result.push({
						rule: "resize-to-empty",
						start: call.start,
						end: call.end,
						severity: 2,
						unnecessary: false,
						message: '"resize(0)" empties the array; it is written "truncate(0)"',
						fixTitle: 'Replace "resize(0)" with "truncate(0)"',
						edits: [{start: call.start, end: call.end, newText: "truncate"}]
					});

			proceed(token);
			if (checkBooleans)
				for (item in (try RedundantBooleans.find(code, source) catch (_:haxe.Exception) []))
					result.push({
						rule: "redundant-boolean",
						start: item.replaceStart,
						end: item.replaceEnd,
						severity: 2,
						unnecessary: false,
						message: item.message,
						fixTitle: 'Replace with "${item.replacement}"',
						edits: [{start: item.replaceStart, end: item.replaceEnd, newText: item.replacement}]
					});

			proceed(token);
			if (checkInitializers)
				for (item in (try ObjectInitializers.find(code, source) catch (_:haxe.Exception) []))
					result.push({
						rule: "object-initializer",
						start: item.start,
						end: item.replaceEnd,
						severity: 2,
						unnecessary: false,
						message: '"${item.name}" has ${item.count} field assignments after new; write an object initializer',
						fixTitle: 'Convert "${item.name}" to object initializer',
						edits: [{start: item.replaceStart, end: item.replaceEnd, newText: item.replacement}]
					});

			proceed(token);
			if (checkClassViews)
				for (item in (try ClassViewLint.find(code) catch (_:haxe.Exception) []))
					result.push({
						rule: "class-view",
						start: item.start,
						end: clampEnd(file, item.start + item.name.length),
						severity: 2,
						unnecessary: false,
						message: ClassViewLint.message(item),
						fixTitle: null,
						edits: []
					});

			proceed(token);
			if (checkStatics)
				for (shared in (try SharedMutableStatics.find(code) catch (_:haxe.Exception) []))
					result.push({
						rule: "shared-mutable-static",
						start: shared.start,
						end: clampEnd(file, shared.start + shared.name.length),
						severity: 2,
						unnecessary: false,
						message: SharedMutableStatics.message(shared),
						fixTitle: null,
						edits: []
					});

			proceed(token);
			if (checkLegacyProperties) {
				var legacyProperties = try LegacyPropertyLint.find(code) catch (_:haxe.Exception) [];
				if (legacyProperties.length > 0) {
					var recorder = new RecordingEdits(file);
					try
						LegacyPropertyLint.applyFixes(recorder, code, source)
					catch (_:haxe.Exception) {}
					var title = legacyProperties.length == 1
						? 'Convert legacy property "${legacyProperties[0].name}"'
						: "Convert legacy properties";
					for (prop in legacyProperties) {
						var propEnd = legacyPropertyEnd(code, prop.start, file);
						result.push({
							rule: "legacy-property",
							start: prop.start,
							end: propEnd,
							severity: 2,
							unnecessary: false,
							message: 'legacy property "${prop.name}(${prop.read}, ${prop.write})"; ${prop.suggestion}',
							fixTitle: recorder.recorded.length > 0 ? title : null,
							edits: recorder.recorded
						});
					}
				}
			}

			proceed(token);
			if (checkRedundantNew)
				for (item in (try RedundantNewLint.find(code, source) catch (_:haxe.Exception) []))
					result.push({
						rule: "redundant-new",
						start: item.start,
						end: clampEnd(file, item.start + "new".length),
						severity: 2,
						unnecessary: false,
						message: 'redundant "new" before "${item.typeName}"; omit "new"',
						fixTitle: 'Remove redundant "new"',
						edits: [{start: item.removeStart, end: item.removeEnd, newText: ""}]
					});

			proceed(token);
			if (checkEscapingMetadata)
				for (item in (try EscapingMetadataLint.find(code) catch (_:haxe.Exception) []))
					result.push({
						rule: "escaping-metadata",
						start: item.replaceStart,
						end: item.replaceEnd,
						severity: 2,
						unnecessary: false,
						message: '"@:escaping" on parameter "${item.paramName}" is written "escaping"',
						fixTitle: 'Replace "@:escaping" with "escaping"',
						edits: [{start: item.replaceStart, end: item.replaceEnd, newText: item.replacement}]
					});

			proceed(token);
			if (checkObjectInitShorthand)
				for (item in (try ObjectInitShorthandLint.find(code, source) catch (_:haxe.Exception) []))
					result.push({
						rule: "object-init-shorthand",
						start: item.start,
						end: item.removeEnd,
						severity: 2,
						unnecessary: false,
						message: 'object initializer field "${item.field} = ${item.field}" is written "${item.field}"',
						fixTitle: 'Use shorthand "${item.field}"',
						edits: [{start: item.removeStart, end: item.removeEnd, newText: ""}]
					});

			proceed(token);
			if (checkConstructorParams)
				for (item in (try ConstructorParamsLint.find(path, source, code) catch (_:haxe.Exception) [])) {
					var recorder = new RecordingEdits(file);
					try
						ConstructorParamsLint.applyFixes(recorder, [item])
					catch (_:haxe.Exception) {}
					result.push({
						rule: "constructor-params",
						start: item.fieldStart,
						end: item.fieldEnd,
						severity: 2,
						unnecessary: false,
						message: 'field "${item.field}" assigned in constructor can be a constructor parameter "${item.suggestion}"',
						fixTitle: recorder.recorded.length > 0
							? 'Promote "${item.field}" to constructor parameter' : null,
						edits: recorder.recorded
					});
				}

			proceed(token);
			if (checkSingleArmSwitch)
				for (item in (try SingleArmSwitchLint.find(path, source, code, true) catch (_:haxe.Exception) []))
					result.push({
						rule: "single-arm-switch",
						start: item.replaceStart,
						end: item.replaceEnd,
						severity: 2,
						unnecessary: false,
						message: 'single-arm switch can be written "if (${item.condition})"',
						fixTitle: 'Convert switch to "if (${item.condition})"${item.hasElse ? ' with an "else"' : ""}',
						edits: [{start: item.replaceStart, end: item.replaceEnd, newText: item.replacement}],
						preferred: !item.hasElse,
						reported: !item.hasElse
					});

			proceed(token);
			if (checkUnsafeCasts)
				unsafeCasts(result, code, source, file, resolve);

			proceed(token);
			if (checkResultTry)
				for (item in (try ResultTryLint.find(path, source, code) catch (_:haxe.Exception) []))
					result.push({
						rule: "result-try",
						start: item.replaceStart,
						end: item.replaceEnd,
						severity: 2,
						unnecessary: false,
						message: 'Result propagation switch can be written "${item.replacement}"',
						fixTitle: 'Replace switch with "${item.replacement}"',
						edits: [{start: item.replaceStart, end: item.replaceEnd, newText: item.replacement}]
					});

			proceed(token);
			if (checkSingleVar)
				for (item in (try StyleIdiomsLint.findSingleDeclaratorPerVar(code, source) catch (_:haxe.Exception) []))
					pushStyleFinding(result, file, "single-declarator-per-var", item,
						"Split into one variable per declaration");

			proceed(token);
			if (checkModernFnType)
				for (item in (try StyleIdiomsLint.findModernFunctionType(code, source) catch (_:haxe.Exception) []))
					pushStyleFinding(result, file, "modern-function-type", item,
						"Convert to parenthesized function type");

			proceed(token);
			if (checkInlineFinal)
				for (item in (try StyleIdiomsLint.findPreferInlineFinal(code) catch (_:haxe.Exception) []))
					pushStyleFinding(result, file, "prefer-inline-final", item, 'Replace "var" with "final"');

			proceed(token);
			if (checkRedundantOptParam)
				for (item in (try StyleIdiomsLint.findRedundantOptionalParam(code, source) catch (_:haxe.Exception) []))
					pushStyleFinding(result, file, "redundant-optional-param", item,
						"Remove redundant optionality marker");

			proceed(token);
			if (checkSamePkgImport)
				for (item in (try StyleIdiomsLint.findRedundantSamePackageImports(code, source, path)
					catch (_:haxe.Exception) [])) {
					var recorder = new RecordingEdits(file);
					for (edit in item.edits)
						try
							recorder.removeStatement(edit.start, edit.end)
						catch (_:haxe.Exception) {}
					result.push({
						rule: "redundant-same-package-import",
						start: item.start,
						end: item.edits.length > 0 ? item.edits[0].end : clampEnd(file, item.start + 6),
						severity: 4,
						unnecessary: true,
						message: item.message,
						fixTitle: recorder.recorded.length > 0 ? "Remove redundant same-package import" : null,
						edits: recorder.recorded
					});
				}

			proceed(token);
			if (checkQualifiedName)
				for (item in (try StyleIdiomsLint.findRedundantQualifiedNames(code,
					source) catch (_:haxe.Exception) []))
					pushStyleFinding(result, file, "redundant-qualified-name", item, "Use imported short name");

			proceed(token);
			if (checkRedundantElse)
				for (item in (try StyleIdiomsLint.findRedundantElseAfterJump(code, source) catch (_:haxe.Exception) []))
					pushStyleFinding(result, file, "redundant-else-after-jump", item, 'Remove redundant "else"');

			proceed(token);
			if (checkControlBraces)
				for (item in (try BugPreventionLint.findConsistentControlBraces(code, source)
					catch (_:haxe.Exception) []))
					result.push({
						rule: "consistent-control-braces",
						start: item.start,
						end: item.edits.length > 0 ? item.edits[item.edits.length - 1].end
							: clampEnd(file, item.start + 2),
						severity: 2,
						unnecessary: false,
						message: item.message,
						fixTitle: item.edits.length > 0 ? 'Wrap body in "{ ... }"' : null,
						edits: [for (e in item.edits) {start: e.start, end: e.end, newText: e.text}]
					});

			proceed(token);
			if (checkNoPrivateAccess)
				for (item in (try PolicyAndMaintainabilityLint.findNoPrivateAccess(code) catch (_:haxe.Exception) []))
					pushDiagnosticOnly(result, file, "no-private-access", item.start, item.message);

			proceed(token);
			if (checkNoAccessEscape)
				for (item in (try PolicyAndMaintainabilityLint.findNoAccessEscape(code) catch (_:haxe.Exception) []))
					pushDiagnosticOnly(result, file, "no-access-escape", item.start, item.message);

			proceed(token);
			if (checkNoAllowEscape)
				for (item in (try PolicyAndMaintainabilityLint.findNoAllowEscape(code) catch (_:haxe.Exception) []))
					pushDiagnosticOnly(result, file, "no-allow-escape", item.start, item.message);

			proceed(token);
			if (checkNoWildcardImport)
				for (item in (try PolicyAndMaintainabilityLint.findNoWildcardImport(code) catch (_:haxe.Exception) []))
					pushDiagnosticOnly(result, file, "no-wildcard-import", item.start, item.message);
		}

		proceed(token);
		if (checkOrphanedDoc)
			for (item in (try BugPreventionLint.findOrphanedDocComments(path, source) catch (_:haxe.Exception) []))
				pushDiagnosticOnly(result, file, "orphaned-doc-comment", item.start, item.message);

		var needsAst = checkNanComparison || checkDuplicateBranch || checkNullCoalesce || checkSafeNav
			|| checkStdlibMethods || checkArrayPredicates || checkStdComparison || checkMapKvIter
			|| checkMapDoubleLookup || checkMathSqrt || checkInlineArrayContains || checkUnusedParam
			|| checkMutateIter || checkIdentityTernary || checkMixedLogical || checkNoUnwrap
			|| checkNoCheckedCast || checkNoNestedTernary || checkNoChainedAssign || checkMaxParams
			|| checkSentinelExtrema;
		proceed(token);
		var astProgram = needsAst ? UnwrapInTryLint.parseProgram(file) : null;
		if (astProgram != null) {
			proceed(token);
			if (checkNanComparison)
				for (item in (try NanComparisonLint.findInProgram(astProgram) catch (_:haxe.Exception) []))
					pushDiagnosticOnly(result, file, "nan-comparison", item.start, NanComparisonLint.message(item));

			proceed(token);
			if (checkDuplicateBranch)
				for (item in (try DuplicateBranchLint.findInProgram(astProgram) catch (_:haxe.Exception) []))
					pushDiagnosticOnly(result, file, "duplicate-branch", item.start, item.message);

			proceed(token);
			if (checkNullCoalesce || checkSafeNav) {
				var nullIdioms = try NullIdiomsLint.findInProgram(file, astProgram, checkNullCoalesce, checkSafeNav)
					catch (_:haxe.Exception) {coalesce: [], safeNav: []};
				for (item in nullIdioms.coalesce)
					result.push({
						rule: "prefer-null-coalesce",
						start: item.replaceStart,
						end: item.replaceEnd,
						severity: 2,
						unnecessary: false,
						message: item.message,
						fixTitle: 'Replace with "${item.replacement}"',
						edits: [{start: item.replaceStart, end: item.replaceEnd, newText: item.replacement}]
					});
				for (item in nullIdioms.safeNav)
					result.push({
						rule: "prefer-safe-navigation",
						start: item.replaceStart,
						end: item.replaceEnd,
						severity: 2,
						unnecessary: false,
						message: item.message,
						fixTitle: 'Replace with "${item.replacement}"',
						edits: [{start: item.replaceStart, end: item.replaceEnd, newText: item.replacement}]
					});
			}

			proceed(token);
			if (checkStdlibMethods || checkArrayPredicates || checkStdComparison || checkMapKvIter
				|| checkMapDoubleLookup || checkMathSqrt || checkInlineArrayContains) {
				var stdlibWalk:Null<StdlibIdiomsLint> = try StdlibIdiomsLint.findInProgram(file, astProgram,
					checkStdlibMethods, checkArrayPredicates, checkStdComparison, checkMapKvIter, checkMathSqrt,
					checkInlineArrayContains, checkMapDoubleLookup) catch (_:haxe.Exception) null;
				if (stdlibWalk != null) {
					for (item in stdlibWalk.stdlibFindings)
						pushStdlibFinding(result, file, "prefer-stdlib-methods", item);
					for (item in stdlibWalk.predicateFindings)
						pushStdlibFinding(result, file, "prefer-array-predicate-helpers", item);
					for (item in stdlibWalk.comparisonFindings)
						pushStdlibFinding(result, file, "prefer-std-comparison", item);
					for (item in stdlibWalk.mapKvFindings)
						pushStdlibFinding(result, file, "prefer-map-key-value-iter", item);
					for (item in stdlibWalk.mapDoubleLookupFindings)
						pushDiagnosticOnly(result, file, "map-double-lookup", item.start, item.message);
					for (item in stdlibWalk.sqrtFindings)
						pushStdlibFinding(result, file, "prefer-math-sqrt", item);
					for (item in stdlibWalk.inlineContainsFindings)
						pushStdlibFinding(result, file, "inline-array-contains", item);
				}
			}

			proceed(token);
			if (checkUnusedParam)
				for (item in (try BugPreventionLint.findUnusedParameters(astProgram, file) catch (_:haxe.Exception) []))
					pushDiagnosticOnly(result, file, "unused-parameter", item.start, item.message);

			proceed(token);
			if (checkMutateIter || checkIdentityTernary || checkMixedLogical) {
				var bugWalk = try BugPreventionLint.findInProgram(file, astProgram, checkMutateIter,
					checkIdentityTernary, checkMixedLogical)
					catch (_:haxe.Exception) {mutateIter: [], identityTernary: [], mixedLogical: []};
				for (item in bugWalk.mutateIter)
					pushDiagnosticOnly(result, file, "mutate-collection-during-iteration", item.start, item.message);
				for (item in bugWalk.identityTernary)
					pushDiagnosticOnly(result, file, "identity-ternary", item.start, item.message);
				for (item in bugWalk.mixedLogical)
					if (item.replaceStart != null && item.replaceEnd != null && item.replacement != null)
						result.push({
							rule: "mixed-logical-operators",
							start: item.replaceStart,
							end: item.replaceEnd,
							severity: 2,
							unnecessary: false,
							message: item.message,
							fixTitle: "Add clarifying parentheses",
							edits: [{start: item.replaceStart, end: item.replaceEnd, newText: item.replacement}]
						});
					else
						pushDiagnosticOnly(result, file, "mixed-logical-operators", item.start, item.message);
			}

			proceed(token);
			if (checkNoUnwrap || checkNoCheckedCast || checkNoNestedTernary || checkNoChainedAssign || checkMaxParams
				|| checkMaxFnLines || checkMaxNesting || checkSentinelExtrema) {
				var policyWalk:Null<PolicyAstWalker> = try
					PolicyAndMaintainabilityLint.findInProgram(file,
					astProgram, checkNoUnwrap, checkNoCheckedCast, checkNoNestedTernary, checkNoChainedAssign,
					checkMaxParams, checkSentinelExtrema, checkMaxFnLines,
					checkMaxNesting) catch (_:haxe.Exception) null;
				if (policyWalk != null) {
					for (item in policyWalk.unwraps)
						pushDiagnosticOnly(result, file, "no-unwrap", item.start, item.message);
					for (item in policyWalk.checkedCasts)
						pushDiagnosticOnly(result, file, "no-checked-cast", item.start, item.message);
					for (item in policyWalk.nestedTernaries)
						pushDiagnosticOnly(result, file, "no-nested-ternary", item.start, item.message);
					for (item in policyWalk.chainedAssigns)
						if (item.replaceStart != null && item.replaceEnd != null && item.replacement != null)
							result.push({
								rule: "no-chained-assignment",
								start: item.replaceStart,
								end: item.replaceEnd,
								severity: 2,
								unnecessary: false,
								message: item.message,
								fixTitle: "Split into separate assignment statements",
								edits: [{start: item.replaceStart, end: item.replaceEnd, newText: item.replacement}]
							});
						else
							pushDiagnosticOnly(result, file, "no-chained-assignment", item.start, item.message);
					for (item in policyWalk.maxParams)
						pushDiagnosticOnly(result, file, "max-parameters", item.start, item.message);
					for (item in policyWalk.maxFunctionLines)
						pushDiagnosticOnly(result, file, "max-function-lines", item.start, item.message);
					for (item in policyWalk.maxNestingDepth)
						pushDiagnosticOnly(result, file, "max-nesting-depth", item.start, item.message);
					for (item in policyWalk.sentinelExtremas)
						pushDiagnosticOnly(result, file, "sentinel-extrema-literal", item.start, item.message);
				}
			}
		}

		proceed(token);
		if (checkLambdas)
			for (lambda in (try FunctionLambdas.find(path, source) catch (_:haxe.Exception) []))
				result.push({
					rule: "function-lambda",
					start: lambda.start,
					end: lambda.bodyStart,
					severity: 2,
					unnecessary: false,
					message: FunctionLambdas.message(lambda),
					fixTitle: lambda.proven ? 'Convert to arrow lambda' : null,
					edits: lambda.proven
						? [{start: lambda.start, end: lambda.bodyStart, newText: lambda.arrowHead}] : []
				});

		proceed(token);
		if (checkFinals || checkShadows) {
			var bindings = try LocalBindingLint.find(path, source, checkShadows) catch (_:haxe.Exception) null;
			if (bindings != null) {
				if (checkFinals)
					for (candidate in bindings.finals)
						result.push({
							rule: "prefer-final",
							start: candidate.start,
							end: clampEnd(file, candidate.start + "var".length),
							severity: 2,
							unnecessary: false,
							message: LocalBindingLint.finalMessage(candidate),
							fixTitle: 'Declare as "final"',
							edits: [{
								start: candidate.start,
								end: clampEnd(file, candidate.start + "var".length),
								newText: "final"
							}]
						});
				if (checkShadows)
					for (index in 0...bindings.shadows.length) {
						var shadow = bindings.shadows[index], rename = bindings.renames[index];
						result.push({
							rule: "shadowed-local",
							start: shadow.start,
							end: clampEnd(file, shadow.start + shadow.name.length),
							severity: 2,
							unnecessary: false,
							message: '${shadow.what} "${shadow.name}" shadows the ${shadow.outerWhat} '
								+ 'declared on line ${file.lineAt(shadow.outerStart)}',
							fixTitle: rename.replacement == null ? null : 'Rename to "${rename.replacement}"',
							edits: [
								for (edit in rename.edits)
									{start: edit.start, end: edit.end, newText: edit.text}
							]
						});
					}
			}
		}

		// A rule cancelled while it read an import found nothing there: what is returned was found to the end.
		proceed(token);
		result.sort((left, right) -> left.start != right.start ? left.start - right.start : Reflect.compare(left.rule,
			right.rule));
		return result;
	}

	/** Gives up the pass (`CancellationError`) once `token` is cancelled: called before each rule, and before a text is parsed. */
	static inline function proceed(token:Null<CancellationToken>):Void
		if (token != null)
			token.check();

	/** Adds the unsafe casts of `source`, each with a safe cast as its fix where `NoUnsafeCastLint.fix` gives one. */
	static function unsafeCasts(result:Array<LintFinding>, code:Array<FormatToken>, source:String, file:SourceFile,
			resolve:(String) -> Null<ImportTarget>):Void {
		var program = UnwrapInTryLint.parseProgram(file);
		if (program == null)
			return;
		var imports = program.imports;
		for (item in (try NoUnsafeCastLint.findInProgram(program) catch (_:haxe.Exception) [])) {
			var fix = try NoUnsafeCastLint.fix(item, program, code, source,
				name -> !importsErasedType(imports, name, resolve)) catch (_:haxe.Exception) null;
			result.push({
				rule: "no-unsafe-cast",
				start: fix == null ? item.start : fix.start,
				end: fix == null ? item.end : fix.end,
				severity: 2,
				unnecessary: false,
				message: "Unchecked untyped cast; use the checked cast(expr, Type), expr as? Type or explicit typing instead",
				fixTitle: fix == null ? null : 'Replace with safe cast "as? ${fix.type}"'
					+ (fix.wasNullable ? "" : ' (Null<${fix.type}>: null for another type)'),
				edits: fix == null ? [] : [{start: fix.start, end: fix.end, newText: fix.replacement}],
				preferred: false
			});
		}
	}

	/** Whether an import brings in `name` as an abstract or typedef, which a value cannot be tested against at run time. */
	static function importsErasedType(imports:Array<AstImport>, name:String,
			resolve:(String) -> Null<ImportTarget>):Bool {
		for (item in imports) {
			var last = item.path.substr(item.path.lastIndexOf(".") + 1);
			if ((item.alias ?? last) != name)
				continue;
			var target = resolve(item.path);
			if (target != null)
				for (declarations in [
					[for (alias in target.program.aliases) alias.name],
					[for (declaration in target.program.abstracts) declaration.name]
				])
					if (declarations.contains(last))
						return true;
		}
		return false;
	}

	static function clampEnd(file:SourceFile, offset:Int):Int
		return offset > file.bytes.length ? file.bytes.length : offset;

	static function pushDiagnosticOnly(result:Array<LintFinding>, file:SourceFile, rule:String, start:Int,
			message:String):Void {
		result.push({
			rule: rule,
			start: start,
			end: clampEnd(file, start + 1),
			severity: 2,
			unnecessary: false,
			message: message,
			fixTitle: null,
			edits: []
		});
	}

	static function pushStyleFinding(result:Array<LintFinding>, file:SourceFile, rule:String,
			item:StyleFinding, fixTitle:String):Void {
		var end = item.edits.length > 0 ? item.edits[item.edits.length - 1].end : clampEnd(file, item.start + 1);
		result.push({
			rule: rule,
			start: item.start,
			end: end > item.start ? end : clampEnd(file, item.start + 1),
			severity: 2,
			unnecessary: false,
			message: item.message,
			fixTitle: item.edits.length > 0 ? fixTitle : null,
			edits: [for (e in item.edits) {start: e.start, end: e.end, newText: e.text}]
		});
	}

	static function pushStdlibFinding(result:Array<LintFinding>, file:SourceFile, rule:String,
			item:StdlibFinding):Void {
		var rep = item.replacement;
		result.push({
			rule: rule,
			start: item.replaceStart >= 0 ? item.replaceStart : item.start,
			end: item.replaceEnd > item.start ? item.replaceEnd : clampEnd(file, item.start + 1),
			severity: 2,
			unnecessary: false,
			message: item.message,
			fixTitle: rep != null ? 'Replace with "$rep"' : null,
			edits: rep != null ? [{start: item.replaceStart, end: item.replaceEnd, newText: rep}] : []
		});
	}

	static function legacyPropertyEnd(code:Array<FormatToken>, start:Int, file:SourceFile):Int {
		for (index in 0...code.length)
			if (code[index].start == start && index + 6 < code.length)
				return code[index + 6].end;
		return clampEnd(file, start + "var".length);
	}

	/** Resolves active lint rules from the nearest `haxeon.toml`, falling back to `LintManifest.DEFAULT_RULES`. */
	static function activeRulesFor(path:String):Map<String, Bool> {
		var manifest = try LintCommand.nearestManifest(path) catch (_:haxe.Exception) null;
		if (manifest != null) {
			try {
				var key = FileSystem.absolutePath(manifest);
				var lintManifest = PackageManifest.parseLint(key, File.getContent(key));
				if (lintManifest != null)
					return lintManifest.resolveRules();
			} catch (_:haxe.Exception) {}
		}
		var map:Map<String, Bool> = [];
		for (rule in LintManifest.DEFAULT_RULES)
			map.set(rule, true);
		return map;
	}

	function rootsFor(path:String, source:String):Array<LintRoot> {
		var roots:Array<LintRoot> = [];
		try {
			var root = ModulePath.packageRoot(Path.directory(path), ModulePath.declaredPackage(source));
			if (root != null)
				addRoot(roots, {path: root, packagePrefix: null});
		} catch (_:haxe.Exception) {}
		var manifest = try LintCommand.nearestManifest(path) catch (_:haxe.Exception) null;
		if (manifest != null)
			for (projectRoot in manifestRoots(manifest, []))
				addRoot(roots, projectRoot);
		if (stdlib != null)
			addRoot(roots, {path: stdlib, packagePrefix: null});
		return roots;
	}

	static function manifestRoots(manifest:String, visiting:Array<String>):Array<LintRoot> {
		var key:Null<String> = try FileSystem.absolutePath(manifest) catch (_:haxe.Exception) null;
		if (key == null || visiting.indexOf(key) >= 0)
			return [];
		visiting.push(key);
		var roots:Array<LintRoot> = [], directory = Path.directory(key), raw:Dynamic = null;
		try
			raw = PackageManifest.decodeResolved(key, File.getContent(key))
		catch (_:haxe.Exception) {}
		if (raw != null) {
			var sourceRoots:Null<Array<String>> = raw.sourceRoots;
			var unscoped:Array<String> = (raw.unscopedSourceRoots is Array) ? cast raw.unscopedSourceRoots : [];
			var rootPackage:Null<String> = (raw.rootPackage is String) && (cast raw.rootPackage:String).length > 0
				? cast raw.rootPackage : null;
			for (sourceRoot in sourceRoots ?? ["src"]) {
				var prefix = rootPackage != null && unscoped.indexOf(sourceRoot) < 0 ? rootPackage : null;
				addRoot(roots, {path: Path.join([directory, sourceRoot]), packagePrefix: prefix});
			}
			var dependencies:Dynamic = raw.dependencies;
			if (dependencies != null)
				for (name in Reflect.fields(dependencies)) {
					var location = PackageManifest.dependencyDirectory(Reflect.field(dependencies, name), name, key);
					if (location != null) {
						var dependencyManifest = PackageManifest.find(Path.isAbsolute(location) ? location : Path.join([
							directory,
							location
						]));
						if (dependencyManifest != null)
							for (root in manifestRoots(dependencyManifest, visiting))
								addRoot(roots, root);
					}
				}
		}
		return roots;
	}

	static function addRoot(roots:Array<LintRoot>, root:LintRoot):Void {
		for (existing in roots)
			if (existing.path == root.path && existing.packagePrefix == root.packagePrefix)
				return;
		roots.push(root);
	}

	function resolveImport(roots:Array<LintRoot>, programs:Map<String, Null<AstProgram>>,
			importPath:String, ?token:CancellationToken):Null<ImportTarget> {
		var parts = importPath.split("."), count = parts.length;
		while (count > 0) {
			var module = parts.slice(0, count).join("/") + ".hx";
			for (root in roots) {
				var base = root.path == "" ? "." : root.path;
				var program = loadProgram(programs, token, Path.join([base, module]));
				if (program == null && root.packagePrefix != null) {
					var prefixParts = root.packagePrefix.split(".");
					if (count > prefixParts.length && startsWithSegments(parts, prefixParts)) {
						var stripped = parts.slice(prefixParts.length, count).join("/") + ".hx";
						program = loadProgram(programs, token, Path.join([base, stripped]));
					}
				}
				if (program != null) {
					var member = count < parts.length ? parts[count] : null;
					return count < parts.length - 1 ? null : {program: program, member: member};
				}
			}
			count--;
		}
		return null;
	}

	static function startsWithSegments(parts:Array<String>, prefix:Array<String>):Bool {
		for (index in 0...prefix.length)
			if (parts[index] != prefix[index])
				return false;
		return true;
	}

	function loadProgram(programs:Map<String, Null<AstProgram>>, token:Null<CancellationToken>,
			path:String):Null<AstProgram> {
		if (programs.exists(path))
			return programs.get(path);
		proceed(token);
		var source:Null<String> = openText != null ? openText(path) : null;
		if (source == null) {
			if (!FileSystem.exists(path) || FileSystem.isDirectory(path)) {
				programs.set(path, null);
				return null;
			}
			source = try File.getContent(path) catch (_:haxe.Exception) null;
			if (source == null) {
				programs.set(path, null);
				return null;
			}
		}
		var program:Null<AstProgram> = try {
			var processed = ConditionalCompilation.process(new SourceFile(path, source), ["hl" => "1"]).text;
			new Parser(new Lexer(new SourceFile(path, processed)).tokenize()).parseProgram();
		} catch (_:haxe.Exception) null;
		programs.set(path, program);
		return program;
	}
}
