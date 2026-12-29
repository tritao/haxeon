package lint;

import compiler.formatter.FormatToken;
import compiler.service.FunctionLambdas;
import compiler.service.ImportOrder;
import compiler.service.ObjectInitializers;
import compiler.service.RedundantArgumentNames;
import compiler.service.RedundantBooleans;
import compiler.service.ResizeToEmpty;
import compiler.service.SharedMutableStatics;
import compiler.service.UnusedImports;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.TokenTable;
import lint.BugPreventionLint.BugFinding;
import lint.LintRule.LintContext;
import lint.LintRule.LintEdit;
import lint.LintRule.LintFinding;
import lint.NoUnsafeCastLint.NoUnsafeCast;
import lint.NoUnsafeCastLint.SafeCastFix;
import lint.PolicyAndMaintainabilityLint.PolicyFinding;
import lint.StdlibIdiomsLint.StdlibFinding;
import lint.StyleIdiomsLint.StyleFinding;

/** A rule the compiler's analysis checks (`TypedLint`), as `haxeon lint` runs it. */
typedef TypedRule = {
	final name:String;

	/** What to do about a finding, as `LintRule.guidance`; null for a rule with a fix. */
	final ?guidance:String;
}

/**
 * The rules of `haxeon lint` that check one file at a time (`RULES`) and those the compiler's analysis checks (`TYPED`), each said
 * once: what it reads, what it finds and prints, and how `--fix` rewrites it. A new rule is an entry here, and a name in the
 * groups a manifest can enable (`project.PackageManifest.LintManifest`).
 */
