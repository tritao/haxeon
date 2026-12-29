package compiler.ir;

import compiler.ir.Ir.IrType;

/**
 * The typed array runtime functions, `__array_<operation>_<kind>`: each kind names the storage type its arrays keep, and
 * a sized scalar's kind keeps it at its own width (ADR 0024 decision 7). The program assembler declares them from this
 * table and every backend reads a name back through it.
 */
class IrArrayNatives {
	/** Each kind and the storage type its arrays keep; `ref` holds every reference. */
	public static final KINDS:Array<{name:String, type:IrType}> = [
		{name: "i32", type: I32},
		{name: "i64", type: I64},
		{name: "f64", type: F64},
		{name: "bytes", type: Bytes},
		{name: "bool", type: Bool},
		{name: "ref", type: Dyn},
		{name: "f32", type: F32},
		{name: "i8", type: I8},
		{name: "u8", type: U8},
		{name: "i16", type: I16},
		{name: "u16", type: U16},
		{name: "u32", type: U32},
		{name: "u64", type: U64}
	];

	/** The operations every kind has. */
	static final OPERATIONS = [
		"alloc",
		"copy",
		"slice",
		"concat",
		"splice",
		"index_of",
		"remove",
		"push",
		"unshift",
		"insert",
		"resize",
		"pop",
		"shift",
		"reverse"
	];

	/** The kind whose arrays keep `element`: its own for a scalar, bytes or a sized scalar, `ref` for any reference. */
	public static function kindOf(element:IrType):String
		return switch element {
			case I32: "i32";
			case I64: "i64";
			case F64: "f64";
			case Bytes: "bytes";
			case Bool: "bool";
			case F32: "f32";
			case I8: "i8";
			case U8: "u8";
			case I16: "i16";
			case U16: "u16";
			case U32: "u32";
			case U64: "u64";
			default: "ref";
		};

	/**
	 * The operation of the typed array function `name` and the storage type its kind keeps, or null for any other name
	 * (`__array_join_bytes`, the dynamic views' `any` functions and the rest).
	 */
	public static function parse(name:String):Null<{operation:String, element:IrType}> {
		if (!StringTools.startsWith(name, "__array_"))
			return null;
		var separator = name.findLast("_");
		if (separator == null)
			return null;
		var operation = name.slice(name.startIndex(), separator).removePrefix("__array_"),
			kind = name.slice(name.indexAfter(separator));
		if (OPERATIONS.indexOf(operation) < 0)
			return null;
		for (entry in KINDS)
			if (entry.name == kind)
				return {operation: operation, element: entry.type};
		return null;
	}
}
