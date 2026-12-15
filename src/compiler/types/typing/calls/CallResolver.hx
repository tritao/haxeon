package compiler.types.typing.calls;

import compiler.syntax.AstExprList;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.core.DiagnosticCode;
import compiler.core.Diagnostic;
import compiler.core.UnresolvedNameKind;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.runtime.BuiltinMethods;
import compiler.runtime.PlatformAbi;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstReference;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstType;
import compiler.semantic.SemanticProgram.SemanticMethodInfo;
import compiler.types.IntrinsicMembers;
import compiler.types.Type.CompilerType;
import compiler.types.IterationProtocol;
import compiler.types.Type.NominalKind;
import compiler.types.analysis.Scope;
import compiler.types.TypedAst.DecisionShape;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedExpressionKind;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.CompilerTypes;
import compiler.types.TypeRelations;
import compiler.core.StdlibNames;
import compiler.types.typing.StringConversion;
import compiler.types.typing.NullSafety;
import compiler.types.typing.keypaths.KeyPathOperations;
import compiler.types.typing.BodyTyping;
import compiler.types.typing.GenericInstantiation;
import compiler.types.typing.ValuePlaceRules;
import compiler.types.typing.generators.HashGenerator;
import compiler.types.typing.TypeValues;
import compiler.types.typing.generators.FlagsGenerator;
import compiler.types.typing.TypeParameterMembers;
import compiler.types.typing.generators.RpcServiceTyping;
import compiler.types.typing.enums.EnumConformanceMethods;
import compiler.types.typing.AbstractForwarding;
import compiler.types.typing.TypingSession;
import compiler.types.typing.enums.RawEnumGenerator;
import compiler.types.typing.enums.EnumEqualityGenerator;
import compiler.types.typing.MissingMember;
import compiler.types.typing.BodyTyper;
import compiler.types.typing.StaticExtensions;
import compiler.types.typing.DynamicMethods;
import compiler.types.typing.MemberAccess;

/**
 * Resolves calls: finds what a call names (a member of the receiver's type, a static extension, a function in scope, a
 * static of a type, a super method) and dispatches it to the module that types that kind of call: arguments and generic
 * inference (`CallArguments`), abstracts (`AbstractCalls`), enums (`EnumCalls`), function values (`FunctionValueCalls`),
 * constructions (`ConstructionCalls`), built-in methods (`BuiltinMethodCalls`) and functions (`BuiltinFunctionCalls`), and
 * native memory (`RawMemoryCalls`).
 */
@:nullSafety(Strict)
class CallResolver {
	final session:TypingSession;
	final genericInstantiation:GenericInstantiation;
	final bodyTyper:BodyTyping;
	public final staticExtensions:StaticExtensions;
	var _callArguments:Null<CallArguments>;
	var _abstracts:Null<AbstractCalls>;
	var _enums:Null<EnumCalls>;
	var _functionValues:Null<FunctionValueCalls>;
	var _constructions:Null<ConstructionCalls>;
	var _builtinMethods:Null<BuiltinMethodCalls>;
	var _builtinFunctions:Null<BuiltinFunctionCalls>;
	var _rawMemory:Null<RawMemoryCalls>;
	var _bytesStructs:Null<BytesStructCalls>;

	public var callArguments(get, never):CallArguments;
	public var abstracts(get, never):AbstractCalls;
	public var enums(get, never):EnumCalls;
	public var functionValues(get, never):FunctionValueCalls;
	public var constructions(get, never):ConstructionCalls;
	public var builtinMethods(get, never):BuiltinMethodCalls;
	public var builtinFunctions(get, never):BuiltinFunctionCalls;
	public var rawMemory(get, never):RawMemoryCalls;
	public var bytesStructs(get, never):BytesStructCalls;

	static inline function initialized<T>(value:Null<T>):T
		return value != null ? value : throw new InternalError("CallResolver helper accessed before initialization");

	inline function get_callArguments():CallArguments return initialized(_callArguments);
	inline function get_abstracts():AbstractCalls return initialized(_abstracts);
	inline function get_enums():EnumCalls return initialized(_enums);
	inline function get_functionValues():FunctionValueCalls return initialized(_functionValues);
	inline function get_constructions():ConstructionCalls return initialized(_constructions);
	inline function get_builtinMethods():BuiltinMethodCalls return initialized(_builtinMethods);
	inline function get_builtinFunctions():BuiltinFunctionCalls return initialized(_builtinFunctions);
	inline function get_rawMemory():RawMemoryCalls return initialized(_rawMemory);
	inline function get_bytesStructs():BytesStructCalls return initialized(_bytesStructs);

	public function new(session:TypingSession, genericInstantiation:GenericInstantiation, bodyTyper:BodyTyping) {
		this.session = session;
		this.genericInstantiation = genericInstantiation;
		this.bodyTyper = bodyTyper;
		this.staticExtensions = new StaticExtensions(session, genericInstantiation);
		this._callArguments = new CallArguments(this, session, genericInstantiation, bodyTyper);
		this._abstracts = new AbstractCalls(this, session, genericInstantiation, bodyTyper);
		this._enums = new EnumCalls(this, session, genericInstantiation, bodyTyper);
		this._functionValues = new FunctionValueCalls(this, session, genericInstantiation, bodyTyper);
		this._constructions = new ConstructionCalls(this, session, genericInstantiation, bodyTyper);
		this._builtinMethods = new BuiltinMethodCalls(this, session, genericInstantiation, bodyTyper);
		this._builtinFunctions = new BuiltinFunctionCalls(this, session, bodyTyper);
		this._rawMemory = new RawMemoryCalls(this, session, bodyTyper);
		this._bytesStructs = new BytesStructCalls(this, session, bodyTyper);
	}

	/**
	 * `receiver.name(arguments)`: a member of the receiver's type, else a static extension (`StaticExtensions`), tried only once
	 * the type has no member `name`, as in Haxe. `declaredReceiver` is the receiver as written when its type is nullable
	 * (`receiver` is then its value): an extension whose first argument accepts null is passed it, null included.
	 */
	public function typeMethodCall(receiver:TypedExpression, name:String, arguments:AstExprList,
			span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>, platformFirst:Bool = true, contextualGenericArguments:Bool = true,
			?declaredReceiver:TypedExpression):TypedExpression {
		try {
			var call = typeMemberCall(receiver, name, arguments, span, scope, expectedType, platformFirst,
				contextualGenericArguments);
			var declared = declaredReceiver == null ? receiver : declaredReceiver;
			// The member's span is made only where the checker looks.
			if (session.nullSafety.active())
				session.nullSafety.checkReceiver(declared, name, NullSafety.memberSpan(declared.span, name, span));
			return call;
		} catch (missing:MissingMember) {
			// Only this call's own member is missing (not one called among its arguments).
			if (missing.span != span)
				throw missing;
			switch receiver.expression {
				case TClassRef(owner):
					var extension = typeNameExtensionCall(owner, name, arguments, span, scope, expectedType);
					if (extension == null)
						throw missing;
					return extension;
				default:
			}
			if (name == "with") {
				var copied = constructions.typeStructWith(receiver, arguments, span, scope);
				if (copied != null)
					return copied;
			}
			var extension = typeStaticExtensionCall(declaredReceiver == null ? receiver : declaredReceiver, receiver,
				name,
				arguments, span, scope, expectedType);
			if (extension != null)
				return extension;
			// Haxe names the receiver's type as declared, nullable included (`Null<Box<Int>> has no field get`).
			if (declaredReceiver == null)
				throw missing;
			throw missingMember(declaredReceiver.type, name, span);
		}
	}

	/** Columnar version of `typeMethodCall`. */
	public function typeMethodCallId(receiverId:TypedExprId, name:String, arguments:AstExprList,
			span:SourceSpan, scope:Scope, expectedType:Null<CompilerType>, platformFirst:Bool = true,
			contextualGenericArguments:Bool = true,
			declaredReceiverId:TypedExprId = TypedExprId.NONE):TypedExprId {
		var b = bodyTyper.activeBuilder;
		try {
			var callId = typeMemberCallId(receiverId, name, arguments, span, scope, expectedType, platformFirst,
				contextualGenericArguments);
			var declaredId = declaredReceiverId == TypedExprId.NONE ? receiverId : declaredReceiverId;
			if (session.nullSafety.active())
				session.nullSafety.checkReceiverId(b, declaredId, name,
					NullSafety.memberSpan(b.exprSpanAt(declaredId), name, span));
			return callId;
		} catch (missing:MissingMember) {
			if (missing.span != span)
				throw missing;
			if (b.exprKindAt(receiverId) == KClassRef) {
				var owner = b.stringAt(b.exprArg0At(receiverId));
				var extension = typeNameExtensionCall(owner, name, arguments, span, scope, expectedType);
				if (extension == null)
					throw missing;
				return b.encodeExpr(extension);
			}
			if (name == "with") {
				var copied = constructions.typeStructWith(b.decodeExpr(receiverId), arguments, span, scope);
				if (copied != null)
					return b.encodeExpr(copied);
			}
			var extId = typeStaticExtensionCallId(declaredReceiverId == TypedExprId.NONE ? receiverId : declaredReceiverId,
				receiverId, name, arguments, span, scope, expectedType);
			if (extId != TypedExprId.NONE)
				return extId;
			if (declaredReceiverId == TypedExprId.NONE)
				throw missing;
			throw missingMember(b.exprTypeAt(declaredReceiverId), name, span);
		}
	}

	/** Columnar version of `typeStaticExtensionCall`; returns `TypedExprId.NONE` when none applies. */
	function typeStaticExtensionCallId(declaredId:TypedExprId, receiverId:TypedExprId, name:String,
			arguments:AstExprList, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var extension = staticExtensions.find(b.exprTypeAt(declaredId), name, span);
		if (extension == null && declaredId != receiverId)
			extension = staticExtensions.find(b.exprTypeAt(receiverId), name, span);
		if (extension == null)
			return TypedExprId.NONE;
		var fn = extension.fn, key = extension.key;
		if (extension.owner.kind != ModuleFunctions)
			MemberAccess.method(session, extension.owner.name, name, span);
		if (arguments.length + 1 > fn.arguments.length
			&& !RestArguments.isRest(fn.arguments[fn.arguments.length - 1].type))
			fail(DiagnosticCode.CALL_FORM,
				'Function "$key" expects ${fn.arguments.length - 1} arguments, got ${arguments.length}',
				span);
		var parameters = BodyTyper.functionTypeParameters(fn);
		if (parameters.length > 0) {
			var decodedDeclared = b.decodeExpr(declaredId),
				decodedReceiver = declaredId == receiverId ? decodedDeclared : b.decodeExpr(receiverId);
			var res = typeStaticExtensionCall(decodedDeclared, decodedReceiver, name, arguments, span, scope,
				expectedType);
			return res == null ? TypedExprId.NONE : b.encodeExpr(res);
		}
		var firstId = receiverForId(declaredId, receiverId, bodyTyper.argumentTypesOf(fn, [])[0]),
			typed = callArguments.typeDeclaredCallArgumentsId(arguments, fn, scope, key, span, null, false, firstId);
		var mark = b.markExprs();
		for (argId in typed)
			b.pushExpr(argId);
		var argsStart = b.commitExprs(mark);
		var resultType = bodyTyper.functionResultType(fn, fn.span);
		var callId = session.isCNativeFunction(key)
			? b.emitCNativeCallIds(key, argsStart, typed.length, resultType, span)
			: b.emitCallIds(key, argsStart, typed.length, resultType, span);
		return applyCallEffectId(callId, key, scope);
	}

	function receiverForId(declaredId:TypedExprId, receiverId:TypedExprId,
			first:Null<CompilerType>):TypedExprId {
		if (declaredId == receiverId)
			return receiverId;
		if (first == null)
			return declaredId;
		return switch first {
			case TNullable(_), TDynamic, TNull: declaredId;
			default: receiverId;
		};
	}

	function typePlatformMethodCallId(receiverId:TypedExprId,
			method:{arguments:Array<CompilerType>, result:CompilerType, nativeName:String},
			arguments:AstExprList, span:SourceSpan, scope:Scope, name:String):TypedExprId {
		var b = bodyTyper.activeBuilder;
		if (PlatformAbi.signalsOutsideBounds(method.nativeName))
			return b.encodeExpr(typePlatformMethodCall(b.decodeExpr(receiverId), method, arguments, span, scope, name));
		var module = PlatformAbi.sourceModule(method.nativeName);
		if (module != null)
			session.runtimeDependencyTracker.record(session.currentContext.name, module);
		var declared = module == null ? null : session.signatureOf(method.nativeName);
		var argIds = declared == null
			? [receiverId].concat(callArguments.typeCallArgumentsId(arguments, method.arguments, scope, name, span))
			: callArguments.typeDeclaredCallArgumentsId(arguments, declared, scope, method.nativeName, span, null,
				false, receiverId);
		var mark = b.markExprs();
		for (argId in argIds)
			b.pushExpr(argId);
		var argsStart = b.commitExprs(mark);
		return b.emitCallIds(method.nativeName, argsStart, argIds.length, method.result, span);
	}

