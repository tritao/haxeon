package compiler.types;

import compiler.core.InternalError;
import compiler.semantic.GenericSpecializationPolicy;
import compiler.types.Type.CompilerType;

/** Resolves instantiated class and interface inheritance through one canonical traversal. */
class NominalInheritance {
	final declarations:DeclarationIndex;

	public function new(declarations:DeclarationIndex)
		this.declarations = declarations;

	public function substitutions(type:CompilerType):Map<String, CompilerType> {
		switch type {
			case TInstance(Class, name, arguments):
				if (arguments.length == 0)
					return DeclarationIndex.NO_SUBSTITUTIONS;
				var decl = declarations.classes.headerById(name.symbol);
				if (decl == null || decl.typeParameters.length == 0)
					return DeclarationIndex.NO_SUBSTITUTIONS;
				var result:Map<String, CompilerType> = [];
				bind(decl.typeParameters, arguments, result);
				return result;
			case TInstance(Interface, name, arguments):
				if (arguments.length == 0)
					return DeclarationIndex.NO_SUBSTITUTIONS;
				var decl = declarations.interfaces.getById(name.symbol);
				if (decl == null || decl.typeParameters.length == 0)
					return DeclarationIndex.NO_SUBSTITUTIONS;
				var result:Map<String, CompilerType> = [];
				bind(decl.typeParameters, arguments, result);
				return result;
			default:
				return DeclarationIndex.NO_SUBSTITUTIONS;
		}
	}

	static final EMPTY_PARENTS:std.collections.ReadonlyArray<CompilerType> = [];

	public function parents(type:CompilerType):std.collections.ReadonlyArray<CompilerType> {
		switch type {
			case TInstance(Class, name, arguments):
				var decl = declarations.classes.headerById(name.symbol);
				if (decl == null)
					return EMPTY_PARENTS;
				var base = decl.base;
				if (base == null && decl.interfaces.length == 0)
					return EMPTY_PARENTS;
				var result:Array<CompilerType> = [],
					subs = arguments.length == 0 ? null : substitutions(type);
				if (base != null) {
					var resolved = declarations.resolve(base, decl.span, subs);
					if (!resolved.match(TDynamic))
						result.push(resolved);
				}
				for (implemented in decl.interfaces) {
					var resolved = declarations.resolve(implemented, decl.span, subs);
					if (!resolved.match(TDynamic))
						result.push(resolved);
				}
				return result;
			case TInstance(Interface, name, arguments):
				var decl = declarations.interfaces.getById(name.symbol);
				if (decl == null || decl.bases.length == 0)
					return EMPTY_PARENTS;
				var result:Array<CompilerType> = [],
					subs = arguments.length == 0 ? null : substitutions(type);
				for (base in decl.bases) {
					var resolved = declarations.resolve(base, decl.span, subs);
					if (!resolved.match(TDynamic))
						result.push(resolved);
				}
				return result;
			default:
				return EMPTY_PARENTS;
		}
	}

	public function project(type:CompilerType, target:String):Null<CompilerType> {
		var typeName = name(type);
		if (typeName != null && typeName == target)
			return type;
		for (parent in parents(type)) {
			var projected = project(parent, target);
			if (projected != null)
				return projected;
		}
		return null;
	}

	public function reaches(actual:CompilerType, expected:CompilerType):Bool {
		var dynamicMatch = !isGenericClass(expected);
		if (TypeRelations.equals(actual, expected)
			|| (dynamicMatch && TypeRelations.equalsWithDynamicArguments(actual, expected)))
			return true;
		switch [actual, expected] {
			case [TInstance(Class, _, _), TInstance(Class, _, _)]:
				return reachesClass(actual, expected, dynamicMatch);
			case [TInstance(Class, _, _), _] | [TInstance(Interface, _, _), _]:
			default:
				// Only classes and interfaces have parents (`parents`).
				return false;
		}
		var seen:Map<Int, Bool> = [];
		return reachesWithSeen(actual, expected, dynamicMatch, seen);
	}

