package lint;

import compiler.Compiler;
import compiler.core.CancellationToken;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.modules.ModuleState;
import compiler.semantic.LambdaName;
import compiler.service.TypedSharedMutableStatics;
import compiler.service.UndisposedFields;
import compiler.types.TypedAst.DiscardedResult;
import compiler.types.TypedAst.IntegerTextUse;
import compiler.types.TypedAst.LintFact;
import compiler.types.TypedAst.MutexDeferRelease;
import compiler.types.TypedAst.NonExceptionThrow;
import compiler.types.TypedAst.TypedefMutation;
import compiler.types.TypedAst.UnboundLocal;
import compiler.types.TypedAst.UnclosedDisposable;

/** What a typed rule reports in a module: offsets into the module's current text (`ModuleState.source`). */
typedef ModuleFinding = {
	final rule:String;
	final start:Int;
	final end:Int;
	final message:String;
}

/**
 * The typed rules an editor shows as a file is written: what an analysis that has already run says of one module, read from the
 * lint facts the module keeps for its units (`ModuleUnit.lintFacts`) and from its declarations. Nothing is typed or parsed for
 * them. `TypedLint` runs the same rules over a program, and says what they find in the same words.
 *
 * An analysis after an edit may leave alone what the edit only moved (`AnalysisTransaction`), whose spans are then in the text
 * before it: each finding is moved with the declaration it is in, and left out when that is gone or was written again.
 */
class ModuleLint {
	/** The rules read of one module. The others of `TypedLint` need the program, or the names the module's source spells. */
	public static final RULES = [
		"unbound-local",
		"throw-non-exception",
		"integer-text",
		"no-typedef-mutation",
		"discarded-result",
		"unclosed-disposable",
		"mutex-defer-release",
		"undisposed-field",
		"shared-mutable-static"
	];

	/** What `rules` find in `module` of `compiler`, by rule and then position. `token` gives up between two rules. */
	public static function find(compiler:Compiler, module:ModuleState, rules:Array<String>,
			?token:CancellationToken):Array<ModuleFinding> {
		var found:Array<ModuleFinding> = [], facts:Null<Array<LintFact>> = null;
		for (rule in rules) {
			if (token != null)
				token.check();
			var spans:Array<{span:SourceSpan, message:String}> = switch rule {
				case "undisposed-field": [
					for (field in UndisposedFields.inModule(compiler, module))
						{span: field.span, message: UndisposedFields.message(field)}
				];
				case "shared-mutable-static": [
					for (item in TypedSharedMutableStatics.inModule(compiler, module))
						{span: item.span, message: TypedSharedMutableStatics.message(item)}
				];
				default:
					var known = facts ?? factsOf(module);
					facts = known;
					ofFacts(rule, known);
			};
			var placed:Array<ModuleFinding> = [], seen:Map<String, Bool> = [];
			for (item in spans) {
				var start = startIn(module.source, item.span), key = '$start:${item.message}';
				// Each typing of a generic function finds what is in its text.
				if (start < 0 || seen.exists(key))
					continue;
				seen.set(key, true);
				placed.push({
					rule: rule,
					start: start,
					end: start + (item.span.end - item.span.start),
					message: item.message
				});
			}
			placed.sort((left, right) -> left.start - right.start);
			for (finding in placed)
				found.push(finding);
		}
		return found;
	}

	/** The facts of the bodies of `module` that typed: one that failed keeps those of its text before. */
	static function factsOf(module:ModuleState):Array<LintFact> {
		var facts:Array<LintFact> = [], failed = module.failedBodies;
		module.units.forEachLintFacts((name, unit) -> {
			var held = unit.lintFacts;
			if (held != null && (failed == null || !failed.exists(LambdaName.outermost(name))))
				for (fact in held)
					facts.push(fact);
		});
		return facts;
	}

	static function ofFacts(rule:String, facts:Array<LintFact>):Array<{span:SourceSpan, message:String}> {
		var found:Array<{span:SourceSpan, message:String}> = [];
		for (fact in facts)
			switch fact {
				case Unbound(local) if (rule == "unbound-local"):
					found.push({span: local.span, message: unboundLocal(local)});
				case NonExceptionThrown(thrown) if (rule == "throw-non-exception"):
					found.push({span: thrown.span, message: nonException(thrown)});
				case IntegerText(use) if (rule == "integer-text"):
					found.push({span: use.span, message: integerText(use)});
				case TypedefMutated(mutation) if (rule == "no-typedef-mutation"):
					found.push({span: mutation.span, message: typedefMutation(mutation)});
				case ResultDiscarded(result) if (rule == "discarded-result"):
					found.push({span: result.span, message: discardedResult(result)});
				case DisposableUnclosed(disposable) if (rule == "unclosed-disposable"):
					found.push({span: disposable.span, message: unclosedDisposable(disposable)});
				case MutexWithoutDefer(release) if (rule == "mutex-defer-release"):
					found.push({span: release.span, message: mutexDeferRelease(release)});
				default:
			}
		return found;
	}

	/** Where `span` starts in `current`, given one in this or an earlier text of the file, or -1 when `current` does not have it. */
	static function startIn(current:SourceFile, span:SourceSpan):Int {
		var file = span.file.origin, now = current.origin;
		if (file == now)
			return span.start;
		var index = file.anchorAt(span.start);
		if (index == SourceFile.FILE_ANCHOR)
			return -1;
		var there = now.anchorIndex(file.anchorId(index));
		if (there < 0 || now.anchorLength(there) != file.anchorLength(index))
			return -1;
		return now.anchorOffset(there) + span.start - file.anchorOffset(index);
	}

	public static function unboundLocal(local:UnboundLocal):String
		return 'local "${local.name}" is Dynamic: nothing fixes ${local.what}';

	public static function nonException(thrown:NonExceptionThrow):String
		return 'throw of ${thrown.thrown}, not an Exception: throw an Exception';

	public static function integerText(use:IntegerTextUse):String
		return '${use.operation} reads a String by integer position or size: use TextIndex, a view or a search';

	public static function typedefMutation(mutation:TypedefMutation):String
		return 'mutating field "${mutation.field}" on anonymous typedef "${mutation.typeName}" '
			+ 'in place uses structural field dispatch: convert the typedef to a class or struct, '
			+ 'or return a new value instead';

	public static function discardedResult(result:DiscardedResult):String
		return 'discarded Result value of type ${result.typeName}: handle it, or drop it with "_ = value;"';

	public static function unclosedDisposable(disposable:UnclosedDisposable):String
		return 'local "${disposable.name}" of Disposable type ${disposable.typeName} is never disposed or escaped: '
			+ 'add "defer ${disposable.name}.dispose();" or transfer ownership';

	public static function mutexDeferRelease(release:MutexDeferRelease):String
		return '"${release.receiver}.acquire()" has no matching "${release.receiver}.release()" in this scope; '
			+ 'add "defer ${release.receiver}.release();"';
}
