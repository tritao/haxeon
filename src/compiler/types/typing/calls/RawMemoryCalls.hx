package compiler.types.typing.calls;

import compiler.syntax.AstExprList;
import compiler.core.DiagnosticCode;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.ffi.hxi.HxiAbi;
import compiler.ffi.hxi.HxiAbi.HxiIntegerSign;
import compiler.ffi.NativeLayout;
import compiler.syntax.Ast.AstExpression;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.analysis.Scope;
import compiler.types.TypedBody.TypedExprId;
import compiler.semantic.SemanticSignature;
import compiler.core.StdlibNames;
import compiler.types.typing.BodyTyping;
import compiler.types.typing.FlatLayouts;
import compiler.types.typing.FlatLayouts.FlatOptionalLayout;
import compiler.types.typing.FlatLayouts.FlatStructLayout;
import compiler.types.typing.TypeRepresentation;
import compiler.types.typing.TypingSession;
import runtime.ValueText;

/**
 * Native memory (`CallResolver`): `RawPtr` methods and operations by the pointee's native layout, frame bytes, and `Span`
 * element access.
 */
class RawMemoryCalls {
	final calls:CallResolver;
	final session:TypingSession;
	final bodyTyper:BodyTyping;

	public function new(calls:CallResolver, session:TypingSession, bodyTyper:BodyTyping) {
		this.calls = calls;
		this.session = session;
		this.bodyTyper = bodyTyper;
	}

	public function typeRawPointerNullCallId(name:String, arguments:AstExprList, span:SourceSpan,
			expectedType:Null<CompilerType>):TypedExprId {
		if (name == "RawPtr.frameBytes" || name.endsWith(".RawPtr.frameBytes"))
			return typeFrameBytesCallId(arguments, span, expectedType);
		if (name != "RawPtr.nullPtr" && !name.endsWith(".RawPtr.nullPtr"))
			return TypedExprId.NONE;
		CallArguments.checkExactArity(arguments, 0,
			'RawPtr.nullPtr expects no arguments, got ${arguments.length}', span);
		if (expectedType != null)
			switch expectedType {
				case TAbstract(declaration, typeArguments,
					_) if (isRawPointerAbstract(declaration.name) && typeArguments.length == 1):
					var b = bodyTyper.activeBuilder;
					return b.emitNullableWrapId(b.emitNullLiteral(TNull, span), expectedType, span);
				case _:
			}
		throw new CompileError(new Diagnostic(DiagnosticCode.VALUE_CONVERSION,
			"RawPtr.nullPtr needs an expected RawPtr<T> type", span));
	}

	/** `RawPtr.frameBytes(N)`: bytes in the caller's frame, on the targets that declare it (`IrHlFrameStorage.FRAME_BYTES`). */
	function typeFrameBytesCallId(arguments:AstExprList, span:SourceSpan,
			expectedType:Null<CompilerType>):TypedExprId {
		MemberAccess.requireUnsafe(session, "RawPtr.frameBytes", span);
		var leftOut = session.declarations.leftOutDeclaration("runtime.memory.RawPtr", "frameBytes");
		if (leftOut != null)
			fail(DiagnosticCode.NAME_OR_MEMBER, compiler.semantic.TargetOnly.unavailable(leftOut), span);
		var size = arguments.length == 1 ? (switch arguments.syntax(0) {
			case IntegerLiteral(value, _) | HexBitsLiteral(value, _): value;
			case _: 0;
		}) : 0;
		if (size <= 0)
			fail(DiagnosticCode.CALL_FORM, "RawPtr.frameBytes expects one positive constant byte count", span);
		if (expectedType != null)
			switch expectedType {
				case TAbstract(declaration, typeArguments,
					_) if (isRawPointerAbstract(declaration.name) && typeArguments.length == 1):
					var b = bodyTyper.activeBuilder,
						argsStart = b.commitExprIds([b.emitIntLiteral(size, TInt, span)]);
					return b.emitCallIds("$rawptr.frameBytes", argsStart, 1, expectedType, span);
				case _:
			}
		throw new CompileError(new Diagnostic(DiagnosticCode.VALUE_CONVERSION,
			"RawPtr.frameBytes needs an expected RawPtr<T> type", span));
	}

