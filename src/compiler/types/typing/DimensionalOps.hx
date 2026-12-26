package compiler.types.typing;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.semantic.SemanticSignature;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.DimensionAlgebra;
import compiler.types.Monomorphs;
import compiler.types.Type.CompilerType;
import compiler.types.Type.DimensionFactor;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedExprKind;
import haxe.ds.ReadOnlyArray;

/**
 * Compile-time F#-lite dimensional algebra over sparse user-declared `(dimId, exp)` vectors:
 *
 * - `+`, `-`, unary `-`, comparisons (`==`, `!=`, `<`, `<=`, `>`, `>=`): require identical dimension vectors.
 * - `*`, `/`: add / subtract dimension vectors componentwise (`Float` / `Int` have empty zero vector).
 * - `sqrt`: requires all exponents even, halving them (compile error on odd exponents).
 * - Zero-vector collapse: empty dimension vector collapses immediately to `Float`.
 * - Canonical alias snap-back: when a resulting dimension vector matches `expectedType`, `preferredAbstract`,
 *   or a unique in-scope dimensional `abstract(Float)`, snaps back to that named abstract with zero casts.
 * - Complete erasure to IEEE-754 `Float64` (`KCast` to/from `TFloat`, which lowers to zero IR instructions).
 */
@:access(compiler.types.typing.BodyTyper)
class DimensionalOps {
	/**
	 * Resolves a resulting canonical sparse dimension vector to:
	 * - `TFloat` if empty (dimensionless collapse);
	 * - `preferredAbstract` if non-null and matching `dims` (preserves operand's named abstract on `+`, `-`, `* scalar`);
	 * - `expectedType` (unwrapping `TNullable`) if it is a named dimensional abstract matching `dims`;
	 * - the unique in-scope named dimensional `abstract(Float)` matching `dims`;
	 * - otherwise anonymous `TQuantity(dims)`.
	 */
	public static function resolveResultType(session:TypingSession, dims:ReadOnlyArray<DimensionFactor>,
			filePath:String,
			expectedType:Null<CompilerType>, ?preferredAbstract:Null<CompilerType>):CompilerType {
		if (dims.length == 0)
			return TFloat;
		if (preferredAbstract != null) {
			var pref = Monomorphs.follow(preferredAbstract);
			switch pref {
				case TAbstract(id, args, TFloat) if (args.length == 0):
					var prefDims = session.declarations.dimensionOfAbstract(id.name);
					if (prefDims != null && DimensionAlgebra.equals(prefDims, dims))
						return pref;
				default:
			}
		}
		if (expectedType != null) {
			var expected = unwrapNullable(Monomorphs.follow(expectedType));
			switch expected {
				case TAbstract(id, args, TFloat) if (args.length == 0):
					var expDims = session.declarations.dimensionOfAbstract(id.name);
					if (expDims != null && DimensionAlgebra.equals(expDims, dims))
						return expected;
				default:
			}
		}
		var matches:Array<String> = [];
		if (session.unitScopes.hasFile(filePath)) {
			for (name in session.unitScopes.dimensionalTypesInFile(filePath)) {
				var candDims = session.declarations.dimensionOfAbstract(name);
				if (candDims != null && DimensionAlgebra.equals(candDims, dims))
					matches.push(name);
			}
		} else {
			for (decl in session.declarations.abstracts.withoutReads())
				if (decl.dimension != null && (decl.span.file.path == filePath || decl.name.indexOf(".") < 0)) {
					var candDims = session.declarations.dimensionOfAbstract(decl.name);
					if (candDims != null && DimensionAlgebra.equals(candDims, dims))
						matches.push(decl.name);
				}
		}
		if (matches.length == 1) {
			var chosen = matches[0];
			var recorder = session.declarations.reads;
			if (recorder != null)
				recorder.read(FactAspect.Shape, chosen);
			return TAbstract(DeclarationId.of(chosen), [], TFloat);
		}
		return TQuantity(dims);
	}