	function typeMemberCallId(receiverId:TypedExprId, name:String, arguments:AstExprList,
			span:SourceSpan, scope:Scope, expectedType:Null<CompilerType>, platformFirst:Bool,
			contextualGenericArguments:Bool):TypedExprId {
		var b = bodyTyper.activeBuilder,
			recvType = b.exprTypeAt(receiverId),
			isClassRef = b.exprKindAt(receiverId) == KClassRef;
		if (recvType.match(TTypeParameter(_, _)))
			return b.encodeExpr(typeMemberCall(b.decodeExpr(receiverId), name, arguments, span, scope, expectedType,
				platformFirst, contextualGenericArguments));
		if (isClassRef) {
			if (DynamicMethods.declaration(session,
				compiler.semantic.TypeStatics.displayOwner(b.stringAt(b.exprArg0At(receiverId))), name, true) != null)
				return b.encodeExpr(typeMemberCall(b.decodeExpr(receiverId), name, arguments, span, scope,
					expectedType, platformFirst, contextualGenericArguments));
		} else {
			switch recvType {
				case TInstance(NominalKind.Class, owner, _), TInstance(NominalKind.Interface, owner, _):
					if (DynamicMethods.declarationById(session, owner, name, false) != null)
						return b.encodeExpr(typeMemberCall(b.decodeExpr(receiverId), name, arguments, span, scope,
							expectedType, platformFirst, contextualGenericArguments));
				default:
			}
		}
		if (recvType.match(TKeyPath(_, _, _)) || RawMemoryCalls.isRawPointerType(recvType))
			return b.encodeExpr(typeMemberCall(b.decodeExpr(receiverId), name, arguments, span, scope, expectedType,
				platformFirst, contextualGenericArguments));
		if ((isClassRef && b.stringAt(b.exprArg0At(receiverId)) == StdlibNames.BYTES
			&& (name == "sizeOf" || name == "alignOf"))
			|| ((name == "getStruct" || name == "setStruct") && compiler.types.Monomorphs.follow(recvType).match(TBytes)))
			return b.encodeExpr(typeMemberCall(b.decodeExpr(receiverId), name, arguments, span, scope, expectedType,
				platformFirst, contextualGenericArguments));
		var platformMethod = PlatformAbi.method(recvType, name);
		if (platformFirst && platformMethod != null)
			return typePlatformMethodCallId(receiverId, platformMethod, arguments, span, scope, name);
		var stringCallId = builtinMethods.typeStringMethodId(receiverId, name, arguments, span, scope);
		if (stringCallId != TypedExprId.NONE)
			return stringCallId;
		if (isMap(recvType))
			return builtinMethods.typeMapMethodId(receiverId, name, arguments, span, scope);
		if (isArray(recvType))
			return builtinMethods.typeArrayMethodId(receiverId, name, arguments, span, scope);
		if (isIterator(recvType))
			return builtinMethods.typeIteratorMethodId(receiverId, name, arguments, span, scope);
		if (!platformFirst && platformMethod != null)
			return typePlatformMethodCallId(receiverId, platformMethod, arguments, span, scope, name);
		var forwardedArray = AbstractForwarding.arrayStorage(session, recvType, name);
		if (forwardedArray != null)
			return builtinMethods.typeArrayMethodId(session.representation.boundaryCastId(b, receiverId,
				forwardedArray),
				name, arguments, span, scope);
		var forwardedMap = AbstractForwarding.mapStorage(session, recvType, name);
		if (forwardedMap != null)
			return builtinMethods.typeMapMethodId(session.representation.boundaryCastId(b, receiverId, forwardedMap),
				name, arguments, span, scope);
		if (!isClassRef && recvType.match(TAbstract(_, _, _))) {
			var abstractCallId = abstracts.typeAbstractMethodCallId(receiverId, name, arguments, span, scope);
			if (abstractCallId != TypedExprId.NONE)
				return abstractCallId;
		}
		if (bodyTyper.findFieldType(recvType, name) != null) {
			var fieldCall = functionValues.typeFunctionFieldCall(b.decodeExpr(receiverId), name, arguments, span, scope);
			if (fieldCall != null)
				return b.encodeExpr(fieldCall);
		}
		var numberMethods = numberMethodsOf(recvType);
		if (numberMethods != null) {
			var intrinsicId = numberMethods.module == StdlibNames.INT64_METHODS
				? builtinMethods.typeInt64IntrinsicId(receiverId, name, arguments, span, scope) : TypedExprId.NONE;
			if (intrinsicId != TypedExprId.NONE)
				return intrinsicId;
			var libraryId = builtinMethods.typeBuiltinMethodId(numberMethods.module, numberMethods.kind, receiverId,
				name,
				arguments, span, scope);
			if (libraryId != TypedExprId.NONE)
				return libraryId;
		}
		// An iterator made in Haxe has the iterator methods too (ADR 0007, section 22).
		if (hasIteratorMethods(recvType, name)) {
			var libraryId = builtinMethods.typeBuiltinMethodId(StdlibNames.ITERATOR_METHODS, "Iterator", receiverId,
				name,
				arguments, span, scope);
			if (libraryId != TypedExprId.NONE)
				return libraryId;
		}
		return resolveInstanceMethodId(receiverId, name, arguments, span, scope, expectedType,
			contextualGenericArguments);
	}

	function resolveInstanceMethodId(receiverId:TypedExprId, name:String, arguments:AstExprList,
			span:SourceSpan, scope:Scope, expectedType:Null<CompilerType>,
			contextualGenericArguments:Bool = true):TypedExprId {
		var b = bodyTyper.activeBuilder,
			recvType = b.exprTypeAt(receiverId);
		if (TypeRelations.equals(recvType, TDynamic) || EnumConformanceMethods.method(session, recvType, name) != null)
			return b.encodeExpr(resolveInstanceMethod(b.decodeExpr(receiverId), name, arguments, span, scope,
				expectedType, contextualGenericArguments));
		var className:Null<String>, ownerId:Null<DeclarationId> = null, classReference = false;
		if (b.exprKindAt(receiverId) == KClassRef) {
			className = b.stringAt(b.exprArg0At(receiverId));
			classReference = true;
		} else {
			switch recvType {
				case TInstance(Class, value, _), TInstance(Interface, value, _):
					ownerId = value;
					className = value.name;
				default:
					className = null;
			}
		}
		if (className == null)
			throw missingOnId(receiverId, name, span);
		var methodInfo = classReference
			? (ownerId != null ? MemberAccess.ownMethodInfoById(session, ownerId,
			name) : MemberAccess.ownMethodInfo(session, className, name))
			: (ownerId != null ? MemberAccess.methodInfoById(session, ownerId, name) : findMethod(className, name));
		if (classReference && methodInfo != null && methodInfo.isStatic) {
			var methodKey = methodInfo.qualifiedName,
				method = methodInfo.signature;
			MemberAccess.methodDeclared(session, methodInfo.owner, name, method, span);
			var generated = builtinFunctions.typeWireCall(methodKey, method, arguments, span, scope, expectedType);
			if (generated != null)
				return b.encodeExpr(generated);
			if (BodyTyper.functionTypeParameters(method).length > 0)
				return b.encodeExpr(resolveInstanceMethod(b.decodeExpr(receiverId), name, arguments, span, scope,
					expectedType, contextualGenericArguments));
			var typed = callArguments.typeDeclaredCallArgumentsId(arguments, method, scope, methodKey, span);
			var mark = b.markExprs();
			for (argId in typed)
				b.pushExpr(argId);
			var argsStart = b.commitExprs(mark);
			var callId = b.emitCallIds(methodKey, argsStart, typed.length,
				bodyTyper.functionResultType(method, method.span), span);
			return applyCallEffectId(callId, methodKey, scope);
		}
		if (classReference && (methodInfo == null || !methodInfo.isStatic)) {
			var field = bodyTyper.findStaticFieldNullable(className, name);
			if (field != null) {
				var qualified = field.owner + "." + name;
				return b.encodeExpr(functionValues.typeClosureCall(Variable(qualified, span), arguments, span, scope,
					qualified));
			}
		}
		if (methodInfo == null || methodInfo.isStatic)
			throw classReference ? missingStatic(className, name, span) : missingMember(recvType, name, span);
		var methodKey = methodInfo.qualifiedName,
			method = methodInfo.signature;
		MemberAccess.methodDeclared(session, methodInfo.owner, name, method, span);
		var methodOwnerType = ownerId != null && ownerId.symbol == methodInfo.ownerSymbol
			? recvType : projectNominal(recvType, methodInfo.owner),
			substitutions = session.representation.nominalSubstitutions(methodOwnerType);
		if (IntrinsicMembers.isMember(methodKey, method))
			return b.encodeExpr(typeIntrinsicMember(methodKey, b.decodeExpr(receiverId), arguments, span, scope));
		if (session.relations.isValueClass(recvType) && !session.isPureCall(methodKey)
			&& !session.isReadOnlyReceiver(methodKey))
			ValuePlaceRules.requireWritableId(session, b, receiverId, span);
		if (BodyTyper.functionTypeParameters(method).length > 0)
			return b.encodeExpr(resolveInstanceMethod(b.decodeExpr(receiverId), name, arguments, span, scope,
				expectedType, contextualGenericArguments));
		var semanticArgIds = callArguments.typeDeclaredCallArgumentsId(arguments, method, scope, methodKey, span,
			substitutions, method.isExtern != true),
			castCallId = methodCallId(receiverId, methodOwnerType, methodInfo.owner, methodKey, method,
			semanticArgIds, method.isExtern != true, span);
		if (scope != null)
			session.invalidateCallEffects(methodKey, scope);
		return session.isNoReturnCall(methodKey) ? b.emitNoReturnId(castCallId, b.exprSpanAt(castCallId)) : castCallId;
	}

	function methodCallId(receiverId:TypedExprId, ownerType:CompilerType, owner:String, methodKey:String,
			method:AstFunction, semanticArgumentIds:Array<TypedExprId>, dispatch:Bool,
			span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder,
			representation = session.representation;
		if (representation.dependsOnRepresentation(ownerType)) {
			var decodedArgs = [for (argId in semanticArgumentIds) b.decodeExpr(argId)];
			return b.encodeExpr(methodCall(b.decodeExpr(receiverId), ownerType, owner, methodKey, method, decodedArgs,
				dispatch, span));
		}
		var physicalArgIds = representation.adaptMethodArgumentsId(b, ownerType, owner, method, semanticArgumentIds,
			dispatch),
			methodResult = representation.resolveMethodResult(ownerType, owner, method);
		var mark = b.markExprs();
		for (argId in physicalArgIds)
			b.pushExpr(argId);
		var argsStart = b.commitExprs(mark);
		var callId = b.emitMethodCallIds(receiverId, methodKey, argsStart, physicalArgIds.length, methodResult.physical,
			span);
		return representation.memberResultBoundaryId(b, callId, methodResult, ownerType, owner, method);
	}

	/**
	 * The call of the static extension `name` on `receiver` (`using`, `@:using`), as `Owner.name(receiver, arguments)`, or null
	 * when none applies. `declared` is the receiver as written, `receiver` its non-null value: the extension is passed the first
	 * when its first argument accepts null.
	 */
	function typeStaticExtensionCall(declared:TypedExpression, receiver:TypedExpression, name:String,
			arguments:AstExprList, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>):Null<TypedExpression> {
		var extension = staticExtensions.find(declared.type, name, span);
		if (extension == null && declared != receiver)
			extension = staticExtensions.find(receiver.type, name, span);
		if (extension == null)
			return null;
		var fn = extension.fn, key = extension.key;
		if (extension.owner.kind != ModuleFunctions)
			MemberAccess.method(session, extension.owner.name, name, span);
		if (arguments.length + 1 > fn.arguments.length
			&& !RestArguments.isRest(fn.arguments[fn.arguments.length - 1].type))
			fail(DiagnosticCode.CALL_FORM,
				'Function "$key" expects ${fn.arguments.length - 1} arguments, got ${arguments.length}',
				span);
		var parameters = BodyTyper.functionTypeParameters(fn);
		if (parameters.length > 0) {
			var first = receiverFor(declared, receiver, null), preset:Map<String, CompilerType> = [];
			// A Void expectation is a statement whose result is discarded, not a result of type Void.
			var written = callArguments.bindReceiverCallTypeArguments(fn, parameters, preset, span);
			if (!written && expectedType != null
				&& !TypeRelations.equals(expectedType, TVoid))
				genericInstantiation.inferTypeParameters(fn.result, expectedType, parameters, preset, span);
			var prepared = callArguments.typeGenericCallArguments(fn, arguments, scope, span, [first], preset, written);
			var info = session.methodInfoOf(key);
			return genericInstantiation.specialize(key, fn, prepared.arguments, span, scope,
				info == null ? null : info.owner, true, prepared.substitutions);
		}
		var first = receiverFor(declared, receiver, bodyTyper.argumentTypesOf(fn, [])[0]),
			typed = callArguments.typeDeclaredCallArguments(arguments, fn, scope, key, span, null, false, first);
		return applyCallEffect(new TypedExpression(session.isCNativeFunction(key) ? TCNativeCall(key,
			typed) : TCall(key, typed), bodyTyper.functionResultType(fn, fn.span), span), key, scope);
	}

	/**
	 * The receiver an extension is passed: as written where the first argument takes null (`Null<T>`, `Dynamic`, or a generic
	 * one, whose type the receiver fixes), else its non-null value, as a member call reads it.
	 */
	function receiverFor(declared:TypedExpression, receiver:TypedExpression,
			first:Null<CompilerType>):TypedExpression {
		if (declared == receiver)
			return receiver;
		if (first == null)
			return declared;
		return switch first {
			case TNullable(_), TDynamic, TNull: declared;
			default: receiver;
		};
	}

