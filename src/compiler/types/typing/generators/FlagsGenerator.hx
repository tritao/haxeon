package compiler.types.typing.generators;

import compiler.types.DeclarationIndex.DeclarationId;
import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.types.typing.HelperRequests.HelperRequest;
import compiler.types.TypedAst.TypedArgument;
import compiler.types.TypedAst.TypedFunctionRole;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstAbstract;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedExpressionKind;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.InlineConstantEvaluator;
import compiler.core.StdlibNames;
import compiler.types.typing.HelperRequests;
import compiler.types.typing.enums.EnumAbstractValues;
import compiler.types.typing.BodyTyping;
import compiler.types.typing.DeclaredConformance;
import compiler.types.typing.TypingSession;
import compiler.types.typing.enums.RawEnumGenerator;
import compiler.types.typing.HelperRequests.MemberHelperRequest;
import compiler.types.typing.BodyTyper;

/** Closed integer sets have value-returning operations; no reader or mutation wrapper is needed. */
@:access(compiler.types.typing.BodyTyper)
@:nullSafety(Strict)
class FlagsGenerator {
	public static inline final PREFIX = "$flags:";

	public static function conforms(session:TypingSession, declaration:AstAbstract):Bool
		return DeclaredConformance.has(session,
			TAbstract(DeclarationId.of(declaration.name), [],
			session.declarations.resolve(declaration.underlying, declaration.span)),
			StdlibNames.FLAGS);

	public static function isMember(method:String, isStatic:Bool):Bool
		return isStatic ? method == "empty" || method == "fromRaw" : switch method {
			case "rawValue", "isEmpty", "isSingle", "contains", "insert", "remove", "toString": true;
			default: false;
		};

	/**
		The integer a `Flags` abstract keeps its bits in, `Int` or `Int64`: its underlying type, which `validate` checks is one
		of them.
	**/
	public static function storage(typer:BodyTyping, declaration:AstAbstract):CompilerType
		return switch typer.lowerType(declaration.underlying, declaration.span) {
			case TInt64: TInt64;
			default: TInt;
		};

	/** The member `method` of the `Flags` abstract `owner`, whose bits are kept in `bits` (`storage`). */
	public static function signature(owner:String, method:String, bits:CompilerType):{
		arguments:Array<CompilerType>,
		result:CompilerType
	} {
		var value:CompilerType = TAbstract(DeclarationId.of(owner), [], bits);
		return switch method {
			case "empty": {arguments: [], result: value};
			case "fromRaw": {arguments: [bits], result: value};
			case "rawValue": {arguments: [value], result: bits};
			case "isEmpty", "isSingle": {arguments: [value], result: TBool};
			case "contains": {arguments: [value, value], result: TBool};
			case "insert", "remove", "$or", "$and": {arguments: [value, value], result: value};
			case "toString": {arguments: [value], result: TString};
			default: throw new InternalError('Unknown Flags member "$method"');
		};
	}

	/** The bits of `value`, a constant of `declaration`, whose bits are kept in `bits`: an Int one's own 32 in an Int. */
	static function code(typer:BodyTyper, declaration:AstAbstract, value:compiler.syntax.Ast.AstEnumAbstractValue,
			bits:CompilerType):haxe.Int64 {
		var constant = InlineConstantEvaluator.evaluate(EnumAbstractValues.raw(typer, declaration, value));
		if (constant != null)
			switch constant.expression {
				case TIntLiteral(code):
					return bits.match(TInt64) ? haxe.Int64.ofInt(code) : haxe.Int64.make(0, code);
				case TInt64Literal(high, low):
					return haxe.Int64.make(high, low);
				default:
			}
		throw new compiler.core.Diagnostic
			.CompileError(new compiler.core.Diagnostic(DiagnosticCode.ASSIGNMENT_OR_BINDING,
			"Flags requires compile-time integer constants", value.span));
	}

	static function isZero(value:haxe.Int64):Bool
		return haxe.Int64.compare(value, haxe.Int64.ofInt(0)) == 0;

	static function complement(value:haxe.Int64):haxe.Int64
		return haxe.Int64.xor(value, haxe.Int64.ofInt(-1));

	static function single(value:haxe.Int64):Bool
		return !isZero(value) && isZero(haxe.Int64.and(value, haxe.Int64.sub(value, haxe.Int64.ofInt(1))));

