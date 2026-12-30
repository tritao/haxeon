package compiler.service;

import compiler.core.StdlibNames;
import compiler.modules.ModuleState;
import compiler.runtime.BuiltinMethods;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstType;
import compiler.types.Type.CompilerType;

typedef BuiltinMethodMatch = {
	final state:ModuleState;
	final method:AstFunction;
	final typeParams:Map<String, String>;
}

/**
 * Shared lookup from built-in receiver types (`Array`, `Map`, `String`, `Int`, `Float`) to their stdlib
 * method declarations and receiver-bound type parameters, used by completion, signature help, and fallback navigation.
 */
@:allow(compiler.service)
class BuiltinMemberLookup {
	public static function modulesForReceiver(receiver:CompilerType, includeNumeric = true):Array<String> {
		var inner = unwrapNullable(receiver);
		return switch inner {
			case TArray(_): [StdlibNames.ARRAY_METHODS];
			case TMap(_, _): [StdlibNames.MAP_METHODS];
			case TString: BuiltinMethods.modulesOf("String");
			case TInt if (includeNumeric): [StdlibNames.INT_METHODS];
			case TFloat if (includeNumeric): [StdlibNames.FLOAT_METHODS];
			default: [];
		};
	}

	public static function methodsModuleForTypeName(typeName:String):Null<String>
		return switch typeName {
			case "Int": StdlibNames.INT_METHODS;
			case "Float": StdlibNames.FLOAT_METHODS;
			case "String": StdlibNames.STRING_METHODS;
			case "Array": StdlibNames.ARRAY_METHODS;
			case "Map": StdlibNames.MAP_METHODS;
			default: null;
		};

	public static function isBuiltinMethodsOwner(owner:Null<String>):Bool {
		if (owner == null)
			return false;
		var short = LanguageService.sourceName(owner);
		return short == LanguageService.sourceName(StdlibNames.ARRAY_METHODS)
			|| short == LanguageService.sourceName(StdlibNames.MAP_METHODS)
			|| short == LanguageService.sourceName(StdlibNames.STRING_METHODS)
			|| short == LanguageService.sourceName(StdlibNames.INT_METHODS)
			|| short == LanguageService.sourceName(StdlibNames.FLOAT_METHODS);
	}

	public static function typeHover(typeName:String):Null<String>
		return switch typeName {
			case "Int": "builtin type Int";
			case "Float": "builtin type Float";
			case "Bool": "builtin type Bool";
			case "String": "builtin type String";
			case "Void": "builtin type Void";
			case "Array": "builtin type Array<T>";
			case "Map": "builtin type Map<K, V>";
			case "Dynamic": "builtin type Dynamic";
			default: null;
		};

	public static function unwrapNullable(type:CompilerType):CompilerType
		return switch type {
			case TNullable(element): unwrapNullable(element);
			default: type;
		};

	/** Visits every reachable static receiver method for `receiver` whose name starts with `prefix`. */
	public static function forEachMethod(service:LanguageService, receiver:CompilerType, prefix:String,
			includeNumeric:Bool, visit:(ModuleState, AstFunction, Map<String, String>) -> Bool):Void {
		var inner = unwrapNullable(receiver);
		for (moduleName in modulesForReceiver(inner, includeNumeric)) {
			var modState = service.compiler.readModule(moduleName);
			if (modState == null || !modState.isSourceFile())
				continue;
			var ast = service.parsedAst(modState);
			if (ast == null)
				continue;
			var shortModule = LanguageService.sourceName(moduleName);
			for (declaration in ast.classes)
				if (LanguageService.sourceName(declaration.name) == shortModule)
					for (method in declaration.methods)
						if (method.isStatic && method.visibility.reachable(false) && method.arguments.length > 0
							&& (prefix.byteLength() == 0 || (method.name).startsWith(prefix))) {
							var names:Map<String, String> = [];
							bindTypeParameters(method.arguments[0].type, inner, method.typeParameters ?? [], names);
							if (!visit(modState, method, names))
								return;
						}
		}
	}

	/** Finds the exact built-in receiver method `methodName` on `receiver`, or null. */
	public static function findMethod(service:LanguageService, receiver:CompilerType,
			methodName:String):Null<BuiltinMethodMatch> {
		var found:Null<BuiltinMethodMatch> = null;
		forEachMethod(service, receiver, methodName, true, (modState, method, names) -> {
			if (method.name == methodName) {
				found = {state: modState, method: method, typeParams: names};
				return false;
			}
			return true;
		});
		return found;
	}

	/** Maps each of `parameters` that `declared` names to the part of `actual` at its place, as display text. */
	public static function bindTypeParameters(declared:Null<AstType>, actual:CompilerType, parameters:Array<String>,
			names:Map<String, String>):Void
		switch [declared, actual] {
			case [NamedType(name), _] if (parameters.indexOf(name) >= 0):
				names.set(name, LanguageService.compilerTypeName(actual));
			case [ArrayType(element), TArray(value)] | [NullableType(element), TNullable(value)]:
				bindTypeParameters(element, value, parameters, names);
			case [MapType(key, value), TMap(actualKey, actualValue)]:
				bindTypeParameters(key, actualKey, parameters, names);
				bindTypeParameters(value, actualValue, parameters, names);
			default:
		}
}
