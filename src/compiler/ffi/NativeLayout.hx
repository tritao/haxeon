package compiler.ffi;

import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.ffi.HxiAbi.HxiTypeLayout;
import compiler.ffi.HxiModel.HxiType;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedNativeLayout;

/** C record layout of source-declared native values, by the same HxiAbi rules that lay out HXI structs. */
class NativeLayout {
	/** The tag of the native scalar type named `name` (`UInt8` is "u8"), or null when it names none. */
	public static function scalarTag(name:String):Null<String>
		return switch name {
			case "Int8": "i8";
			case "UInt8": "u8";
			case "Int16": "i16";
			case "UInt16": "u16";
			case "UInt32": "u32";
			case "UInt64": "u64";
			case "Float32": "f32";
			case "CChar": "c_char";
			case "CSignedChar": "c_schar";
			case "CUChar": "c_uchar";
			case "CBool": "c_bool";
			case "CShort": "c_short";
			case "CUShort": "c_ushort";
			case "CInt": "c_int";
			case "CUInt": "c_uint";
			case "CLong": "c_long";
			case "CULong": "c_ulong";
			case "CLongLong": "c_long_long";
			case "CULongLong": "c_ulong_long";
			case "CSize": "c_size";
			case "CWChar": "c_wchar";
			default: null;
		};


	/** The source name of the native scalar tagged `tag` (`"u8"` is `UInt8`): the inverse of `scalarTag`. */
	public static function scalarName(tag:String):String
		return switch tag {
			case "i8": "Int8";
			case "u8": "UInt8";
			case "i16": "Int16";
			case "u16": "UInt16";
			case "u32": "UInt32";
			case "u64": "UInt64";
			case "f32": "Float32";
			case "c_char": "CChar";
			case "c_schar": "CSignedChar";
			case "c_uchar": "CUChar";
			case "c_bool": "CBool";
			case "c_short": "CShort";
			case "c_ushort": "CUShort";
			case "c_int": "CInt";
			case "c_uint": "CUInt";
			case "c_long": "CLong";
			case "c_ulong": "CULong";
			case "c_long_long": "CLongLong";
			case "c_ulong_long": "CULongLong";
			case "c_size": "CSize";
			case "c_wchar": "CWChar";
			default: tag;
		};

	public static function isNativeValue(type:CompilerType):Bool
		return switch type {
			case TInstance(NominalKind.NativeValue, _, _): true;
			case _: false;
		};

	public static function containsNativeLayoutType(type:CompilerType):Bool
		return containsNativeLayoutWithin(type, null);

	/**
	 * Whether a type still needs native-memory-only handling to be represented as an ordinary runtime value. The sized
	 * scalars that compute (ADR 0024: Float32, Int8, UInt8, Int16, UInt16) and UInt32 are runtime values in arguments,
	 * results, locals, fields, function types and, apart from UInt32, `Null<T>`. Arrays hold only UInt32 so far; the
	 * other scalars in arrays, maps and iterators, the C types, UInt64 and native records stay native-memory-only.
	 */
	public static function containsUnsupportedRuntimeValueType(type:CompilerType):Bool
		return containsUnsupportedRuntimeValueWithin(type, null);

	/** Whether the native scalar tagged `tag` computes as a runtime value of its own width (ADR 0024). */
	public static function isComputingScalar(tag:String):Bool
		return switch tag {
			case "f32", "i8", "u8", "i16", "u16", "u32", "u64": true;
			default: false;
		};

