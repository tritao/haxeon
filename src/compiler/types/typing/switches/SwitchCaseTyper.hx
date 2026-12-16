package compiler.types.typing.switches;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstExpression;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedSwitchBinding;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.analysis.Scope;
import compiler.types.typing.BodyTyping;
import compiler.types.typing.BodyTyper;
import compiler.types.typing.switches.SwitchTypingRules.SwitchArmId;
import compiler.types.typing.switches.SwitchTypingRules.SwitchArrayPatternId;
import compiler.types.typing.switches.SwitchTypingRules.SwitchPredicateId;

/** One pattern of a case, matched, before the case's guard is known (`SwitchCaseTyper.arm`). */
typedef SwitchPatternMatch = {
	final valueId:TypedExprId;
	final subjectBinding:Null<TypedLocal>;
	final arrayPattern:Null<SwitchArrayPatternId>;
	final isCatchAll:Bool;
	final enumName:Null<String>;
	final constructorIndex:Int;
	final bindings:Array<TypedSwitchBinding>;
	final predicates:Array<SwitchPredicateId>;
	final span:SourceSpan;
}

private typedef PatternName = {
	name:String,
	type:CompilerType,
	span:SourceSpan,
	binding:compiler.types.analysis.Scope.LocalBinding
};

/**
 * Types the patterns of one switch case, for statement and expression switches alike (docs/design/SWITCH_CASES.md). The first
 * pattern declares the case's bindings in the case's scope, where its guard and body are typed once. Every other pattern binds
 * the same names, with types assignable to the first's, as Haxe requires, and its bindings are the first's locals, so the
 * body reads them whichever pattern matched.
 */
@:nullSafety(Strict)
class SwitchCaseTyper {
	final bodyTyper:BodyTyping;

	public function new(bodyTyper:BodyTyping)
		this.bodyTyper = bodyTyper;

	/**
	 * The patterns of a case, typed in order. `caseScope` gets the first pattern's bindings; `outer` is the switch's scope.
	 * `guarded` says whether the case has a guard: without one, a pattern another case already matched is a duplicate.
	 */
	public function typePatterns(patterns:Array<AstExpression>, caseSpan:SourceSpan, subjectId:TypedExprId,
			tupleTypes:Null<Array<CompilerType>>, constantType:Null<CompilerType>, outer:Scope, caseScope:Scope,
			guarded:Bool, seenCases:Map<String, Bool>):Array<SwitchPatternMatch> {
		var b = bodyTyper.activeBuilder,
			matches:Array<SwitchPatternMatch> = [], firstNames:Array<PatternName> = [];
		for (index in 0...patterns.length) {
			var scope = index == 0 ? caseScope : Scope.alternative(outer),
				names:Array<PatternName> = [],
				saved = bodyTyper.patternNames;
			bodyTyper.patternNames = names;
			var match:SwitchPatternMatch;
			try
				match = typePattern(patterns[index], caseSpan, subjectId, tupleTypes, constantType, outer, scope)
			catch (error:haxe.Exception) {
				bodyTyper.patternNames = saved;
				throw error;
			}
			bodyTyper.patternNames = saved;
			if (index == 0)
				firstNames = names;
			else
				match = sharedBindings(match, names, firstNames, scope, caseScope);
			var caseKey = match.arrayPattern == null ? bodyTyper.switchCaseKeyId(b, match.valueId,
				match.predicates) : bodyTyper.switchArrayPatternKeyId(b, match.arrayPattern);
			if (match.isCatchAll)
				seenCases.set("$catchall", true);
			if (caseKey != null && !guarded) {
				if (seenCases.exists(caseKey))
					fail(DiagnosticCode.LOOKUP_OR_DECLARATION, "Duplicate switch case", caseSpan);
				seenCases.set(caseKey, true);
			}
			matches.push(match);
		}
		return matches;
	}

	/** The arm of `match` once the case's guard is typed; every pattern of a case has the same guard. */
	public static function arm(match:SwitchPatternMatch, guardId:TypedExprId):SwitchArmId
		return {
			valueId: match.valueId,
			subjectBinding: match.subjectBinding,
			arrayPattern: match.arrayPattern,
			isCatchAll: match.isCatchAll,
			guardId: guardId,
			enumName: match.enumName,
			constructorIndex: match.constructorIndex,
			bindings: match.bindings,
			predicates: match.predicates,
			span: match.span
		};

