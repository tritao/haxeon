package compiler.types.typing.enums;

import compiler.core.InternalError;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Provides.ProviderOperations;
import compiler.core.Source.SourceSpan;
import compiler.core.TextDigest;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedArgument;
import compiler.types.TypedAst.TypedClass;
import compiler.types.TypedAst.TypedField;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedFunctionRole;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.typing.HelperRequests;
import compiler.types.typing.HelperRequests.HelperRequest;
import compiler.types.typing.TypingSession;

/** An enum obtains an object only at an explicit interface conversion boundary. */
class EnumInterfaceAdapter {
	/** What every adapter class's name starts with. */
	public static inline final PREFIX = "$enum-interface:";

	/** Whether `name` is an adapter's constructor, the shared helper conversions call; its methods are reached through the class. */
	public static function constructor(name:String):Bool
		return name.startsWith(PREFIX) && name.endsWith(".new");

	public static function name(type:CompilerType, interfaceType:CompilerType):String
		return PREFIX + TextDigest.sha256(compiler.semantic.SemanticSignature.type(type) + ":"
			+ compiler.semantic.SemanticSignature.type(interfaceType)).utf8Bytes().take(32);

	public static function request(session:TypingSession, type:CompilerType, interfaceType:CompilerType,
			span:SourceSpan):String {
		type = session.helperType(type);
		interfaceType = session.monomorphs.closeReached(interfaceType);
		var key = name(type, interfaceType);
		session.requestHelper(EnumInterfaceAdapterHelper(key, {
			type: type,
			interfaceType: interfaceType,
			span: span
		}));
		return key;
	}

	public static function generate(session:TypingSession):Array<TypedClass> {
		var requests = session.programOutput.requests.byKind().enumInterfaceAdapters;
		if (compiler.core.Maps.isEmpty(requests))
			return [];
		var names = [for (key in requests.keys()) key];
		std.Comparison.sort(names);
		// An adapter is a class: its unit is its constructor's (`HelperRequests.unitOf`).
		return [
			for (key in names)
				kept(session, key) ?? session.typeHelper(key + ".new", () -> build(session, key), true)
		];
	}

	static function requestOf(session:TypingSession, key:String):HelperRequests.EnumInterfaceAdapterRequest {
		var request = session.programOutput.requests.byKind().enumInterfaceAdapters.get(key);
		if (request == null) throw new InternalError('Missing enum interface adapter "$key"');
		return request;
	}

	/** Adapter `key` as the last build made it, when it kept the constructor and every method; null when it is made again. */
	static function kept(session:TypingSession, key:String):Null<TypedClass> {
		var request = requestOf(session, key),
			span = session.helperSpan(request.type, request.span),
			constructor = session.keptHelper(key + ".new", span);
		if (constructor == null)
			return null;
		var methods:Array<TypedFunction> = [constructor];
		for (name in contractNames(session, request.interfaceType)) {
			var method = session.keptHelper(key + "." + name, span);
			if (method == null)
				return null;
			methods.push(method);
		}
		return adapterClass(key, request, methods, span);
	}

	/** The methods of `interfaceType` and the interfaces it extends, each once, bases first. */
	static function contractNames(session:TypingSession, interfaceType:CompilerType):Array<String> {
		var names:Array<String> = [], seen:Map<String, Bool> = [];
		function add(interfaceType:CompilerType):Void {
			var name = switch interfaceType {
				case TInstance(NominalKind.Interface, value, _): value;
				default: throw new InternalError("Invalid interface base");
			};
			var declaration = session.interfaceDecls.getById(name.symbol);
			if (declaration == null) throw new InternalError('Missing interface "$name"');
			var substitutions = session.representation.nominalSubstitutions(interfaceType);
			for (base in declaration.bases)
				add(session.declarations.resolve(base, declaration.span, substitutions));
			for (contract in declaration.methods)
				if (!seen.exists(contract.name)) {
					seen.set(contract.name, true);
					names.push(contract.name);
				}
		}
		add(interfaceType);
		return names;
	}

