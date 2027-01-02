package compiler.types.typing.calls;

import compiler.syntax.AstExprList;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Diagnostic;
import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.semantic.SemanticSignature;
import compiler.types.Monomorphs;
import compiler.types.StructProperties;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedExprKind;
import compiler.types.TypedBody.TypedStmtId;
import compiler.types.analysis.Scope;
import compiler.types.typing.BodyTyping;
import compiler.types.typing.FlatLayouts;
import compiler.types.typing.FlatLayouts.FlatFieldLayout;
import compiler.types.typing.TypeRepresentation;
import compiler.types.typing.TypingSession;

/**
 * A flat value in `Bytes` (`CallResolver`): `Bytes.sizeOf<T>()` and `Bytes.alignOf<T>()`, its layout's size and alignment,
 * and `bytes.getStruct<T>(pos)` and `bytes.setStruct<T>(pos, value)`, which check the value's range once and then read or
 * write each field at its offset with the Bytes methods, little-endian, a nested struct's fields in place. A flat value is
 * a number, a Bool, a struct whose fields are all flat, for its type arguments when it is generic, or an abstract of one:
 * nothing a collector traces, and the same layout on every target. Where each lies is what `sizeof` says too (`FlatLayouts`).
 * For a type parameter the elaboration pass makes the operation for the type it stands for (`operation`), so the code is plain
 * field and Bytes code on every backend.
 */
class BytesStructCalls {
	static inline final SIZE_OF = StdlibNames.BYTES + ".sizeOf";
	static inline final ALIGN_OF = StdlibNames.BYTES + ".alignOf";

	final calls:CallResolver;
	final session:TypingSession;
	final bodyTyper:BodyTyping;

	public function new(calls:CallResolver, session:TypingSession, bodyTyper:BodyTyping) {
		this.calls = calls;
		this.session = session;
		this.bodyTyper = bodyTyper;
	}

	/** `Bytes.sizeOf<T>()` or `Bytes.alignOf<T>()` (the call of `name`), or `TypedExprId.NONE` for another call. */
	public function typeStaticCallId(name:String, arguments:AstExprList, span:SourceSpan):TypedExprId {
		var operationName = name == SIZE_OF ? "sizeOf" : name == ALIGN_OF ? "alignOf" : null;
		if (operationName == null)
			return TypedExprId.NONE;
		CallArguments.checkExactArity(arguments, 0,
			'Bytes.$operationName expects no arguments, got ${arguments.length}', span);
		return operationId(operationName, writtenType(operationName, null, span), [], span);
	}

	/**
	 * `receiver.getStruct<T>(pos)` or `receiver.setStruct<T>(pos, value)` on `Bytes`, or `Bytes.sizeOf` or `alignOf` read as a
	 * call on the class; `TypedExprId.NONE` for another call.
	 */
	public function typeMethodCallId(receiverId:TypedExprId, name:String, arguments:AstExprList,
			span:SourceSpan, scope:Scope, expectedType:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder;
		// `Bytes.sizeOf()` with no type written is a call on the class, not one of the function `typeStaticCallId` takes.
		if (b.exprKindAt(receiverId) == KClassRef && b.stringAt(b.exprArg0At(receiverId)) == StdlibNames.BYTES
			&& (name == "sizeOf" || name == "alignOf"))
			return typeStaticCallId(StdlibNames.BYTES + "." + name, arguments, span);
		if ((name != "getStruct" && name != "setStruct") || !Monomorphs.follow(b.exprTypeAt(receiverId)).match(TBytes))
			return TypedExprId.NONE;
		var expected = name == "getStruct" ? 1 : 2;
		CallArguments.checkExactArity(arguments, expected,
			'Bytes.$name expects $expected argument${expected == 1 ? "" : "s"}, got ${arguments.length}', span);
		var positionId = bodyTyper.coerceId(bodyTyper.typeArgumentId(arguments, 0, scope, TInt), TInt, "byte position",
			DiagnosticCode.ASSIGNMENT_OR_BINDING);
		if (name == "getStruct")
			return operationId(name, writtenType(name, expectedType, span), [receiverId, positionId], span);
		var written = writtenTypeOrNull(name, span),
			valueId = bodyTyper.typeArgumentId(arguments, 1, scope, written),
			type = written == null ? Monomorphs.follow(b.exprTypeAt(valueId)) : written;
		return operationId(name, type, [
			receiverId,
			positionId,
			bodyTyper.coerceId(valueId, type, "stored struct", DiagnosticCode.ASSIGNMENT_OR_BINDING)
		], span);
	}

