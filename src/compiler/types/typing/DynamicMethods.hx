package compiler.types.typing;

import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.core.Symbol.SymbolId;
import compiler.semantic.InterfaceFieldAccessors;
import compiler.semantic.TypeStatics;
import compiler.syntax.ArgumentFlags;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstFunction;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.DecisionShape;
import compiler.types.TypedAst.TypedField;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedBody;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.typing.calls.DefaultArguments;

/** A dynamic method has a virtual implementation for initial binding and a field for its current value. */
class DynamicMethods {
	public static function declaration(session:TypingSession, owner:String, name:String,
			isStatic:Bool):Null<AstFunction> {
		var method = isStatic
			? MemberAccess.ownMethodInfo(session, TypeStatics.displayOwner(owner), name)
			: MemberAccess.methodInfo(session, owner, name);
		return method == null || method.isStatic != isStatic || method.isConstructor ? null : method.signature;
	}

	/** `declaration` keyed by pre-interned `DeclarationId`, avoiding outer `StringMap` lookups. */
	public static function declarationById(session:TypingSession, owner:DeclarationId, name:String,
			isStatic:Bool):Null<AstFunction> {
		var method = isStatic
			? MemberAccess.ownMethodInfo(session, TypeStatics.displayOwner(owner.name), name)
			: MemberAccess.methodInfoById(session, owner, name);
		return method == null || method.isStatic != isStatic || method.isConstructor ? null : method.signature;
	}

	/** `declaration` keyed by pre-interned `SymbolId`, avoiding outer `StringMap` lookups. */
	public static function declarationBySymbol(session:TypingSession, ownerName:String, ownerSymbol:SymbolId,
			name:String, isStatic:Bool):Null<AstFunction> {
		var method = isStatic
			? MemberAccess.ownMethodInfo(session, TypeStatics.displayOwner(ownerName), name)
			: MemberAccess.methodInfoBySymbol(session, ownerName, ownerSymbol, name);
		return method == null || method.isStatic != isStatic || method.isConstructor ? null : method.signature;
	}

	public static function isDynamic(session:TypingSession, method:AstFunction, owner:String):Bool {
		if (method.isDynamic == true)
			return true;
		if (method.isStatic || method.isOverride != true)
			return false;
		var cls = session.classDecls.header(owner);
		return cls != null && inherited(session, cls, compiler.core.QualifiedName.last(method.name));
	}

	static function isDynamicBySymbol(session:TypingSession, method:AstFunction, ownerSymbol:SymbolId):Bool {
		if (method.isDynamic == true)
			return true;
		if (method.isStatic || method.isOverride != true)
			return false;
		var cls = session.classDecls.headerById(ownerSymbol);
		return cls != null && inherited(session, cls, compiler.core.QualifiedName.last(method.name));
	}

	public static function inherited(session:TypingSession, cls:AstClass, name:String):Bool {
		var base = cls.base == null ? null : BodyTyper.inheritanceName(cls.base);
		if (base == null)
			return false;
		var info = MemberAccess.methodInfo(session, base, name);
		if (info == null || info.isStatic)
			return false;
		return isDynamicBySymbol(session, info.signature, info.ownerSymbol);
	}

	// Every instantiation of a generic dynamic method shares one callback slot.
	public static function eraseParameters(method:AstFunction,
			substitutions:Map<String, CompilerType>):Map<String, CompilerType> {
		var parameters = BodyTyper.functionTypeParameters(method);
		if (parameters.length == 0)
			return substitutions;
		var erased = [for (name => type in substitutions) name => type];
		for (parameter in parameters)
			erased.set(parameter, TDynamic);
		return erased;
	}

	public static function functionType(session:TypingSession, method:AstFunction,
			substitutions:Map<String, CompilerType>):CompilerType {
		var arguments = session.declarations.types.argumentTypes(method, substitutions);
		return TFunction([
			for (index in 0...arguments.length)
				DefaultArguments.dispatchType(method.arguments[index], arguments[index], session.relations)
		], session.declarations.types.resultType(method, substitutions), ArgumentFlags.ofArguments(method.arguments));
	}