	static function build(session:TypingSession, key:String):TypedClass {
		var request = requestOf(session, key);
		// The adapter is the enum's, whichever code converts first: its constructor is a shared helper, and its methods are made with it.
		final requestType = request.type, constructorName = key + ".new";
		var enumName = switch request.type {
			case TInstance(NominalKind.Enum, name, _): name;
			default: throw new InternalError('Invalid enum interface adapter value "$key"');
		};
		// One adapter serves every conversion of the enum to the interface: it carries the enum's declaration span, not the first use's.
		var ownerType:CompilerType = TInstance(NominalKind.Class, DeclarationId.of(key), []),
			span = session.helperSpan(request.type, request.span),
			value = new TypedLocal("value"),
			b = new TypedBodyBuilder();
		b.begin();
		var ctorMark = b.markStmts(),
			ctorReceiver = b.emitLocal(TypedLocal.RECEIVER, ownerType, span);
		b.pushStmt(b.emitFieldAssignId(ctorReceiver, "value", b.emitLocal(value, request.type, span), span));
		b.pushStmt(b.emitReturnVoid(span));
		var ctorCount = b.stmtStack.length - ctorMark,
			ctorBody = b.finishDirect(b.commitStmts(ctorMark), ctorCount),
			constructor:TypedFunction = {
				name: constructorName,
				role: ProviderFunction(requestType,
					ProviderOperations.detailed(ProviderOperation.EnumInterfaceAdapter, key)),
				origin: HelperRequests.subjectOrigin(requestType), originKind: Helper, owner: key,
				isStatic: false, isConstructor: true,
				arguments: [{
					local: value,
					type: request.type
				}], result: TVoid,
				body: ctorBody,
				cells: [], cellCaptures: [], span: span
			},
			methods:Array<TypedFunction> = [constructor];
		for (contractName in contractNames(session, request.interfaceType)) {
			var implementation = EnumConformanceMethods.method(session, requestType, contractName);
			if (implementation == null) throw new InternalError('Missing enum method "$enumName.${contractName}"');
			var actualArguments = switch requestType {
				case TInstance(_, _, arguments): arguments;
				default: [];
			};
			var enumDeclaration = session.enumDecls.getById(enumName.symbol),
				enumSubstitutions:Map<String, CompilerType> = [];
			if (enumDeclaration == null) throw new InternalError('Missing enum declaration "$enumName"');
			for (index in 0...enumDeclaration.typeParameters.length)
				enumSubstitutions.set(enumDeclaration.typeParameters[index],
					index < actualArguments.length ? actualArguments[index]
					: TTypeParameter(enumName, enumDeclaration.typeParameters[index]));
			var args:Array<TypedArgument> = [for (argument in implementation.arguments) {
				local: new TypedLocal(argument.name),
				type: session.declarations.resolve(argument.type, argument.span, enumSubstitutions)
			}];
			var result = session.declarations.types.resultType(implementation, enumSubstitutions);
			EnumConformanceMethods.request(session, requestType, contractName, span);
			b.begin();
			var rootMark = b.markStmts(),
				receiverId = b.emitLocal(TypedLocal.RECEIVER, ownerType, span),
				payloadId = b.emitField(receiverId, "value", requestType, span),
				argMark = b.markExprs();
			b.pushExpr(payloadId);
			for (argument in args)
				b.pushExpr(b.emitLocal(argument.local, argument.type, span));
			var argCount = b.exprStack.length - argMark,
				callId = b.emitCallIds(EnumConformanceMethods.name(requestType, contractName),
					b.commitExprs(argMark), argCount, result, span);
			switch result {
				case TVoid:
					b.pushStmt(b.emitExpressionStmtId(callId, span));
					b.pushStmt(b.emitReturnVoid(span));
				default:
					b.pushStmt(b.emitReturnId(callId, span));
			}
			var rootCount = b.stmtStack.length - rootMark,
				compactBody = b.finishDirect(b.commitStmts(rootMark), rootCount);
			methods.push({
				name: key + "." + contractName,
				role: OtherFunction,
				origin: constructorName,
				originKind: Helper,
				owner: key,
				isStatic: false,
				isConstructor: false,
				arguments: args,
				result: result,
				body: compactBody,
				cells: [],
				cellCaptures: [],
				span: span
			});
		}
		return adapterClass(key, request, methods, span);
	}

	/** The adapter class `key` of `request`, holding the enum value in its one field. */
	static function adapterClass(key:String, request:HelperRequests.EnumInterfaceAdapterRequest,
			methods:Array<TypedFunction>,
			span:SourceSpan):TypedClass {
		var interfaceName = switch request.interfaceType {
			case TInstance(NominalKind.Interface, name, _): name;
			default: throw new InternalError('Invalid enum interface adapter contract "$key"');
		};
		var field:TypedField = {
			name: "value",
			metadata: [],
			type: request.type,
			initializer: null,
			inlineValue: null,
			readAccess: null,
			writeAccess: null,
			isStatic: false,
			isInline: false,
			isFinal: true,
			span: span,
			nullSafetyOff: false
		};
		return {
			name: key,
			isValue: false,
			isFlat: false,
			isPortable: false,
			isNativeValue: false,
			nativeLayouts: [],
			base: null,
			interfaces: [interfaceName.name],
			fields: [field],
			methods: methods,
			span: span
		};
	}
}
