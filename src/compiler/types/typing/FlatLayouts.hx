package compiler.types.typing;

import compiler.core.InternalError;
import compiler.ffi.NativeLayout;
import compiler.ffi.hxi.HxiAbi;
import compiler.ffi.hxi.HxiAbi.HxiTypeLayout;
import compiler.ffi.hxi.HxiModel.HxiType;
import compiler.syntax.Ast.AstClass;
import compiler.types.Monomorphs;
import compiler.types.StructProperties;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedNativeLayout;

/** One stored field of a flat struct: its type as the struct's instance declares it, and where it lies. */
typedef FlatFieldLayout = {
	final name:String;
	final type:CompilerType;
	final offset:Int;
}

/** The size and alignment of a flat struct, and its stored fields in order. */
typedef FlatStructLayout = {
	final size:Int;
	final align:Int;
	final fields:Array<FlatFieldLayout>;
}

/**
 * The canonical C layout of an optional flat value `Null<S>`: `{ uint8_t present; <padding>; S value; }`.
 * Absent values have `present == 0` and zeroed payload/padding bytes so records compare byte for byte.
 */
typedef FlatOptionalLayout = {
	final size:Int;
	final align:Int;
	final valueOffset:Int;
	final valueSize:Int;
	final valueAlign:Int;
	final inner:CompilerType;
}

/**
 * Where flat values lie in memory, for all that asks: `sizeof`, `alignof` and `offsetof`, `RawPtr`, and the struct operations of
 * `Bytes`, which an arena's slices are made of. The rules are those of the target's C ABI (`HxiAbi`).
 *
 * A struct with no type parameter in it has a native layout, worked out for each target before bodies are typed
 * (`ProgramNativeLayouts`), and that is its layout here. A generic struct, or one that holds one, has none: it is no C type, so
 * native code is never given one by value. Its instances are laid out here, by the same placing of fields (`HxiAbi.place`).
 *
 * This says where a value lies and not whether an operation takes it: `Bytes` takes what is the same on every target only
 * (`BytesStructCalls`), and so refuses a struct with a pointer that has a layout here.
 */
class FlatLayouts {
	final session:TypingSession;

	/** The scalars' layouts on the session's target, made when first asked for. */
	var scalars:Null<HxiAbi> = null;

	public function new(session:TypingSession)
		this.session = session;

	/** What an abstract `type` holds, through every abstract but `RawPtr`, which is a scalar itself; another type itself. */
	public static function stored(type:CompilerType):CompilerType
		return switch Monomorphs.follow(type) {
			case TAbstract(_, _, representation) if (!StructProperties.isRawPointerType(type)): stored(representation);
			case held: held;
		};

	/** The declaration of `type` when it is a struct, else null. */
	public function structDeclaration(type:CompilerType):Null<AstClass>
		return switch type {
			case TInstance(NominalKind.Class, id, _) if (session.relations.isStruct(type)):
				session.classDecls.getById(id.symbol);
			default: null;
		};

	/** The size and alignment of `type`, a flat value or an abstract of one, or null for a type that has no layout. */
	public function layout(type:CompilerType):Null<HxiTypeLayout> {
		var held = stored(type), record = structLayout(held);
		if (record != null)
			return {size: record.size, align: record.align};
		if (structDeclaration(held) != null)
			return null;
		var optional = optionalLayout(held);
		if (optional != null)
			return {size: optional.size, align: optional.align};
		var native = nativeLayout(held);
		if (native != null)
			return {size: native.size, align: native.alignment};
		var nativeType:Null<HxiType> = try NativeLayout.fieldType(held) catch (_:Exception) null;
		if (nativeType == null)
			return null;
		var abi = scalars ?? (scalars = HxiAbi.forTarget(session.nativeAbiTarget));
		return abi.layout(nativeType);
	}

	/**
	 * The canonical C layout of `type` when it is `Null<S>` for a flat `S` (excluding payload-free tag enums, which pack
	 * absence into their four-byte tag); null for any other type.
	 */
	public function optionalLayout(type:CompilerType):Null<FlatOptionalLayout> {
		var held = stored(type);
		return switch held {
			case TNullable(inner) if (!StructProperties.isTagEnum(session.declarations, held)):
				var innerLayout = layout(inner);
				if (innerLayout == null) null;
				else {
					var placed = HxiAbi.place([{size: 1, align: 1}, innerLayout]);
					{
						size: placed.size,
						align: placed.align,
						valueOffset: placed.offsets[1],
						valueSize: innerLayout.size,
						valueAlign: innerLayout.align,
						inner: inner
					};
				}
			default: null;
		};
	}

	/** The layout native code knows `type` by, a native record or a struct with no type parameter in it; null for another type. */
	public function nativeLayout(type:CompilerType):Null<TypedNativeLayout>
		return switch type {
			// Asking for the declaration makes who asks depend on it.
			case TInstance(NominalKind.Class, id,
				[]) if (session.classDecls.getById(id.symbol) != null):
				session.nativeLayoutById(id.symbol);
			default: null;
		};

	/**
	 * Whether the layout of `type` is told by what a type parameter stands for: a generic body asks for it once per
	 * specialization. A pointer's is not, whatever it points to.
	 */
	public function namesParameter(type:CompilerType):Bool {
		var held = stored(type);
		return switch held {
			case TNullable(inner): namesParameter(inner);
			default: held.match(TTypeParameter(_, _))
				|| structDeclaration(held) != null && TypeRepresentation.mentionsTypeParameter(held);
		};
	}

	/** The layout of `type`, a flat struct whose type arguments are known, or null for any other type. */
	public function structLayout(type:CompilerType):Null<FlatStructLayout> {
		var declaration = structDeclaration(type);
		// Being flat also bounds the walk below: a struct that holds itself is not.
		return declaration == null || TypeRepresentation.mentionsTypeParameter(type)
			|| !StructProperties.evaluate(session.declarations, type).flat ? null : placed(type, declaration);
	}

	function placed(type:CompilerType, declaration:AstClass):FlatStructLayout {
		var fields = storedFields(type, declaration),
			native = nativeLayout(type);
		if (native != null) {
			var offsets = [for (field in native.fields) field.name => field.offset];
			return {
				size: native.size,
				align: native.alignment,
				fields: [
					for (field in fields)
						{
							name: field.name,
							type: field.type,
							offset: offsets.get(field.name)
								?? throw new InternalError('Flat struct "${declaration.name}" has no layout for field "${field.name}"')
						}
				]
			};
		}
		var record = HxiAbi.place([for (field in fields) fieldLayout(field.name, field.type)]);
		// As a native record without fields, one takes a byte.
		return {
			size: fields.length == 0 ? 1 : record.size,
			align: record.align,
			fields: [
				for (index => field in fields)
					{name: field.name, type: field.type, offset: record.offsets[index]}
			]
		};
	}

	/** The layout of a flat struct's field: an enum without payloads is held as its tag. */
	function fieldLayout(name:String, type:CompilerType):HxiTypeLayout {
		var held = stored(type), nested = structDeclaration(held);
		if (nested != null) {
			var inner = placed(held, nested);
			return {size: inner.size, align: inner.align};
		}
		return layout(StructProperties.isTagEnum(session.declarations, held) ? TInt : held)
			?? throw new InternalError('Flat struct field "$name" has no layout');
	}

	/** The stored fields of the struct `type`, an instance of `declaration`, with their types. */
	public function storedFields(type:CompilerType, declaration:AstClass):Array<{name:String, type:CompilerType}>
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
}