	public static function field(session:TypingSession, owner:String, method:AstFunction,
			substitutions:Map<String, CompilerType>, ?implementationOwner:String):TypedField {
		substitutions = eraseParameters(method, substitutions);
		var type = functionType(session, method, substitutions),
			key = (implementationOwner ?? owner) + "." + method.name,
			arguments = session.declarations.types.argumentTypes(method, substitutions),
			target = DefaultArguments.hasDispatchEntry(method.arguments, arguments, session.relations)
				? DefaultArguments.dispatchName(key) : key;
		var b = new TypedBodyBuilder();
		b.begin();
		var initId = if (method.isExtern == true)
			b.emitNullLiteral(type, method.span);
		else if (method.isStatic)
			b.emitFunctionRef(target, type, method.span);
		else {
			var receiverId = b.emitLocal(TypedLocal.RECEIVER,
				session.representation.receiverType(owner, substitutions), method.span);
			b.emitMethodRef(receiverId, target, type, method.span, 2);
		};
		return {
			name: method.name,
			metadata: method.metadata ?? [],
			type: type,
			initializer: TypedBody.makeInitializer(b, initId),
			inlineValue: null,
			isDynamicMethod: true,
			readAccess: null,
			writeAccess: null,
			isStatic: method.isStatic,
			isInline: false,
			isFinal: false,
			span: method.span,
			nullSafetyOff: NullSafety.turnsOff(method.metadata ?? [])
		};
	}

	public static function readId(session:TypingSession, b:TypedBodyBuilder, receiverId:TypedExprId, name:String,
			span:SourceSpan):TypedExprId {
		var field = resolveId(session, b, receiverId, name, span);
		if (field == null)
			return TypedExprId.NONE;
		var valueId = session.representation.boundaryCastId(b, field.storageId, field.type, b.exprTypeAt(receiverId));
		return methodValueId(session, b, valueId, field.method, field.substitutions);
	}

	public static function methodValueId(session:TypingSession, b:TypedBodyBuilder, valueId:TypedExprId,
			method:AstFunction, ownerSubstitutions:Map<String, CompilerType>):TypedExprId {
		var parameters = BodyTyper.functionTypeParameters(method);
		if (parameters.length == 0)
			return valueId;
		var substitutions = [for (name => type in ownerSubstitutions) name => type];
		var span = b.exprSpanAt(valueId);
		for (parameter in parameters)
			substitutions.set(parameter,
				session.monomorphs.create('type parameter "$parameter" of a method value', span) ?? TDynamic);
		return session.representation.boundaryCastId(b, valueId, functionType(session, method, substitutions));
	}

	public static function resolveId(session:TypingSession, b:TypedBodyBuilder, receiverId:TypedExprId, name:String,
			span:SourceSpan):Null<{
				storageId:TypedExprId,
				type:CompilerType,
				method:AstFunction,
				substitutions:Map<String, CompilerType>,
				?setter:String
			}> {
		var isStatic = b.exprKindAt(receiverId) == KClassRef;
		var receiverType = b.exprTypeAt(receiverId);
		var info = if (isStatic) {
			var owner = TypeValues.memberOwnerId(b, receiverId);
			if (owner == null)
				return null;
			MemberAccess.ownMethodInfo(session, TypeStatics.displayOwner(owner), name);
		} else {
			switch receiverType {
				case TInstance(NominalKind.Class, ownerId, _), TInstance(NominalKind.Interface, ownerId, _):
					MemberAccess.methodInfoById(session, ownerId, name);
				default:
					var owner = TypeValues.memberOwnerId(b, receiverId);
					owner == null ? null : MemberAccess.methodInfo(session, owner, name);
			}
		};
		if (info == null || info.isStatic != isStatic || info.isConstructor)
			return null;
		var method = info.signature;
		if (!isDynamicBySymbol(session, method, info.ownerSymbol))
			return null;
		MemberAccess.methodDeclared(session, info.owner, name, method, span);
		if (isStatic) {
			var type = functionType(session, method, eraseParameters(method, []));
			return {
				storageId: b.emitStaticField(staticOwner(session, info.owner), name, type, span),
				type: type,
				method: method,
				substitutions: []
			};
		}
		var semantic:Map<String, CompilerType> = BodyTyper.functionTypeParameters(method).length == 0 ? []
			: session.representation.nominalSubstitutions(session.declarations.inheritance.project(receiverType,
			info.owner) ?? receiverType);
		if (session.interfaceDecls.existsById(info.ownerSymbol)) {
			var getter = info.owner + "." + InterfaceFieldAccessors.dynamicAccessorName(name, true),
				setter = info.owner + "." + InterfaceFieldAccessors.dynamicAccessorName(name, false),
				result = session.representation.resolveMethodResult(receiverType, info.owner,
					session.signatures.required(getter));
			return {
				storageId: b.emitMethodCallIds(receiverId, getter, 0, 0, result.physical, span),
				type: result.semantic,
				method: method,
				substitutions: semantic,
				setter: setter
			};
		}
		// The original declaration owns the field, even when the method was overridden in a different generic owner.
		var storageOwner = info.owner, storageMethod = method, cls = session.classDecls.headerById(info.ownerSymbol);
		while (cls != null && inherited(session, cls, name)) {
			var base = cls.base;
			if (base == null)
				break;
			var parent = MemberAccess.methodInfo(session, BodyTyper.inheritanceName(base), name);
			if (parent == null)
				throw new InternalError('Missing dynamic method "$name" in base of "$storageOwner"');
			storageOwner = parent.owner;
			storageMethod = parent.signature;
			cls = session.classDecls.headerById(parent.ownerSymbol);
		}
		var substitutions = session.representation.methodSubstitutions(receiverType, storageOwner),
			storageType = functionType(session, storageMethod, eraseParameters(storageMethod, substitutions.physical));
		return {
			storageId: session.representation.throughOwnerId(b, receiverType, [receiverId], storageType,
				Reads(name, false), span,
				(tb, ownerType, valueIds) -> tb.emitField(valueIds[0], name, functionType(session, storageMethod,
				eraseParameters(storageMethod,
				session.representation.methodSubstitutions(ownerType, storageOwner).physical)),
				span)),
			type: functionType(session, storageMethod, eraseParameters(storageMethod, substitutions.semantic)),
			method: method,
			substitutions: semantic
		};
	}