	/**
	 * The operation `name` (`sizeOf`, `alignOf`, `getStruct` or `setStruct`) of the flat value `type` on `arguments` (the
	 * bytes, the position and the value stored, as the operation takes them). Of a type parameter it is left to the
	 * elaboration pass, which calls `operation` with the type the parameter stands for.
	 */
	public function operationId(name:String, type:CompilerType, argumentIds:Array<TypedExprId>,
			span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		type = Monomorphs.follow(type);
		if (TypeRepresentation.mentionsTypeParameter(type)) {
			var argsStart = b.commitExprIds(argumentIds);
			return b.emitParameterOperationIds(BytesStruct(name, type), argsStart, argumentIds.length, switch name {
				case "getStruct": type;
				case "setStruct": TVoid;
				default: TInt;
			}, span);
		}
		var layout = flatLayout(name, type, span);
		return switch name {
			case "sizeOf": intId(b, layout.size, span);
			case "alignOf": intId(b, layout.align, span);
			case "getStruct": getStructId(b, type, layout.size, argumentIds[0], argumentIds[1], span);
			case "setStruct": setStructId(b, type, layout.size, argumentIds[0], argumentIds[1], argumentIds[2], span);
			default: throw new InternalError('Unknown Bytes struct operation "$name"');
		};
	}

	function writtenType(name:String, fallback:Null<CompilerType>, span:SourceSpan):CompilerType {
		var written = writtenTypeOrNull(name, span);
		if (written != null)
			return written;
		if (fallback != null && !Monomorphs.isUnbound(Monomorphs.follow(fallback)))
			return fallback;
		throw new CompileError(new Diagnostic(DiagnosticCode.CALL_FORM,
			'Bytes.$name needs its type written: Bytes.$name<T>', span));
	}

	function writtenTypeOrNull(name:String, span:SourceSpan):Null<CompilerType> {
		var substitutions:Map<String, CompilerType> = [];
		return calls.callArguments.bindTypeArguments(name, ["T"], substitutions, span) ? substitutions.get("T") : null;
	}

	/**
	 * The size and alignment of `type`, a flat value; any other type is an error naming why, at `span`, where `name`, an
	 * operation of Bytes, asked for it.
	 */
	function flatLayout(name:String, type:CompilerType, span:SourceSpan):{size:Int, align:Int} {
		var shown = SemanticSignature.display(type),
			held = FlatLayouts.stored(type);
		var check = switch held {
			case TNullable(inner) if (!StructProperties.isTagEnum(session.declarations, held)):
				FlatLayouts.stored(inner);
			default: held;
		};
		if (scalarKind(check) != null)
			return knownLayout(held);
		var declaration = session.flatLayouts.structDeclaration(check);
		if (declaration == null)
			throw new CompileError(new Diagnostic(DiagnosticCode.TYPE_CONSTRAINT,
				'Bytes.$name needs a flat type (a number, a Bool or a struct of them), and $shown is ${kind(check)}',
				span));
		var unsupported = unsupportedField(check, shown, []);
		if (unsupported != null)
			fail(DiagnosticCode.TYPE_CONSTRAINT,
				'Bytes.$name needs a flat type (a number, a Bool or a struct of them), and $shown is not one: field "${unsupported.path}" ${unsupported.reason}',
				span);
		return knownLayout(held);
	}