class LintRegistry {
	/** The rules checked on a file alone, in the order their findings are printed. */
	public static final RULES:Array<LintRule> = [new LintRule("unused-imports",
		RawTokens((context, tokens) -> [
			for (item in UnusedImports.find(TokenTable.ofTokens(tokens), context.resolve))
				fixable(item.start, 'unused import ${item.path}', [removal(item.start, item.end)],
				'Remove unused import ${item.path}')
		]), {step: 350}),
		// Sorted after every other fix: a removal can join two runs of imports or empty one.
		new LintRule("import-order",
		OrderTokens((context, tokens) -> [for (block in ImportOrder.find(context.source, tokens, context.resolve)) {
			var sorted = block.sorted;
			// `--fix` sorts the text every other fix left, not this one.
			if (sorted != null) marked(block.start, block.end, "imports not in order",
				context.editor ? [replacement(block.start, block.end, sorted)] : [], "Sort imports");
		}])),
			new LintRule("redundant-argument-name",
			FormatTokens((_, code) -> [
				for (item in RedundantArgumentNames.find(code))
					fixable(item.start, 'argument "${item.name}: ${item.name}" is "${item.name}:"',
					[replacement(item.removeStart, item.removeEnd, "")], 'Use shorthand "${item.name}:"')
			]), {step: 130}),
			new LintRule("resize-to-empty",
			FormatTokens((_, code) -> [
				for (call in ResizeToEmpty.find(code))
					fixable(call.start, '"resize(0)" empties the array; it is written "truncate(0)"',
					[replacement(call.start, call.end, "truncate")], 'Replace "resize(0)" with "truncate(0)"')
			]), {step: 140}),
			new LintRule("redundant-boolean",
			FormatTokens((context, code) -> [
				for (item in RedundantBooleans.find(code, context.source))
					replacing(item.start, item.message, item.replaceStart, item.replaceEnd, item.replacement,
					'Replace with "${item.replacement}"')
			]), {step: 70}),
			new LintRule("object-initializer",
			FormatTokens((context, code) -> [
				for (item in ObjectInitializers.find(code, context.source))
					fixable(item.start,
					'"${item.name}" has ${item.count} field assignments after new; write an object initializer',
					[replacement(item.replaceStart, item.replaceEnd, item.replacement)],
					'Convert "${item.name}" to object initializer')
			]), {step: 10}),
			new LintRule("shared-mutable-static",
			FormatTokens((_, code) -> [
				for (shared in SharedMutableStatics.find(code))
					unfixable(shared.start, SharedMutableStatics.message(shared),
					shared.start + shared.name.byteLength())
			]), null, 'move each static it names into an object '
			+ 'the job owns, or say why it may be shared with @:processWide("reason") or @:threadScoped("reason")',
			false, true),
			new LintRule("class-view",
			FormatTokens((_, code) -> [
				for (item in ClassViewLint.find(code))
					unfixable(item.start, ClassViewLint.message(item), item.start + item.name.byteLength())
			]), null, 'make each class it names a struct, its fields typed '
			+ 'by how they compare (Child, Shared, Handler, Builder)'),
			new LintRule("legacy-property",
			FormatTokens((_, code) -> {
		var found = LegacyPropertyLint.find(code),
			title = found.length == 1 ? 'Convert legacy property "${found[0].name}"' : "Convert legacy properties";
		[for (prop in found)
			marked(prop.start, legacyPropertyEnd(code, prop.start),
			'legacy property "${prop.name}(${prop.read}, ${prop.write})"; ${prop.suggestion}', [], title)];
	}), {step: 50,
		write: (context, edits) -> {
		var code = context.code();
		if (code != null)
			LegacyPropertyLint.applyFixes(edits, code, context.source);
	}
	}),
		new LintRule("redundant-new",
		FormatTokens((context, code) -> [
			for (item in RedundantNewLint.find(code, context.source))
				marked(item.start, item.start + "new".byteLength(),
				'redundant "new" before "${item.typeName}"; omit "new"',
				[replacement(item.removeStart, item.removeEnd, "")], 'Remove redundant "new"')
		]), {step: 80}),
		new LintRule("escaping-metadata",
		FormatTokens((_, code) -> [
			for (item in EscapingMetadataLint.find(code))
				replacing(item.start, '"@:escaping" on parameter "${item.paramName}" is written "escaping"',
				item.replaceStart, item.replaceEnd, item.replacement, 'Replace "@:escaping" with "escaping"')
		]), {step: 100}),
		new LintRule("object-init-shorthand",
		FormatTokens((context, code) -> [
			for (item in ObjectInitShorthandLint.find(code, context.source))
				fixable(item.start,
				'object initializer field "${item.field} = ${item.field}" is written "${item.field}"',
				[replacement(item.removeStart, item.removeEnd, "")], 'Use shorthand "${item.field}"')
		]), {step: 90}),
		new LintRule("constructor-params",
		FormatTokens((context, code) -> [
			for (item in ConstructorParamsLint.find(context.path, context.source, code))
				{
					start: item.start,
					from: item.fieldStart,
					end: item.fieldEnd,
					message: 'field "${item.field}" assigned in constructor can be a constructor parameter "${item.suggestion}"',
					edits: [
						removal(item.fieldStart, item.fieldEnd),
						removal(item.assignStart, item.assignEnd),
						replacement(item.paramInsertOffset, item.paramInsertOffset, item.modifiersPrefix + " ")
					],
					title: 'Promote "${item.field}" to constructor parameter'
				}
		]), {step: 40}),
		new LintRule(
			"single-arm-switch",
			FormatTokens((context, code) -> [
				// Of a switch with a second arm an editor offers the rewrite, which is no better: it is not reported.
				for (item in SingleArmSwitchLint.find(context.path, context.source, code, context.editor))
					{
						start: item.start,
						from: item.replaceStart,
						message: 'single-arm switch can be written "if (${item.condition})"',
						edits: [replacement(item.replaceStart, item.replaceEnd, item.replacement)],
						title: 'Convert switch to "if (${item.condition})"${item.hasElse ? ' with an "else"' : ""}',
						preferred: !item.hasElse,
						reported: !item.hasElse
					}
			]),
			// Each pass rewrites the outermost switches, so one nested in another is found by the next.
			{step: 20, repeats: true, nests: true, pick: apart}
		),
		new LintRule(
			"result-try",
			FormatTokens((context, code) -> [
				for (item in ResultTryLint.find(context.path, context.source, code))
					replacing(item.start, 'Result propagation switch can be written "${item.replacement}"',
					item.replaceStart, item.replaceEnd, item.replacement, 'Replace switch with "${item.replacement}"')
			]),
			// Each pass rewrites the outermost switches, so one inside another's subject is found by the next.
			{step: 30, repeats: true, nests: true}
		),
		new LintRule("catch-exception",
		FormatTokens((_, code) -> [
			for (item in CatchExceptionLint.find(code))
				fixable(item.start,
				'catch (${item.binding}:Dynamic) catches Dynamic; catch ${item.replacement} instead',
				[replacement(item.replaceStart, item.replaceEnd, item.replacement)])
		]), {step: 110}),
		new LintRule("catch-string",
		FormatTokens((context, code) -> [for (item in CatchStringLint.find(context.path, context.source, code)) {
			var detail = item.unsafeReason != null ? '; cannot auto-fix (${item.unsafeReason})' : '',
				edits = item.edits;
			{
				start: item.start,
				message: 'catch (${item.binding}:String) is unreachable outside compat = ["haxe"] because thrown Strings are wrapped in Exception; catch ${item.replacement} instead$detail',
				edits: edits == null ? [] : [
					for (edit in edits) replacement(edit.start, edit.end, edit.text)
				],
				unfixable: edits == null
			};
		}]), {step: 120}, null, true),
			new LintRule("unwrap-in-try",
			ErrorAst((_, program) -> [
				for (item in UnwrapInTryLint.findInProgram(program))
					unfixable(item.start,
					"Avoid calling .unwrap() inside try/catch; match the Result with switch or unwrapOr() instead")
			]), null, "match the Result with switch or unwrapOr() instead of unwrapping inside try/catch"),
			new LintRule("silent-catch",
			ErrorAst((context, program) -> [
				for (item in SilentCatchLint.findInProgram(context.file, program))
					unfixable(item.start,
					"Empty catch block silently swallows exceptions; log, handle, rethrow, or add a comment explaining why ignoring is safe")
			]), null, "log, handle, rethrow, or add a comment explaining why ignoring the exception is safe"),
			new LintRule("catch-cleanup-defer",
			ErrorAst((context, program) -> [
				for (item in CatchCleanupDeferLint.findInProgram(context.file, program))
					unfixable(item.start,
					'Duplicate cleanup in try/catch-rethrow (${item.preview}) can be replaced with defer')
			]), null, "replace the duplicated try/catch-rethrow cleanup with defer"),
			new LintRule("no-unsafe-cast",
			ErrorAst((context, program) -> [for (item in NoUnsafeCastLint.findInProgram(program)) {
		// A safe cast is null where the unchecked one went on: an editor offers it, and `--fix` leaves it.
		var fix = context.editor ? safeCast(context, program, item) : null;
		{
			start: item.start,
			from: fix == null ? item.start : fix.start,
			end: fix == null ? item.end : fix.end,
			message: "Unchecked untyped cast; use the checked cast(expr, Type), expr as? Type or explicit typing instead",
			edits: fix == null ? [] : [replacement(fix.start, fix.end, fix.replacement)],
			unfixable: true,
			title: fix == null ? null : 'Replace with safe cast "as? ${fix.type}"'
				+ (fix.wasNullable ? "" : ' (Null<${fix.type}>: null for another type)'),
			preferred: false
		};
	}]), null, "replace the untyped cast with cast(expr, Type), expr as? Type or proper typing"),
		new LintRule("no-dynamic",
		ErrorAst((_, program) -> [
			for (item in NoDynamicLint.findInProgram(program))
				unfixable(item.start,
				"Avoid explicit Dynamic type annotation; use a concrete type, type parameter, or interface instead")
		]), null, "replace explicit Dynamic annotations with concrete types, type parameters, or interfaces"),
		// Reads the tree and the tokens, and either alone in a file the other cannot be had from.
		new LintRule("no-untyped",
		Text(context -> [
			for (item in NoUntypedLint.find(context.path, context.source, context.program(), context.code()))
				unfixable(item.start, item.message)
		]), null, "replace untyped/Reflect usage with typed APIs or interfaces"),
		new LintRule("no-null-safety-off",
		ErrorAst((_, program) -> [
			for (item in NoNullSafetyOffLint.findInProgram(program))
				unfixable(item.start,
				'Avoid ${item.form}; keep null safety enabled and handle nullable values explicitly')
		]), null, "remove @:nullSafety(Off) and handle nullable values explicitly"),
		new LintRule("disposable-interface",
		ErrorAst((context, program) -> [
			for (item in DisposableInterfaceLint.findInProgram(context.file, program))
				{
					start: item.start,
					message: 'Class "${item.className}" declares public function dispose():Void without implementing std.Disposable',
					edits: item.insertAt < 0 ? []
						: [replacement(item.insertAt, item.insertAt, DisposableInterfaceLint.INSERTED)],
					unfixable: item.insertAt < 0
				}
		]), {step: 330}),
		new LintRule("nan-comparison",
		ErrorAst((_, program) -> [
			for (item in NanComparisonLint.findInProgram(program))
				unfixable(item.start, NanComparisonLint.message(item))
		]), null, "replace Math.NaN comparisons with Math.isNaN(x)"),
		new LintRule("duplicate-branch",
		ErrorAst((_, program) -> [
			for (item in DuplicateBranchLint.findInProgram(program)) unfixable(item.start, item.message)
		]), null, "remove or fix the duplicate condition, branch body, or self-assignment"),
		new LintRule("math-round-overflow",
		ErrorAst((_, program) -> [
			for (item in MathRoundOverflowLint.findInProgram(program)) unfixable(item.start, item.message)
		]), null, "use Float.roundTo(places), Math.fround(...), or x.round().toInt64()"),
		new LintRule("prefer-null-coalesce",
		ErrorAst((context, program) -> [
			for (item in context.nullIdioms(program).coalesce)
				replacing(item.start, item.message, item.replaceStart, item.replaceEnd, item.replacement,
				'Replace with "${item.replacement}"')
		]), {
			step: 180,
			repeats: true,
			nests: true,
			pick: apartInOrder
		}),
		new LintRule("prefer-safe-navigation",
		ErrorAst((context, program) -> [
			for (item in context.nullIdioms(program).safeNav)
				replacing(item.start, item.message, item.replaceStart, item.replaceEnd, item.replacement,
				'Replace with "${item.replacement}"')
		]), {
			step: 190,
			repeats: true,
			nests: true,
			pick: apartInOrder
		}),
		new LintRule("single-declarator-per-var",
		FormatTokens((context, code) -> styled(StyleIdiomsLint.findSingleDeclaratorPerVar(code, context.source),
		"Split into one variable per declaration")),
		{
			step: 150,
			nestsWith: "prefer-final"
		}),
		new LintRule("modern-function-type",
		FormatTokens((context, code) -> styled(StyleIdiomsLint.findModernFunctionType(code, context.source),
		"Convert to parenthesized function type")),
		{step: 200}),
		new LintRule("prefer-inline-final",
		FormatTokens((_, code) -> styled(StyleIdiomsLint.findPreferInlineFinal(code),
		'Replace "var" with "final"')), {step: 210}),
		new LintRule("redundant-optional-param",
		FormatTokens((context, code) -> styled(StyleIdiomsLint.findRedundantOptionalParam(code, context.source),
		"Remove redundant optionality marker")),
		{step: 220}),
		new LintRule("redundant-same-package-import",
		FormatTokens((context, code) -> [
			for (item in StyleIdiomsLint.findRedundantSamePackageImports(code, context.source, context.path))
				marked(item.start, item.edits.length > 0 ? item.edits[0].end : item.start + "import".byteLength(),
				item.message, [for (edit in item.edits) removal(edit.start, edit.end)],
				"Remove redundant same-package import")
		]), {step: 310}),
		new LintRule("redundant-qualified-name",
		FormatTokens((context, code) -> styled(StyleIdiomsLint.findRedundantQualifiedNames(code, context.source),
		"Use imported short name")),
		{step: 315}),
		new LintRule("redundant-else-after-jump",
		FormatTokens((context, code) -> styled(StyleIdiomsLint.findRedundantElseAfterJump(code, context.source),
		'Remove redundant "else"')),
		{
			step: 170,
			repeats: true,
			nests: true,
			pick: findings -> findings.slice(0, 1)
		}),
		new LintRule("prefer-stdlib-methods",
		ErrorAst((context, program) -> replaced(context.stdlibIdioms(program).stdlibFindings)),
		{
			step: 230,
			repeats: true,
			nests: true,
			pick: apartInOrder
		}, null, true),
		new LintRule("prefer-array-predicate-helpers",
		ErrorAst((context, program) -> replaced(context.stdlibIdioms(program).predicateFindings)),
		{
			step: 240,
			pick: apartInOrder
		}),
		new LintRule("prefer-std-comparison",
		ErrorAst((context, program) -> replaced(context.stdlibIdioms(program).comparisonFindings)),
		{
			step: 250,
			pick: apartInOrder
		}),
		new LintRule("prefer-map-key-value-iter",
		ErrorAst((context, program) -> replacedOrLeft(context.stdlibIdioms(program).mapKvFindings)),
		{
			step: 260,
			repeats: true,
			nests: true,
			pick: apartInOrder
		}),
		new LintRule("map-double-lookup",
		ErrorAst((context, program) -> [
			for (item in context.stdlibIdioms(program).mapDoubleLookupFindings) unfixable(item.start, item.message)
		]), null, 'bind "final v = map.get(k);" and check null instead of exists + get'),
		new LintRule("prefer-math-sqrt",
		ErrorAst((context, program) -> replaced(context.stdlibIdioms(program).sqrtFindings)),
		{
			step: 270,
			pick: apartInOrder
		}),
		new LintRule("inline-array-contains",
		ErrorAst((context, program) -> replacedOrLeft(context.stdlibIdioms(program).inlineContainsFindings)),
		{
			step: 280,
			repeats: true,
			nests: true,
			pick: apartInOrder
		}),
		new LintRule("orphaned-doc-comment",
		Text(context -> reported(BugPreventionLint.findOrphanedDocComments(context.path, context.source))), null,
		"move the orphaned doc comment to its declaration or remove it"),
		new LintRule("unused-parameter",
		ErrorAst((context, program) -> reported(BugPreventionLint.findUnusedParameters(program, context.file))),
		null, 'remove each unused parameter or prefix its name with "_"'),
		new LintRule("mutate-collection-during-iteration",
		ErrorAst((context, program) -> reported(context.bugs(program).mutateIter)), null,
		"snapshot keys or elements before mutating the collection"),
		new LintRule("identity-ternary",
		ErrorAst((context, program) -> reported(context.bugs(program).identityTernary)), null,
		"remove the tautological ternary or fix its condition"),
		new LintRule("mixed-logical-operators",
		ErrorAst((context, program) -> [
			for (item in context.bugs(program).mixedLogical)
				rewritten(item.start, item.message, item.replaceStart, item.replaceEnd, item.replacement,
				"Add clarifying parentheses")
		]), {
			step: 290,
			repeats: true,
			nests: true,
			pick: apartInOrder
		}),
		new LintRule("consistent-control-braces",
		FormatTokens((context, code) -> [
			for (item in BugPreventionLint.findConsistentControlBraces(code, context.source))
				{
					start: item.start,
					message: item.message,
					edits: [for (edit in item.edits) replacement(edit.start, edit.end, edit.text)],
					unfixable: item.edits.length == 0,
					title: 'Wrap body in "{ ... }"',
					end: item.edits.length > 0 ? null : item.start + 2
				}
		]), {
			step: 160,
			repeats: true,
			nests: true,
			pick: findings -> findings.filter(finding -> finding.edits.length > 0).slice(0, 1)
		}),
		new LintRule("no-private-access",
		FormatTokens((_, code) -> policed(PolicyAndMaintainabilityLint.findNoPrivateAccess(code))), null,
		"replace @:privateAccess with internal visibility or typed accessors"),
		new LintRule("no-access-escape",
		FormatTokens((_, code) -> policed(PolicyAndMaintainabilityLint.findNoAccessEscape(code))), null,
		"replace @:access(...) with internal visibility or typed public APIs"),
		new LintRule("no-allow-escape",
		FormatTokens((_, code) -> policed(PolicyAndMaintainabilityLint.findNoAllowEscape(code))), null,
		'replace @:allow(...) with "internal" and [package] friends or an explicit public/narrow interface'),
		new LintRule("no-wildcard-import",
		FormatTokens((context, code) -> [
			// What the package holds is only read to write its imports out.
			for (item in PolicyAndMaintainabilityLint.findNoWildcardImport(code,
				context.fix ? context.source : null,
				context.fix ? context.listSymbols : null))
				rewritten(item.start, item.message, item.replaceStart, item.replaceEnd, item.replacement, null, true)
		]), {step: 300}),
		new LintRule("no-unwrap",
		ErrorAst((context, program) -> policed(context.policies(program).unwraps)), null,
		"handle or propagate the Result instead of calling .unwrap()"),
		new LintRule("no-checked-cast",
		ErrorAst((context, program) -> policed(context.policies(program).checkedCasts)), null,
		'replace cast(expr, Type) with typed abstractions, "as?", or "is"'),
		new LintRule("no-nested-ternary",
		ErrorAst((context, program) -> policed(context.policies(program).nestedTernaries)), null,
		"rewrite nested ternaries with if/else, switch, or ??"),
		new LintRule("no-chained-assignment",
		ErrorAst((context, program) -> [
			for (item in context.policies(program).chainedAssigns)
				rewritten(item.start, item.message, item.replaceStart, item.replaceEnd, item.replacement,
				"Split into separate assignment statements")
		]), {step: 305}),
		new LintRule("max-parameters",
		ErrorAst((context, program) -> policed(context.policies(program).maxParams)), null,
		"group related parameters into an options struct or typedef"),
		new LintRule("max-function-lines",
		ErrorAst((context, program) -> policed(context.policies(program).maxFunctionLines)), null,
		"extract smaller helper functions"),
		new LintRule("max-nesting-depth",
		ErrorAst((context, program) -> policed(context.policies(program).maxNestingDepth)), null,
		"flatten deeply nested control flow with early returns or helpers"),
		new LintRule("sentinel-extrema-literal",
		ErrorAst((context, program) -> policed(context.policies(program).sentinelExtremas)), null,
		"replace magic extrema literals with Math.POSITIVE_INFINITY / Math.NEGATIVE_INFINITY"),
		new LintRule("prefer-final", Text(context -> {
		var bindings = context.bindings();
		return bindings == null ? [] : [
			for (candidate in bindings.finals)
				fixable(candidate.start, LocalBindingLint.finalMessage(candidate),
				[replacement(candidate.start, candidate.start + "var".byteLength(), "final")], 'Declare as "final"')
		];
	}), {step: 320}),
		new LintRule("shadowed-local", Text(context -> {
		var bindings = context.bindings();
		return bindings == null ? [] : [for (index in 0...bindings.shadows.length) {
			var shadow = bindings.shadows[index],
				rename = index < bindings.renames.length ? bindings.renames[index] : null,
				reason = rename == null ? null : rename.unsafeReason,
				edits = rename == null ? [] : rename.edits,
				renamed = rename == null ? null : rename.replacement;
			{
				start: shadow.start,
				message: '${shadow.what} "${shadow.name}" shadows the ${shadow.outerWhat} '
					+ 'declared on line ${context.file.lineAt(shadow.outerStart)}'
					+ (reason != null && !context.editor ? '; cannot auto-fix ($reason)' : ""),
				edits: [for (edit in edits) replacement(edit.start, edit.end, edit.text)],
				unfixable: edits.length == 0,
				title: renamed == null ? null : 'Rename to "$renamed"',
				end: shadow.start + shadow.name.byteLength()
			};
		}];
	}), {step: 340}),
		new LintRule("function-lambda",
		Text(context -> [
			for (lambda in try FunctionLambdas.find(context.path, context.source) catch (_:haxe.Exception) [])
				{
					start: lambda.start,
					message: FunctionLambdas.message(lambda),
					edits: lambda.proven ? [replacement(lambda.start, lambda.bodyStart, lambda.arrowHead)] : [],
					needsTypes: !lambda.proven,
					title: "Convert to arrow lambda",
					end: lambda.bodyStart
				}
		]), {step: 60})];

