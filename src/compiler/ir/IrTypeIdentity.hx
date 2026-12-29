package compiler.ir;

import compiler.core.Symbol.SymbolId;
import compiler.ir.Ir.IrType;

/**
 * The text and number that identify an IR type wherever a type becomes a name, a key or a hash. The text is spelled out here
 * rather than taken from `Std.string`, whose output depends on the runtime: stock Haxe prints an array as `[a,b]` and Haxeon as
 * `[a, b]`, so a compiler built by each would name and hash the same types differently. The form is the one stock Haxe prints
 * (`Function([I32,Obj(pkg.Name)],Void)`), the form the compiler's outputs already carry.
 */
class IrTypeIdentity {
	public static function text(type:IrType):String {
		var out = new StringBuf();
		write(out, type);
		return out.toString();
	}

	/** The text of a list of types, as `[a,b]`. */
	public static function listText(types:Array<IrType>):String {
		var out = new StringBuf();
		writeList(out, types);
		return out.toString();
	}

	/** Whether two types have the same identity (the same `text`), compared without building either text. */
	public static function same(a:IrType, b:IrType):Bool
		return switch [a, b] {
			case [Void, Void], [I32, I32], [I64, I64], [Bool, Bool], [F32, F32], [F64, F64], [Bytes, Bytes], [I8, I8], [
				U8,
				U8
			],
				[I16, I16], [U16, U16], [U32, U32], [U64, U64], [
					RawPtr,
					RawPtr
				], [
					ManagedBytes,
					ManagedBytes
				],
				[
					Dyn,
					Dyn
				], [SharedRef, SharedRef], [
					TypeRef,
					TypeRef
				]:
				true;
			case [Nullable(x), Nullable(y)], [Array(x), Array(y)], [Iterator(x), Iterator(y)]:
				same(x, y);
			case [Enum(x), Enum(y)], [EnumTag(x), EnumTag(y)], [Obj(x), Obj(y)], [Abstract(x), Abstract(y)], [
				Virtual(x),
				Virtual(y)
			], [
				Structure(x),
				Structure(y)
			]:
				x == y;
			case [Function(xs, x), Function(ys, y)]: sameList(xs, ys) && same(x, y);
			default:
				false;
		};

	public static function sameList(a:Array<IrType>, b:Array<IrType>):Bool {
		if (a.length != b.length)
			return false;
		for (index in 0...a.length)
			if (!same(a[index], b[index]))
				return false;
		return true;
	}

	/** Stable runtime discriminator for an IR type. Exact type checks resolve collisions. */
	public static function id(type:IrType):Int {
		var text = text(type), hash:Int = -2128831035;
		var bytes = text.utf8Bytes();
		for (index in 0...bytes.length) {
			hash = Std.int(hash ^ bytes.get(index));
			hash = Std.int(hash * 16777619);
		}
		return hash;
	}

	/** Appends the type's text to `out`, for callers that build a larger text around it. */
	public static function write(out:StringBuf, type:IrType):Void
		switch type {
			case Void:
				out.add("Void");
			case I32:
				out.add("I32");
			case I64:
				out.add("I64");
			case Bool:
				out.add("Bool");
			case F32:
				out.add("F32");
			case F64:
				out.add("F64");
			case Bytes:
				out.add("Bytes");
			case RawPtr:
				out.add("RawPtr");
			case ManagedBytes:
				out.add("ManagedBytes");
			case Dyn:
				out.add("Dyn");
			case SharedRef:
				out.add("SharedRef");
			case TypeRef:
				out.add("TypeRef");
			case I8:
				out.add("I8");
			case U8:
				out.add("U8");
			case I16:
				out.add("I16");
			case U16:
				out.add("U16");
			case U32:
				out.add("U32");
			case U64:
				out.add("U64");
			case Nullable(element):
				wrapped(out, "Nullable(", element);
			case Array(element):
				wrapped(out, "Array(", element);
			case Iterator(element):
				wrapped(out, "Iterator(", element);
			case Enum(symbol):
				named(out, "Enum(", symbol);
			case EnumTag(symbol):
				named(out, "EnumTag(", symbol);
			case Obj(symbol):
				named(out, "Obj(", symbol);
			case Abstract(symbol):
				named(out, "Abstract(", symbol);
			case Virtual(symbol):
				named(out, "Virtual(", symbol);
			case Structure(symbol):
				named(out, "Structure(", symbol);
			case Function(arguments, result):
				out.add("Function(");
				writeList(out, arguments);
				out.add(",");
				write(out, result);
				out.add(")");
		}

	static inline function wrapped(out:StringBuf, prefix:String, element:IrType):Void {
		out.add(prefix);
		write(out, element);
		out.add(")");
	}

	static inline function named(out:StringBuf, prefix:String, symbol:SymbolId):Void {
		out.add(prefix);
		out.add(symbol.name());
		out.add(")");
	}

	static function writeList(out:StringBuf, types:Array<IrType>):Void {
		out.add("[");
		for (index in 0...types.length) {
			if (index > 0)
				out.add(",");
			write(out, types[index]);
		}
		out.add("]");
	}
}
