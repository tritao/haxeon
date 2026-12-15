package compiler.types.typing;

import compiler.core.InternalError;
import compiler.syntax.Ast.AstArgument;
import compiler.syntax.Ast.AstField;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.AstBody;
import compiler.types.analysis.BodyResolution;
import compiler.types.analysis.BodyResolution.BodyResolutionScratch;
import haxe.ds.ObjectMap;

/**
 * The resolutions of syntax that is typed more than once: a field's or an inline constant's initializer, an argument's
 * default value, which is typed at every call that omits it, and a generic function's body, which each specialization types
 * and each call instantiates (`GenericInstantiation`). Each is made once, the first time it is needed, and kept with its
 * syntax for the typing session (docs/design/BODY_RESOLUTION.md). The primary session takes the cache
 * started by declaration printing. Workers have separate caches. A body's is kept by its `AstBody`, which the function's
 * copies share; a function typed once resolves its body without keeping it.
 */
@:nullSafety(Strict)
class SyntaxResolutions {
	final initializers = new ObjectMap<AstField, BodyResolution>();
	final defaults = new ObjectMap<AstArgument, BodyResolution>();
	final scratch = new BodyResolutionScratch();
	final bodies = new ObjectMap<AstBody, BodyResolution>();

	public function new() {}

	/** The resolution of `field`'s initializer. */
	public function ofInitializer(field:AstField):BodyResolution {
		var found = initializers.get(field);
		if (found == null) {
			var initializer = field.initializer;
			if (initializer == null)
				throw new InternalError('Field "${field.name}" has no initializer to resolve');
			found = BodyResolution.ofExpression(initializer);
			initializers.set(field, found);
		}
		return found;
	}

	/** A function typed once uses the same scratch space without entering the cache. */
	public function resolveBody(fn:AstFunction):BodyResolution
		return BodyResolution.ofBody(fn.arguments, fn.body, null, scratch);

	/** The resolution of `fn`'s body, shared by the copies of `fn`: their parameters differ only in type. */
	public function ofFunction(fn:AstFunction):BodyResolution {
		var body = fn.body, found = bodies.get(body);
		if (found == null) {
			found = resolveBody(fn);
			bodies.set(body, found);
		}
		return found;
	}

	/** The resolution of `argument`'s default value. */
	public function ofDefault(argument:AstArgument):BodyResolution {
		var found = defaults.get(argument);
		if (found == null) {
			var value = argument.defaultValue;
			if (value == null)
				throw new InternalError('Argument "${argument.name}" has no default value to resolve');
			found = BodyResolution.ofExpression(value);
			defaults.set(argument, found);
		}
		return found;
	}
}
