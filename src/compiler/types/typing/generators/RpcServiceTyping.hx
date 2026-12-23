package compiler.types.typing.generators;

import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.doc.DeclarationComments;
import compiler.doc.Documentation;
import compiler.semantic.ImplicitConstructors;
import compiler.semantic.LambdaName;
import compiler.semantic.LambdaName.DeclaredLambda;
import compiler.syntax.Ast.AstArgument;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstMetadata;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Ast.TemporaryLocal;
import compiler.syntax.AstExprList;
import compiler.syntax.AstPredicates;
import compiler.syntax.RpcServiceDeclaration;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.analysis.Scope;
import compiler.types.typing.BodyTyper;
import compiler.types.typing.BodyTyping;
import compiler.types.typing.TypingSession;

/** Lowers service calls to typed descriptors and ordinary closure-backed stub fields. */
@:access(compiler.types.typing.BodyTyper)
class RpcServiceTyping {
	public static function typeCallId(session:TypingSession, body:BodyTyping, receiverId:TypedExprId, methodKey:String,
			operation:String, serviceType:Null<CompilerType>, arguments:AstExprList, span:SourceSpan,
			scope:Scope):TypedExprId {
		var serving = operation == "serve";
		if (serviceType == null)
			throw new compiler.core.Diagnostic.CompileError(new compiler.core.Diagnostic(DiagnosticCode.CALL_FORM,
				'RpcConnection.$operation takes the service interface as a type argument: $operation<Service>(...)',
				span));
		var owner:String = switch serviceType {
			case TInstance(NominalKind.Interface, name, []): name.name;
			default:
				throw new compiler.core.Diagnostic
					.CompileError(new compiler.core.Diagnostic(DiagnosticCode.VALUE_CONVERSION,
					'RpcConnection.$operation expects a service interface, got ${compiler.semantic.SemanticSignature.display(serviceType)}',
					span));
		};
		if (serving ? arguments.length != 1 : arguments.length > 1)
			BodyTyper.fail(DiagnosticCode.CALL_FORM,
				serving ? "RpcConnection.serve expects the service's implementation"
				: "RpcConnection.of expects an optional timeout", span);
		var service = session.interfaceDecls.required(owner);
		RpcServiceDeclaration.validate(service,
			(message, at) -> BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, message, at));