	public static function validate(session:TypingSession, typer:BodyTyper, declaration:AstAbstract):Void {
		if (!conforms(session, declaration))
			return;
		var underlying = typer.lowerType(declaration.underlying, declaration.span);
		if (!compiler.types.TypeRelations.equals(underlying, TInt)
			&& !compiler.types.TypeRelations.equals(underlying, TInt64))
			BodyTyper.fail(DiagnosticCode.CONFORMANCE, "Flags requires an Int or Int64 enum abstract",
				declaration.span);
		if (declaration.fromTypes.length != 0 || declaration.toTypes.length != 0)
			BodyTyper.fail(DiagnosticCode.CONFORMANCE,
				"Flags enum abstracts cannot declare implicit from/to conversions",
				declaration.span);
		if (RawEnumGenerator.conforms(session, declaration))
			BodyTyper.fail(DiagnosticCode.CONFORMANCE,
				'Enum "${declaration.name}" has raw values, so it is a closed set, not Flags; declare it as an enum abstract',
				declaration.span);
		var bitsType = storage(typer, declaration), mask = haxe.Int64.ofInt(0);
		for (value in declaration.values ?? []) {
			if (isMember(value.name, true) || isMember(value.name, false))
				BodyTyper.fail(DiagnosticCode.DECLARATION_CONFLICT,
					'Constant "${declaration.name}.${value.name}" conflicts with a synthesized Flags member',
					value.span);
			var bits = code(typer, declaration, value, bitsType);
			if (single(bits))
				mask = haxe.Int64.or(mask, bits);
		}
		for (value in declaration.values ?? [])
			if (!isZero(haxe.Int64.and(code(typer, declaration, value, bitsType), complement(mask))))
				BodyTyper.fail(DiagnosticCode.CONFORMANCE,
					'Flags constant "${declaration.name}.${value.name}" contains bits without a declared single-bit constant',
					value.span);
		session.flagsMasks.set(declaration.name, mask);
	}

	public static function request(session:TypingSession, owner:String, method:String, span:SourceSpan):String {
		var name = PREFIX + owner + ":" + method;
		session.requestHelper(FlagsHelper(name, {
			owner: owner,
			method: method,
			span: span
		}));
		return name;
	}

	public static function generate(session:TypingSession, typer:BodyTyper,
			generated:Map<String, TypedFunction>):Array<TypedFunction> {
		var pending =
			[for (name in session.programOutput.requests.byKind().flags.keys()) if (!generated.exists(name)) name];
		pending.sort(Reflect.compare);
		var functions:Array<TypedFunction> = [];
		for (name in pending) {
			var fn = session.typeHelper(name, () -> member(session, typer, name));
			generated.set(name, fn);
			functions.push(fn);
		}
		return functions;
	}

