package editor.lsp;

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

	final stdlib:Null<String>;
	final openText:Null<(String) -> Null<String>>;

	public function new(?stdlib:String, ?openText:(String) -> Null<String>) {
		this.stdlib = stdlib;
		this.openText = openText;
	}

	/** Runs all active fast syntax lint rules on `document`'s current text (including unsaved buffer text). */
	public function findings(document:LspDocument):Array<LintFinding>
		return allFindings(document).filter(finding -> finding.reported != false);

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
	function allFindings(document:LspDocument):Array<LintFinding> {
		for (index in 0...cached.length)
			if (cached[index].uri == document.uri) {
				var known = cached[index];
				cached.splice(index, 1);
				if (known.snapshot != document.snapshot)
					break;
				cached.push(known);
				return known.findings;
			}
		var findings = findAll(document);
		cached.push({uri: document.uri, snapshot: document.snapshot, findings: findings});
		if (cached.length > CACHED_DOCUMENTS)
			cached.shift();
		return findings;
	}

	function findAll(document:LspDocument):Array<LintFinding> {
		analyses++;
		// Lint rules only return Int byte offsets; discard transient SourceFiles registered while lexing/parsing.
		var mark = SourceFile.registrationMark();
		try {
			var found = analyze(document.path, document.source, document.snapshot);
			SourceFile.discardRegistrationsSince(mark, document.snapshot);
			return found;
		} catch (_:haxe.Exception) {
			SourceFile.discardRegistrationsSince(mark, document.snapshot);
			return [];
		}
	}

	/**
	 * Returns `quickfix` CodeAction JSON objects for fixable lint findings overlapping `[start, end]`, and for the rewrites the
	 * active rules offer without a finding.
	 */
	public function codeActions(document:LspDocument, start:Int, end:Int):Array<Dynamic> {
		var result:Array<Dynamic> = [];
		for (finding in allFindings(document)) {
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

	function analyze(path:String, source:String, file:SourceFile):Array<LintFinding> {
		var selected = activeRulesFor(path), off = rulesOff(source);
		var checkUnused = selected.exists("unused-imports") && !off.exists("unused-imports"),
			checkOrder = selected.exists("import-order") && !off.exists("import-order"),
			checkArguments = selected.exists("redundant-argument-name") && !off.exists("redundant-argument-name"),
			checkLambdas = selected.exists("function-lambda") && !off.exists("function-lambda"),
			checkResize = selected.exists("resize-to-empty") && !off.exists("resize-to-empty"),
			checkBooleans = selected.exists("redundant-boolean") && !off.exists("redundant-boolean"),
			checkInitializers = selected.exists("object-initializer") && !off.exists("object-initializer"),
			checkStatics = selected.exists("shared-mutable-static") && !off.exists("shared-mutable-static"),
			checkClassViews = selected.exists("class-view") && !off.exists("class-view"),
			checkFinals = selected.exists("prefer-final") && !off.exists("prefer-final"),
			checkShadows = selected.exists("shadowed-local") && !off.exists("shadowed-local"),
			checkLegacyProperties = selected.exists("legacy-property") && !off.exists("legacy-property"),
			checkRedundantNew = selected.exists("redundant-new") && !off.exists("redundant-new"),
			checkEscapingMetadata = selected.exists("escaping-metadata") && !off.exists("escaping-metadata"),
			checkObjectInitShorthand = selected.exists("object-init-shorthand") && !off.exists("object-init-shorthand"),
			checkConstructorParams = selected.exists("constructor-params") && !off.exists("constructor-params"),
			checkSingleArmSwitch = selected.exists("single-arm-switch") && !off.exists("single-arm-switch"),
			checkResultTry = selected.exists("result-try") && !off.exists("result-try"),
			checkUnsafeCasts = selected.exists("no-unsafe-cast") && !off.exists("no-unsafe-cast"),
			checkNanComparison = selected.exists("nan-comparison") && !off.exists("nan-comparison"),
			checkDuplicateBranch = selected.exists("duplicate-branch") && !off.exists("duplicate-branch"),
			checkNullCoalesce = selected.exists("prefer-null-coalesce") && !off.exists("prefer-null-coalesce"),
			checkSafeNav = selected.exists("prefer-safe-navigation") && !off.exists("prefer-safe-navigation"),
			checkSingleVar = selected.exists("single-declarator-per-var") && !off.exists("single-declarator-per-var"),
			checkModernFnType = selected.exists("modern-function-type") && !off.exists("modern-function-type"),
			checkStdlibMethods = selected.exists("prefer-stdlib-methods") && !off.exists("prefer-stdlib-methods"),
			checkInlineFinal = selected.exists("prefer-inline-final") && !off.exists("prefer-inline-final"),
			checkRedundantOptParam = selected.exists("redundant-optional-param")
				&& !off.exists("redundant-optional-param"),
			checkSamePkgImport = selected.exists("redundant-same-package-import")
				&& !off.exists("redundant-same-package-import"),
			checkQualifiedName = selected.exists("redundant-qualified-name") && !off.exists("redundant-qualified-name"),
			checkArrayPredicates = selected.exists("prefer-array-predicate-helpers")
				&& !off.exists("prefer-array-predicate-helpers"),
			checkStdComparison = selected.exists("prefer-std-comparison") && !off.exists("prefer-std-comparison"),
			checkMapKvIter = selected.exists("prefer-map-key-value-iter") && !off.exists("prefer-map-key-value-iter"),
			checkMapDoubleLookup = selected.exists("map-double-lookup") && !off.exists("map-double-lookup"),
			checkRedundantElse = selected.exists("redundant-else-after-jump")
				&& !off.exists("redundant-else-after-jump"),
			checkMathSqrt = selected.exists("prefer-math-sqrt") && !off.exists("prefer-math-sqrt"),
			checkInlineArrayContains = selected.exists("inline-array-contains") && !off.exists("inline-array-contains"),
			checkOrphanedDoc = selected.exists("orphaned-doc-comment") && !off.exists("orphaned-doc-comment"),
			checkUnusedParam = selected.exists("unused-parameter") && !off.exists("unused-parameter"),
			checkMutateIter = selected.exists("mutate-collection-during-iteration")
				&& !off.exists("mutate-collection-during-iteration"),
			checkIdentityTernary = selected.exists("identity-ternary") && !off.exists("identity-ternary"),
			checkControlBraces = selected.exists("consistent-control-braces")
				&& !off.exists("consistent-control-braces"),
			checkMixedLogical = selected.exists("mixed-logical-operators") && !off.exists("mixed-logical-operators"),
			checkNoPrivateAccess = selected.exists("no-private-access") && !off.exists("no-private-access"),
			checkNoAccessEscape = selected.exists("no-access-escape") && !off.exists("no-access-escape"),
			checkNoAllowEscape = selected.exists("no-allow-escape") && !off.exists("no-allow-escape"),
			checkNoUnwrap = selected.exists("no-unwrap") && !off.exists("no-unwrap"),
			checkNoCheckedCast = selected.exists("no-checked-cast") && !off.exists("no-checked-cast"),
			checkNoNestedTernary = selected.exists("no-nested-ternary") && !off.exists("no-nested-ternary"),
			checkNoWildcardImport = selected.exists("no-wildcard-import") && !off.exists("no-wildcard-import"),
			checkNoChainedAssign = selected.exists("no-chained-assignment") && !off.exists("no-chained-assignment"),
			checkMaxParams = selected.exists("max-parameters") && !off.exists("max-parameters"),
			checkMaxFnLines = selected.exists("max-function-lines") && !off.exists("max-function-lines"),
			checkMaxNesting = selected.exists("max-nesting-depth") && !off.exists("max-nesting-depth"),
			checkSentinelExtrema = selected.exists("sentinel-extrema-literal")
				&& !off.exists("sentinel-extrema-literal");
		if (!checkUnused && !checkOrder && !checkArguments && !checkLambdas && !checkResize && !checkBooleans
			&& !checkInitializers && !checkStatics && !checkClassViews && !checkFinals && !checkShadows
			&& !checkLegacyProperties && !checkRedundantNew && !checkEscapingMetadata && !checkObjectInitShorthand
			&& !checkConstructorParams && !checkSingleArmSwitch && !checkResultTry && !checkUnsafeCasts
			&& !checkNanComparison && !checkDuplicateBranch && !checkNullCoalesce && !checkSafeNav && !checkSingleVar
			&& !checkModernFnType && !checkStdlibMethods && !checkInlineFinal && !checkRedundantOptParam
			&& !checkSamePkgImport && !checkQualifiedName && !checkArrayPredicates && !checkStdComparison
			&& !checkMapKvIter && !checkMapDoubleLookup && !checkRedundantElse && !checkMathSqrt
			&& !checkInlineArrayContains && !checkOrphanedDoc && !checkUnusedParam && !checkMutateIter
			&& !checkIdentityTernary && !checkControlBraces && !checkMixedLogical && !checkNoPrivateAccess
			&& !checkNoAccessEscape && !checkNoAllowEscape && !checkNoUnwrap && !checkNoCheckedCast
			&& !checkNoNestedTernary
			&& !checkNoWildcardImport && !checkNoChainedAssign && !checkMaxParams && !checkMaxFnLines
			&& !checkMaxNesting && !checkSentinelExtrema)
			return [];

		var result:Array<LintFinding> = [];
		var programs:Map<String, Null<AstProgram>> = [];
		var roots = (checkUnused || checkOrder || checkUnsafeCasts) ? rootsFor(path, source) : [];
		var resolve = (importPath:String) -> resolveImport(roots, programs, importPath);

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
		var code:Null<Array<FormatToken>> = needsCode
			? (try FormatTokenTools.code(path, source) catch (_:haxe.Exception) null) : null;

		if (code != null) {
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

			if (checkClassViews)
				for (item in (try ClassViewLint.find(code) catch (_:haxe.Exception) []))
					result.push({
						rule: "class-view",
						start: item.start,
						end: clampEnd(file, item.start + item.name.length),
						severity: 2,
						unnecessary: false,
						message: LintCommand.classViewMessage(item),
						fixTitle: null,
						edits: []
					});

			if (checkStatics)
				for (shared in (try SharedMutableStatics.find(code) catch (_:haxe.Exception) []))
					result.push({
						rule: "shared-mutable-static",
						start: shared.start,
						end: clampEnd(file, shared.start + shared.name.length),
						severity: 2,
						unnecessary: false,
						message: 'static ${shared.kind} ${shared.name} can keep state from one job '
							+ 'for the next: move it into an object the job owns, or say why it may be shared with '
							+ '@:processWide("reason") or @:threadScoped("reason")',
						fixTitle: null,
						edits: []
					});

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

			if (checkUnsafeCasts)
				unsafeCasts(result, code, source, file, resolve);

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

			if (checkSingleVar)
				for (item in (try StyleIdiomsLint.findSingleDeclaratorPerVar(code, source) catch (_:haxe.Exception) []))
					pushStyleFinding(result, file, "single-declarator-per-var", item,
						"Split into one variable per declaration");

			if (checkModernFnType)
				for (item in (try StyleIdiomsLint.findModernFunctionType(code, source) catch (_:haxe.Exception) []))
					pushStyleFinding(result, file, "modern-function-type", item,
						"Convert to parenthesized function type");

			if (checkInlineFinal)
				for (item in (try StyleIdiomsLint.findPreferInlineFinal(code) catch (_:haxe.Exception) []))
					pushStyleFinding(result, file, "prefer-inline-final", item, 'Replace "var" with "final"');

			if (checkRedundantOptParam)
				for (item in (try StyleIdiomsLint.findRedundantOptionalParam(code, source) catch (_:haxe.Exception) []))
					pushStyleFinding(result, file, "redundant-optional-param", item,
						"Remove redundant optionality marker");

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

			if (checkQualifiedName)
				for (item in (try StyleIdiomsLint.findRedundantQualifiedNames(code,
					source) catch (_:haxe.Exception) []))
					pushStyleFinding(result, file, "redundant-qualified-name", item, "Use imported short name");

			if (checkRedundantElse)
				for (item in (try StyleIdiomsLint.findRedundantElseAfterJump(code, source) catch (_:haxe.Exception) []))
					pushStyleFinding(result, file, "redundant-else-after-jump", item, 'Remove redundant "else"');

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

			if (checkNoPrivateAccess)
				for (item in (try PolicyAndMaintainabilityLint.findNoPrivateAccess(code) catch (_:haxe.Exception) []))
					pushDiagnosticOnly(result, file, "no-private-access", item.start, item.message);

			if (checkNoAccessEscape)
				for (item in (try PolicyAndMaintainabilityLint.findNoAccessEscape(code) catch (_:haxe.Exception) []))
					pushDiagnosticOnly(result, file, "no-access-escape", item.start, item.message);

			if (checkNoAllowEscape)
				for (item in (try PolicyAndMaintainabilityLint.findNoAllowEscape(code) catch (_:haxe.Exception) []))
					pushDiagnosticOnly(result, file, "no-allow-escape", item.start, item.message);

			if (checkNoWildcardImport)
				for (item in (try PolicyAndMaintainabilityLint.findNoWildcardImport(code) catch (_:haxe.Exception) []))
					pushDiagnosticOnly(result, file, "no-wildcard-import", item.start, item.message);
		}

		if (checkOrphanedDoc)
			for (item in (try BugPreventionLint.findOrphanedDocComments(path, source) catch (_:haxe.Exception) []))
				pushDiagnosticOnly(result, file, "orphaned-doc-comment", item.start, item.message);

		var needsAst = checkNanComparison || checkDuplicateBranch || checkNullCoalesce || checkSafeNav
			|| checkStdlibMethods || checkArrayPredicates || checkStdComparison || checkMapKvIter
			|| checkMapDoubleLookup || checkMathSqrt || checkInlineArrayContains || checkUnusedParam
			|| checkMutateIter || checkIdentityTernary || checkMixedLogical || checkNoUnwrap
			|| checkNoCheckedCast || checkNoNestedTernary || checkNoChainedAssign || checkMaxParams
			|| checkSentinelExtrema;
		var astProgram = needsAst ? UnwrapInTryLint.parseProgram(file) : null;
		if (astProgram != null) {
			if (checkNanComparison)
				for (item in (try NanComparisonLint.findInProgram(astProgram) catch (_:haxe.Exception) [])) {
					var msg = item.selfName != null
						? 'Self-comparison "${item.selfName} ${item.op} ${item.selfName}" '
						+ '(if testing Float NaN, use ${item.op == "!=" ? '${item.selfName}.isNaN()' : '!${item.selfName}.isNaN()'} or .isFinite(); otherwise this is a bug)'
						: 'Comparing with Math.NaN using "${item.op}" is always ${item.op == "==" ? "false" : "true"}; use ${item.op == "==" ? "Math.isNaN(x)" : "!Math.isNaN(x)"} instead';
					pushDiagnosticOnly(result, file, "nan-comparison", item.start, msg);
				}

			if (checkDuplicateBranch)
				for (item in (try DuplicateBranchLint.findInProgram(astProgram) catch (_:haxe.Exception) []))
					pushDiagnosticOnly(result, file, "duplicate-branch", item.start, item.message);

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

			if (checkUnusedParam)
				for (item in (try BugPreventionLint.findUnusedParameters(astProgram, file) catch (_:haxe.Exception) []))
					pushDiagnosticOnly(result, file, "unused-parameter", item.start, item.message);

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

		if (checkLambdas)
			for (lambda in (try FunctionLambdas.find(path, source) catch (_:haxe.Exception) []))
				result.push({
					rule: "function-lambda",
					start: lambda.start,
					end: lambda.bodyStart,
					severity: 2,
					unnecessary: false,
					message: 'lambda "function(...)" is written "(...) -> ..."'
						+ (lambda.proven ? ""
						: "; it ends in an expression an arrow would return, so --fix converts it where its types show that changes nothing"),
					fixTitle: lambda.proven ? 'Convert to arrow lambda' : null,
					edits: lambda.proven
						? [{start: lambda.start, end: lambda.bodyStart, newText: lambda.arrowHead}] : []
				});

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
							message: candidate.names.length == 1
								? 'local "${candidate.names[0]}" is never reassigned; declare it final'
								: 'locals ${[for (name in candidate.names) '"$name"'].join(", ")} are never reassigned; declare them final',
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

		result.sort((left, right) -> left.start != right.start ? left.start - right.start : Reflect.compare(left.rule,
			right.rule));
		return result;
	}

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

	/** Parses per-file `// @lint:off RULE` suppression lines (matching `LintCommand.rulesOff`). */
	static function rulesOff(source:String):Map<String, Bool> {
		var off:Map<String, Bool> = [];
		if (source.indexOf("@lint:off") < 0)
			return off;
		for (line in source.split("\n")) {
			var text = StringTools.trim(line);
			if (StringTools.startsWith(text, "//")) {
				text = StringTools.trim(text.substr(2));
				if (StringTools.startsWith(text, "@lint:off ")) {
					var rule = StringTools.trim(text.substr("@lint:off ".length)), end = 0;
					while (end < rule.length && rule.charAt(end) != " " && rule.charAt(end) != ":")
						end++;
					var name = rule.substr(0, end), expanded = LintManifest.expandRuleOrGroup(name);
					if (expanded != null)
						for (entry in expanded)
							off.set(entry, true);
					else
						off.set(name, true);
				}
			}
		}
		return off;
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
			importPath:String):Null<ImportTarget> {
		var parts = importPath.split("."), count = parts.length;
		while (count > 0) {
			var module = parts.slice(0, count).join("/") + ".hx";
			for (root in roots) {
				var base = root.path == "" ? "." : root.path;
				var program = loadProgram(programs, Path.join([base, module]));
				if (program == null && root.packagePrefix != null) {
					var prefixParts = root.packagePrefix.split(".");
					if (count > prefixParts.length && startsWithSegments(parts, prefixParts)) {
						var stripped = parts.slice(prefixParts.length, count).join("/") + ".hx";
						program = loadProgram(programs, Path.join([base, stripped]));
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

	function loadProgram(programs:Map<String, Null<AstProgram>>, path:String):Null<AstProgram> {
		if (programs.exists(path))
			return programs.get(path);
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