	function typePattern(pattern:AstExpression, caseSpan:SourceSpan, subjectId:TypedExprId,
			tupleTypes:Null<Array<CompilerType>>, constantType:Null<CompilerType>, outer:Scope,
			scope:Scope):SwitchPatternMatch {
		var b = bodyTyper.activeBuilder,
			subjectType = b.exprTypeAt(subjectId),
			classified = tupleTypes == null ? bodyTyper.switchCasePattern(pattern, subjectType,
				scope) : bodyTyper.switchTuplePattern(pattern, tupleTypes, caseSpan, scope),
			enumPattern = classified.enumPattern,
			valueId = classified.isCatchAll
				|| classified.arrayPattern != null ? subjectId : enumPattern == null ? typeCaseConstantId(classified.value,
				subjectType, constantType, outer) : enumPattern.valueId,
			enumName:Null<String> = enumPattern == null ? null : enumPattern.enumName,
			constructorIndex = enumPattern == null ? -1 : enumPattern.index;
		if (enumPattern == null) {
			var literal = BodyTyper.enumLiteralId(b, valueId);
			if (literal != null) {
				enumName = literal.name;
				constructorIndex = literal.index;
			}
		}
		return {
			valueId: valueId,
			subjectBinding: classified.subjectBinding,
			arrayPattern: classified.arrayPattern,
			isCatchAll: classified.isCatchAll,
			enumName: enumName,
			constructorIndex: constructorIndex,
			bindings: enumPattern == null ? [] : enumPattern.bindings,
			predicates: enumPattern == null ? [] : enumPattern.predicates,
			span: caseSpan
		};
	}

	/** A constant case, typed as the subject's value: `case null` alone is typed as the (nullable) subject. */
	function typeCaseConstantId(value:AstExpression, subjectType:CompilerType, constantType:Null<CompilerType>,
			scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder,
			type = constantType == null
			|| compiler.syntax.AstPredicates.isNullExpression(value) ? subjectType : constantType;
		return bodyTyper.requireCaseConstantId(b, bodyTyper.coerceId(bodyTyper.typePatternValueId(value, scope, type),
			type, "switch case", DiagnosticCode.PATTERN_OR_DEFER));
	}

	/**
	 * `match`, a later pattern typed in `scope`, with its bindings made the first pattern's locals in `caseScope`, once its
	 * names are checked against the first's (`names` against `firstNames`).
	 */
	function sharedBindings(match:SwitchPatternMatch, names:Array<PatternName>, firstNames:Array<PatternName>,
			scope:Scope,
			caseScope:Scope):SwitchPatternMatch {
		var locals:Map<TypedLocal, TypedLocal> = [];
		for (bound in names) {
			var first = named(firstNames, bound.name);
			if (first == null)
				fail(DiagnosticCode.PATTERN_OR_DEFER,
					'Variable ${bound.name} must appear exactly once in each sub-pattern', bound.span);
			else if (!bodyTyper.isAssignableTo(bound.type, first.type))
				// Reported at the first pattern's binding, as Haxe does.
				fail(DiagnosticCode.TYPE_CONSTRAINT,
					'${compiler.semantic.SemanticSignature.display(bound.type)} should be ${compiler.semantic.SemanticSignature.display(first.type)}',
					first.span);
			if (first != null)
				locals.set(bound.binding.local, first.binding.local);
		}
		for (first in firstNames)
			if (named(names, first.name) == null)
				fail(DiagnosticCode.PATTERN_OR_DEFER,
					'Variable ${first.name} must appear exactly once in each sub-pattern', first.span);
		function shared(own:TypedLocal):TypedLocal
			return locals.get(own) ?? own;
		function local(own:Null<TypedLocal>):Null<TypedLocal>
			return own == null ? null : shared(own);
		function bindings(list:Array<TypedSwitchBinding>):Array<TypedSwitchBinding>
			return [for (binding in list)
				{
					local: shared(binding.local),
					type: binding.type,
					fieldStorageType: binding.fieldStorageType,
					index: binding.index,
					path: binding.path
				}];
		var arrayPattern = match.arrayPattern;
		return {
			valueId: match.valueId,
			subjectBinding: local(match.subjectBinding),
			arrayPattern: arrayPattern == null ? null : {elements: [for (element in arrayPattern.elements)
				{
					type: element.type,
					valueId: element.valueId,
					subjectBinding: local(element.subjectBinding),
					isCatchAll: element.isCatchAll,
					constructorIndex: element.constructorIndex,
					bindings: bindings(element.bindings),
					predicates: element.predicates
				}]},
			isCatchAll: match.isCatchAll,
			enumName: match.enumName,
			constructorIndex: match.constructorIndex,
			bindings: bindings(match.bindings),
			predicates: match.predicates,
			span: match.span
		};
	}

	static function named(names:Array<PatternName>, name:String):Null<PatternName> {
		for (bound in names)
			if (bound.name == name)
				return bound;
		return null;
	}

	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}
