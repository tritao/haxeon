package compiler.types.typing.calls;

import compiler.syntax.AstExprList;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.core.DiagnosticCode;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstAbstract;
import compiler.syntax.Ast.AstFunction;
import compiler.types.Type.CompilerType;
import compiler.types.analysis.Scope;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedExpressionKind;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypeRelations;
import compiler.types.DeclarationIndex;
import compiler.types.typing.BodyTyping;
import compiler.types.typing.GenericInstantiation;
import compiler.types.typing.generators.FlagsGenerator;
import compiler.types.typing.TypeParameterMembers;
import compiler.types.typing.TypingSession;
import compiler.types.typing.enums.RawEnumGenerator;
import compiler.types.typing.MemberAccess;

/**
 * Calls on abstracts (`CallResolver`): an overloaded operator's method, an instance method or property accessor called on an
 * abstract value, and the raw value of an enum abstract.
 */
@:nullSafety(Strict)
class AbstractCalls {
	final calls:CallResolver;
	final session:TypingSession;
	final genericInstantiation:GenericInstantiation;
	final bodyTyper:BodyTyping;

	public function new(calls:CallResolver, session:TypingSession, genericInstantiation:GenericInstantiation,
			bodyTyper:BodyTyping) {
		this.calls = calls;
		this.session = session;
		this.genericInstantiation = genericInstantiation;
		this.bodyTyper = bodyTyper;
	}

	public function typeAbstractOperator1Id(symbol:String, operandId:TypedExprId, span:SourceSpan,
			scope:Scope):TypedExprId {
		if (!bodyTyper.activeBuilder.exprTypeAt(operandId).match(TAbstract(_, _, _)))
			return TypedExprId.NONE;
		return typeAbstractOperatorIds(symbol, [operandId], span, scope);
	}

	public function typeAbstractOperator2Id(symbol:String, leftId:TypedExprId, rightId:TypedExprId, span:SourceSpan,
			scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder;
		if (!b.exprTypeAt(leftId).match(TAbstract(_, _, _)) && !b.exprTypeAt(rightId).match(TAbstract(_, _, _)))
			return TypedExprId.NONE;
		return typeAbstractOperatorIds(symbol, [leftId, rightId], span, scope);
	}

	function typeAbstractOperatorIds(symbol:String, operandIds:Array<TypedExprId>, span:SourceSpan,
			scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder;
		if ((symbol == "|" || symbol == "&") && operandIds.length == 2)
			for (opId in operandIds) {
				var opType = b.exprTypeAt(opId);
				switch opType {
					case TAbstract(owner, _, _):
						var declaration = session.enumAbstractDecls.getById(owner.symbol);
						if (declaration != null && FlagsGenerator.conforms(session, declaration)) {
							if (!TypeRelations.equals(b.exprTypeAt(operandIds[0]), opType)
								|| !TypeRelations.equals(b.exprTypeAt(operandIds[1]), opType))
								fail(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION,
									"Flags operators require two values of the same flags type", span);
							var mark = b.markExprs();
							b.pushExpr(operandIds[0]);
							b.pushExpr(operandIds[1]);
							var argsStart = b.commitExprs(mark);
							return b.emitCallIds(FlagsGenerator.request(session, owner.name,
								symbol == "|" ? "$or" : "$and", span), argsStart, 2, opType, span);
						}
					default:
				}
			}

		var owners:Array<String> = [];
		for (opId in operandIds)
			switch b.exprTypeAt(opId) {
				case TAbstract(name, _, underlying):
					if (((switch (underlying) {
						case TInt: true;
						default: false;
					}) || (switch (underlying) {
						case TFloat: true;
						default: false;
					})) && owners.indexOf(name.name) < 0)
						owners.push(name.name);
				default:
			}
		var selected:Null<{
			key:String,
			method:AstFunction,
			expected:Array<CompilerType>,
			score:Int
		}> = null,
			ambiguous:Null<String> = null;
		for (owner in owners) {
			var declaration = session.declarations.abstractDeclaration(owner);
			if (declaration == null)
				throw new InternalError('Missing abstract declaration "$owner"');
			for (method in declaration.methods) {
				if (method.arguments.length != operandIds.length
					|| !DeclarationIndex.methodDeclaresOperator(method, symbol))
					continue;
				var expected = bodyTyper.argumentTypesOf(method),
					score = 0,
					compatible = true;
				for (index in 0...operandIds.length) {
					var opType = b.exprTypeAt(operandIds[index]);
					if (TypeRelations.equals(opType, expected[index]))
						score++;
					else if (!session.relations.isAssignable(opType, expected[index]))
						compatible = false;
				}
				if (!compatible)
					continue;
				var key = owner + "." + method.name;
				if (selected != null && selected.score == score && ambiguous == null)
					ambiguous = key;
				if (selected == null || score > selected.score) {
					ambiguous = null;
					selected = {
						key: key,
						method: method,
						expected: expected,
						score: score
					};
				}
			}
		}
		if (selected == null)
			return TypedExprId.NONE;
		if (ambiguous != null)
			fail(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION,
				'Ambiguous abstract operator "$symbol" between "${selected.key}" and "$ambiguous"', span);
		var resultType = bodyTyper.lowerType(selected.method.result, selected.method.span);
		if ((symbol == "<" || symbol == "<=" || symbol == ">" || symbol == ">=" || symbol == "==" || symbol == "!=")
			&& (switch (resultType) {
				case TBool: false;
				default: true;
			}))
				fail(DiagnosticCode.LOGIC_OR_COMPARISON, 'Abstract comparison operator "$symbol" must return Bool',
				selected.method.span);
		var coerced:Array<TypedExprId> = [
			for (index in 0...operandIds.length)
				bodyTyper.coerceId(operandIds[index], selected.expected[index], "abstract operator",
				DiagnosticCode.OPERATOR_OR_STRING_CONVERSION)
		];
		var mark = b.markExprs();
		for (argId in coerced)
			b.pushExpr(argId);
		var argsStart = b.commitExprs(mark);
		session.invalidateCallEffects(selected.key, scope);
		return b.emitCallIds(selected.key, argsStart, coerced.length, resultType, span);
	}

