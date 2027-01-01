package compiler.types.typing.enums;

import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedLocal;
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

	/** The call that converts `valueId`, of an enum type or a nullable one (`prints`), to a String. */
	public static function callId(session:TypingSession, b:TypedBodyBuilder, valueId:TypedExprId):TypedExprId {
		var span = b.exprSpanAt(valueId);
		var name = requestName(session, b.exprTypeAt(valueId), span);
		return b.emitCall1(name, valueId, TString, span);
	}

	/**
	 * Requests the helper printing values of `type` and returns its name: once the type variables `type` mentions are filled
	 * (`TypingSession.representedName`), so the helper is the one for the type the values end with.
	 */
	static function requestName(session:TypingSession, type:CompilerType, span:SourceSpan):String
		return session.representedName(type, known -> session.helperNames.named(PREFIX, request(session, known,
			span)));

	/** Requests the helper printing values of `type`, and returns the type it is keyed by. */
	static function request(session:TypingSession, type:CompilerType,
			span:SourceSpan):CompilerType {
		type = session.helperType(type);
		session.requestHelper(EnumTextHelper(session.helperNames.named(PREFIX, type),
			{type: type, span: span}));
		return type;
	}

	public static function generate(session:TypingSession):Array<TypedFunction> {
		if (compiler.core.Maps.isEmpty(session.programOutput.requests.byKind().enumTexts))
			return [];
		var generated:Map<String, TypedFunction> = [],
			b = new TypedBodyBuilder();
		while (true) {
			var pending = [
				for (name in session.programOutput.requests.byKind().enumTexts.keys())
					if (!generated.exists(name)) name
			];
			if (pending.length == 0)
				break;
			std.Comparison.sort(pending);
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
					generated.set(name, textFunction(session, name, request, b));
					session.leaveBody(context);
				} catch (error:Exception) {
					session.leaveBody(context);
					throw error;
				}
			}
		}
		var names = [for (name in generated.keys()) name];
		std.Comparison.sort(names);
		return [for (name in names) generated.get(name)
			?? throw new InternalError('Missing generated enum text helper "$name"')];
	}

	static function textFunction(session:TypingSession, name:String, req:EqualityRequest,
			b:TypedBodyBuilder):TypedFunction {
		var valueLocal = new TypedLocal("value"),
			type = req.type,
			span = session.helperSpan(type, req.span);
		b.begin();
		var rootMark = b.markStmts(),
			valueId = b.emitLocal(valueLocal, type, span);
		function text(content:String):TypedExprId
			return b.emitStringLiteral(content, TString, span);
		function join(left:TypedExprId, right:TypedExprId):TypedExprId
			return b.emitBinary(KAdd, left, right, TString, span);
		// The helper's own span, never that of whichever code asked for it first: the helper is the same whoever asks.
		function print(fieldId:TypedExprId):TypedExprId {
			var fieldType = b.exprTypeAt(fieldId);
			return prints(session, fieldType)
				? b.emitCall1(session.helperNames.named(PREFIX, request(session, fieldType, span)), fieldId, TString,
				span)
				: b.emitCall1("__std_string", b.emitToDynamicId(fieldId, span), TString, span);
		}
		switch type {
			case TNullable(element):
				var nilId = b.emitNullableWrapId(b.emitNullLiteral(TNull, span), type, span);
				b.pushStmt(b.emitIfSingle(b.emitBinary(KEqual, valueId, nilId, TBool, span),
					b.emitReturnId(text("null"), span), span));
				b.pushStmt(b.emitReturnId(print(b.emitCastId(valueId, element, span)), span));
			case TInstance(NominalKind.Enum, enumName, _):
				var declaration = session.enumDecls.getById(enumName.symbol);
				if (declaration == null)
					throw new InternalError('Enum text cannot resolve enum "$enumName"');
				var indexId = b.emitEnumIndexId(valueId, span);
				for (caseIndex in 0...declaration.cases.length) {
					var constructor = declaration.cases[caseIndex], lineId = text(constructor.name), printed = 0;
					for (fieldIndex in 0...constructor.params.length) {
						var parameter = constructor.params[fieldIndex],
							fieldType = session.representation.enumParameterType(declaration.typeParameters, parameter,
								type);
						// A `Void` argument has no storage, so the runtime prints none.
						if (VoidArguments.isVoid(fieldType))
							continue;
						var storageType = session.representation.enumStorageType(declaration.typeParameters, parameter,
							type),
							fieldId = session.representation.boundaryCastId(b,
								b.emitEnumFieldId(valueId, caseIndex, fieldIndex, storageType, span), fieldType);
						lineId = join(join(lineId, text(printed++ == 0 ? "(" : ",")), print(fieldId));
					}
					if (printed > 0)
						lineId = join(lineId, text(")"));
					var selectedId = b.emitBinary(KEqual, indexId, b.emitIntLiteral(caseIndex, TInt, span), TBool,
						span);
					b.pushStmt(caseIndex == declaration.cases.length - 1
						? b.emitReturnId(lineId, span)
						: b.emitIfSingle(selectedId, b.emitReturnId(lineId, span), span));
				}
				if (declaration.cases.length == 0)
					b.pushStmt(b.emitReturnId(text(""), span));
			default:
				throw new InternalError('Enum text of a value that is no enum: "${compiler.semantic.SemanticSignature.display(type)}"');
		}
		var rootCount = b.stmtStack.length - rootMark,
			rootStart = b.commitStmts(rootMark),
			compactBody = b.finishDirect(rootStart, rootCount);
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
			body: compactBody,
			cells: [],
			cellCaptures: [],
			span: span
		};
	}
}