	/** The layout of `type`, known to be flat. */
	function knownLayout(type:CompilerType):{size:Int, align:Int} {
		var layout = session.flatLayouts.layout(type);
		return layout == null ? throw new InternalError('Flat value has no layout: $type') : {
			size: layout.size,
			align: layout.align
		};
	}

	/** The stored fields of the flat struct `type`, and where each lies. */
	function placedFields(type:CompilerType):Array<FlatFieldLayout> {
		var layout = session.flatLayouts.structLayout(type);
		return layout == null ? throw new InternalError('Flat struct has no layout: $type') : layout.fields;
	}

	/** What `type`, which is not flat, is instead, for the diagnostics. */
	function kind(type:CompilerType):String
		return switch type {
			case TInstance(NominalKind.Class, _, _) if (session.relations.isStruct(type)): "a struct";
			case TInstance(NominalKind.Class, _, _): "a class, whose values are references";
			case TInstance(NominalKind.Enum, _, _): "an enum";
			case TNullable(_): "nullable, so a reference";
			case TAbstract(_, _, _): "a pointer";
			case TString | TBytes | THlBytes | TDynamic | TArray(_) | TMap(_, _) | TFunction(_, _,
				_) | TIterator(_) | TAnonymous(_, _) | TInstance(_, _, _):
				"a reference";
			default: "not one";
		};

	/**
	 * The first field of the struct `type` (at `path`) that is not flat, with the reason, or null when every field is: a
	 * number, a Bool, an abstract of one, a flat struct, or a `Null` of one. `visiting` holds the structs the path is in.
	 */
	function unsupportedField(type:CompilerType, path:String, visiting:Array<String>):Null<{path:String,
		reason:String}> {
		var declaration = session.flatLayouts.structDeclaration(type), key = SemanticSignature.type(type);
		if (declaration == null || visiting.indexOf(key) >= 0)
			return {path: path, reason: "contains itself"};
		for (field in session.flatLayouts.storedFields(type, declaration)) {
			var fieldPath = path + "." + field.name,
				fieldType = FlatLayouts.stored(field.type),
				checkType = switch fieldType {
					case TNullable(inner) if (!StructProperties.isTagEnum(session.declarations, fieldType)):
						FlatLayouts.stored(inner);
					default: fieldType;
				};
			if (scalarKind(checkType) != null)
				continue;
			if (session.flatLayouts.structDeclaration(checkType) == null)
				return {path: fieldPath, reason: 'is ${SemanticSignature.display(field.type)}, ${kind(checkType)}'};
			var nested = unsupportedField(checkType, fieldPath, visiting.concat([key]));
			if (nested != null)
				return nested;
		}
		return null;
	}

	/**
	 * How a number or Bool of `type` is held in bytes, or null for another type: the Bytes methods that
	 * read and write it (a byte, `UInt16`, `Int32`, `Int64`, `Float` or `Double`) and the type they carry.
	 */
	static function scalarKind(type:CompilerType):Null<{read:String, write:String, carrier:CompilerType}>
		return switch type {
			case TBool | TNativeScalar("i8" | "u8"): {read: "get", write: "set", carrier: TInt};
			case TNativeScalar("i16" | "u16"): {read: "getUInt16", write: "setUInt16", carrier: TInt};
			case TInt | TNativeScalar("u32"): {read: "getInt32", write: "setInt32", carrier: TInt};
			case TInt64 | TNativeScalar("u64"): {read: "getInt64", write: "setInt64", carrier: TInt64};
			case TNativeScalar("f32"): {read: "getFloat", write: "setFloat", carrier: TFloat};
			case TFloat: {read: "getDouble", write: "setDouble", carrier: TFloat};
			default: null;
		};

	/** `bytes.getStruct<type>(position)`: the range checked, then a struct made of the fields read. */
	function getStructId(b:TypedBodyBuilder, type:CompilerType, size:Int, bytesId:TypedExprId, positionId:TypedExprId,
			span:SourceSpan):TypedExprId {
		var stmtMark = b.markStmts(),
			bytesLocalId = bindId(b, "bytes", bytesId),
			positionLocalId = bindId(b, "pos", positionId);
		b.pushStmt(rangeCheckId(b, bytesLocalId, positionLocalId, size, span));
		var valueId = readId(b, type, bytesLocalId, positionLocalId, 0, span);
		return b.emitBlockSince(stmtMark, valueId, type, span);
	}

