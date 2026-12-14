package compiler.types;

import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.types.Type.CompilerType;
import compiler.types.Type.AnonymousField;
import compiler.types.Type.NominalKind;
import compiler.semantic.SemanticSignature;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.types.TypedAst.DecisionShape;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.typing.TypingSession;

/** Structural collection contracts. Concrete loops retain the receiver's own representation. */
@:nullSafety(Strict)
class IterationProtocol {
	public static function contract(name:String, element:CompilerType):CompilerType {
		var fields:Array<AnonymousField> = name == "Iterator" ? [
			{
				name: "hasNext",
				type: CompilerTypes.fn(CompilerTypes.EMPTY_TYPES, TBool, CompilerTypes.EMPTY_FLAGS),
				optional: false,
				isFinal: true
			},
			{
				name: "next",
				type: CompilerTypes.fn(CompilerTypes.EMPTY_TYPES, element, CompilerTypes.EMPTY_FLAGS),
				optional: false,
				isFinal: true
			}
		] : [
			{
				name: "iterator",
				type: CompilerTypes.fn(CompilerTypes.EMPTY_TYPES, contract("Iterator", element),
					CompilerTypes.EMPTY_FLAGS),
				optional: false,
				isFinal: true
			}
		];
		return TAnonymous(SemanticSignature.anonymousTypeName(fields), fields);
	}

	/**
	 * Haxe's `KeyValueIterator<K, V>`, an `Iterator<{key:K, value:V}>`, or its `KeyValueIterable<K, V>`, a structure whose
	 * `keyValueIterator()` makes one (`StdTypes.hx`).
	 */
	public static function keyValueContract(name:String, key:CompilerType, value:CompilerType):CompilerType {
		var entryFields:Array<AnonymousField> = [
			{
				name: "key",
				type: key,
				optional: false,
				isFinal: false
			},
			{
				name: "value",
				type: value,
				optional: false,
				isFinal: false
			}
		];
		var iterator = contract("Iterator", TAnonymous(SemanticSignature.anonymousTypeName(entryFields), entryFields));
		if (name == "KeyValueIterator")
			return iterator;
		var fields:Array<AnonymousField> = [
			{
				name: "keyValueIterator",
				type: TFunction([], iterator, []),
				optional: false,
				isFinal: true
			}
		];
		return TAnonymous(SemanticSignature.anonymousTypeName(fields), fields);
	}

	/** The iteration contract `type` is: "Iterator", "Iterable", "KeyValueIterable", or null for any other type. */
	public static function name(type:CompilerType):Null<String>
		return switch type {
			case TAnonymous(_, fields) if (iteratorFields(fields)): "Iterator";
			case TAnonymous(_,
				[field]) if ((field.name == "iterator" || field.name == "keyValueIterator") && field.isFinal
				&& !field.optional):
				switch field.type {
					case TFunction([], TAnonymous(_, fields), _) if (iteratorFields(fields)):
						field.name == "iterator" ? "Iterable" : "KeyValueIterable";
					default: null;
				}
			default: null;
		};

	/** The element `type` gives as the iteration contract `protocol` (`name`) reads it: a key-value iterable's is its entry. */
	public static function protocolElement(declarations:DeclarationIndex, type:CompilerType,
			protocol:String):Null<CompilerType> {
		if (protocol != "KeyValueIterable")
			return element(declarations, type, protocol == "Iterable");
		var iterator = result(declarations, type, "keyValueIterator");
		return iterator == null ? null : element(declarations, iterator, false);
	}

	static function iteratorFields(fields:Array<AnonymousField>):Bool {
		if (fields.length != 2)
			return false;
		var hasNext = false, next = false;
		for (field in fields) {
			if (!field.isFinal || field.optional)
				return false;
			switch field.name {
				case "hasNext":
					hasNext = switch field.type {
						case TFunction([], TBool, _): true;
						default: false;
					};
				case "next":
					next = switch field.type {
						case TFunction([], _, _): true;
						default: false;
					};
				default:
					return false;
			}
		}
		return hasNext && next;
	}