	function reachesClass(actual:CompilerType, expected:CompilerType, dynamicMatch:Bool):Bool {
		var current = actual;
		var seen:Null<Map<Int, Bool>> = null;
		while (true) {
			switch current {
				case TInstance(Class, name, arguments):
					var decl = declarations.classes.headerById(name.symbol);
					if (decl == null)
						return false;
					var base = decl.base;
					if (base == null)
						return false;
					var subs = arguments.length == 0 ? null : substitutions(current);
					var parent = declarations.resolve(base, decl.span, subs);
					if (parent.match(TDynamic))
						return false;
					if (TypeRelations.equals(parent, expected)
						|| (dynamicMatch && TypeRelations.equalsWithDynamicArguments(parent, expected)))
						return true;
					switch parent {
						case TInstance(Class, parentName, _):
							if (seen == null)
								seen = [name.index => true];
							if (seen.exists(parentName.index))
								return false;
							seen.set(parentName.index, true);
							current = parent;
						default:
							return false;
					}
				default:
					return false;
			}
		}
	}

	function reachesWithSeen(actual:CompilerType, expected:CompilerType, dynamicMatch:Bool,
			seen:Map<Int, Bool>):Bool {
		switch actual {
			case TInstance(_, name, _):
				if (seen.exists(name.index))
					return false;
				seen.set(name.index, true);
			default:
		}
		for (parent in parents(actual)) {
			if (TypeRelations.equals(parent, expected)
				|| (dynamicMatch && TypeRelations.equalsWithDynamicArguments(parent, expected)))
				return true;
			if (reachesWithSeen(parent, expected, dynamicMatch, seen))
				return true;
		}
		return false;
	}

	/**
	 * Whether `type` is an instance of a `@:generic` class. Each of its instances is a class of its own
	 * (`GenericSpecializationPolicy.decideOwner`), `G<Dynamic>` included, so a `Dynamic` argument does not stand for another one
	 * there (`TypeRelations.equalsWithDynamicArguments`), as in Haxe: the value would be cast to an unrelated class. An interface it
	 * implements, or `Dynamic` itself, still holds any of them.
	 */
	public function isGenericClass(type:CompilerType):Bool
		return switch type {
			case TInstance(Class, name, _):
				var decl = declarations.classes.headerById(name.symbol);
				decl != null && GenericSpecializationPolicy.isGeneric(decl);
			default: false;
		};

	/**
	 * The interfaces `type` implements or extends, directly or through its bases, each instantiation once: an interface reached
	 * twice with other arguments is listed twice, so a check that an interface is inherited one way sees both.
	 */
	public function inheritedInterfaces(type:CompilerType):Array<CompilerType> {
		var result:Array<CompilerType> = [];
		var seen:Map<Int, Array<CompilerType>> = [];
		collectInterfaces(type, result, seen);
		return result;
	}

	function collectInterfaces(type:CompilerType, result:Array<CompilerType>,
			seen:Map<Int, Array<CompilerType>>):Void {
		switch type {
			case TInstance(kind, name, arguments):
				var instances = seen.get(name.index);
				if (instances == null)
					seen.set(name.index, [type]);
				else if (arguments.length == 0
					|| instances.any(instance -> TypeRelations.equals(instance, type)))
					return;
				else
					instances.push(type);
				if (kind == Interface)
					result.push(type);
			default:
		}
		for (parent in parents(type))
			collectInterfaces(parent, result, seen);
	}

	public static function name(type:CompilerType):Null<String>
		return switch type {
			case TInstance(_, name, _): name.name;
			default: null;
		};

	static function bind(parameters:Array<String>, arguments:Array<CompilerType>,
			result:Map<String, CompilerType>):Void {
		if (parameters.length != arguments.length)
			throw new InternalError("Nominal type argument arity mismatch");
		for (index in 0...arguments.length)
			result.set(parameters[index], arguments[index]);
	}
}
