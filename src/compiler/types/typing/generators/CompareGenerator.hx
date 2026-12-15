package compiler.types.typing.generators;

import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.typing.BodyTyper;
import compiler.types.typing.DiffIntrinsics;
import compiler.types.typing.HelperNames;
import compiler.types.typing.HelperRequests.EqualityRequest;
import compiler.types.typing.HelperRequests;
import compiler.types.typing.TypingSession;
import compiler.types.typing.calls.VoidArguments;
import compiler.types.typing.enums.EnumConformanceMethods;

/**
 * Emits the one order (`Comparable`) of each type a `Comparison.compare` reaches: a helper taking two values of the type and
 * answering negative, 0 or positive. A struct compares its fields in the order they are declared and an enum its cases in
 * the order they are declared, then their payloads; a type that writes `compare(other):Int` is ordered by it. A Float NaN
 * comes after every number and equals itself, so the order is total; `null` comes before every value.
 */
@:nullSafety(Strict)
class CompareGenerator {
	public static inline final COMPARE_PREFIX = "$compare$value:";

	public static function compareName(type:CompilerType):String
		return HelperNames.nameOf(COMPARE_PREFIX, type);

	/** Requests the helper ordering values of `type`, and returns the type it is keyed by (see `HashGenerator.request`). */
	public static function request(session:TypingSession, type:CompilerType, span:SourceSpan):CompilerType {
		type = session.helperType(type);
		var name = session.helperNames.named(COMPARE_PREFIX, type);
		session.requestHelper(CompareHelper(name, {type: type, span: span}));
		return type;
	}

	/**
	 * Requests the helper ordering values of `type` and returns its name, for a call of it: once the type variables `type`
	 * mentions are filled (`TypingSession.representedName`), so the helper is the one for the type the values end with.
	 */
	public static function requestName(session:TypingSession, type:CompilerType, span:SourceSpan):String
		return session.representedName(type,
			known -> session.helperNames.named(COMPARE_PREFIX, request(session, known, span)));

	public static function generate(session:TypingSession):Array<TypedFunction> {
		var generated:Map<String, TypedFunction> = [];
		var builder = new TypedBodyBuilder();
		while (true) {
			var pending =
				[for (name in session.programOutput.requests.byKind().compares.keys()) if (!generated.exists(name))
				name];
			if (pending.length == 0)
				break;
			pending.sort(Reflect.compare);
			for (name in pending) {
				var requested = session.programOutput.requests.byKind().compares.get(name);
				if (requested == null)
					throw new InternalError('Missing compare-generation request "$name"');
				var kept = session.keptHelper(name,
					session.helperSpan(requested.type, requested.span));
				if (kept != null && EnumConformanceMethods.method(session, requested.type, "compare") == null) {
					generated.set(name, kept);
					continue;
				}
				var context = session.enterHelperBody(name, requested.type, "$compare");
				try {
					generated.set(name, compareFunction(session, requested, builder));
					session.leaveBody(context);
				} catch (error:haxe.Exception) {
					builder.abort();
					session.leaveBody(context);
					throw error;
				}
			}
		}
		builder.release();
		var names = [for (name in generated.keys()) name];
		names.sort(Reflect.compare);
		return [for (name in names) generated.get(name) ?? throw new InternalError('Missing generated compare helper "$name"')];
	}