	/** The rules the compiler's analysis checks, in the order they are reported. */
	public static final TYPED:Array<TypedRule> = [
		{name: "unbound-local", guidance: "give each local it names a type"},
		{name: "unreachable", guidance: "remove each function it names, or call it"},
		{name: "throw-non-exception", guidance: "throw a haxe.Exception subclass at each throw it names"},
		{name: "integer-text", guidance: "read the text through TextIndex, a view or a search"},
		{
			name: "no-typedef-mutation",
			guidance: "convert the typedef to a class or struct, or return a new value instead of mutating in place"
		},
		{name: "discarded-result", guidance: 'handle each Result or drop it explicitly with "_ = value;"'},
		{
			name: "unclosed-disposable",
			guidance: 'add "defer x.dispose();" or transfer ownership of each Disposable local'
		},
		{
			name: "undisposed-field",
			guidance: "dispose of each field it names in dispose(), or mark it @:borrowed if another owner does"
		},
		{name: "mutex-defer-release", guidance: 'add "defer <receiver>.release();" after acquire()'},
		// Its guidance is that of the rule on tokens, which stands in for it where the compiler cannot be run.
		{name: "shared-mutable-static", guidance: guidanceIn(RULES, "shared-mutable-static")},
		{name: "module-namespace", guidance: "import each member it names, or write it in full"},
		{name: "missing-import"}
	];