	public static function method(declarations:DeclarationIndex, type:CompilerType, name:String):Null<{
		type:CompilerType,
		owner:Null<String>
	}> {
		switch type {
			case TArray(element):
				if (name == "iterator")
					return {
						type: CompilerTypes.fn(CompilerTypes.EMPTY_TYPES, CompilerTypes.iterator(element),
							CompilerTypes.EMPTY_FLAGS),
						owner: null
					};
				if (name == "keyValueIterator")
					return {
						type: CompilerTypes.fn(CompilerTypes.EMPTY_TYPES,
							keyValueContract("KeyValueIterator", TInt, element), CompilerTypes.EMPTY_FLAGS),
						owner: null
					};
			case TMap(key, element):
				if (name == "iterator")
					return {
						type: CompilerTypes.fn(CompilerTypes.EMPTY_TYPES, CompilerTypes.iterator(element),
							CompilerTypes.EMPTY_FLAGS),
						owner: null
					};
				if (name == "keyValueIterator")
					return {
						type: CompilerTypes.fn(CompilerTypes.EMPTY_TYPES,
							keyValueContract("KeyValueIterator", key, element), CompilerTypes.EMPTY_FLAGS),
						owner: null
					};
			case TIterator(element):
				if (name == "hasNext")
					return {
						type: CompilerTypes.fn(CompilerTypes.EMPTY_TYPES, TBool, CompilerTypes.EMPTY_FLAGS),
						owner: null
					};
				if (name == "next")
					return {
						type: CompilerTypes.fn(CompilerTypes.EMPTY_TYPES, element, CompilerTypes.EMPTY_FLAGS),
						owner: null
					};
			case TAnonymous(_, fields):
				for (field in fields)
					if (field.name == name && !field.optional)
						return {type: field.type, owner: null};
			case TInstance(kind, owner, _) if (kind == NominalKind.Class || kind == NominalKind.Interface):
				var methods:Array<compiler.syntax.Ast.AstFunction>;
				if (kind == NominalKind.Class) {
					var declaration = declarations.classes.getById(owner.symbol);
					if (declaration == null)
						return null;
					methods = declaration.methods;
				} else {
					var declaration = declarations.interfaces.getById(owner.symbol);
					if (declaration == null)
						return null;
					methods = declaration.methods;
				}
				for (method in methods)
					if (method.name == name && !method.isStatic
						&& (method.typeParameters == null || method.typeParameters.length == 0)) {
						var substitutions = declarations.inheritance.substitutions(type);
						return {
							type: TFunction(declarations.types.argumentTypes(method, substitutions),
								declarations.types.resultType(method, substitutions), []),
							owner: owner.name
						};
					}
				if (kind == NominalKind.Class) {
					var declaration = declarations.classes.getById(owner.symbol);
					if (declaration != null)
						for (field in declaration.fields)
							if (field.name == name && !field.isStatic)
								return {
									type: declarations.types.fieldType(owner.name, field,
										declarations.inheritance.substitutions(type)),
									owner: null
								};
				}
				for (parent in declarations.inheritance.parents(type)) {
					var found = method(declarations, parent, name);
					if (found != null)
						return found;
				}
			default:
		}
		return null;
	}

	public static function result(declarations:DeclarationIndex, type:CompilerType, name:String):Null<CompilerType> {
		var found = method(declarations, type, name);
		return found == null ? null : switch found.type {
			case TFunction([], result, _): result;
			default: null;
		};
	}

	public static function element(declarations:DeclarationIndex, type:CompilerType, iterable:Bool):Null<CompilerType> {
		if (iterable) {
			var iterator = result(declarations, type, "iterator");
			return iterator == null ? null : element(declarations, iterator, false);
		}
		var next = result(declarations, type, "next");
		return (switch (result(declarations, type, "hasNext")) {
			case TBool: true;
			default: false;
		}) && (switch (next) {
			case TVoid: false;
			default: true;
		}) && (switch (next) {
			case TNever: false;
			default: true;
		}) ? next : null;
	}

	public static function conforms(declarations:DeclarationIndex, relations:TypeRelations, actual:CompilerType,
			expected:CompilerType):Bool {
		return switch expected {
			case TAnonymous(_, fields):
				var valid = true;
				for (field in fields) {
					var found = method(declarations, actual, field.name);
					if (found == null || !relations.isAssignable(found.type, field.type))
						valid = false;
				}
				valid;
			default: false;
		};
	}