	/** `bytes.setStruct<type>(position, value)`: the range checked, then each field of the value written. */
	function setStructId(b:TypedBodyBuilder, type:CompilerType, size:Int, bytesId:TypedExprId, positionId:TypedExprId,
			valueId:TypedExprId, span:SourceSpan):TypedExprId {
		var stmtMark = b.markStmts(),
			bytesLocalId = bindId(b, "bytes", bytesId),
			positionLocalId = bindId(b, "pos", positionId),
			valueLocalId = bindId(b, "value", valueId);
		b.pushStmt(rangeCheckId(b, bytesLocalId, positionLocalId, size, span));
		writeId(b, type, valueLocalId, bytesLocalId, positionLocalId, 0, span);
		return b.emitBlockSince(stmtMark, b.emitVoidLiteral(TVoid, span), TVoid, span);
	}

	/** A mutable local holding `valueId`, bound by a statement pushed to `b`, with both its local and its read. */
	function bindMutableId(b:TypedBodyBuilder, role:String, valueId:TypedExprId):{local:TypedLocal, expr:TypedExprId} {
		var context = session.currentContext.name,
			local =
				new TypedLocal('$' + 'bytes-struct-$role:$context:${session.counters.nextBuiltinTemporary(context)}'),
			valueSpan = b.exprSpanAt(valueId);
		b.pushStmt(b.emitVarId(local, valueId, valueSpan));
		return {local: local, expr: b.emitLocal(local, b.exprTypeAt(valueId), valueSpan)};
	}

	/** A local holding `valueId`, bound by a statement pushed to `b`, and its read. */
	function bindId(b:TypedBodyBuilder, role:String, valueId:TypedExprId):TypedExprId
		return bindMutableId(b, role, valueId).expr;

	/** Throws, as a Bytes method does, unless the `size` bytes at `positionId` are inside `bytesId`. */
	function rangeCheckId(b:TypedBodyBuilder, bytesId:TypedExprId, positionId:TypedExprId, size:Int,
			span:SourceSpan):TypedStmtId {
		var module = compiler.runtime.PlatformAbi.sourceModule(StdlibNames.BYTES_OUTSIDE_BOUNDS);
		if (module != null)
			session.runtimeDependencyTracker.record(session.currentContext.name, module);
		// `position > length - size` rather than `position + size > length`, which overflows near the largest Int.
		var lengthArgs = b.commitExprIds([bytesId]),
			length = b.emitCallIds("__bytes_length", lengthArgs, 1, TInt, span),
			last = b.emitBinary(KSub, length, intId(b, size, span), TInt, span),
			outside = b.emitBinary(KOr, b.emitBinary(KLess, positionId, intId(b, 0, span), TBool, span),
				b.emitBinary(KLess, last, positionId, TBool, span), TBool, span),
			thrown = b.emitNoReturnId(b.emitCallIds(StdlibNames.BYTES_OUTSIDE_BOUNDS, 0, 0, TVoid, span), span);
		var thenMark = b.markStmts();
		b.pushStmt(b.emitExpressionStmtId(thrown, span));
		var thenStart = b.commitStmts(thenMark);
		return b.emitIfId(outside, thenStart, 1, 0, 0, span);
	}

