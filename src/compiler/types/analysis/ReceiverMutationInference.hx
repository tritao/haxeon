package compiler.types.analysis;

import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstExprId;
import compiler.syntax.AstBody.AstExprKind;
import compiler.syntax.AstBody.AstStmtId;
import compiler.syntax.AstBody.AstStmtKind;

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

	public static function isReadOnly(declaration:AstClass, fn:AstFunction, isScalar:(AstType) -> Bool):Bool
		return proveReadOnly(new ReceiverShape(declaration, isScalar), fn, []);

	static function proveReadOnly(shape:ReceiverShape, fn:AstFunction, visiting:Map<String, Bool>):Bool {
		if (fn.isExtern == true) return false;
		// A value whose fields are all final cannot be written in place, by its methods or anything they call.
		if (shape.immutable) return true;
		// Struct methods dispatch to this declaration, so a recursive cycle is safe only if every body in it is safe.
		if (visiting.exists(fn.name)) return true;
		visiting.set(fn.name, true);
		var walker = new ReceiverMutationInference(shape, visiting);
		walker.walkFunctionBody(fn.arguments, fn.body);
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
		if (local == "this") receiverCall(name.slice(name.utf8Bytes().textIndex(dot + 1)));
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
				_) if (StringTools.startsWith(name, "this.") && shape.getters.exists(name.removePrefix("this.")))
				: mutates = true;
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
				_) if (StringTools.startsWith(name, "this."))
				: shape.finalScalarFields.exists(name.removePrefix("this."));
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
				_) if (StringTools.startsWith(name, "this.") && shape.scalarFields.exists(name.removePrefix("this."))):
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

	override function columnarStatement(body:AstBody, id:AstStmtId):Void {
		switch body.stmtKindAt(id) {
			case SFieldAssignment | SIndexAssignment:
				if (isReceiverPlaceColumnar(body, body.stmtArg0At(id))) mutates = true;
			default:
		}
		super.columnarStatement(body, id);
	}

	override function columnarExpression(body:AstBody, id:AstExprId):Void {
		switch body.exprKindAt(id) {
			case KPostfixIncrement:
				if (isReceiverPlaceColumnar(body, body.exprArg0At(id))) mutates = true;
			case KMethodCall:
				var targetId:AstExprId = body.exprArg0At(id);
				var meta = body.exprAuxAt(id);
				var argStart = meta < 0 ? 0 : body.poolAt(meta);
				var argCount = meta < 0 ? 0 : body.poolAt(meta + 1);
				if (body.exprKindAt(targetId) == KVariable && body.strings[body.exprArg0At(targetId)] == "this") {
					receiverCall(body.strings[body.exprArg1At(id)]);
					for (i in 0...argCount)
						if (containsReceiverColumnar(body, body.poolAt(argStart + i))) mutates = true;
				} else if (isReceiverPlaceColumnar(body, targetId) && !isFinalScalarFieldColumnar(body, targetId)) {
					mutates = true;
				} else {
					for (i in 0...argCount)
						if (containsReceiverColumnar(body, body.poolAt(argStart + i))) mutates = true;
				}
			case KCall:
				var start = body.exprArg1At(id), aux = body.exprAuxAt(id);
				var count = aux >= 0 ? (aux >>> 1) : body.poolAt(~aux);
				for (i in 0...count)
					if (containsReceiverColumnar(body, body.poolAt(start + i))) mutates = true;
			case KVariable:
				var name = body.strings[body.exprArg0At(id)];
				if (resolve(name) == BindingWalker.NONE && shape.getters.exists(BindingWalker.rootOf(name)))
					mutates = true;
				else if (StringTools.startsWith(name, "this.") && shape.getters.exists(name.removePrefix("this.")))
					mutates = true;
			case KMember:
				if (isReceiverPlaceColumnar(body, body.exprArg0At(id))
					&& shape.getters.exists(body.strings[body.exprArg1At(id)])) mutates = true;
			default:
		}
		super.columnarExpression(body, id);
	}

	function isFinalScalarFieldColumnar(body:AstBody, id:AstExprId):Bool
		return switch body.exprKindAt(id) {
			case KVariable:
				var name = body.strings[body.exprArg0At(id)];
				if (name == BindingWalker.rootOf(name) && resolve(name) == BindingWalker.NONE)
					shape.finalScalarFields.exists(name);
				else if (StringTools.startsWith(name, "this."))
					shape.finalScalarFields.exists(name.removePrefix("this."));
				else false;
			case KMember:
				var objId:AstExprId = body.exprArg0At(id);
				body.exprKindAt(objId) == KVariable && body.strings[body.exprArg0At(objId)] == "this"
					&& shape.finalScalarFields.exists(body.strings[body.exprArg1At(id)]);
			default: false;
		};

	function isReceiverPlaceColumnar(body:AstBody, id:AstExprId):Bool {
		var cur = id;
		while (true) {
			switch body.exprKindAt(cur) {
				case KVariable:
					var name = body.strings[body.exprArg0At(cur)];
					var root = BindingWalker.rootOf(name);
					return root == "this" || (resolve(name) == BindingWalker.NONE && shape.fields.exists(root));
				case KMember | KIndex:
					cur = body.exprArg0At(cur);
				default:
					return false;
			}
		}
	}

	function containsReceiverColumnar(body:AstBody, id:AstExprId):Bool {
		switch body.exprKindAt(id) {
			case KVariable:
				var name = body.strings[body.exprArg0At(id)];
				if (name == BindingWalker.rootOf(name) && resolve(name) == BindingWalker.NONE
					&& shape.scalarFields.exists(name))
					return false;
				if (StringTools.startsWith(name, "this.") && shape.scalarFields.exists(name.removePrefix("this.")))
					return false;
			case KMember:
				var objId:AstExprId = body.exprArg0At(id);
				if (body.exprKindAt(objId) == KVariable && body.strings[body.exprArg0At(objId)] == "this"
					&& shape.scalarFields.exists(body.strings[body.exprArg1At(id)]))
					return false;
			default:
		}
		if (isReceiverPlaceColumnar(body, id)) return true;
		var found = false;
		body.forEachExprChild(id, child -> {
			if (!found && containsReceiverColumnar(body, child)) found = true;
		}, (_, _) -> {}, false);
		return found;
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

	/** Whether every instance field is final: the value can only be replaced whole (STRUCTS.md). */
	public var immutable(default, null) = true;

	public function new(declaration:AstClass, isScalar:(AstType) -> Bool) {
		for (field in declaration.fields) if (!field.isStatic) {
			fields.set(field.name, true);
			if (field.isFinal != true) immutable = false;
			if (field.readAccess == GetAccess || field.readAccess == DynamicAccess) getters.set(field.name, true);
			else if (field.type != null && isScalar(field.type)) {
				scalarFields.set(field.name, true);
				if (field.isFinal == true) finalScalarFields.set(field.name, true);
			}
		}
		for (method in declaration.methods) if (!method.isStatic) methods.set(method.name, method);
	}
}
