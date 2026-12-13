package compiler.ir.model;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.model.IrCallRequest.IrCallRequests;
import compiler.ir.names.IrReceiverCheck;
import compiler.ir.passes.enums.IrArrayRuntimeNatives;
import compiler.ir.passes.enums.IrEnumDynamicDispatch;
import compiler.ir.passes.objects.IrTypedDispatch;
import sys.thread.Mutex;

/**
 * A name the IR refers to, such as a call's target, backed directly by the compiler's process-wide `SymbolTable` (`SymbolId`):
 * one `IrSymbol` per interned string, so `id == symbolId().toInt()`, references compare by identity, and well-known runtime
 * symbol roles are classified once into `flags` instead of re-parsed as strings in every IR pass.
 *
 * Ids are dense and given in the order names are first seen in the process, so they may index tables but must never decide
 * the order of anything a compile writes: iterate in program order and look up by id.
 */
@:lifetime(permanent)
@:nullSafety(Strict)
final class IrSymbol {
	/** Symbol is `IrReceiverCheck.NAME` (`$receiver:check`). */
	public static inline final FLAG_RECEIVER_CHECK = 1;

	/** Symbol is `IrReferenceIdentity.NAME` (`$reference:same`). */
	public static inline final FLAG_REFERENCE_IDENTITY = 2;

	/** Symbol is `IrReceiverCheck.STRING_LENGTH` (`__string_length`). */
	public static inline final FLAG_STRING_LENGTH = 4;

	/** Symbol is a compiler-generated synthetic name starting with `$`. */
	public static inline final FLAG_SYNTHETIC = 8;

	/** Symbol allocates a fresh array (`IrReceiverCheck.allocatesArray`). */
	public static inline final FLAG_ALLOCATES_ARRAY = 16;

	/** Symbol is a runtime array storage helper (`IrArrayRuntimeNatives.isStorage`). */
	public static inline final FLAG_ARRAY_STORAGE = 32;

	/** Symbol is an array runtime helper that checks its array receiver (`IrReceiverCheck.readsArray`). */
	public static inline final FLAG_READS_ARRAY = 64;

	/** Symbol is the helper that boxes an enum as `Dynamic`, which names the enum (`IrEnumDynamicDispatch.boxName`). */
	public static inline final FLAG_ENUM_DYNAMIC_BOX = 128;

	/** Symbol is the helper that views an array of an enum as `Array<Dynamic>` (`IrEnumDynamicDispatch.viewName`). */
	public static inline final FLAG_ENUM_DYNAMIC_VIEW = 256;

	/** Symbol is a `haxeon_runtime` native guaranteed never to return null (`strings.c`, `bytes.c`, `arrays.c`). */
	public static inline final FLAG_NON_NULL_RETURN = 512;

	/** Symbol is `__string_equal`. */
	public static inline final FLAG_STRING_EQUAL = 1024;

	/** Typed interface dispatchers and their per-class adapters, including entries wrapped by ABI lowering. */
	public static inline final FLAG_TYPED_DISPATCH = 2048;

	public static inline final FLAG_TYPED_ADAPTER = 4096;

	/** Symbol is a static/type boot initializer (`__init`, `__init$*`, `$type:*`). */
	public static inline final FLAG_BOOT_INIT = 8192;

	/** Symbol is an optional-field storage helper (`$optional-field:*`). */
	public static inline final FLAG_OPTIONAL_FIELD = 16384;

	/** Symbol is a target-lowering helper/native (`IrTargetLowering.isTargetName`). */
	public static inline final FLAG_TARGET_LOWERING = 32768;

	/** The bits of `flags` above the `FLAG_*` ones hold the symbol's intrinsic (`intrinsic`). */
	static inline final INTRINSIC_SHIFT = 16;

	static inline final CHUNK_BITS = 12;
	static inline final CHUNK_SIZE = 1 << CHUNK_BITS;
	static inline final CHUNK_MASK = CHUNK_SIZE - 1;

	@:processWide("guards lazily creating an IrSymbol slot for a SymbolId")
	static final createLock = new Mutex();

	@:processWide("guards function-key numbering (`functionKey`)")
	static final functionKeyLock = new Mutex();

	/**
	 * The interned symbols indexed directly by `SymbolId.toInt()`, in chunks that never move once allocated, so `at` and
	 * `ofSymbol` hits need no lock.
	 */
	@:processWide("interned IR symbols by SymbolId: the chunks only fill")
	static final chunks:Array<Null<Array<Null<IrSymbol>>>> = [for (_ in 0...1 << 12) null];

	public final id:Int;
	public final name:String;

