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
import compiler.types.typing.TypeRepresentation;
import compiler.types.typing.TypingSession;

/** The size and alignment of a flat struct in `Bytes`, and where each of its stored fields lies. */
private typedef FlatStructLayout = {
	final size:Int;
	final align:Int;
	final fields:Array<{name:String, type:CompilerType, offset:Int}>;
}

/**
 * A flat value in `Bytes` (`CallResolver`): `Bytes.sizeOf<T>()` and `Bytes.alignOf<T>()`, its layout's size and alignment,
 * and `bytes.getStruct<T>(pos)` and `bytes.setStruct<T>(pos, value)`, which check the value's range once and then read or
 * write each field at its offset with the Bytes methods, little-endian, a nested struct's fields in place. A flat value is
 * a number, a Bool, a struct whose fields are all flat, for its type arguments when it is generic, or an abstract of one:
 * nothing a collector traces, and the same layout on every target. For a type parameter the elaboration pass makes the operation for the type it stands
 * for (`operation`), so the code is plain field and Bytes code on every backend.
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
		if (arguments.length != 0)
			fail(DiagnosticCode.CALL_FORM, 'Bytes.$operationName expects no arguments, got ${arguments.length}', span);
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
		if (arguments.length != expected)
			fail(DiagnosticCode.CALL_FORM,
				'Bytes.$name expects $expected argument${expected == 1 ? "" : "s"}, got ${arguments.length}',
				span);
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
			held = stored(type),
			scalar = scalarKind(held);
		if (scalar != null)
			return {size: scalar.size, align: scalar.size};
		var declaration = structDeclaration(held);
		if (declaration == null)
			throw new CompileError(new Diagnostic(DiagnosticCode.TYPE_CONSTRAINT,
				'Bytes.$name needs a flat type (a number, a Bool or a struct of them), and $shown is ${kind(held)}',
				span));
		var unsupported = unsupportedField(held, shown, []);
		if (unsupported != null)
			fail(DiagnosticCode.TYPE_CONSTRAINT,
				'Bytes.$name needs a flat type (a number, a Bool or a struct of them), and $shown is not one: field "${unsupported.path}" ${unsupported.reason}',
				span);
		var layout = structLayout(held, declaration);
		return {size: layout.size, align: layout.align};
	}

	/**
	 * The layout of the flat struct `type`, an instance of `declaration`, and its stored fields with their types and offsets. A
	 * generic struct, or one that holds one, has no native layout: its own is worked out by the rule those follow, each field at
	 * the next multiple of its alignment, and the size a multiple of the largest.
	 */
	function structLayout(type:CompilerType, declaration:compiler.syntax.Ast.AstClass):FlatStructLayout {
		var fields = storedFields(type, declaration);
		var native = declaration.typeParameters.length == 0 ? session.nativeLayoutsByName.get(declaration.name) : null;
		if (native != null)
			return {
				size: native.size,
				align: native.alignment,
				fields: [for (field in fields)
					{name: field.name, type: field.type, offset: fieldOffset(native, declaration.name, field.name)}]
			};
		var size = 0, align = 1, placed:Array<{name:String, type:CompilerType, offset:Int}> = [];
		for (field in fields) {
			var held = stored(field.type),
				scalar = scalarKind(held),
				nested = structDeclaration(held),
				part = if (scalar != null) {size: scalar.size, align: scalar.size}
					else if (nested != null) {
						var layout = structLayout(held, nested);
						{size: layout.size, align: layout.align};
					} else throw new InternalError('Flat struct field "${field.name}" has no layout');
			size = roundUp(size, part.align);
			placed.push({name: field.name, type: field.type, offset: size});
			size += part.size;
			if (part.align > align)
				align = part.align;
		}
		return {size: fields.length == 0 ? 1 : roundUp(size, align), align: align, fields: placed};
	}

	static inline function roundUp(size:Int, align:Int):Int
		return Std.int((size + align - 1) / align) * align;

	/** What an abstract `type` holds, through every abstract; another type itself. */
	static function stored(type:CompilerType):CompilerType
		return switch type {
			case TAbstract(_, _, representation): stored(representation);
			default: type;
		};

	/** The declaration of `type` when it is a struct, else null. */
	function structDeclaration(type:CompilerType):Null<compiler.syntax.Ast.AstClass>
		return switch type {
			case TInstance(NominalKind.Class, id, _) if (session.relations.isStruct(type)):
				session.classDecls.getById(id.symbol);
			default: null;
		};

	/** What `type`, which is not flat, is instead, for the diagnostics. */
	function kind(type:CompilerType):String
		return switch type {
			case TInstance(NominalKind.Class, _, _) if (session.relations.isStruct(type)): "a struct";
			case TInstance(NominalKind.Class, _, _): "a class, whose values are references";
			case TInstance(NominalKind.Enum, _, _): "an enum";
			case TNullable(_): "nullable, so a reference";
			case TString | TBytes | THlBytes | TDynamic | TArray(_) | TMap(_, _) | TFunction(_, _,
				_) | TIterator(_) | TAnonymous(_, _) | TInstance(_, _, _):
				"a reference";
			default: "not one";
		};

	/**
	 * The first field of the struct `type` (at `path`) that is not flat, with the reason, or null when every field is: a
	 * number, a Bool, an abstract of one, or a flat struct. `visiting` holds the structs the path is in.
	 */
	function unsupportedField(type:CompilerType, path:String, visiting:Array<String>):Null<{path:String,
		reason:String}> {
		var declaration = structDeclaration(type), key = SemanticSignature.type(type);
		if (declaration == null || visiting.indexOf(key) >= 0)
			return {path: path, reason: "contains itself"};
		for (field in storedFields(type, declaration)) {
			var fieldPath = path + "." + field.name,
				fieldType = stored(field.type);
			if (scalarKind(fieldType) != null)
				continue;
			if (structDeclaration(fieldType) == null)
				return {path: fieldPath, reason: 'is ${SemanticSignature.display(field.type)}, ${kind(fieldType)}'};
			var nested = unsupportedField(fieldType, fieldPath, visiting.concat([key]));
			if (nested != null)
				return nested;
		}
		return null;
	}

	/** The stored fields of the struct `type`, an instance of `declaration`, with their types. */
	function storedFields(type:CompilerType,
			declaration:compiler.syntax.Ast.AstClass):Array<{
				name:String,
				type:CompilerType
			}>
		return [
			for (field in declaration.fields)
				if (!field.isStatic && StructProperties.hasStorage(field))
				{
					name: field.name,
					type: declaration.typeParameters.length == 0
						? session.declarations.types.fieldType(declaration.name, field)
						: session.representation.resolveField(type, field.name, field.span).semantic
				}
		];

	/**
	 * How a number or Bool of `type` is held in bytes, or null for another type: its size (its alignment too), the Bytes
	 * methods that read and write it (a byte, `UInt16`, `Int32`, `Int64`, `Float` or `Double`) and the type they carry.
	 */
	static function scalarKind(type:CompilerType):Null<{size:Int, read:String, write:String, carrier:CompilerType}>
		return switch type {
			case TBool | TNativeScalar("i8" | "u8"): {size: 1, read: "get", write: "set", carrier: TInt};
			case TNativeScalar("i16" | "u16"): {size: 2, read: "getUInt16", write: "setUInt16", carrier: TInt};
			case TInt | TNativeScalar("u32"): {size: 4, read: "getInt32", write: "setInt32", carrier: TInt};
			case TInt64 | TNativeScalar("u64"): {size: 8, read: "getInt64", write: "setInt64", carrier: TInt64};
			case TNativeScalar("f32"): {size: 4, read: "getFloat", write: "setFloat", carrier: TFloat};
			case TFloat: {size: 8, read: "getDouble", write: "setDouble", carrier: TFloat};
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

	/** A local holding `valueId`, bound by a statement pushed to `b`, and its read. */
	function bindId(b:TypedBodyBuilder, role:String, valueId:TypedExprId):TypedExprId {
		var context = session.currentContext.name,
			local =
				new TypedLocal('$' + 'bytes-struct-$role:$context:${session.counters.nextBuiltinTemporary(context)}'),
			valueSpan = b.exprSpanAt(valueId);
		b.pushStmt(b.emitVarId(local, valueId, valueSpan));
		return b.emitLocal(local, b.exprTypeAt(valueId), valueSpan);
	}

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
			thrown = b.emitCallIds(StdlibNames.BYTES_OUTSIDE_BOUNDS, 0, 0, TVoid, span);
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
		var declaration = structDeclaration(type);
		if (declaration == null)
			throw new InternalError('Bytes struct read of a type that is no flat struct: $type');
		var madeId = bindId(b, "made", b.emitNewIds(declaration.name, false, 0, 0, type, span));
		for (field in structLayout(type, declaration).fields)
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
		var declaration = structDeclaration(type);
		if (declaration == null)
			throw new InternalError('Bytes struct write of a type that is no flat struct: $type');
		for (field in structLayout(type, declaration).fields)
			writeId(b, field.type, fieldId(b, type, field.name, field.type, valueId, span), bytesId, positionId,
				offset + field.offset, span);
	}

	/**
	 * The size of `type` when it is a flat struct, or an abstract of one, else null. `RawPtr` asks for one that has no native layout,
	 * being generic or holding one that is: it lies in raw memory as in `Bytes`, so an array of them is the same in either.
	 */
	public function structSize(type:CompilerType):Null<Int> {
		var held = stored(Monomorphs.follow(type)), declaration = structDeclaration(held);
		return declaration == null || unsupportedField(held, "", []) != null ? null
			: structLayout(held, declaration).size;
	}

	/**
	 * The flat struct `type` at the pointer `pointerId`, whose range is the caller's to check. Every scalar of it is read before the
	 * struct is made, as making it may collect the memory it is read from.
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
		var held = stored(type), declaration = structDeclaration(held);
		if (declaration == null) {
			scalars.push(bindId(b, "scalar",
				calls.rawMemory.rawPointerOperationId("load", [pointerAtId(b, pointerId, held, offset, span)], span)));
			return;
		}
		for (field in structLayout(held, declaration).fields)
			loadScalars(b, field.type, pointerId, offset + field.offset, scalars, span);
	}

	/** A value of `type` of the scalars `loadScalars` read, taken from the end of `scalars`. */
	function makeId(b:TypedBodyBuilder, type:CompilerType, scalars:Array<TypedExprId>, span:SourceSpan):TypedExprId {
		switch type {
			case TAbstract(_, _, representation):
				return b.emitCastId(makeId(b, representation, scalars, span), type, span);
			default:
		}
		var declaration = structDeclaration(type);
		if (declaration == null)
			return scalars.pop() ?? throw new InternalError('A flat struct has fewer scalars than fields: $type');
		var madeId = bindId(b, "made", b.emitNewIds(declaration.name, false, 0, 0, type, span));
		for (field in structLayout(type, declaration).fields)
			b.pushStmt(b.emitFieldAssignId(madeId, field.name,
				session.representation.storedFieldId(b, type, field.name, makeId(b, field.type, scalars, span), span),
				span));
		return madeId;
	}

	/** Writes `valueId`, of the flat struct `type`, at the pointer `pointerId`, whose range is the caller's to check. */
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
			case TAbstract(_, _, representation):
				storeScalars(b, representation, b.emitCastId(valueId, representation, span), pointerId, offset, span);
				return;
			default:
		}
		var declaration = structDeclaration(type);
		if (declaration == null) {
			b.pushStmt(b.emitExpressionStmtId(calls.rawMemory.rawPointerOperationId("store",
				[pointerAtId(b, pointerId, type, offset, span), valueId], span), span));
			return;
		}
		for (field in structLayout(type, declaration).fields)
			storeScalars(b, field.type, fieldId(b, type, field.name, field.type, valueId, span), pointerId,
				offset + field.offset, span);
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

	static function fieldOffset(layout:compiler.types.TypedAst.TypedNativeLayout, structName:String,
			field:String):Int {
		for (candidate in layout.fields)
			if (candidate.name == field)
				return candidate.offset;
		throw new InternalError('Flat struct "$structName" has no layout for field "$field"');
	}

	static function atId(b:TypedBodyBuilder, positionId:TypedExprId, offset:Int, span:SourceSpan):TypedExprId
		return offset == 0 ? positionId : b.emitBinary(KAdd, positionId, intId(b, offset, span), TInt, span);

	static inline function intId(b:TypedBodyBuilder, value:Int, span:SourceSpan):TypedExprId
		return b.emitIntLiteral(value, TInt, span);

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}