		var ids:Map<Int, Bool> = [], pinned:Null<Bool> = null;
		var methodIds = [for (method in service.methods) {
			var name = owner + "." + method.name,
				id = WireCodecGenerator.memberId(method.metadata ?? [], name, method.span);
			if (pinned != null && pinned != (id != 0))
				BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'RPC service "$owner" mixes named and numbered methods', method.span);
			pinned = id != 0;
			if (id != 0) {
				if (ids.exists(id))
					BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, 'RPC service "$owner" uses duplicate @:id($id)',
						method.span);
				ids.set(id, true);
			}
			id;
		}];

		var b = body.activeBuilder,
			receiverType = b.exprTypeAt(receiverId),
			connection = session.temporary("$rpc:connection"),
			inner = new Scope(scope),
			binding = inner.define(connection.name, receiverType, span, true, null, false, null, connection);
		body.bindCell(binding, receiverType);
		var connectionValue = TemporaryVariable(connection, span),
			argument = session.temporary(serving ? "$rpc:implementation" : "$rpc:timeout"),
			argumentValue = TemporaryVariable(argument, span),
			bindings:Array<AstStatement> = [
				TemporaryDeclaration(argument, serving ? NamedType(owner) : IntType,
					arguments.length == 1 ? arguments.syntax(0) : IntegerLiteral(1000, span), span)
			],
			fields:Array<compiler.syntax.Ast.AstObjectField> = [],
			routes:Array<AstExpression> = [];
		for (index in 0...service.methods.length) {
			var method = service.methods[index],
				name = owner + "." + method.name,
				at = SourceSpan.generatedIn(span.file, span.start, span.end, "rpc:" + name),
				requestType = method.arguments[0].type,
				asyncResponse = futurePayload(session, method.result),
				responseType = asyncResponse ?? method.result,
				descriptor = session.temporary("$rpc:method:" + method.name);
			bindings.push(TemporaryDeclaration(descriptor, AppliedType(StdlibNames.RPC_METHOD, [
				requestType,
				responseType
			]),
				Call("$rpc.method", [IntegerLiteral(methodIds[index], at), StringLiteral(name, at)], at), at));
			var descriptorValue = TemporaryVariable(descriptor, at),
				request = session.temporary("$rpc:request"),
				requestValue = TemporaryVariable(request, at),
				identity = LambdaName.declared(DeclaredLambda.Rpc, name, span.start, span.end);
			if (serving) {
				var context = session.temporary("$rpc:context"),
					response = MethodCall(argumentValue, method.name, [requestValue], at),
					respond = MethodCall(TemporaryVariable(context, at),
						asyncResponse == null ? "respond" : "respondFuture", [response], at),
					handler = Lambda([
						parameter(request, requestType, at),
						parameter(context, AppliedType(StdlibNames.RPC_CONTEXT, [responseType]), at)
					],
						[Expression(asyncResponse == null ? respond : AnnotatedExpression(PrivateAccess, respond, at),
						at)],
						identity, at);
				routes.push(AnnotatedExpression(PrivateAccess,
					MethodCall(descriptorValue, "route", [handler, Member(connectionValue, "finish", at)], at), at));
			} else {
				var call = MethodCall(connectionValue, "call", [descriptorValue, requestValue, argumentValue], at),
					stub = Lambda([parameter(request, requestType, at)], [Return(call, at)], identity, at);
				fields.push({name: method.name, value: stub, span: at});
			}
		}

		var result = serving ? AnnotatedExpression(PrivateAccess,
			MethodCall(connectionValue, "installRoutes", [ArrayLiteral(routes, span)], span), span)
			: ObjectLiteral(fields, span),
			typedId = body.typeExpressionId(BlockExpression(bindings, result, span), inner);
		session.invalidateUnknownCall(scope);
		var stmtMark = b.markStmts();
		b.pushStmt(b.emitVarId(binding.local, receiverId, span));
		var blockId = b.emitBlockSince(stmtMark, typedId, b.exprTypeAt(typedId), span);
		b.attachExprExtra(blockId, TypedExprId.NONE, null, methodKey);
		return blockId;
	}

	/**
	 * `ServiceDispatch.of<Service>(implementation)`: an array with a `ServiceMethodInfo` per method of the interface. Its
	 * `invokeJson` reads the arguments with the codecs `Json.decode` uses, calls the method as any typed call, and writes what it
	 * returned; the private functions of `std.rpc.ServiceDispatch` do what does not depend on the types.
	 */
	public static function typeDispatchId(session:TypingSession, body:BodyTyping, serviceType:Null<CompilerType>,
			arguments:AstExprList, span:SourceSpan, scope:Scope):TypedExprId {
		if (serviceType == null)
			BodyTyper.fail(DiagnosticCode.CALL_FORM,
				"ServiceDispatch.of takes the service interface as a type argument: of<Service>(implementation)", span);
		var owner = switch serviceType {
			case TInstance(NominalKind.Interface, name, []): name.name;
			default: null;
		};
		if (owner == null)
			throw new compiler.core.Diagnostic
				.CompileError(new compiler.core.Diagnostic(DiagnosticCode.VALUE_CONVERSION,
				'ServiceDispatch.of expects a service interface, got ${compiler.semantic.SemanticSignature.display(cast serviceType)}',
				span));
		if (arguments.length != 1)
			BodyTyper.fail(DiagnosticCode.CALL_FORM, "ServiceDispatch.of expects the service's implementation", span);
		var service = session.interfaceDecls.required(owner);
		RpcServiceDeclaration.validateDispatch(service,
			(message, at) -> BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, message, at));
		// The descriptors hold the interface's comments, which only its file's text has.
		var reads = session.declarations.reads;
		if (reads != null)
			reads.read(Snapshot, service.span.file.path);
		var implementation = session.temporary("$rpc:implementation"),
			comments = new DeclarationComments(session.env.written),
			names:Map<String, String> = [],
			methods:Array<AstExpression> = [];
		for (method in service.methods) {
			var qualified = owner + "." + method.name,
				metadata = method.metadata ?? [],
				name = WireCodecGenerator.memberRename(metadata, qualified, method.span) ?? method.name,
				previous = names.get(name);
			if (previous != null)
				BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'Service methods "$owner.$previous" and "$qualified" have the same name "$name"', method.span);
			names.set(name, method.name);
			methods.push(dispatchMethod(session, method, qualified, name,
				comments.ofMember(owner, method.name, method.span, metadata),
				TemporaryVariable(implementation, span), span));
		}
		var typedId = body.typeExpressionId(AnnotatedExpression(PrivateAccess, BlockExpression([
			TemporaryDeclaration(implementation, NamedType(owner), arguments.syntax(0), span)
		], ArrayLiteral(methods, span), span), span), new Scope(scope));
		session.invalidateUnknownCall(scope);
		return typedId;
	}

	/** The `ServiceMethodInfo` of `method`, called on `implementation`. */
	static function dispatchMethod(session:TypingSession, method:AstFunction, qualified:String, name:String,
			documentation:Documentation, implementation:AstExpression, span:SourceSpan):AstExpression {
		var at = SourceSpan.generatedIn(span.file, span.start, span.end, "rpc:" + qualified),
			metadata = method.metadata ?? [],
			input = session.temporary("$rpc:input"),
			inputValue = TemporaryVariable(input, at),
			bindings:Array<AstStatement> = [],
			passed:Array<AstExpression> = [],
			inputSchema:AstExpression;
		function resolved(type:AstType):CompilerType
			return session.declarations.resolve(type, method.span);
		function schema(type:AstType):AstExpression
			return GenericCall(Call(StdlibNames.JSON_SCHEMA_OF, [], at), [type], at);
		// Reads argument `key`, or the whole object for no key.
		function read(argument:AstArgument, key:AstExpression, type:AstType):AstExpression {
			var local = session.temporary("$rpc:argument:" + argument.name),
				decoded = GenericCall(Call(StdlibNames.JSON_DECODE,
					[runtime("argumentText", [inputValue, key], at)], at), [type], at);
			bindings.push(TemporaryDeclaration(local, type, runtime("argumentValue", [key, decoded], at), at));
			return TemporaryVariable(local, at);
		}
		var single = method.arguments.length == 1 && !AstPredicates.isOptionalArgument(method.arguments[0])
			? method.arguments[0] : null;
		if (single != null && isRecord(resolved(single.type))) {
			inputSchema = schema(single.type);
			passed.push(read(single, NullLiteral(at), single.type));
		} else {
			var properties:Array<AstExpression> = [], required:Array<AstExpression> = [];
			for (argument in method.arguments) {
				var key = StringLiteral(argument.name, at),
					type = argument.type,
					nullable = resolved(type).match(TNullable(_)),
					fallback = argument.defaultValue;
				if (AstPredicates.isOptionalArgument(argument)) {
					if (!nullable)
						type = NullableType(type);
				} else if (!nullable)
					required.push(key);
				properties.push(runtime("property", [
					key, StringLiteral(documentation.parameters.get(argument.name) ?? "", at), schema(type)
				], at));
				var value = read(argument, key, type);
				if (fallback != null && !fallback.match(NullLiteral(_))) {
					if (!isLiteral(fallback))
						BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
							'The default of service parameter "$qualified(${argument.name})" must be a literal',
							argument.span);
					value = runtime("orDefault", [value, fallback], at);
				}
				passed.push(value);
			}
			inputSchema = runtime("argumentsSchema", [ArrayLiteral(properties, at), ArrayLiteral(required, at)], at);
		}
		if (futurePayload(session, method.result) != null)
			BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
				'Service method "$qualified" returns a Future, but ServiceDispatch answers each call at once',
				method.span);
		// A generated lambda is told from others by its span (`ClosureTyper`), so each has one of its own.
		function lambda(part:String, parameters:Array<AstArgument>, statements:Array<AstStatement>):AstExpression {
			var subject = qualified + "." + part;
			return Lambda(parameters, statements,
				LambdaName.declared(DeclaredLambda.Rpc, subject, span.start, span.end),
				SourceSpan.generatedIn(span.file, span.start, span.end, "rpc:" + subject));
		}
		var call = MethodCall(implementation, method.name, passed, at),
			settled = applied(session, method.result, StdlibNames.RESULT, 2),
			success = settled == null ? method.result : settled[0],
			returnsNothing = resolved(success).match(TVoid),
			outcome:AstExpression;
		function encode(value:AstExpression):AstExpression
			return Call(StdlibNames.JSON_ENCODE, [value], at);
		if (settled != null) {
			var error = session.temporary("$rpc:error"),
				message = lambda("error", [parameter(error, settled[1], at)],
					[Return(Add(StringLiteral("", at), TextOf(TemporaryVariable(error, at), at), at), at)]);
			if (returnsNothing)
				outcome = runtime("settledNothing", [call, message], at);
			else {
				var value = session.temporary("$rpc:value");
				outcome = runtime("settled", [
					call,
					lambda("encode", [parameter(value, success, at)],
						[Return(encode(TemporaryVariable(value, at)), at)]),
					message
				], at);
			}
		} else if (returnsNothing)
			outcome = BlockExpression([Expression(call, at)], runtime("answered", [StringLiteral("null", at)], at), at);
		else
			outcome = runtime("answered", [encode(call)], at);
		var prepare = lambda("prepare", [parameter(input, NamedType(StdlibNames.JSON_VALUE), at)],
			bindings.concat([Return(lambda("call", [], [Return(outcome, at)]), at)]));
		return runtime("describe", [
			StringLiteral(name, at),
			StringLiteral(DeclarationComments.prose(documentation), at),
			BoolLiteral(isReadOnly(metadata, qualified), at),
			inputSchema,
			returnsNothing ? Call(StdlibNames.JSON_SCHEMA_PARSE, [StringLiteral('{"type":"null"}', at)], at)
				: schema(success),
			prepare
		], at);
	}

	/** A call of a private function of `std.rpc.ServiceDispatch`. */
	static function runtime(name:String, arguments:Array<AstExpression>, span:SourceSpan):AstExpression
		return Call("std.rpc.ServiceDispatch." + name, arguments, span);

	/** Whether a value of `type` is a JSON object with fields of its own, which a method's arguments can be. */
	static function isRecord(type:CompilerType):Bool
		return switch TypeRelations.abstractRepresentation(type) {
			case TAnonymous(_, _), TInstance(NominalKind.Class, _, _): true;
			default: false;
		};

	static function isLiteral(value:AstExpression):Bool
		return switch value {
			case IntegerLiteral(_, _), HexBitsLiteral(_, _), Int64Literal(_, _), FloatLiteral(_, _),
				StringLiteral(_, _),
				BoolLiteral(_, _): true;
			case Negate(inner, _): isLiteral(inner);
			default: false;
		};

	/** Whether a method is marked `@:readOnly`; `@:mutating` states the default. */
	static function isReadOnly(metadata:Array<AstMetadata>, method:String):Bool {
		var readOnly = false, mutating = false;
		for (entry in metadata)
			if (entry.name == "readOnly" || entry.name == "mutating") {
				if (entry.arguments.length != 0)
					BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, '@:${entry.name} does not accept arguments',
						entry.span);
				if (entry.name == "readOnly")
					readOnly = true;
				else
					mutating = true;
				if (readOnly && mutating)
					BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'Service method "$method" cannot be both @:readOnly and @:mutating', entry.span);
			}
		return readOnly;
	}

	static function futurePayload(session:TypingSession, result:AstType):Null<AstType> {
		var arguments = applied(session, result, StdlibNames.FUTURE, 1);
		return arguments == null ? null : arguments[0];
	}

	/** The `count` type arguments `type` gives generic type `target`, through typedefs; null when it is not one of `target`. */
	static function applied(session:TypingSession, type:AstType, target:String, count:Int):Null<Array<AstType>> {
		var name:String, arguments:Array<AstType>;
		switch type {
			case AppliedType(owner, values) if (owner == target && values.length == count): return values;
			case AppliedType(owner, parameters): name = owner;
				arguments = parameters;
			case NamedType(owner): name = owner;
				arguments = [];
			default: return null;
		}
		var alias = session.declarations.aliases.get(name);
		if (alias == null || alias.typeParameters.length != arguments.length)
			return null;
		var substitutions = [for (i in 0...arguments.length) alias.typeParameters[i] => arguments[i]];
		return applied(session, ImplicitConstructors.substitute(alias.type, substitutions), target, count);
	}

	static function parameter(local:TemporaryLocal, type:AstType, span:SourceSpan):AstArgument
		return {optional: false, name: local.name, type: type, span: span, local: local};
}
