package compiler.types.typing;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.syntax.Ast.AstFieldAccess;
import compiler.syntax.AstExprRef;
import compiler.types.Type.AnonymousField;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.ParameterConversionKind;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.analysis.Scope;

/**
 * Property accessors on anonymous structures (`{ var x(get, never):Int; }`, `{ var x(get, set):Int; }`,
 * `{ var x(default, set):Int; }`, `{ var x(never, set):Int; }`, `{ var x(get, default):Int; }`,
 * `{ var x(dynamic, dynamic):Int; }`), as Haxe 4.3.7 compiles them:
 *
 * - a `get` or `dynamic` read looks up `get_<name>` on the underlying object at run time (`DynamicAccess.field`), calls it
 *   through a dynamic closure call, and casts the result to the field's type;
 * - a `set` or `dynamic` write looks up `set_<name>` on the underlying object, calls it with the value boxed as `Dynamic`,
 *   and (when the assignment is used as a value) casts its return value to the field's type;
 * - a `default` side reads or writes the field directly through `StructureGet`/`StructureSet`;
 * - a `null` or `never` side cannot be read or written ("This expression cannot be accessed for reading" / "writing");
 * - a `final` field cannot be written ("Final anonymous field ... cannot be assigned").
 */
class StructureProperties {
	/** The anonymous field `name` of `type`, or null when `type` is not an anonymous structure or has no such field. */
	public static function find(type:CompilerType, name:String):Null<AnonymousField>
		return switch type {
			case TAnonymous(_, fields):
				var found:Null<AnonymousField> = null;
				for (field in fields)
					if (field.name == name) {
						found = field;
						break;
					}
				found;
			default: null;
		};

	/** The effective read access of a structure field (absent means `DefaultAccess`). */
	public static inline function readAccess(field:AnonymousField):AstFieldAccess
		return field.readAccess ?? DefaultAccess;

	/** The effective write access of a structure field (absent means `NeverAccess` for `isFinal`, else `DefaultAccess`). */
	public static inline function writeAccess(field:AnonymousField):AstFieldAccess {
		if (field.writeAccess != null)
			return field.writeAccess;
		return field.isFinal ? NeverAccess : DefaultAccess;
	}

	/** Whether `field` is a true `final` field (as opposed to a read-only property or `function` field). */
	public static inline function isFinalField(field:AnonymousField):Bool
		return field.isFinal && field.readOnly != true;

	/** Whether reading `field` calls a `get_<name>` accessor at run time. */
	public static inline function callsGetter(field:AnonymousField):Bool
		return switch readAccess(field) {
			case GetAccess, DynamicAccess: true;
			default: false;
		};

	/** Whether writing `field` calls a `set_<name>` accessor at run time. */
	public static inline function callsSetter(field:AnonymousField):Bool
		return switch writeAccess(field) {
			case SetAccess, DynamicAccess: true;
			default: false;
		};

	/** Whether `field` calls an accessor on at least one side. */
	public static inline function hasAccessor(field:AnonymousField):Bool
		return callsGetter(field) || callsSetter(field);

	/** Whether `type` is an anonymous structure whose field `name` calls a getter or setter accessor. */
	public static function hasAccessorFor(type:CompilerType, name:String):Bool {
		var field = find(type, name);
		return field != null && hasAccessor(field);
	}

	/** Whether `field` may be read through the structure. */
	public static inline function canRead(field:AnonymousField):Bool
		return switch readAccess(field) {
			case NullAccess, NeverAccess: false;
			default: true;
		};

	/** Whether `field` may be written through the structure. */
	public static inline function canWrite(field:AnonymousField):Bool
		return !field.isFinal && switch writeAccess(field) {
			case NullAccess, NeverAccess: false;
			default: true;
		};

	/** Rejects reading a field whose read access is `null` or `never`, in Haxe's words. */
	public static function requireRead(field:AnonymousField, span:SourceSpan):Void {
		if (!canRead(field))
			throw new CompileError(new Diagnostic(DiagnosticCode.ANNOTATION_OR_SCHEMA,
				"This expression cannot be accessed for reading", AbstractProperties.nameSpan(span, field.name, true)));
	}

	/** Rejects writing a `final`, `function`, `null`, or `never` field. */
	public static function requireWrite(field:AnonymousField, span:SourceSpan):Void {
		if (isFinalField(field))
			throw new CompileError(new Diagnostic(DiagnosticCode.ANNOTATION_OR_SCHEMA,
				'Final anonymous field "${field.name}" cannot be assigned', span));
		if (!canWrite(field))
			throw new CompileError(new Diagnostic(DiagnosticCode.ANNOTATION_OR_SCHEMA,
				"This expression cannot be accessed for writing",
				AbstractProperties.nameSpan(span, field.name, false)));
	}