	/** The names of `TYPED`, in the order they run: under `--fix` those with a fix first, as the others then type what it wrote. */
	public static function typedNames(fix:Bool):Array<String> {
		var fixing = [for (rule in TYPED) if (fix && rule.guidance == null) rule.name];
		return fixing.concat([for (rule in TYPED) if (fixing.indexOf(rule.name) < 0) rule.name]);
	}

	/** The rules of `RULES` that `selected` names; `typed` says that the typed rules run, which take the place of some. */
	public static function selected(selected:Map<String, Bool>, typed:Bool):Array<LintRule>
		return [for (rule in RULES) if (selected.exists(rule.name) && !(typed && rule.typedInstead)) rule];

	/** `rules` that have a step in a file's fixes, in the order of the steps. */
	public static function inFixOrder(rules:Array<LintRule>):Array<LintRule> {
		var steps = rules.filter(rule -> rule.fix != null);
		steps.sort((left, right) -> stepOf(left) - stepOf(right));
		return steps;
	}

	static function stepOf(rule:LintRule):Int {
		var fix = rule.fix;
		return fix == null ? 0 : fix.step;
	}

	/** What to do about findings of `rule`, which has no fix; null for a rule with one. */
	public static function guidance(rule:String):Null<String> {
		for (typed in TYPED)
			if (typed.name == rule)
				return typed.guidance;
		return guidanceIn(RULES, rule);
	}