	static function compareFunction(session:TypingSession, req:EqualityRequest, b:TypedBodyBuilder):TypedFunction {
		var leftLocal = new TypedLocal("left");
		var rightLocal = new TypedLocal("right");
		var type = req.type,
			span = session.helperSpan(type, req.span);
		b.begin();
		var leftId = b.emitLocal(leftLocal, type, span),
			rightId = b.emitLocal(rightLocal, type, span),
			rootMark = b.markStmts();
		inline function int(value:Int):TypedExprId
			return b.emitIntLiteral(value, TInt, span);
		switch type {
			case TInt, TNativeScalar(_) if (!isFloating(type)):
				var a = b.emitCastId(leftId, TInt, span), bVal = b.emitCastId(rightId, TInt, span);
				emitOrderStatements(b, a, bVal, span);
			case TBool:
				emitOrderStatements(b, boolAsInt(b, leftId, span), boolAsInt(b, rightId, span), span);
			case TInt64:
				b.pushStmt(b.emitReturnId(b.emitCall2(StdlibNames.INT64_COMPARE, leftId, rightId, TInt, span), span));
			case TFloat | TNativeScalar(_):
				var a = b.emitCastId(leftId, TFloat, span),
					bVal = b.emitCastId(rightId, TFloat, span),
					aNaN = b.emitUnary(KNot, b.emitBinary(KEqual, a, a, TBool, span), TBool, span),
					bNaN = b.emitUnary(KNot, b.emitBinary(KEqual, bVal, bVal, TBool, span), TBool, span);
				// NaN after every number and equal to itself: the order stays total.
				b.pushStmt(b.emitIfSingle(aNaN,
					b.emitReturnId(b.emitConditional(bNaN, int(0), int(1), TInt, span), span), span));
				b.pushStmt(b.emitIfSingle(bNaN, b.emitReturnId(int(-1), span), span));
				emitOrderStatements(b, a, bVal, span);
			case TString:
				emitStringStatements(b, leftId, rightId, span);
			case TAbstract(_, _, representation):
				request(session, representation, req.span);
				b.pushStmt(b.emitReturnId(call(b, representation, b.emitCastId(leftId, representation, span),
					b.emitCastId(rightId, representation, span), span), span));
			case TNullable(element):
				var nil = b.emitNullableWrapId(b.emitNullLiteral(TNull, span), type, span),
					leftAbsent = b.emitBinary(KEqual, leftId, nil, TBool, span),
					rightAbsent = b.emitBinary(KEqual, rightId, nil, TBool, span);
				request(session, element, req.span);
				b.pushStmt(b.emitIfSingle(leftAbsent,
					b.emitReturnId(b.emitConditional(rightAbsent, int(0), int(-1), TInt, span), span), span));
				b.pushStmt(b.emitIfSingle(rightAbsent, b.emitReturnId(int(1), span), span));
				b.pushStmt(b.emitReturnId(call(b, element, b.emitCastId(leftId, element, span),
					b.emitCastId(rightId, element, span), span), span));
			case TInstance(NominalKind.Enum, name, _):
				var declaration = session.enumDecls.getById(name.symbol);
				if (declaration == null)
					BodyTyper.fail(DiagnosticCode.CONFORMANCE,
						'Cannot synthesize Comparable for "$name": declaration is unavailable', req.span);
				if (EnumConformanceMethods.method(session, type, "compare") != null) {
					// The enum's own method is a shared helper of its own, asked for as any code calling it asks.
					EnumConformanceMethods.request(session, type, "compare", req.span);
					b.pushStmt(b.emitReturnId(b.emitCall2(EnumConformanceMethods.name(type, "compare"), leftId,
						rightId, TInt, span), span));
				} else {
					var leftIndex = b.emitEnumIndexId(leftId, span),
						rightIndex = b.emitEnumIndexId(rightId, span);
					var diffMark = b.markStmts();
					emitOrderStatements(b, leftIndex, rightIndex, span);
					var diffCount = b.stmtStack.length - diffMark,
						diffStart = b.commitStmts(diffMark);
					b.pushStmt(b.emitIfId(b.emitUnary(KNot, b.emitBinary(KEqual, leftIndex, rightIndex, TBool, span),
						TBool, span), diffStart, diffCount, 0, 0, span));
					for (constructorIndex in 0...declaration.cases.length) {
						var constructor = declaration.cases[constructorIndex],
							bodyMark = b.markStmts();
						for (fieldIndex in 0...constructor.params.length) {
							var parameter = constructor.params[fieldIndex],
								fieldType = session.representation.enumParameterType(declaration.typeParameters,
									parameter,
									type);
							// A `Void` payload is the unit value: every two are equal.
							if (VoidArguments.isVoid(fieldType))
								continue;
							var storageType = session.representation.enumStorageType(declaration.typeParameters,
								parameter, type);
							function payload(valueId:TypedExprId):TypedExprId
								return session.representation.boundaryCastId(b,
									b.emitEnumFieldId(valueId, constructorIndex, fieldIndex, storageType, span),
									fieldType);
							request(session, fieldType, parameter.span);
							emitFieldStep(b, bodyMark, call(b, fieldType, payload(leftId), payload(rightId), span),
								span);
						}
						if (b.stmtStack.length == bodyMark)
							continue;
						b.pushStmt(b.emitReturnId(int(0), span));
						var bodyCount = b.stmtStack.length - bodyMark,
							bodyStart = b.commitStmts(bodyMark);
						b.pushStmt(b.emitIfId(b.emitBinary(KEqual, leftIndex, int(constructorIndex), TBool, span),
							bodyStart, bodyCount, 0, 0, span));
					}
					b.pushStmt(b.emitReturnId(int(0), span));
				}
			case TInstance(NominalKind.Class, name, _) if (session.relations.isStruct(type)):
				var declaration = session.classDecls.getById(name.symbol);
				if (declaration == null)
					BodyTyper.fail(DiagnosticCode.CONFORMANCE,
						'Cannot synthesize Comparable for "$name": declaration is unavailable', req.span);
				var custom = DiffIntrinsics.conformanceMethod(session, type, "compare");
				if (custom != null) {
					var receiver = b.emitCastId(leftId, custom.type, span);
					b.pushStmt(b.emitReturnId(b.emitMethodCall1(receiver, custom.declaration.name + ".compare",
						rightId, TInt, span), span));
				} else {
					for (entry in DiffIntrinsics.conformanceFields(session, type)) {
						var field = entry.field,
							fieldType = entry.type,
							physical = session.representation.resolveField(type, field.name, field.span).physical;
						function fieldOf(valueId:TypedExprId):TypedExprId
							return session.representation.boundaryCastId(b,
								b.emitField(valueId, field.name, physical, span), fieldType);
						request(session, fieldType, field.span);
						emitFieldStep(b, rootMark, call(b, fieldType, fieldOf(leftId), fieldOf(rightId), span), span);
					}
					b.pushStmt(b.emitReturnId(int(0), span));
				}
			default:
				BodyTyper.fail(DiagnosticCode.CONFORMANCE,
					'Cannot synthesize Comparable for type "${compiler.semantic.SemanticSignature.display(type)}"',
					req.span);
		}
		var rootCount = b.stmtStack.length - rootMark,
			rootStart = b.commitStmts(rootMark),
			finished = b.finishForSession(rootStart, rootCount, session.keepsCheckedBodies);
		return {
			name: compareName(type),
			role: ProviderFunction(type, Compare),
			origin: HelperRequests.subjectOrigin(req.type),
			originKind: Helper,
			typeArguments: null,
			owner: null,
			isStatic: true,
			isConstructor: false,
			arguments: [{local: leftLocal, type: type}, {local: rightLocal, type: type}],
			result: TInt,
			statements: finished.statements,
			body: finished.body,
			cells: [],
			cellCaptures: [],
			span: span
		};
	}