	public static function declaresMethod(declaration:AstAbstract, name:String, isStatic:Bool):Bool {
		for (method in declaration.methods)
			if (method.name == name && method.isStatic == isStatic)
				return true;
		return false;
	}

	/** Columnar `receiver.rawValue`; returns `TypedExprId.NONE` when `receiverId` has none. */
	public function synthesizedRawValueId(receiverId:TypedExprId, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder,
			recvType = b.exprTypeAt(receiverId);
		if (recvType.match(TTypeParameter(_, _))) {
			var synthesized = TypeParameterMembers.synthesizedMemberOfType(session, recvType, "rawValue");
			return synthesized == null ? TypedExprId.NONE : b.emitCastId(receiverId, synthesized.result, span);
		}
		var owner = switch recvType {
			case TAbstract(name, _, _): name;
			default: return TypedExprId.NONE;
		};
		var declaration = session.enumAbstractDecls.getById(owner.symbol);
		if (declaration == null)
			return TypedExprId.NONE;
		if (RawEnumGenerator.conforms(session, declaration))
			return b.emitCall1(RawEnumGenerator.request(session, owner.name, "rawValue", span), receiverId,
				bodyTyper.lowerType(declaration.underlying, declaration.span), span);
		if (FlagsGenerator.conforms(session, declaration) && !declaresMethod(declaration, "rawValue", false)) {
			var info = FlagsGenerator.signature(owner.name, "rawValue", FlagsGenerator.storage(bodyTyper, declaration));
			return b.emitCall1(FlagsGenerator.request(session, owner.name, "rawValue", span), receiverId,
				info.result, span);
		}
		return TypedExprId.NONE;
	}

	/** Columnar version of `typeAbstractMethodCall`; returns `TypedExprId.NONE` when `receiverId` is not an abstract. */
	public function typeAbstractMethodCallId(receiverId:TypedExprId, name:String, arguments:AstExprList,
			span:SourceSpan, scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder;
		if (b.exprKindAt(receiverId) == KClassRef)
			return TypedExprId.NONE;
		var abstractId:DeclarationId, typeArguments:Array<CompilerType>;
		switch b.exprTypeAt(receiverId) {
			case TAbstract(id, args, _):
				abstractId = id;
				typeArguments = args;
			default:
				return TypedExprId.NONE;
		}
		var abstractName = abstractId.name;
		var rawDeclaration = session.enumAbstractDecls.getById(abstractId.symbol);
		if (name == "rawValue" && rawDeclaration != null && !declaresMethod(rawDeclaration, name, false)
			&& (RawEnumGenerator.conforms(session, rawDeclaration) || FlagsGenerator.conforms(session, rawDeclaration)))
			fail(DiagnosticCode.CALL_FORM, 'rawValue is a property: read it as `value.rawValue`', span);
		if (rawDeclaration != null && !declaresMethod(rawDeclaration, name, false)) {
			if (FlagsGenerator.conforms(session, rawDeclaration) && FlagsGenerator.isMember(name, false)) {
				var info = FlagsGenerator.signature(abstractName, name, FlagsGenerator.storage(bodyTyper, rawDeclaration)),
					typed = calls.callArguments.typeCallArgumentsId(arguments, info.arguments.slice(1), scope, name,
						span);
				var mark = b.markExprs();
				b.pushExpr(receiverId);
				for (argId in typed)
					b.pushExpr(argId);
				var argsStart = b.commitExprs(mark);
				return b.emitCallIds(FlagsGenerator.request(session, abstractName, name, span), argsStart,
					1 + typed.length, info.result, span);
			}
			if (name == "toString" && RawEnumGenerator.conforms(session, rawDeclaration)) {
				if (arguments.length != 0)
					fail(DiagnosticCode.CALL_FORM, '$name expects no arguments', span);
				var mark = b.markExprs();
				b.pushExpr(receiverId);
				var argsStart = b.commitExprs(mark);
				return b.emitCallIds(RawEnumGenerator.request(session, abstractName, name, span), argsStart, 1,
					TString, span);
			}
		}
		var declaration = session.declarations.abstractDeclarationById(abstractId.symbol);
		if (declaration == null)
			throw new InternalError('Missing abstract declaration "$abstractName"');
		var method:Null<AstFunction> = null;
		for (candidate in declaration.methods)
			if (candidate.name == name && !candidate.isStatic && candidate.name != "new")
				method = candidate;
		if (method == null)
			throw calls.missingOnId(receiverId, name, span);
		var methodKey = abstractName + "." + name,
			signature = session.signatures.required(methodKey),
			substitutions = session.representation.typeParameterSubstitutions(declaration.typeParameters,
				typeArguments);
		MemberAccess.methodDeclared(session, abstractName, name, signature, span);
		if (declaration.isExtern == true || method.isExtern == true) {
			var typed = calls.callArguments.typeDeclaredCallArgumentsId(arguments, signature, scope, methodKey, span,
				substitutions);
			var castRecvId = session.representation.boundaryCastId(b, receiverId,
				session.representation.semanticType(declaration.underlying, declaration.span, substitutions));
			var mark = b.markExprs();
			b.pushExpr(castRecvId);
			for (argId in typed)
				b.pushExpr(argId);
			var argsStart = b.commitExprs(mark);
			return b.emitCallIds(methodKey, argsStart, 1 + typed.length,
				session.declarations.types.resultType(signature, substitutions), span);
		}
		var prepared = calls.callArguments.typeGenericCallArguments(signature, arguments, scope, span, null,
			substitutions);
		return b.encodeExpr(genericInstantiation.specialize(methodKey, signature, prepared.arguments, span, scope,
			abstractName, false, prepared.substitutions, b.decodeExpr(receiverId)));
	}