	/** A call of a method the platform implements (`PlatformAbi.method`), loading the stdlib module it is written in. */
	function typePlatformMethodCall(receiver:TypedExpression,
			method:{arguments:Array<CompilerType>, result:CompilerType, nativeName:String},
			arguments:AstExprList,
			span:SourceSpan, scope:Scope, name:String):TypedExpression {
		var module = PlatformAbi.sourceModule(method.nativeName);
		if (module != null)
			session.runtimeDependencyTracker.record(session.currentContext.name, module);
		// A method written in Haxe is typed against its declaration once its module is loaded, which gives it optional arguments.
		var declared = module == null ? null : session.signatureOf(method.nativeName);
		var call = declared == null
			? [receiver].concat(callArguments.typeCallArguments(arguments, method.arguments, scope,
			name, span)) : callArguments.typeDeclaredCallArguments(arguments, declared, scope, method.nativeName, span,
			null, false,
			receiver);
		return platformCall(method, call, span);
	}

	/** A call of the method `name` of the platform type `receiver` is of, with `arguments` already typed for it. */
	public function typedPlatformMethodCall(receiver:TypedExpression, name:String, arguments:Array<TypedExpression>,
			span:SourceSpan):TypedExpression {
		var method = PlatformAbi.method(receiver.type, name);
		if (method == null)
			throw new InternalError('No platform method "$name" on ${receiver.type}');
		var module = PlatformAbi.sourceModule(method.nativeName);
		if (module != null)
			session.runtimeDependencyTracker.record(session.currentContext.name, module);
		return platformCall(method, [receiver].concat(arguments), span);
	}

	/** The call of a platform method's function with `call`, the receiver and the arguments, checking a write's range. */
	function platformCall(method:{arguments:Array<CompilerType>, result:CompilerType, nativeName:String},
			call:Array<TypedExpression>, span:SourceSpan):TypedExpression {
		if (!PlatformAbi.signalsOutsideBounds(method.nativeName))
			return new TypedExpression(TCall(method.nativeName, call), method.result, span);
		// The check stays at the call site, so a write inside the bytes calls no Haxe function.
		var module = PlatformAbi.sourceModule(StdlibNames.BYTES_OUTSIDE_BOUNDS);
		if (module != null)
			session.runtimeDependencyTracker.record(session.currentContext.name, module);
		var stored = new TypedExpression(TCall(method.nativeName, call), CompilerType.TBool, span),
			outside = new TypedExpression(TCall(StdlibNames.BYTES_OUTSIDE_BOUNDS, []), CompilerType.TVoid, span);
		return new TypedExpression(TBlockExpression([
			TIf(new TypedExpression(TNot(stored), CompilerType.TBool, span), [TExpression(outside, span)], [], span)
		], new TypedExpression(TVoidLiteral, CompilerType.TVoid, span)), method.result, span);
	}

	function typeMemberCall(receiver:TypedExpression, name:String, arguments:AstExprList,
			span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>, platformFirst:Bool, contextualGenericArguments:Bool):TypedExpression {
		var synthesized = TypeParameterMembers.synthesizedMember(session, receiver, name);
		if (synthesized != null && name == "rawValue")
			fail(DiagnosticCode.CALL_FORM, 'rawValue is a property: read it as `value.rawValue`', span);
		if (synthesized != null) {
			if (arguments.length != synthesized.arguments.length)
				fail(DiagnosticCode.CALL_FORM,
					'$name expects ${synthesized.arguments.length} arguments, got ${arguments.length}', span);
			callArguments.typeCallArguments(arguments, synthesized.arguments, scope, name, span);
			return new TypedExpression(TCast(receiver), synthesized.result, span);
		}
		receiver = TypeParameterMembers.receiver(session, bodyTyper, receiver, name, span);
		var dynamicMethod = DynamicMethods.resolve(session, receiver, name, span);
		if (dynamicMethod != null) {
			var callee = session.representation.boundaryCast(dynamicMethod.storage, dynamicMethod.type, receiver.type);
			return functionValues.callDynamicMethod(callee, name, arguments, span, scope, dynamicMethod.method,
				expectedType,
				dynamicMethod.substitutions);
		}
		var pathCall = KeyPathOperations.call(session, receiver, name, arguments, span, scope, bodyTyper);
		if (pathCall != null)
			return pathCall;
		if (RawMemoryCalls.isRawPointerType(receiver.type)) {
			var rawPointerCall = rawMemory.typeRawPointerMethod(receiver, name, arguments, span, scope, expectedType);
			if (rawPointerCall != null)
				return rawPointerCall;
		}
		var bytesStruct = bytesStructs.typeMethodCall(receiver, name, arguments, span, scope, expectedType);
		if (bytesStruct != null)
			return bytesStruct;
		var platformMethod = PlatformAbi.method(receiver.type, name);
		if (platformFirst && platformMethod != null)
			return typePlatformMethodCall(receiver, platformMethod, arguments, span, scope, name);
		if (TypeRelations.equals(receiver.type, TString))
			return throughId(receiver, id -> builtinMethods.typeStringMethodId(id, name, arguments, span, scope));
		if (isMap(receiver.type))
			return throughId(receiver, id -> builtinMethods.typeMapMethodId(id, name, arguments, span, scope));
		if (isArray(receiver.type))
			return throughId(receiver, id -> builtinMethods.typeArrayMethodId(id, name, arguments, span, scope));
		if (isIterator(receiver.type))
			return throughId(receiver, id -> builtinMethods.typeIteratorMethodId(id, name, arguments, span, scope));
		if (!platformFirst && platformMethod != null)
			return typePlatformMethodCall(receiver, platformMethod, arguments, span, scope, name);
		var forwardedArray = AbstractForwarding.arrayStorage(session, receiver.type, name);
		if (forwardedArray != null) {
			var storage:CompilerType = forwardedArray;
			return throughId(receiver, id -> builtinMethods.typeArrayMethodId(session.representation
				.boundaryCastId(bodyTyper.activeBuilder, id, storage), name, arguments, span, scope));
		}
		var forwardedMap = AbstractForwarding.mapStorage(session, receiver.type, name);
		if (forwardedMap != null) {
			var storage:CompilerType = forwardedMap;
			return throughId(receiver, id -> builtinMethods.typeMapMethodId(session.representation
				.boundaryCastId(bodyTyper.activeBuilder, id, storage), name, arguments, span, scope));
		}
		var abstractCall = abstracts.typeAbstractMethodCall(receiver, name, arguments, span, scope);
		if (abstractCall != null)
			return abstractCall;
		var fieldCall = functionValues.typeFunctionFieldCall(receiver, name, arguments, span, scope);
		if (fieldCall != null)
			return fieldCall;
		var numberMethods = numberMethodsOf(receiver.type);
		if (numberMethods != null) {
			if (numberMethods.module == StdlibNames.INT64_METHODS && BuiltinMethodCalls.isInt64Intrinsic(name))
				return throughId(receiver, id -> builtinMethods.typeInt64IntrinsicId(id, name, arguments, span, scope));
			var library = builtinMethods.typeBuiltinMethod(numberMethods.module, numberMethods.kind, receiver, name,
				arguments, span,
				scope);
			if (library != null)
				return library;
		}
		// An iterator made in Haxe has the iterator methods too (ADR 0007, section 22).
		if (hasIteratorMethods(receiver.type, name)) {
			var library = builtinMethods.typeBuiltinMethod(StdlibNames.ITERATOR_METHODS, "Iterator", receiver, name,
				arguments, span,
				scope);
			if (library != null)
				return library;
		}
		return resolveInstanceMethod(receiver, name, arguments, span, scope, expectedType, contextualGenericArguments);
	}

	/** `build` applied to `receiver` in the active builder, decoded: the tree path's way into a columnar one. */
	function throughId(receiver:TypedExpression, build:TypedExprId->TypedExprId):TypedExpression
		return bodyTyper.decodedId(b -> build(b.encodeExpr(receiver)));

	/** The module giving a number's methods, which are Haxe functions too (ADR 0007, section 24); null for any other type. */
	static function numberMethodsOf(type:CompilerType):Null<{module:String, kind:String}>
		return switch compiler.types.Monomorphs.follow(type) {
			case TInt: {module: StdlibNames.INT_METHODS, kind: "Int"};
			case TFloat: {module: StdlibNames.FLOAT_METHODS, kind: "Float"};
			case TInt64: {module: StdlibNames.INT64_METHODS, kind: "Int64"};
			default: null;
		};

	/**
	 * Whether a value of `type` reaches the iterator methods for `name`: it is an iterator as `for` reads one, a structure of
	 * `hasNext():Bool` and `next():T` or a class or interface with those methods, and declares no method `name` of its own.
	 */
	function hasIteratorMethods(type:CompilerType, name:String):Bool {
		var followed = compiler.types.Monomorphs.follow(type);
		return switch followed {
			case TAnonymous(_, _): isIteratorStructure(followed);
			case TInstance(kind, owner, _) if (kind == NominalKind.Class || kind == NominalKind.Interface):
				findMethod(owner.name, name) == null
					&& IterationProtocol.element(session.declarations, followed, false) != null;
			default: false;
		};
	}

	/** Whether `type` is a structure of exactly `hasNext():Bool` and `next():T`, as `Iterator<T>` is. */
	static function isIteratorStructure(type:CompilerType):Bool
		return switch compiler.types.Monomorphs.follow(type) {
			case TAnonymous(_, fields) if (fields.length == 2):
				var hasNext = false, next = false;
				for (field in fields)
					switch [field.name, field.type] {
						case ["hasNext", TFunction(arguments, TBool, _)] if (arguments.length == 0):
							hasNext = true;
						case ["next", TFunction(arguments, _, _)] if (arguments.length == 0):
							next = true;
						default:
					}
				hasNext && next;
			default: false;
		};

	public function findMethod(className:String, name:String):Null<SemanticMethodInfo>
		return MemberAccess.methodInfo(session, className, name);

