package compiler.types.typing;

import compiler.core.QualifiedName;
import compiler.core.Source.SourceSpan;
import compiler.semantic.EnumConstants;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedStmtId;
import std.bytes.Bytes;

/**
 * Records exact parser-captured UTF-8 byte `SourceSpan`s for referenced identifiers into
 * `TypedBodyCold.semanticSpans`. Callers MUST guard calls with `if (session.keepsCheckedBodies)`
 * so normal builds incur zero overhead.
 */
class SemanticSpans {
	/**
	 * Minimal fallback for synthesized AST nodes that lack a parser-recorded `nameSpan` (or bare
	 * `KVariable` nodes whose `exprSpan` is already the identifier token): checks only an exact
	 * leading or trailing match of `name` inside `span` without scanning past whitespace or comments.
	 */
	public static function fallbackIdentSpan(span:SourceSpan, name:String):Null<SourceSpan> {
		var shortName = QualifiedName.last(name);
		if (shortName.isEmpty())
			return null;
		var file = span.file;
		var len = file.utf8LengthAt(span.start, shortName);
		if (len > 0) {
			var end = span.start + len;
			if (end == span.end)
				return span;
			if (end < span.end && (end >= file.bytes.length || !isIdentContinue(file.bytes.get(end))))
				return new SourceSpan(file, span.start, end);
		}
		var nameBytes = utf8ByteLength(shortName);
		var start = span.end - nameBytes;
		if (start >= span.start && start >= 0 && file.utf8LengthAt(start, shortName) == nameBytes
			&& (start == span.start || !isIdentContinue(file.bytes.get(start - 1))))
			return start == span.start ? span : new SourceSpan(file, start, span.end);
		return null;
	}

	/** Records the exact identifier span of a typed variable expression (`KLocal`, `KCaptured`, `KField`, `KStaticField`, `KEnumLiteral`, etc.). */
	public static function recordVariableResult(b:TypedBodyBuilder, id:TypedExprId, writtenName:String,
			span:SourceSpan, ?nameSpan:SourceSpan, ?qualifierSpan:SourceSpan):Void {
		if (id == TypedExprId.NONE || writtenName == "this" || writtenName == "abstract")
			return;
		var innerId = unwrapExpr(b, id);
		var shortName = QualifiedName.last(writtenName);
		var identSpan = nameSpan != null ? nameSpan : fallbackIdentSpan(span, shortName);
		switch b.exprKindAt(innerId) {
			case KLocal | KCaptured | KField | KStaticField | KFunctionRef | KClassRef:
				if (identSpan != null)
					b.recordExprNameSpan(innerId, identSpan);
			case KEnumLiteral:
				if (identSpan != null)
					b.recordEnumCaseSpan(identSpan, b.stringAt(b.exprArg0At(innerId)), b.exprArg1At(innerId));
				if (qualifierSpan != null && b.exprSemanticReferenceAt(innerId) != null)
					b.recordExprNameSpan(innerId, qualifierSpan);
			case KCall | KCNativeCall | KMethodCall | KCollectionCall:
				if (identSpan != null && exprMatchesWrittenName(b, innerId, shortName))
					b.recordExprNameSpan(innerId, identSpan);
			default:
				var semRef = b.exprSemanticReferenceAt(innerId);
				if (semRef != null) {
					var refSpan = nameSpan != null ? nameSpan : fallbackIdentSpan(span, QualifiedName.last(semRef));
					if (refSpan != null)
						b.recordExprNameSpan(innerId, refSpan);
				}
		}
	}

	/** Records the exact member-name span of a `Member(obj, name, span)` expression. */
	public static function recordMemberResult(b:TypedBodyBuilder, id:TypedExprId, name:String, span:SourceSpan,
			?nameSpan:SourceSpan, ?qualifierSpan:SourceSpan):Void {
		if (id == TypedExprId.NONE)
			return;
		var innerId = unwrapExpr(b, id);
		var identSpan = nameSpan != null ? nameSpan : fallbackIdentSpan(span, name);
		if (identSpan == null)
			return;
		switch b.exprKindAt(innerId) {
			case KEnumLiteral:
				b.recordEnumCaseSpan(identSpan, b.stringAt(b.exprArg0At(innerId)), b.exprArg1At(innerId));
				if (qualifierSpan != null && b.exprSemanticReferenceAt(innerId) != null)
					b.recordExprNameSpan(innerId, qualifierSpan);
			case KField | KPostfixField | KStaticField | KPostfixStaticField | KArrayLength | KStringLength
				| KMethodRef | KFunctionRef | KClassRef:
				b.recordExprNameSpan(innerId, identSpan);
			case KCall | KCNativeCall | KMethodCall | KCollectionCall:
				if (exprMatchesWrittenName(b, innerId, name))
					b.recordExprNameSpan(innerId, identSpan);
			default:
				var semRef = b.exprSemanticReferenceAt(innerId);
				if (semRef != null && QualifiedName.last(semRef) == name)
					b.recordExprNameSpan(innerId, identSpan);
		}
	}

	/** Records the exact method-name span of a `MethodCall(obj, name, args, span)` expression. */
	public static function recordMethodCallResult(b:TypedBodyBuilder, id:TypedExprId, name:String, span:SourceSpan,
			?nameSpan:SourceSpan):Void {
		if (id == TypedExprId.NONE)
			return;
		var innerId = unwrapExpr(b, id);
		var identSpan = nameSpan != null ? nameSpan : fallbackIdentSpan(span, name);
		if (identSpan == null)
			return;
		switch b.exprKindAt(innerId) {
			case KMethodCall | KCollectionCall | KArrayPush | KArrayPop | KArrayUnshift | KArraySort
				| KMapGet | KStringIndexOf | KStringCharAt | KStringCharCodeAt | KStringSubstring
				| KStringFromCharCode | KCall | KCNativeCall:
				b.recordExprNameSpan(innerId, identSpan);
			case KBlockExpression:
				if (b.exprSemanticReferenceAt(innerId) != null)
					b.recordExprNameSpan(innerId, identSpan);
			default:
		}
	}

