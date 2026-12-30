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
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedExprKind;
import compiler.types.CompilerTypes;
import compiler.types.analysis.FlowAnalysis;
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
	 * `receiverId.name(arguments)`: a member of the receiver's type, else a static extension (`StaticExtensions`), tried only once
	 * the type has no member `name`, as in Haxe. `declaredReceiverId` is the receiver as written when its type is nullable
	 * (`receiverId` is then its value): an extension whose first argument accepts null is passed it, null included.
	 */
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
				var extId = typeNameExtensionCallId(owner, name, arguments, span, scope, expectedType);
				if (extId == TypedExprId.NONE)
					throw missing;
				return extId;
			}
			if (name == "with") {
				var copiedId = constructions.typeStructWithId(receiverId, arguments, span, scope);
				if (copiedId != TypedExprId.NONE)
					return copiedId;
			}
			var extId = typeStaticExtensionCallId(declaredReceiverId == TypedExprId.NONE
				? receiverId : declaredReceiverId,
				receiverId, name, arguments, span, scope, expectedType);
			if (extId != TypedExprId.NONE)
				return extId;
			if (declaredReceiverId == TypedExprId.NONE)
				throw missing;
			throw missingMember(b.exprTypeAt(declaredReceiverId), name, span);
		}
	}

	function tryDimensionalMathSqrtId(arguments:AstExprList, scope:Scope, expectedType:Null<CompilerType>,
			span:SourceSpan):TypedExprId {
		var mark = session.checkpoint();
		var b = bodyTyper.activeBuilder;
		var argId = bodyTyper.typeArgumentId(arguments, 0, scope, null);
		if (session.declarations.dimensionOfType(b.exprTypeAt(argId)) != null)
			return DimensionalOps.typeSqrtId(session, bodyTyper, argId, expectedType, span);
		session.rewind(mark);
		return TypedExprId.NONE;
	}

	/** Columnar version of `typeStaticExtensionCall`; returns `TypedExprId.NONE` when none applies. */
	function typeStaticExtensionCallId(declaredId:TypedExprId, receiverId:TypedExprId, name:String,
			arguments:AstExprList, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var extension = staticExtensions.find(b.exprTypeAt(declaredId), name, span);
		if (extension == null && declaredId != receiverId)
			extension = staticExtensions.find(b.exprTypeAt(receiverId), name, span);
		if (extension == null) {
			var views = b.exprViewsAt(receiverId);
			if (views != null)
				for (view in views)
					if (staticExtensions.find(view, name, span) != null) {
						var viewId = FlowAnalysis.viewId(b, receiverId, view);
						return typeStaticExtensionCallId(viewId, viewId, name, arguments, span, scope, expectedType);
					}
			return TypedExprId.NONE;
		}
		var fn = extension.fn, key = extension.key;
		if (extension.owner.kind != ModuleFunctions)
			MemberAccess.method(session, extension.owner.name, name, span);
		if (arguments.length + 1 > fn.arguments.length
			&& !RestArguments.isRest(fn.arguments[fn.arguments.length - 1].type))
			fail(DiagnosticCode.CALL_FORM,
				'Function "$key" expects ${fn.arguments.length - 1} arguments, got ${arguments.length}',
				CallArguments.aritySpan(arguments, fn.arguments.length - 1, span));
		var parameters = BodyTyper.functionTypeParameters(fn);
		if (parameters.length > 0) {
			var firstId = receiverForId(declaredId, receiverId, null),
				preset:Map<String, CompilerType> = [];
			// A Void expectation is a statement whose result is discarded, not a result of type Void.
			var written = callArguments.bindReceiverCallTypeArguments(fn, parameters, preset, span);
			if (!written && expectedType != null
				&& !TypeRelations.equals(expectedType, TVoid))
				genericInstantiation.inferTypeParameters(fn.result, expectedType, parameters, preset, span);
			var prepared = callArguments.typeGenericCallArgumentsId(fn, arguments, scope, span, [firstId], preset,
				written);
			var info = session.methodInfoOf(key);
			return genericInstantiation.specializeId(key, fn, prepared.argumentIds, span, scope,
				info == null ? null : info.owner, true, prepared.substitutions);
		}
		var firstId = receiverForId(declaredId, receiverId, bodyTyper.argumentTypesOf(fn, [])[0]),
			typed = callArguments.typeDeclaredCallArgumentsId(arguments, fn, scope, key, span, null, false, firstId);
		var argsStart = b.commitExprIds(typed);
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
		var module = PlatformAbi.sourceModule(method.nativeName);
		if (module != null)
			session.runtimeDependencyTracker.record(session.currentContext.name, module);
		// A method written in Haxe is typed against its declaration once its module is loaded, which gives it optional arguments.
		var declared = module == null ? null : session.signatureOf(method.nativeName);
		var argIds = declared == null
			? [receiverId].concat(callArguments.typeCallArgumentsId(arguments, method.arguments, scope, name, span))
			: callArguments.typeDeclaredCallArgumentsId(arguments, declared, scope, method.nativeName, span, null,
			false, receiverId);
		return platformCallId(method, argIds, span);
	}

	/** A call of the method `name` of the platform type `receiverId` is of, with `argumentIds` already typed for it. */
	public function typedPlatformMethodCallId(receiverId:TypedExprId, name:String, argumentIds:Array<TypedExprId>,
			span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder,
			recvType = b.exprTypeAt(receiverId),
			method = PlatformAbi.method(recvType, name);
		if (method == null)
			throw new InternalError('No platform method "$name" on $recvType');
		var module = PlatformAbi.sourceModule(method.nativeName);
		if (module != null)
			session.runtimeDependencyTracker.record(session.currentContext.name, module);
		return platformCallId(method, [receiverId].concat(argumentIds), span);
	}

	/** The call of a platform method's function with `argIds`, the receiver and the arguments, checking a write's range. */
	function platformCallId(method:{arguments:Array<CompilerType>, result:CompilerType, nativeName:String},
			argIds:Array<TypedExprId>, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		if (!PlatformAbi.signalsOutsideBounds(method.nativeName))
			return b.emitCallIds(method.nativeName, b.commitExprIds(argIds), argIds.length, method.result, span);
		// The check stays at the call site, so a write inside the bytes calls no Haxe function.
		var module = PlatformAbi.sourceModule(StdlibNames.BYTES_OUTSIDE_BOUNDS);
		if (module != null)
			session.runtimeDependencyTracker.record(session.currentContext.name, module);
		var storedId = b.emitCallIds(method.nativeName, b.commitExprIds(argIds), argIds.length, CompilerType.TBool,
			span),
			outsideId = b.emitCallIds(StdlibNames.BYTES_OUTSIDE_BOUNDS, 0, 0, CompilerType.TVoid, span);
		var thenMark = b.markStmts();
		b.pushStmt(b.emitExpressionStmtId(outsideId, span));
		var thenStart = b.commitStmts(thenMark);
		var blockMark = b.markStmts();
		b.pushStmt(b.emitIfId(b.emitUnary(KNot, storedId, CompilerType.TBool, span), thenStart, 1, 0, 0, span));
		return b.emitBlockSince(blockMark, b.emitVoidLiteral(CompilerType.TVoid, span), method.result, span);
	}

	function typeMemberCallId(receiverId:TypedExprId, name:String, arguments:AstExprList,
			span:SourceSpan, scope:Scope, expectedType:Null<CompilerType>, platformFirst:Bool,
			contextualGenericArguments:Bool):TypedExprId {
		var b = bodyTyper.activeBuilder;
		receiverId = TypeParameterMembers.viewId(session, bodyTyper, b, receiverId, name);
		var recvType = b.exprTypeAt(receiverId),
			isClassRef = b.exprKindAt(receiverId) == KClassRef;
		if (recvType.match(TTypeParameter(_, _))) {
			var synthesized = TypeParameterMembers.synthesizedMemberOfType(session, recvType, name);
			if (synthesized != null && name == "rawValue")
				fail(DiagnosticCode.CALL_FORM, 'rawValue is a property: read it as `value.rawValue`', span);
			if (synthesized != null) {
				if (arguments.length != synthesized.arguments.length)
					fail(DiagnosticCode.CALL_FORM,
						'$name expects ${synthesized.arguments.length} arguments, got ${arguments.length}',
						CallArguments.aritySpan(arguments, synthesized.arguments.length, span));
				callArguments.typeCallArgumentsId(arguments, synthesized.arguments, scope, name, span);
				return b.emitCastId(receiverId, synthesized.result, span);
			}
			var updatedId = TypeParameterMembers.receiverId(session, bodyTyper, b, receiverId, name, span);
			if (updatedId != receiverId) {
				receiverId = updatedId;
				recvType = b.exprTypeAt(receiverId);
				isClassRef = b.exprKindAt(receiverId) == KClassRef;
			}
		}
		var maybeDynamic = if (isClassRef)
			DynamicMethods.declaration(session,
			compiler.semantic.TypeStatics.displayOwner(b.stringAt(b.exprArg0At(receiverId))), name, true) != null
			else switch recvType {
				case TInstance(NominalKind.Class, owner, _), TInstance(NominalKind.Interface, owner, _):
					DynamicMethods.declarationById(session, owner, name, false) != null;
				default: false;
			};
		if (maybeDynamic) {
			var dynamicMethod = DynamicMethods.resolveId(session, b, receiverId, name, span);
			if (dynamicMethod != null) {
				var calleeId = session.representation.boundaryCastId(b, dynamicMethod.storageId, dynamicMethod.type,
					recvType);
				return functionValues.callDynamicMethodId(calleeId, name, arguments, span, scope, dynamicMethod.method,
					expectedType, dynamicMethod.substitutions);
			}
		}
		if (recvType.match(TKeyPath(_, _, _))) {
			var pathCallId = KeyPathOperations.callId(session, receiverId, name, arguments, span, scope, bodyTyper);
			if (pathCallId != TypedExprId.NONE)
				return pathCallId;
		}
		if (RawMemoryCalls.isRawPointerType(recvType)) {
			var rawPointerCallId = rawMemory.typeRawPointerMethodId(receiverId, name, arguments, span, scope,
				expectedType);
			if (rawPointerCallId != TypedExprId.NONE)
				return rawPointerCallId;
		}
		var bytesStructId = bytesStructs.typeMethodCallId(receiverId, name, arguments, span, scope, expectedType);
		if (bytesStructId != TypedExprId.NONE)
			return bytesStructId;
		// An abstract's own method comes before one of the platform type under it.
		var platformMethod = declaredByAbstract(recvType, name) ? null : PlatformAbi.method(recvType, name);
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
		if (isClassRef && name == "sqrt" && arguments.length == 1) {
			var owner = b.stringAt(b.exprArg0At(receiverId));
			if (owner == "Math" || owner == "std.Math") {
				var dimSqrtId = tryDimensionalMathSqrtId(arguments, scope, expectedType, span);
				if (dimSqrtId != TypedExprId.NONE)
					return dimSqrtId;
			}
		}
		if (!isClassRef && name == "sqrt" && arguments.length == 0) {
			switch compiler.types.Monomorphs.follow(recvType) {
				case TQuantity(_):
					return DimensionalOps.typeSqrtId(session, bodyTyper, receiverId, expectedType, span);
				case TAbstract(id, args, TFloat) if (args.length == 0
					&& session.declarations.dimensionOfAbstract(id.name) != null):
					var decl = session.declarations.abstractDeclarationById(id.symbol);
					if (decl == null || !AbstractCalls.declaresMethod(decl, "sqrt", false))
						return DimensionalOps.typeSqrtId(session, bodyTyper, receiverId, expectedType, span);
				default:
			}
		}
		if (!isClassRef && recvType.match(TAbstract(_, _, _))) {
			var abstractCallId = abstracts.typeAbstractMethodCallId(receiverId, name, arguments, span, scope);
			if (abstractCallId != TypedExprId.NONE)
				return abstractCallId;
		}
		if (bodyTyper.findFieldType(recvType, name) != null) {
			var fieldCallId = functionValues.typeFunctionFieldCallId(receiverId, name, arguments, span, scope);
			if (fieldCallId != TypedExprId.NONE)
				return fieldCallId;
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

	/** Whether `type` is an abstract that declares an instance method `name`. */
	function declaredByAbstract(type:CompilerType, name:String):Bool
		return switch type {
			case TAbstract(owner, _, _):
				var declaration = session.declarations.abstractDeclarationById(owner.symbol);
				declaration != null && AbstractCalls.declaresMethod(declaration, name, false);
			default: false;
		};

	function resolveDynamicMethodCallId(receiverId:TypedExprId, name:String, arguments:AstExprList,
			span:SourceSpan, scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder;
		session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.DYNAMIC_ACCESS);
		var calleeId = b.emitCallIds(StdlibNames.DYNAMIC_ACCESS_FIELD,
			b.commitExprIds([receiverId, b.emitStringLiteral(name, TString, span)]), 2, TDynamic, span),
			typedArgIds = [
				for (index in 0...arguments.length)
					bodyTyper.coerceId(bodyTyper.typeArgumentId(arguments, index, scope, TDynamic), TDynamic,
					'argument to dynamic method "$name"')
			];
		session.invalidateUnknownCall(scope);
		return b.emitClosureCallIds(calleeId, b.commitExprIds(typedArgIds), typedArgIds.length, TDynamic, span);
	}

	function resolveInstanceMethodId(receiverId:TypedExprId, name:String, arguments:AstExprList,
			span:SourceSpan, scope:Scope, expectedType:Null<CompilerType>,
			contextualGenericArguments:Bool = true):TypedExprId {
		var b = bodyTyper.activeBuilder,
			recvType = b.exprTypeAt(receiverId);
		if (TypeRelations.equals(recvType, TDynamic)) {
			// A Dynamic value takes an extension whose first argument is Dynamic before its field is looked up at run time.
			var extId = typeStaticExtensionCallId(receiverId, receiverId, name, arguments, span, scope, expectedType);
			return extId != TypedExprId.NONE ? extId : resolveDynamicMethodCallId(receiverId, name, arguments, span,
				scope);
		}
		var enumMethod = EnumConformanceMethods.method(session, recvType, name);
		if (enumMethod != null) {
			switch recvType {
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
				var otherId = bodyTyper.coerceId(bodyTyper.typeArgumentId(arguments, 0, scope, recvType), recvType,
					"enum equality operand");
				session.invalidateUnknownCall(scope);
				var helper = EnumEqualityGenerator.requestName(session, recvType, span);
				return b.emitCallIds(helper, b.commitExprIds([receiverId, otherId]), 2, TBool, span);
			}
			if (name == "hash") {
				if (arguments.length != 0)
					fail(DiagnosticCode.CALL_FORM, 'Method "hash" expects 0 arguments, got ${arguments.length}',
						CallArguments.aritySpan(arguments, 0, span));
				session.invalidateUnknownCall(scope);
				var helper = HashGenerator.requestName(session, recvType, span);
				return b.emitCallIds(helper, b.commitExprIds([receiverId]), 1, TInt, span);
			}
			var substitutions:Map<String, CompilerType> = [];
			switch recvType {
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
			return enums.typeEnumMethodCallId(recvType, enumMethod, receiverId, arguments, substitutions, name, span,
				scope, expectedType);
		}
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
			var generatedId = builtinFunctions.typeWireCallId(methodKey, method, arguments, span, scope, expectedType);
			if (generatedId != TypedExprId.NONE)
				return generatedId;
			var parameters = BodyTyper.functionTypeParameters(method);
			if (parameters.length > 0) {
				var preset:Map<String, CompilerType> = [],
					written = callArguments.bindTypeArguments(method.name, parameters, preset, span),
					prepared = callArguments.typeGenericCallArgumentsId(method, arguments, scope, span, null, preset,
						written);
				return genericInstantiation.specializeId(methodKey, method, prepared.argumentIds, span, scope,
					methodInfo.owner, true, prepared.substitutions);
			}
			var typed = callArguments.typeDeclaredCallArgumentsId(arguments, method, scope, methodKey, span);
			var argsStart = b.commitExprIds(typed);
			var callId = b.emitCallIds(methodKey, argsStart, typed.length,
				bodyTyper.functionResultType(method, method.span), span);
			return applyCallEffectId(callId, methodKey, scope);
		}
		if (classReference && (methodInfo == null || !methodInfo.isStatic)) {
			var field = bodyTyper.findStaticFieldNullable(className, name);
			if (field != null) {
				var qualified = field.owner + "." + name;
				return functionValues.typeClosureCallExprId(Variable(qualified, span), arguments, span, scope,
					qualified);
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
			return typeIntrinsicMemberId(methodKey, receiverId, arguments, span, scope);
		if (session.relations.isValueClass(recvType) && !session.isPureCall(methodKey)
			&& !session.isReadOnlyReceiver(methodKey))
			ValuePlaceRules.requireWritableId(session, b, receiverId, span);
		if (BodyTyper.functionTypeParameters(method).length > 0) {
			var preset = CallArguments.copyMap(substitutions),
				parameters = BodyTyper.functionTypeParameters(method);
			// A Void expectation is a statement whose result is discarded, not a result of type Void.
			var written = callArguments.bindTypeArguments(method.name, parameters, preset, span);
			if (!written && expectedType != null
				&& !TypeRelations.equals(expectedType, TVoid))
				genericInstantiation.inferTypeParameters(method.result, expectedType, parameters, preset, span);
			var prepared = callArguments.typeGenericCallArgumentsId(method, arguments, scope, span, null, preset,
				written);
			return genericInstantiation.specializeId(methodKey, method, prepared.argumentIds, span, scope,
				methodInfo.owner, false, prepared.substitutions, receiverId);
		}
		var semanticArgIds = callArguments.typeDeclaredCallArgumentsId(arguments, method, scope, methodKey, span,
			substitutions, method.isExtern != true),
			castCallId = methodCallId(receiverId, methodOwnerType, methodInfo.owner, methodKey, method,
				semanticArgIds, method.isExtern != true, span);
		if (scope != null)
			session.invalidateCallEffects(methodKey, scope);
		return session.isNoReturnCall(methodKey) ? b.emitNoReturnId(castCallId, b.exprSpanAt(castCallId)) : castCallId;
	}

	/** The call of the intrinsic instance method `member` on `receiverId`, expanded. */
	function typeIntrinsicMemberId(member:String, receiverId:TypedExprId, arguments:AstExprList,
			span:SourceSpan, scope:Scope):TypedExprId {
		if (member == StdlibNames.SPAN_GET)
			return rawMemory.typeSpanGetId(receiverId, arguments, span, scope);
		if (member == StdlibNames.RPC_SERVE || member == StdlibNames.RPC_OF) {
			// The service interface is the call's type argument: `connection.serve<Greeter>(implementation)`.
			var operation = compiler.core.QualifiedName.last(member), written:Map<String, CompilerType> = [];
			callArguments.bindTypeArguments(operation, ["Service"], written, span);
			return RpcServiceTyping.typeCallId(session, bodyTyper, receiverId, member, operation,
				written.get("Service"), arguments, span, scope);
		}
		throw new InternalError('Intrinsic method "$member" has no expansion');
	}

	function methodCallId(receiverId:TypedExprId, ownerType:CompilerType, owner:String, methodKey:String,
			method:AstFunction, semanticArgumentIds:Array<TypedExprId>, dispatch:Bool,
			span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder,
			representation = session.representation;
		if (!representation.dependsOnRepresentation(ownerType))
			return methodCallOnId(b, receiverId, ownerType, owner, methodKey, method, semanticArgumentIds, dispatch,
				span);
		return representation.throughOwnerId(b, ownerType, [receiverId].concat(semanticArgumentIds),
			representation.resolveMethodResult(ownerType, owner, method).semantic, Calls(methodKey), span,
			(tb, resolvedOwner, valueIds) -> methodCallOnId(tb, valueIds[0], resolvedOwner, owner, methodKey, method,
			valueIds.slice(1), dispatch, span));
	}

	/** `methodCallId` once how the members of `ownerType` are stored is known. */
	function methodCallOnId(b:TypedBodyBuilder, receiverId:TypedExprId, ownerType:CompilerType, owner:String,
			methodKey:String, method:AstFunction, semanticArgumentIds:Array<TypedExprId>, dispatch:Bool,
			span:SourceSpan):TypedExprId {
		var representation = session.representation,
			physicalArgIds = representation.adaptMethodArgumentsId(b, ownerType, owner, method, semanticArgumentIds,
				dispatch),
			methodResult = representation.resolveMethodResult(ownerType, owner, method),
			mark = b.markExprs();
		for (argId in physicalArgIds)
			b.pushExpr(argId);
		var argsStart = b.commitExprs(mark),
			callId = b.emitMethodCallIds(receiverId, methodKey, argsStart, physicalArgIds.length,
				methodResult.physical, span);
		return representation.memberResultBoundaryId(b, callId, methodResult, ownerType, owner, method);
	}

	/** The module giving a number's methods, which are Haxe functions too (ADR 0007, section 24); null for any other type. */
	static function numberMethodsOf(type:CompilerType):Null<{module:String, kind:String}>
		return switch compiler.types.Monomorphs.follow(type) {
			case TInt: {module: StdlibNames.INT_METHODS, kind: "Int"};
			case TFloat: {module: StdlibNames.FLOAT_METHODS, kind: "Float"};
			case TNativeScalar("f32"): {module: StdlibNames.FLOAT32_METHODS, kind: "Float32"};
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
	 * The call of the generic intrinsic `intrinsic` (`Type.createInstance`) as a call of `callee`, the library function that
	 * runs it (`runtime.ClassOf.createInstance`), whose signature is the intrinsic's: the call is checked against the
	 * intrinsic, so its errors name the function written, and `callee` is specialized for it.
	 */
	public function typeIntrinsicCallAsId(intrinsic:String, callee:String, arguments:AstExprList, span:SourceSpan,
			scope:Scope, expectedType:Null<CompilerType>):TypedExprId {
		var signature = session.signatures.required(intrinsic),
			parameters = BodyTyper.functionTypeParameters(signature),
			preset:Map<String, CompilerType> = [],
			written = callArguments.bindTypeArguments(intrinsic, parameters, preset, span);
		if (!written && expectedType != null && !TypeRelations.equals(expectedType, TVoid))
			genericInstantiation.inferTypeParameters(signature.result, expectedType, parameters, preset, span);
		var prepared = callArguments.typeGenericCallArgumentsId(signature, arguments, scope, span, null, preset,
			written, intrinsic),
			expected = genericInstantiation.instantiateExpandedId(intrinsic, signature, prepared.argumentIds, span,
				scope, prepared.substitutions),
			typed = [
				for (index in 0...prepared.argumentIds.length)
					bodyTyper.coerceArgumentId(prepared.argumentIds[index], expected[index], intrinsic, index + 1)
			];
		return genericInstantiation.specializeId(callee, session.signatures.required(callee), typed, span, scope, null,
			true, prepared.substitutions);
	}

	/**
	 * A call of a generic extern function: the native has one signature, its type parameters erased (`ExternTyper`), so the
	 * call passes its arguments as that signature takes them and reads the result back as the type the call instantiates. The
	 * conversions are the compiler's, not the program's: a value read back is one the program gave the native as that type.
	 */
	function genericNativeCallId(name:String, signature:AstFunction, argumentIds:Array<TypedExprId>,
			substitutions:Map<String, CompilerType>, span:SourceSpan, scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder,
			expected = genericInstantiation.instantiateId(name, signature, argumentIds, span, scope, substitutions),
			erased = DynamicMethods.eraseParameters(signature, []),
			native = bodyTyper.argumentTypesOf(signature, erased),
			argMark = b.markExprs();
		for (index in 0...argumentIds.length) {
			var argId = bodyTyper.coerceArgumentId(bodyTyper.coerceArgumentId(argumentIds[index],
				expected[index], name, index + 1),
				native[index], name, index + 1);
			b.pushExpr(argId);
		}
		var resultType = session.representation.semanticType(signature.result, span, erased),
			argsStart = b.commitExprs(argMark),
			callId = session.isCNativeFunction(name)
				? b.emitCNativeCallIds(name, argsStart, argumentIds.length, resultType, span)
				: b.emitCallIds(name, argsStart, argumentIds.length, resultType, span);
		callId = applyCallEffectId(callId, name, scope);
		return b.exprTypeAt(callId) == TNever ? callId : session.representation.boundaryCastId(b, callId,
			session.representation.semanticType(signature.result, span, substitutions));
	}

	/** The text `print(value)` or `println(value)` writes: `value` converted as interpolation converts it, with a newline for println. */
	function printedTextId(name:String, arguments:AstExprList, scope:Scope, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder,
			textId = StringConversion.convertId(session, bodyTyper.typeArgumentId(arguments, 0, scope, TDynamic),
				bodyTyper, scope);
		return name == "println"
			? b.emitBinary(KAdd, textId, b.emitStringLiteral("\n", TString, span), TString, span)
			: textId;
	}

	/** The line `trace(v, p1, ...)` prints: its location, then each value converted as Std.string converts it, joined by ", ". */
	function traceLineId(arguments:AstExprList, scope:Scope, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var lineId = b.emitStringLiteral(span.file.path + ":" + span.file.lineAt(span.start) + ": ", TString, span);
		for (index in 0...arguments.length) {
			if (index > 0)
				lineId = b.emitBinary(KAdd, lineId, b.emitStringLiteral(",", TString, span), TString, span);
			var partId = StringConversion.convertId(session,
				bodyTyper.typeArgumentId(arguments, index, scope, TDynamic),
				bodyTyper, scope);
			lineId = b.emitBinary(KAdd, lineId, partId, TString, span);
		}
		return b.emitBinary(KAdd, lineId, b.emitStringLiteral("\n", TString, span), TString, span);
	}

	static function splitPath(path:String):Array<String>
		return path.split(".");

	/** How many dots `path` has: one fewer than its parts. */
	static function dots(path:String):Int {
		var count = 0;
		var bytes = path.utf8Bytes();
		for (index in 0...bytes.length)
			if (bytes.get(index) == ".".code)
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
	 * `Enum<Owner>`), as Haxe applies `using haxe.EnumTools` to `Color.getName()`; `TypedExprId.NONE` when none applies. An
	 * abstract's name stands only for its statics, so it takes none.
	 */
	function typeNameExtensionCallId(owner:String, name:String, arguments:AstExprList, span:SourceSpan,
			scope:Scope, expectedType:Null<CompilerType>):TypedExprId {
		if (session.declarations.abstractDeclaration(owner) != null)
			return TypedExprId.NONE;
		var b = bodyTyper.activeBuilder,
			valueId:TypedExprId = TypedExprId.NONE;
		if (session.declarations.enums.exists(owner))
			valueId = TypeValues.enumReferenceId(b, owner, span);
		else if (session.hasInterface(owner))
			valueId = TypeValues.interfaceReferenceId(b, owner, span);
		else if (session.hasClass(owner))
			valueId = b.emitClassRef(owner, CompilerTypes.classValue(DeclarationId.of(owner)), span);
		return valueId == TypedExprId.NONE ? TypedExprId.NONE : typeStaticExtensionCallId(valueId, valueId, name,
			arguments, span, scope, expectedType);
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

	public function typeSuperCallId(arguments:AstExprList, span:SourceSpan, scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder,
			owner = session.currentContext.lexicalOwner,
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
				CallArguments.aritySpan(arguments, resolvedExpected.length, span));
		if (method != null)
			MemberAccess.methodDeclared(session, resolvedBase.name, "new", method, span);
		var semanticArgumentIds = method != null ? callArguments.typeDeclaredCallArgumentsId(arguments,
			method, scope, constructorName, span, substitutions) : callArguments.typeCallArgumentsId(arguments,
			resolvedExpected, scope, constructorName, span),
			physicalArgumentIds = session.representation.adaptConstructorArgumentsId(b, baseInstance, resolvedBase.name,
				method, semanticArgumentIds);
		return b.emitSuperCallIds(resolvedBase.name, b.commitExprIds(physicalArgumentIds), physicalArgumentIds.length,
			span);
	}

	/** `super.name(...)` calls the base-class body directly, bypassing virtual dispatch. */
	function typeSuperMethodCallId(name:String, arguments:AstExprList, span:SourceSpan, scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder,
			owner = session.currentContext.lexicalOwner,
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
		// No class replaces an intrinsic instance method (`Span.get`), so the base's is this object's: expand it on `this`.
		if (IntrinsicMembers.isMember(methodKey, method))
			return typeIntrinsicMemberId(methodKey, bodyTyper.implicitReceiverId(span, scope), arguments, span, scope);
		if (method.isExtern == true)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'Missing body for base method "$methodKey"', span);
		if (method.isAbstract == true)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'Cannot call super.$name: "$methodKey" is abstract', span);
		MemberAccess.methodDeclared(session, methodInfo.owner, name, method, span);
		if (DynamicMethods.isDynamic(session, method, methodInfo.owner))
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'Cannot call super.$name since it\'s a dynamic method', span);
		if (BodyTyper.functionTypeParameters(method).length > 0)
			fail(DiagnosticCode.RUNTIME_SUPPORT, 'super.$name() cannot call a generic method yet', span);
		session.immediateLambda = null;
		var receiverId = bodyTyper.typeVariableExpressionId("this", span, null, scope, null),
			representation = session.representation,
			methodOwnerType = projectNominal(b.exprTypeAt(receiverId), methodInfo.owner),
			substitutions = representation.nominalSubstitutions(methodOwnerType),
			semanticArgumentIds = callArguments.typeDeclaredCallArgumentsId(arguments, method, scope, methodKey, span,
				substitutions),
			methodOwner = methodInfo.owner;
		// The base method's body is its owner specialization's where the base is specialized for what the class's are.
		var callId = representation.throughOwnerId(b, methodOwnerType, [receiverId].concat(semanticArgumentIds),
			representation.resolveMethodResult(methodOwnerType, methodOwner, method).semantic, Calls(methodKey), span,
			(tb, ownerType, valueIds) -> {
				var physicalOwner = representation.representedOwner(ownerType),
					physicalArgumentIds = representation.adaptMethodArgumentsId(tb, ownerType, methodOwner, method,
						valueIds.slice(1)),
					methodResult = representation.resolveMethodResult(ownerType, methodOwner, method),
					argMark = tb.markExprs();
				tb.pushExpr(valueIds[0]);
				for (argId in physicalArgumentIds)
					tb.pushExpr(argId);
				var rawCallId = tb.emitCallIds(physicalOwner == null ? methodKey : physicalOwner.name + "." + name,
					tb.commitExprs(argMark), 1 + physicalArgumentIds.length, methodResult.physical, span);
				return representation.memberResultBoundaryId(tb, rawCallId, methodResult, ownerType, methodOwner,
					method);
			});
		return applyCallEffectId(callId, methodKey, scope);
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
			MemberAccess.method(session, calledMethod.owner, compiler.core.QualifiedName.last(name), span);
		var signature = session.signatureOf(name),
			hasSignature = signature != null;
		if (calledMethod == null && signature != null) {
			if (signature.visibility.isInternal())
				compiler.types.InternalAccess.require(session.declarations.sourcePackages, name, signature.span, span);
		}
		if (signature != null && signature.isDynamic == true) {
			if (BodyTyper.functionTypeParameters(signature).length == 0)
				return functionValues.typeClosureCallExprId(Variable(name, span, reference), arguments, span, scope,
					name);
			if (calledMethod == null)
				throw new InternalError("Dynamic method without a declaring type");
			var owner = DynamicMethods.staticOwner(session, calledMethod.owner),
				type = DynamicMethods.functionType(session, signature, DynamicMethods.eraseParameters(signature, [])),
				calleeId = b.emitStaticField(owner, compiler.core.QualifiedName.last(name), type, span);
			return functionValues.callDynamicMethodId(calleeId, name, arguments, span, scope, signature, expectedType);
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
			var prepared = callArguments.typeGenericCallArgumentsId(signature, arguments, scope, span, null, preset,
				written);
			if (signature.isExtern == true)
				return genericNativeCallId(name, signature, prepared.argumentIds, prepared.substitutions, span, scope);
			return genericInstantiation.specializeId(name, signature, prepared.argumentIds, span, scope, infoOwner,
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
			var ownerName = compiler.core.QualifiedName.parentOrEmpty(name),
				memberName = compiler.core.QualifiedName.last(name);
			var leftOut = ownerName.isEmpty() ? null : session.declarations.leftOutDeclaration(ownerName, memberName);
			if (leftOut != null)
				fail(DiagnosticCode.NAME_OR_MEMBER, compiler.semantic.TargetOnly.unavailable(leftOut), span);
			if (!ownerName.isEmpty() && isStaticOwner(ownerName)) {
				var extId = typeNameExtensionCallId(ownerName, memberName, arguments, span, scope, expectedType);
				if (extId != TypedExprId.NONE)
					return extId;
				throw missingStatic(ownerName, memberName, span);
			}
			if (!ownerName.isEmpty() && compiler.runtime.BuiltinMethods.isType(ownerName))
				throw missingBuiltinStatic(ownerName, memberName, span);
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
				CallArguments.aritySpan(arguments, expectedArguments.length, span));
		// The prelude's print and println take any value, converted as interpolation converts it (`'$value'`), and println ends
		// the line, which a host that prints by line needs to show it at once.
		var printed = (name == "print" || name == "println") && !hasSignature;
		var typed = traced ? [traceLineId(arguments, scope, span)] : printed ? [printedTextId(name, arguments, scope,
			span)] : signature != null ? callArguments.typeDeclaredCallArgumentsId(arguments, signature, scope, name,
			span) : callArguments.typeCallArgumentsId(arguments, expectedArguments, scope, name, span);
		session.invalidateCallEffects(name, scope);
		return namedCallId(name, typed, result, span);
	}

	/** Columnar version of `resolveImplicitMethodCall`; returns `TypedExprId.NONE` when not an implicit method call. */
	public function resolveImplicitMethodCallId(name:String, arguments:AstExprList, span:SourceSpan,
			reference:Null<AstReference>, scope:Scope, expectedType:Null<CompilerType>):TypedExprId {
		var owner = session.currentContext.lexicalOwner;
		if (name.contains(".") || owner == null)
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
			return enums.typeEnumStaticCallId(owner, enumMethod, arguments, span, scope, expectedType);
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
			return typeIntrinsicMemberId(methodKey, bodyTyper.implicitReceiverId(span, scope), arguments, span, scope);
		if (DynamicMethods.isDynamic(session, method, methodInfo.owner)) {
			if (methodInfo.isStatic)
				return resolveFunctionCallId(methodKey, arguments, span, reference, scope, expectedType);
			return typeMethodCallId(bodyTyper.implicitReceiverId(span, scope), name, arguments, span, scope,
				expectedType);
		}
		if (BodyTyper.functionTypeParameters(method).length > 0) {
			var receiverId:TypedExprId = TypedExprId.NONE;
			if (!methodInfo.isStatic) {
				if (scope.receiverType() == null)
					fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'Instance method "$methodKey" requires an object',
						span);
				receiverId = typeThisId(span, scope);
			}
			// As through an explicit `this`: the owner's parameters are the receiver's.
			var preset:Map<String, CompilerType> = receiverId == TypedExprId.NONE
				? [] : CallArguments.copyMap(session.representation
				.nominalSubstitutions(projectNominal(b.exprTypeAt(receiverId),
				methodInfo.owner))),
				parameters = BodyTyper.functionTypeParameters(method);
			// A Void expectation is a statement whose result is discarded, not a result of type Void.
			var written = callArguments.bindTypeArguments(method.name, parameters, preset, span);
			if (!written && expectedType != null
				&& !TypeRelations.equals(expectedType, TVoid))
				genericInstantiation.inferTypeParameters(method.result, expectedType, parameters, preset, span);
			var prepared = callArguments.typeGenericCallArgumentsId(method, arguments, scope, span, null, preset,
				written);
			return genericInstantiation.specializeId(methodKey, method, prepared.argumentIds, span, scope,
				methodInfo.owner, methodInfo.isStatic, prepared.substitutions, receiverId);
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

	/** Columnar version of `typeNamedCall`. */
	public function typeNamedCallId(name:String, arguments:AstExprList, span:SourceSpan,
			reference:Null<AstReference>, scope:Scope, expectedType:Null<CompilerType>):TypedExprId {
		if ((name == "std.Math.sqrt" || name == "Math.sqrt") && arguments.length == 1) {
			var dimSqrtId = tryDimensionalMathSqrtId(arguments, scope, expectedType, span);
			if (dimSqrtId != TypedExprId.NONE)
				return dimSqrtId;
		}
		var b = bodyTyper.activeBuilder;
		var dotted = name.contains("."),
			qualifier = compiler.core.QualifiedName.parentOrEmpty(name),
			member = compiler.core.QualifiedName.last(name),
			qualifierAbstract = qualifier.isEmpty() ? null : session.enumAbstractName(qualifier);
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
		if (name.startsWith("super.") && !name.removePrefix("super.").contains("."))
			return typeSuperMethodCallId(name.removePrefix("super."), arguments, span, scope);
		var sourceName = AstReference.bareName(reference);
		if (sourceName != null && !sourceName.contains(".") && sourceName != name) {
			var fieldCallId = functionValues.typeImplicitFunctionFieldCallId(sourceName, arguments, span, reference,
				scope);
			if (fieldCallId != TypedExprId.NONE)
				return fieldCallId;
			var methodCallId = resolveImplicitMethodCallId(sourceName, arguments, span, reference, scope, expectedType);
			if (methodCallId != TypedExprId.NONE)
				return methodCallId;
		}
		var calleeLocal = bodyTyper.localAt(Variable(name, span, reference), scope);
		if (calleeLocal != null) {
			// A local function runs a known body, so a call through it only clears facts when that body might.
			var local = calleeLocal.localFunction;
			if (local != null && local.borrowed == true)
				session.currentContext.recordBorrowedCall(span);
			var generic = local == null ? null : local.generic;
			if (generic != null) {
				var calleeId = bodyTyper.typeVariableExpressionId(name, span, reference, scope, null, calleeLocal,
					true);
				return functionValues.typeLocalGenericCallId(generic, calleeId, arguments, span, scope, expectedType);
			}
			if (local != null && local.isInline == true)
				return functionValues.typeInlineCallId(name, local, arguments, span, scope, expectedType);
			return functionValues.typeClosureCallExprId(Variable(name, span, reference), arguments, span, scope, name,
				local == null || !session.localFunctionIsPure(local, session.currentContext.lexicalOwner));
		}
		if (!name.contains(".")) {
			var fieldCallId = functionValues.typeImplicitFunctionFieldCallId(name, arguments, span, reference, scope);
			if (fieldCallId != TypedExprId.NONE)
				return fieldCallId;
			var methodCallId = resolveImplicitMethodCallId(name, arguments, span, reference, scope, expectedType);
			if (methodCallId != TypedExprId.NONE)
				return methodCallId;
		}
		var receiverId:TypedExprId = TypedExprId.NONE,
			methodName:Null<String> = null;
		if (dotted) {
			methodName = member;
			if (!session.hasSignature(name)) {
				var source = reference == null || reference.written == null ? name : reference.written,
					sourceRoot = source.splitOnce("."),
					path = name,
					firstMember = 1;
				var initialReceiverName = sourceRoot == null ? source : sourceRoot.before;
				receiverId = bodyTyper.resolveReceiverId(initialReceiverName, span, reference, scope);
				if (receiverId != TypedExprId.NONE && b.exprKindAt(receiverId) == KClassRef)
					receiverId = TypedExprId.NONE;
				if (receiverId != TypedExprId.NONE)
					path = source;
				var prefixLength = dots(name), prefix = qualifier;
				while (receiverId == TypedExprId.NONE && prefixLength >= 1) {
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
					prefix = compiler.core.QualifiedName.parentOrEmpty(prefix);
				}
				if (receiverId != TypedExprId.NONE && firstMember < dots(path)) {
					var currentId = receiverId;
					var parts = splitPath(path);
					for (index in firstMember...parts.length - 1) {
						var memberSpan = BodyTyper.referencePrefixSpan(parts.slice(0, index + 1).join("."), span);
						currentId = bodyTyper.typedMemberWithFlowId(currentId, parts[index], memberSpan, scope);
					}
					receiverId = currentId;
				}
			}
		}
		var declaredReceiverId = receiverId;
		if (receiverId != TypedExprId.NONE)
			receiverId = bodyTyper.methodReceiverId(receiverId);
		var expectedEnumName = EnumCalls.enumName(expectedType);
		var enumCase = (expectedEnumName != null && reference != null
			&& reference.isBare) ? enums.enumCaseInfoOf(expectedEnumName, member) : null;
		if (enumCase == null) {
			enumCase = !dotted ? null : enums.enumCaseInfoOf(qualifier, member);
			if (enumCase == null && expectedEnumName != null && !name.contains("."))
				enumCase = enums.enumCaseInfoOf(expectedEnumName, name);
			if (enumCase == null && !name.contains("."))
				enumCase = enums.uniqueEnumCaseInfo(name, arguments.length, span);
		}
		if (enumCase != null)
			return enums.typeEnumConstructorId(name, arguments, expectedType, enumCase, span, scope);
		if (receiverId != TypedExprId.NONE && methodName != null) {
			var resolvedMethodName:String = methodName;
			if (resolvedMethodName == "match" && arguments.length == 1
				&& b.exprTypeAt(receiverId).match(TInstance(NominalKind.Enum, _, _)))
				return enums.typeEnumMatchId(Variable(qualifier, span, reference), arguments.syntax(0), span, scope);
			if (qualifierAbstract != null && sourceName != null && !sourceName.contains(".") && sourceName != name
				&& hasEnumAbstractValue(qualifierAbstract, resolvedMethodName)) {
				var target = resolveOptionalNewTarget(sourceName);
				if (target != null) {
					var constructedId = tryTypeOptionalNewId(target, arguments, span, scope, expectedType);
					if (constructedId != TypedExprId.NONE)
						return constructedId;
				}
			}
			return typeMethodCallId(receiverId, resolvedMethodName, arguments, span, scope, expectedType, false, false,
				declaredReceiverId == receiverId ? TypedExprId.NONE : declaredReceiverId);
		}
		if (methodName != null && !session.hasSignature(name)) {
			var resolvedMethodName:String = methodName;
			var prefix = qualifier,
				constructor = enums.enumCaseInfo(prefix);
			if (constructor == null && !prefix.contains("."))
				constructor = enums.uniqueEnumCaseInfo(prefix, 0, span);
			if (constructor != null && constructor.params.length == 0) {
				var valueId = enums.typeEnumConstructorId(prefix, AstExprList.empty(), null, constructor, span, scope);
				if (enums.isEnumMatchId(valueId, resolvedMethodName, arguments))
					return enums.typeEnumMatchId(Variable(prefix, span, reference), arguments.syntax(0), span, scope);
				return typeMethodCallId(valueId, resolvedMethodName, arguments, span, scope, expectedType, false,
					false);
			}
			var abstractValueId = bodyTyper.enumAbstractValueReferenceId(prefix,
				BodyTyper.referencePrefixSpan(prefix, span));
			if (abstractValueId != TypedExprId.NONE)
				return typeMethodCallId(abstractValueId, resolvedMethodName, arguments, span, scope, expectedType,
					false, false);
		}
		if (!qualifier.isEmpty()) {
			var enumOwner = enums.enumTypeNamed(qualifier);
			if (enumOwner != null) {
				var enumMethod = enums.declaredEnumMethod(enumOwner, member);
				if (enumMethod != null && enumMethod.isStatic)
					return enums.typeEnumStaticCallId(enumOwner, enumMethod, arguments, span, scope, expectedType);
			}
		}
		var method = session.signatureOf(name);
		if (method != null && method.isStatic) {
			var generatedId = builtinFunctions.typeWireCallId(name, method, arguments, span, scope, expectedType);
			if (generatedId != TypedExprId.NONE)
				return generatedId;
		}
		if (method == null && !session.externals.exists(name)) {
			var constructedId = tryTypeOptionalNewId(name, arguments, span, scope, expectedType);
			if (constructedId != TypedExprId.NONE)
				return constructedId;
		}
		return resolveFunctionCallId(name, arguments, span, reference, scope, expectedType);
	}

	function tryTypeOptionalNewId(name:String, arguments:AstExprList, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>):TypedExprId {
		if (name == "Array") {
			if (arguments.length != 0)
				fail(DiagnosticCode.CALL_FORM, 'Constructor "$name" expects 0 arguments, got ${arguments.length}',
					CallArguments.aritySpan(arguments, 0, span));
			return bodyTyper.typeExpressionId(ArrayLiteral([], span), scope, expectedType);
		}
		if (name == "Map") {
			if (arguments.length != 0)
				fail(DiagnosticCode.CALL_FORM, 'Constructor "Map" expects 0 arguments, got ${arguments.length}',
					CallArguments.aritySpan(arguments, 0, span));
			return bodyTyper.typeExpressionId(MapLiteral([], span), scope, expectedType);
		}
		if (!isConstructibleTypeName(name))
			return TypedExprId.NONE;
		var constructedId = constructions.typeConstructionId(name, [], arguments, span, scope, expectedType, false);
		if (!session.isPureCall(compiler.types.analysis.PurityInference.constructorFact(name)))
			session.invalidateUnknownCall(scope);
		return constructedId;
	}

	function isConstructibleTypeName(name:String):Bool
		return session.hasClass(name)
			|| session.declarations.abstracts.exists(name)
			|| session.declarations.aliases.exists(name)
			|| session.hasInterface(name)
			|| compiler.runtime.PlatformAbi.isType(name);

	function hasEnumAbstractValue(abstractName:String, member:String):Bool {
		var declaration = session.enumAbstractDecls.get(abstractName);
		if (declaration == null || declaration.values == null)
			return false;
		for (value in declaration.values)
			if (value.name == member)
				return true;
		return false;
	}

	function resolveOptionalNewTarget(sourceName:String):Null<String> {
		var scopeOwner = session.currentContext.owner;
		if (scopeOwner == null)
			scopeOwner = compiler.core.QualifiedName.parent(session.currentContext.sourceFunctionName);
		var pkg = scopeOwner;
		while (pkg != null && !pkg.isEmpty()) {
			var candidate = pkg + "." + sourceName;
			if (isConstructibleTypeName(candidate))
				return candidate;
			pkg = compiler.core.QualifiedName.parent(pkg);
		}
		if (sourceName == "Array" || sourceName == "Map"
			|| isConstructibleTypeName(sourceName))
			return sourceName;
		var prelude = StdlibNames.preludeDeclaration(sourceName);
		if (prelude != null && isConstructibleTypeName(prelude))
			return prelude;
		return null;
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