	/**
	 * A call of the accessor `accessor` (`get_x`, `set_x`) of an abstract's property on `receiver`, a value of the abstract, with
	 * `arguments` typed already. The property's visibility was checked (`AbstractProperties.accessor`), not the accessor's. A
	 * `@:to` function, which the conversion calls wherever it is private, is called the same way.
	 */
	public function typeAbstractAccessorCall(receiver:TypedExpression, accessor:String,
			arguments:Array<TypedExpression>,
			span:SourceSpan, scope:Scope):TypedExpression {
		var abstractId:DeclarationId, typeArguments:Array<CompilerType>;
		switch receiver.type {
			case TAbstract(id, arguments, _):
				abstractId = id;
				typeArguments = arguments;
			default:
				throw new InternalError('Accessor "$accessor" is called on a value of no abstract');
		}
		var abstractName = abstractId.name;
		var declaration = session.declarations.abstractDeclarationById(abstractId.symbol);
		if (declaration == null)
			throw new InternalError('Missing abstract declaration "$abstractName"');
		var methodKey = abstractName + "." + accessor,
			signature = session.signatures.required(methodKey),
			substitutions = session.representation.typeParameterSubstitutions(declaration.typeParameters,
				typeArguments);
		if (declaration.isExtern == true || signature.isExtern == true)
			return new TypedExpression(TCall(methodKey, [
				session.representation.boundaryCast(receiver,
					session.representation.semanticType(declaration.underlying, declaration.span, substitutions))
			].concat(arguments)), session.declarations.types.resultType(signature, substitutions), span);
		return genericInstantiation.specialize(methodKey, signature, arguments, span, scope, abstractName, false,
			substitutions, receiver);
	}

	/** Columnar version of `typeAbstractAccessorCall`. */
	public function typeAbstractAccessorCallId(receiverId:TypedExprId, accessor:String,
			argumentIds:Array<TypedExprId>, span:SourceSpan, scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var abstractId:DeclarationId, typeArguments:Array<CompilerType>;
		switch b.exprTypeAt(receiverId) {
			case TAbstract(id, args, _):
				abstractId = id;
				typeArguments = args;
			default:
				throw new InternalError('Accessor "$accessor" is called on a value of no abstract');
		}
		var abstractName = abstractId.name;
		var declaration = session.declarations.abstractDeclarationById(abstractId.symbol);
		if (declaration == null)
			throw new InternalError('Missing abstract declaration "$abstractName"');
		var methodKey = abstractName + "." + accessor,
			signature = session.signatures.required(methodKey),
			substitutions = session.representation.typeParameterSubstitutions(declaration.typeParameters,
				typeArguments);
		if (declaration.isExtern == true || signature.isExtern == true) {
			var castRecvId = session.representation.boundaryCastId(b, receiverId,
				session.representation.semanticType(declaration.underlying, declaration.span, substitutions));
			var mark = b.markExprs();
			b.pushExpr(castRecvId);
			for (argId in argumentIds)
				b.pushExpr(argId);
			var argsStart = b.commitExprs(mark);
			return b.emitCallIds(methodKey, argsStart, 1 + argumentIds.length,
				session.declarations.types.resultType(signature, substitutions), span);
		}
		var decodedArgs = [for (argId in argumentIds) b.decodeExpr(argId)];
		return b.encodeExpr(genericInstantiation.specialize(methodKey, signature, decodedArgs, span, scope,
			abstractName, false, substitutions, b.decodeExpr(receiverId)));
	}

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}