	/** The value of `type` at `positionId + offset` in `bytesId`; a struct is made by statements pushed to `b`. */
	function readId(b:TypedBodyBuilder, type:CompilerType, bytesId:TypedExprId, positionId:TypedExprId, offset:Int,
			span:SourceSpan):TypedExprId {
		switch type {
			case TAbstract(_, _, representation):
				return b.emitCastId(readId(b, representation, bytesId, positionId, offset, span), type, span);
			default:
		}
		var optional = session.flatLayouts.optionalLayout(type);
		if (optional != null) {
			var result = bindMutableId(b, "opt",
				b.emitNullableWrapId(b.emitNullLiteral(TNull, span), type, span)),
				presentId = b.emitUnary(KNot,
					b.emitBinary(KEqual,
					calls.typedPlatformMethodCallId(bytesId, "get", [atId(b, positionId, offset, span)], span),
					intId(b, 0, span), TBool, span),
					TBool, span),
				thenMark = b.markStmts();
			var innerVal = readId(b, optional.inner, bytesId, positionId, offset + optional.valueOffset, span);
			b.pushStmt(b.emitAssignId(result.local, b.emitNullableWrapId(innerVal, type, span), span));
			var thenCount = b.markStmts() - thenMark, thenStart = b.commitStmts(thenMark);
			b.pushStmt(b.emitIfId(presentId, thenStart, thenCount, 0, 0, span));
			return result.expr;
		}
		var scalar = scalarKind(type);
		if (scalar != null) {
			var carriedId = calls.typedPlatformMethodCallId(bytesId, scalar.read, [atId(b, positionId, offset, span)],
				span);
			return switch type {
				case TBool: b.emitUnary(KNot, b.emitBinary(KEqual, carriedId, intId(b, 0, span), TBool, span), TBool,
					span);
				case TInt | TInt64 | TFloat: carriedId;
				// A narrow integer wraps the bits read to its width, as a cast does; a Float32 was one already.
				default: bodyTyper.elaborateCastId(carriedId, type, span, false);
			};
		}
		var declaration = session.flatLayouts.structDeclaration(type);
		if (declaration == null)
			throw new InternalError('Bytes struct read of a type that is no flat struct: $type');
		var madeId = bindId(b, "made", b.emitNewIds(declaration.name, false, 0, 0, type, span));
		for (field in placedFields(type))
			b.pushStmt(b.emitFieldAssignId(madeId, field.name,
				session.representation.storedFieldId(b, type, field.name,
				readId(b, field.type, bytesId, positionId, offset + field.offset, span), span), span));
		return madeId;
	}

	/** Writes `valueId`, of `type`, at `positionId + offset` in `bytesId`, by statements pushed to `b`. */
	function writeId(b:TypedBodyBuilder, type:CompilerType, valueId:TypedExprId, bytesId:TypedExprId,
			positionId:TypedExprId, offset:Int, span:SourceSpan):Void {
		switch type {
			case TAbstract(_, _, representation):
				writeId(b, representation, b.emitCastId(valueId, representation, span), bytesId, positionId, offset,
					span);
				return;
			default:
		}
		var optional = session.flatLayouts.optionalLayout(type);
		if (optional != null) {
			var localId = bindId(b, "opt", valueId);
			// Always zero the full optional slot (present, padding, payload) so absent values and padding compare byte for byte.
			b.pushStmt(b.emitExpressionStmtId(calls.typedPlatformMethodCallId(bytesId, "fill",
				[atId(b, positionId, offset, span), intId(b, optional.size, span), intId(b, 0, span)], span), span));
			var presentId = b.emitUnary(KNot,
				b.emitBinary(KEqual, localId, b.emitNullableWrapId(b.emitNullLiteral(TNull, span), type, span), TBool,
				span),
				TBool, span),
				thenMark = b.markStmts();
			b.pushStmt(b.emitExpressionStmtId(calls.typedPlatformMethodCallId(bytesId, "set",
				[atId(b, positionId, offset, span), intId(b, 1, span)], span), span));
			writeId(b, optional.inner, b.emitCastId(localId, optional.inner, span), bytesId, positionId,
				offset + optional.valueOffset, span);
			var thenCount = b.markStmts() - thenMark, thenStart = b.commitStmts(thenMark);
			b.pushStmt(b.emitIfId(presentId, thenStart, thenCount, 0, 0, span));
			return;
		}
		var scalar = scalarKind(type);
		if (scalar != null) {
			var carriedId = switch type {
				case TBool: b.emitConditional(valueId, intId(b, 1, span), intId(b, 0, span), TInt, span);
				case TInt | TInt64 | TFloat: valueId;
				// The unsigned 32 and 64-bit integers keep their bits in the signed carrier, as a cast does.
				case TNativeScalar("u32" | "u64"): bodyTyper.elaborateCastId(valueId, scalar.carrier, span, false);
				// The narrow integers and Float32 widen to their carrier with no loss.
				default: bodyTyper.coerceId(valueId, scalar.carrier, "stored struct field",
					DiagnosticCode.ASSIGNMENT_OR_BINDING);
			};
			b.pushStmt(b.emitExpressionStmtId(calls.typedPlatformMethodCallId(bytesId, scalar.write,
				[atId(b, positionId, offset, span), carriedId], span), span));
			return;
		}
		var declaration = session.flatLayouts.structDeclaration(type);
		if (declaration == null)
			throw new InternalError('Bytes struct write of a type that is no flat struct: $type');
		for (field in placedFields(type))
			writeId(b, field.type, fieldId(b, type, field.name, field.type, valueId, span), bytesId, positionId,
				offset + field.offset, span);
	}