	public static function staticOwner(session:TypingSession, owner:String):String
		return session.declarations.abstracts.exists(owner) ? TypeStatics.storageName(owner) : owner;

	/** Columnar dynamic-method write resolution: returns the callback type, physical storage type, and optional interface setter. */
	public static function resolveForWriteId(session:TypingSession, builder:TypedBodyBuilder, receiverId:TypedExprId,
			name:String, span:SourceSpan):Null<{
				type:CompilerType,
				storageType:CompilerType,
				?setter:String
			}> {
		var isStatic = builder.exprKindAt(receiverId) == KClassRef;
		var receiverType = builder.exprTypeAt(receiverId);
		var info = if (isStatic) {
			var owner = TypeValues.memberOwnerId(builder, receiverId);
			if (owner == null)
				return null;
			MemberAccess.ownMethodInfo(session, TypeStatics.displayOwner(owner), name);
		} else {
			switch receiverType {
				case TInstance(NominalKind.Class, ownerId, _), TInstance(NominalKind.Interface, ownerId, _):
					MemberAccess.methodInfoById(session, ownerId, name);
				default:
					var owner = TypeValues.memberOwnerId(builder, receiverId);
					owner == null ? null : MemberAccess.methodInfo(session, owner, name);
			}
		};
		if (info == null || info.isStatic != isStatic || info.isConstructor)
			return null;
		var method = info.signature;
		if (!isDynamicBySymbol(session, method, info.ownerSymbol))
			return null;
		MemberAccess.methodDeclared(session, info.owner, name, method, span);
		if (isStatic) {
			var type = functionType(session, method, eraseParameters(method, []));
			return {type: type, storageType: type};
		}
		if (session.interfaceDecls.existsById(info.ownerSymbol)) {
			var getter = info.owner + "." + InterfaceFieldAccessors.dynamicAccessorName(name, true),
				setter = info.owner + "." + InterfaceFieldAccessors.dynamicAccessorName(name, false),
				result = session.representation.resolveMethodResult(receiverType, info.owner,
					session.signatures.required(getter));
			return {type: result.semantic, storageType: result.physical, setter: setter};
		}
		var storageOwner = info.owner, storageMethod = method, cls = session.classDecls.headerById(info.ownerSymbol);
		while (cls != null && inherited(session, cls, name)) {
			var base = cls.base;
			if (base == null)
				break;
			var parent = MemberAccess.methodInfo(session, BodyTyper.inheritanceName(base), name);
			if (parent == null)
				throw new InternalError('Missing dynamic method "$name" in base of "$storageOwner"');
			storageOwner = parent.owner;
			storageMethod = parent.signature;
			cls = session.classDecls.headerById(parent.ownerSymbol);
		}
		var substitutions = session.representation.methodSubstitutions(receiverType, storageOwner),
			storageType = functionType(session, storageMethod, eraseParameters(storageMethod, substitutions.physical));
		return {
			type: functionType(session, storageMethod, eraseParameters(storageMethod, substitutions.semantic)),
			storageType: storageType
		};
	}
}