	/**
	 * `dynamicValue.method(arguments)`: the method is looked up by name when the program runs and called with its
	 * arguments as Dynamic values, and what it returns is Dynamic. It may run any code, so nothing known about the
	 * captured variables or fields survives it, as for a call through a function value of unknown body.
	 */
	function resolveDynamicMethodCall(receiver:TypedExpression, name:String, arguments:AstExprList,
			span:SourceSpan, scope:Scope):TypedExpression {
		session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.DYNAMIC_ACCESS);
		var callee = new TypedExpression(TCall(StdlibNames.DYNAMIC_ACCESS_FIELD, [
			receiver,
			new TypedExpression(TStringLiteral(name), TString, span)
		]), TDynamic, span),
			typedArguments = [
				for (index in 0...arguments.length)
					bodyTyper.coerce(bodyTyper.typeArgument(arguments, index, scope, TDynamic), TDynamic,
					'argument to dynamic method "$name"')
			];
		session.invalidateUnknownCall(scope);
		return new TypedExpression(TClosureCall(callee, typedArguments), TDynamic, span);
	}

	public function resolveInstanceMethod(receiver:TypedExpression, name:String, arguments:AstExprList,
			span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>, contextualGenericArguments:Bool = true):TypedExpression {
		if (TypeRelations.equals(receiver.type, TDynamic)) {
			// A Dynamic value takes an extension whose first argument is Dynamic before its field is looked up at run time.
			var extension = typeStaticExtensionCall(receiver, receiver, name, arguments, span, scope, expectedType);
			return extension != null ? extension : resolveDynamicMethodCall(receiver, name, arguments, span, scope);
		}
		var enumMethod = EnumConformanceMethods.method(session, receiver.type, name);
		if (enumMethod != null) {
			switch receiver.type {
				case TInstance(NominalKind.Enum, owner, _):
					if (enumMethod.isStatic)
						fail(DiagnosticCode.NAME_OR_MEMBER,
							'Static method "$owner.$name" is called on the enum, not a value',
							span);
					MemberAccess.enumMethod(session, owner.name, enumMethod, span);
				default:
			}
			if (name == "equals") {
				if (arguments.length != 1)
					fail(DiagnosticCode.CALL_FORM, 'Method "equals" expects 1 argument, got ${arguments.length}', span);
				var other = bodyTyper.coerce(bodyTyper.typeArgument(arguments, 0, scope, receiver.type),
					receiver.type,
					"enum equality operand");
				session.invalidateUnknownCall(scope);
				var helper = EnumEqualityGenerator.requestName(session, receiver.type, span);
				return new TypedExpression(TCall(helper, [receiver, other]), TBool, span);
			}
			if (name == "hash") {
				if (arguments.length != 0)
					fail(DiagnosticCode.CALL_FORM, 'Method "hash" expects 0 arguments, got ${arguments.length}', span);
				session.invalidateUnknownCall(scope);
				var helper = HashGenerator.requestName(session, receiver.type, span);
				return new TypedExpression(TCall(helper, [receiver]), TInt, span);
			}
			var substitutions:Map<String, CompilerType> = [];
			switch receiver.type {
				case TInstance(NominalKind.Enum, owner, typeArguments):
					var declaration = session.enumDecls.getById(owner.symbol);
					if (declaration == null)
						throw new InternalError('Missing enum declaration "$owner"');
					for (index in 0...declaration.typeParameters.length)
						substitutions.set(declaration.typeParameters[index],
							index < typeArguments.length ? typeArguments[index] : TTypeParameter(owner,
							declaration.typeParameters[index]));
				default:
					throw new InternalError("Enum method without an enum receiver");
			}
			return enums.typeEnumMethodCall(receiver.type, enumMethod, receiver, arguments, substitutions, name, span,
				scope,
				expectedType);
		}
		// A class named as a receiver is its static members' owner; its type is the class value's, `Class<T>`.
		var className:Null<String>, ownerId:Null<DeclarationId> = null, classReference = false;
		switch receiver.expression {
			case TClassRef(referenced):
				className = referenced;
				classReference = true;
			default:
				switch receiver.type {
					case TInstance(Class, value, _), TInstance(Interface, value, _):
						ownerId = value;
						className = value.name;
					default:
						className = null;
				}
		}
		if (className == null)
			throw missingOn(receiver, name, span);
		var methodInfo = classReference
			? (ownerId != null ? MemberAccess.ownMethodInfoById(session, ownerId,
			name) : MemberAccess.ownMethodInfo(session, className, name))
			: (ownerId != null ? MemberAccess.methodInfoById(session, ownerId, name) : findMethod(className, name));
		if (classReference && methodInfo != null && methodInfo.isStatic) {
			var methodKey = methodInfo.qualifiedName,
				method = methodInfo.signature;
			MemberAccess.methodDeclared(session, methodInfo.owner, name, method, span);
			var generated = builtinFunctions.typeWireCall(methodKey, method, arguments, span, scope, expectedType);
			if (generated != null)
				return generated;
			var parameters = BodyTyper.functionTypeParameters(method);
			if (parameters.length > 0) {
				var preset:Map<String, CompilerType> = [];
				var written = callArguments.bindTypeArguments(method.name, parameters, preset, span);
				var prepared = callArguments.typeGenericCallArguments(method, arguments, scope, span, null, preset,
					written);
				return genericInstantiation.specialize(methodKey, method, prepared.arguments, span, scope,
					methodInfo.owner, true, prepared.substitutions);
			}
			var typed = callArguments.typeDeclaredCallArguments(arguments, method, scope, methodKey, span);
			return applyCallEffect(new TypedExpression(TCall(methodKey, typed),
				bodyTyper.functionResultType(method, method.span),
				span), methodKey, scope);
		}
		// A static field that holds a function (`static var build:Void->Int`) is called as its value is, as in Haxe: read the field,
		// then call what it holds, with the arity, optional arguments and effects of any function value.
		if (classReference && (methodInfo == null || !methodInfo.isStatic)) {
			var field = bodyTyper.findStaticFieldNullable(className, name);
			if (field != null) {
				var qualified = field.owner + "." + name;
				return functionValues.typeClosureCall(Variable(qualified, span), arguments, span, scope, qualified);
			}
		}
		if (methodInfo == null || methodInfo.isStatic)
			throw classReference ? missingStatic(className, name, span) : missingMember(receiver.type, name, span);
		var methodKey = methodInfo.qualifiedName,
			method = methodInfo.signature;
		MemberAccess.methodDeclared(session, methodInfo.owner, name, method, span);
		var methodOwnerType = ownerId != null && ownerId.symbol == methodInfo.ownerSymbol
			? receiver.type : projectNominal(receiver.type, methodInfo.owner),
			substitutions = session.representation.nominalSubstitutions(methodOwnerType);
		if (IntrinsicMembers.isMember(methodKey, method))
			return typeIntrinsicMember(methodKey, receiver, arguments, span, scope);
		if (session.relations.isValueClass(receiver.type) && !session.isPureCall(methodKey)
			&& !session.isReadOnlyReceiver(methodKey))
			ValuePlaceRules.requireWritable(session, receiver, span);
		if (BodyTyper.functionTypeParameters(method).length > 0) {
			var preset = CallArguments.copyMap(substitutions),
				parameters = BodyTyper.functionTypeParameters(method);
			// A Void expectation is a statement whose result is discarded, not a result of type Void.
			var written = callArguments.bindTypeArguments(method.name, parameters, preset, span);
			if (!written && expectedType != null
				&& !TypeRelations.equals(expectedType, TVoid))
				genericInstantiation.inferTypeParameters(method.result, expectedType, parameters, preset, span);
			var prepared = callArguments.typeGenericCallArguments(method, arguments, scope, span, null, preset,
				written);
			return genericInstantiation.specialize(methodKey, method, prepared.arguments, span, scope, methodInfo.owner,
				false, prepared.substitutions,
				receiver);
		}
		var semanticArguments = callArguments.typeDeclaredCallArguments(arguments, method, scope, methodKey, span,
			substitutions, method.isExtern != true),
			castCall = methodCall(receiver, methodOwnerType, methodInfo.owner, methodKey, method, semanticArguments,
				method.isExtern != true, span);
		if (scope != null)
			session.invalidateCallEffects(methodKey, scope);
		return session.isNoReturnCall(methodKey) ? new TypedExpression(TNoReturn(castCall), TNever,
			castCall.span) : castCall;
	}

	/** The call of the intrinsic instance method `member` on `receiver`, expanded. */
	function typeIntrinsicMember(member:String, receiver:TypedExpression, arguments:AstExprList,
			span:SourceSpan, scope:Scope):TypedExpression {
		if (member == StdlibNames.SPAN_GET)
			return rawMemory.typeSpanGet(receiver, arguments, span, scope);
		if (member == StdlibNames.RPC_SERVE || member == StdlibNames.RPC_OF) {
			// The service interface is the call's type argument: `connection.serve<Greeter>(implementation)`.
			var operation = compiler.core.QualifiedName.last(member), written:Map<String, CompilerType> = [];
			callArguments.bindTypeArguments(operation, ["Service"], written, span);
			return RpcServiceTyping.typeCall(session, bodyTyper, receiver, member, operation, written.get("Service"),
				arguments, span, scope);
		}
		throw new InternalError('Intrinsic method "$member" has no expansion');
	}

	/**
	 * The call of the generic intrinsic `intrinsic` (`Type.createInstance`) as a call of `callee`, the library function that
	 * runs it (`runtime.ClassOf.createInstance`), whose signature is the intrinsic's: the call is checked against the
	 * intrinsic, so its errors name the function written, and `callee` is specialized for it.
	 */
	public function typeIntrinsicCallAs(intrinsic:String, callee:String, arguments:AstExprList, span:SourceSpan,
			scope:Scope, expectedType:Null<CompilerType>):TypedExpression {
		var signature = session.signatures.required(intrinsic),
			parameters = BodyTyper.functionTypeParameters(signature),
			preset:Map<String, CompilerType> = [],
			written = callArguments.bindTypeArguments(intrinsic, parameters, preset, span);
		if (!written && expectedType != null && !TypeRelations.equals(expectedType, TVoid))
			genericInstantiation.inferTypeParameters(signature.result, expectedType, parameters, preset, span);
		var prepared = callArguments.typeGenericCallArguments(signature, arguments, scope, span, null, preset, written,
			intrinsic),
			expected = genericInstantiation.instantiateExpanded(intrinsic, signature, prepared.arguments, span, scope,
				prepared.substitutions),
			typed = [
				for (index in 0...prepared.arguments.length)
					bodyTyper.coerceArgument(prepared.arguments[index], expected[index], intrinsic, index + 1)
			];
		return genericInstantiation.specialize(callee, session.signatures.required(callee), typed, span, scope, null,
			true, prepared.substitutions);
	}

	public function resolveFunctionCall(name:String, arguments:AstExprList, span:SourceSpan,
			reference:Null<AstReference>, scope:Scope, expectedType:Null<CompilerType>):TypedExpression {
		name = session.staticReference(name);
		// A static method of a class or abstract by its qualified name (`C.m()`, or `m()` inside C); module functions have no info.
		var calledMethod = session.methodInfoOf(name);
		if (calledMethod != null)
			MemberAccess.method(session, calledMethod.owner, name.substr(name.lastIndexOf(".") + 1), span);
		var signature = session.signatureOf(name),
			hasSignature = signature != null;
		if (calledMethod == null && signature != null) {
			// A module-level function: written `internal`, it is called from its own package only.
			if (signature.visibility.isInternal())
				compiler.types.InternalAccess.require(session.declarations.sourcePackages, name, signature.span, span);
		}
		if (signature != null && signature.isDynamic == true) {
			if (BodyTyper.functionTypeParameters(signature).length == 0)
				return functionValues.typeClosureCall(Variable(name, span, reference), arguments, span, scope, name);
			if (calledMethod == null)
				throw new InternalError("Dynamic method without a declaring type");
			var owner = DynamicMethods.staticOwner(session, calledMethod.owner),
				type = DynamicMethods.functionType(session, signature, DynamicMethods.eraseParameters(signature, [])),
				callee = new TypedExpression(TStaticField(owner, compiler.core.QualifiedName.last(name)), type, span);
			return functionValues.callDynamicMethod(callee, name, arguments, span, scope, signature, expectedType);
		}
		if (signature != null && BodyTyper.functionTypeParameters(signature).length > 0) {
			var infoOwner:Null<String> = calledMethod == null ? null : calledMethod.owner,
				infoStatic = calledMethod == null ? true : calledMethod.isStatic;
			var preset:Map<String, CompilerType> = [];
			var parameters = BodyTyper.functionTypeParameters(signature),
				written = callArguments.bindTypeArguments(name, parameters, preset, span);
			// As a method call does, a type parameter the arguments do not give is the expected result's.
			if (!written && expectedType != null && !TypeRelations.equals(expectedType, TVoid))
				genericInstantiation.inferTypeParameters(signature.result, expectedType, parameters, preset, span);
			var prepared = callArguments.typeGenericCallArguments(signature, arguments, scope, span, null, preset,
				written);
			if (signature.isExtern == true)
				return genericNativeCall(name, signature, prepared.arguments, prepared.substitutions, span, scope);
			return genericInstantiation.specialize(name, signature, prepared.arguments, span, scope, infoOwner,
				infoStatic, prepared.substitutions);
		}
		var expectedArguments:Array<CompilerType>, result:CompilerType;
		if (signature != null) {
			expectedArguments = bodyTyper.argumentTypesOf(signature);
			result = bodyTyper.functionResultType(signature, signature.span);
		} else if (session.externals.exists(name)) {
			var external = CallArguments.requiredMapValue(session.externals, name);
			expectedArguments = external.arguments;
			result = external.result;
		} else {
			var dot = name.lastIndexOf(".");
			var leftOut = dot > 0 ? session.declarations.leftOutDeclaration(name.substr(0, dot),
				name.substr(dot + 1)) : null;
			if (leftOut != null)
				fail(DiagnosticCode.NAME_OR_MEMBER, compiler.semantic.TargetOnly.unavailable(leftOut), span);
			if (dot > 0 && isStaticOwner(name.substr(0, dot))) {
				var extension = typeNameExtensionCall(name.substr(0, dot), name.substr(dot + 1), arguments, span, scope,
					expectedType);
				if (extension != null)
					return extension;
				throw missingStatic(name.substr(0, dot), name.substr(dot + 1), span);
			}
			if (dot > 0 && compiler.runtime.BuiltinMethods.isType(name.substr(0, dot)))
				throw missingBuiltinStatic(name.substr(0, dot), name.substr(dot + 1), span);
			throw new CompileError(Diagnostic.unresolved(DiagnosticCode.DECLARATION_OR_MODIFIER,
				UnresolvedNameKind.WantedFunction, name, span));
		}
		// trace takes any value and any further values, as Haxe's `trace(v:Dynamic, ...rest)` does (the rest become the position's
		// customParams), and prints a line in haxe.Log's form: "path/File.hx:12: v,p1,p2", each value as Std.string gives it and
		// the path relative to its source root. The newline matters beyond looks: hosts that print by line (a browser console)
		// would otherwise hold it back.
		var traced = name == "trace" && !hasSignature;
		if (traced && arguments.length == 0)
			fail(DiagnosticCode.CALL_FORM, 'Function "trace" expects at least 1 argument, got 0', span);
		if (!traced && !hasSignature && arguments.length != expectedArguments.length)
			fail(DiagnosticCode.CALL_FORM,
				'Function "$name" expects ${expectedArguments.length} arguments, got ${arguments.length}',
				span);
		// The prelude's print and println take any value, converted as interpolation converts it (`'$value'`), and println ends
		// the line, which a host that prints by line needs to show it at once.
		var printed = (name == "print" || name == "println") && !hasSignature;
		var typed = traced ? [traceLine(arguments, scope, span)] : printed ? [printedText(name, arguments, scope,
			span)] : signature != null ? callArguments.typeDeclaredCallArguments(arguments, signature, scope, name,
			span) : callArguments.typeCallArguments(arguments, expectedArguments, scope, name, span);
		session.invalidateCallEffects(name, scope);
		return namedCall(name, typed, result, span);
	}

	/**
	 * The call of the function `name` with `typed`, of type `result`: a C native's own call when it is one, and one that does not
	 * return when the function never does.
	 */
	function namedCall(name:String, typed:Array<TypedExpression>, result:CompilerType,
			span:SourceSpan):TypedExpression {
		var call = new TypedExpression(session.isCNativeFunction(name) ? TCNativeCall(name, typed) : TCall(name,
			typed), result, span);
		return session.isNoReturnCall(name) ? new TypedExpression(TNoReturn(call), TNever, call.span) : call;
	}

	/**
	 * A call of a generic extern function: the native has one signature, its type parameters erased (`ExternTyper`), so the
	 * call passes its arguments as that signature takes them and reads the result back as the type the call instantiates. The
	 * conversions are the compiler's, not the program's: a value read back is one the program gave the native as that type.
	 */
	function genericNativeCall(name:String, signature:AstFunction, arguments:Array<TypedExpression>,
			substitutions:Map<String, CompilerType>, span:SourceSpan, scope:Scope):TypedExpression {
		var expected = genericInstantiation.instantiate(name, signature, arguments, span, scope, substitutions),
			erased = DynamicMethods.eraseParameters(signature, []),
			native = bodyTyper.argumentTypesOf(signature, erased),
			typed = [
				for (index in 0...arguments.length)
					bodyTyper.coerceArgument(bodyTyper.coerceArgument(arguments[index], expected[index], name,
					index + 1),
					native[index], name, index + 1)
			],
			call = namedCall(name, typed, session.representation.semanticType(signature.result, span, erased), span);
		session.invalidateCallEffects(name, scope);
		return call.type == TNever ? call : session.representation.boundaryCast(call,
			session.representation.semanticType(signature.result, span, substitutions));
	}

	/** `this` as the receiver of a call written without one. */
	function typeThis(span:SourceSpan, scope:Scope):TypedExpression {
		session.immediateLambda = null;
		return bodyTyper.typeVariable("this", span, null, scope);
	}

	/** The text `print(value)` or `println(value)` writes: `value` converted as interpolation converts it, with a newline for println. */
	function printedText(name:String, arguments:AstExprList, scope:Scope, span:SourceSpan):TypedExpression {
		var text = StringConversion.convert(session, bodyTyper.typeArgument(arguments, 0, scope, TDynamic), bodyTyper,
			scope);
		return name == "println"
			? new TypedExpression(TAdd(text, new TypedExpression(TStringLiteral("\n"), TString, span)), TString, span)
			: text;
	}

	/** The line `trace(v, p1, ...)` prints: its location, then each value converted as Std.string converts it, joined by ", ". */
	function traceLine(arguments:AstExprList, scope:Scope, span:SourceSpan):TypedExpression {
		function text(value:String):TypedExpression
			return new TypedExpression(TStringLiteral(value), TString, span);
		function join(left:TypedExpression, right:TypedExpression):TypedExpression
			return new TypedExpression(TAdd(left, right), TString, span);
		var line = text(span.file.path + ":" + span.file.lineAt(span.start) + ": ");
		for (index in 0...arguments.length) {
			if (index > 0)
				line = join(line, text(","));
			line = join(line, StringConversion.convert(session,
				bodyTyper.typeArgument(arguments, index, scope, TDynamic), bodyTyper, scope));
		}
		return join(line, text("\n"));
	}

	public function resolveImplicitMethodCall(name:String, arguments:AstExprList, span:SourceSpan,
			reference:Null<AstReference>, scope:Scope,
			expectedType:Null<CompilerType>):Null<TypedExpression> {
		var owner = session.currentContext.lexicalOwner;
		if (name.indexOf(".") >= 0 || owner == null)
			return null;
		// An abstract's own instance method called without a receiver is a call on `this`, whose type
		// arguments are the method's: they are not inferred again from the call's arguments.
		var abstractDeclaration = session.declarations.abstracts.get(owner),
			receiverType = scope.receiverType();
		if (abstractDeclaration != null && receiverType != null)
			for (candidate in abstractDeclaration.methods)
				if (candidate.name == name && !candidate.isStatic && candidate.name != "new")
					return abstracts.typeAbstractMethodCall(session.representation
						.boundaryCast(typeThis(span, scope),
						receiverType), name, arguments, span,
						scope);
		// So is an enum's own instance method, where `this` is the value; its static method needs no receiver.
		var enumMethod = enums.declaredEnumMethod(owner, name);
		if (enumMethod != null && enumMethod.isStatic)
			return enums.typeEnumStaticCall(owner, enumMethod, arguments, span, scope, expectedType);
		if (enumMethod != null && scope.receiverType() != null)
			return typeMethodCall(typeThis(span, scope), name, arguments,
				span, scope,
				expectedType);
		var methodInfo = scope.receiverType() == null
			? MemberAccess.ownMethodInfo(session, owner, name)
			: findMethod(owner, name);
		if (methodInfo == null)
			return null;
		var methodKey = methodInfo.qualifiedName,
			method = methodInfo.signature;
		MemberAccess.methodDeclared(session, methodInfo.owner, name, method, span);
		// An intrinsic instance method (`Span.get`) is expanded where the receiver is typed: the call is on `this`.
		if (IntrinsicMembers.isMember(methodKey, method))
			return typeIntrinsicMember(methodKey, bodyTyper.implicitReceiver(span, scope), arguments, span, scope);
		if (DynamicMethods.isDynamic(session, method, methodInfo.owner)) {
			if (methodInfo.isStatic)
				return resolveFunctionCall(methodKey, arguments, span, reference, scope, expectedType);
			return typeMethodCall(bodyTyper.implicitReceiver(span, scope), name, arguments, span, scope, expectedType);
		}
		if (BodyTyper.functionTypeParameters(method).length > 0) {
			var receiver:Null<TypedExpression> = null;
			if (!methodInfo.isStatic) {
				if (scope.receiverType() == null)
					fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'Instance method "$methodKey" requires an object',
						span);
				receiver = typeThis(span, scope);
			}
			// As through an explicit `this`: the owner's parameters are the receiver's.
			var preset:Map<String, CompilerType> = receiver == null
				? [] : CallArguments.copyMap(session.representation.nominalSubstitutions(projectNominal(receiver.type,
				methodInfo.owner))),
				parameters = BodyTyper.functionTypeParameters(method);
			// A Void expectation is a statement whose result is discarded, not a result of type Void.
			var written = callArguments.bindTypeArguments(method.name, parameters, preset, span);
			if (!written && expectedType != null
				&& !TypeRelations.equals(expectedType, TVoid))
				genericInstantiation.inferTypeParameters(method.result, expectedType, parameters, preset, span);
			var prepared = callArguments.typeGenericCallArguments(method, arguments, scope, span, null, preset,
				written);
			return genericInstantiation.specialize(methodKey, method, prepared.arguments, span, scope, methodInfo.owner,
				methodInfo.isStatic,
				prepared.substitutions, receiver);
		}

		if (methodInfo.isStatic) {
			var typed = callArguments.typeDeclaredCallArguments(arguments, method, scope, methodKey, span);
			return applyCallEffect(new TypedExpression(TCall(methodKey, typed),
				bodyTyper.functionResultType(method, method.span),
				span), methodKey, scope);
		}
		if (scope.receiverType() == null)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'Instance method "$methodKey" requires an object', span);
		var receiver = typeThis(span, scope),
			methodOwnerType = projectNominal(receiver.type, methodInfo.owner),
			substitutions = session.representation.nominalSubstitutions(methodOwnerType),
			semanticArguments = callArguments.typeDeclaredCallArguments(arguments, method, scope, methodKey, span,
				substitutions, method.isExtern != true);
		return applyCallEffect(methodCall(receiver, methodOwnerType, methodInfo.owner, methodKey, method,
			semanticArguments, method.isExtern != true, span), methodKey, scope);
	}

	/**
	 * The call of instance method `method` (`methodKey`, of `owner`) on `receiver`, as an `ownerType`, with `semanticArguments`, as
	 * its body takes them, or its dispatch entry with `dispatch` (`TypeRepresentation.adaptMethodArguments`).
	 */
	function methodCall(receiver:TypedExpression, ownerType:CompilerType, owner:String, methodKey:String,
			method:AstFunction, semanticArguments:Array<TypedExpression>, dispatch:Bool,
			span:SourceSpan):TypedExpression {
		var representation = session.representation;
		return representation.throughOwner(ownerType, [receiver].concat(semanticArguments),
			representation.resolveMethodResult(ownerType, owner, method).semantic, Calls(methodKey), span,
			(ownerType, values) -> {
				var physicalArguments = representation.adaptMethodArguments(ownerType, owner, method, values.slice(1),
					dispatch),
					methodResult = representation.resolveMethodResult(ownerType, owner, method),
					call = new TypedExpression(TMethodCall(values[0], methodKey, physicalArguments),
						methodResult.physical,
						span);
				representation.memberResultBoundary(call, methodResult, ownerType, owner, method);
			});
	}

	public function typeNamedCall(name:String, arguments:AstExprList, span:SourceSpan,
			reference:Null<AstReference>, scope:Scope, expectedType:Null<CompilerType>):TypedExpression {
		// The name is split at its last dot once: the qualifier and the member are what every lookup below asks for.
		var lastDot = name.lastIndexOf("."),
			qualifier = lastDot < 0 ? "" : name.substring(0, lastDot),
			member = lastDot < 0 ? name : name.substring(lastDot + 1),
			qualifierAbstract = lastDot > 0 ? session.enumAbstractName(qualifier) : null;
		if (qualifierAbstract != null) {
			var declaration = session.enumAbstractDecls.get(qualifierAbstract);
			if (declaration != null && !AbstractCalls.declaresMethod(declaration, member, true)
				&& FlagsGenerator.conforms(session, declaration) && FlagsGenerator.isMember(member, true)) {
				var info = FlagsGenerator.signature(qualifierAbstract, member,
					FlagsGenerator.storage(bodyTyper, declaration)),
					typed = callArguments.typeCallArguments(arguments, info.arguments, scope, name, span);
				return new TypedExpression(TCall(FlagsGenerator.request(session, qualifierAbstract, member, span),
					typed),
					info.result, span);
			}
		}

		if (qualifierAbstract != null && member == "fromRaw") {
			var declaration = session.enumAbstractDecls.get(qualifierAbstract);
			if (declaration != null && !AbstractCalls.declaresMethod(declaration, "fromRaw", true)
				&& RawEnumGenerator.conforms(session, declaration)) {
				if (arguments.length != 1)
					fail(DiagnosticCode.CALL_FORM, "fromRaw expects one argument", span);
				var raw = bodyTyper.lowerType(declaration.underlying, declaration.span),
					argument = bodyTyper.coerce(bodyTyper.typeArgument(arguments, 0, scope, raw), raw,
						"fromRaw argument");
				return new TypedExpression(TCall(RawEnumGenerator.request(session, qualifierAbstract, "fromRaw", span),
					[argument]),
					TNullable(TAbstract(DeclarationId.of(qualifierAbstract), [], raw)), span);
			}
		}
		if (StringTools.startsWith(name, "super.") && name.indexOf(".", 6) < 0)
			return typeSuperMethodCall(name.substring(6), arguments, span, scope);
		// A canonical module function is only the fallback for a bare source call; members still win.
		var sourceName = AstReference.bareName(reference);
		if (sourceName != null && sourceName.indexOf(".") < 0 && sourceName != name) {
			var fieldCall = functionValues.typeImplicitFunctionFieldCall(sourceName, arguments, span, reference, scope);
			if (fieldCall != null)
				return fieldCall;
			var methodCall = resolveImplicitMethodCall(sourceName, arguments, span, reference, scope, expectedType);
			if (methodCall != null)
				return methodCall;
		}
		var calleeLocal = bodyTyper.localAt(Variable(name, span, reference), scope);
		if (calleeLocal != null) {
			// A local function runs a known body, so a call through it only clears facts when that body might.
			var local = calleeLocal.localFunction;
			var generic = local == null ? null : local.generic;
			if (generic != null) {
				var callee = bodyTyper.typeVariableExpression(name, span, reference, scope, null, calleeLocal, true);
				return functionValues.typeLocalGenericCall(generic, callee, arguments, span, scope, expectedType);
			}
			if (local != null && local.isInline == true)
				return functionValues.typeInlineCall(name, local, arguments, span, scope, expectedType);
			return functionValues.typeClosureCall(Variable(name, span, reference), arguments, span, scope, name,
				local == null || !session.localFunctionIsPure(local,
				session.currentContext.lexicalOwner));
		}
		if (name.indexOf(".") < 0) {
			var fieldCall = functionValues.typeImplicitFunctionFieldCall(name, arguments, span, reference, scope);
			if (fieldCall != null)
				return fieldCall;
			var methodCall = resolveImplicitMethodCall(name, arguments, span, reference, scope, expectedType);
			if (methodCall != null)
				return methodCall;
		}
		var receiver:Null<TypedExpression> = null,
			methodName:Null<String> = null;
		if (lastDot >= 0) {
			methodName = member;
			// A declared function needs no receiver: its path is split only when it may name one.
			if (!session.hasSignature(name)) {
				// A value in scope wins; otherwise the longest dotted prefix that
				// names a type is the receiver, so "pkg.Type.FIELD.method()"
				// types FIELD as a static member of pkg.Type.
				var source = reference == null || reference.written == null ? name : reference.written,
					firstDot = source.indexOf("."),
					path = name,
					firstMember = 1;
				// With one dot in the name, its first part is the qualifier.
				var initialReceiverName = firstDot < 0 ? source : source == name
					&& firstDot == lastDot ? qualifier : source.substring(0, firstDot);
				receiver = bodyTyper.resolveReceiver(initialReceiverName, span, reference, scope);
				// A type is no value: the resolved name's longest type prefix names the receiver, which can be a sub-type of the
				// module the first part names (`Lib.Helper.no()`).
				if (receiver != null && receiver.expression.match(TClassRef(_)))
					receiver = null;
				if (receiver != null)
					path = source;
				// The first `prefixLength` parts of `name` end at `cut`, the dot after them.
				var prefixLength = dots(name), cut = lastDot;
				while (receiver == null && prefixLength >= 1) {
					var prefix = cut == lastDot ? qualifier : name.substring(0, cut);
					if (session.declarations.isPlaceholderAlias(prefix)) {
						receiver = new TypedExpression(TNullLiteral, TDynamic,
							BodyTyper.referencePrefixSpan(prefix, span));
						firstMember = prefixLength;
					} else {
						var referenced = typeReference(prefix);
						if (referenced != null) {
							receiver = TypeValues.classReference(referenced, span);
							firstMember = prefixLength;
						}
					}
					prefixLength--;
					cut = name.lastIndexOf(".", cut - 1);
				}
				// Members between the receiver and the method: the path is split only when there are any.
				if (receiver != null && firstMember < dots(path)) {
					var current:TypedExpression = receiver;
					var parts = splitPath(path);
					for (index in firstMember...parts.length - 1)
						current = bodyTyper.typedMemberWithFlow(current, parts[index],
							BodyTyper.referencePrefixSpan(parts.slice(0, index + 1).join("."), span), scope);
					receiver = current;
				}
			}
		}
		var declaredReceiver = receiver;
		if (receiver != null)
			receiver = bodyTyper.methodReceiver(receiver);
		var expectedEnumName = EnumCalls.enumName(expectedType);
		var enumCase = expectedEnumName != null && reference != null
			&& reference.isBare ? enums.enumCaseInfoOf(expectedEnumName, member) : null;
		if (enumCase == null) {
			enumCase = lastDot < 0 ? null : enums.enumCaseInfoOf(qualifier, member);
			if (enumCase == null && expectedEnumName != null && name.indexOf(".") < 0)
				enumCase = enums.enumCaseInfoOf(expectedEnumName, name);
			if (enumCase == null && name.indexOf(".") < 0)
				enumCase = enums.uniqueEnumCaseInfo(name, arguments.length, span);
		}
		if (enumCase != null)
			return enums.typeEnumConstructor(name, arguments, expectedType, enumCase, span, scope);
		if (receiver != null && methodName != null) {
			if (enums.isEnumMatch(receiver, methodName, arguments))
				return enums.typeEnumMatch(Variable(qualifier, span, reference), arguments.syntax(0), span, scope);
			return typeMethodCall(receiver, methodName, arguments, span, scope, expectedType, false, false,
				declaredReceiver == receiver ? null : declaredReceiver);
		}
		// Nothing else names the receiver: a constructor without arguments can ("Color.Red.getIndex()", "Red.getIndex()"), and
		// so can an enum abstract value ("Color.Blue.label()", "Blue.label()").
		if (methodName != null && !session.hasSignature(name)) {
			var prefix = qualifier,
				constructor = enums.enumCaseInfo(prefix);
			if (constructor == null && prefix.indexOf(".") < 0)
				constructor = enums.uniqueEnumCaseInfo(prefix, 0, span);
			if (constructor != null && constructor.params.length == 0) {
				var value = enums.typeEnumConstructor(prefix, AstExprList.empty(), null, constructor, span, scope);
				if (enums.isEnumMatch(value, methodName, arguments))
					return enums.typeEnumMatch(Variable(prefix, span, reference), arguments.syntax(0), span, scope);
				return typeMethodCall(value, methodName, arguments, span, scope, expectedType, false, false);
			}
			var abstractValue = bodyTyper.enumAbstractValueReference(prefix,
				BodyTyper.referencePrefixSpan(prefix, span));
			if (abstractValue != null)
				return typeMethodCall(abstractValue, methodName, arguments, span, scope, expectedType, false, false);
		}
		if (lastDot > 0) {
			var enumOwner = enums.enumTypeNamed(qualifier);
			if (enumOwner != null) {
				var enumMethod = enums.declaredEnumMethod(enumOwner, member);
				if (enumMethod != null && enumMethod.isStatic)
					return enums.typeEnumStaticCall(enumOwner, enumMethod, arguments, span, scope, expectedType);
			}
		}
		var method = session.signatureOf(name);
		if (method != null && method.isStatic) {
			var generated = builtinFunctions.typeWireCall(name, method, arguments, span, scope, expectedType);
			if (generated != null)
				return generated;
		}
		return resolveFunctionCall(name, arguments, span, reference, scope, expectedType);
	}

	static function splitPath(path:String):Array<String>
		return path.split(".");

	/** How many dots `path` has: one fewer than its parts. */
	static function dots(path:String):Int {
		var count = 0;
		for (index in 0...path.length)
			if (StringTools.fastCodeAt(path, index) == ".".code)
				count++;
		return count;
	}

	/** The type a qualified name denotes, when its static members can be accessed: the name itself, or the enum abstract a typedef names. */
	function isStaticOwner(name:String):Bool
		return session.hasClass(name) || session.declarations.enums.exists(name)
			|| session.declarations.abstractDeclaration(name) != null
			|| session.declarations.leftOutDeclaration(name) != null;

	/** The type whose statics a type's name stands for, as Haxe spells it (`Class<Foo>`, `Enum<Color>`, `Abstract<Flag>`). */
	function staticOwner(name:String):String
		return session.declarations.abstractDeclaration(name) != null
			? 'Abstract<$name>' : session.declarations.enums.exists(name)
			? 'Enum<$name>' : 'Class<$name>';

	/**
	 * `Owner.name(arguments)` where the type `owner` has no static `name`: an extension of the type as a value (`Class<Owner>`,
	 * `Enum<Owner>`), as Haxe applies `using haxe.EnumTools` to `Color.getName()`; null when none applies. An abstract's name
	 * stands only for its statics, so it takes none.
	 */
	function typeNameExtensionCall(owner:String, name:String, arguments:AstExprList, span:SourceSpan,
			scope:Scope, expectedType:Null<CompilerType>):Null<TypedExpression> {
		if (session.declarations.abstractDeclaration(owner) != null)
			return null;
		var value:Null<TypedExpression> = null;
		if (session.declarations.enums.exists(owner))
			value = TypeValues.enumReference(owner, span);
		else if (session.hasInterface(owner))
			value = TypeValues.interfaceReference(owner, span);
		else if (session.hasClass(owner))
			value = TypeValues.classReference(owner, span);
		return value == null ? null : typeStaticExtensionCall(value, value, name, arguments, span, scope,
			expectedType);
	}

	/** The error for a static member `owner` lacks: one `@:only` left out of this build names its targets. */
	/** The error for `owner.member`, where `owner` is a built-in type with no static `member`; it lists the ones it has. */
	public static function missingBuiltinStatic(owner:String, member:String, span:SourceSpan):CompileError {
		var statics = compiler.runtime.BuiltinMethods.staticsOf(owner) ?? [],
			diagnostic = new Diagnostic(DiagnosticCode.NAME_OR_MEMBER, '$owner has no static "$member"', span);
		diagnostic.notes.push(statics.length == 0
			? '$owner has no statics' : 'the statics of $owner are ${statics.join(", ")}');
		// Haxe's helpers (`Int64.make`) are its class's, in the compatibility package (ADR 0007 section 26).
		var compat = compiler.runtime.BuiltinMethods.compatOf(owner);
		if (compat != null)
			diagnostic.importCandidates.push(compat);
		return new CompileError(diagnostic);
	}

	function missingStatic(owner:String, name:String, span:SourceSpan):MissingMember {
		var leftOut = session.declarations.leftOutDeclaration(owner) ?? session.declarations.leftOutDeclaration(owner,
			name);
		return leftOut != null ? MissingMember.leftOut(leftOut, span) : MissingMember.field(staticOwner(owner), name,
			span);
	}

	/** The error for a member `receiver` lacks: a static one when the receiver is a class named as such. */
	public function missingOn(receiver:TypedExpression, name:String, span:SourceSpan):MissingMember
		return switch receiver.expression {
			case TClassRef(owner): missingStatic(owner, name, span);
			default: missingMember(receiver.type, name, span);
		};

	/** The error for a member a value of `type` lacks: one `@:only` left out of this build names its targets. */
	function missingMember(type:CompilerType, name:String, span:SourceSpan):MissingMember {
		var leftOut = switch compiler.types.Monomorphs.follow(type) {
			case TInstance(_, owner, _),
				TAbstract(owner, _, _): session.declarations.leftOutDeclaration(owner.name, name);
			default: null;
		};
		return leftOut != null ? MissingMember.leftOut(leftOut,
			span) : MissingMember.field(MissingMember.haxeType(type), name,
			span);
	}

	public function typeReference(name:String):Null<String> {
		if (session.hasClass(name) || PlatformAbi.isType(name))
			return name;
		return session.enumAbstractName(name);
	}

	public function typeSuperCall(arguments:AstExprList, span:SourceSpan, scope:Scope):TypedExpression {
		var owner = session.currentContext.lexicalOwner,
			baseType:Null<AstType> = null;
		if (owner != null && session.hasClass(owner))
			baseType = session.classDecls.required(owner).base;
		if (baseType == null)
			throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
				"super() requires a base-class constructor", span));
		var baseInstance = session.declarations.resolve(baseType, span, session.currentContext.typeSubstitutions);
		if (session.declarations.isToleratedSupertype(baseType, baseInstance)) {
			for (index in 0...arguments.length)
				bodyTyper.typeArgument(arguments, index, scope, TDynamic);
			return new TypedExpression(TNullLiteral, TVoid, span);
		}
		var resolvedBase = switch baseInstance {
			case TInstance(_, name, _): name;
			default: DeclarationId.of("");
		},
			substitutions = session.representation.nominalSubstitutions(baseInstance),
			constructorName = resolvedBase.name + ".new",
			method = session.signatureOf(constructorName),
			hasConstructor = method != null,
			expected = hasConstructor ? null : PlatformAbi.constructorArguments(resolvedBase.name),
			resolvedExpected:Array<CompilerType> = [];
		if (expected != null)
			resolvedExpected = expected;
		if (!hasConstructor && arguments.length != resolvedExpected.length)
			fail(DiagnosticCode.CALL_FORM,
				'Constructor "$resolvedBase" expects ${resolvedExpected.length} arguments, got ${arguments.length}',
				span);
		if (method != null)
			MemberAccess.methodDeclared(session, resolvedBase.name, "new", method, span);
		var semanticArguments = method != null ? callArguments.typeDeclaredCallArguments(arguments,
			method, scope,
			constructorName, span, substitutions) : callArguments.typeCallArguments(arguments, resolvedExpected, scope,
			constructorName, span),
			physicalArguments = session.representation.adaptConstructorArguments(baseInstance, resolvedBase.name,
				method,
				semanticArguments);
		return new TypedExpression(TSuperCall(resolvedBase.name, physicalArguments), TVoid, span);
	}

	/** `super.name(...)` calls the base-class body directly, bypassing virtual dispatch. */
	function typeSuperMethodCall(name:String, arguments:AstExprList, span:SourceSpan,
			scope:Scope):TypedExpression {
		var owner = session.currentContext.lexicalOwner,
			baseType:Null<AstType> = null;
		if (owner != null && session.hasClass(owner))
			baseType = session.classDecls.required(owner).base;
		if (baseType == null)
			throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
				'super.$name() requires a base class', span));
		if (scope.receiverType() == null)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'super.$name() requires an instance method', span);
		var baseInstance = session.declarations.resolve(baseType, span, session.currentContext.typeSubstitutions);
		if (session.declarations.isToleratedSupertype(baseType, baseInstance)) {
			for (index in 0...arguments.length)
				bodyTyper.typeArgument(arguments, index, scope, TDynamic);
			return new TypedExpression(TNullLiteral, TDynamic, span);
		}
		var baseName = switch baseInstance {
			case TInstance(_, value, _): value.name;
			default: null;
		};
		var methodInfo = baseName == null ? null : findMethod(baseName, name);
		if (methodInfo == null && hasToleratedSupertypeAncestor(baseInstance)) {
			for (index in 0...arguments.length)
				bodyTyper.typeArgument(arguments, index, scope, TDynamic);
			return new TypedExpression(TNullLiteral, TDynamic, span);
		}
		if (methodInfo == null || methodInfo.isStatic)
			throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
				'Base class has no instance method "$name"', span));
		var methodKey = methodInfo.qualifiedName,
			method = methodInfo.signature;
		// No class replaces an intrinsic instance method (`Span.get`), so the base's is this object's: expand it on `this`.
		if (IntrinsicMembers.isMember(methodKey, method))
			return typeIntrinsicMember(methodKey, bodyTyper.implicitReceiver(span, scope), arguments, span, scope);
		if (method.isExtern == true)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'Missing body for base method "$methodKey"', span);
		if (method.isAbstract == true)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'Cannot call super.$name: "$methodKey" is abstract', span);
		MemberAccess.methodDeclared(session, methodInfo.owner, name, method, span);
		if (DynamicMethods.isDynamic(session, method, methodInfo.owner))
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'Cannot call super.$name since it\'s a dynamic method', span);
		if (BodyTyper.functionTypeParameters(method).length > 0)
			fail(DiagnosticCode.RUNTIME_SUPPORT, 'super.$name() cannot call a generic method yet', span);
		var receiver = typeThis(span, scope),
			representation = session.representation,
			methodOwnerType = projectNominal(receiver.type, methodInfo.owner),
			substitutions = representation.nominalSubstitutions(methodOwnerType),
			semanticArguments = callArguments.typeDeclaredCallArguments(arguments, method, scope, methodKey, span,
				substitutions),
			owner = methodInfo.owner;
		// The base method's body is its owner specialization's where the base is specialized for what the class's are.
		var call = representation.throughOwner(methodOwnerType, [receiver].concat(semanticArguments),
			representation.resolveMethodResult(methodOwnerType, owner, method).semantic, Calls(methodKey), span,
			(ownerType, values) -> {
				var physicalOwner = representation.representedOwner(ownerType),
					physicalArguments = representation.adaptMethodArguments(ownerType, owner, method, values.slice(1)),
					methodResult = representation.resolveMethodResult(ownerType, owner, method),
					call =
						new TypedExpression(TCall(physicalOwner == null ? methodKey : physicalOwner.name + "." + name,
						[values[0]].concat(physicalArguments)), methodResult.physical, span);
				representation.memberResultBoundary(call, methodResult, ownerType, owner, method);
			});
		return applyCallEffect(call, methodKey, scope);
	}

	/** Whether walking up the superclass chain from `baseInstance` reaches a tolerated missing supertype. */
	function hasToleratedSupertypeAncestor(baseInstance:CompilerType):Bool {
		var current = baseInstance,
			seen:Map<String, Bool> = [];
		while (true) {
			var currentName = switch current {
				case TInstance(_, value, _): value.name;
				default: null;
			};
			if (currentName == null || seen.exists(currentName) || !session.hasClass(currentName))
				return false;
			seen.set(currentName, true);
			var parent = session.classDecls.required(currentName),
				parentBase = parent.base;
			if (parentBase == null)
				return false;
			var inherited = session.representation.nominalSubstitutions(current),
				next = session.declarations.resolve(parentBase, parent.span, inherited);
			if (session.declarations.isToleratedSupertype(parentBase, next))
				return true;
			current = next;
		}
	}

	function applyCallEffect(call:TypedExpression, name:String, ?scope:Scope):TypedExpression {
		if (scope != null)
			session.invalidateCallEffects(name, scope);
		return session.isNoReturnCall(name) ? new TypedExpression(TNoReturn(call), TNever, call.span) : call;
	}

	function applyCallEffectId(callId:TypedExprId, name:String, ?scope:Scope):TypedExprId {
		if (scope != null)
			session.invalidateCallEffects(name, scope);
		var b = bodyTyper.activeBuilder;
		return session.isNoReturnCall(name) ? b.emitNoReturnId(callId, b.exprSpanAt(callId)) : callId;
	}

	/** Columnar version of `missingOn`. */
	public function missingOnId(receiverId:TypedExprId, name:String, span:SourceSpan):MissingMember {
		var b = bodyTyper.activeBuilder;
		return b.exprKindAt(receiverId) == KClassRef
			? missingStatic(b.stringAt(b.exprArg0At(receiverId)), name, span)
			: missingMember(b.exprTypeAt(receiverId), name, span);
	}

	function typeThisId(span:SourceSpan, scope:Scope):TypedExprId {
		session.immediateLambda = null;
		return bodyTyper.typeVariableExpressionId("this", span, null, scope, null);
	}

	function namedCallId(name:String, typed:Array<TypedExprId>, result:CompilerType,
			span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var mark = b.markExprs();
		for (argId in typed)
			b.pushExpr(argId);
		var argsStart = b.commitExprs(mark);
		var callId = session.isCNativeFunction(name)
			? b.emitCNativeCallIds(name, argsStart, typed.length, result, span)
			: b.emitCallIds(name, argsStart, typed.length, result, span);
		return session.isNoReturnCall(name) ? b.emitNoReturnId(callId, span) : callId;
	}

	/** Columnar version of `resolveFunctionCall`. */
	public function resolveFunctionCallId(name:String, arguments:AstExprList, span:SourceSpan,
			reference:Null<AstReference>, scope:Scope, expectedType:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder;
		name = session.staticReference(name);
		var calledMethod = session.methodInfoOf(name);
		if (calledMethod != null)
			MemberAccess.method(session, calledMethod.owner, name.substr(name.lastIndexOf(".") + 1), span);
		var signature = session.signatureOf(name),
			hasSignature = signature != null;
		if (calledMethod == null && signature != null) {
			if (signature.visibility.isInternal())
				compiler.types.InternalAccess.require(session.declarations.sourcePackages, name, signature.span, span);
		}
		if (signature != null && (signature.isDynamic == true || BodyTyper.functionTypeParameters(signature).length > 0))
			return b.encodeExpr(resolveFunctionCall(name, arguments, span, reference, scope, expectedType));
		var expectedArguments:Array<CompilerType>, result:CompilerType;
		if (signature != null) {
			expectedArguments = bodyTyper.argumentTypesOf(signature);
			result = bodyTyper.functionResultType(signature, signature.span);
		} else if (session.externals.exists(name)) {
			var external = CallArguments.requiredMapValue(session.externals, name);
			expectedArguments = external.arguments;
			result = external.result;
		} else {
			var dot = name.lastIndexOf(".");
			var leftOut = dot > 0 ? session.declarations.leftOutDeclaration(name.substr(0, dot),
				name.substr(dot + 1)) : null;
			if (leftOut != null)
				fail(DiagnosticCode.NAME_OR_MEMBER, compiler.semantic.TargetOnly.unavailable(leftOut), span);
			if (dot > 0 && isStaticOwner(name.substr(0, dot))) {
				var extension = typeNameExtensionCall(name.substr(0, dot), name.substr(dot + 1), arguments, span, scope,
					expectedType);
				if (extension != null)
					return b.encodeExpr(extension);
				throw missingStatic(name.substr(0, dot), name.substr(dot + 1), span);
			}
			if (dot > 0 && compiler.runtime.BuiltinMethods.isType(name.substr(0, dot)))
				throw missingBuiltinStatic(name.substr(0, dot), name.substr(dot + 1), span);
			throw new CompileError(Diagnostic.unresolved(DiagnosticCode.DECLARATION_OR_MODIFIER,
				UnresolvedNameKind.WantedFunction, name, span));
		}
		var traced = name == "trace" && !hasSignature;
		var printed = (name == "print" || name == "println") && !hasSignature;
		if (traced || printed)
			return b.encodeExpr(resolveFunctionCall(name, arguments, span, reference, scope, expectedType));
		if (!hasSignature && arguments.length != expectedArguments.length)
			fail(DiagnosticCode.CALL_FORM,
				'Function "$name" expects ${expectedArguments.length} arguments, got ${arguments.length}',
				span);
		var typed = signature != null
			? callArguments.typeDeclaredCallArgumentsId(arguments, signature, scope, name, span)
			: callArguments.typeCallArgumentsId(arguments, expectedArguments, scope, name, span);
		session.invalidateCallEffects(name, scope);
		return namedCallId(name, typed, result, span);
	}

	/** Columnar version of `resolveImplicitMethodCall`; returns `TypedExprId.NONE` when not an implicit method call. */
	public function resolveImplicitMethodCallId(name:String, arguments:AstExprList, span:SourceSpan,
			reference:Null<AstReference>, scope:Scope, expectedType:Null<CompilerType>):TypedExprId {
		var owner = session.currentContext.lexicalOwner;
		if (name.indexOf(".") >= 0 || owner == null)
			return TypedExprId.NONE;
		var b = bodyTyper.activeBuilder;
		var abstractDeclaration = session.declarations.abstracts.get(owner),
			receiverType = scope.receiverType();
		if (abstractDeclaration != null && receiverType != null)
			for (candidate in abstractDeclaration.methods)
				if (candidate.name == name && !candidate.isStatic && candidate.name != "new")
					return abstracts.typeAbstractMethodCallId(session.representation
						.boundaryCastId(b, typeThisId(span, scope), receiverType), name, arguments, span, scope);
		var enumMethod = enums.declaredEnumMethod(owner, name);
		if (enumMethod != null && enumMethod.isStatic)
			return b.encodeExpr(enums.typeEnumStaticCall(owner, enumMethod, arguments, span, scope, expectedType));
		if (enumMethod != null && scope.receiverType() != null)
			return typeMethodCallId(typeThisId(span, scope), name, arguments, span, scope, expectedType);
		var methodInfo = scope.receiverType() == null
			? MemberAccess.ownMethodInfo(session, owner, name)
			: findMethod(owner, name);
		if (methodInfo == null)
			return TypedExprId.NONE;
		var methodKey = methodInfo.qualifiedName,
			method = methodInfo.signature;
		MemberAccess.methodDeclared(session, methodInfo.owner, name, method, span);
		if (IntrinsicMembers.isMember(methodKey, method))
			return b.encodeExpr(typeIntrinsicMember(methodKey, bodyTyper.implicitReceiver(span, scope), arguments,
				span, scope));
		if (DynamicMethods.isDynamic(session, method, methodInfo.owner)) {
			if (methodInfo.isStatic)
				return b.encodeExpr(resolveFunctionCall(methodKey, arguments, span, reference, scope, expectedType));
			return typeMethodCallId(bodyTyper.implicitReceiverId(span, scope), name, arguments, span, scope,
				expectedType);
		}
		if (BodyTyper.functionTypeParameters(method).length > 0) {
			var res = resolveImplicitMethodCall(name, arguments, span, reference, scope, expectedType);
			return res == null ? TypedExprId.NONE : b.encodeExpr(res);
		}
		if (methodInfo.isStatic) {
			var typed = callArguments.typeDeclaredCallArgumentsId(arguments, method, scope, methodKey, span);
			var mark = b.markExprs();
			for (argId in typed)
				b.pushExpr(argId);
			var argsStart = b.commitExprs(mark);
			var callId = b.emitCallIds(methodKey, argsStart, typed.length,
				bodyTyper.functionResultType(method, method.span), span);
			return applyCallEffectId(callId, methodKey, scope);
		}
		if (scope.receiverType() == null)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'Instance method "$methodKey" requires an object', span);
		var receiverId = typeThisId(span, scope),
			methodOwnerType = projectNominal(b.exprTypeAt(receiverId), methodInfo.owner),
			substitutions = session.representation.nominalSubstitutions(methodOwnerType),
			semanticArgIds = callArguments.typeDeclaredCallArgumentsId(arguments, method, scope, methodKey, span,
				substitutions, method.isExtern != true);
		return applyCallEffectId(methodCallId(receiverId, methodOwnerType, methodInfo.owner, methodKey, method,
			semanticArgIds, method.isExtern != true, span), methodKey, scope);
	}

	/** Columnar version of `typeSuperCall`. */
	public function typeSuperCallId(arguments:AstExprList, span:SourceSpan, scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var owner = session.currentContext.lexicalOwner,
			baseType:Null<AstType> = null;
		if (owner != null && session.hasClass(owner))
			baseType = session.classDecls.required(owner).base;
		if (baseType == null)
			throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
				"super() requires a base-class constructor", span));
		var baseInstance = session.declarations.resolve(baseType, span, session.currentContext.typeSubstitutions);
		if (session.declarations.isToleratedSupertype(baseType, baseInstance)) {
			for (index in 0...arguments.length)
				bodyTyper.typeArgumentId(arguments, index, scope, TDynamic);
			return b.emitNullLiteral(TVoid, span);
		}
		if (session.representation.dependsOnRepresentation(baseInstance))
			return b.encodeExpr(typeSuperCall(arguments, span, scope));
		var resolvedBase = switch baseInstance {
			case TInstance(_, name, _): name;
			default: DeclarationId.of("");
		},
			substitutions = session.representation.nominalSubstitutions(baseInstance),
			constructorName = resolvedBase.name + ".new",
			method = session.signatureOf(constructorName),
			hasConstructor = method != null,
			expected = hasConstructor ? null : PlatformAbi.constructorArguments(resolvedBase.name),
			resolvedExpected:Array<CompilerType> = [];
		if (expected != null)
			resolvedExpected = expected;
		if (!hasConstructor && arguments.length != resolvedExpected.length)
			fail(DiagnosticCode.CALL_FORM,
				'Constructor "$resolvedBase" expects ${resolvedExpected.length} arguments, got ${arguments.length}',
				span);
		if (method != null)
			MemberAccess.methodDeclared(session, resolvedBase.name, "new", method, span);
		var semanticArgIds = method != null
			? callArguments.typeDeclaredCallArgumentsId(arguments, method, scope, constructorName, span, substitutions)
			: callArguments.typeCallArgumentsId(arguments, resolvedExpected, scope, constructorName, span),
			physicalArgIds = session.representation.adaptConstructorArgumentsId(b, baseInstance, resolvedBase.name,
				method, semanticArgIds);
		var mark = b.markExprs();
		for (argId in physicalArgIds)
			b.pushExpr(argId);
		var argsStart = b.commitExprs(mark);
		return b.emitSuperCallIds(resolvedBase.name, argsStart, physicalArgIds.length, span);
	}

	/** Columnar version of `typeSuperMethodCall`. */
	function typeSuperMethodCallId(name:String, arguments:AstExprList, span:SourceSpan,
			scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var owner = session.currentContext.lexicalOwner,
			baseType:Null<AstType> = null;
		if (owner != null && session.hasClass(owner))
			baseType = session.classDecls.required(owner).base;
		if (baseType == null)
			throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
				'super.$name() requires a base class', span));
		if (scope.receiverType() == null)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'super.$name() requires an instance method', span);
		var baseInstance = session.declarations.resolve(baseType, span, session.currentContext.typeSubstitutions);
		if (session.declarations.isToleratedSupertype(baseType, baseInstance)) {
			for (index in 0...arguments.length)
				bodyTyper.typeArgumentId(arguments, index, scope, TDynamic);
			return b.emitNullLiteral(TDynamic, span);
		}
		var baseName = switch baseInstance {
			case TInstance(_, value, _): value.name;
			default: null;
		};
		var methodInfo = baseName == null ? null : findMethod(baseName, name);
		if (methodInfo == null && hasToleratedSupertypeAncestor(baseInstance)) {
			for (index in 0...arguments.length)
				bodyTyper.typeArgumentId(arguments, index, scope, TDynamic);
			return b.emitNullLiteral(TDynamic, span);
		}
		if (methodInfo == null || methodInfo.isStatic)
			throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
				'Base class has no instance method "$name"', span));
		var methodKey = methodInfo.qualifiedName,
			method = methodInfo.signature;
		if (IntrinsicMembers.isMember(methodKey, method))
			return b.encodeExpr(typeIntrinsicMember(methodKey, bodyTyper.implicitReceiver(span, scope), arguments,
				span, scope));
		if (method.isExtern == true)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'Missing body for base method "$methodKey"', span);
		if (method.isAbstract == true)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'Cannot call super.$name: "$methodKey" is abstract', span);
		MemberAccess.methodDeclared(session, methodInfo.owner, name, method, span);
		if (DynamicMethods.isDynamic(session, method, methodInfo.owner))
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'Cannot call super.$name since it\'s a dynamic method', span);
		if (BodyTyper.functionTypeParameters(method).length > 0)
			fail(DiagnosticCode.RUNTIME_SUPPORT, 'super.$name() cannot call a generic method yet', span);
		var receiverId = typeThisId(span, scope),
			representation = session.representation,
			methodOwnerType = projectNominal(b.exprTypeAt(receiverId), methodInfo.owner);
		if (representation.dependsOnRepresentation(methodOwnerType))
			return b.encodeExpr(typeSuperMethodCall(name, arguments, span, scope));
		var substitutions = representation.nominalSubstitutions(methodOwnerType),
			semanticArgIds = callArguments.typeDeclaredCallArgumentsId(arguments, method, scope, methodKey, span,
				substitutions),
			methodOwner = methodInfo.owner,
			physicalOwner = representation.representedOwner(methodOwnerType),
			physicalArgIds = representation.adaptMethodArgumentsId(b, methodOwnerType, methodOwner, method,
				semanticArgIds),
			methodResult = representation.resolveMethodResult(methodOwnerType, methodOwner, method);
		var mark = b.markExprs();
		b.pushExpr(receiverId);
		for (argId in physicalArgIds)
			b.pushExpr(argId);
		var argsStart = b.commitExprs(mark);
		var callId = b.emitCallIds(physicalOwner == null ? methodKey : physicalOwner.name + "." + name, argsStart,
			1 + physicalArgIds.length, methodResult.physical, span);
		callId = representation.memberResultBoundaryId(b, callId, methodResult, methodOwnerType, methodOwner, method);
		return applyCallEffectId(callId, methodKey, scope);
	}

	/** Columnar version of `typeNamedCall`. */
	public function typeNamedCallId(name:String, arguments:AstExprList, span:SourceSpan,
			reference:Null<AstReference>, scope:Scope, expectedType:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var lastDot = name.lastIndexOf("."),
			qualifier = lastDot < 0 ? "" : name.substring(0, lastDot),
			member = lastDot < 0 ? name : name.substring(lastDot + 1),
			qualifierAbstract = lastDot > 0 ? session.enumAbstractName(qualifier) : null;
		if (qualifierAbstract != null) {
			var declaration = session.enumAbstractDecls.get(qualifierAbstract);
			if (declaration != null && !AbstractCalls.declaresMethod(declaration, member, true)
				&& FlagsGenerator.conforms(session, declaration) && FlagsGenerator.isMember(member, true)) {
				var info = FlagsGenerator.signature(qualifierAbstract, member,
					FlagsGenerator.storage(bodyTyper, declaration)),
					typed = callArguments.typeCallArgumentsId(arguments, info.arguments, scope, name, span);
				var mark = b.markExprs();
				for (argId in typed)
					b.pushExpr(argId);
				var argsStart = b.commitExprs(mark);
				return b.emitCallIds(FlagsGenerator.request(session, qualifierAbstract, member, span), argsStart,
					typed.length, info.result, span);
			}
		}
		if (qualifierAbstract != null && member == "fromRaw") {
			var declaration = session.enumAbstractDecls.get(qualifierAbstract);
			if (declaration != null && !AbstractCalls.declaresMethod(declaration, "fromRaw", true)
				&& RawEnumGenerator.conforms(session, declaration)) {
				if (arguments.length != 1)
					fail(DiagnosticCode.CALL_FORM, "fromRaw expects one argument", span);
				var raw = bodyTyper.lowerType(declaration.underlying, declaration.span),
					argId = bodyTyper.coerceId(bodyTyper.typeArgumentId(arguments, 0, scope, raw), raw,
						"fromRaw argument");
				var mark = b.markExprs();
				b.pushExpr(argId);
				var argsStart = b.commitExprs(mark);
				return b.emitCallIds(RawEnumGenerator.request(session, qualifierAbstract, "fromRaw", span), argsStart,
					1, TNullable(TAbstract(DeclarationId.of(qualifierAbstract), [], raw)), span);
			}
		}
		if (StringTools.startsWith(name, "super.") && name.indexOf(".", 6) < 0)
			return typeSuperMethodCallId(name.substring(6), arguments, span, scope);
		var sourceName = AstReference.bareName(reference);
		if (sourceName != null && sourceName.indexOf(".") < 0 && sourceName != name) {
			var fieldCall = functionValues.typeImplicitFunctionFieldCall(sourceName, arguments, span, reference,
				scope);
			if (fieldCall != null)
				return b.encodeExpr(fieldCall);
			var methodCallId = resolveImplicitMethodCallId(sourceName, arguments, span, reference, scope, expectedType);
			if (methodCallId != TypedExprId.NONE)
				return methodCallId;
		}
		var calleeLocal = bodyTyper.localAt(Variable(name, span, reference), scope);
		if (calleeLocal != null)
			return b.encodeExpr(typeNamedCall(name, arguments, span, reference, scope, expectedType));
		if (name.indexOf(".") < 0) {
			var fieldCall = functionValues.typeImplicitFunctionFieldCall(name, arguments, span, reference, scope);
			if (fieldCall != null)
				return b.encodeExpr(fieldCall);
			var methodCallId = resolveImplicitMethodCallId(name, arguments, span, reference, scope, expectedType);
			if (methodCallId != TypedExprId.NONE)
				return methodCallId;
		}
		var receiverId:TypedExprId = TypedExprId.NONE,
			methodName:Null<String> = null;
		if (lastDot >= 0) {
			methodName = member;
			if (!session.hasSignature(name)) {
				var source = reference == null || reference.written == null ? name : reference.written,
					firstDot = source.indexOf("."),
					path = name,
					firstMember = 1;
				var initialReceiverName = firstDot < 0 ? source : source == name
					&& firstDot == lastDot ? qualifier : source.substring(0, firstDot);
				receiverId = bodyTyper.resolveReceiverId(initialReceiverName, span, reference, scope);
				if (receiverId != TypedExprId.NONE && b.exprKindAt(receiverId) == KClassRef)
					receiverId = TypedExprId.NONE;
				if (receiverId != TypedExprId.NONE)
					path = source;
				var prefixLength = dots(name), cut = lastDot;
				while (receiverId == TypedExprId.NONE && prefixLength >= 1) {
					var prefix = cut == lastDot ? qualifier : name.substring(0, cut);
					if (session.declarations.isPlaceholderAlias(prefix)) {
						receiverId = b.emitNullLiteral(TDynamic, BodyTyper.referencePrefixSpan(prefix, span));
						firstMember = prefixLength;
					} else {
						var referenced = typeReference(prefix);
						if (referenced != null) {
							receiverId = b.emitClassRef(referenced,
								CompilerTypes.classValue(DeclarationId.of(referenced)), span);
							firstMember = prefixLength;
						}
					}
					prefixLength--;
					cut = name.lastIndexOf(".", cut - 1);
				}
				if (receiverId != TypedExprId.NONE && firstMember < dots(path)) {
					var currentId = receiverId;
					var parts = splitPath(path);
					for (index in firstMember...parts.length - 1) {
						var memberSpan = BodyTyper.referencePrefixSpan(parts.slice(0, index + 1).join("."), span);
						var nextId = bodyTyper.typedMemberWithFlowId(currentId, parts[index], memberSpan, scope);
						currentId = nextId != TypedExprId.NONE ? nextId : b.encodeExpr(bodyTyper.typedMemberWithFlow(
							b.decodeExpr(currentId), parts[index], memberSpan, scope));
					}
					receiverId = currentId;
				}
			}
		}
		var declaredReceiverId = receiverId;
		if (receiverId != TypedExprId.NONE)
			receiverId = bodyTyper.methodReceiverId(receiverId);
		var expectedEnumName = EnumCalls.enumName(expectedType);
		var enumCase = expectedEnumName != null && reference != null
			&& reference.isBare ? enums.enumCaseInfoOf(expectedEnumName, member) : null;
		if (enumCase == null) {
			enumCase = lastDot < 0 ? null : enums.enumCaseInfoOf(qualifier, member);
			if (enumCase == null && expectedEnumName != null && name.indexOf(".") < 0)
				enumCase = enums.enumCaseInfoOf(expectedEnumName, name);
			if (enumCase == null && name.indexOf(".") < 0)
				enumCase = enums.uniqueEnumCaseInfo(name, arguments.length, span);
		}
		if (enumCase != null)
			return b.encodeExpr(enums.typeEnumConstructor(name, arguments, expectedType, enumCase, span, scope));
		if (receiverId != TypedExprId.NONE && methodName != null) {
			var resolvedMethodName:String = methodName;
			if (resolvedMethodName == "match" && arguments.length == 1
				&& b.exprTypeAt(receiverId).match(TInstance(NominalKind.Enum, _, _)))
				return b.encodeExpr(enums.typeEnumMatch(Variable(qualifier, span, reference), arguments.syntax(0),
					span, scope));
			return typeMethodCallId(receiverId, resolvedMethodName, arguments, span, scope, expectedType, false, false,
				declaredReceiverId == receiverId ? TypedExprId.NONE : declaredReceiverId);
		}
		if (methodName != null && !session.hasSignature(name)) {
			var resolvedMethodName:String = methodName;
			var prefix = qualifier,
				constructor = enums.enumCaseInfo(prefix);
			if (constructor == null && prefix.indexOf(".") < 0)
				constructor = enums.uniqueEnumCaseInfo(prefix, 0, span);
			if (constructor != null && constructor.params.length == 0) {
				var value = enums.typeEnumConstructor(prefix, AstExprList.empty(), null, constructor, span, scope);
				if (enums.isEnumMatch(value, resolvedMethodName, arguments))
					return b.encodeExpr(enums.typeEnumMatch(Variable(prefix, span, reference), arguments.syntax(0),
						span, scope));
				return typeMethodCallId(b.encodeExpr(value), resolvedMethodName, arguments, span, scope, expectedType,
					false, false);
			}
			var abstractValue = bodyTyper.enumAbstractValueReference(prefix,
				BodyTyper.referencePrefixSpan(prefix, span));
			if (abstractValue != null)
				return typeMethodCallId(b.encodeExpr(abstractValue), resolvedMethodName, arguments, span, scope,
					expectedType, false, false);
		}
		if (lastDot > 0) {
			var enumOwner = enums.enumTypeNamed(qualifier);
			if (enumOwner != null) {
				var enumMethod = enums.declaredEnumMethod(enumOwner, member);
				if (enumMethod != null && enumMethod.isStatic)
					return b.encodeExpr(enums.typeEnumStaticCall(enumOwner, enumMethod, arguments, span, scope,
						expectedType));
			}
		}
		var method = session.signatureOf(name);
		if (method != null && method.isStatic) {
			var generated = builtinFunctions.typeWireCall(name, method, arguments, span, scope, expectedType);
			if (generated != null)
				return b.encodeExpr(generated);
		}
		return resolveFunctionCallId(name, arguments, span, reference, scope, expectedType);
	}

	public function projectNominal(type:CompilerType, target:String):CompilerType {
		var projected = session.declarations.inheritance.project(type, target);
		return projected == null ? type : projected;
	}

	static function isArray(type:CompilerType):Bool
		return switch type {
			case TArray(_): true;
			default: false;
		};

	static function isIterator(type:CompilerType):Bool
		return switch type {
			case TIterator(_): true;
			default: false;
		};

	static function isMap(type:CompilerType):Bool
		return switch type {
			case TMap(_, _): true;
			default: false;
		};

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}
