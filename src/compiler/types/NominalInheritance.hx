package compiler.types;

import compiler.core.InternalError;
import compiler.types.Type.CompilerType;

/** Resolves instantiated class and interface inheritance through one canonical traversal. */
class NominalInheritance {
	final declarations:DeclarationIndex;

	public function new(declarations:DeclarationIndex)
		this.declarations = declarations;

	public function substitutions(type:CompilerType):Map<String, CompilerType> {
		var result:Map<String, CompilerType> = [];
		switch type {
			case TInstance(Class, name, arguments) if (declarations.classes.exists(name.name)):
				bind(declarations.classes.get(name.name).typeParameters, arguments, result);
			case TInstance(Interface, name, arguments) if (declarations.interfaces.exists(name.name)):
				bind(declarations.interfaces.get(name.name).typeParameters, arguments, result);
			default:
		}
		return result;
	}

	public function parents(type:CompilerType):Array<CompilerType> {
		var result:Array<CompilerType> = [],
			substitutions = substitutions(type);
		switch type {
			case TInstance(Class, name, _) if (declarations.classes.exists(name.name)):
				var decl = declarations.classes.get(name.name);
				var base = decl.base;
				if (base != null) {
					var resolved = declarations.resolve(base, decl.span, substitutions);
					if (!resolved.match(TDynamic))
						result.push(resolved);
				}
				for (implemented in decl.interfaces) {
					var resolved = declarations.resolve(implemented, decl.span, substitutions);
					if (!resolved.match(TDynamic))
						result.push(resolved);
				}
			case TInstance(Interface, name, _) if (declarations.interfaces.exists(name.name)):
				var decl = declarations.interfaces.get(name.name);
				for (base in decl.bases) {
					var resolved = declarations.resolve(base, decl.span, substitutions);
					if (!resolved.match(TDynamic))
						result.push(resolved);
				}
			default:
		}
		return result;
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
		if (TypeRelations.equals(actual, expected) || TypeRelations.equalsWithDynamicArguments(actual, expected))
			return true;
		for (parent in parents(actual))
			if (reaches(parent, expected))
				return true;
		return false;
	}

	public function inheritedInterfaces(type:CompilerType):Array<CompilerType> {
		var result:Array<CompilerType> = [];
		collectInterfaces(type, result);
		return result;
	}

	function collectInterfaces(type:CompilerType, result:Array<CompilerType>):Void {
		switch type {
			case TInstance(Interface, _, _):
				result.push(type);
			default:
		}
		for (parent in parents(type))
			collectInterfaces(parent, result);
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