	public function typeRawPointerMethodId(receiverId:TypedExprId, name:String, arguments:AstExprList,
			span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder,
			recvType = b.exprTypeAt(receiverId);
		var typeArguments = switch recvType {
			case TAbstract(declaration, arguments, _) if (isRawPointerAbstract(declaration.name)): arguments;
			case _: return TypedExprId.NONE;
		};
		if (typeArguments.length != 1)
			fail(DiagnosticCode.NATIVE_OR_CATCH, "RawPtr<T> requires exactly one pointee type", span);
		var pointee = typeArguments[0];
		switch name {
			case "isNull":
				CallArguments.checkExactArity(arguments, 0, "RawPtr.isNull expects no arguments", span);
				return b.emitCallIds("$rawptr.isNull", b.commitExprIds([receiverId]), 1, TBool, span);
			case "load":
				MemberAccess.requireUnsafe(session, "RawPtr.load", span);
				CallArguments.checkExactArity(arguments, 0, "RawPtr.load expects no arguments", span);
				return rawPointerAccessId("load", [receiverId], span);
			case "store":
				MemberAccess.requireUnsafe(session, "RawPtr.store", span);
				CallArguments.checkExactArity(arguments, 1, "RawPtr.store expects one value", span);
				if (flatValueRecordName(pointee) == null && !TypeRepresentation.mentionsTypeParameter(pointee)
					&& flatStruct(pointee) == null && optionalFlat(pointee) == null)
					nativeMemoryLayout(pointee, span);
				var valueId = bodyTyper.coerceId(bodyTyper.typeArgumentId(arguments, 0, scope, pointee), pointee,
					"RawPtr.store value", DiagnosticCode.ASSIGNMENT_OR_BINDING);
				return rawPointerAccessId("store", [receiverId, valueId], span);
			case "offset":
				MemberAccess.requireUnsafe(session, "RawPtr.offset", span);
				CallArguments.checkExactArity(arguments, 1, "RawPtr.offset expects one element count", span);
				if (!TypeRepresentation.mentionsTypeParameter(pointee))
					nativePointerStride(pointee, span);
				var countId = bodyTyper.coerceId(bodyTyper.typeArgumentId(arguments, 0, scope, TInt), TInt,
					"RawPtr.offset count", DiagnosticCode.ASSIGNMENT_OR_BINDING);
				return rawPointerAccessId("offset", [receiverId, countId], span);
			case "byteOffset":
				MemberAccess.requireUnsafe(session, "RawPtr.byteOffset", span);
				CallArguments.checkExactArity(arguments, 1, "RawPtr.byteOffset expects one byte count", span);
				var countId = bodyTyper.coerceId(bodyTyper.typeArgumentId(arguments, 0, scope, TInt), TInt,
					"RawPtr.byteOffset count",
					DiagnosticCode.ASSIGNMENT_OR_BINDING);
				return b.emitCallIds("$rawptr.byteOffset", b.commitExprIds([receiverId, countId]), 2, recvType, span);
			case "castTo":
				MemberAccess.requireUnsafe(session, "RawPtr.castTo", span);
				CallArguments.checkExactArity(arguments, 0, "RawPtr.castTo expects no arguments", span);
				if (expectedType != null)
					switch expectedType {
						case TAbstract(declaration, castArguments,
							_) if (isRawPointerAbstract(declaration.name) && castArguments.length == 1):
							return session.representation.boundaryCastId(b, receiverId, expectedType);
						case _:
					}
				throw new CompileError(new Diagnostic(DiagnosticCode.VALUE_CONVERSION,
					"RawPtr.castTo needs an expected RawPtr<U> type", span));
			case _:
				return TypedExprId.NONE;
		}
	}

