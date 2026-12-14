package compiler.types.typing.enums;

import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.typing.HelperRequests.EqualityRequest;
import compiler.types.typing.HelperRequests;
import compiler.types.typing.TypingSession;
import compiler.types.typing.calls.VoidArguments;

/**
 * Generates the text of an enum value whose enum is known, for string conversion (`StringConversion`): its case's name, and
 * after it, when the case has arguments, each argument as the runtime prints it, between parentheses and separated by
 * commas, as the runtime prints the value itself. An argument that is an enum value is printed by its own helper, so neither
 * the value nor an enum it holds is put in `Dynamic`: printing an enum does not keep it from being an inline value.
 */
@:nullSafety(Strict)
class EnumTextGenerator {
	public static inline final PREFIX = "$enum-text:";

	/**
	 * Whether converting a value of `type` to a String calls a helper of this generator: an enum the program declares, or a
	 * nullable one.
	 */
	public static function prints(session:TypingSession, type:CompilerType):Bool
		return switch type {
			case TInstance(NominalKind.Enum, name, _), TNullable(TInstance(NominalKind.Enum, name, _)):
				session.enumDecls.existsById(name.symbol);
			default: false;
		};

	/** The call that converts `value`, of an enum type or a nullable one (`prints`), to a String. */
	public static function call(session:TypingSession, value:TypedExpression):TypedExpression
		return new TypedExpression(TCall(requestName(session, value.type, value.span),
			[value]), TString, value.span);

	/** Columnar version of `call`. */
	public static function callId(session:TypingSession, b:TypedBodyBuilder, valueId:TypedExprId):TypedExprId {
		var span = b.exprSpanAt(valueId);
		var name = requestName(session, b.exprTypeAt(valueId), span);
		var mark = b.markExprs();
		b.pushExpr(valueId);
		var argStart = b.commitExprs(mark);
		return b.emitCallIds(name, argStart, 1, TString, span);
	}

	/**
	 * Requests the helper printing values of `type` and returns its name: once the type variables `type` mentions are filled
	 * (`TypingSession.representedName`), so the helper is the one for the type the values end with.
	 */
	static function requestName(session:TypingSession, type:CompilerType, span:SourceSpan):String
		return session.representedName(type, known -> session.helperNames.named(PREFIX, request(session, known,
			span)));

	/** Requests the helper printing values of `type`, and returns the type it is keyed by. */
	static function request(session:TypingSession, type:CompilerType, span:SourceSpan):CompilerType {
		type = session.helperType(type);
		session.requestHelper(EnumTextHelper(session.helperNames.named(PREFIX, type),
			{type: type, span: span}));
		return type;
	}

	public static function generate(session:TypingSession):Array<TypedFunction> {
		var generated:Map<String, TypedFunction> = [];
		while (true) {
			var pending = [
				for (name in session.programOutput.requests.byKind().enumTexts.keys())
					if (!generated.exists(name)) name
			];
			if (pending.length == 0)
				break;
			pending.sort(Reflect.compare);
			for (name in pending) {
				var request = session.programOutput.requests.byKind().enumTexts.get(name);
				if (request == null)
					throw new InternalError('Missing enum text request "$name"');
				var kept = session.keptHelper(name, session.helperSpan(request.type, request.span));
				if (kept != null) {
					generated.set(name, kept);
					continue;
				}
				var context = session.enterHelperBody(name, request.type, "$enum-text");
				try {
					generated.set(name, textFunction(session, name, request));
					session.leaveBody(context);
				} catch (error:haxe.Exception) {
					session.leaveBody(context);
					throw error;
				}
			}
		}
		var names = [for (name in generated.keys()) name];
		names.sort(Reflect.compare);
		return [for (name in names) generated.get(name) ?? throw new InternalError('Missing generated enum text helper "$name"')];
	}

	static function textFunction(session:TypingSession, name:String, req:EqualityRequest):TypedFunction {
		var valueLocal = new TypedLocal("value");
		var type = req.type,
			span = session.helperSpan(type, req.span),
			value = new TypedExpression(TLocal(valueLocal), type, span),
			statements:Array<TypedStatement> = [];
		function text(content:String):TypedExpression
			return new TypedExpression(TStringLiteral(content), TString, span);
		function join(left:TypedExpression, right:TypedExpression):TypedExpression
			return new TypedExpression(TAdd(left, right), TString, span);
		// The helper's own span, never that of whichever code asked for it first: the helper is the same whoever asks.
		function print(field:TypedExpression):TypedExpression
			return prints(session, field.type)
				? new TypedExpression(TCall(session.helperNames.named(PREFIX, request(session,
				field.type, span)), [field]), TString, span) : new TypedExpression(TCall("__std_string", [
					new TypedExpression(TToDynamic(field), TDynamic, span)
				]), TString, span);
		switch type {
			case TNullable(element):
				var nil = new TypedExpression(TNullableWrap(new TypedExpression(TNullLiteral, TNull, span)), type,
					span);
				statements.push(TIf(new TypedExpression(TEqual(value, nil), TBool, span), [TReturn(text("null"), span)],
					[],
					span));
				statements.push(TReturn(print(new TypedExpression(TCast(value), element, span)), span));
			case TInstance(NominalKind.Enum, enumName, _):
				var declaration = session.enumDecls.getById(enumName.symbol);
				if (declaration == null)
					throw new InternalError('Enum text cannot resolve enum "$enumName"');
				var index = new TypedExpression(TEnumIndex(value), TInt, span);
				for (caseIndex in 0...declaration.cases.length) {
					var constructor = declaration.cases[caseIndex], line = text(constructor.name), printed = 0;
					for (fieldIndex in 0...constructor.params.length) {
						var parameter = constructor.params[fieldIndex],
							fieldType = session.representation.enumParameterType(declaration.typeParameters, parameter,
								type);
						// A `Void` argument has no storage, so the runtime prints none.
						if (VoidArguments.isVoid(fieldType))
							continue;
						var storageType = session.representation.enumStorageType(declaration.typeParameters, parameter,
							type),
							field = session.representation.boundaryCast(new TypedExpression(TEnumField(value, caseIndex,
								fieldIndex), storageType, span), fieldType);
						line = join(join(line, text(printed++ == 0 ? "(" : ",")), print(field));
					}
					if (printed > 0)
						line = join(line, text(")"));
					var selected = new TypedExpression(TEqual(index, new TypedExpression(TIntLiteral(caseIndex), TInt,
						span)), TBool, span);
					statements.push(caseIndex == declaration.cases.length - 1 ? TReturn(line, span) : TIf(selected,
						[TReturn(line, span)], [], span));
				}
				if (declaration.cases.length == 0)
					statements.push(TReturn(text(""), span));
			default:
				throw new InternalError('Enum text of a value that is no enum: "${compiler.semantic.SemanticSignature.display(type)}"');
		}
		return {
			name: name,
			role: ProviderFunction(type, EnumText),
			origin: HelperRequests.subjectOrigin(req.type),
			originKind: Helper,
			typeArguments: null,
			owner: null,
			isStatic: true,
			isConstructor: false,
			arguments: [{local: valueLocal, type: type}],
			result: TString,
			statements: statements,
			cells: [],
			cellCaptures: [],
			span: span
		};
	}
}