	static function guidanceIn(rules:Array<LintRule>, name:String):Null<String> {
		for (rule in rules)
			if (rule.name == name)
				return rule.guidance;
		return null;
	}

	static function replacement(start:Int, end:Int, text:String):LintEdit
		return {start: start, end: end, text: text};

	static function removal(start:Int, end:Int):LintEdit
		return {start: start, end: end, text: "", statement: true};

	/** A finding whose fix an editor calls `title`, and marks from `start` to where the last of `edits` ends. */
	static function fixable(start:Int, message:String, edits:Array<LintEdit>, ?title:String):LintFinding
		return {start: start, message: message, edits: edits, title: title};

	/** `fixable`, which an editor marks to `end`. */
	static function marked(start:Int, end:Int, message:String, edits:Array<LintEdit>, title:String):LintFinding
		return {start: start, end: end, message: message, edits: edits, title: title};

	/** `fixable` with one replacement, which is what an editor marks. */
	static function replacing(start:Int, message:String, replaceStart:Int, replaceEnd:Int, text:String,
			?title:String):LintFinding
		return {
			start: start,
			from: replaceStart,
			message: message,
			edits: [replacement(replaceStart, replaceEnd, text)],
			title: title
		};

	static function unfixable(start:Int, message:String, ?end:Int):LintFinding
		return {start: start, message: message, edits: [], unfixable: true, end: end};

