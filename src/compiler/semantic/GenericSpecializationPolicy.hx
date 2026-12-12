package compiler.semantic;

import compiler.ffi.NativeLayout;
import compiler.runtime.RuntimeShape.RuntimeShapes;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstType;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;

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

	/**
	 * Select an owner parameter's representation for a value-specialized class. `requiresLayoutSpecialization` says whether the
	 * argument, as this parameter of this owner holds it, needs its exact layout (a value, a generic enum the owner holds, a
	 * structure that holds the parameter). With `shareReferences` false (a map's storage) a `@:generic` owner's reference argument
	 * is kept exact. `Dynamic` is the shared specialization's own argument either way, so a specialization requested again from its
	 * representation (a warm rebuild's kept owner) is the same one.
	 */
	public static function decideOwner(owner:AstClass, parameter:String, semantic:CompilerType,
			requiresLayoutSpecialization:CompilerType->Bool, shareReferences = true):SpecializationDecision {
		if (isGeneric(owner))
			return (semantic.match(TDynamic) || shareReferences)
				&& sharesReference(owner, parameter, semantic, requiresLayoutSpecialization)
				? shared(semantic) : {representation: semantic, policy: "layout"};
		if (isConstrained(owner, parameter))
			return {representation: semantic, policy: CONSTRAINED};
		if (requiresLayoutSpecialization(semantic))
			return {representation: semantic, policy: "layout"};
		if (inheritsParameter(owner, parameter))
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

	/**
	 * Whether `owner` is declared `@:generic`: each of its instances is specialized for its arguments' layouts, as Haxe does, with
	 * every reference argument of a parameter that only holds it sharing one specialization (`sharesReference`).
	 */
	public static function isGeneric(owner:AstClass):Bool {
		for (entry in owner.metadata)
			if (entry.name == "generic")
				return true;
		return false;
	}

	/**
	 * Whether the `@:generic` owner's `parameter` takes `semantic` as the one reference specialization, `Dynamic`, which every
	 * reference argument of it shares (as .NET's `__Canon` does), instead of a class of its own. A reference has one layout, so a
	 * class of its own buys nothing but code: the shared one is the erased class's representation of the parameter, which every
	 * class without `@:generic` already uses for every reference argument, with the same boundary casts at its callers. What the
	 * body does with a value of the parameter is made for `Dynamic` (`==`, `Std.string`, a null test), and for the arguments
	 * shared that is what their own type does: a class compares by identity, a `String` by its text, a struct or an enum, whose
	 * `==` is declared, is not shared.
	 *
	 * A parameter is specialized exactly instead where its argument's identity reaches the body or its layout matters:
	 * - it has a constraint: its members are the argument's own, and a `Hashable` key hashes as its type does;
	 * - the argument is not a plain reference (`isSharedReference`), or holds a value, or the owner holds the parameter in a
	 *   generic enum or a structure (`requiresLayoutSpecialization`);
	 * - the owner's base or an interface it implements takes the parameter: the inherited and dispatched signatures are the
	 *   argument's own.
	 * - the owner's signatures hold the parameter in a function type, or pass it to another `@:generic` class that keeps it exact
	 *   (`TypeRepresentation.keepsParameterExact`): a function would cross through an adapter at every call, and the other class's
	 *   specialization is the argument's own.
	 */
	static function sharesReference(owner:AstClass, parameter:String, semantic:CompilerType,
			requiresLayoutSpecialization:CompilerType->Bool):Bool
		return isSharedReference(semantic) && !isConstrained(owner, parameter)
			&& !inheritsParameter(owner, parameter) && !requiresLayoutSpecialization(semantic);

	/**
	 * Whether `type` is a reference whose value crosses to `Dynamic` and back as itself: a class or interface instance, a `String`,
	 * an array, `Dynamic`, or a nullable or abstract of one. A function is not one (crossing adapts it, a new closure each time), nor
	 * is a structure (its record is its field set's), a map (a handle a map of `Dynamic` boxes) or an enum (its `==` is its own).
	 */
	static function isSharedReference(type:CompilerType):Bool
		return switch type {
			case TString | TDynamic | TArray(_): true;
			case TInstance(NominalKind.Class | NominalKind.Interface, _, _): true;
			case TNullable(inner), TAbstract(_, _, inner): isSharedReference(inner);
			default: false;
		};

	/** Whether `owner` declares a constraint on `parameter`. */
	public static function isConstrained(owner:AstClass, parameter:String):Bool {
		if (owner.typeConstraints != null)
			for (constraint in owner.typeConstraints)
				if (constraint.parameter == parameter)
					return true;
		return false;
	}

	/** Whether `owner`'s base or one of its interfaces takes `parameter` among its type arguments. */
	public static function inheritsParameter(owner:AstClass, parameter:String):Bool {
		if (owner.base != null && containsNested(owner.base, parameter, false))
			return true;
		for (interfaceType in owner.interfaces)
			if (containsNested(interfaceType, parameter, false))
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
