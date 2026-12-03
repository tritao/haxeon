package tools;

import compiler.types.Type.CompilerType;
import compiler.types.TypedAst;
import compiler.types.TypedChildren;

/** What a function does with one of its function-typed parameters, most escaping first. */
enum ClosureParameterUse {
	/** Kept past the call: stored, returned, thrown, converted, or assigned to a local. */
	Escapes(how:String);

	/** Captured by a closure the function makes. */
	Captured;

	/** Passed to another call, which may or may not keep it. */
	Forwarded;

	/** Only called, or compared with null. */
	CalledOnly;
}

/**
	Classifies the uses of a function's function-typed parameters, for the `escaping-closure` lint rule. ADR 0015 decides from
	these counts whether such parameters stop escaping by default. A parameter whose type is a nullable function is not one:
	the rule leaves those escaping.
**/
class ClosureParameterUses {
	final name:String;
	var use:ClosureParameterUse = CalledOnly;

	function new(name:String)
		this.name = name;

	/** Whether `type` is a function type, as a parameter that would not escape by default is declared. */
	public static function isClosureType(type:CompilerType):Bool
		return type.match(TFunction(_, _, _));

	/** What `fn` does with its parameter `name`. */
	public static function of(fn:TypedFunction, name:String):ClosureParameterUse {
		var uses = new ClosureParameterUses(name);
		if (fn.cells.exists(name))
			uses.note(Captured);
		uses.statements(fn.statements);
		return uses.use;
	}

	function rank(value:ClosureParameterUse):Int
		return switch value {
			case Escapes(_): 3;
			case Captured: 2;
			case Forwarded: 1;
			case CalledOnly: 0;
		};

	function note(value:ClosureParameterUse):Void
		if (rank(value) > rank(use))
			use = value;

	function isParameter(value:TypedExpression):Bool
		return switch unwrap(value).expression {
			case TLocal(local): local == name;
			default: false;
		};

	static function unwrap(value:TypedExpression):TypedExpression
		return switch value.expression {
			case TCast(inner), TAbiCast(inner), TNullableWrap(inner), TParameterConversion(inner, _): unwrap(inner);
			default: value;
		};

	function statements(items:Array<TypedStatement>):Void
		for (item in items)
			statement(item);

	function statement(item:TypedStatement):Void {
		var kept:Null<String> = switch item {
			case TVar(_, value, _), TAssign(_, value, _),
				TCapturedAssign(_, value, _): isParameter(value) ? "is assigned to a local" : null;
			case TFieldAssign(_, _, value, _), TStaticFieldAssign(_, _, value, _), TIndexAssign(_, _, value, _),
				TMapAssign(_, _, value, _):
				isParameter(value) ? "is stored" : null;
			case TReturn(value, _): isParameter(value) ? "is returned" : null;
			case TThrow(value, _): isParameter(value) ? "is thrown" : null;
			default: null;
		}
		if (kept != null) {
			note(Escapes(kept));
			return;
		}
		TypedChildren.ofStatement(item, expression, statements);
	}

	function argument(value:TypedExpression):Void
		if (isParameter(value))
			note(Forwarded);
		else
			expression(value);

	function expression(value:TypedExpression):Void {
		switch value.expression {
			case TLocal(local) if (local == name):
				note(Escapes("is used as a value"));
			case TClosureCall(callee, arguments):
				if (!isParameter(callee))
					expression(callee);
				for (item in arguments)
					argument(item);
			case TCall(_, arguments), TCNativeCall(_, arguments), TSuperCall(_, arguments), TNew(_, arguments, _):
				for (item in arguments)
					argument(item);
			case TMethodCall(object, _, arguments), TCollectionCall(object, _, arguments):
				expression(object);
				for (item in arguments)
					argument(item);
			case TEqual(left, right):
				// a null check
				if (!isParameter(left))
					expression(left);
				if (!isParameter(right))
					expression(right);
			case TToDynamic(inner), TToInterface(inner, _) if (isParameter(inner)):
				note(Escapes("is converted to Dynamic or an interface"));
			case TLambda(_, _, captures):
				for (capture in captures)
					switch capture.source {
						case CaptureLocal(binding), CaptureCellLocal(binding, _):
							if (binding == name || capture.field == name)
								note(Captured);
						case CaptureExpression(inner):
							if (isParameter(inner)) note(Captured) else expression(inner);
						default:
					}
			default:
				TypedChildren.ofExpression(value.expression, expression, statements);
		}
	}
}