	/** Dimensional `+` and `-`. Returns `TypedExprId.NONE` if neither operand is dimensional. */
	public static function typeAddSubId(session:TypingSession, bodyTyper:BodyTyping, leftId:TypedExprId,
			rightId:TypedExprId, add:Bool, span:SourceSpan, expectedType:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var lt = Monomorphs.follow(b.exprTypeAt(leftId)),
			rt = Monomorphs.follow(b.exprTypeAt(rightId));
		var ld = session.declarations.dimensionOfType(lt),
			rd = session.declarations.dimensionOfType(rt);
		if (ld == null && rd == null)
			return TypedExprId.NONE;
		var verb = add ? "add" : "subtract";
		if (ld == null || rd == null)
			throw error(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION,
				'Cannot $verb ${describeType(session, rt)} ${add ? "to" : "from"} ${describeType(session, lt)} (dimension mismatch)',
				span);
		if (!DimensionAlgebra.equals(ld, rd))
			throw error(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION,
				'Cannot $verb ${describeWithDims(session, rt, rd)} ${add ? "to" : "from"} ${describeWithDims(session, lt, ld)}',
				span);
		var preferred = lt.match(TAbstract(_, _, _)) ? lt : rt.match(TAbstract(_, _, _)) ? rt : null;
		var resultType = resolveResultType(session, ld, span.file.path, expectedType, preferred);
		var leftF = b.emitCastId(leftId, TFloat, span),
			rightF = b.emitCastId(rightId, TFloat, span),
			raw = b.emitBinary(add ? KAdd : KSub, leftF, rightF, TFloat, span);
		return wrapResult(b, raw, resultType, span);
	}

	/** Dimensional `*` and `/`. Returns `TypedExprId.NONE` if neither operand is dimensional. */
	public static function typeMulDivId(session:TypingSession, bodyTyper:BodyTyping, leftId:TypedExprId,
			rightId:TypedExprId, mul:Bool, span:SourceSpan, expectedType:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var lt = Monomorphs.follow(b.exprTypeAt(leftId)),
			rt = Monomorphs.follow(b.exprTypeAt(rightId));
		var ld = session.declarations.dimensionOfType(lt),
			rd = session.declarations.dimensionOfType(rt);
		if (ld == null && rd == null)
			return TypedExprId.NONE;
		var leftDims:ReadOnlyArray<DimensionFactor> = DimensionAlgebra.EMPTY,
			rightDims:ReadOnlyArray<DimensionFactor> = DimensionAlgebra.EMPTY,
			leftF:TypedExprId = TypedExprId.NONE,
			rightF:TypedExprId = TypedExprId.NONE;
		if (ld != null) {
			leftDims = ld;
			leftF = b.emitCastId(leftId, TFloat, span);
		} else if (isScalarFloatCompatible(lt)) {
			leftDims = DimensionAlgebra.EMPTY;
			leftF = bodyTyper.coerceId(leftId, TFloat, "dimensional scalar operand",
				DiagnosticCode.OPERATOR_OR_STRING_CONVERSION);
		} else {
			throw error(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION,
				'Cannot ${mul ? "multiply" : "divide"} ${describeType(session, lt)} and ${describeType(session, rt)}',
				span);
		}
		if (rd != null) {
			rightDims = rd;
			rightF = b.emitCastId(rightId, TFloat, span);
		} else if (isScalarFloatCompatible(rt)) {
			rightDims = DimensionAlgebra.EMPTY;
			rightF = bodyTyper.coerceId(rightId, TFloat, "dimensional scalar operand",
				DiagnosticCode.OPERATOR_OR_STRING_CONVERSION);
		} else {
			throw error(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION,
				'Cannot ${mul ? "multiply" : "divide"} ${describeType(session, lt)} and ${describeType(session, rt)}',
				span);
		}
		var resultDims = mul ? DimensionAlgebra.multiply(leftDims, rightDims)
			: DimensionAlgebra.divide(leftDims, rightDims);
		var preferred:Null<CompilerType> = if (ld != null && rd == null && lt.match(TAbstract(_, _, _))) lt
			else if (rd != null && ld == null && mul && rt.match(TAbstract(_, _, _))) rt
			else null;
		var resultType = resolveResultType(session, resultDims, span.file.path, expectedType, preferred);
		var raw = b.emitBinary(mul ? KMul : KDiv, leftF, rightF, TFloat, span);
		return wrapResult(b, raw, resultType, span);
	}

	/** Dimensional unary `-q`. Returns `TypedExprId.NONE` if `operandId` is not dimensional. */
	public static function typeNegateId(session:TypingSession, bodyTyper:BodyTyping, operandId:TypedExprId,
			span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var vt = Monomorphs.follow(b.exprTypeAt(operandId));
		var dims = session.declarations.dimensionOfType(vt);
		if (dims == null)
			return TypedExprId.NONE;
		var valF = b.emitCastId(operandId, TFloat, span),
			negF = b.emitUnary(KNegate, valF, TFloat, span);
		return wrapResult(b, negF, vt, span);
	}