	/**
	 * The flat value `type` at the pointer `pointerId`, whose range is the caller's to check. Every scalar of it is read before the
	 * value is made, as making it may collect the memory it is read from.
	 */
	public function pointerLoadId(type:CompilerType, pointerId:TypedExprId, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder,
			stmtMark = b.markStmts(),
			scalars:Array<TypedExprId> = [];
		loadScalars(b, type, bindId(b, "pointer", pointerId), 0, scalars, span);
		scalars.reverse();
		return b.emitBlockSince(stmtMark, makeId(b, type, scalars, span), type, span);
	}

	/** Adds each scalar of `type` at `pointerId + offset` to `scalars`, in field order, those of nested structs in place. */
	function loadScalars(b:TypedBodyBuilder, type:CompilerType, pointerId:TypedExprId, offset:Int,
			scalars:Array<TypedExprId>, span:SourceSpan):Void {
		var held = FlatLayouts.stored(type),
			optional = session.flatLayouts.optionalLayout(held);
		if (optional != null) {
			scalars.push(bindId(b, "present",
				calls.rawMemory.rawPointerOperationId("load",
				[pointerAtId(b, pointerId, TNativeScalar("u8"), offset, span)], span)));
			loadScalars(b, optional.inner, pointerId, offset + optional.valueOffset, scalars, span);
			return;
		}
		if (session.flatLayouts.structDeclaration(held) == null) {
			var isTag = StructProperties.isTagEnum(session.declarations, held),
				loadType = isTag ? TInt : held;
			var loaded = calls.rawMemory.rawPointerOperationId("load",
				[pointerAtId(b, pointerId, loadType, offset, span)], span);
			scalars.push(bindId(b, "scalar", isTag ? b.emitCastId(loaded, held, span) : loaded));
			return;
		}
		for (field in placedFields(held))
			loadScalars(b, field.type, pointerId, offset + field.offset, scalars, span);
	}