	function nativeMemoryLayout(type:CompilerType, span:SourceSpan):{size:Int, signed:Bool} {
		// A type parameter's layout is its specialization's. A body is typed with its parameters as themselves only to be checked
		// (an abstract's member nothing calls), and the code of no specialization comes from it.
		if (type.match(TTypeParameter(_, _)))
			return {size: 0, signed: false};
		var shown = compiler.semantic.SemanticSignature.display(type);
		var hxiType = try NativeLayout.fieldType(type) catch (_:Exception) {
			// A generic class's own methods are typed with its parameters erased, so memory of `T` there has no layout.
			var erased =
				"; in a generic class's own methods its type parameters are erased, so use the memory where its type is known";
			fail(DiagnosticCode.NATIVE_OR_CATCH,
				'Type "$shown" has no fixed native memory layout${type.match(TDynamic) ? erased : ""}', span);
			cast null;
		}, abi = HxiAbi.forTarget(session.nativeAbiTarget), layout = abi.layout(hxiType);
		if (layout == null)
			throw new CompileError(new Diagnostic(DiagnosticCode.NATIVE_OR_CATCH,
				'Type "$shown" has no fixed native memory layout for "${session.nativeAbiTarget}"', span));
		var signed = switch abi.classify(hxiType) {
			case IntegerValue(_, HxiIntegerSign.Signed) | EnumerationValue(_, _, HxiIntegerSign.Signed): true;
			case _: false;
		};
		return {size: layout.size, signed: signed};
	}

	function flatValueRecordName(type:CompilerType):Null<String>
		return switch type {
			case TInstance(NominalKind.Class, name, []) if (session.hasNativeLayoutById(name.symbol)): name.name;
			case _: null;
		};

	/** The layout of `type` when it is a flat struct or an abstract of one: it is read and written field by field where it has no native one. */
	function flatStruct(type:CompilerType):Null<FlatStructLayout>
		return session.flatLayouts.structLayout(FlatLayouts.stored(type));

	/** The layout of `type` when it is `Null<S>` for a flat `S`. */
	function optionalFlat(type:CompilerType):Null<FlatOptionalLayout>
		return session.flatLayouts.optionalLayout(type);

	function nativePointerStride(type:CompilerType, span:SourceSpan):Int {
		var layout = session.flatLayouts.layout(type);
		if (layout != null)
			return layout.size;
		if ((switch (type) {
			case TDynamic: true;
			default: false;
		})) {
			var context = session.currentContext,
				substitutions = [
					for (parameter in context.typeSubstitutions.keys())
						'$parameter=${ValueText.of(context.typeSubstitutions.get(parameter))}'
				].join(", ");
			fail(DiagnosticCode.NATIVE_OR_CATCH,
				'RawPtr.offset needs a concrete element layout, got Dynamic while typing "${context.functionName}" (substitutions: [$substitutions])',
				span);
		}
		return nativeMemoryLayout(type, span).size;
	}

	public static function isRawPointerType(type:CompilerType):Bool
		return switch type {
			case TAbstract(name, _, _) if (isRawPointerAbstract(name.name)): true;
			case _: false;
		};

	static function isRawPointerAbstract(declaration:String):Bool
		return declaration == "RawPtr" || declaration.endsWith(".RawPtr");

	/**
	 * `RawPtr.load`, `store` or `offset` (`name`) through `argumentIds[0]`, with the value or count after it. Where the pointee
	 * mentions a type parameter, its layout is the representation's: the elaboration pass makes the access
	 * (`rawPointerOperation`).
	 */
	function rawPointerAccessId(name:String, argumentIds:Array<TypedExprId>, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder,
			recvType = b.exprTypeAt(argumentIds[0]),
			pointee = rawPointeeType(recvType);
		if (TypeRepresentation.mentionsTypeParameter(pointee)) {
			var argsStart = b.commitExprIds(argumentIds);
			return b.emitParameterOperationIds(RawPointer(name), argsStart, argumentIds.length,
				rawPointerResult(name, recvType, pointee), span);
		}
		return rawPointerOperationId(name, argumentIds, span);
	}