	/** A typed call, preserving normal class dispatch and generic method ABIs. */
	public static function call(session:TypingSession, receiver:TypedExpression, name:String):TypedExpression {
		var span = receiver.span,
			found = method(session.declarations, receiver.type, name);
		if (found == null)
			throw new CompileError(new Diagnostic(DiagnosticCode.INDEX_OR_ITERATION, 'Iteration requires "$name()"',
				span));
		var result = switch found.type {
			case TFunction([], result, _): result;
			default: throw new CompileError(new Diagnostic(DiagnosticCode.INDEX_OR_ITERATION,
				'Iteration requires a zero-argument "$name()"',
				span));
		};
		var expression:TypedExpression;
		switch receiver.type {
			case TArray(_), TMap(_, _) if (name == "iterator"):
				var values = switch receiver.type {
					case TMap(_, element): new TypedExpression(TCollectionCall(receiver, "values", []), TArray(element),
						span);
					default: receiver;
				};
				var dynamicValues = new TypedExpression(TToDynamic(values), TDynamic, span);
				expression = new TypedExpression(TCall("__iterator_new", [dynamicValues]), result, span);
			case TIterator(_):
				expression = new TypedExpression(TCall(name == "next" ? "__iterator_next" : "__iterator_has_next",
					[receiver]), result, span);
			case _ if (found.owner == null):
				var representation = session.representation;
				expression = representation.throughOwner(receiver.type, [receiver], result, Calls(name), span,
					(ownerType, values) -> {
						var stored = representation.resolveField(ownerType, name, span).physical,
							physicalResult = switch stored {
								case TFunction([], result, _): result;
								default: throw new InternalError("Expected callable iteration field");
							};
						var field = new TypedExpression(TField(values[0], name), stored, span);
						representation.boundaryCast(new TypedExpression(TClosureCall(field, []), physicalResult, span),
							result);
					});
			default:
				var owner = found.owner;
				if (owner == null)
					throw new InternalError('Missing iteration method owner for "$name"');
				var signature = session.signatures.get(owner + "." + name);
				if (signature == null)
					throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
						'Missing iteration method signature "$name"', span));
				// A loop calls the iterable's methods as source would, and reaches a private one only where source could (Haxe
				// reports a private `iterator()` at the iterated expression).
				compiler.types.typing.MemberAccess.method(session, owner, name, span);
				var ownerName:String = owner;
				var representation = session.representation;
				expression = representation.throughOwner(receiver.type, [receiver], result, Calls(ownerName + "." + name),
					span,
					(ownerType, values) -> representation.boundaryCast(new TypedExpression(TMethodCall(values[0],
					ownerName + "." + name, []), representation.resolveMethodResult(ownerType, ownerName, signature).physical,
					span), result));
		}
		return expression;
	}

	/** Columnar version of `call`. */
	public static function callId(session:TypingSession, b:TypedBodyBuilder, receiverId:TypedExprId,
			name:String):TypedExprId {
		var span = b.exprSpanAt(receiverId),
			receiverType = b.exprTypeAt(receiverId),
			found = method(session.declarations, receiverType, name);
		if (found == null)
			throw new CompileError(new Diagnostic(DiagnosticCode.INDEX_OR_ITERATION, 'Iteration requires "$name()"',
				span));
		var result = switch found.type {
			case TFunction([], result, _): result;
			default: throw new CompileError(new Diagnostic(DiagnosticCode.INDEX_OR_ITERATION,
				'Iteration requires a zero-argument "$name()"',
				span));
		};
		return switch receiverType {
			case TArray(_), TMap(_, _) if (name == "iterator"):
				var valuesId = switch receiverType {
					case TMap(_, element): b.emitCollectionCallIds(receiverId, "values", 0, 0, TArray(element), span);
					default: receiverId;
				};
				var dynamicValuesId = b.emitToDynamicId(valuesId, span);
				var mark = b.markExprs();
				b.pushExpr(dynamicValuesId);
				var start = b.commitExprs(mark);
				b.emitCallIds("__iterator_new", start, 1, result, span);
			case TIterator(_):
				var mark = b.markExprs();
				b.pushExpr(receiverId);
				var start = b.commitExprs(mark);
				b.emitCallIds(name == "next" ? "__iterator_next" : "__iterator_has_next", start, 1, result, span);
			case _ if (found.owner == null):
				var representation = session.representation;
				if (representation.dependsOnRepresentation(receiverType))
					b.encodeExpr(call(session, b.decodeExpr(receiverId), name));
				else {
					var stored = representation.resolveField(receiverType, name, span).physical,
						physicalResult = switch stored {
							case TFunction([], r, _): r;
							default: throw new InternalError("Expected callable iteration field");
						};
					var fieldId = b.emitField(receiverId, name, stored, span);
					var closureCallId = b.emitExprDirect(KClosureCall, physicalResult, span, fieldId, 0, 0);
					representation.boundaryCastId(b, closureCallId, result);
				}
			default:
				var owner = found.owner;
				if (owner == null)
					throw new InternalError('Missing iteration method owner for "$name"');
				var signature = session.signatures.get(owner + "." + name);
				if (signature == null)
					throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
						'Missing iteration method signature "$name"', span));
				compiler.types.typing.MemberAccess.method(session, owner, name, span);
				var ownerName:String = owner;
				var representation = session.representation;
				if (representation.dependsOnRepresentation(receiverType))
					b.encodeExpr(call(session, b.decodeExpr(receiverId), name));
				else {
					var methodCallId = b.emitMethodCallIds(receiverId, ownerName + "." + name, 0, 0,
						representation.resolveMethodResult(receiverType, ownerName, signature).physical, span);
					representation.boundaryCastId(b, methodCallId, result);
				}
		};
	}

	/** Implicit user calls have the same conservative effects as an unknown closure call. */
	public static function invalidateEffects(session:TypingSession, scope:compiler.types.analysis.Scope):Void {
		session.invalidateUnknownCall(scope);
	}

	/**
	 * The iteration method an abstract `type` declares itself for a loop over it: `keyValueIterator` for one binding keys and values,
	 * else `iterator`. Haxe loops over such an abstract through that call. Null for any other type, or an abstract without it.
	 */
	public static function declaredBy(declarations:DeclarationIndex, type:CompilerType, keyValue:Bool):Null<String> {
		var declaration = switch type {
			case TAbstract(name, _, _): declarations.abstracts.getById(name.symbol);
			default: null;
		}, method = keyValue ? "keyValueIterator" : "iterator";
		if (declaration != null)
			for (declared in declaration.methods)
				if (declared.name == method && !declared.isStatic)
					return method;
		return null;
	}

	public static function structuralIterator(type:CompilerType):Bool
		return switch type {
			case TInstance(NominalKind.Class, _, _), TInstance(NominalKind.Interface, _, _), TAnonymous(_, _): true;
			default: false;
		};
}