	/** A value of `type` of the scalars `loadScalars` read, taken from the end of `scalars`. */
	function makeId(b:TypedBodyBuilder, type:CompilerType, scalars:Array<TypedExprId>, span:SourceSpan):TypedExprId {
		switch type {
			case TAbstract(_, _, representation) if (!StructProperties.isRawPointerType(type)):
				return b.emitCastId(makeId(b, representation, scalars, span), type, span);
			default:
		}
		var optional = session.flatLayouts.optionalLayout(type);
		if (optional != null) {
			var presentVal = scalars.pop()
				?? throw new InternalError('An optional flat value is missing its presence scalar: $type'),
				result = bindMutableId(b, "opt",
					b.emitNullableWrapId(b.emitNullLiteral(TNull, span), type, span)),
				isPresent = b.emitUnary(KNot,
					b.emitBinary(KEqual, b.emitCastId(presentVal, TInt, span), intId(b, 0, span), TBool, span),
					TBool, span),
				thenMark = b.markStmts();
			var innerVal = makeId(b, optional.inner, scalars, span);
			b.pushStmt(b.emitAssignId(result.local, b.emitNullableWrapId(innerVal, type, span), span));
			var thenCount = b.markStmts() - thenMark, thenStart = b.commitStmts(thenMark);
			b.pushStmt(b.emitIfId(isPresent, thenStart, thenCount, 0, 0, span));
			return result.expr;
		}
		var declaration = session.flatLayouts.structDeclaration(type);
		if (declaration == null)
			return scalars.pop() ?? throw new InternalError('A flat struct has fewer scalars than fields: $type');
		var madeId = bindId(b, "made", b.emitNewIds(declaration.name, false, 0, 0, type, span));
		for (field in placedFields(type))
			b.pushStmt(b.emitFieldAssignId(madeId, field.name,
				session.representation.storedFieldId(b, type, field.name, makeId(b, field.type, scalars, span), span),
				span));
		return madeId;
	}

	/** Writes `valueId`, of the flat value `type`, at the pointer `pointerId`, whose range is the caller's to check. */
	public function pointerStoreId(type:CompilerType, pointerId:TypedExprId, valueId:TypedExprId,
			span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder,
			stmtMark = b.markStmts(),
			pointerLocalId = bindId(b, "pointer", pointerId),
			valueLocalId = bindId(b, "value", valueId);
		storeScalars(b, type, valueLocalId, pointerLocalId, 0, span);
		return b.emitBlockSince(stmtMark, b.emitVoidLiteral(TVoid, span), TVoid, span);
	}

	/** Writes each scalar of `valueId`, of `type`, at `pointerId + offset`, by statements pushed to `b`. */
	function storeScalars(b:TypedBodyBuilder, type:CompilerType, valueId:TypedExprId, pointerId:TypedExprId, offset:Int,
			span:SourceSpan):Void {
		switch type {
			case TAbstract(_, _, representation) if (!StructProperties.isRawPointerType(type)):
				storeScalars(b, representation, b.emitCastId(valueId, representation, span), pointerId, offset, span);
				return;
			default:
		}
		var optional = session.flatLayouts.optionalLayout(type);
		if (optional != null) {
			var localId = bindId(b, "opt", valueId);
			zeroPointerBytesId(b, pointerId, offset, optional.size, span);
			var isPresent = b.emitUnary(KNot,
				b.emitBinary(KEqual, localId, b.emitNullableWrapId(b.emitNullLiteral(TNull, span), type, span), TBool,
				span),
				TBool, span),
				thenMark = b.markStmts();
			var oneByte = bodyTyper.elaborateCastId(intId(b, 1, span), TNativeScalar("u8"), span, false);
			b.pushStmt(b.emitExpressionStmtId(calls.rawMemory.rawPointerOperationId("store",
				[pointerAtId(b, pointerId, TNativeScalar("u8"), offset, span), oneByte], span), span));
			storeScalars(b, optional.inner, b.emitCastId(localId, optional.inner, span), pointerId,
				offset + optional.valueOffset, span);
			var thenCount = b.markStmts() - thenMark, thenStart = b.commitStmts(thenMark);
			b.pushStmt(b.emitIfId(isPresent, thenStart, thenCount, 0, 0, span));
			return;
		}
		var declaration = session.flatLayouts.structDeclaration(type);
		if (declaration == null) {
			var isTag = StructProperties.isTagEnum(session.declarations, type),
				storeType = isTag ? TInt : type;
			var storedVal = isTag ? b.emitCastId(valueId, storeType, span) : valueId;
			b.pushStmt(b.emitExpressionStmtId(calls.rawMemory.rawPointerOperationId("store",
				[pointerAtId(b, pointerId, storeType, offset, span), storedVal], span), span));
			return;
		}
		for (field in placedFields(type))
			storeScalars(b, field.type, fieldId(b, type, field.name, field.type, valueId, span), pointerId,
				offset + field.offset, span);
	}

