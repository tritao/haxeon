package compiler.types.analysis;

import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;

/** Conservative syntactic proof that a value method cannot write its receiver. */
class ReceiverMutationInference extends BindingWalker {
	public static inline final PREFIX = "$receiver-readonly:";

	final shape:ReceiverShape;
	final visiting:Map<String, Bool>;
	var mutates = false;

	function new(shape:ReceiverShape, visiting:Map<String, Bool>) {
		super();
		this.shape = shape;
		this.visiting = visiting;
		bind("this", BindingWalker.RECEIVER);
	}

	public static function isReadOnly(declaration:AstClass, fn:AstFunction, isScalar:AstType->Bool):Bool
		return proveReadOnly(new ReceiverShape(declaration, isScalar), fn, []);

	static function proveReadOnly(shape:ReceiverShape, fn:AstFunction, visiting:Map<String, Bool>):Bool {
		if (fn.isExtern == true) return false;
		// Struct methods dispatch to this declaration, so a recursive cycle is safe only if every body in it is safe.
		if (visiting.exists(fn.name)) return true;
		visiting.set(fn.name, true);
		var walker = new ReceiverMutationInference(shape, visiting);
		walker.walkFunction(fn.arguments, fn.body.statements);
		visiting.remove(fn.name);
		return !walker.mutates;
	}

	function receiverCall(name:String):Void {
		var method = shape.methods.get(name);
		if (method == null || !proveReadOnly(shape, method, visiting)) mutates = true;
	}

	override function written(name:String, declaration:Int, span:SourceSpan):Void {
		var root = BindingWalker.rootOf(name);
		if (root == "this" || (declaration == BindingWalker.NONE && shape.fields.exists(root))) mutates = true;
	}

	override function callee(name:String, declaration:Int, span:SourceSpan):Void {
		if (declaration == BindingWalker.NONE && shape.methods.exists(name)) receiverCall(name);
		super.callee(name, declaration, span);
	}

	override function memberCall(local:String, declaration:Int, name:String, dot:Int, span:SourceSpan):Void {
		if (local == "this") receiverCall(name.substring(dot + 1, name.length));
		else if (declaration == BindingWalker.NONE && shape.fields.exists(local)
			&& !shape.finalScalarFields.exists(local)) mutates = true;
		super.memberCall(local, declaration, name, dot, span);
	}

	override function statement(value:AstStatement):Void {
		switch value {
			case FieldAssignment(object, _, _, _),
				IndexAssignment(object, _, _, _) if (isReceiverPlace(object)): mutates = true;
			default:
		}
		super.statement(value);
	}

	override function expression(value:AstExpression):Void {
		switch value {
			case PostfixIncrement(target, _, _) if (isReceiverPlace(target)): mutates = true;
			case MethodCall(Variable("this", _), name, arguments, _):
				receiverCall(name);
				for (argument in arguments) if (containsReceiver(argument)) mutates = true;
			case MethodCall(target, _, _, _) if (isReceiverPlace(target) && !isFinalScalarField(target)):
				mutates = true;
			case Call(_, arguments, _), MethodCall(_, _, arguments, _):
				for (argument in arguments) if (containsReceiver(argument)) mutates = true;
			case Variable(name,
				_) if (resolve(name) == BindingWalker.NONE
				&& shape.getters.exists(BindingWalker.rootOf(name))): mutates = true;
			case Variable(name,
				_) if (StringTools.startsWith(name, "this.") && shape.getters.exists(name.substr(5))): mutates = true;
			case Member(object, field, _) if (isReceiverPlace(object) && shape.getters.exists(field)): mutates = true;
			default:
		}
		super.expression(value);
	}

	function isFinalScalarField(value:AstExpression):Bool
		return switch value {
			case Variable(name,
				_) if (name == BindingWalker.rootOf(name)
				&& resolve(name) == BindingWalker.NONE): shape.finalScalarFields.exists(name);
			case Variable(name,
				_) if (StringTools.startsWith(name, "this.")): shape.finalScalarFields.exists(name.substr(5));
			case Member(Variable("this", _), name, _): shape.finalScalarFields.exists(name);
			default: false;
		};

	function isReceiverPlace(value:AstExpression):Bool
		return switch value {
			case Variable(name, _):
				var root = BindingWalker.rootOf(name);
				root == "this" || (resolve(name) == BindingWalker.NONE && shape.fields.exists(root));
			case Member(object, _, _), Index(object, _, _): isReceiverPlace(object);
			default: false;
		};

	function containsReceiver(value:AstExpression):Bool {
		// Passing a primitive field passes its value, not a writable alias to the receiver.
		// Keep the proof conservative for inferred and composite field types.
		switch value {
			case Variable(name,
				_) if (name == BindingWalker.rootOf(name) && resolve(name) == BindingWalker.NONE
				&& shape.scalarFields.exists(name)):
				return false;
			case Variable(name,
				_) if (StringTools.startsWith(name, "this.") && shape.scalarFields.exists(name.substr(5))):
				return false;
			case Member(Variable("this", _), name, _) if (shape.scalarFields.exists(name)):
				return false;
			default:
		}
		if (isReceiverPlace(value)) return true;
		for (child in compiler.syntax.AstChildren.expressions(value))
			if (containsReceiver(child)) return true;
		return false;
	}
}

/** What a proof needs of the class whose method it walks: its instance fields by kind, and its instance methods. */
private class ReceiverShape {
	public final fields:Map<String, Bool> = [];
	public final scalarFields:Map<String, Bool> = [];
	public final methods:Map<String, AstFunction> = [];
	public final getters:Map<String, Bool> = [];

	/** Final fields of a scalar type: a method called on one works on a copy, so it cannot write the receiver. */
	public final finalScalarFields:Map<String, Bool> = [];

	public function new(declaration:AstClass, isScalar:AstType->Bool) {
		for (field in declaration.fields) if (!field.isStatic) {
			fields.set(field.name, true);
			if (field.readAccess == GetAccess || field.readAccess == DynamicAccess) getters.set(field.name, true);
			else if (field.type != null && isScalar(field.type)) {
				scalarFields.set(field.name, true);
				if (field.isFinal == true) finalScalarFields.set(field.name, true);
			}
		}
		for (method in declaration.methods) if (!method.isStatic) methods.set(method.name, method);
	}
}
