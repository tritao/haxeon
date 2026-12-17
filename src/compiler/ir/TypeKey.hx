package compiler.ir;

import compiler.ir.Ir.IrType;

/**
 * The canonical text of an IR type where a type becomes a text key: the provider table's rows (`IrProviders.row`) and the keys passes
 * build of types. The only way to make one is `of`, so a key derived from a function name or any other string does not compile. A
 * helper declares the type it serves as an `IrType` (`IrFunctionKind.Provider`), and the type-aware walk matches helpers to the types
 * the program creates by type id (`IrTypeIds`), so it formats no key. Two source types that lower to one IR type (erased generics)
 * get one key, which only makes the walk keep more, never less.
 *
 * The text is written here, not taken from `Std.string`, so it does not change with the Haxe version, and it never contains a NUL
 * (HashLink compares map keys as C strings).
 */
abstract TypeKey(String) {
	inline function new(text:String)
		this = text;

	public static function of(type:IrType):TypeKey
		return new TypeKey(text(type));

	public inline function toString():String
		return this;

	static function text(type:IrType):String
		return switch type {
			case Void: "void";
			case I32: "i32";
			case I64: "i64";
			case Bool: "bool";
			case F32: "f32";
			case F64: "f64";
			case Bytes: "bytes";
			case RawPtr: "rawptr";
			case ManagedBytes: "managedbytes";
			case Dyn: "dyn";
			case SharedRef: "sharedref";
			case TypeRef: "typeref";
			case I8: "i8";
			case U8: "u8";
			case I16: "i16";
			case U16: "u16";
			case U32: "u32";
			case U64: "u64";
			case Nullable(element): "nullable(" + text(element) + ")";
			case Array(element): "array(" + text(element) + ")";
			case Iterator(element): "iterator(" + text(element) + ")";
			case Enum(symbol): "enum:" + symbol.name();
			case Obj(symbol): "obj:" + symbol.name();
			case Abstract(symbol): "abstract:" + symbol.name();
			case EnumTag(symbol): "enumtag:" + symbol.name();
			case Virtual(symbol): "virtual:" + symbol.name();
			case Structure(symbol): "structure:" + symbol.name();
			case Function(arguments,
				result): "fn(" + [for (argument in arguments) text(argument)].join(",") + ")->" + text(result);
		};
}