	/**
	 * Dimensional comparisons (`<`, `<=`, `>`, `>=`, `==`, `!=`).
	 * `operation`: `0` = `<`, `1` = `<=`, `2` = `==` (with `reversed` for `>`/`>=`, and `negate` for `!=`).
	 * Returns `TypedExprId.NONE` if neither operand is dimensional (or if either operand is null/nullable in `==`/`!=`).
	 */
	public static function typeComparisonId(session:TypingSession, bodyTyper:BodyTyping, leftId:TypedExprId,
			rightId:TypedExprId, operation:Int, reversed:Bool, negate:Bool, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var lt = Monomorphs.follow(b.exprTypeAt(leftId)),
			rt = Monomorphs.follow(b.exprTypeAt(rightId));
		if (operation == 2 && (lt.match(TNull | TNullable(_)) || rt.match(TNull | TNullable(_))))
			return TypedExprId.NONE;
		var ld = session.declarations.dimensionOfType(lt),
			rd = session.declarations.dimensionOfType(rt);
		if (ld == null && rd == null)
			return TypedExprId.NONE;
		if (ld == null || rd == null)
			throw error(DiagnosticCode.LOGIC_OR_COMPARISON,
				'Cannot compare ${describeType(session, lt)} and ${describeType(session, rt)} (dimension mismatch)',
				span);
		if (!DimensionAlgebra.equals(ld, rd))
			throw error(DiagnosticCode.LOGIC_OR_COMPARISON,
				'Cannot compare ${describeWithDims(session, lt, ld)} and ${describeWithDims(session, rt, rd)}',
				span);
		var leftF = b.emitCastId(leftId, TFloat, span),
			rightF = b.emitCastId(rightId, TFloat, span);
		if (reversed) {
			var tmp = leftF;
			leftF = rightF;
			rightF = tmp;
		}
		var kind:TypedExprKind = switch operation {
			case 0: KLess;
			case 1: KLessEqual;
			default: KEqual;
		};
		var cmp = b.emitBinary(kind, leftF, rightF, TBool, span);
		return negate ? b.emitUnary(KNot, cmp, TBool, span) : cmp;
	}

	/** Dimensional `sqrt` (`q.sqrt()` or `Math.sqrt(q)`). Fails on any odd exponent. */
	public static function typeSqrtId(session:TypingSession, bodyTyper:BodyTyping, operandId:TypedExprId,
			expectedType:Null<CompilerType>, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var vt = Monomorphs.follow(b.exprTypeAt(operandId));
		var dims = session.declarations.dimensionOfType(vt);
		if (dims == null)
			return TypedExprId.NONE;
		var halved = DimensionAlgebra.sqrt(dims);
		if (halved == null) {
			var odd = DimensionAlgebra.firstOdd(dims);
			var detail = odd == null ? DimensionAlgebra.display(dims)
				: 'odd exponent ${odd.exponent} for dimension ${compiler.core.QualifiedName.last(odd.dimension.name)}';
			throw error(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION,
				'Cannot take sqrt of ${describeType(session, vt)} ($detail)', span);
		}
		var resultType = resolveResultType(session, halved, span.file.path, expectedType, null);
		var valF = b.emitCastId(operandId, TFloat, span);
		var mark = b.markExprs();
		b.pushExpr(valF);
		var argsStart = b.commitExprs(mark);
		var raw = b.emitCallIds("__math_sqrt", argsStart, 1, TFloat, span);
		return wrapResult(b, raw, resultType, span);
	}

	static inline function wrapResult(b:TypedBody.TypedBodyBuilder, rawFloat:TypedExprId, resultType:CompilerType,
			span:SourceSpan):TypedExprId
		return resultType.match(TFloat) ? rawFloat : b.emitCastId(rawFloat, resultType, span);

	static function isScalarFloatCompatible(type:CompilerType):Bool
		return switch type {
			case TFloat | TInt | TNativeScalar("f32"): true;
			default:
				var kind = compiler.types.TypeRelations.integerKind(type);
				kind != null && kind.bits <= 32;
		};

	static function unwrapNullable(type:CompilerType):CompilerType
		return switch type {
			case TNullable(inner): inner;
			default: type;
		};

	static function describeType(session:TypingSession, type:CompilerType):String
		return switch Monomorphs.follow(type) {
			case TQuantity(dims): DimensionAlgebra.display(dims);
			case other: SemanticSignature.display(other);
		};

	static function describeWithDims(session:TypingSession, type:CompilerType,
			dims:ReadOnlyArray<DimensionFactor>):String {
		var shown = describeType(session, type),
			dimText = DimensionAlgebra.display(dims);
		return shown == dimText ? shown : '$shown ($dimText)';
	}

	static function error(code:DiagnosticCode, message:String, span:SourceSpan):CompileError
		return new CompileError(new Diagnostic(code, message, span));
}