	/** Zeroes `size` bytes at `pointerId + offset`, byte by byte, so absent payloads and padding compare byte for byte. */
	function zeroPointerBytesId(b:TypedBodyBuilder, pointerId:TypedExprId, offset:Int, size:Int,
			span:SourceSpan):Void {
		var zeroByte = bodyTyper.elaborateCastId(intId(b, 0, span), TNativeScalar("u8"), span, false);
		if (size <= 16) {
			for (i in 0...size)
				b.pushStmt(b.emitExpressionStmtId(calls.rawMemory.rawPointerOperationId("store",
					[pointerAtId(b, pointerId, TNativeScalar("u8"), offset + i, span), zeroByte], span), span));
			return;
		}
		var index = bindMutableId(b, "zero", intId(b, 0, span)),
			cond = b.emitBinary(KLess, index.expr, intId(b, size, span), TBool, span),
			bodyMark = b.markStmts(),
			bytePtr = pointerAtDynamicId(b, pointerId, TNativeScalar("u8"), atId(b, index.expr, offset, span), span);
		b.pushStmt(b.emitExpressionStmtId(calls.rawMemory.rawPointerOperationId("store", [bytePtr, zeroByte], span),
			span));
		b.pushStmt(b.emitAssignId(index.local, b.emitBinary(KAdd, index.expr, intId(b, 1, span), TInt, span), span));
		var bodyCount = b.markStmts() - bodyMark, bodyStart = b.commitStmts(bodyMark);
		b.pushStmt(b.emitWhileId(cond, bodyStart, bodyCount, span));
	}

	/** `pointerId` moved by `offsetId` bytes, as a pointer to the scalar `type`. */
	static function pointerAtDynamicId(b:TypedBodyBuilder, pointerId:TypedExprId, type:CompilerType,
			offsetId:TypedExprId, span:SourceSpan):TypedExprId {
		var pointerType = switch b.exprTypeAt(pointerId) {
			case TAbstract(declaration, _, representation): CompilerType.TAbstract(declaration, [type], representation);
			default: throw new InternalError("A raw pointer access on a value that is no RawPtr");
		};
		return b.emitCallIds("$rawptr.byteOffset", b.commitExprIds([pointerId, offsetId]), 2, pointerType, span);
	}

	/** `pointerId` moved by `offset` bytes, as a pointer to the scalar `type`. */
	static function pointerAtId(b:TypedBodyBuilder, pointerId:TypedExprId, type:CompilerType, offset:Int,
			span:SourceSpan):TypedExprId {
		var pointerType = switch b.exprTypeAt(pointerId) {
			case TAbstract(declaration, _, representation): CompilerType.TAbstract(declaration, [type], representation);
			default: throw new InternalError("A raw pointer access on a value that is no RawPtr");
		};
		return b.emitCallIds("$rawptr.byteOffset", b.commitExprIds([pointerId, intId(b, offset, span)]), 2, pointerType,
			span);
	}

	/** The field `name` of `valueId`, a struct of `type`, as the `fieldType` the struct declares. */
	function fieldId(b:TypedBodyBuilder, type:CompilerType, name:String, fieldType:CompilerType, valueId:TypedExprId,
			span:SourceSpan):TypedExprId {
		var physical = session.representation.resolveField(type, name, span).physical;
		return session.representation.boundaryCastId(b, b.emitField(valueId, name, physical, span), fieldType);
	}

	static function atId(b:TypedBodyBuilder, positionId:TypedExprId, offset:Int, span:SourceSpan):TypedExprId
		return offset == 0 ? positionId : b.emitBinary(KAdd, positionId, intId(b, offset, span), TInt, span);

	static inline function intId(b:TypedBodyBuilder, value:Int, span:SourceSpan):TypedExprId
		return b.emitIntLiteral(value, TInt, span);

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}