	/**
	 * Reads `field` of the structure value `objectId`: checks read permission, and when the read side is `get` or `dynamic`,
	 * invokes `get_<name>()` through `DynamicAccess.field` and casts the result to `field.type`. Returns `TypedExprId.NONE` when
	 * the read side is `default` so the caller uses the normal `KField` path.
	 */
	public static function readId(session:TypingSession, bodyTyper:BodyTyper, b:TypedBodyBuilder,
			objectId:TypedExprId, field:AnonymousField, span:SourceSpan, scope:Scope):TypedExprId {
		requireRead(field, span);
		if (!callsGetter(field))
			return TypedExprId.NONE;
		switch b.exprTypeAt(objectId) {
			case TAnonymous(structureName, _):
				session.monomorphs.noteFieldUse(structureName, field.name);
			default:
		}
		session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.DYNAMIC_ACCESS);
		session.invalidateUnknownCall(scope);
		var checkedId = b.emitCall1("$receiver.checked", objectId, TDynamic, b.exprSpanAt(objectId)),
			calleeId = b.emitCall2(StdlibNames.DYNAMIC_ACCESS_FIELD, checkedId,
				b.emitStringLiteral("get_" + field.name, TString, span), TDynamic, span),
			callId = b.emitClosureCallIds(calleeId, 0, 0, TDynamic, span);
		return fromDynamicId(session, bodyTyper, b, callId, field.type, span);
	}

	/**
	 * Writes `field` of the structure value `objectId`: checks write permission, and when the write side is `set` or `dynamic`,
	 * invokes `set_<name>(value)` through `DynamicAccess.field`. Returns `TypedExprId.NONE` when the write side is `default` so
	 * the caller uses the normal `KFieldAssign` path.
	 */
	public static function writeId(session:TypingSession, bodyTyper:BodyTyper, b:TypedBodyBuilder,
			objectId:TypedExprId, field:AnonymousField, valueExpr:AstExprRef, span:SourceSpan, scope:Scope,
			assigned:Null<AssignedValue>):TypedExprId {
		requireWrite(field, span);
		if (!callsSetter(field))
			return TypedExprId.NONE;
		switch b.exprTypeAt(objectId) {
			case TAnonymous(structureName, _):
				session.monomorphs.noteFieldUse(structureName, field.name);
			default:
		}
		var name = field.name,
			valId = bodyTyper.coerceId(bodyTyper.typeWrittenId(valueExpr, scope, field.type), field.type,
				'field "$name"', DiagnosticCode.ASSIGNMENT_OR_BINDING, Assignment(span));
		if (assigned != null)
			valId = assigned.bindId(b, valId, b.exprTypeAt(valId));
		var dynValId = bodyTyper.coerceId(valId, TDynamic, 'field "$name"');
		session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.DYNAMIC_ACCESS);
		session.invalidateUnknownCall(scope);
		scope.invalidateField(name);
		var checkedId = b.emitCall1("$receiver.checked", objectId, TDynamic, b.exprSpanAt(objectId)),
			calleeId = b.emitCall2(StdlibNames.DYNAMIC_ACCESS_FIELD, checkedId,
				b.emitStringLiteral("set_" + name, TString, span), TDynamic, span),
			argsStart = b.commitExprIds([dynValId]),
			callId = b.emitClosureCallIds(calleeId, argsStart, 1, TDynamic, span);
		if (assigned == null)
			return callId;
		return assigned.setterId(b, fromDynamicId(session, bodyTyper, b, callId, field.type, span));
	}

	/**
	 * Converts the `Dynamic` return value of a structure accessor call to `targetType` without triggering user-level
	 * `W1009` (`dynamic-non-null`) warnings, while still recording structure openings, enum discovery, value-class copies,
	 * and generic parameter elaboration.
	 */
	static function fromDynamicId(session:TypingSession, bodyTyper:BodyTyper, b:TypedBodyBuilder,
			valueId:TypedExprId, targetType:CompilerType, span:SourceSpan):TypedExprId {
		var resolved = compiler.types.Monomorphs.follow(targetType);
		if (resolved.match(TDynamic))
			return valueId;
		session.enumRepresentations.discover(resolved);
		if (TypeRepresentation.mentionsTypeParameter(resolved))
			return b.emitParameterConversionId(valueId, ParameterConversionKind.Cast, resolved, span, false);
		var castId = bodyTyper.elaborateCastId(valueId, resolved, span, false);
		return ValueCopy.bindId(session, b, castId, resolved);
	}
}