	static function rawPointeeType(receiverType:CompilerType):CompilerType
		return switch receiverType {
			case TAbstract(_, [pointee], _): pointee;
			default: throw new InternalError("A raw pointer access on a value that is no RawPtr");
		};

	static function rawPointerResult(name:String, receiverType:CompilerType, pointee:CompilerType):CompilerType
		return switch name {
			case "load": pointee;
			case "store": TVoid;
			default: receiverType;
		};

	/**
	 * Where each scalar and optional of the flat struct `type` lies, as `RawPtr.ref` gives it to the lowering of a struct
	 * with no native layout: `path:offset:size:signed` for a scalar, `path:offset:size:valueOffset:O` for an optional struct,
	 * and `path:offset:size:valueOffset:innerSize:innerSigned:OS` for an optional scalar.
	 */
	function scalarPlaces(type:CompilerType, path:String, offset:Int, places:Array<String>, span:SourceSpan):Void {
		var optional = optionalFlat(type);
		if (optional != null) {
			var innerHeld = FlatLayouts.stored(optional.inner);
			if (flatStruct(innerHeld) != null) {
				places.push('$path:$offset:${optional.size}:${optional.valueOffset}:O');
				scalarPlaces(innerHeld, path, offset + optional.valueOffset, places, span);
			} else {
				var loadType = compiler.types.StructProperties.isTagEnum(session.declarations,
					innerHeld) ? TInt : innerHeld,
					innerLayout = nativeMemoryLayout(loadType, span);
				places.push('$path:$offset:${optional.size}:${optional.valueOffset}:${innerLayout.size}:${innerLayout.signed ? 1 : 0}:OS');
			}
			return;
		}
		var record = flatStruct(type);
		if (record == null) {
			var held = FlatLayouts.stored(type),
				loadType = compiler.types.StructProperties.isTagEnum(session.declarations, held) ? TInt : held,
				layout = nativeMemoryLayout(loadType, span);
			places.push('$path:$offset:${layout.size}:${layout.signed ? 1 : 0}');
			return;
		}
		for (field in record.fields)
			scalarPlaces(field.type, path == "" ? field.name : path + "." + field.name, offset + field.offset, places,
				span);
	}

	/** `RawPtr.load`, `store`, `offset` or `ref` (`name`) through `argumentIds[0]`, with its pointee's layout. */
	public function rawPointerOperationId(name:String, argumentIds:Array<TypedExprId>,
			span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder,
			receiverId = argumentIds[0],
			recvType = b.exprTypeAt(receiverId),
			pointee = rawPointeeType(recvType);
		return switch name {
			case "load" if (flatValueRecordName(pointee) != null):
				b.emitCallIds("$rawptr.load.flat", b.commitExprIds([receiverId]), 1, pointee, span);
			case "load" if (flatStruct(pointee) != null || optionalFlat(pointee) != null):
				calls.bytesStructs.pointerLoadId(pointee, receiverId, span);
			case "load":
				var layout = nativeMemoryLayout(pointee, span);
				b.emitCallIds("$rawptr.load", b.commitExprIds([
					receiverId,
					b.emitIntLiteral(layout.size, TInt, span),
					b.emitBoolLiteral(layout.signed, TBool, span)
				]), 3, pointee, span);
			case "store" if (flatValueRecordName(pointee) != null):
				b.emitCallIds("$rawptr.store.flat", b.commitExprIds([receiverId, argumentIds[1]]), 2, TVoid, span);
			case "store" if (flatStruct(pointee) != null || optionalFlat(pointee) != null):
				calls.bytesStructs.pointerStoreId(pointee, receiverId, argumentIds[1], span);
			case "store":
				b.emitCallIds("$rawptr.store", b.commitExprIds([
					receiverId,
					argumentIds[1],
					b.emitIntLiteral(nativeMemoryLayout(pointee, span).size, TInt, span)
				]), 3, TVoid, span);
			case "ref" if (flatValueRecordName(pointee) != null || pointee.match(TTypeParameter(_, _))):
				b.emitCall1("$rawptr.ref.flat", receiverId, pointee, span);
			case "ref":
				if (session.flatLayouts.structLayout(pointee) == null)
					fail(DiagnosticCode.NATIVE_OR_CATCH,
						'RawPtr.ref requires a Flat struct pointee; "$pointee" has no writable Flat field layout',
						span);
				var places:Array<String> = [];
				scalarPlaces(pointee, "", 0, places, span);
				b.emitCall2("$rawptr.ref.flat", receiverId, b.emitStringLiteral(places.join(";"), TString, span),
					pointee, span);
			case "offset":
				b.emitCallIds("$rawptr.offset", b.commitExprIds([
					receiverId,
					argumentIds[1],
					b.emitIntLiteral(nativePointerStride(pointee, span), TInt, span)
				]), 3, recvType, span);
			default: throw new InternalError('Unknown raw pointer access "$name"');
		};
	}

