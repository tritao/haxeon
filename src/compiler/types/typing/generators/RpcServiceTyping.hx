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
import compiler.types.InternalAccess;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.analysis.Scope;
import compiler.types.typing.BodyTyper;
import compiler.types.typing.BodyTyping;
import compiler.types.typing.TypingSession;
import compiler.types.typing.generators.WireCodecGenerator.WireConstraint;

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
				throw new compiler.core.Diagnostic.CompileError(new compiler.core.Diagnostic(DiagnosticCode.VALUE_CONVERSION,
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
			inner = Scope.open(scope),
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
				at = InternalAccess.generatedCall(span, name),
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
				identity = LambdaName.declared(DeclaredLambda.Rpc, name, span.file.placeName(span.start),
					span.end - span.start);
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
	 * `ServiceDispatch.of<Service>(implementation)`: an array with a `ServiceMethodInfo` per method of the interface, or for
	 * `ofAsync` an `AsyncServiceMethodInfo`. Its `invokeJson` reads the arguments with the codecs `Json.decode` uses, calls the
	 * method as any typed call, and writes what it returned; the private functions of `std.rpc.ServiceDispatch` do what does not
	 * depend on the types.
	 */
	public static function typeDispatchId(session:TypingSession, body:BodyTyping, serviceType:Null<CompilerType>,
			arguments:AstExprList, span:SourceSpan, scope:Scope, async:Bool):TypedExprId {
		var operation = async ? "ofAsync" : "of";
		if (serviceType == null)
			BodyTyper.fail(DiagnosticCode.CALL_FORM,
				'ServiceDispatch.$operation takes the service interface as a type argument: $operation<Service>(implementation)',
				span);
		var owner = switch serviceType {
			case TInstance(NominalKind.Interface, name, []): name.name;
			default: null;
		};
		if (owner == null)
			throw new compiler.core.Diagnostic.CompileError(new compiler.core.Diagnostic(DiagnosticCode.VALUE_CONVERSION,
				'ServiceDispatch.$operation expects a service interface, got ${compiler.semantic.SemanticSignature.display(cast serviceType)}',
				span));
		if (arguments.length != 1)
			BodyTyper.fail(DiagnosticCode.CALL_FORM,
				'ServiceDispatch.$operation expects the service\'s implementation', span);
		var service = session.interfaceDecls.required(owner);
		RpcServiceDeclaration.validateDispatch(service, async, result -> futurePayload(session, result) != null,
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
			methods.push(dispatchMethod(session, body, method, qualified, name,
				comments.ofMember(owner, method.name, method.span, metadata),
				TemporaryVariable(implementation, span), span, async));
		}
		var typedId = body.typeExpressionId(AnnotatedExpression(PrivateAccess, BlockExpression([
			TemporaryDeclaration(implementation, NamedType(owner), arguments.syntax(0), span)
		], ArrayLiteral(methods, span), span), span), Scope.open(scope));
		session.invalidateUnknownCall(scope);
		return typedId;
	}

	/** The `ServiceMethodInfo` of `method`, or with `async` its `AsyncServiceMethodInfo`, called on `implementation`. */
	static function dispatchMethod(session:TypingSession, body:BodyTyping, method:AstFunction, qualified:String,
			name:String, documentation:Documentation, implementation:AstExpression, span:SourceSpan,
			async:Bool):AstExpression {
		var at = InternalAccess.generatedCall(span, qualified),
			metadata = method.metadata ?? [],
			input = session.temporary("$rpc:input"),
			inputValue = TemporaryVariable(input, at),
			progress = session.temporary("$rpc:progress"),
			bindings:Array<AstStatement> = [],
			passed:Array<AstExpression> = [],
			inputSchema:AstExpression;
		function resolved(type:AstType):CompilerType
			return session.declarations.resolve(type, method.span);
		function schema(type:AstType):AstExpression
			return GenericCall(Call(StdlibNames.JSON_SCHEMA_OF, [], at), [type], at);
		function parsedSchema(text:String):AstExpression
			return Call(StdlibNames.JSON_SCHEMA_PARSE, [StringLiteral(text, at)], at);
		// Reads argument `key`, or the whole object for no key.
		function read(argument:AstArgument, key:AstExpression, type:AstType):AstExpression {
			var local = session.temporary("$rpc:argument:" + argument.name),
				decoded = GenericCall(Call(StdlibNames.JSON_DECODE,
					[runtime("argumentText", [inputValue, key], at)], at), [type], at);
			bindings.push(TemporaryDeclaration(local, type, runtime("argumentValue", [key, decoded], at), at));
			return TemporaryVariable(local, at);
		}
		// What the annotations of a parameter allow, which a record's are not for.
		function constraints(argument:AstArgument):Array<WireConstraint>
			return WireCodecGenerator.memberConstraints(argument.metadata ?? [], resolved(argument.type),
				'$qualified(${argument.name})');
		// The call's `ProgressReporter` is passed by the dispatcher: the caller's arguments, and their schema, are the others.
		var reporters = method.arguments.filter(argument -> isProgressReporter(resolved(argument.type))),
			given = method.arguments.filter(argument -> !reporters.contains(argument));
		if (reporters.length > 1)
			BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
				'Service method "$qualified" takes more than one ProgressReporter', reporters[1].span);
		var single = given.length == 1 && !AstPredicates.isOptionalArgument(given[0]) ? given[0] : null;
		if (single != null && isRecord(resolved(single.type))) {
			constraints(single);
			inputSchema = schema(single.type);
			passed.push(read(single, NullLiteral(at), single.type));
		} else {
			var properties:Array<AstExpression> = [], required:Array<AstExpression> = [];
			for (argument in given) {
				var key = StringLiteral(argument.name, at),
					type = argument.type,
					nullable = resolved(type).match(TNullable(_)),
					fallback = argument.defaultValue;
				if (AstPredicates.isOptionalArgument(argument)) {
					if (!nullable)
						type = NullableType(type);
				} else if (!nullable)
					required.push(key);
				var limits = constraints(argument), described = schema(type);
				if (limits.length > 0)
					described = runtime("constrained", [
						described,
						parsedSchema("{" + [for (limit in limits) '"${limit.keyword}":${limit.json}'].join(",") + "}")
					], at);
				var defaultJson = WireCodecGenerator.literalDefault(session, fallback, resolved(type), body);
				properties.push(runtime("property", [
					key,
					StringLiteral(documentation.parameters.get(argument.name) ?? "", at),
					described,
					defaultJson == null ? NullLiteral(at) : parsedSchema(defaultJson)
				], at));
				var value = read(argument, key, type);
				if (fallback != null && !fallback.match(NullLiteral(_))) {
					if (!isLiteral(fallback))
						BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
							'The default of service parameter "$qualified(${argument.name})" must be a literal',
							argument.span);
					// The literal alone does not give the parameter's type: `2.5` may be of an abstract over Float.
					value = GenericCall(runtime("orDefault", [value, fallback], at),
						[presentType(session, argument.type)], at);
				}
				passed.push(value);
			}
			inputSchema = runtime("argumentsSchema", [ArrayLiteral(properties, at), ArrayLiteral(required, at)], at);
		}
		if (reporters.length == 1)
			passed.insert(method.arguments.indexOf(reporters[0]), TemporaryVariable(progress, at));
		// A generated lambda is told from others by its span (`ClosureTyper`), so each has one of its own.
		function lambda(part:String, parameters:Array<AstArgument>, statements:Array<AstStatement>):AstExpression {
			var subject = qualified + "." + part;
			return Lambda(parameters, statements,
				LambdaName.declared(DeclaredLambda.Rpc, subject, span.file.placeName(span.start),
				span.end - span.start),
				InternalAccess.generatedCall(span, subject));
		}
		function encode(value:AstExpression):AstExpression
			return Call(StdlibNames.JSON_ENCODE, [value], at);
		var call = MethodCall(implementation, method.name, passed, at),
			payload = futurePayload(session, method.result),
			answer = payload ?? method.result,
			settled = applied(session, answer, StdlibNames.RESULT, 2),
			success = settled == null ? answer : settled[0],
			returnsNothing = resolved(success).match(TVoid),
			errorSchema:AstExpression = NullLiteral(at);
		// The answer of the method as JSON text, or its error, of `value`: what it returned, or its future's value.
		var outcome:(AstExpression) -> AstExpression;
		if (settled != null) {
			var error = session.temporary("$rpc:error"),
				errorValue = TemporaryVariable(error, at),
				encodable = WireCodecGenerator.hasCodec(session, resolved(settled[1]), Json);
			if (encodable)
				errorSchema = schema(settled[1]);
			var failed = lambda("error", [parameter(error, settled[1], at)], [
				Return(runtime("failed", [
					Add(StringLiteral("", at), TextOf(errorValue, at), at), encodable ? encode(errorValue)
						: NullLiteral(at)
				], at), at)
			]);
			if (returnsNothing)
				outcome = value -> runtime("settledNothing", [value, failed], at);
			else {
				var result = session.temporary("$rpc:value"),
					encoded = lambda("encode", [parameter(result, success, at)],
						[Return(encode(TemporaryVariable(result, at)), at)]);
				outcome = value -> runtime("settled", [value, encoded, failed], at);
			}
		} else
			outcome = value -> runtime("answered", [encode(value)], at);
		var nothing = settled == null && returnsNothing, answered:AstExpression;
		if (payload == null) {
			answered = nothing ? BlockExpression([Expression(call, at)],
				runtime("answered", [StringLiteral("null", at)], at), at) : outcome(call);
			if (async)
				answered = runtime("immediate", [answered], at);
		} else if (nothing)
			answered = runtime("pendingNothing", [call], at);
		else {
			var arrived = session.temporary("$rpc:arrived");
			answered = runtime("pending", [
				call,
				lambda("arrived", [parameter(arrived, payload, at)],
					[Return(outcome(TemporaryVariable(arrived, at)), at)])
			], at);
		}
		var prepare = lambda("prepare", [parameter(input, NamedType(StdlibNames.JSON_VALUE), at)],
			bindings.concat([Return(lambda("call",
			[parameter(progress, NamedType(StdlibNames.PROGRESS_REPORTER), at)], [Return(answered, at)]), at)]));
		return runtime(async ? "describeAsync" : "describe", [
			StringLiteral(name, at),
			StringLiteral(DeclarationComments.prose(documentation), at),
			BoolLiteral(isReadOnly(metadata, qualified), at),
			inputSchema,
			returnsNothing ? parsedSchema('{"type":"null"}') : schema(success),
			errorSchema,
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

	/** Whether a parameter of `type` takes the call's `ProgressReporter`, which may be nullable for callers that have none. */
	static function isProgressReporter(type:CompilerType):Bool
		return switch type {
			case TNullable(present): isProgressReporter(present);
			case TInstance(NominalKind.Class, name, _): name.name == StdlibNames.PROGRESS_REPORTER;
			default: false;
		};

	static function isLiteral(value:AstExpression):Bool
		return switch value {
			case IntegerLiteral(_, _), HexBitsLiteral(_, _), Int64Literal(_, _), FloatLiteral(_, _),
				QuantityLiteral(_, _, _), StringLiteral(_, _), BoolLiteral(_, _): true;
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
		switch type {
			case AppliedType(owner, values) if (owner == target && values.length == count): return values;
			default:
		}
		var aliased = aliasedType(session, type);
		return aliased == null ? null : applied(session, aliased, target, count);
	}

	/** The type of a value of `type` that is not null, through typedefs. */
	static function presentType(session:TypingSession, type:AstType):AstType {
		switch type {
			case NullableType(element): return presentType(session, element);
			default:
		}
		var aliased = aliasedType(session, type);
		return aliased == null ? type : presentType(session, aliased);
	}

	/** The type that `type`, the use of a typedef, stands for; null for another type. */
	static function aliasedType(session:TypingSession, type:AstType):Null<AstType> {
		var name:String, arguments:Array<AstType>;
		switch type {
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
		return ImplicitConstructors.substitute(alias.type, substitutions);
	}

	static function parameter(local:TemporaryLocal, type:AstType, span:SourceSpan):AstArgument
		return {optional: false, name: local.name, type: type, span: span, local: local};
}
