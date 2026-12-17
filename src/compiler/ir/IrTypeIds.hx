package compiler.ir;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrType;
import sys.thread.Mutex;

/**
 * Dense ids for IR types, one table for the process, like `IrSymbol`: equal types (by `IrTypeIdentity.same`) get one id, in the
 * order the process first sees them, so ids may index tables but must never decide the order of anything a compile writes. An
 * `IrBody` holds its types as these ids, so two of its types compare as two integers, and a cache by id stays valid across
 * compiles. The table only grows.
 */
@:threadSafe
@:nullSafety(Strict)
class IrTypeIds {
	/** The types without parts have the first ids, in `simpleId`'s order, so most lookups take neither the lock nor a hash. */
	public static inline final SIMPLE_COUNT = 18;

	@:processWide("interned types: a type always denotes the same id, and the table only grows")
	static final ids = simpleIds();

	@:processWide("guards interning, which the compile and census threads may both do")
	static final lock = new Mutex();

	/**
	 * The interned types by id, at a length past the last id (the slots past it are null): interning never resizes it but
	 * replaces it with a longer copy, so
	 * `type`, which every read of a body's types goes through, is one array read with no lock. An id reaches a reader only after
	 * `id` stored it, in the array the reader then finds here or a later copy.
	 */
	@:processWide("interned types, by id: only filled, or replaced by a longer copy, under the lock")
	static var byId:Array<Null<IrType>> = firstTypes();

	@:processWide("interned type names as SymbolId, parallel to byId; NONE for unnamed types")
	static var byIdSymbol:Array<SymbolId> = firstSymbols();

	@:processWide("how many types are interned, written under the lock")
	static var count = SIMPLE_COUNT;

	/** How many type ids have been interned so far. */
	public static inline function given():Int
		return count;

	/** The id of `type`, given the first time a type equal to it is seen. */
	public static function id(type:IrType):Int {
		var simple = simpleId(type);
		if (simple >= 0)
			return simple;
		lock.acquire();
		try {
			var result = intern(type);
			lock.release();
			return result;
		} catch (error:haxe.Exception) {
			lock.release();
			throw error;
		}
	}

	/** Whether two lists of type ids name the same types, in order. */
	public static function sameList(left:haxe.ds.ReadOnlyArray<Int>, right:haxe.ds.ReadOnlyArray<Int>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	/** The type with id `id`, which must be one `id` has given: the table's own instance, shared by everything that reads it. */
	public static function type(id:Int):IrType {
		var type = byId[id];
		if (type == null)
			throw unknown(id);
		return type;
	}

	/**
	 * The interned `SymbolId` of the named type with id `id` (`Obj`, `Enum`, `EnumTag`, `Virtual`, `Abstract`, `Structure`),
	 * or `SymbolId.NONE` for unnamed types. Lock-free single array load.
	 */
	public static inline function symbolId(id:Int):SymbolId
		return byIdSymbol[id];

	/**
	 * Whether `id` is an unboxed scalar primitive (`Void`, `Bool`, `I8..U64`, `F32`, `F64`): a single integer check,
	 * avoiding `byId[id]` and an `IrType` switch in hot passes.
	 */
	public static inline function isScalarId(id:Int):Bool
		return id >= 0 && id < FIRST_SIMPLE_REFERENCE;

	/** The first id of a simple reference type (`Bytes`); every simple type before it is a scalar. */
	static inline final FIRST_SIMPLE_REFERENCE = 12;

	static function unknown(id:Int):InternalError
		return new InternalError('No IR type has id $id');

	public static inline function simpleId(type:IrType):Int
		return switch type {
			case Void: 0;
			case I32: 1;
			case I64: 2;
			case Bool: 3;
			case F32: 4;
			case F64: 5;
			case I8: 6;
			case U8: 7;
			case I16: 8;
			case U16: 9;
			case U32: 10;
			case U64: 11;
			case Bytes: 12;
			case RawPtr: 13;
			case ManagedBytes: 14;
			case Dyn: 15;
			case TypeRef: 16;
			case SharedRef: 17;
			default: -1;
		};

	static function simpleTypes():Array<IrType>
		return [
			Void, I32, I64, Bool, F32, F64, I8, U8, I16, U16, U32, U64, Bytes, RawPtr, ManagedBytes, Dyn, TypeRef,
			SharedRef
		];

	static function simpleIds():IrTypeMap<Int> {
		var map = new IrTypeMap<Int>(), types = simpleTypes();
		for (index in 0...types.length)
			map.set(types[index], index);
		return map;
	}

	static function firstTypes():Array<Null<IrType>> {
		var types:Array<Null<IrType>> = [for (type in simpleTypes()) type];
		types.resize(1 << 12);
		return types;
	}

	static function firstSymbols():Array<SymbolId>
		return [for (_ in 0...1 << 12) SymbolId.NONE];

	/**
	 * `id` under the lock. A new type is kept as the table's own instance, its parts the table's instances and its argument list
	 * a copy, so a caller that later changes a list it passed cannot change a key.
	 */
	static function intern(type:IrType):Int {
		var known = ids.get(type);
		if (known != null)
			return known;
		var own = switch type {
			case Nullable(element): Nullable(part(element));
			case Array(element): Array(part(element));
			case Iterator(element): Iterator(part(element));
			case Function(arguments, result): Function([for (argument in arguments) part(argument)], part(result));
			case _: type;
		}
		var sym = switch own {
			case Obj(name) | Enum(name) | EnumTag(name) | Virtual(name) | Abstract(name) | Structure(name):
				SymbolTable.intern(name);
			case _:
				SymbolId.NONE;
		}
		var result = count, types = byId, symbols = byIdSymbol;
		if (result == types.length) {
			var grown = result * 2;
			types = types.copy();
			types.resize(grown);
			byId = types;
			symbols = symbols.copy();
			while (symbols.length < grown)
				symbols.push(SymbolId.NONE);
			byIdSymbol = symbols;
		}
		symbols[result] = sym;
		types[result] = own;
		ids.set(own, result);
		count = result + 1;
		return result;
	}

	static inline function part(of:IrType):IrType {
		var simple = simpleId(of);
		return IrTypeIds.type(simple >= 0 ? simple : intern(of));
	}
}