	/** A finding with a fix when it has a replacement; an empty one of a `statement` removes it with its line. */
	static function rewritten(start:Int, message:String, replaceStart:Null<Int>, replaceEnd:Null<Int>,
			text:Null<String>, title:Null<String>, statement = false):LintFinding {
		if (text == null)
			return unfixable(start, message);
		if (replaceStart == null || replaceEnd == null)
			return fixable(start, message, []);
		return statement && text == "" ? fixable(start, message, [removal(replaceStart, replaceEnd)], title)
			: replacing(start, message, replaceStart, replaceEnd, text, title);
	}

	/** The safe cast to write for `item`, null where its type cannot be tested when the program runs. */
	static function safeCast(context:LintContext, program:AstProgram, item:NoUnsafeCast):Null<SafeCastFix> {
		var code = context.code();
		return code == null ? null : try NoUnsafeCastLint.fix(item, program, code, context.source,
			name -> !NoUnsafeCastLint.importsErasedType(program.imports, name, context.resolve))
			catch (_:haxe.Exception) null;
	}

	/** Where the accessors of the legacy property declared at `start` end: `var name(read, write)`. */
	static function legacyPropertyEnd(code:Array<FormatToken>, start:Int):Int {
		for (index in 0...code.length)
			if (code[index].start == start && index + 6 < code.length)
				return code[index + 6].end;
		return start + "var".byteLength();
	}

