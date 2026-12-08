package compiler.types.typing;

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

/** Closed integer sets have value-returning operations; no reader or mutation wrapper is needed. */
@:access(compiler.types.typing.BodyTyper)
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

	public static function signature(owner:String, method:String):{
		arguments:Array<CompilerType>,
		result:CompilerType
	} {
		var value:CompilerType = TAbstract(DeclarationId.of(owner), [], TInt);
		return switch method {
			case "empty": {arguments: [], result: value};
			case "fromRaw": {arguments: [TInt], result: value};
			case "rawValue": {arguments: [value], result: TInt};
			case "isEmpty", "isSingle": {arguments: [value], result: TBool};
			case "contains": {arguments: [value, value], result: TBool};
			case "insert", "remove", "$or", "$and": {arguments: [value, value], result: value};
			case "toString": {arguments: [value], result: TString};
			default: throw new InternalError('Unknown Flags member "$method"');
		};
	}

	static function code(typer:BodyTyper, declaration:AstAbstract,
			value:compiler.syntax.Ast.AstEnumAbstractValue):Int {
		var constant = InlineConstantEvaluator.evaluate(EnumAbstractValues.raw(typer, declaration, value));
		if (constant != null)
			switch constant.expression {
				case TIntLiteral(code):
					return code;
				default:
			}
		throw new compiler.core.Diagnostic
			.CompileError(new compiler.core.Diagnostic(DiagnosticCode.ASSIGNMENT_OR_BINDING,
			"Flags requires compile-time Int constants", value.span));
	}

	static function single(value:Int):Bool
		return value != 0 && (value & (value - 1)) == 0;

	public static function validate(session:TypingSession, typer:BodyTyper, declaration:AstAbstract):Void {
		if (!conforms(session, declaration))
			return;
		if (!compiler.types.TypeRelations.equals(typer.lowerType(declaration.underlying, declaration.span), TInt))
			BodyTyper.fail(DiagnosticCode.CONFORMANCE, "Flags requires an Int enum abstract", declaration.span);
		if (declaration.fromTypes.length != 0 || declaration.toTypes.length != 0)
			BodyTyper.fail(DiagnosticCode.CONFORMANCE,
				"Flags enum abstracts cannot declare implicit from/to conversions",
				declaration.span);
		if (RawEnumGenerator.conforms(session, declaration))
			BodyTyper.fail(DiagnosticCode.CONFORMANCE,
				'Enum "${declaration.name}" has raw values, so it is a closed set, not Flags; declare it as an enum abstract',
				declaration.span);
		var mask = 0;
		for (value in declaration.values) {
			if (isMember(value.name, true) || isMember(value.name, false))
				BodyTyper.fail(DiagnosticCode.DECLARATION_CONFLICT,
					'Constant "${declaration.name}.${value.name}" conflicts with a synthesized Flags member',
					value.span);
			var bits = code(typer, declaration, value);
			if (single(bits))
				mask |= bits;
		}
		for (value in declaration.values)
			if ((code(typer, declaration, value) & ~mask) != 0)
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
			origin: session.generatedFunctionOrigin(),
			span: span
		}));
		return name;
	}

	public static function generate(session:TypingSession, typer:BodyTyper,
			generated:Map<String, TypedFunction>):Array<TypedFunction> {
		var pending = [for (name in session.programOutput.requests.flags.keys()) if (!generated.exists(name)) name];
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
		var request:HelperRequests.MemberHelperRequest = session.programOutput.requests.flags.get(name),
			declaration = session.enumAbstractDecls.get(request.owner);
		if (declaration == null || !conforms(session, declaration))
			throw new InternalError('Missing Flags declaration "${request.owner}"');
		var span = declaration.span,
			method = request.method,
			info = signature(request.owner, method),
			valueLocal = new TypedLocal("value"),
			flagLocal = new TypedLocal("flag"),
			arguments:Array<TypedArgument> = [for (i in 0...info.arguments.length) {
				local: i == 0 ? valueLocal : flagLocal, type: info.arguments[i]
			}],
			statements:Array<TypedStatement> = [];
		function expression(kind:TypedExpressionKind, type:CompilerType):TypedExpression
			return new TypedExpression(kind, type, span);
		function integer(value:Int):TypedExpression
			return expression(TIntLiteral(value), TInt);
		function text(value:String):TypedExpression
			return expression(TStringLiteral(value), TString);
		function binary(kind:TypedExpressionKind):TypedExpression
			return expression(kind, TInt);
		function boolean(kind:TypedExpressionKind):TypedExpression
			return expression(kind, TBool);
		function equal(a:TypedExpression, b:TypedExpression):TypedExpression
			return boolean(TEqual(a, b));
		function not(value:TypedExpression):TypedExpression
			return boolean(TNot(value));
		function wrap(value:TypedExpression):TypedExpression
			return expression(TAbiCast(value), TAbstract(DeclarationId.of(request.owner), [], TInt));
		var input = method == "empty" ? integer(0) : expression(TLocal(valueLocal), info.arguments[0]),
			bits = method == "fromRaw" ? input : expression(TAbiCast(input), TInt),
			flag = expression(TAbiCast(expression(TLocal(flagLocal),
				TAbstract(DeclarationId.of(request.owner), [], TInt))), TInt),
			result:Null<TypedExpression> = null;
		switch method {
			case "empty":
				result = wrap(integer(0));
			case "rawValue":
				result = bits;
			case "isEmpty":
				result = equal(bits, integer(0));
			case "isSingle":
				result = boolean(TAnd(not(equal(bits, integer(0))),
					equal(binary(TBitAnd(bits, binary(TSub(bits, integer(1))))), integer(0))));
			case "contains":
				result = equal(binary(TBitAnd(bits, flag)), flag);
			case "insert", "$or":
				result = wrap(binary(TBitOr(bits, flag)));
			case "remove":
				result = wrap(binary(TBitAnd(bits, binary(TBitXor(flag, integer(-1))))));
			case "$and":
				result = wrap(binary(TBitAnd(bits, flag)));
			case "fromRaw":
				var mask = session.flagsMasks.get(request.owner);
				if (mask == null)
					throw new InternalError("Flags mask was not validated");
				statements.push(TIf(not(equal(binary(TBitAnd(bits, integer(~mask))), integer(0))),
					[TThrow(text('Unknown bits in ${request.owner}.fromRaw'), span)], [], span));
				result = wrap(bits);
			case "toString":
				for (value in declaration.values)
					statements.push(TIf(equal(bits, integer(code(typer, declaration, value))),
						[TReturn(text(request.owner + "." + value.name), span)],
						[], span));
				statements.push(TIf(equal(bits, integer(0)), [TReturn(text(request.owner + "[]"), span)], [],
					span));
				var textLocal = new TypedLocal("text"), firstLocal = new TypedLocal("first");
				statements.push(TVar(textLocal, text(request.owner + "["), span));
				statements.push(TVar(firstLocal, expression(TBoolLiteral(true), TBool), span));
				var seen:Map<Int, Bool> = [];
				for (value in declaration.values) {
					var bit = code(typer, declaration, value);
					if (!single(bit) || seen.exists(bit))
						continue;
					seen.set(bit, true);
					var separator = expression(TConditional(expression(TLocal(firstLocal), TBool),
						text(""),
						text(" | ")), TString),
						combined = expression(TAdd(expression(TLocal(textLocal), TString),
							expression(TAdd(separator, text(value.name)), TString)), TString);
					statements.push(TIf(not(equal(binary(TBitAnd(bits, integer(bit))), integer(0))), [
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
			name: name, role: ProviderFunction(TAbstract(DeclarationId.of(request.owner), [], TInt),
				compiler.core.Provides.ProviderOperations
				.detailed(compiler.core.Provides.ProviderOperation.Flags,
				method)),
			origin: request.origin,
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
