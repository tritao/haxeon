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
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.analysis.Scope;
import compiler.types.typing.BodyTyping;
import compiler.types.typing.TypeRepresentation;
import compiler.types.typing.TypingSession;

/**
 * A flat value in `Bytes` (`CallResolver`): `Bytes.sizeOf<T>()` and `Bytes.alignOf<T>()`, its layout's size and alignment,
 * and `bytes.getStruct<T>(pos)` and `bytes.setStruct<T>(pos, value)`, which check the value's range once and then read or
 * write each field at its offset with the Bytes methods, little-endian, a nested struct's fields in place. A flat value is
 * a number, a Bool, a non-generic struct whose fields are all flat, or an abstract of one: nothing a collector traces, and
 * the same layout on every target. For a type parameter the elaboration pass makes the operation for the type it stands
 * for (`operation`), so the code is plain field and Bytes code on every backend.
 */
@:nullSafety(Strict)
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

	/** `Bytes.sizeOf<T>()` or `Bytes.alignOf<T>()` (the call of `name`), or null for another call. */
	public function typeStaticCall(name:String, arguments:AstExprList, span:SourceSpan):Null<TypedExpression> {
		var operationName = name == SIZE_OF ? "sizeOf" : name == ALIGN_OF ? "alignOf" : null;
		if (operationName == null)
			return null;
		if (arguments.length != 0)
			fail(DiagnosticCode.CALL_FORM, 'Bytes.$operationName expects no arguments, got ${arguments.length}', span);
		return operation(operationName, writtenType(operationName, null, span), [], span);
	}

	/**
	 * `receiver.getStruct<T>(pos)` or `receiver.setStruct<T>(pos, value)` on `Bytes`, or `Bytes.sizeOf` or `alignOf` read as a
	 * call on the class; null for another call.
	 */
	public function typeMethodCall(receiver:TypedExpression, name:String, arguments:AstExprList,
			span:SourceSpan, scope:Scope, expectedType:Null<CompilerType>):Null<TypedExpression> {
		// `Bytes.sizeOf()` with no type written is a call on the class, not one of the function `typeStaticCall` takes.
		if (receiver.expression.match(TClassRef(StdlibNames.BYTES)) && (name == "sizeOf" || name == "alignOf"))
			return typeStaticCall(StdlibNames.BYTES + "." + name, arguments, span);
		if ((name != "getStruct" && name != "setStruct") || !Monomorphs.follow(receiver.type).match(TBytes))
			return null;
		var expected = name == "getStruct" ? 1 : 2;
		if (arguments.length != expected)
			fail(DiagnosticCode.CALL_FORM,
				'Bytes.$name expects $expected argument${expected == 1 ? "" : "s"}, got ${arguments.length}',
				span);
		var position = bodyTyper.coerce(bodyTyper.typeArgument(arguments, 0, scope, TInt), TInt, "byte position",
			DiagnosticCode.ASSIGNMENT_OR_BINDING);
		if (name == "getStruct")
			return operation(name, writtenType(name, expectedType, span), [receiver, position], span);
		var written = writtenTypeOrNull(name, span),
			value = bodyTyper.typeArgument(arguments, 1, scope, written),
			type = written == null ? Monomorphs.follow(value.type) : written;
		return operation(name, type, [
			receiver,
			position,
			bodyTyper.coerce(value, type, "stored struct", DiagnosticCode.ASSIGNMENT_OR_BINDING)
		], span);
	}

	/**
	 * The operation `name` (`sizeOf`, `alignOf`, `getStruct` or `setStruct`) of the flat value `type` on `arguments` (the
	 * bytes, the position and the value stored, as the operation takes them). Of a type parameter it is left to the
	 * elaboration pass, which calls this again with the type the parameter stands for.
	 */
	public function operation(name:String, type:CompilerType, arguments:Array<TypedExpression>,
			span:SourceSpan):TypedExpression {
		type = Monomorphs.follow(type);
		if (TypeRepresentation.mentionsTypeParameter(type))
			return new TypedExpression(TParameterOperation(BytesStruct(name, type), arguments), switch name {
				case "getStruct": type;
				case "setStruct": TVoid;
				default: TInt;
			}, span);
		var layout = flatLayout(name, type, span);
		return switch name {
			case "sizeOf": int(layout.size, span);
			case "alignOf": int(layout.align, span);
			case "getStruct": getStruct(type, layout.size, arguments[0], arguments[1], span);
			case "setStruct": setStruct(type, layout.size, arguments[0], arguments[1], arguments[2], span);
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
		var layout = session.nativeLayoutsByName.get(declaration.name);
		if (layout == null)
			throw new InternalError('Flat struct "${declaration.name}" has no layout');
		return {size: layout.size, align: layout.alignment};
	}

	/** What an abstract `type` holds, through every abstract; another type itself. */
	static function stored(type:CompilerType):CompilerType
		return switch type {
			case TAbstract(_, _, representation): stored(representation);
			default: type;
		};

	/** The declaration of `type` when it is a non-generic struct, else null. */
	function structDeclaration(type:CompilerType):Null<compiler.syntax.Ast.AstClass>
		return switch type {
			case TInstance(NominalKind.Class, id, []) if (session.relations.isStruct(type)):
				session.classDecls.getById(id.symbol);
			default: null;
		};

	/** What `type`, which is not flat, is instead, for the diagnostics. */
	function kind(type:CompilerType):String
		return switch type {
			case TInstance(NominalKind.Class, _, arguments) if (session.relations.isStruct(type)):
				arguments.length > 0 ? "a generic struct, which has no fixed layout" : "a struct";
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
		var declaration = structDeclaration(type);
		if (declaration == null || visiting.indexOf(declaration.name) >= 0)
			return {path: path, reason: "contains itself"};
		for (field in storedFields(declaration)) {
			var fieldPath = path + "." + field.name,
				fieldType = stored(field.type);
			if (scalarKind(fieldType) != null)
				continue;
			if (structDeclaration(fieldType) == null)
				return {path: fieldPath, reason: 'is ${SemanticSignature.display(field.type)}, ${kind(fieldType)}'};
			var nested = unsupportedField(fieldType, fieldPath, visiting.concat([declaration.name]));
			if (nested != null)
				return nested;
		}
		return null;
	}

	/** The stored fields of the struct `declaration`, with their types. */
	function storedFields(declaration:compiler.syntax.Ast.AstClass):Array<{name:String, type:CompilerType}>
		return [
			for (field in declaration.fields)
				if (!field.isStatic && StructProperties.hasStorage(field))
				{name: field.name, type: session.declarations.types.fieldType(declaration.name, field)}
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
	function getStruct(type:CompilerType, size:Int, bytes:TypedExpression, position:TypedExpression,
			span:SourceSpan):TypedExpression {
		var statements:Array<TypedStatement> = [],
			bytesLocal = bind("bytes", bytes, statements),
			positionLocal = bind("pos", position, statements);
		statements.push(rangeCheck(bytesLocal, positionLocal, size, span));
		var value = read(type, bytesLocal, positionLocal, 0, statements, span);
		return new TypedExpression(TBlockExpression(statements, value), type, span);
	}

	/** `bytes.setStruct<type>(position, value)`: the range checked, then each field of the value written. */
	function setStruct(type:CompilerType, size:Int, bytes:TypedExpression, position:TypedExpression,
			value:TypedExpression, span:SourceSpan):TypedExpression {
		var statements:Array<TypedStatement> = [],
			bytesLocal = bind("bytes", bytes, statements),
			positionLocal = bind("pos", position, statements),
			valueLocal = bind("value", value, statements);
		statements.push(rangeCheck(bytesLocal, positionLocal, size, span));
		write(type, valueLocal, bytesLocal, positionLocal, 0, statements, span);
		return new TypedExpression(TBlockExpression(statements, new TypedExpression(TVoidLiteral, TVoid, span)),
			TVoid, span);
	}

	/** A local holding `value`, bound by a statement added to `statements`, and its read. */
	function bind(role:String, value:TypedExpression, statements:Array<TypedStatement>):TypedExpression {
		var context = session.currentContext.name,
			local =
				new TypedLocal('$' + 'bytes-struct-$role:$context:${session.counters.nextBuiltinTemporary(context)}');
		statements.push(TVar(local, value, value.span));
		return new TypedExpression(TLocal(local), value.type, value.span);
	}

	/** Throws, as a Bytes method does, unless the `size` bytes at `position` are inside `bytes`. */
	function rangeCheck(bytes:TypedExpression, position:TypedExpression, size:Int, span:SourceSpan):TypedStatement {
		var module = compiler.runtime.PlatformAbi.sourceModule(StdlibNames.BYTES_OUTSIDE_BOUNDS);
		if (module != null)
			session.runtimeDependencyTracker.record(session.currentContext.name, module);
		// `position > length - size` rather than `position + size > length`, which overflows near the largest Int.
		var length = new TypedExpression(TCall("__bytes_length", [bytes]), TInt, span),
			last = new TypedExpression(TSub(length, int(size, span)), TInt, span),
			outside = new TypedExpression(TOr(new TypedExpression(TLess(position, int(0, span)), TBool, span),
				new TypedExpression(TLess(last, position), TBool, span)), TBool, span),
			thrown = new TypedExpression(TCall(StdlibNames.BYTES_OUTSIDE_BOUNDS, []), TVoid, span);
		return TIf(outside, [TExpression(thrown, span)], [], span);
	}

	/** The value of `type` at `position + offset` in `bytes`; a struct is made by statements added to `statements`. */
	function read(type:CompilerType, bytes:TypedExpression, position:TypedExpression, offset:Int,
			statements:Array<TypedStatement>, span:SourceSpan):TypedExpression {
		switch type {
			case TAbstract(_, _, representation):
				return new TypedExpression(TCast(read(representation, bytes, position, offset, statements, span)), type,
					span);
			default:
		}
		var scalar = scalarKind(type);
		if (scalar != null) {
			var carried = calls.typedPlatformMethodCall(bytes, scalar.read, [at(position, offset, span)], span);
			return switch type {
				case TBool: new TypedExpression(TNot(new TypedExpression(TEqual(carried, int(0, span)), TBool, span)),
					TBool, span);
				case TInt | TInt64 | TFloat: carried;
				// A narrow integer wraps the bits read to its width, as a cast does; a Float32 was one already.
				default: bodyTyper.elaborateCast(carried, type, span, false);
			};
		}
		var declaration = structDeclaration(type);
		if (declaration == null)
			throw new InternalError('Bytes struct read of a type that is no flat struct: $type');
		var layout = session.nativeLayoutsByName.get(declaration.name),
			made = bind("made", new TypedExpression(TNew(declaration.name, [], false), type, span), statements);
		for (field in storedFields(declaration))
			statements.push(TFieldAssign(made, field.name,
				read(field.type, bytes, position, offset + fieldOffset(layout, declaration.name, field.name),
				statements,
				span), span));
		return made;
	}

	/** Writes `value`, of `type`, at `position + offset` in `bytes`, by statements added to `statements`. */
	function write(type:CompilerType, value:TypedExpression, bytes:TypedExpression, position:TypedExpression,
			offset:Int, statements:Array<TypedStatement>, span:SourceSpan):Void {
		switch type {
			case TAbstract(_, _, representation):
				write(representation, new TypedExpression(TCast(value), representation, span), bytes, position, offset,
					statements, span);
				return;
			default:
		}
		var scalar = scalarKind(type);
		if (scalar != null) {
			var carried = switch type {
				case TBool: new TypedExpression(TConditional(value, int(1, span), int(0, span)), TInt, span);
				case TInt | TInt64 | TFloat: value;
				// The unsigned 32 and 64-bit integers keep their bits in the signed carrier, as a cast does.
				case TNativeScalar("u32" | "u64"): bodyTyper.elaborateCast(value, scalar.carrier, span, false);
				// The narrow integers and Float32 widen to their carrier with no loss.
				default: bodyTyper.coerce(value, scalar.carrier, "stored struct field",
					DiagnosticCode.ASSIGNMENT_OR_BINDING);
			};
			statements.push(TExpression(calls.typedPlatformMethodCall(bytes, scalar.write,
				[at(position, offset, span), carried], span), span));
			return;
		}
		var declaration = structDeclaration(type);
		if (declaration == null)
			throw new InternalError('Bytes struct write of a type that is no flat struct: $type');
		var layout = session.nativeLayoutsByName.get(declaration.name);
		for (field in storedFields(declaration))
			write(field.type, new TypedExpression(TField(value, field.name), field.type, span), bytes, position,
				offset + fieldOffset(layout, declaration.name, field.name), statements, span);
	}

	static function fieldOffset(layout:Null<compiler.types.TypedAst.TypedNativeLayout>, structName:String,
			field:String):Int {
		if (layout != null)
			for (candidate in layout.fields)
				if (candidate.name == field)
					return candidate.offset;
		throw new InternalError('Flat struct "$structName" has no layout for field "$field"');
	}

	static function at(position:TypedExpression, offset:Int, span:SourceSpan):TypedExpression
		return offset == 0 ? position : new TypedExpression(TAdd(position, int(offset, span)), TInt, span);

	static function int(value:Int, span:SourceSpan):TypedExpression
		return new TypedExpression(TIntLiteral(value), TInt, span);

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}