	/** Records the exact callee-name span of a `Call(name, args, span)` expression. */
	public static function recordCallResult(b:TypedBodyBuilder, id:TypedExprId, writtenName:String, span:SourceSpan,
			?nameSpan:SourceSpan, ?qualifierSpan:SourceSpan):Void {
		if (id == TypedExprId.NONE)
			return;
		var shortName = QualifiedName.last(writtenName);
		if (shortName == "super")
			return;
		var innerId = unwrapExpr(b, id);
		var identSpan = nameSpan != null ? nameSpan : fallbackIdentSpan(span, shortName);
		if (identSpan == null)
			return;
		switch b.exprKindAt(innerId) {
			case KEnumConstruct:
				b.recordEnumCaseSpan(identSpan, b.stringAt(b.exprArg0At(innerId)), b.exprArg1At(innerId));
				if (qualifierSpan != null && b.exprSemanticReferenceAt(innerId) != null)
					b.recordExprNameSpan(innerId, qualifierSpan);
			case KCall | KCNativeCall | KMethodCall | KCollectionCall | KArrayPush | KArrayPop
				| KArrayUnshift | KArraySort | KMapGet | KStringIndexOf | KStringCharAt | KStringCharCodeAt
				| KStringSubstring | KStringFromCharCode:
				b.recordExprNameSpan(innerId, identSpan);
			case KBlockExpression:
				if (b.exprSemanticReferenceAt(innerId) != null)
					b.recordExprNameSpan(innerId, identSpan);
			default:
		}
	}

	/** Records the exact class-name span of `new TypeName(...)`. */
	public static function recordNewResult(b:TypedBodyBuilder, id:TypedExprId, typeName:String, span:SourceSpan,
			?nameSpan:SourceSpan):Void {
		if (id == TypedExprId.NONE)
			return;
		var innerId = unwrapExpr(b, id);
		if (b.exprKindAt(innerId) != KNew)
			return;
		var identSpan = nameSpan != null ? nameSpan : fallbackIdentSpan(span, typeName);
		if (identSpan != null)
			b.recordExprNameSpan(innerId, identSpan);
	}

	/** Records the exact target-type span of `expr is TypeName`. */
	public static function recordTypeTestResult(b:TypedBodyBuilder, id:TypedExprId, typeName:String, span:SourceSpan,
			?nameSpan:SourceSpan):Void {
		if (id == TypedExprId.NONE)
			return;
		var innerId = unwrapExpr(b, id);
		if (b.exprKindAt(innerId) != KTypeTest)
			return;
		var identSpan = nameSpan != null ? nameSpan : fallbackIdentSpan(span, typeName);
		if (identSpan != null)
			b.recordExprNameSpan(innerId, identSpan);
	}

	/** Records the exact identifier span of an assignment or increment statement. */
	public static function recordStmtIdent(b:TypedBodyBuilder, stmtId:TypedStmtId, nameSpan:Null<SourceSpan>):Void {
		if (stmtId == TypedStmtId.NONE || nameSpan == null)
			return;
		switch b.stmtKindAt(stmtId) {
			case SAssign | SCapturedAssign | SIncrement | SCapturedIncrement | SFieldAssign | SStaticFieldAssign:
				b.recordStmtNameSpan(stmtId, nameSpan);
			default:
		}
	}

	static function exprMatchesWrittenName(b:TypedBodyBuilder, id:TypedExprId, writtenName:String):Bool {
		var semRef = b.exprSemanticReferenceAt(id);
		if (semRef != null && QualifiedName.last(semRef) == writtenName)
			return true;
		return switch b.exprKindAt(id) {
			case KMethodCall:
				var m = b.stringAt(b.exprArg1At(id));
				var c = EnumConstants.constantOf(m);
				QualifiedName.last(c == null ? m : c) == writtenName;
			case KCollectionCall:
				b.stringAt(b.exprArg1At(id)) == writtenName;
			case KCall | KCNativeCall:
				var m = b.stringAt(b.exprArg0At(id));
				if (m == "__iterator_new" && writtenName == "iterator")
					true;
				else {
					var c = EnumConstants.constantOf(m);
					QualifiedName.last(c == null ? m : c) == writtenName;
				}
			default: false;
		};
	}

	static function unwrapExpr(b:TypedBodyBuilder, id:TypedExprId):TypedExprId {
		while (true) {
			switch b.exprKindAt(id) {
				case KCast | KAbiCast | KParameterConversion | KNoReturn | KNullableWrap:
					id = b.exprArg0At(id);
				case KParameterOperation if (b.exprAuxAt(id) == 1):
					var op = b.exprParamOpAt(id);
					if (op != null && (op.match(Represented(_)) || op.match(GenericCall(_))))
						id = b.poolAt(b.exprArg1At(id));
					else
						return id;
				default:
					return id;
			}
		}
	}

	static inline function utf8ByteLength(text:String):Int
		return text.byteLength();

	static inline function isIdentContinue(ch:Int):Bool
		return (ch >= 'a'.code && ch <= 'z'.code) || (ch >= 'A'.code && ch <= 'Z'.code)
			|| (ch >= '0'.code && ch <= '9'.code) || ch == '_'.code || ch >= 0x80;
}