	static function reported(items:Array<BugFinding>):Array<LintFinding>
		return [for (item in items) unfixable(item.start, item.message)];

	static function policed(items:Array<PolicyFinding>):Array<LintFinding>
		return [for (item in items) unfixable(item.start, item.message)];

	static function styled(items:Array<StyleFinding>, title:String):Array<LintFinding>
		return [
			for (item in items)
				fixable(item.start, item.message,
				[for (edit in item.edits) replacement(edit.start, edit.end, edit.text)], title)
		];

	/** The findings of a rule that counts each as fixed, with or without a replacement. */
	static function replaced(items:Array<StdlibFinding>):Array<LintFinding>
		return [for (item in items) idiom(item, false)];

	static function replacedOrLeft(items:Array<StdlibFinding>):Array<LintFinding>
		return [for (item in items) idiom(item, item.replacement == null)];

	static function idiom(item:StdlibFinding, unfixable:Bool):LintFinding {
		var text = item.replacement;
		return {
			start: item.start,
			from: item.replaceStart >= 0 ? item.replaceStart : item.start,
			end: item.replaceEnd > item.start ? item.replaceEnd : item.start + 1,
			message: item.message,
			edits: text == null ? [] : [replacement(item.replaceStart, item.replaceEnd, text)],
			unfixable: unfixable,
			title: text == null ? null : 'Replace with "$text"'
		};
	}

	/** Those of `findings`, each with one edit, whose edit starts past the end of the last one taken. */
	static function apart(findings:Array<LintFinding>):Array<LintFinding> {
		var taken:Array<LintFinding> = [], end = 0;
		for (finding in findings)
			if (finding.edits.length > 0 && finding.edits[0].start >= end) {
				taken.push(finding);
				end = finding.edits[0].end;
			}
		return taken;
	}

	/** `apart` of the findings in the order of their edits. */
	static function apartInOrder(findings:Array<LintFinding>):Array<LintFinding> {
		var ordered = findings.filter(finding -> finding.edits.length > 0);
		ordered.sort((left, right) -> left.edits[0].start - right.edits[0].start);
		return apart(ordered);
	}
}
