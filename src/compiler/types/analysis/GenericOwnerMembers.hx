package compiler.types.analysis;

import compiler.semantic.GenericSpecializationPolicy;
import compiler.syntax.Ast;
import compiler.syntax.AstPredicates;

/**
 * Which members of a generic class can decide how it holds its type parameters (`TypeRepresentation.genericOwner`), from the class's
 * own source alone. What uses the class reads these members only (`FactAspect.GenericMembers`), so adding, changing or removing
 * another one leaves it as it is. A member that comes to decide it is one of these from then on, which changes that fact.
 *
 * Being one says only that the walks over the class's members have to look at it, so a doubt counts as yes.
 */
class GenericOwnerMembers extends GenericTypeWalker {
	final parameters:Array<String>;

	/** Whether the class is `@:generic`: a function type then keeps the parameters it mentions exact. */
	final generic:Bool;

	function new(owner:AstClass) {
		super(true);
		parameters = owner.typeParameters;
		generic = GenericSpecializationPolicy.isGeneric(owner);
	}

	/** Whether `field` of `owner` is one: static, of an inferred type, or of a type that mentions a parameter. */
	public static function field(owner:AstClass, field:AstField):Bool {
		var type = field.type;
		return field.isStatic || type == null || type.match(InferredType | ErrorType(_))
			|| mentionsAny(type, owner.typeParameters);
	}

	/**
	 * Whether `method` of `owner` is one: static, of an inferred result, whose body then tells its type, or with a type in its
	 * signature or body that holds a parameter inside another type. A parameter by itself, an argument or a result, is held as the
	 * class holds it.
	 */
	public static function method(owner:AstClass, method:AstFunction):Bool {
		var result = method.result;
		if (method.isStatic || result == null || result.match(InferredType | ErrorType(_)))
			return true;
		var members = new GenericOwnerMembers(owner);
		for (argument in method.arguments) {
			var type = argument.type;
			if (type == null || type.match(InferredType | ErrorType(_)) || members.mentions(type))
				return true;
		}
		return members.mentions(result) || members.scanTypes(method);
	}

	static function mentionsAny(type:AstType, parameters:Array<String>):Bool {
		for (parameter in parameters)
			if (AstPredicates.containsSyntaxParameter(type, parameter))
				return true;
		return false;
	}

	/** Whether `type` holds a parameter inside a type that can keep it exact: an applied one, a map or a structure. */
	override function mentions(type:AstType):Bool
		return switch type {
			case NamedType(_): false;
			case ArrayType(element), NullableType(element): mentions(element);
			case FunctionType(arguments, result, _):
				if (generic)
					mentionsAny(type, parameters);
				else {
					var held = mentions(result);
					for (argument in arguments)
						if (mentions(argument))
							held = true;
					held;
				}
			default: mentionsAny(type, parameters);
		};
}