	static function containsUnsupportedRuntimeValueWithin(type:CompilerType,
			explored:Null<Array<Array<compiler.types.Type.AnonymousField>>>):Bool
		return switch type {
			case TNativeScalar(tag) if (isComputingScalar(tag)): false;
			case TNullable(TNativeScalar(tag)) if (isComputingScalar(tag)): false;
			// An Array<UInt32> stores its elements as Ints and an Array<Float32> has its own runtime kind; the other sized
			// scalars have none yet (ADR 0024 step 5).
			case TArray(TNativeScalar("u32" | "f32")): false;
			case TArray(TNativeScalar(tag)) if (isComputingScalar(tag)): true;
			case TNullable(TArray(element)): containsUnsupportedRuntimeValueWithin(TArray(element), explored);
			case TNativeScalar(_) | TInstance(NominalKind.NativeValue, _, _): true;
			case TAbstract(_, _, representation), TArray(representation):
				containsUnsupportedRuntimeValueWithin(representation, explored);
			case TFunction(arguments, result, _):
				var found = containsUnsupportedRuntimeValueWithin(result, explored);
				for (argument in arguments)
					if (containsUnsupportedRuntimeValueWithin(argument, explored))
						found = true;
				found;
			case TNullable(_) | TIterator(_) | TMap(_, _): containsNativeLayoutType(type);
			case TAnonymous(_, fields):
				var walked = explored == null ? [] : explored, found = false;
				if (walked.indexOf(fields) < 0) {
					walked.push(fields);
					for (field in fields)
						if (containsUnsupportedRuntimeValueWithin(field.type, walked))
							found = true;
				}
				found;
			case _: false;
		};

	/** `explored` holds the anonymous structures already walked: one can contain itself, and a repeat adds nothing. */
	static function containsNativeLayoutWithin(type:CompilerType,
			explored:Null<Array<Array<compiler.types.Type.AnonymousField>>>):Bool
		return switch type {
			case TNativeScalar(_) | TInstance(NominalKind.NativeValue, _, _): true;
			case TAbstract(_, _, representation), TNullable(representation), TArray(representation),
				TIterator(representation):
				containsNativeLayoutWithin(representation, explored);
			case TMap(key, value): containsNativeLayoutWithin(key, explored)
				|| containsNativeLayoutWithin(value, explored);
			case TFunction(arguments, result, _):
				var found = containsNativeLayoutWithin(result, explored);
				for (argument in arguments)
					if (containsNativeLayoutWithin(argument, explored))
						found = true;
				found;
			case TAnonymous(_, fields):
				var walked = explored == null ? [] : explored, found = false;
				if (walked.indexOf(fields) < 0) {
					walked.push(fields);
					for (field in fields)
						if (containsNativeLayoutWithin(field.type, walked))
							found = true;
				}
				found;
			case _: false;
		};

	public static function fieldType(type:CompilerType):HxiType
		return switch type {
			case TInt: Primitive("i32");
			case TInt64: Primitive("i64");
			case TBool: Primitive("c_bool");
			case TFloat: Primitive("f64");
			case TNativeScalar(name): Primitive(name);
			case TAbstract(declaration, _,
				_) if (StringTools.endsWith(declaration.name, "RawPtr")): Pointer(Primitive("void"));
			case TAbstract(_, _, representation): fieldType(representation);
			case TInstance(NominalKind.NativeValue, name, _): Named(name.name);
			case TInstance(NominalKind.Class, name, []): Named(name.name);
			case _: throw new InternalError('Type $type is not an unmanaged native field type');
		};

	/** Calculate a source-declared record by aligning each field as the ABI does; `nested` lays out the records it nests. */
	public static function record(target:String, name:String, fields:Array<{
		name:String,
		type:CompilerType,
		span:SourceSpan
	}>,
			nested:Map<String, HxiTypeLayout>, span:SourceSpan):TypedNativeLayout {
		var abi = HxiAbi.forTarget(target, null, nested), types:Array<HxiType> = [], layouts:Array<HxiTypeLayout> = [];
		for (field in fields) {
			var hxiType = fieldType(field.type), layout = abi.layout(hxiType);
			if (layout == null || layout.size <= 0 || layout.align <= 0)
				throw new InternalError('Field "${field.name}" in native record "$name" has no fixed C layout');
			types.push(hxiType);
			layouts.push(layout);
		}
		var record = abi.recordLayout(types);
		return {
			target: target,
			size: fields.length == 0 ? 1 : record.size,
			alignment: record.align,
			fields: [for (index in 0...fields.length) {
				name: fields[index].name,
				offset: record.offsets[index],
				size: layouts[index].size,
				alignment: layouts[index].align
			}]
		};
	}
}
