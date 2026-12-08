package compiler.semantic;

import compiler.ffi.NativeLayout;
import compiler.runtime.RuntimeShape.RuntimeShapes;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstType;
import compiler.types.Type.CompilerType;

typedef SpecializationDecision = {
	final representation:CompilerType;
	final policy:String;
}

/** Chooses stable concrete or shape-shared representations for generic bodies. */
class GenericSpecializationPolicy {
	/**
	 * The policy of a parameter with a constraint: specialized exactly, since its members are reached through the bound in
	 * the body and on the type argument in a specialization.
	 */
	public static inline final CONSTRAINED = "constrained";

	/** Select an owner parameter's representation for a value-specialized class. */
	public static function decideOwner(owner:AstClass, parameter:String, semantic:CompilerType,
			requiresLayoutSpecialization:CompilerType->Bool):SpecializationDecision {
		if (isGeneric(owner))
			return {representation: semantic, policy: "layout"};
		if (owner.typeConstraints != null)
			for (constraint in owner.typeConstraints)
				if (constraint.parameter == parameter)
					return {representation: semantic, policy: CONSTRAINED};
		if (requiresLayoutSpecialization(semantic))
			return {representation: semantic, policy: "layout"};
		if (owner.base != null && containsNested(owner.base, parameter, false))
			return {representation: semantic, policy: "layout"};
		for (interfaceType in owner.interfaces)
			if (containsNested(interfaceType, parameter, false))
				return {representation: semantic, policy: "layout"};
		for (field in owner.fields)
			if (!field.isStatic && field.type != null && containsNested(field.type, parameter, false))
				return {representation: semantic, policy: "layout"};
		for (method in owner.methods) {
			if (method.isStatic || method.typeParameters != null && method.typeParameters.indexOf(parameter) >= 0)
				continue;
			for (argument in method.arguments)
				if (containsNested(argument.type, parameter, false))
					return {representation: semantic, policy: "layout"};
			if (containsNested(method.result, parameter, false))
				return {representation: semantic, policy: "layout"};
		}
		return shared(semantic);
	}

	/** Whether `owner` is declared `@:generic`: each of its instances is specialized for its exact type arguments, as Haxe does. */
	public static function isGeneric(owner:AstClass):Bool {
		for (entry in owner.metadata)
			if (entry.name == "generic")
				return true;
		return false;
	}

	/**
	 * Select a function's type parameter's representation. `receiver` is the underlying type of the abstract whose instance
	 * method `fn` is, the value its body reads as `this`: like an argument's type, a parameter nested in it (`{first:A,
	 * second:B}`, `Array<T>`) is part of the value's layout, so the body is specialized for it exactly.
	 */
	public static function decide(fn:AstFunction, parameter:String, semantic:CompilerType,
			requiresLayoutSpecialization:Null<CompilerType->Bool> = null, ?receiver:AstType):SpecializationDecision {
		// A body typed for its signature in its own type parameters (an unannotated generic declaration's, which
		// `DeclarationTypeTable` types) calls with one of them: it has no runtime shape, and is kept as it is.
		switch semantic {
			case TTypeParameter(_, _):
				return {representation: semantic, policy: "layout"};
			default:
		}
		var constraints = fn.typeConstraints;
		if (constraints != null)
			for (constraint in constraints)
				if (constraint.parameter == parameter)
					return {representation: semantic, policy: CONSTRAINED};
		// Native scalars and records have no runtime shape of their own: a shared body would read
		// `RawPtr<T>` or `sizeof<T>()` with another type's size, so they specialize exactly.
		if (requiresLayoutSpecialization == null
			? NativeLayout.containsNativeLayoutType(semantic) : requiresLayoutSpecialization(semantic))
			return {representation: semantic, policy: "layout"};
		for (argument in fn.arguments)
			if (containsNested(argument.type, parameter, false))
				return {representation: semantic, policy: "layout"};
		if (containsNested(fn.result, parameter, false))
			return {representation: semantic, policy: "layout"};
		if (receiver != null && containsNested(receiver, parameter, false))
			return {representation: semantic, policy: "layout"};
		return shared(semantic);
	}

	/**
	 * The representation a body shares with others of `semantic`'s runtime shape. A type parameter has no shape: it is met where a
	 * generic body is typed with its parameters as themselves, to check it (an abstract's member nothing calls), and is kept.
	 */
	static function shared(semantic:CompilerType):SpecializationDecision
		return switch semantic {
			case TTypeParameter(_, _): {representation: semantic, policy: "parameter"};
			default: {representation: RuntimeShapes.representative(semantic), policy: "shape"};
		};

	static function containsNested(type:AstType, parameter:String, nested:Bool):Bool
		return switch type {
			case NamedType(name): nested && name == parameter;
			case AppliedType(_, arguments): containsAny(arguments, parameter);
			case ArrayType(element), NullableType(element): containsNested(element, parameter, true);
			case MapType(key, value): containsNested(key, parameter, true) || containsNested(value, parameter, true);
			case FunctionType(arguments, result, _): containsAny(arguments, parameter)
				|| containsNested(result, parameter, true);
			case AnonymousType(fields):
				var found = false;
				for (field in fields)
					if (containsNested(field.type, parameter, true))
						found = true;
				found;
			default: false;
		};

	static function containsAny(types:Array<AstType>, parameter:String):Bool {
		for (type in types)
			if (containsNested(type, parameter, true))
				return true;
		return false;
	}
}