	/**
	 * Precomputed `FLAG_*` bitmask for well-known runtime/compiler symbols, computed once on creation, and above it the intrinsic the
	 * symbol names (`intrinsic`).
	 */
	public final flags:Int;

	/** Structured helper/place request decoded once on creation, or `IrCallRequest.None` for ordinary symbols. */
	public final request:IrCallRequest;

	/** The dense number of this name among the names of functions (`functionKey`); -1 before one is given. */
	var knownFunctionKey = -1;

	@:processWide("how many names of functions are numbered (`functionKey`), written under functionKeyLock")
	static var functionKeys = 0;

	@:processWide("the names of functions by their number (`functionKey`): the list only grows")
	static final byFunctionKey:Array<IrSymbol> = [];

	function new(id:Int, name:String) {
		this.id = id;
		this.name = name;
		this.flags = classifyFlags(name);
		this.request = IrCallRequests.of(name);
	}

	static function classifyFlags(name:String):Int {
		var len = name.length;
		if (len == 0)
			return 0;
		var first = StringTools.fastCodeAt(name, 0);
		if (first == 36) {
			var result = FLAG_SYNTHETIC;
			if (StringTools.startsWith(name, "$type:"))
				return result | FLAG_BOOT_INIT;
			if (StringTools.startsWith(name, "$optional-field:"))
				result |= FLAG_OPTIONAL_FIELD;
			if (compiler.ir.passes.target.IrTargetLowering.isTargetName(name))
				result |= FLAG_TARGET_LOWERING;
			if (len < 10)
				return result;
			var intrinsic = IrIntrinsic.of(name);
			if (intrinsic == IrIntrinsic.ReceiverCheck)
				return result | FLAG_RECEIVER_CHECK | (intrinsic << INTRINSIC_SHIFT);
			if (intrinsic == IrIntrinsic.ReferenceIdentity)
				return result | FLAG_REFERENCE_IDENTITY | (intrinsic << INTRINSIC_SHIFT);
			if (intrinsic != IrIntrinsic.NotIntrinsic)
				return result | (intrinsic << INTRINSIC_SHIFT);
			if (StringTools.startsWith(name, IrEnumDynamicDispatch.BOX_PREFIX))
				return result | FLAG_ENUM_DYNAMIC_BOX;
			if (StringTools.startsWith(name, IrEnumDynamicDispatch.VIEW_PREFIX))
				return result | FLAG_ENUM_DYNAMIC_VIEW;
			var original = IrTypedDispatch.originalEntryName(name);
			if (StringTools.startsWith(original, IrTypedDispatch.PREFIX))
				return result | FLAG_TYPED_DISPATCH;
			if (StringTools.startsWith(original, IrTypedDispatch.ADAPTER_PREFIX))
				return result | FLAG_TYPED_ADAPTER;
			return result;
		}
		if (len < 2 || first != 95 || StringTools.fastCodeAt(name, 1) != 95)
			return 0;
		if (name == "__init" || StringTools.startsWith(name, "__init$"))
			return FLAG_BOOT_INIT;
		if (len < 10)
			return 0;
		var result = compiler.ir.passes.target.IrTargetLowering.isTargetName(name) ? FLAG_TARGET_LOWERING : 0;
		if (name == IrReceiverCheck.STRING_LENGTH)
			return result | FLAG_STRING_LENGTH;
		if (name == "__string_equal")
			return result | FLAG_STRING_EQUAL;
		if (IrReceiverCheck.allocatesArray(name))
			result |= FLAG_ALLOCATES_ARRAY | FLAG_NON_NULL_RETURN;
		if (isNonNullRuntimeReturn(name))
			result |= FLAG_NON_NULL_RETURN;
		if (IrArrayRuntimeNatives.isStorage(name)) {
			result |= FLAG_ARRAY_STORAGE;
			if ((result & FLAG_ALLOCATES_ARRAY) == 0 && name != "__array_check_cast"
				&& StringTools.startsWith(name, "__array_"))
				result |= FLAG_READS_ARRAY;
		}
		return result;
	}