	static function isFloating(type:CompilerType):Bool
		return switch type {
			case TNativeScalar(name): name == "f32";
			default: false;
		};

	/** `-1`, `1` or `0` as `a` comes before, after or with `b`, for values `<` orders. */
	static function emitOrderStatements(b:TypedBodyBuilder, aId:TypedExprId, bId:TypedExprId, span:SourceSpan):Void {
		inline function int(value:Int):TypedExprId
			return b.emitIntLiteral(value, TInt, span);
		b.pushStmt(b.emitIfSingle(b.emitBinary(KLess, aId, bId, TBool, span), b.emitReturnId(int(-1), span), span));
		b.pushStmt(b.emitReturnId(b.emitConditional(b.emitBinary(KLess, bId, aId, TBool, span), int(1), int(0), TInt,
			span), span));
	}

	static function boolAsInt(b:TypedBodyBuilder, valueId:TypedExprId, span:SourceSpan):TypedExprId
		return b.emitConditional(valueId, b.emitIntLiteral(1, TInt, span), b.emitIntLiteral(0, TInt, span), TInt, span);

	/** Compares one field: a difference is the answer, else the next field decides. */
	static function emitFieldStep(b:TypedBodyBuilder, blockMark:Int, comparedId:TypedExprId, span:SourceSpan):Void {
		var held = new TypedLocal("$compare-field" + (b.stmtStack.length - blockMark)),
			localId = b.emitLocal(held, TInt, span);
		b.pushStmt(b.emitVarId(held, comparedId, span));
		b.pushStmt(b.emitIfSingle(b.emitUnary(KNot,
			b.emitBinary(KEqual, localId, b.emitIntLiteral(0, TInt, span), TBool, span), TBool, span),
			b.emitReturnId(localId, span), span));
	}

	/** Strings by their code units, in order; a prefix comes first. */
	static function emitStringStatements(b:TypedBodyBuilder, leftId:TypedExprId, rightId:TypedExprId,
			span:SourceSpan):Void {
		var indexLocal = new TypedLocal("$compare-index");
		var limitLocal = new TypedLocal("$compare-limit");
		inline function int(value:Int):TypedExprId
			return b.emitIntLiteral(value, TInt, span);
		var leftLength = b.emitStringLength(leftId, span),
			rightLength = b.emitStringLength(rightId, span),
			index = b.emitLocal(indexLocal, TInt, span),
			leftCode = b.emitBinary(KStringCharCodeAt, leftId, index, TInt, span),
			rightCode = b.emitBinary(KStringCharCodeAt, rightId, index, TInt, span),
			shorter = b.emitConditional(b.emitBinary(KLess, leftLength, rightLength, TBool, span), leftLength,
				rightLength, TInt, span),
			limit = b.emitLocal(limitLocal, TInt, span);
		b.pushStmt(b.emitVarId(limitLocal, shorter, span));
		b.pushStmt(b.emitVarId(indexLocal, int(0), span));
		var loopMark = b.markStmts();
		var diffMark = b.markStmts();
		emitOrderStatements(b, leftCode, rightCode, span);
		var diffCount = b.stmtStack.length - diffMark,
			diffStart = b.commitStmts(diffMark);
		b.pushStmt(b.emitIfId(b.emitUnary(KNot, b.emitBinary(KEqual, leftCode, rightCode, TBool, span), TBool, span),
			diffStart, diffCount, 0, 0, span));
		b.pushStmt(b.emitAssignId(indexLocal, b.emitBinary(KAdd, index, int(1), TInt, span), span));
		var loopCount = b.stmtStack.length - loopMark,
			loopStart = b.commitStmts(loopMark);
		b.pushStmt(b.emitWhileId(b.emitBinary(KLess, index, limit, TBool, span), loopStart, loopCount, span));
		emitOrderStatements(b, leftLength, rightLength, span);
	}

	static function call(b:TypedBodyBuilder, type:CompilerType, leftId:TypedExprId, rightId:TypedExprId,
			span:SourceSpan):TypedExprId
		return b.emitCall2(compareName(type), leftId, rightId, TInt, span);
}