	/** The member `name` a `Flags` abstract was asked for. */
	static function member(session:TypingSession, typer:BodyTyper, name:String):TypedFunction {
		var request = session.programOutput.requests.byKind().flags.get(name);
		if (request == null)
			throw new InternalError('Missing Flags helper request "$name"');
		var declaration = session.enumAbstractDecls.get(request.owner);
		if (declaration == null || !conforms(session, declaration))
			throw new InternalError('Missing Flags declaration "${request.owner}"');
		var span = declaration.span,
			method = request.method,
			bitsType = storage(typer, declaration),
			info = signature(request.owner, method, bitsType),
			valueLocal = new TypedLocal("value"),
			flagLocal = new TypedLocal("flag"),
			arguments:Array<TypedArgument> = [for (i in 0...info.arguments.length) {
				local: i == 0 ? valueLocal : flagLocal, type: info.arguments[i]
			}],
			statements:Array<TypedStatement> = [];
		function expression(kind:TypedExpressionKind, type:CompilerType):TypedExpression
			return new TypedExpression(kind, type, span);
		function integer(value:haxe.Int64):TypedExpression
			return bitsType.match(TInt64) ? expression(TInt64Literal(value.high, value.low),
				TInt64) : expression(TIntLiteral(haxe.Int64.toInt(value)), TInt);
		function small(value:Int):TypedExpression
			return integer(haxe.Int64.ofInt(value));
		function text(value:String):TypedExpression
			return expression(TStringLiteral(value), TString);
		function binary(kind:TypedExpressionKind):TypedExpression
			return expression(kind, bitsType);
		function boolean(kind:TypedExpressionKind):TypedExpression
			return expression(kind, TBool);
		function equal(a:TypedExpression, b:TypedExpression):TypedExpression
			return boolean(TEqual(a, b));
		function not(value:TypedExpression):TypedExpression
			return boolean(TNot(value));
		final ownerId = DeclarationId.of(request.owner);
		function wrap(value:TypedExpression):TypedExpression
			return expression(TAbiCast(value), TAbstract(ownerId, [], bitsType));
		var input = method == "empty" ? small(0) : expression(TLocal(valueLocal), info.arguments[0]),
			bits = method == "fromRaw" ? input : expression(TAbiCast(input), bitsType),
			flag = expression(TAbiCast(expression(TLocal(flagLocal),
				TAbstract(DeclarationId.of(request.owner), [], bitsType))), bitsType),
			result:Null<TypedExpression> = null;
		switch method {
			case "empty":
				result = wrap(small(0));
			case "rawValue":
				result = bits;
			case "isEmpty":
				result = equal(bits, small(0));
			case "isSingle":
				result = boolean(TAnd(not(equal(bits, small(0))),
					equal(binary(TBitAnd(bits, binary(TSub(bits, small(1))))), small(0))));
			case "contains":
				result = equal(binary(TBitAnd(bits, flag)), flag);
			case "insert", "$or":
				result = wrap(binary(TBitOr(bits, flag)));
			case "remove":
				result = wrap(binary(TBitAnd(bits, binary(TBitXor(flag, small(-1))))));
			case "$and":
				result = wrap(binary(TBitAnd(bits, flag)));
			case "fromRaw":
				var mask = session.flagsMasks.get(request.owner);
				if (mask == null) {
					validate(session, typer, declaration);
					mask = session.flagsMasks.get(request.owner);
				}
				if (mask == null)
					throw new InternalError("Flags mask was not validated");
				statements.push(TIf(not(equal(binary(TBitAnd(bits, integer(complement(mask)))), small(0))),
					[TThrow(text('Unknown bits in ${request.owner}.fromRaw'), span)], [], span));
				result = wrap(bits);
			case "toString":
				for (value in declaration.values ?? [])
					statements.push(TIf(equal(bits, integer(code(typer, declaration, value, bitsType))),
						[TReturn(text(request.owner + "." + value.name), span)],
						[], span));
				statements.push(TIf(equal(bits, small(0)), [TReturn(text(request.owner + "[]"), span)], [],
					span));
				var textLocal = new TypedLocal("text"), firstLocal = new TypedLocal("first");
				statements.push(TVar(textLocal, text(request.owner + "["), span));
				statements.push(TVar(firstLocal, expression(TBoolLiteral(true), TBool), span));
				var seen:Map<String, Bool> = [];
				for (value in declaration.values ?? []) {
					var bit = code(typer, declaration, value, bitsType);
					if (!single(bit) || seen.exists(haxe.Int64.toStr(bit)))
						continue;
					seen.set(haxe.Int64.toStr(bit), true);
					var separator = expression(TConditional(expression(TLocal(firstLocal), TBool),
						text(""),
						text(" | ")), TString),
						combined = expression(TAdd(expression(TLocal(textLocal), TString),
							expression(TAdd(separator, text(value.name)), TString)), TString);
					statements.push(TIf(not(equal(binary(TBitAnd(bits, integer(bit))), small(0))), [
						TAssign(textLocal, combined, span),
						TAssign(firstLocal, expression(TBoolLiteral(false), TBool), span)
					], [], span));
				}
				result = expression(TAdd(expression(TLocal(textLocal), TString), text("]")), TString);
			default:
				throw new InternalError('Unknown Flags helper "$method"');
		}
		if (result == null)
			throw new InternalError("Missing Flags helper result");
		statements.push(TReturn(result, span));
		var fn:TypedFunction = {
			name: name, role: ProviderFunction(TAbstract(DeclarationId.of(request.owner), [], bitsType),
				compiler.core.Provides.ProviderOperations
				.detailed(compiler.core.Provides.ProviderOperation.Flags,
				method)),
			origin: HelperRequests.declarationOrigin(request.owner),
			originKind: Helper,
			owner: null,
			isStatic: true,
			isConstructor: false,
			isInline: true,
			arguments: arguments,
			result: info.result,
			statements: statements,
			cells: [],
			cellCaptures: [],
			span: span
		};
		return fn;
	}
}
