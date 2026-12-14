package compiler.types.typing;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstField;
import compiler.types.InlineConstantEvaluator;
import compiler.types.typing.InlineConstantState.ResolvedInlineConstant;

/** Resolves inline fields, detects cycles, and memoizes their typed constant values. */
@:nullSafety(Strict)
class InlineConstantResolver {
	final session:TypingSession;
	final bodyTyper:BodyTyping;
	final dependencyCollectors:Array<Map<String, Bool>> = [];

	public function new(session:TypingSession, bodyTyper:BodyTyping) {
		this.session = session;
		this.bodyTyper = bodyTyper;
	}

	/** Every active initializer consumes nested constants, even when their values were already memoized. */
	public function recordDependency(target:String):Void {
		for (collector in dependencyCollectors)
			collector.set(target, true);
	}

	function recordResolved(key:String, resolved:ResolvedInlineConstant):Void {
		recordDependency(key);
		for (target in resolved.dependencies)
			recordDependency(target);
	}

	public function resolve(owner:String, name:String, span:SourceSpan):Null<ResolvedInlineConstant> {
		var classDecl = session.classDecls.get(owner);
		if (classDecl == null)
			return null;
		var field:Null<AstField> = null;
		for (candidate in classDecl.fields)
			if (candidate.isStatic && candidate.isInline && candidate.name == name) {
				field = candidate;
				break;
			}
		if (field == null || field.initializer == null)
			return null;
		var key = owner + "." + name,
			cached = session.constants.inlineConstants.get(key),
			unit = TypingSession.INLINE_CONSTANT_PREFIX + key;
		// The constant is typed once, as a shared unit of its own: what typing it produces belongs to its first user.
		session.useSharedUnit(unit);
		if (cached != null) {
			recordResolved(key, cached);
			return cached;
		}
		if (session.constants.inlineConstantsInProgress.exists(key))
			fail(DiagnosticCode.ASSIGNMENT_OR_BINDING, 'Cyclic inline constant reference through "$key"', span);
		session.constants.inlineConstantsInProgress.set(key, true);
		var dependencies:Map<String, Bool> = [];
		dependencyCollectors.push(dependencies);
		// An unannotated constant's type is its value's: the field's type asks for it here (`DeclarationTypeTable`).
		final resolvedField = field;
		var typed:Array<ResolvedInlineConstant> = [],
			_ = resolvedField.initializer,
			fieldSpan = resolvedField.span,
			constantOwner = owner,
			constantType = resolvedField.type == null ? null : session.declarations.types.fieldType(owner,
				resolvedField),
			typeParameters = classDecl.typeParameters;
		try {
			session.typeSharedUnit(unit, () -> {
				var expectedType = constantType,
					initializer = bodyTyper.typeInlineInitializer(resolvedField, constantOwner, expectedType,
						typeParameters),
					literal = InlineConstantEvaluator.evaluate(initializer);
				if (literal == null)
					fail(DiagnosticCode.ASSIGNMENT_OR_BINDING,
						'Inline field "$constantOwner.$name" requires a compile-time constant initializer',
						fieldSpan);
				else {
					var targets = [for (target in dependencies.keys()) target];
					targets.sort(Reflect.compare);
					typed.push({
						dependencies: targets,
						initializer: initializer,
						value: bodyTyper.coerce(literal, expectedType == null ? initializer.type : expectedType,
							'inline field "$constantOwner.$name"', DiagnosticCode.ASSIGNMENT_OR_BINDING)
					});
				}
			});
		} catch (error:haxe.Exception) {
			dependencyCollectors.pop();
			session.constants.inlineConstantsInProgress.remove(key);
			throw error;
		}
		dependencyCollectors.pop();
		session.constants.inlineConstantsInProgress.remove(key);
		var resolved = typed[0];
		session.constants.inlineConstants.set(key, resolved);
		recordResolved(key, resolved);
		return resolved;
	}

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}
