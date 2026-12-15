package compiler.types.typing.enums;

import compiler.core.InternalError;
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
import compiler.types.typing.HelperRequests.HelperRequest;
import compiler.types.typing.TypingSession;

/** An enum obtains an object only at an explicit interface conversion boundary. */
@:nullSafety(Strict)
class EnumInterfaceAdapter {
	/** What every adapter class's name starts with. */
	public static inline final PREFIX = "$enum-interface:";

	public static function name(type:CompilerType, interfaceType:CompilerType):String
		return PREFIX + TextDigest.sha256(compiler.semantic.SemanticSignature.type(type) + ":"
			+ compiler.semantic.SemanticSignature.type(interfaceType)).substr(0, 32);

	public static function request(session:TypingSession, type:CompilerType, interfaceType:CompilerType,
			span:SourceSpan):String {
		type = session.helperType(type);
		interfaceType = session.monomorphs.closeReached(interfaceType);
		var key = name(type, interfaceType);
		session.requestHelper(EnumInterfaceAdapterHelper(key, {
			type: type,
			interfaceType: interfaceType,
			origin: session.currentContext.name,
			span: span
		}));
		return key;
	}

	public static function generate(session:TypingSession):Array<TypedClass> {
		var names = [for (key in session.programOutput.requests.byKind().enumInterfaceAdapters.keys()) key];
		names.sort(Reflect.compare);
		// An adapter is a class: its unit is its constructor's (`HelperRequests.unitOf`).
		return [for (key in names) session.typeHelper(key + ".new", () -> build(session, key))];
	}

	static function build(session:TypingSession, key:String):TypedClass {
		var request = session.programOutput.requests.byKind().enumInterfaceAdapters.get(key);
		if (request == null) throw new InternalError('Missing enum interface adapter "$key"');
		final requestType = request.type, requestOrigin = request.origin;
		var interfaceName = switch request.interfaceType {
			case TInstance(NominalKind.Interface, name, _): name;
			default: throw new InternalError('Invalid enum interface adapter contract "$key"');
		};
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
			ctorFinished = b.finishForSession(b.commitStmts(ctorMark), ctorCount, session.keepsCheckedBodies),
			constructor:TypedFunction = {
				name: key + ".new", role: OtherFunction, origin: request.origin, originKind: Helper, owner: key,
				isStatic: false, isConstructor: true,
				arguments: [{
					local: value,
					type: request.type
				}], result: TVoid,
				statements: ctorFinished.statements,
				body: ctorFinished.body,
				cells: [], cellCaptures: [], span: span
			},
			methods:Array<TypedFunction> = [constructor],
			seen:Map<String, Bool> = [];
		function addMethods(interfaceType:CompilerType):Void {
			var name = switch interfaceType {
				case TInstance(NominalKind.Interface, value, _): value;
				default: throw new InternalError("Invalid interface base");
			};
			var declaration = session.interfaceDecls.getById(name.symbol);
			if (declaration == null) throw new InternalError('Missing interface "$name"');
			var substitutions = session.representation.nominalSubstitutions(interfaceType);
			for (base in declaration.bases)
				addMethods(session.declarations.resolve(base, declaration.span, substitutions));
			for (contract in declaration.methods) {
				if (seen.exists(contract.name)) continue;
				seen.set(contract.name, true);
				var implementation = EnumConformanceMethods.method(session, requestType, contract.name);
				if (implementation == null) throw new InternalError('Missing enum method "$enumName.${contract.name}"');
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
				EnumConformanceMethods.request(session, requestType, contract.name, span);
				b.begin();
				var rootMark = b.markStmts(),
					receiverId = b.emitLocal(TypedLocal.RECEIVER, ownerType, span),
					payloadId = b.emitField(receiverId, "value", requestType, span),
					argMark = b.markExprs();
				b.pushExpr(payloadId);
				for (argument in args)
					b.pushExpr(b.emitLocal(argument.local, argument.type, span));
				var argCount = b.exprStack.length - argMark,
					callId = b.emitCallIds(EnumConformanceMethods.name(requestType, contract.name),
						b.commitExprs(argMark), argCount, result, span);
				switch result {
					case TVoid:
						b.pushStmt(b.emitExpressionStmtId(callId, span));
						b.pushStmt(b.emitReturnVoid(span));
					default:
						b.pushStmt(b.emitReturnId(callId, span));
				}
				var rootCount = b.stmtStack.length - rootMark,
					finished = b.finishForSession(b.commitStmts(rootMark), rootCount, session.keepsCheckedBodies);
				methods.push({
					name: key + "." + contract.name,
					role: OtherFunction,
					origin: requestOrigin,
					originKind: Helper,
					owner: key,
					isStatic: false,
					isConstructor: false,
					arguments: args,
					result: result,
					statements: finished.statements,
					body: finished.body,
					cells: [],
					cellCaptures: [],
					span: span
				});
			}
		}
		addMethods(request.interfaceType);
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
			span: span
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