	/** The element type of `type`, a `runtime.memory.Span` or a subclass of one, or null for another type. */
	/** Whether `type` is a span, a subclass of one, or a nullable one: what `@:scoped` may mark (ADR 0029). */
	public function isSpan(type:CompilerType):Bool
		return spanElement(type) != null;

	function spanElement(type:CompilerType):Null<CompilerType>
		return switch calls.projectNominal(type, StdlibNames.SPAN) {
			case TInstance(NominalKind.Class, name, [element]) if (name.name == StdlibNames.SPAN): element;
			case TNullable(inner): spanElement(inner);
			default: null;
		};

	/**
	 * `Span.get` on `receiverId`, a span or a subclass of one. A span of a type parameter reads as its representation's
	 * layout says: the elaboration pass makes the read (`spanElementOperation`).
	 */
	public function typeSpanGetId(receiverId:TypedExprId, arguments:AstExprList, span:SourceSpan,
			scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder,
			element = spanElement(b.exprTypeAt(receiverId));
		if (element == null)
			throw new InternalError("Span.get on a value that is no Span");
		CallArguments.checkExactArity(arguments, 1, 'Span.get expects 1 argument, got ${arguments.length}', span);
		var indexId = bodyTyper.coerceId(bodyTyper.typeArgumentId(arguments, 0, scope, TInt), TInt, "span index",
			DiagnosticCode.ASSIGNMENT_OR_BINDING);
		if (TypeRepresentation.mentionsTypeParameter(element))
			return b.emitParameterOperationIds(SpanElement, b.commitExprIds([receiverId, indexId]), 2, element, span);
		return spanElementOperationId([receiverId, indexId], span);
	}

	/** `Span.get` of `argumentIds[0]` at index `argumentIds[1]`, with its element's layout. */
	public function spanElementOperationId(argumentIds:Array<TypedExprId>, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder,
			element = spanElement(b.exprTypeAt(argumentIds[0]));
		if (element == null)
			throw new InternalError("A span read on a value that is no Span");
		if (flatValueRecordName(element) != null)
			fail(DiagnosticCode.NATIVE_OR_CATCH, "A Span reads scalar elements only", span);
		var layout = nativeMemoryLayout(element, span);
		return b.emitCallIds(SPAN_ELEMENT, b.commitExprIds([
			argumentIds[0],
			argumentIds[1],
			b.emitIntLiteral(layout.size, TInt, span),
			b.emitBoolLiteral(layout.signed, TBool, span)
		]), 4, element, span);
	}

	/** The call a span element read expands to: the span, the index, the element's size and whether it is signed. */
	public static inline final SPAN_ELEMENT = "$span.element";

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}