	static function isNonNullRuntimeReturn(name:String):Bool {
		if (StringTools.startsWith(name, "__string_"))
			return switch name {
				case "__string_concat", "__string_concat3", "__string_concat4", "__string_concat5",
					"__string_concat6", "__string_concat7", "__string_concat8", "__string_from_int",
					"__string_from_f64", "__string_from_char_code", "__string_from_bytes", "__string_buffer_new",
					"__string_buffer_to_string", "__string_byte_slice", "__string_substr", "__string_substring",
					"__string_char_at", "__string_ltrim", "__string_rtrim", "__string_trim",
					"__string_to_lower_case", "__string_to_upper_case", "__string_replace", "__string_split":
					true;
				default: false;
			};
		if (StringTools.startsWith(name, "__bytes_"))
			return switch name {
				case "__bytes_alloc", "__bytes_of_string", "__bytes_sub", "__bytes_to_string",
					"__bytes_get_string", "__bytes_of_data":
					true;
				default: false;
			};
		if (StringTools.startsWith(name, "__array_"))
			return StringTools.startsWith(name, "__array_copy_")
				|| StringTools.startsWith(name, "__array_concat_")
				|| StringTools.startsWith(name, "__array_slice_")
				|| StringTools.startsWith(name, "__array_splice_")
				|| StringTools.startsWith(name, "__array_join_");
		return name == "__std_string";
	}

	/** Underlying process-wide `SymbolId` (`id == symbolId().toInt()`). */
	public inline function symbolId():SymbolId
		return SymbolId.fromInt(id);

	/** The intrinsic this symbol names (`IrIntrinsic`), or `NotIntrinsic`: a call switches on it, not on the name. */
	public inline function intrinsic():IrIntrinsic
		return cast(flags >>> INTRINSIC_SHIFT);

	/** Whether all bits in `mask` are set on this symbol. */
	public inline function hasFlag(mask:Int):Bool
		return (flags & mask) != 0;

	/** The symbol for `name`, interned through the process-wide `SymbolTable`. */
	public static function of(name:String):IrSymbol
		return ofSymbol(SymbolTable.intern(name));

	/** The `IrSymbol` for an already-interned `SymbolId` (lock-free on hits, zero string hashing). */
	public static function ofSymbol(symbolId:SymbolId):IrSymbol {
		var raw = symbolId.toInt();
		var ci = raw >> CHUNK_BITS;
		var chunk = chunks[ci];
		if (chunk != null) {
			var existing = chunk[raw & CHUNK_MASK];
			if (existing != null)
				return existing;
		}
		createLock.acquire();
		chunk = chunks[ci];
		if (chunk == null) {
			if (ci >= chunks.length) {
				createLock.release();
				throw new InternalError('More than ${chunks.length * CHUNK_SIZE} IR symbols');
			}
			chunk = [];
			chunk.resize(CHUNK_SIZE);
			chunks[ci] = chunk;
		}
		var slot = raw & CHUNK_MASK;
		var existing = chunk[slot];
		if (existing == null) {
			existing = new IrSymbol(raw, SymbolTable.nameOf(symbolId));
			chunk[slot] = existing;
		}
		createLock.release();
		return existing;
	}

	/** The symbol with id `id`, which must be one `of` or `ofSymbol` has given. */
	public static function at(id:Int):IrSymbol {
		var chunk = chunks[id >> CHUNK_BITS];
		var symbol = chunk == null ? null : chunk[id & CHUNK_MASK];
		if (symbol == null)
			throw new InternalError('No IR symbol $id');
		return symbol;
	}

	/**
	 * A dense number for this name as the name of a function, given the first time a table keyed by function asks for it: the
	 * stages' memos (`IrStageQueries`) are columns by this number, which counts only the names of functions, not every name the
	 * IR refers to.
	 */
	public inline function functionKey():Int
		return knownFunctionKey >= 0 ? knownFunctionKey : giveFunctionKey();

	function giveFunctionKey():Int {
		functionKeyLock.acquire();
		if (knownFunctionKey < 0) {
			knownFunctionKey = functionKeys++;
			byFunctionKey.push(this);
		}
		functionKeyLock.release();
		return knownFunctionKey;
	}

	/** The number `functionKey` gave this name, or -1 when none was asked for: no function was keyed by it. */
	public inline function givenFunctionKey():Int
		return knownFunctionKey;

	/** The symbol for `name` when the name was seen as an `IrSymbol`, else null: unlike `of`, it interns nothing. */
	public static function known(name:String):Null<IrSymbol> {
		var sid = SymbolTable.known(name);
		if (sid.isNone() && name.length > 0)
			return null;
		var raw = sid.toInt();
		var chunk = chunks[raw >> CHUNK_BITS];
		return chunk == null ? null : chunk[raw & CHUNK_MASK];
	}

	/** How many names of functions are numbered (`functionKey`): every number given so far is below it. */
	public static function functionKeysGiven():Int {
		functionKeyLock.acquire();
		var count = functionKeys;
		functionKeyLock.release();
		return count;
	}

	/** The symbol whose `functionKey` is `key`. */
	public static function ofFunctionKey(key:Int):IrSymbol {
		functionKeyLock.acquire();
		var symbol = byFunctionKey[key];
		functionKeyLock.release();
		return symbol;
	}

	public function toString():String
		return name;
}
