package compiler.types.typing.enums;

import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedStmtId;
import compiler.types.analysis.Scope;
import compiler.types.typing.BodyTyping;
import compiler.types.typing.TypingSession;
import compiler.types.typing.calls.VoidArguments;

/**
 * Haxe's `Type.enumConstructor` and `Type.enumParameters` on a value whose enum type is known where it is typed. They read
 * only the value: its constructor's name, and a new `Array<Dynamic>` of its arguments in declaration order (`[]` for a
 * constructor without any, and `null` for an optional one left out), as HashLink's `Type` makes them. The array is the
 * caller's: writing to it does not change the value.
 *
 * Both are written out where they are called, as a choice on the value's constructor index, so they need no runtime type
 * information and are the same on every backend; inside a generic function an argument of the enum's type parameter is boxed
 * as its representation is, by the elaboration pass. A value of `Dynamic` or `EnumValue` is read at run time, through the
 * enum it holds (`runtime.EnumOf`, `docs/design/TYPE_VALUES.md`).
 */
class EnumReflection {
	/** The enum type of `value`, or null when it is not an enum value; a `Null<E>` value reads as `E`. */
	public static function enumType(type:CompilerType):Null<CompilerType>
		return switch type {
			case TInstance(NominalKind.Enum, _, _): type;
			case TNullable(inner = TInstance(NominalKind.Enum, _, _)): inner;
			default: null;
		};

	/** `Type.enumConstructor(value)`: the name of the constructor `value` was made with. */
	public static function constructorNameId(session:TypingSession, bodyTyper:BodyTyping, valueId:TypedExprId,
			type:CompilerType, scope:Scope, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder,
			cases = declaration(session, type).cases;
		function name(index:Int):TypedExprId
			return b.emitStringLiteral(cases[index].name, TString, span);
		var stmtMark = b.markStmts();
		if (cases.length == 1) {
			b.pushStmt(b.emitExpressionStmtId(valueId, span));
			return b.emitBlockSince(stmtMark, name(0), TString, span);
		}
		var inner = Scope.open(scope),
			index = bindId(bodyTyper, b, inner, "__haxeon_enum_index" + span.file.placeName(span.start),
				b.emitEnumIndexId(valueId, span),
				TInt, span);
		b.pushStmt(index.statement);
		return b.emitBlockSince(stmtMark, chooseId(b, index.local, cases.length, name, TString, span), TString, span);
	}

	/** `Type.enumParameters(value)`: a new array of the arguments `value` was made with, each as `Dynamic`. */
	public static function parametersId(session:TypingSession, bodyTyper:BodyTyping, valueId:TypedExprId,
			type:CompilerType, scope:Scope, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder,
			enumDecl = declaration(session, type),
			result = TArray(TDynamic),
			inner = Scope.open(scope),
			held = bindId(bodyTyper, b, inner, "__haxeon_enum_value" + span.file.placeName(span.start), valueId, type,
				span),
			stmtMark = b.markStmts();
		b.pushStmt(held.statement);
		function arguments(constructor:Int):TypedExprId {
			var parameters = enumDecl.cases[constructor].params,
				valMark = b.markExprs();
			for (field in 0...parameters.length) {
				var parameter = parameters[field],
					semantic = session.representation.enumParameterType(enumDecl.typeParameters, parameter, type);
				// A `Void` payload is stored as nothing (`ProgramFacts.enumVoidPayloads`), so it is no argument here either.
				if (VoidArguments.isVoid(semantic))
					continue;
				var storedId = b.emitEnumFieldId(held.local, constructor, field,
					session.representation.enumStorageType(enumDecl.typeParameters, parameter, type), span);
				b.pushExpr(bodyTyper.coerceId(session.representation.boundaryCastId(b, storedId, semantic), TDynamic,
					"EnumOf.enumParameters argument", DiagnosticCode.ASSIGNMENT_OR_BINDING));
			}
			var count = b.exprStack.length - valMark;
			return b.emitArrayLiteralIds(b.commitExprs(valMark), count, result, span);
		}
		if (enumDecl.cases.length == 1)
			return b.emitBlockSince(stmtMark, arguments(0), result, span);
		var index = bindId(bodyTyper, b, inner, "__haxeon_enum_index" + span.file.placeName(span.start),
			b.emitEnumIndexId(held.local, span), TInt, span);
		b.pushStmt(index.statement);
		return b.emitBlockSince(stmtMark, chooseId(b, index.local, enumDecl.cases.length, arguments, result, span),
			result, span);
	}

	static function declaration(session:TypingSession, type:CompilerType):compiler.syntax.Ast.AstEnum
		return switch type {
			case TInstance(NominalKind.Enum, name, _):
				var found = session.enumDecls.getById(name.symbol);
				if (found == null)
					throw new InternalError('Missing enum declaration "$name"');
				found;
			default: throw new InternalError("Enum reflection of a value that is not an enum");
		};

	/** A local of `inner` holding `valueId`, read as `local`. */
	static function bindId(bodyTyper:BodyTyping, b:TypedBodyBuilder, inner:Scope, name:String, valueId:TypedExprId,
			type:CompilerType, span:SourceSpan):{
				statement:TypedStmtId,
				local:TypedExprId
			} {
		var binding = inner.define(name, type, span);
		bodyTyper.bindCell(binding, type);
		var id = binding.local;
		return {statement: b.emitVarId(id, valueId, span), local: b.emitLocal(id, type, span)};
	}

	/** `of(index)` for the constructor index held by `indexId`, one of `0...count`: the last needs no test. */
	static function chooseId(b:TypedBodyBuilder, indexId:TypedExprId, count:Int, of:(Int) -> TypedExprId,
			type:CompilerType, span:SourceSpan):TypedExprId {
		var chosen = of(count - 1);
		var constructor = count - 2;
		while (constructor >= 0) {
			var matches = b.emitBinary(KEqual, indexId, b.emitIntLiteral(constructor, TInt, span), TBool, span);
			chosen = b.emitConditional(matches, of(constructor), chosen, type, span);
			constructor--;
		}
		return chosen;
	}
}
