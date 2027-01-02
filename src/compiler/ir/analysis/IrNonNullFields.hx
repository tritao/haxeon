package compiler.ir.analysis;

import compiler.core.ErrorStream;
import compiler.core.HostEnv;
import compiler.core.InternalError;
import compiler.core.QualifiedName;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrFunction;
import compiler.ir.IrFunction.IrRetention;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch.IrNonNullScratch;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.analysis.IrNonNullFacts.IrNonNullFlowQuery;
import compiler.ir.reuse.IrFunctionValues;

/**
 * The fields the contributions name, `Class.field` as the class the receiver's type names and the field, numbered the first time
 * one is named: a contribution keeps numbers, and the whole-program step reads them without making a key. A session keeps one
 * with the contributions (`HlFunctionQueries`), which only grows, as the field names of a program do.
 */
class IrFieldKeys {
	/** Sentinel owner for a direct-call return source (`callKeyBySymbol`), never a class name. */
	public static inline final CALL_OWNER = "()";

	/** Sentinel owner for a static field (`globalKeyBySymbol`), never a class name. */
	public static inline final GLOBAL_OWNER = "$global";

	public final callOwnerId:SymbolId = SymbolTable.intern(CALL_OWNER);
	public final globalOwnerId:SymbolId = SymbolTable.intern(GLOBAL_OWNER);

	final ids:SymbolMap<Map<Int, Int>> = new SymbolMap();

	/** By key, its class and its field (or `CALL_OWNER`/`GLOBAL_OWNER` and symbol name). */
	public final owners:Array<String> = [];

	public final fields:Array<String> = [];

	/** By key, the interned `SymbolId` of its owner and its field. */
	public final ownerIds:Array<SymbolId> = [];

	public final fieldIds:Array<SymbolId> = [];

	public function new() {}

	/** The key of field `field` of class `owner`. */
	public function key(owner:String, field:String):Int
		return keyById(SymbolTable.intern(owner), owner, IrSymbol.of(field));

	/** The key representing the return value of direct calls to `callee`. */
	public inline function callKeyBySymbol(callee:IrSymbol):Int
		return keyById(callOwnerId, CALL_OWNER, callee);

	/** The key representing static field `global`. */
	public inline function globalKeyBySymbol(global:IrSymbol):Int
		return keyById(globalOwnerId, GLOBAL_OWNER, global);

	/** Fast `SymbolId` + `IrSymbol` variant of `key` (zero string hashing, zero mutex). */
	public function keyById(ownerId:SymbolId, owner:String, fieldSym:IrSymbol):Int {
		var byField = ids.get(ownerId);
		if (byField == null)
			ids.set(ownerId, byField = []);
		var fieldId = fieldSym.id;
		var known = byField.get(fieldId);
		if (known != null)
			return known;
		var made = owners.length;
		byField.set(fieldId, made);
		owners.push(owner);
		fields.push(fieldSym.name);
		ownerIds.push(ownerId);
		fieldIds.push(fieldSym.symbolId());
		return made;
	}

	/** How many keys there are. */
	public inline function count():Int
		return owners.length;

	/** The key here of the field that `other` numbered `key`; a source that is no key (negative, `IrObjectInit`) is itself. */
	public inline function of(other:IrFieldKeys, key:Int):Int
		return key < 0 ? key : keyById(other.ownerIds[key], other.owners[key], IrSymbol.ofSymbol(other.fieldIds[key]));

	/** Key `key` as text, `Class.field`: for diagnostics. */
	public inline function text(key:Int):String
		return owners[key] + "." + fields[key];
}

/**
 * What the whole-program step of `IrNonNullFields` reads of one function, from it alone: the field stores it makes, the objects it
 * makes and the fields it sets on each before anything else sees it. A function with none of these has `NONE`.
 *
 * Fields are keys (`IrFieldKeys`): the class the receiver's type names and the field, resolved to the declaring class later. A
 * stored value is non-null when its definition says so at a glance (`IrNonNullFields.fresh`); one that is a field read is non-null
 * when that field is.
 */
class IrFieldStores {
	@:processWide("the contribution of a function that stores, makes and reflects nothing, never changed")
	public static final NONE = new IrFieldStores();

	// An absent list has no entries. Readers share immutable empty views. Only writers allocate storage.
	@:processWide("read-only empty field keys")
	static final EMPTY_KEYS:std.collections.ReadonlyArray<Int> = [];
	@:processWide("read-only empty field names")
	static final EMPTY_NAMES:std.collections.ReadonlyArray<String> = [];
	@:processWide("read-only empty initializations")
	static final EMPTY_INITS:std.collections.ReadonlyArray<IrObjectInit> = [];

	public static inline function ints(values:Null<Array<Int>>):std.collections.ReadonlyArray<Int>
		return values == null ? EMPTY_KEYS : values;

	public static inline function texts(values:Null<Array<String>>):std.collections.ReadonlyArray<String>
		return values == null ? EMPTY_NAMES : values;

	public static inline function objects(values:Null<Array<IrObjectInit>>):std.collections.ReadonlyArray<IrObjectInit>
		return values == null ? EMPTY_INITS : values;

	public static inline function append<T>(values:Null<Array<T>>, value:T):Array<T> {
		if (values == null) return [value];
		values.push(value);
		return values;
	}

	public static inline function containsInt(values:Null<Array<Int>>, target:Int):Bool {
		if (values == null)
			return false;
		var found = false;
		for (v in values)
			if (v == target) {
				found = true;
				break;
			}
		return found;
	}

	public static inline function containsText(values:Null<Array<String>>, target:String):Bool {
		if (values == null)
			return false;
		var found = false;
		for (v in values)
			if (v == target) {
				found = true;
				break;
			}
		return found;
	}

	/** The fields it may store null in. */
	public var nullable:Null<Array<Int>>;

	/** Pairs of a field and the field whose value it stores: non-null when the second is. */
	public var copied:Null<Array<Int>>;

	/** Field names it writes on a receiver that is no class (dynamic, structural); `*` for any name. */
	public var anyOwner:Null<Array<String>>;

	/**
	 * Triples of a callee, a receiver class and a field name for its calls that pass a dynamic first argument with another after
	 * it, which a reflective write (`IrNonNullFields.isReflectiveWrite`) is: the class the argument was converted from, `()`
	 * and the callee when a call returned it (no class's when that makes a dynamic object), or `*` when it cannot be told; the
	 * name when it is a constant string, else `*`.
	 */
	public var dynamicCalls:Null<Array<String>>;

	/**
	 * The objects it makes, or the receiver it initializes when it is a constructor (`IrObjectInit`), each with what it sets
	 * before the object escapes.
	 */
	public var inits:Null<Array<IrObjectInit>>;

	/** The functions it makes a closure of, which whatever holds the closure may call with any argument. */
	public var closures:Null<Array<String>>;

	/**
	 * Its direct calls that pass an argument that may be null and is not non-null at a glance, but of runtime functions: the callee
	 * of each in `callees`, and in `passed` the number of such arguments, then the index and the source (`IrObjectInit.UNKNOWN`, a
	 * field key or one of its own arguments, `IrObjectInit.argument`) of each.
	 */
	public var callees:Null<Array<String>>;

	public var passed:Null<Array<Int>>;

	/**
	 * Its virtual method calls (`IrOpcode.MethodCall`) on a concrete class receiver that pass at least one argument (at index >= 1)
	 * that may be null and is not non-null at a glance: the `(class, method)` key of each in `methodCallees`, and in `methodPassed`
	 * the number of such arguments, then the index and the source of each, as in `passed`.
	 */
	public var methodCallees:Null<Array<Int>>;

	public var methodPassed:Null<Array<Int>>;

	/** Method names called or read on a receiver that is no concrete class (dynamic, virtual, structural). */
	public var dynamicMethods:Null<Array<String>>;

	/** Whether any `Return` terminator returns a value that may be null and is not a tracked source. */
	public var returnNullable:Bool = false;

	/** Field keys, call-return keys, global keys, or own-argument sources returned by `Return` terminators. */
	public var returnSources:Null<Array<Int>>;

	/** Static field keys (`GLOBAL_OWNER`) written by `GlobalSet` with a value not proven non-null. */
	public var globalNullable:Null<Array<Int>>;

	/** Pairs of `(globalKey, source)` for `GlobalSet` storing a tracked source. */
	public var globalCopied:Null<Array<Int>>;

	/** Static field keys unconditionally set in this boot/entry function's entry block before any read or branch. */
	public var globalInits:Null<Array<Int>>;

	/** Boot initializer callees unconditionally called in this boot/entry function's entry block. */
	public var globalInitCalls:Null<Array<String>>;

	/** Reference-typed static field keys read by `GlobalGet` (not preceded by a fresh `GlobalSet` in the same boot block). */
	public var globalReads:Null<Array<Int>>;

	/** Deduplicated direct `Call` callees (excluding non-boot `__` runtime intrinsics), for boot reachability without body decode. */
	public var directCalls:Null<Array<String>>;

	/** Deduplicated concrete `MethodCall` `(owner, method)` keys, for boot reachability without body decode. */
	public var directMethods:Null<Array<Int>>;

	public function new() {}

	inline function isEmpty():Bool
		return nullable == null && copied == null && anyOwner == null && dynamicCalls == null
			&& inits == null && closures == null && callees == null && methodCallees == null
			&& dynamicMethods == null && !returnNullable && returnSources == null
			&& globalNullable == null && globalCopied == null && globalInits == null
			&& globalInitCalls == null && globalReads == null && directCalls == null
			&& directMethods == null;

	/** This contribution, or `NONE` when it has nothing. */
	public function settled():IrFieldStores
		return isEmpty() ? NONE : this;

	/** Numbers its field keys, which `from` numbered, in `to` instead. */
	public function renumber(from:IrFieldKeys, to:IrFieldKeys):Void {
		if (this == NONE)
			return;
		inline function each(keys:Null<Array<Int>>):Void
			if (keys != null)
				for (index in 0...keys.length)
					keys[index] = to.of(from, keys[index]);
		// Runs of a count, then that many pairs of an argument's index and its source: only the sources are keys.
		inline function eachPassed(runs:Null<Array<Int>>):Void
			if (runs != null) {
				var at = 0;
				while (at < runs.length) {
					var count = runs[at++];
					for (_ in 0...count) {
						runs[at + 1] = to.of(from, runs[at + 1]);
						at += 2;
					}
				}
			}
		each(nullable);
		each(copied);
		for (init in objects(inits))
			each(init.sources);
		eachPassed(passed);
		each(methodCallees);
		eachPassed(methodPassed);
		each(returnSources);
		each(globalNullable);
		each(globalCopied);
		each(globalInits);
		each(globalReads);
		each(directMethods);
	}

	/** Whether `other` reads the same as this (`--check-reuse`). */
	public function same(other:IrFieldStores):Bool {
		if (!sameValues(nullable, other.nullable) || !sameValues(copied, other.copied)
			|| !sameValues(anyOwner, other.anyOwner)
			|| !sameValues(dynamicCalls, other.dynamicCalls)
			|| !sameValues(closures, other.closures) || !sameValues(callees, other.callees)
			|| !sameValues(passed, other.passed) || !sameValues(methodCallees, other.methodCallees)
			|| !sameValues(methodPassed, other.methodPassed)
			|| !sameValues(dynamicMethods, other.dynamicMethods)
			|| returnNullable != other.returnNullable || !sameValues(returnSources, other.returnSources)
			|| !sameValues(globalNullable, other.globalNullable) || !sameValues(globalCopied, other.globalCopied)
			|| !sameValues(globalInits, other.globalInits)
			|| !sameValues(globalInitCalls, other.globalInitCalls)
			|| !sameValues(globalReads, other.globalReads)
			|| !sameValues(directCalls, other.directCalls)
			|| !sameValues(directMethods, other.directMethods)
			|| objects(inits).length != objects(other.inits).length)
			return false;
		for (index in 0...objects(inits).length)
			if (!objects(inits)[index].same(objects(other.inits)[index]))
				return false;
		return true;
	}

	/** Writes `stores` for the query store, each field key as its class and field, which a later session numbers again. */
	public static function write(stores:IrFieldStores, keys:IrFieldKeys,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.flag(stores == NONE);
		if (stores == NONE)
			return;
		writeKeys(stores.nullable, keys, output);
		writeKeys(stores.copied, keys, output);
		writeTexts(stores.anyOwner, output);
		writeTexts(stores.dynamicCalls, output);
		var inits = objects(stores.inits);
		output.count(inits.length);
		for (init in inits) {
			output.text(init.type);
			output.flag(init.constructor);
			writeTexts(init.names, output);
			writeKeys(init.sources, keys, output);
			output.int(init.after);
			output.flag(init.called != null);
			if (init.called != null)
				output.text(init.called);
			output.flag(init.contained);
		}
		writeTexts(stores.closures, output);
		var callees = texts(stores.callees), passed = ints(stores.passed);
		output.count(callees.length);
		var at = 0;
		for (callee in callees) {
			output.text(callee);
			var count = passed[at++];
			output.count(count);
			for (_ in 0...count) {
				output.int(passed[at++]);
				writeKey(passed[at++], keys, output);
			}
		}
		var methodCallees = ints(stores.methodCallees), methodPassed = ints(stores.methodPassed);
		output.count(methodCallees.length);
		at = 0;
		for (callee in methodCallees) {
			writeKey(callee, keys, output);
			var count = methodPassed[at++];
			output.count(count);
			for (_ in 0...count) {
				output.int(methodPassed[at++]);
				writeKey(methodPassed[at++], keys, output);
			}
		}
		writeTexts(stores.dynamicMethods, output);
		output.flag(stores.returnNullable);
		writeKeys(stores.returnSources, keys, output);
		writeKeys(stores.globalNullable, keys, output);
		writeKeys(stores.globalCopied, keys, output);
		writeKeys(stores.globalInits, keys, output);
		writeTexts(stores.globalInitCalls, output);
		writeKeys(stores.globalReads, keys, output);
		writeTexts(stores.directCalls, output);
		writeKeys(stores.directMethods, keys, output);
	}

	/** Reads what `write` wrote, numbering its field keys in `keys`. */
	public static function read(keys:IrFieldKeys, input:compiler.query.QueryStore.QueryStoreReader):IrFieldStores {
		if (input.flag())
			return NONE;
		var stores = new IrFieldStores();
		stores.nullable = readKeys(null, keys, input);
		stores.copied = readKeys(null, keys, input);
		stores.anyOwner = readTexts(null, input);
		stores.dynamicCalls = readTexts(null, input);
		for (_ in 0...input.count()) {
			var init = new IrObjectInit(input.text(), input.flag());
			readTexts(init.names, input);
			readKeys(init.sources, keys, input);
			init.after = input.int();
			if (input.flag())
				init.setCalled(input.text());
			init.contained = input.flag();
			stores.inits = append(stores.inits, init.sealed());
		}
		stores.closures = readTexts(null, input);
		for (_ in 0...input.count()) {
			stores.callees = append(stores.callees, input.text());
			var count = input.count();
			stores.passed = append(stores.passed, count);
			for (_ in 0...count) {
				stores.passed = append(stores.passed, input.int());
				stores.passed = append(stores.passed, readKey(keys, input));
			}
		}
		for (_ in 0...input.count()) {
			stores.methodCallees = append(stores.methodCallees, readKey(keys, input));
			var count = input.count();
			stores.methodPassed = append(stores.methodPassed, count);
			for (_ in 0...count) {
				stores.methodPassed = append(stores.methodPassed, input.int());
				stores.methodPassed = append(stores.methodPassed, readKey(keys, input));
			}
		}
		stores.dynamicMethods = readTexts(null, input);
		stores.returnNullable = input.flag();
		stores.returnSources = readKeys(null, keys, input);
		stores.globalNullable = readKeys(null, keys, input);
		stores.globalCopied = readKeys(null, keys, input);
		stores.globalInits = readKeys(null, keys, input);
		stores.globalInitCalls = readTexts(null, input);
		stores.globalReads = readKeys(null, keys, input);
		stores.directCalls = readTexts(null, input);
		stores.directMethods = readKeys(null, keys, input);
		return stores;
	}

	static function writeKeys(items:Null<Array<Int>>, keys:IrFieldKeys,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		var values = ints(items);
		output.count(values.length);
		for (value in values)
			writeKey(value, keys, output);
	}

	/** A source as its class and field when it is a key; any other (`IrObjectInit.FRESH`, an argument) as an empty class and itself. */
	static function writeKey(value:Int, keys:IrFieldKeys, output:compiler.query.QueryStore.QueryStoreWriter):Void
		if (value < 0) {
			output.text("");
			output.int(value);
		} else {
			output.text(keys.owners[value]);
			output.text(keys.fields[value]);
		}

	static function readKeys(into:Null<Array<Int>>, keys:IrFieldKeys,
			input:compiler.query.QueryStore.QueryStoreReader):Null<Array<Int>> {
		for (_ in 0...input.count())
			into = append(into, readKey(keys, input));
		return into;
	}

	static function readKey(keys:IrFieldKeys, input:compiler.query.QueryStore.QueryStoreReader):Int {
		var owner = input.text();
		return owner == "" ? input.int() : keys.key(owner, input.text());
	}

	static function writeTexts(items:Null<Array<String>>, output:compiler.query.QueryStore.QueryStoreWriter):Void {
		var values = texts(items);
		output.count(values.length);
		for (value in values)
			output.text(value);
	}

	static function readTexts(into:Null<Array<String>>,
			input:compiler.query.QueryStore.QueryStoreReader):Null<Array<String>> {
		for (_ in 0...input.count())
			into = append(into, input.text());
		return into;
	}

	public static function sameInts(a:Array<Int>, b:Array<Int>):Bool
		return sameValues(a, b);

	static function sameValues<T>(a:Null<Array<T>>, b:Null<Array<T>>):Bool {
		if (a == null || b == null)
			return a == b;
		if (a.length != b.length)
			return false;
		for (index in 0...a.length)
			if (a[index] != b[index])
				return false;
		return true;
	}
}

/**
 * The fields one object is given before anything but its own initialization sees it: on the block that makes it (`NewObject`) or
 * from the entry of its constructor, every field it stores a non-null value in before the first row that reads it or lets it go.
 * A call of a constructor on it is followed: the fields that constructor sets count (`IrNonNullFields`), and when the constructor
 * lets nothing see the object, so do the fields set after the call.
 */
class IrObjectInit {
	/** A set value that is non-null at a glance, rather than a field's (`sources`). */
	public static inline final FRESH = -1;

	/** A value nothing tells non-null: neither at a glance, nor a field's, nor an argument's. */
	public static inline final UNKNOWN = -2;

	/** The source that is argument `index` of the function the value is in: non-null when that argument is. */
	public static inline function argument(index:Int):Int
		return -3 - index;

	/** The argument index of `source`, or a negative number when it is no argument (`argument`). */
	public static inline function argumentOf(source:Int):Int
		return -3 - source;

	/** The class made; for a constructor, the class whose constructor it is. */
	public final type:String;

	/** Interned `SymbolId` of `type`. */
	public final typeId:SymbolId;

	/** Whether this is a constructor's own initialization of its receiver rather than an object it makes. */
	public final constructor:Bool;

	/**
	 * The fields set before the constructor call, or before the first escape, then from `after` on those set after that call until
	 * the next escape; each with the key of the field whose value it copies in `sources`, the argument it stores (`argument`), or
	 * `FRESH`.
	 */
	public var names(default, null):Array<String> = [];

	public var sources(default, null):Array<Int> = [];

	/** Where the fields set after the constructor call start in `names`. */
	public var after = -1;

	/** The class whose constructor is called on it, or null. */
	public var called:Null<String> = null;

	/** Interned `SymbolId` of `called`, or `SymbolId.NONE` when `called == null`. */
	public var calledId:SymbolId = compiler.core.Symbol.SymbolId.NONE;

	/** Whether nothing but its own initialization sees the receiver (for a constructor: in the whole function). */
	public var contained = false;

	public function new(type:String, constructor:Bool) {
		this.type = type;
		this.typeId = SymbolTable.intern(type);
		this.constructor = constructor;
	}

	@:processWide("an empty list, only ever read")
	static final NO_NAMES:Array<String> = [];

	@:processWide("an empty list, only ever read")
	static final NO_SOURCES:Array<Int> = [];

	/** Holds shared empty lists in place of its own: nothing is added to a record once it is read. */
	public function sealed():IrObjectInit {
		if (names.length == 0) {
			names = NO_NAMES;
			sources = NO_SOURCES;
		}
		return this;
	}

	/** Sets `called` and its interned `calledId`. */
	public inline function setCalled(name:String):Void {
		called = name;
		calledId = SymbolTable.intern(name);
	}

	/** Records that field `name` is set to a value non-null as `source` (a key, or `FRESH`) is. */
	public inline function set(name:String, source:Int):Void {
		names.push(name);
		sources.push(source);
	}

	/** Clears any recorded non-null initialization of field `name` after a potentially-null overwrite. */
	public function remove(name:String):Void {
		var write = 0;
		for (read in 0...names.length) {
			if (names[read] == name) {
				if (after > write)
					after--;
				continue;
			}
			if (write != read) {
				names[write] = names[read];
				sources[write] = sources[read];
			}
			write++;
		}
		names.truncate(write);
		sources.truncate(write);
	}

	/** The end of the fields set before the constructor call. */
	public inline function beforeEnd():Int
		return after < 0 ? names.length : after;

	public function same(other:IrObjectInit):Bool
		return type == other.type && constructor == other.constructor && after == other.after && called == other.called
			&& contained == other.contained && names.join("\n") == other.names.join("\n")
			&& IrFieldStores.sameInts(sources, other.sources);
}

/** What reading functions into `IrFieldStores` one after the other works with: one thread's own. */
private class IrFunctionStoresReader {
	public final keys:IrFieldKeys;
	public final graph = new IrBodyGraph();
	public final scratch = new IrNonNullScratch();

	public function new(keys:IrFieldKeys)
		this.keys = keys;
}

/**
 * The fields of classes that are never null once the object is constructed, and the arguments, returns and static fields never
 * null, combining ADR 0041 Stage 3 declared non-nullability (on strict-checked IR, after `IrUncheckedNulls` clears any place
 * unchecked code can reach) with whole-program greatest-fixed-point inference over the final program; the backends drop the
 * null check of a dereference of a value read from such a place (`IrNonNullFacts`). Whole-program inference remains essential
 * alongside declarations for unchecked (`@:nullSafety(Off)`) code and for `Null<T>` places that never hold `null` in the closed
 * program.
 *
 * A field `C.f` holding a reference qualifies when declared non-null or when:
 * - every object of `C` or a subclass is made in the program (`NewObject`), and no native makes one: none returns one, and
 *   none makes an object of any class without its constructor (`isInstanceAllocation`);
 * - each of them is given a non-null `f` before anything but its initialization sees it (`IrObjectInit`): the block that makes
 *   it, or the constructors it runs, set `f` before the object is read, passed on or stored; so `f` is never read null, not even
 *   from the constructor (a read in a constructor stops what counts as set before it);
 * - every store of `f` anywhere stores a non-null value: a fresh object, a constant string, a closure, a new array, a method's
 *   receiver, the value of a field that qualifies, or an argument that qualifies (the greatest set that holds);
 * - nothing writes `f` but those stores: no write through a dynamic or structural receiver, nor by reflection, names it, and no
 *   reflective write names a field it cannot see (which rules out every field).
 *
 * An argument of function `g` holding a reference qualifies when every call of `g` is a direct call the program shows, and each
 * passes a value non-null as a stored one must be (the same greatest set). So `g` must be called only so (`directlyCalled`):
 * - it is code the program wrote (`Ordinary`, or a specialization of it), not named as a runtime function or a generated
 *   helper is (`__`, `$`): a backend or the runtime calls those, with arguments no call shows;
 * - it is not the entry, nor kept or exposed (the host calls those by name), nor a method (dispatch and reflection by name
 *   reach those), nor a native or a function a native names as one the runtime calls;
 * - no closure is made of it, and no two functions have its name.
 *
 * What it reads of each function it reads from that function alone (`IrFieldStores`), kept by the session while the function is
 * the same object (`IrFunctionValues`), so a build reads only the functions it made. The step over the program combines them on
 * numbers: each declared field of the program is a slot, and so is each argument of a function only called directly, and a
 * contribution's keys resolve to slots once per build.
 */
class IrNonNullFields {
	static final NONE:SymbolMap<Bool> = new SymbolMap();

	/** The value of `resolved` for a key not resolved yet. */
	static inline final UNRESOLVED = -2;

	final functions:Array<IrFunction>;
	final objects:Array<IrObject>;
	final keys:IrFieldKeys;

	/**
	 * What the step read besides the functions' bodies, kept only for a session's next program (when the contributions are kept):
	 * each function's contribution, the objects, natives and C natives. A later program that reads the same takes the solution as
	 * it is (`IrNonNullInputs.same`).
	 */
	final inputs:Null<IrNonNullInputs>;

	/** By object `SymbolId`, its index in `objects`. */
	var indices:SymbolMap<Int> = new SymbolMap();

	/** By object index, the index of its base, or -1. */
	var bases:Array<Int> = [];

	/** By object index, its first slot: the slots of its fields, in order, are `slots[object] ...`. */
	var slots:Array<Int> = [];

	/** By slot, whether the field may still be never null (the greatest set that holds, once solved). */
	var candidates:Array<Bool> = [];

	/** By key, the slot of the field it names as declared, -1 when no class declares it, or `UNRESOLVED`. */
	var resolved:Array<Int> = [];

	/** By class `SymbolId`, the fields known non-null on a receiver of that type, as asked for. */
	var known:SymbolMap<SymbolMap<Bool>> = new SymbolMap();

	/** By function index, its first slot in `arguments`, or -1 for a function not only called directly (`directlyCalled`). */
	var argumentSlots:Array<Int> = [];

	/** By argument slot, whether the argument may still be never null (the greatest set that holds, once solved). */
	var arguments:Array<Bool> = [];

	/** By function `SymbolId`, the indices of its arguments never null on entry: only the functions that have one. */
	var provenArguments:SymbolMap<Array<Int>> = new SymbolMap();

	/** By function index, whether every `Return` of the function returns a non-null reference. */
	var returns:Array<Bool> = [];

	/** By function `SymbolId`, whether the function is proven to always return a non-null reference. */
	var provenReturns:SymbolMap<Bool> = new SymbolMap();

	/** By function `SymbolId`, its index in `functions` (or -1 when not unique), populated during `solve`. */
	var functionIndices:SymbolMap<Int> = new SymbolMap();

	/** By static field `SymbolId`, its index in `program.staticFields`. */
	var globalIndices:SymbolMap<Int> = new SymbolMap();

	/** By static field index, whether the static field is proven non-null. */
	var globals:Array<Bool> = [];

	/** By static field `SymbolId`, whether the static field is proven non-null. */
	var provenGlobals:SymbolMap<Bool> = new SymbolMap();

	/**
	 * The table for `program`'s final functions and objects, kept on it while they are the same arrays. `stores` keeps the
	 * contributions for later builds, with the field `keys` they name; with `checks` (`--check-reuse`), each one it reuses is read
	 * again and compared. A program whose contributions and declarations read the same as those `last` was solved from takes its
	 * solution.
	 */
	public static function of(program:IrProgram, ?stores:IrFunctionValues<IrFieldStores>, ?keys:IrFieldKeys,
			checks = false, ?last:IrNonNullFields):IrNonNullFields {
		var table = program.nonNullFields;
		if (table == null || table.functions != program.functions || table.objects != program.objects) {
			table = new IrNonNullFields(program, stores, keys != null ? keys : new IrFieldKeys(), checks, last);
			program.nonNullFields = table;
		}
		return table;
	}

	/** The argument table is fresh for each solve and shared only together with the entire solution. */
	public inline function sharesSolution(other:IrNonNullFields):Bool
		return (cast provenArguments:Map<Int, Array<Int>>) == (cast other.provenArguments:Map<Int, Array<Int>>);

	/** Pre-populates `known` for every object so concurrent reads of `fieldsOfId` never mutate it. */
	public function warm():Void
		for (object in objects)
			fieldsOfId(SymbolTable.intern(object.name));

	/** The fields known non-null on a receiver of class `typeId`; empty for any other type. */
	public function fieldsOfId(typeId:SymbolId):SymbolMap<Bool> {
		if (typeId.isNone())
			return NONE;
		var fields = known.get(typeId);
		if (fields != null)
			return fields;
		var index = indices.get(typeId);
		if (index == null)
			return NONE;
		var depth = 0, found:Null<SymbolMap<Bool>> = null;
		while (index != null && index >= 0 && depth++ < 256) {
			var object = objects[index], slot = slots[index];
			for (field in object.fields) {
				if (candidates[slot++]) {
					if (found == null)
						found = new SymbolMap();
					found.set(SymbolTable.intern(field.name), true);
				}
			}
			index = bases[index];
		}
		var result = found != null ? found : NONE;
		known.set(typeId, result);
		return result;
	}

	/** The fields known non-null on a receiver of class `type`; empty for any other type. */
	public function fieldsOf(type:String):SymbolMap<Bool> {
		var typeId = SymbolTable.known(type);
		return typeId.isNone() ? NONE : fieldsOfId(typeId);
	}

	/** Whether field `field` of class `type` is proven never null once constructed. */
	public function hasField(type:String, field:String):Bool {
		var typeId = SymbolTable.known(type), fieldId = SymbolTable.known(field);
		return !typeId.isNone() && !fieldId.isNone() && fieldsOfId(typeId).exists(fieldId);
	}

	/** The indices of the arguments of function `id` never null on entry, ascending; empty for any other function. */
	public inline function argumentsOfId(id:SymbolId):std.collections.ReadonlyArray<Int> {
		var proven = id.isNone() ? null : provenArguments.get(id);
		return proven != null ? proven : NO_ARGUMENTS;
	}

	/** The indices of the arguments of function `name` never null on entry, ascending; empty for any other function. */
	public function argumentsOf(name:String):std.collections.ReadonlyArray<Int> {
		var id = SymbolTable.known(name);
		return id.isNone() ? NO_ARGUMENTS : argumentsOfId(id);
	}

	/** Whether function `id` is proven to always return a non-null reference. */
	public inline function returnsNonNullId(id:SymbolId):Bool
		return !id.isNone() && provenReturns.exists(id);

	/** Whether function `name` is proven to always return a non-null reference. */
	public inline function returnsNonNull(name:String):Bool {
		var id = SymbolTable.known(name);
		return !id.isNone() && provenReturns.exists(id);
	}

	/** Whether static field `id` is proven non-null. */
	public inline function isNonNullGlobalId(id:SymbolId):Bool
		return !id.isNone() && provenGlobals.exists(id);

	/** Whether static field `name` is proven non-null. */
	public inline function isNonNullGlobal(name:String):Bool {
		var id = SymbolTable.known(name);
		return !id.isNone() && provenGlobals.exists(id);
	}

	static final NO_ARGUMENTS:std.collections.ReadonlyArray<Int> = [];

	/**
	 * The names of `fieldsOfId(typeId)` in declaration order, the class's own before its bases': what a lowering that read them
	 * records (`HlLoweringView`), compared with `hasNamesId` in a later build.
	 */
	public function namesOfId(typeId:SymbolId):Array<String> {
		var names:Array<String> = [];
		if (typeId.isNone())
			return names;
		var index = indices.get(typeId), depth = 0;
		while (index != null && index >= 0 && depth++ < 256) {
			var slot = slots[index];
			for (field in objects[index].fields)
				if (candidates[slot++])
					names.push(field.name);
			index = bases[index];
		}
		return names;
	}

	/** The names of `fieldsOf(type)` in declaration order, the class's own before its bases'. */
	public function namesOf(type:String):Array<String> {
		var typeId = SymbolTable.known(type);
		return typeId.isNone() ? [] : namesOfId(typeId);
	}

	/** Whether `namesOfId(typeId)` would be `names`, without making it. */
	public function hasNamesId(typeId:SymbolId, names:std.collections.ReadonlyArray<String>):Bool {
		if (typeId.isNone())
			return names.length == 0;
		var index = indices.get(typeId), depth = 0, position = 0;
		while (index != null && index >= 0 && depth++ < 256) {
			var slot = slots[index];
			for (field in objects[index].fields)
				if (candidates[slot++] && (position >= names.length || names[position++] != field.name))
					return false;
			index = bases[index];
		}
		return position == names.length;
	}

	/** Whether `namesOf(type)` would be `names`, without making it. */
	public function hasNames(type:String, names:std.collections.ReadonlyArray<String>):Bool {
		var typeId = SymbolTable.known(type);
		return typeId.isNone() ? names.length == 0 : hasNamesId(typeId, names);
	}

	function new(program:IrProgram, kept:Null<IrFunctionValues<IrFieldStores>>, keys:IrFieldKeys, checks:Bool,
			last:Null<IrNonNullFields>) {
		this.functions = program.functions;
		objects = program.objects;
		this.keys = keys;
		// The last solve's contributions are numbered in its keys.
		var before = last == null || kept == null || last.keys != keys ? null : last.inputs,
			contributions = contributionsOf(functions, compiler.ir.IrProgramIndex.of(program).objectsById(), kept, keys,
				checks, before),
			now = kept == null ? null : new IrNonNullInputs(contributions, objects, program.natives, program.cNatives,
				program.staticFields, functions, program.entryPoint),
			lastRead = last == null ? null : last.inputs;
		inputs = now;
		if (last != null && now != null && lastRead != null && lastRead.same(now)) {
			indices = last.indices;
			bases = last.bases;
			slots = last.slots;
			candidates = last.candidates;
			resolved = last.resolved;
			known = last.known;
			argumentSlots = last.argumentSlots;
			arguments = last.arguments;
			provenArguments = last.provenArguments;
			returns = last.returns;
			provenReturns = last.provenReturns;
			globalIndices = last.globalIndices;
			globals = last.globals;
			provenGlobals = last.provenGlobals;
			if (checks && !sameSolution(new IrNonNullFields(program, kept, keys, false, null)))
				throw new InternalError('--check-reuse: the non-null fields kept from the last build differ from solving them now');
			return;
		}
		solve(program, contributions);
		// An edit that gives the same solution keeps its identity (`sharesSolution`), so what read it still holds.
		if (last != null && answersAs(last))
			provenArguments = last.provenArguments;
	}

	/** Whether every question of this solution has the answer `other` gives it. */
	function answersAs(other:IrNonNullFields):Bool {
		if (objects.length != other.objects.length || candidates.length != other.candidates.length)
			return false;
		for (index in 0...objects.length)
			if (objects[index] != other.objects[index])
				return false;
		for (index in 0...candidates.length)
			if (candidates[index] != other.candidates[index])
				return false;
		if (!sameSymbols(provenReturns, other.provenReturns) || !sameSymbols(provenGlobals, other.provenGlobals))
			return false;
		var count = 0;
		for (id in provenArguments.keys()) {
			var mine = provenArguments.get(id), theirs = other.provenArguments.get(id);
			if (mine == null || theirs == null || !IrFieldStores.sameInts(mine, theirs))
				return false;
			count++;
		}
		for (_ in other.provenArguments.keys())
			count--;
		return count == 0;
	}

	static function sameSymbols(left:SymbolMap<Bool>, right:SymbolMap<Bool>):Bool {
		var count = 0;
		for (id in left.keys()) {
			if (!right.exists(id))
				return false;
			count++;
		}
		for (_ in right.keys())
			count--;
		return count == 0;
	}

	/**
	 * What the step reads of each of `functions`: what the last solve (`before`) read of the function at its place when that is the
	 * same object, else what `kept` has, else read now, on the IR threads when there are many to read. A
	 * thread numbers the field keys it meets in a table of its own (`IrFunctionStoresReader`), and they are numbered in `keys` here
	 * in the functions' order, so the numbers do not depend on which thread read what.
	 */
	static function contributionsOf(functions:Array<IrFunction>, objectsById:SymbolMap<IrObject>,
			kept:Null<IrFunctionValues<IrFieldStores>>, keys:IrFieldKeys, checks:Bool,
			before:Null<IrNonNullInputs>):Array<IrFieldStores> {
		var threads = compiler.ir.pipeline.IrFunctionStages.irThreads(),
			count = functions.length,
			// One reader per pass. A warm build usually has a cached contribution for every function but the edits.
			reader = new IrFunctionStoresReader(keys);
		function contribution(fn:IrFunction):IrFieldStores
			return read(fn, objectsById, reader.keys, reader.graph, reader.scratch);
		// An edit leaves most functions the objects they were, at their places: a compare each, without asking `kept`.
		var previous = before == null ? null : before.functions;
		inline function held(index:Int):Null<IrFieldStores>
			return previous != null && before != null && index < previous.length && previous[index] == functions[index]
				? before.contributions[index] : null;
		if (checks && previous != null)
			for (index in 0...count) {
				var stores = held(index);
				if (stores != null && !stores.same(contribution(functions[index])))
					throw new InternalError('--check-reuse: the field stores kept of ${functions[index].name} differ from its code');
			}
		if (threads <= 1 || checks || count < compiler.ir.pipeline.IrFunctionStages.PARALLEL_MIN_FUNCTIONS)
			return [for (index in 0...count) {
				var fn = functions[index], stores = checks ? null : held(index);
				stores != null ? stores : (kept == null ? contribution(fn) : kept.made(fn, contribution));
			}];
		var found:Array<Null<IrFieldStores>> = [
			for (index in 0...count)
				held(index) ?? (kept == null ? null : kept.of(functions[index]))
		],
			unread = [for (index in 0...count) if (found[index] == null) index];
		if (unread.length >= compiler.ir.pipeline.IrFunctionStages.PARALLEL_MIN_FUNCTIONS) {
			var made:Array<Null<IrFieldStores>> = [], by:Array<Null<IrFunctionStoresReader>> = [];
			made.resize(unread.length);
			by.resize(unread.length);
			compiler.core.Parallel.forEachWith(unread.length, threads,
				() -> new IrFunctionStoresReader(new IrFieldKeys()),
				(index, worker) -> {
					made[index] = read(functions[unread[index]], objectsById, worker.keys, worker.graph,
						worker.scratch);
					by[index] = worker;
				});
			for (index in 0...unread.length) {
				var stores = made[index], worker = by[index];
				if (stores != null && worker != null) {
					stores.renumber(worker.keys, keys);
					found[unread[index]] = stores;
				}
			}
		}
		var contributions:Array<IrFieldStores> = [], next = 0;
		contributions.reserve(count);
		for (index in 0...count) {
			var stores = found[index];
			if (stores == null)
				stores = contribution(functions[index]);
			if (next < unread.length && unread[next] == index) {
				next++;
				if (kept != null)
					kept.keep(functions[index], stores);
			}
			contributions.push(stores);
		}
		return contributions;
	}

	function sameSolution(other:IrNonNullFields):Bool {
		if (candidates.length != other.candidates.length || slots.length != other.slots.length)
			return false;
		for (index in 0...candidates.length)
			if (candidates[index] != other.candidates[index])
				return false;
		for (index in 0...slots.length)
			if (slots[index] != other.slots[index] || bases[index] != other.bases[index])
				return false;
		if (!IrFieldStores.sameInts(argumentSlots, other.argumentSlots) || arguments.length != other.arguments.length)
			return false;
		for (index in 0...arguments.length)
			if (arguments[index] != other.arguments[index])
				return false;
		if (returns.length != other.returns.length)
			return false;
		for (index in 0...returns.length)
			if (returns[index] != other.returns[index])
				return false;
		if (globals.length != other.globals.length)
			return false;
		for (index in 0...globals.length)
			if (globals[index] != other.globals[index])
				return false;
		return true;
	}

	/** Works out the fields and the arguments never null from the contributions and the program's declarations. */
	function solve(program:IrProgram, stores:Array<IrFieldStores>):Void {
		// The subclasses of each class by its `SymbolId`, which need not be an object of the program.
		var children:SymbolMap<Array<Int>> = new SymbolMap(),
			objectIds:Array<SymbolId> = [for (object in objects) SymbolTable.intern(object.name)],
			slotCount = 0;
		for (index in 0...objects.length) {
			var object = objects[index], base = object.base;
			indices.set(objectIds[index], index);
			slots.push(slotCount);
			slotCount += object.fields.length;
			if (base != null) {
				var baseId = SymbolTable.intern(base);
				var list = children.get(baseId);
				if (list == null)
					children.set(baseId, list = []);
				list.push(index);
			}
		}
		for (object in objects) {
			var base = object.base, parent = base == null ? null : indices.get(SymbolTable.intern(base));
			bases.push(parent == null ? -1 : parent);
		}
		var declaredNonNull:Array<Bool> = [];
		for (index in 0...objects.length) {
			for (field in objects[index].fields) {
				declaredNonNull.push(field.nonNull == true && isReference(field.type));
				candidates.push(false);
			}
		}
		for (_ in 0...keys.count())
			resolved.push(UNRESOLVED);
		functionIndices = directlyCalled(program, stores, children, objectIds);
		// During `__init`, static fields whose initializers have not run yet still hold `null`: globals read before
		// their boot initialization completes and declared non-null annotations on functions reachable from `__init`
		// when any such uninitialized read exists cannot be assumed unconditionally.
		var initInfo = collectInitReachable(program, stores, functionIndices, children, objectIds),
			initReachable = initInfo == null ? null : initInfo.reachable,
			initReadGlobals = initInfo == null ? null : initInfo.readGlobals,
			hasInitUnread = initReadGlobals != null && !initReadGlobals.isEmpty();
		var declaredNonNullArgs:Array<Bool> = [for (_ in 0...arguments.length) false];
		for (index in 0...functions.length) {
			if (hasInitUnread && initReachable != null && initReachable[index])
				continue;
			var first = argumentSlots[index];
			if (first < 0)
				continue;
			var fn = functions[index];
			if ((fn.nonNullMask & IrBody.NON_NULL_ARGUMENTS) == 0)
				continue;
			for (argument in 0...fn.arguments.length)
				if (fn.hasNonNullArgument(argument) && isReference(fn.arguments[argument].type)) {
					declaredNonNullArgs[first + argument] = true;
					arguments[first + argument] = true;
				}
		}
		var inits = fieldInits(program, stores, children, objectIds),
			passes = argumentPasses(stores, functionIndices, children, objectIds, declaredNonNullArgs);
		// ADR 0041 Stage 3: strict non-nullable reference fields are sealed at every untrusted boundary
		// (constructors, Type.createEmptyInstance, Reflect, Dynamic/SafeCast, legacy-to-strict), so
		// their declared non-nullability holds unconditionally and feeds transitively into returns/args/globals.
		for (slot in 0...slotCount)
			if (declaredNonNull[slot])
				candidates[slot] = true;
		var globalIds:Array<SymbolId> = [for (sf in program.staticFields) SymbolTable.intern(sf.name)];
		initGlobals(program, stores, globalIds, inits);
		var declaredNonNullGlobals:Array<Bool> = [];
		for (index in 0...program.staticFields.length) {
			var sf = program.staticFields[index];
			var initRead = hasInitUnread && initReadGlobals != null && initReadGlobals.exists(globalIds[index]);
			var declared = !initRead && sf.nonNull == true && isReference(sf.type);
			declaredNonNullGlobals.push(declared);
			if (initRead)
				globals[index] = false;
			else if (declared)
				globals[index] = true;
		}
		var declaredNonNullReturns:Array<Bool> = [];
		for (index in 0...functions.length) {
			var fn = functions[index], unique = functionIndices.get(fn.symbol.symbolId()) == index;
			var declared = !(hasInitUnread && initReachable != null && initReachable[index])
				&& fn.hasNonNullReturn() && isReference(fn.result);
			declaredNonNullReturns.push(declared);
			returns.push(declared || (unique && isReference(fn.result) && !stores[index].returnNullable));
		}
		// The greatest set that holds: drop what a store, a call, a return, a global or an object's initialization disproves until nothing changes.
		var changed = true;
		while (changed) {
			changed = false;
			for (owner in 0...stores.length) {
				var index = 0, copied = IrFieldStores.ints(stores[owner].copied);
				while (index < copied.length) {
					var field = resolve(copied[index]);
					if (field >= 0 && candidates[field] && !declaredNonNull[field]
						&& !holds(copied[index + 1], owner)) {
						candidates[field] = false;
						changed = true;
					}
					index += 2;
				}
				index = 0;
				var gCopied = IrFieldStores.ints(stores[owner].globalCopied);
				while (index < gCopied.length) {
					var gIndex = globalIndices.get(keys.fieldIds[gCopied[index]]);
					if (gIndex != null && globals[gIndex] && !declaredNonNullGlobals[gIndex]
						&& !holds(gCopied[index + 1], owner)) {
						globals[gIndex] = false;
						changed = true;
					}
					index += 2;
				}
			}
			var index = 0;
			while (index < passes.length) {
				var slot = passes[index];
				if (arguments[slot] && !declaredNonNullArgs[slot] && !holds(passes[index + 1], passes[index + 2])) {
					arguments[slot] = false;
					changed = true;
				}
				index += 3;
			}
			for (owner in 0...stores.length) {
				if (!returns[owner] || declaredNonNullReturns[owner])
					continue;
				var list = stores[owner], ok = true;
				for (source in IrFieldStores.ints(list.returnSources))
					if (!holds(source, owner)) {
						ok = false;
						break;
					}
				if (!ok) {
					returns[owner] = false;
					changed = true;
				}
			}
			if (inits != null && dropUnset(inits, declaredNonNull))
				changed = true;
		}
		for (index in 0...program.staticFields.length)
			if (globals[index])
				provenGlobals.set(globalIds[index], true);
		for (index in 0...functions.length) {
			var fnSym = functions[index].symbol.symbolId();
			if (returns[index])
				provenReturns.set(fnSym, true);
			var first = argumentSlots[index];
			if (first < 0)
				continue;
			var proven:Null<Array<Int>> = null;
			for (argument in 0...functions[index].arguments.length)
				if (arguments[first + argument]) {
					if (proven == null)
						proven = [];
					proven.push(argument);
				}
			if (proven != null)
				provenArguments.set(fnSym, proven);
		}
		if (HostEnv.variable("HAXEON_IR_NONNULL_STATS") == "1") {
			var provenFields = 0, totalRefFields = 0;
			for (i in 0...objects.length) {
				var slot = slots[i];
				for (field in objects[i].fields) {
					if (isReference(field.type))
						totalRefFields++;
					if (candidates[slot++])
						provenFields++;
				}
			}
			var provenGlob = 0, totalRefGlob = 0;
			for (i in 0...program.staticFields.length) {
				if (isReference(program.staticFields[i].type))
					totalRefGlob++;
				if (globals[i])
					provenGlob++;
			}
			var provenRet = 0, provenArgFns = 0, provenArgCount = 0;
			for (r in returns)
				if (r)
					provenRet++;
			for (a in provenArguments) {
				provenArgFns++;
				provenArgCount += a.length;
			}
			ErrorStream.write('IR_NONNULL inits=${inits != null} fields=$provenFields/$totalRefFields globals=$provenGlob/$totalRefGlob returns=$provenRet/${functions.length} arg_fns=$provenArgFns args=$provenArgCount\n');
		}
	}

	/**
	 * Functions reachable from `__init` and reference-typed static fields they read before boot has initialized them.
	 * Walks only persisted `IrFieldStores` summaries (decoding zero IR bodies on store restarts), stepping through
	 * `__init`'s ordered boot chunks so reads of already-initialized statics remain proven non-null.
	 */
	function collectInitReachable(program:IrProgram, stores:Array<IrFieldStores>, functionIndices:SymbolMap<Int>,
			children:SymbolMap<Array<Int>>, objectIds:Array<SymbolId>):Null<{
				reachable:Array<Bool>,
				readGlobals:SymbolMap<Bool>
			}> {
		if (program.staticFields.length == 0)
			return null;
		var initSym = SymbolTable.known("__init"),
			initIdx = initSym.isNone() ? null : functionIndices.get(initSym);
		if (initIdx == null || initIdx < 0)
			return null;
		var reachable = [for (_ in 0...functions.length) false],
			readGlobals = new SymbolMap<Bool>();
		var allByName:Null<SymbolMap<Array<Int>>> = null;
		var methodsByName:Null<Map<String, Array<Int>>> = null;
		var bootInitialized = new SymbolMap<Bool>();
		var orderedParts:Map<Int, Bool> = [];
		var partIndices:Array<Int> = [];
		var initCalls = stores[initIdx].globalInitCalls;
		if (initCalls != null)
			for (partName in initCalls) {
				var sym = SymbolTable.known(partName);
				var idx = sym.isNone() ? null : functionIndices.get(sym);
				if (idx != null && idx >= 0 && !orderedParts.exists(idx)) {
					orderedParts.set(idx, true);
					partIndices.push(idx);
				}
			}
		function walkFrom(rootIdx:Int):Void {
			var pending:Array<Int> = [];
			inline function enqueue(idx:Int):Void {
				if (idx >= 0 && idx < functions.length && !reachable[idx]
					&& (idx == rootIdx || !orderedParts.exists(idx))) {
					reachable[idx] = true;
					pending.push(idx);
				}
			}
			function enqueueBySym(symId:SymbolId):Void {
				if (symId.isNone())
					return;
				var idx = functionIndices.get(symId);
				if (idx != null && idx >= 0) {
					enqueue(idx);
					return;
				}
				if (idx == -1) {
					var map = allByName;
					if (map == null) {
						map = new SymbolMap();
						for (i in 0...functions.length) {
							var id = functions[i].symbol.symbolId();
							var list = map.get(id);
							if (list == null)
								map.set(id, list = []);
							list.push(i);
						}
						allByName = map;
					}
					var list = map.get(symId);
					if (list != null)
						for (i in list)
							enqueue(i);
				}
			}
			function enqueueMethod(receiverTypeId:SymbolId, methodName:String):Void {
				var start = receiverTypeId.isNone() ? null : indices.get(receiverTypeId);
				if (start == null) {
					var byMethod = methodsByName;
					if (byMethod == null) {
						byMethod = [];
						for (object in objects)
							for (method in object.methods) {
								var mIdx = functionIndices.get(method.functionName.symbolId());
								if (mIdx != null && mIdx >= 0) {
									var list = byMethod.get(method.name);
									if (list == null)
										byMethod.set(method.name, list = []);
									list.push(mIdx);
								}
							}
						methodsByName = byMethod;
					}
					var list = byMethod.get(methodName);
					if (list != null)
						for (i in list)
							enqueue(i);
					return;
				}
				var current = start, depth = 0;
				while (current >= 0 && depth++ < 256) {
					var found = false;
					for (method in objects[current].methods)
						if (method.name == methodName) {
							enqueueBySym(method.functionName.symbolId());
							found = true;
							break;
						}
					if (found)
						break;
					current = bases[current];
				}
				var direct = children.get(receiverTypeId);
				if (direct != null) {
					var stack = direct.copy(), visited = 0;
					while (stack.length > 0 && visited++ < 100000) {
						var child = stack.pop();
						if (child == null)
							break;
						for (method in objects[child].methods)
							if (method.name == methodName) {
								enqueueBySym(method.functionName.symbolId());
								break;
							}
						var next = children.get(objectIds[child]);
						if (next != null)
							for (sub in next)
								stack.push(sub);
					}
				}
			}
			enqueue(rootIdx);
			while (pending.length > 0) {
				var idx = pending.pop();
				if (idx == null)
					break;
				var store = stores[idx];
				var gReads = store.globalReads;
				if (gReads != null)
					for (gKey in gReads) {
						var gId = keys.fieldIds[gKey];
						if (!bootInitialized.exists(gId))
							readGlobals.set(gId, true);
					}
				var gInitCalls = store.globalInitCalls;
				if (gInitCalls != null)
					for (callee in gInitCalls) {
						var sym = SymbolTable.known(callee);
						if (!sym.isNone())
							enqueueBySym(sym);
					}
				var pCalls = store.callees;
				if (pCalls != null)
					for (callee in pCalls) {
						var sym = SymbolTable.known(callee);
						if (!sym.isNone())
							enqueueBySym(sym);
					}
				var dCalls = store.directCalls;
				if (dCalls != null)
					for (callee in dCalls) {
						var sym = SymbolTable.known(callee);
						if (!sym.isNone())
							enqueueBySym(sym);
					}
				var mCalls = store.methodCallees;
				if (mCalls != null)
					for (mKey in mCalls)
						enqueueMethod(keys.ownerIds[mKey], keys.fields[mKey]);
				var dMethods = store.directMethods;
				if (dMethods != null)
					for (mKey in dMethods)
						enqueueMethod(keys.ownerIds[mKey], keys.fields[mKey]);
				var dynMethods = store.dynamicMethods;
				if (dynMethods != null)
					for (methodName in dynMethods)
						enqueueMethod(compiler.core.Symbol.SymbolId.NONE, methodName);
			}
		}
		// Walk `__init`'s own non-part calls first, then each ordered boot part before publishing its initialized globals.
		walkFrom(initIdx);
		for (partIdx in partIndices) {
			walkFrom(partIdx);
			var gInits = stores[partIdx].globalInits;
			if (gInits != null)
				for (gKey in gInits)
					bootInitialized.set(keys.fieldIds[gKey], true);
		}
		return {reachable: reachable, readGlobals: readGlobals};
	}

	/** Initializes candidate non-null static fields: reference-typed, unconditionally set during boot, and never written null. */
	function initGlobals(program:IrProgram, stores:Array<IrFieldStores>, globalIds:Array<SymbolId>,
			inits:Null<FieldInits>):Void {
		for (index in 0...program.staticFields.length) {
			globalIndices.set(globalIds[index], index);
			globals.push(false);
		}
		if (inits == null || program.staticFields.length == 0)
			return;
		var anyOwner = inits.anyOwner,
			written = inits.written,
			writtenPairs:Null<SymbolMap<Bool>> = null;
		if (written.length > 0) {
			writtenPairs = new SymbolMap();
			var index = 0;
			while (index < written.length) {
				writtenPairs.set(SymbolTable.intern(written[index] + "." + written[index + 1]), true);
				index += 2;
			}
		}
		// Collect static fields unconditionally initialized from `entryPoint` through boot initializer calls.
		var bootSet:SymbolMap<Bool> = new SymbolMap(), visited:Map<Int, Bool> = [];
		var entrySym = SymbolTable.known(program.entryPoint),
			entryIdx = entrySym.isNone() ? null : functionIndices.get(entrySym);
		if (entryIdx != null && entryIdx >= 0) {
			var pending = [entryIdx], steps = 0;
			while (pending.length > 0 && steps++ < functions.length + 1) {
				var current = pending.pop();
				if (current == null || visited.exists(current))
					continue;
				visited.set(current, true);
				var list = stores[current];
				for (key in IrFieldStores.ints(list.globalInits))
					bootSet.set(keys.fieldIds[key], true);
				for (callee in IrFieldStores.texts(list.globalInitCalls)) {
					var calleeSym = SymbolTable.known(callee),
						target = calleeSym.isNone() ? null : functionIndices.get(calleeSym);
					if (target != null && target >= 0 && !visited.exists(target))
						pending.push(target);
				}
			}
		}
		var hasAnyOwner = !anyOwner.isEmpty(), hasWrittenPairs = writtenPairs != null && !writtenPairs.isEmpty();
		for (index in 0...program.staticFields.length) {
			var field = program.staticFields[index], fieldId = globalIds[index];
			if (!isReference(field.type) || !bootSet.exists(fieldId))
				continue;
			if (hasAnyOwner || hasWrittenPairs) {
				var dot = field.name.findLast(".");
				var shortName = dot == null ? field.name : field.name.slice(field.name.indexAfter(dot));
				var shortId = hasAnyOwner ? SymbolTable.known(shortName) : compiler.core.Symbol.SymbolId.NONE;
				var wildId = hasWrittenPairs && dot != null
					? SymbolTable.known(field.name.slice(field.name.startIndex(), dot) + ".*")
					: compiler.core.Symbol.SymbolId.NONE;
				if ((!shortId.isNone() && anyOwner.exists(shortId))
					|| (writtenPairs != null && writtenPairs.exists(fieldId))
					|| (!wildId.isNone() && writtenPairs != null && writtenPairs.exists(wildId)))
					continue;
			}
			globals[index] = true;
		}
		for (list in stores)
			for (key in IrFieldStores.ints(list.globalNullable)) {
				var index = globalIndices.get(keys.fieldIds[key]);
				if (index != null)
					globals[index] = false;
			}
	}

	static function isReflectiveWrapper(fnName:String, wrapped:Array<String>):Bool {
		for (prefix in wrapped)
			if (fnName == prefix || (fnName.startsWith(prefix)
				&& fnName.byteLength() > prefix.byteLength()
				&& fnName.utf8Bytes().get(prefix.byteLength()) == ".".code))
				return true;
		return false;
	}

	/**
	 * Makes the fields that may be never null candidates before any store or initialization is read, and answers what tells
	 * which of them every object is given; null when no field can be one, and none is.
	 */
	function fieldInits(program:IrProgram, stores:Array<IrFieldStores>,
			children:SymbolMap<Array<Int>>, objectIds:Array<SymbolId>):Null<FieldInits> {
		// Any field name written where its owner cannot be told, and the classes something other than the program makes.
		var starId = SymbolTable.intern("*"),
			anyOwner:SymbolMap<Bool> = new SymbolMap(),
			reflective:SymbolMap<Bool> = new SymbolMap(),
			dynamicObjects:SymbolMap<Bool> = new SymbolMap(),
			wrappedReflective:Array<String> = [];
		for (native in program.natives) {
			if (isInstanceAllocation(native.library, native.symbol))
				return null;
			if (isReflectiveWrite(native.symbol)) {
				reflective.set(SymbolTable.intern(native.name), true);
				if (native.name.startsWith(compiler.ir.passes.objects.IrObjectReflection.OPTIONAL_PREFIX)) {
					var wrapped =
						native.name.removePrefix(compiler.ir.passes.objects.IrObjectReflection.OPTIONAL_PREFIX);
					reflective.set(SymbolTable.intern(wrapped), true);
					wrappedReflective.push(wrapped);
				}
			}
			if (native.symbol == DYNAMIC_OBJECT)
				dynamicObjects.set(SymbolTable.intern(native.name), true);
		}
		// Reflective writes on a receiver of a known class, by class: the names they write, `*` for any.
		var written:Array<String> = [];
		for (ownerIndex in 0...stores.length) {
			if (isReflectiveWrapper(functions[ownerIndex].name, wrappedReflective))
				continue;
			var list = stores[ownerIndex];
			for (name in IrFieldStores.texts(list.anyOwner))
				anyOwner.set(SymbolTable.intern(name), true);
			var index = 0, calls = IrFieldStores.texts(list.dynamicCalls);
			while (index < calls.length) {
				var calleeId = SymbolTable.known(calls[index]);
				if (!calleeId.isNone() && reflective.exists(calleeId)) {
					var owner = calls[index + 1], name = calls[index + 2];
					// A dynamic object a call made is no class's.
					if (owner.startsWith("()")) {
						var dynId = SymbolTable.known(owner.removePrefix("()"));
						owner = !dynId.isNone() && dynamicObjects.exists(dynId) ? "" : "*";
					}
					if (owner == "*")
						anyOwner.set(SymbolTable.intern(name), true);
					else if (owner != "") {
						written.push(owner);
						written.push(name);
					}
				}
				index += 3;
			}
		}
		if (anyOwner.exists(starId))
			return null;
		// The classes something other than the program makes, and their subclasses.
		var foreign = [for (_ in 0...objects.length) false];
		function made(type:IrType)
			switch type {
				case Obj(nameSym): var name = nameSym.name();
					var nameId = SymbolTable.known(name);
					if (nameId.isNone())
						return;
					var start = indices.get(nameId), direct = children.get(nameId);
					if (start != null)
						foreign[start] = true;
					var pending = direct == null ? [] : direct.copy();
					while (pending.length > 0) {
						var next = pending.pop();
						if (next == null)
							break;
						if (foreign[next])
							continue;
						foreign[next] = true;
						var list = children.get(objectIds[next]);
						if (list != null)
							for (child in list)
								pending.push(child);
					}
				default:
			}
		for (native in program.natives)
			made(native.result);
		for (native in program.cNatives)
			made(native.result);
		// Candidates: the reference fields of classes the program alone makes.
		var hasAnyOwner = !anyOwner.isEmpty();
		for (index in 0...objects.length) {
			var object = objects[index];
			if (!object.isValue && object.nativeLayout == null && !foreign[index]) {
				var slot = slots[index];
				for (field in object.fields) {
					var blocked = hasAnyOwner && {
						var fid = SymbolTable.known(field.name);
						!fid.isNone() && anyOwner.exists(fid);
					};
					candidates[slot++] = isReference(IrTypeTools.valueType(field.type)) && !blocked;
				}
			}
		}
		for (ownerIndex in 0...stores.length) {
			if (isReflectiveWrapper(functions[ownerIndex].name, wrappedReflective))
				continue;
			for (key in IrFieldStores.ints(stores[ownerIndex].nullable)) {
				var slot = resolve(key);
				if (slot >= 0)
					candidates[slot] = false;
			}
		}
		// A reflective write reaches the fields of its receiver's class, its bases and, for an object of a subclass, theirs.
		var index = 0;
		while (index < written.length) {
			var name = written[index + 1], startId = SymbolTable.known(written[index]);
			if (!startId.isNone()) {
				var pending = [startId], depth = 0;
				while (pending.length > 0 && depth++ < 100000) {
					var typeId = pending.pop();
					if (typeId == null)
						break;
					var start = indices.get(typeId), owner = start == null ? -1 : start, hops = 0;
					while (owner >= 0 && hops++ < 256) {
						var slot = slots[owner];
						for (field in objects[owner].fields) {
							if (name == "*" || field.name == name)
								candidates[slot] = false;
							slot++;
						}
						owner = bases[owner];
					}
					var list = children.get(typeId);
					if (list != null)
						for (child in list)
							pending.push(objectIds[child]);
				}
			}
			index += 2;
		}
		// The constructors, by class `SymbolId`, for the objects that run one; the objects made, by class.
		var constructors:SymbolMap<OwnedInit> = new SymbolMap(),
			sites:Array<Null<Array<OwnedInit>>> = [for (_ in 0...objects.length) null];
		for (owner in 0...stores.length)
			for (init in IrFieldStores.objects(stores[owner].inits))
				if (init.constructor)
					constructors.set(init.typeId, new OwnedInit(init, owner));
				else {
					var type = indices.get(init.typeId);
					if (type != null) {
						var known = sites[type];
						if (known == null)
							sites[type] = known = [];
						known.push(new OwnedInit(init, owner));
					}
				}
		return new FieldInits(foreign, constructors, sites, anyOwner, written);
	}

	/** Drops each candidate field that an object of a class is not given before it escapes (`sets`); whether it dropped any. */
	function dropUnset(inits:FieldInits, declaredNonNull:Array<Bool>):Bool {
		var changed = false;
		for (type in 0...objects.length) {
			var made = inits.sites[type];
			if (inits.foreign[type] || made == null)
				continue;
			// Each base's fields must be set on every object of this class.
			var owner = type, depth = 0;
			while (owner >= 0 && depth++ < 256) {
				var slot = slots[owner];
				for (field in objects[owner].fields) {
					if (candidates[slot] && !declaredNonNull[slot])
						for (site in made)
							if (!sets(site, field.name, inits.constructors, 0)) {
								candidates[slot] = false;
								changed = true;
								break;
							}
					slot++;
				}
				owner = bases[owner];
			}
		}
		return changed;
	}

	/**
	 * Gives each function only called directly, or each class method only reached through direct or concrete-receiver virtual
	 * calls, its argument slots (`argumentSlots`), each reference argument (at index >= 1 for methods, since `this` is already
	 * proven by `IrNonNullFacts.isMethodReceiver`) a candidate, and answers the functions by name: -1 for a name two functions
	 * have, which a call does not tell apart.
	 */
	function directlyCalled(program:IrProgram, stores:Array<IrFieldStores>,
			children:SymbolMap<Array<Int>>, objectIds:Array<SymbolId>):SymbolMap<Int> {
		var functionIndices:SymbolMap<Int> = new SymbolMap();
		for (index in 0...functions.length) {
			var sym = functions[index].symbol.symbolId();
			functionIndices.set(sym, functionIndices.exists(sym) ? -1 : index);
		}
		// What is called otherwise than by a call the program shows: the entry, runtime-called methods, the natives and the
		// functions the runtime calls for them, the functions a closure is made of, and methods reached dynamically or by reflection.
		var called:SymbolMap<Bool> = new SymbolMap();
		called.set(SymbolTable.intern(program.entryPoint), true);
		var methods:SymbolMap<Bool> = new SymbolMap();
		for (object in objects)
			for (method in object.methods) {
				var fnSym = method.functionName.symbolId();
				methods.set(fnSym, true);
				if (isRuntimeMethod(method.name))
					called.set(fnSym, true);
			}
		var reflectiveReads:SymbolMap<Bool> = new SymbolMap(),
			dynamicObjects:SymbolMap<Bool> = new SymbolMap();
		for (native in program.natives) {
			var nativeId = SymbolTable.intern(native.name);
			called.set(nativeId, true);
			var dependencies = native.generatedFunctionDependencies;
			if (dependencies != null)
				for (name in dependencies)
					called.set(SymbolTable.intern(name), true);
			if (isReflectiveRead(native.symbol))
				reflectiveReads.set(nativeId, true);
			if (native.symbol == DYNAMIC_OBJECT)
				dynamicObjects.set(nativeId, true);
		}
		for (native in program.cNatives)
			called.set(SymbolTable.intern(native.name), true);
		var starId = SymbolTable.intern("*"),
			anyOwnerMethod:SymbolMap<Bool> = new SymbolMap(),
			readMethods:Array<String> = [];
		for (list in stores) {
			for (name in IrFieldStores.texts(list.closures))
				called.set(SymbolTable.intern(name), true);
			for (name in IrFieldStores.texts(list.dynamicMethods))
				anyOwnerMethod.set(SymbolTable.intern(name), true);
			var index = 0, calls = IrFieldStores.texts(list.dynamicCalls);
			while (index < calls.length) {
				var callee = calls[index];
				var calleeId = SymbolTable.known(callee);
				if ((!calleeId.isNone() && reflectiveReads.exists(calleeId)) || isReflectiveRead(callee)) {
					var owner = calls[index + 1], name = calls[index + 2];
					if (owner.startsWith("()")) {
						var dynId = SymbolTable.known(owner.removePrefix("()"));
						owner = !dynId.isNone() && dynamicObjects.exists(dynId) ? "" : "*";
					}
					if (owner == "*")
						anyOwnerMethod.set(SymbolTable.intern(name), true);
					else if (owner != "") {
						readMethods.push(owner);
						readMethods.push(name);
					}
				}
				index += 3;
			}
		}
		if (anyOwnerMethod.exists(starId)) {
			for (fnSym in methods.keys())
				called.set(fnSym, true);
		} else {
			if (!anyOwnerMethod.isEmpty())
				for (object in objects)
					for (method in object.methods) {
						var mid = SymbolTable.known(method.name);
						if (!mid.isNone() && anyOwnerMethod.exists(mid))
							called.set(method.functionName.symbolId(), true);
					}
			// A reflective read on a known class reaches its methods, its bases' and its subclasses'.
			var index = 0;
			while (index < readMethods.length) {
				var name = readMethods[index + 1], startId = SymbolTable.known(readMethods[index]);
				if (!startId.isNone()) {
					var pending = [startId], depth = 0;
					while (pending.length > 0 && depth++ < 100000) {
						var typeId = pending.pop();
						if (typeId == null)
							break;
						var start = indices.get(typeId), owner = start == null ? -1 : start, hops = 0;
						while (owner >= 0 && hops++ < 256) {
							for (method in objects[owner].methods)
								if (name == "*" || method.name == name)
									called.set(method.functionName.symbolId(), true);
							owner = bases[owner];
						}
						var list = children.get(typeId);
						if (list != null)
							for (child in list)
								pending.push(objectIds[child]);
					}
				}
				index += 2;
			}
		}
		var count = 0;
		for (index in 0...functions.length) {
			var fn = functions[index],
				fnSym = fn.symbol.symbolId(),
				first = -1,
				isMethod = methods.exists(fnSym),
				start = isMethod ? 1 : 0;
			var hasDeclaredArgs = (fn.nonNullMask & IrBody.NON_NULL_ARGUMENTS) != 0;
			if (isUserFunction(fn) && fn.retention != IrRetention.Expose && functionIndices.get(fnSym) == index
				&& !called.exists(fnSym) && (fn.retention == IrRetention.Reachable || hasDeclaredArgs))
				for (argument in start...fn.arguments.length)
					if (isReference(fn.arguments[argument].type)) {
						first = count;
						break;
					}
			argumentSlots.push(first);
			if (first >= 0) {
				var allowHeuristic = fn.retention == IrRetention.Reachable;
				for (argument in 0...fn.arguments.length)
					arguments.push(allowHeuristic && argument >= start && isReference(fn.arguments[argument].type));
				count += fn.arguments.length;
			}
		}
		return functionIndices;
	}

	/**
	 * What the calls (direct and virtual) pass to a candidate argument, as triples of its slot, the source and the caller's index;
	 * a call that passes one a value nothing tells non-null drops it at once.
	 */
	function argumentPasses(stores:Array<IrFieldStores>, functionIndices:SymbolMap<Int>,
			children:SymbolMap<Array<Int>>, objectIds:Array<SymbolId>, declaredNonNullArgs:Array<Bool>):Array<Int> {
		var passes:Array<Int> = [];
		var targetCache:Map<Int, Array<Int>> = [];
		for (owner in 0...stores.length) {
			var list = stores[owner], at = 0, passed = IrFieldStores.ints(list.passed);
			for (callee in IrFieldStores.texts(list.callees)) {
				var count = passed[at++],
					calleeSym = SymbolTable.known(callee),
					target = calleeSym.isNone() ? -1 : (functionIndices.get(calleeSym) ?? -1),
					first = target < 0 ? -1 : argumentSlots[target],
					arity = first < 0 ? 0 : functions[target].arguments.length;
				for (_ in 0...count) {
					var argument = passed[at++], source = passed[at++];
					if (argument >= arity)
						continue;
					var slot = first + argument;
					if (declaredNonNullArgs[slot])
						continue;
					if (source == IrObjectInit.UNKNOWN)
						arguments[slot] = false;
					else if (arguments[slot]) {
						passes.push(slot);
						passes.push(source);
						passes.push(owner);
					}
				}
			}
			at = 0;
			var methodPassed = IrFieldStores.ints(list.methodPassed);
			for (calleeKey in IrFieldStores.ints(list.methodCallees)) {
				var count = methodPassed[at++], startAt = at;
				at += count * 2;
				var targets = targetCache.get(calleeKey);
				if (targets == null) {
					targets = resolveMethodTargets(keys.ownerIds[calleeKey], keys.fields[calleeKey], children,
						functionIndices, objectIds);
					targetCache.set(calleeKey, targets);
				}
				for (target in targets) {
					var first = argumentSlots[target], arity = functions[target].arguments.length, pos = startAt;
					for (_ in 0...count) {
						var argument = methodPassed[pos++], source = methodPassed[pos++];
						if (argument >= arity)
							continue;
						var slot = first + argument;
						if (declaredNonNullArgs[slot])
							continue;
						if (source == IrObjectInit.UNKNOWN)
							arguments[slot] = false;
						else if (arguments[slot]) {
							passes.push(slot);
							passes.push(source);
							passes.push(owner);
						}
					}
				}
			}
		}
		return passes;
	}

	/**
	 * Every candidate function index that a `MethodCall` of `methodName` on a receiver of type `Obj(receiverType)` can dispatch
	 * to: the implementation `receiverType` inherits or declares, plus every overriding implementation on subclasses of it.
	 */
	function resolveMethodTargets(receiverTypeId:SymbolId, methodName:String, children:SymbolMap<Array<Int>>,
			functionIndices:SymbolMap<Int>, objectIds:Array<SymbolId>):Array<Int> {
		var targets:Array<Int> = [], seen:Null<Map<Int, Bool>> = null;
		function addTarget(fnSym:SymbolId):Void {
			var target = functionIndices.get(fnSym) ?? -1;
			if (target < 0 || argumentSlots[target] < 0)
				return;
			var map = seen;
			if (map == null) {
				if (targets.indexOf(target) >= 0)
					return;
				targets.push(target);
				if (targets.length == 16) {
					seen = map = [];
					for (t in targets)
						map.set(t, true);
				}
			} else if (!map.exists(target)) {
				map.set(target, true);
				targets.push(target);
			}
		}
		var start = receiverTypeId.isNone() ? null : indices.get(receiverTypeId);
		if (start == null) {
			for (object in objects)
				for (method in object.methods)
					if (method.name == methodName)
						addTarget(method.functionName.symbolId());
			return targets;
		}
		var current:Int = start, depth = 0, found = false;
		while (!found && current >= 0 && depth++ < 256) {
			for (method in objects[current].methods)
				if (method.name == methodName) {
					addTarget(method.functionName.symbolId());
					found = true;
					break;
				}
			current = bases[current];
		}
		var direct = children.get(receiverTypeId);
		if (direct != null) {
			var pending = direct.copy(), visited = 0;
			while (pending.length > 0 && visited++ < 100000) {
				var child = pending.pop();
				if (child == null)
					break;
				var childObject = objects[child];
				for (method in childObject.methods)
					if (method.name == methodName) {
						addTarget(method.functionName.symbolId());
						break;
					}
				var next = children.get(objectIds[child]);
				if (next != null)
					for (sub in next)
						pending.push(sub);
			}
		}
		return targets;
	}

	/** Whether `source`, a value of function `owner`, is non-null as the candidates stand. */
	function holds(source:Int, owner:Int):Bool {
		if (source == IrObjectInit.FRESH)
			return true;
		if (source >= 0) {
			if (keys.ownerIds[source] == keys.globalOwnerId) {
				var g = globalIndices.get(keys.fieldIds[source]);
				return g != null && globals[g];
			}
			var slot = resolve(source);
			if (slot >= 0)
				return candidates[slot];
			var target = -3 - slot;
			return target >= 0 && target < returns.length && returns[target];
		}
		var argument = IrObjectInit.argumentOf(source), first = argumentSlots[owner];
		return argument >= 0 && first >= 0 && argument < functions[owner].arguments.length
			&& arguments[first + argument];
	}

	/** Whether `fn` is code the program wrote, which no backend or runtime calls but through the calls the program shows. */
	public static function isUserFunction(fn:IrFunction):Bool
		return !isRuntimeSymbol(fn.symbol) && switch fn.kind {
			case Ordinary, GenericSpecialization(_): true;
			default: false;
		};

	/**
	 * Whether `sym` is a runtime function's or a generated helper's (`__`, `$`): never a candidate, so the contributions record
	 * no call of one, which are most calls.
	 */
	static inline function isRuntimeSymbol(sym:IrSymbol):Bool
		return sym.hasFlag(IrSymbol.FLAG_SYNTHETIC) || sym.name.startsWith("__");

	/**
	 * The slot of the field `key` names, as declared by its class or a base; `-3 - fnIndex` when `key` is a call-return key
	 * (`IrFieldKeys.CALL_OWNER`) of a unique function; `-1` when neither resolves.
	 */
	function resolve(key:Int):Int {
		var known = resolved[key];
		if (known != UNRESOLVED)
			return known;
		var ownerId = keys.ownerIds[key];
		if (ownerId == keys.callOwnerId) {
			var target = functionIndices.get(keys.fieldIds[key]);
			var found = target != null && target >= 0 ? -3 - target : -1;
			resolved[key] = found;
			return found;
		}
		var field = keys.fields[key], index = indices.get(ownerId), depth = 0, found = -1;
		while (found < 0 && index != null && index >= 0 && depth++ < 256) {
			var slot = slots[index];
			for (declared in objects[index].fields) {
				if (declared.name == field) {
					found = slot;
					break;
				}
				slot++;
			}
			index = bases[index];
		}
		resolved[key] = found;
		return found;
	}

	/** Whether `site` sets field `name` to a value non-null as the candidates stand. */
	function sets(site:OwnedInit, name:String, constructors:SymbolMap<OwnedInit>, depth:Int):Bool {
		var init = site.init;
		if (setIn(site, 0, init.beforeEnd(), name))
			return true;
		var calledId = init.calledId;
		if (calledId.isNone() || depth > 64)
			return false;
		var constructor = constructors.get(calledId);
		if (constructor == null)
			return false;
		return sets(constructor, name, constructors, depth + 1)
			|| (contains(constructor.init, constructors, depth + 1)
			&& setIn(site, init.beforeEnd(), init.names.length, name));
	}

	/** Whether nothing but `init` and the constructors it calls see the object. */
	static function contains(init:IrObjectInit, constructors:SymbolMap<OwnedInit>, depth:Int):Bool {
		if (!init.contained || depth > 64)
			return false;
		var calledId = init.calledId;
		if (calledId.isNone())
			return true;
		var constructor = constructors.get(calledId);
		return constructor != null && contains(constructor.init, constructors, depth + 1);
	}

	/** Whether the fields `site` sets from `start` to `end` set `name` to a value non-null as the candidates stand. */
	function setIn(site:OwnedInit, start:Int, end:Int, name:String):Bool {
		var init = site.init;
		for (index in start...end)
			if (init.names[index] == name && holds(init.sources[index], site.owner))
				return true;
		return false;
	}

	static function read(fn:IrFunction, objectsById:SymbolMap<IrObject>,
			keys:IrFieldKeys, graph:IrBodyGraph, scratch:IrNonNullScratch):IrFieldStores {
		var made = new IrFieldStores(),
			body = fn.encodedBody();
		var receiver = IrValueId.of(-1);
		var receiverClassId = IrNonNullFacts.receiverClassId(body);
		var receiverClass:Null<String> = null;
		if (!receiverClassId.isNone()) {
			receiverClass = receiverClassId.name();
			if (IrNonNullFacts.isMethodReceiver(body, objectsById.get(receiverClassId)))
				receiver = body.argument(0);
		}
		var checkReturns = isReference(fn.result),
			isBoot = isBootFunction(fn.symbol),
			// A function that can be a program's entry (`main`, `Module.main`, `Class.main`): which one is, is the program's.
			trackBoot = isBoot || fn.name == "main" || fn.name.endsWith(".main"),
			bootActive = trackBoot,
			bootReadGlobals:Null<Map<Int, Bool>> = null,
			bootWrittenGlobals:Null<Map<Int, Bool>> = null,
			seenGlobalReads:Null<Map<Int, Bool>> = null,
			seenDirectCalls:Null<Map<String, Bool>> = null,
			seenDirectMethods:Null<Map<Int, Bool>> = null,
			hasFlowFresh = false;
		var currentBlock = -1, tries = false;
		function visitRow(block:Int, row:Int, flow:Null<IrNonNullFlowQuery>):Void {
			if (block != currentBlock) {
				currentBlock = block;
				tries = false;
				if (block > 0)
					bootActive = false;
			}
			switch body.opcode(row) {
				case IrOpcode.BeginTry:
					tries = true;
					bootActive = false;
				case IrOpcode.GlobalGet:
					var globalSym = body.symbol(row);
					if (bootActive) {
						var readMap = bootReadGlobals;
						if (readMap == null)
							bootReadGlobals = readMap = [];
						readMap.set(globalSym.id, true);
					}
					var out = body.output(row);
					if (out.exists() && isReference(body.valueType(out))) {
						var writtenMap = bootWrittenGlobals;
						if (!(bootActive && writtenMap != null && writtenMap.exists(globalSym.id))) {
							var gKey = keys.globalKeyBySymbol(globalSym);
							var seen = seenGlobalReads;
							if (seen == null) {
								if (!IrFieldStores.containsInt(made.globalReads, gKey)) {
									var reads = IrFieldStores.append(made.globalReads, gKey);
									made.globalReads = reads;
									if (reads.length == 16) {
										seenGlobalReads = seen = [];
										for (k in reads)
											seen.set(k, true);
									}
								}
							} else if (!seen.exists(gKey)) {
								seen.set(gKey, true);
								made.globalReads = IrFieldStores.append(made.globalReads, gKey);
							}
						}
					}
				case IrOpcode.GlobalSet:
					var globalSym = body.symbol(row), value = body.operand(row, 0);
					if (isReference(body.valueType(value))) {
						var gKey = keys.globalKeyBySymbol(globalSym);
						var readMap = bootReadGlobals;
						if (bootActive && (readMap == null || !readMap.exists(globalSym.id)))
							made.globalInits = IrFieldStores.append(made.globalInits, gKey);
						var source = flow != null && flow.isNonNull(value) ? IrObjectInit.FRESH : fresh(body, value,
							receiver, keys);
						if (bootActive && source == IrObjectInit.FRESH) {
							var writtenMap = bootWrittenGlobals;
							if (writtenMap == null)
								bootWrittenGlobals = writtenMap = [];
							writtenMap.set(globalSym.id, true);
						}
						if (source == NOT_FRESH)
							made.globalNullable = IrFieldStores.append(made.globalNullable, gKey);
						else if (source != IrObjectInit.FRESH) {
							made.globalCopied = IrFieldStores.append(made.globalCopied, gKey);
							made.globalCopied = IrFieldStores.append(made.globalCopied, source);
						}
					}
				case IrOpcode.FieldSet:
					var fieldSym = body.symbol(row), name = fieldSym.name, objVal = body.operand(row, 0);
					switch body.valueType(objVal) {
						case Obj(typeSym): var type = typeSym.name();
							var value = body.operand(row, 1);
							if (isReference(body.valueType(value))) {
								var flowProven = flow != null && flow.isNonNull(value);
								if (flowProven) {
									if (!hasFlowFresh) {
										scratch.flowFreshRows.clear();
										hasFlowFresh = true;
									}
									scratch.flowFreshRows.add(row);
								}
								var source = flowProven ? IrObjectInit.FRESH : fresh(body, value, receiver, keys);
								var ownerId = body.valueSymbolId(objVal);
								if (source == NOT_FRESH)
									made.nullable = IrFieldStores.append(made.nullable,
										!ownerId.isNone() ? keys.keyById(ownerId, type, fieldSym)
										: keys.key(type, name));
								else if (source != IrObjectInit.FRESH) {
									made.copied = IrFieldStores.append(made.copied,
										!ownerId.isNone() ? keys.keyById(ownerId, type, fieldSym)
										: keys.key(type, name));
									made.copied = IrFieldStores.append(made.copied, source);
								}
							}
						default:
							made.anyOwner = IrFieldStores.append(made.anyOwner, name);
					}
				case IrOpcode.FieldGet:
					switch body.valueType(body.operand(row, 0)) {
						case Obj(_):
						default:
							made.dynamicMethods = IrFieldStores.append(made.dynamicMethods, body.symbol(row).name);
					}
				case IrOpcode.StructureGet:
					switch body.valueType(body.output(row)) {
						case Function(_, _), Dyn, SharedRef:
							made.dynamicMethods = IrFieldStores.append(made.dynamicMethods,
								compiler.ir.passes.objects.IrStructureAccess.fieldName(body, row));
						default:
					}
				case IrOpcode.StructureSet:
					// A structure's field is written in its record, or by name in whatever object the value holds (the
					// access's miss path): a store to the field of every owner of the name.
					var value = body.operand(row, 1);
					if (isReference(body.valueType(value))
						&& (flow == null || !flow.isNonNull(value))
						&& fresh(body, value, receiver, keys) != IrObjectInit.FRESH)
						made.anyOwner = IrFieldStores.append(made.anyOwner,
							compiler.ir.passes.objects.IrStructureAccess.fieldName(body, row));
				case IrOpcode.Call:
					var sym = body.symbol(row), recordedBootInit = false;
					if (bootActive) {
						if (isBootCallee(sym)) {
							made.globalInitCalls = IrFieldStores.append(made.globalInitCalls, sym.name);
							recordedBootInit = true;
						} else if (!isBoot && !sym.hasFlag(IrSymbol.FLAG_NON_NULL_RETURN))
							bootActive = false;
					}
					if (body.operandCount(row) >= 2)
						switch body.valueType(body.operand(row, 0)) {
							case Dyn:
								dynamicCall(body, row, made);
							default:
						}
					var calleesBefore = made.callees == null ? 0 : made.callees.length;
					passedArguments(body, row, receiver, keys, flow, made);
					var recordedInCallees = made.callees != null && made.callees.length > calleesBefore;
					if (!recordedBootInit && !recordedInCallees
						&& (sym.hasFlag(IrSymbol.FLAG_BOOT_INIT) || !sym.name.startsWith("__"))) {
						var seen = seenDirectCalls;
						if (seen == null) {
							if (!IrFieldStores.containsText(made.directCalls, sym.name)) {
								var calls = IrFieldStores.append(made.directCalls, sym.name);
								made.directCalls = calls;
								if (calls.length == 16) {
									seenDirectCalls = seen = [];
									for (name in calls)
										seen.set(name, true);
								}
							}
						} else if (!seen.exists(sym.name)) {
							seen.set(sym.name, true);
							made.directCalls = IrFieldStores.append(made.directCalls, sym.name);
						}
					}
				case IrOpcode.MethodCall:
					if (bootActive && !isBoot)
						bootActive = false;
					var objVal = body.operand(row, 0), methodSym = body.symbol(row);
					switch body.valueType(objVal) {
						case Obj(typeSym): var type = typeSym.name();
							var methodsBefore = made.methodCallees == null ? 0 : made.methodCallees.length;
							passedMethodArguments(body, row, objVal, type, methodSym, receiver, keys, flow, made);
							if (made.methodCallees == null || made.methodCallees.length == methodsBefore) {
								var ownerId = body.valueSymbolId(objVal);
								var mKey = !ownerId.isNone() ? keys.keyById(ownerId, type, methodSym)
									: keys.key(type, methodSym.name);
								var seen = seenDirectMethods;
								if (seen == null) {
									if (!IrFieldStores.containsInt(made.directMethods, mKey)) {
										var methods = IrFieldStores.append(made.directMethods, mKey);
										made.directMethods = methods;
										if (methods.length == 16) {
											seenDirectMethods = seen = [];
											for (k in methods)
												seen.set(k, true);
										}
									}
								} else if (!seen.exists(mKey)) {
									seen.set(mKey, true);
									made.directMethods = IrFieldStores.append(made.directMethods, mKey);
								}
							}
						default:
							made.dynamicMethods = IrFieldStores.append(made.dynamicMethods, methodSym.name);
					}
				case IrOpcode.StaticClosure, IrOpcode.InstanceClosure:
					made.closures = IrFieldStores.append(made.closures, body.symbol(row).name);
				case IrOpcode.NewObject:
					// One made inside a try region counts with nothing set: the handler could see it at any point.
					var sym = body.symbol(row),
						type = sym.name,
						outVal = body.output(row),
						outId = body.valueSymbolId(outVal),
						object = objectsById.get(!outId.isNone() ? outId : sym.symbolId());
					if (object != null && !object.isValue)
						made.inits = IrFieldStores.append(made.inits,
							(tries ? new IrObjectInit(type, false) : initOf(body, block, row,
							outVal, type, false, receiver, keys,
							hasFlowFresh ? scratch.flowFreshRows : null)).sealed());
				case IrOpcode.Return if (checkReturns && !made.returnNullable && body.operandCount(row) > 0):
					recordReturn(body, body.operand(row, 0), receiver, keys, flow, made);
				default:
			}
		}
		if (needsFlow(body, receiver, keys, checkReturns)) {
			graph.reset(body);
			IrNonNullFacts.walkFlow(body, graph, scratch, receiver.exists(), visitRow);
		} else {
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block), terminator = body.terminatorRow(block);
				while (row >= 0 && row != terminator) {
					visitRow(block, row, null);
					row = body.nextRow(row);
				}
				if (checkReturns && terminator >= 0 && body.opcode(terminator) == IrOpcode.Return)
					visitRow(block, terminator, null);
			}
		}
		if (receiverClass != null && receiver.exists() && QualifiedName.isMember(body.name, receiverClass, "new"))
			made.inits = IrFieldStores.append(made.inits,
				(body.blockCount() > 1 ? constructorInitOf(body, receiver, receiverClass, keys, graph,
				hasFlowFresh ? scratch.flowFreshRows : null) : initOf(body, 0, -1, receiver, receiverClass, true,
				receiver, keys, hasFlowFresh ? scratch.flowFreshRows : null)).sealed());
		return made.settled();
	}

	static function recordReturn(body:IrBody, value:IrValueId, receiver:IrValueId, keys:IrFieldKeys,
			flow:Null<IrNonNullFlowQuery>, made:IrFieldStores):Void {
		if (flow != null && flow.isNonNull(value))
			return;
		var unwrapped = unwrapReturnValue(body, value);
		var def = body.definingRow(unwrapped);
		if (def >= 0 && body.opcode(def) == IrOpcode.Phi && body.operandCount(def) > 0) {
			for (input in 0...body.operandCount(def)) {
				recordReturnLeaf(body, body.operand(def, input), receiver, keys, made);
				if (made.returnNullable)
					return;
			}
			return;
		}
		recordReturnLeaf(body, unwrapped, receiver, keys, made);
	}

	static function unwrapReturnValue(body:IrBody, value:IrValueId):IrValueId {
		var depth = 0;
		while (depth++ < 16) {
			var row = body.definingRow(value);
			if (row < 0)
				return value;
			switch body.opcode(row) {
				case IrOpcode.Upcast, IrOpcode.ExactCast, IrOpcode.SafeCast:
					value = body.operand(row, 0);
				case IrOpcode.ToDyn if (!compiler.ir.IrTypeIds.isScalarId(body.valueTypeId(body.operand(row, 0))))
					:
					value = body.operand(row, 0);
				default:
					return value;
			}
		}
		return value;
	}

	static function recordReturnLeaf(body:IrBody, value:IrValueId, receiver:IrValueId, keys:IrFieldKeys,
			made:IrFieldStores):Void {
		var source = fresh(body, value, receiver, keys, false);
		if (source == IrObjectInit.FRESH)
			return;
		if (source != NOT_FRESH) {
			made.returnSources = IrFieldStores.append(made.returnSources, source);
			return;
		}
		made.returnNullable = true;
	}

	static inline function isBootFunction(sym:IrSymbol):Bool
		return sym.hasFlag(IrSymbol.FLAG_BOOT_INIT) || sym.name == "__entry";

	static inline function isBootCallee(sym:IrSymbol):Bool
		return sym.hasFlag(IrSymbol.FLAG_BOOT_INIT);

	/** Whether `body` has any field store, global store, non-runtime call, or reference return with a value not proven fresh at a glance. */
	static function needsFlow(body:IrBody, receiver:IrValueId, keys:IrFieldKeys, checkReturns:Bool):Bool {
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block), terminator = body.terminatorRow(block);
			while (row >= 0 && row != terminator) {
				switch body.opcode(row) {
					case IrOpcode.FieldSet:
						var value = body.operand(row, 1);
						if (isReference(body.valueType(value))
							&& fresh(body, value, receiver, keys) != IrObjectInit.FRESH)
							return true;
					case IrOpcode.GlobalSet:
						var value = body.operand(row, 0);
						if (isReference(body.valueType(value))
							&& fresh(body, value, receiver, keys) != IrObjectInit.FRESH)
							return true;
					case IrOpcode.StructureSet:
						var value = body.operand(row, 1);
						if (isReference(body.valueType(value))
							&& fresh(body, value, receiver, keys) != IrObjectInit.FRESH)
							return true;
					case IrOpcode.Call if (!isRuntimeSymbol(body.symbol(row))):
						for (index in 0...body.operandCount(row)) {
							var value = body.operand(row, index);
							if (!compiler.ir.IrTypeIds.isScalarId(body.valueTypeId(value))
								&& fresh(body, value, receiver, keys) != IrObjectInit.FRESH)
								return true;
						}
					case IrOpcode.MethodCall:
						switch body.valueType(body.operand(row, 0)) {
							case Obj(_):
								for (index in 1...body.operandCount(row)) {
									var value = body.operand(row, index);
									if (!compiler.ir.IrTypeIds.isScalarId(body.valueTypeId(value))
										&& fresh(body, value, receiver, keys) != IrObjectInit.FRESH)
										return true;
								}
							default:
						}
					default:
				}
				row = body.nextRow(row);
			}
			if (checkReturns && terminator >= 0 && body.opcode(terminator) == IrOpcode.Return
				&& body.operandCount(terminator) > 0
				&& fresh(body, body.operand(terminator, 0), receiver, keys) != IrObjectInit.FRESH)
				return true;
		}
		return false;
	}

	/**
	 * The natives that make an object of a class without running its constructor, by library and symbol: HashLink's `alloc_obj`,
	 * which `Type.createEmptyInstance` and an unserializer call, makes one of the class a type value names, with every field null.
	 * With one in the program no field qualifies. A native that returns an object it makes is either declared here or has that
	 * class as its result type; a copy of an object (`__reflect_copy`) needs neither, as it copies one something already saw.
	 */
	static inline function isInstanceAllocation(library:String, symbol:String):Bool
		return library == "std" && symbol == "alloc_obj";

	/** The symbol of the runtime native that makes a dynamic object, which no class's field is. */
	static inline final DYNAMIC_OBJECT = "__reflect_dynamic_object";

	/** Whether `symbol` is a runtime native that writes an object's field by name. */
	static inline function isReflectiveWrite(symbol:String):Bool
		return switch symbol {
			case "__reflect_set_field", "__reflect_delete_field", "__reflect_object_set_field": true;
			default: false;
		};

	/** Whether `symbol` is a runtime native that reads or invokes a method by name. */
	static inline function isReflectiveRead(symbol:String):Bool
		return switch symbol {
			case "__reflect_field", "__reflect_object_field", "__interface_method", "__reflect_call_method": true;
			default: false;
		};

	/** Whether `name` is a method name the runtime invokes directly by name without an IR call site. */
	static inline function isRuntimeMethod(name:String):Bool
		return switch name {
			case "__string", "__compare", "__cast", "__get_field", "toString": true;
			default: false;
		};

	/**
	 * The arguments the call at `row` passes that may be null and are not non-null at a glance (`IrFieldStores.callees`); none
	 * for a call of a runtime function (`isRuntimeSymbol`), which is never a candidate.
	 */
	static function passedArguments(body:IrBody, row:Int, receiver:IrValueId, keys:IrFieldKeys,
			flow:Null<IrNonNullFlowQuery>, made:IrFieldStores):Void {
		if (isRuntimeSymbol(body.symbol(row)))
			return;
		var count = -1;
		for (index in 0...body.operandCount(row)) {
			var value = body.operand(row, index);
			// Any value that can be null is recorded, whatever the callee's argument type: the callee's own type decides later.
			if (compiler.ir.IrTypeIds.isScalarId(body.valueTypeId(value)))
				continue;
			var source = (flow != null
				&& flow.isNonNull(value)) ? IrObjectInit.FRESH : fresh(body, value, receiver, keys);
			if (source == IrObjectInit.FRESH)
				continue;
			var arguments = made.passed;
			if (arguments == null) {
				arguments = [];
				made.passed = arguments;
			}
			if (count < 0) {
				made.callees = IrFieldStores.append(made.callees, body.symbol(row).name);
				count = arguments.length;
				arguments.push(0);
			}
			arguments[count]++;
			arguments.push(index);
			arguments.push(source);
		}
	}

	/**
	 * The non-receiver arguments (`index >= 1`) the virtual call at `row` passes on `Obj(type)` that may be null and are not
	 * non-null at a glance (`IrFieldStores.methodCallees`).
	 */
	static function passedMethodArguments(body:IrBody, row:Int, objVal:IrValueId, type:String, methodSym:IrSymbol,
			receiver:IrValueId, keys:IrFieldKeys, flow:Null<IrNonNullFlowQuery>, made:IrFieldStores):Void {
		var count = -1;
		for (index in 1...body.operandCount(row)) {
			var value = body.operand(row, index);
			if (compiler.ir.IrTypeIds.isScalarId(body.valueTypeId(value)))
				continue;
			var source = (flow != null
				&& flow.isNonNull(value)) ? IrObjectInit.FRESH : fresh(body, value, receiver, keys);
			if (source == IrObjectInit.FRESH)
				continue;
			var arguments = made.methodPassed;
			if (arguments == null) {
				arguments = [];
				made.methodPassed = arguments;
			}
			if (count < 0) {
				var ownerId = body.valueSymbolId(objVal);
				made.methodCallees = IrFieldStores.append(made.methodCallees,
					!ownerId.isNone() ? keys.keyById(ownerId, type, methodSym)
					: keys.key(type, methodSym.name));
				count = arguments.length;
				arguments.push(0);
			}
			arguments[count]++;
			arguments.push(index);
			arguments.push(source);
		}
	}

	/** A call that could be a reflective write (`IrFieldStores.dynamicCalls`). */
	static function dynamicCall(body:IrBody, row:Int, made:IrFieldStores):Void {
		var target = body.definingRow(body.operand(row, 0)), owner = "*";
		if (target >= 0)
			switch body.opcode(target) {
				case IrOpcode.Call:
					owner = "()" + body.symbol(target).name;
				case IrOpcode.ToDyn:
					switch body.valueType(body.operand(target, 0)) {
						case Obj(typeSym): var type = typeSym.name();
							owner = type;
						default:
					}
				default:
			}
		var name = body.definingRow(body.operand(row, 1));
		made.dynamicCalls = IrFieldStores.append(made.dynamicCalls, body.symbol(row).name);
		made.dynamicCalls = IrFieldStores.append(made.dynamicCalls, owner);
		made.dynamicCalls = IrFieldStores.append(made.dynamicCalls,
			name >= 0 && body.opcode(name) == IrOpcode.ConstString ? body.string(name) : "*");
	}

	/**
	 * What `object` is set to from row `from` of block `block` on (from its first row when -1), up to the first row that reads it,
	 * lets it go or begins a try (whose handler could see it); the constructor called on it is followed, and so are the rows after
	 * that call.
	 */
	static function initOf(body:IrBody, block:Int, from:Int, object:IrValueId, type:String, constructor:Bool,
			receiver:IrValueId, keys:IrFieldKeys, ?flowFresh:compiler.ir.IrPassScratch.IrValueMarks):IrObjectInit {
		var init = new IrObjectInit(type, constructor),
			aliases:Array<Int> = [object],
			row = from < 0 ? body.firstRow(block) : body.nextRow(from),
			escaped = false;
		while (row >= 0 && !escaped && !body.opcode(row).isTerminator()) {
			var opcode = body.opcode(row), subject = opcode == IrOpcode.BeginTry;
			for (index in 0...body.operandCount(row))
				if (aliases.indexOf(body.operand(row, index)) >= 0)
					subject = true;
			if (subject)
				switch opcode {
					case IrOpcode.FieldSet if (aliases.indexOf(body.operand(row, 0)) >= 0
						&& aliases.indexOf(body.operand(row, 1)) < 0):
						var source = flowFresh != null && flowFresh.has(row) ? IrObjectInit.FRESH : fresh(body,
							body.operand(row, 1), receiver, keys);
						if (source != NOT_FRESH)
							init.set(body.symbol(row).name, source);
						else
							init.remove(body.symbol(row).name);
					case IrOpcode.FieldGet if (aliases.indexOf(body.operand(row, 0)) >= 0
						&& (compiler.ir.IrTypeIds.isScalarId(body.valueTypeId(body.output(row)))
						|| init.names.indexOf(body.symbol(row).name) >= 0)):
					case IrOpcode.Upcast:
						aliases.push(body.output(row));
					case IrOpcode.Call if (init.called == null && aliases.indexOf(body.operand(row, 0)) >= 0
						&& isConstructor(body.symbol(row).name) && !passedAgain(body, row, aliases)):
						var name = body.symbol(row).name;
						init.setCalled(name.removeSuffix(CONSTRUCTOR));
						init.after = init.names.length;
					default:
						escaped = true;
				}
			if (!escaped)
				row = body.nextRow(row);
		}
		// A constructor contains its receiver when the scan reached its entry block's terminator, which does not read it, and no
		// other block reads it either.
		if (constructor && !escaped && row >= 0) {
			var read = false;
			for (index in 0...body.operandCount(row))
				if (aliases.indexOf(body.operand(row, index)) >= 0)
					read = true;
			init.contained = !read && !usedAfter(body, block, aliases);
		}
		return init;
	}

	/**
	 * Multi-block constructor initialization: forward must-analysis over `body`'s CFG computing the fields guaranteed set to
	 * a non-null source before `this` escapes on every returning path, plus whether `this` never escapes (`contained`).
	 */
	static function constructorInitOf(body:IrBody, receiver:IrValueId, type:String, keys:IrFieldKeys,
			graph:IrBodyGraph, flowFresh:Null<compiler.ir.IrPassScratch.IrValueMarks>):IrObjectInit {
		graph.reset(body);
		var aliases:Map<Int, Bool> = [(receiver:Int) => true];
		for (id in graph.order) {
			var bi = graph.indexOf(id), row = body.firstRow(bi), term = body.terminatorRow(bi);
			while (row >= 0 && row != term) {
				if (body.opcode(row) == IrOpcode.Upcast && aliases.exists(body.operand(row, 0)))
					aliases.set(body.output(row), true);
				row = body.nextRow(row);
			}
		}
		var count = body.blockCount(),
			entry = body.blockId(0),
			visited = [for (_ in 0...count) false],
			escapedOut = [for (_ in 0...count) false],
			setOut:Array<Null<SymbolMap<Int>>> = [for (_ in 0...count) null],
			superOut:Array<Null<String>> = [for (_ in 0...count) null];
		var changed = true, iterations = 0;
		while (changed && iterations++ < 32) {
			changed = false;
			for (id in graph.order) {
				var bi = graph.indexOf(id),
					escaped = false,
					set:SymbolMap<Int> = new SymbolMap(),
					superCalled:Null<String> = null;
				if (id != entry) {
					var first = true, preds = graph.predecessorCount(id);
					for (p in 0...preds) {
						var predId = graph.predecessor(id, p);
						if (!graph.isReachable(predId))
							continue;
						var pi = graph.indexOf(predId);
						if (!visited[pi])
							continue;
						if (escapedOut[pi])
							escaped = true;
						var pSet = setOut[pi];
						if (first) {
							first = false;
							if (pSet != null)
								set = pSet.copy();
							superCalled = superOut[pi];
						} else {
							if (pSet == null)
								set = new SymbolMap();
							else {
								var keep:SymbolMap<Int> = new SymbolMap();
								for (k in set.keys()) {
									var v = pSet.get(k);
									if (v != null && set.get(k) == v)
										keep.set(k, v);
								}
								set = keep;
							}
							if (superCalled != superOut[pi])
								superCalled = null;
						}
					}
					if (first)
						escaped = true;
				}
				var row = body.firstRow(bi), term = body.terminatorRow(bi);
				while (row >= 0 && row != term) {
					var opcode = body.opcode(row);
					if (opcode == IrOpcode.BeginTry || opcode == IrOpcode.Catch)
						escaped = true;
					else if (!escaped) {
						var subject = false;
						for (index in 0...body.operandCount(row))
							if (aliases.exists(body.operand(row, index))) {
								subject = true;
								break;
							}
						if (subject)
							switch opcode {
								case IrOpcode.FieldSet if (aliases.exists(body.operand(row, 0))
									&& !aliases.exists(body.operand(row, 1))):
									var source = (flowFresh != null
										&& flowFresh.has(row)) ? IrObjectInit.FRESH : fresh(body,
										body.operand(row, 1), receiver, keys);
									if (source != NOT_FRESH)
										set.set(body.symbol(row).symbolId(), source);
									else
										set.remove(body.symbol(row).symbolId());
								case IrOpcode.FieldGet if (aliases.exists(body.operand(row, 0))
									&& (compiler.ir.IrTypeIds.isScalarId(body.valueTypeId(body.output(row)))
									|| set.exists(body.symbol(row).symbolId()))):
								case IrOpcode.Upcast:
								case IrOpcode.Call if (superCalled == null && aliases.exists(body.operand(row, 0))
									&& isConstructor(body.symbol(row).name) && !passedAgainMap(body, row, aliases)):
									var name = body.symbol(row).name;
									superCalled = name.removeSuffix(CONSTRUCTOR);
								default:
									escaped = true;
							}
					}
					row = body.nextRow(row);
				}
				if (!escaped && term >= 0)
					for (index in 0...body.operandCount(term))
						if (aliases.exists(body.operand(term, index))) {
							escaped = true;
							break;
						}
				var prevSet = setOut[bi];
				var same = visited[bi] && escapedOut[bi] == escaped && superOut[bi] == superCalled && prevSet != null
					&& sameFieldMap(prevSet, set);
				if (!same) {
					visited[bi] = true;
					escapedOut[bi] = escaped;
					setOut[bi] = set;
					superOut[bi] = superCalled;
					changed = true;
				}
			}
		}
		var init = new IrObjectInit(type, true);
		if (changed)
			return init;
		var exitSet:Null<SymbolMap<Int>> = null,
			allContained = true,
			hasReturn = false,
			commonSuper:Null<String> = null,
			firstReturn = true;
		for (id in graph.order) {
			var bi = graph.indexOf(id), term = body.terminatorRow(bi);
			if (term < 0 || body.opcode(term) != IrOpcode.Return)
				continue;
			hasReturn = true;
			if (escapedOut[bi])
				allContained = false;
			var bSet = setOut[bi];
			if (firstReturn) {
				firstReturn = false;
				exitSet = bSet == null ? new SymbolMap() : bSet.copy();
				commonSuper = superOut[bi];
			} else {
				if (exitSet != null) {
					if (bSet == null)
						exitSet = new SymbolMap();
					else {
						var keep:SymbolMap<Int> = new SymbolMap();
						for (k in exitSet.keys()) {
							var v = bSet.get(k);
							if (v != null && exitSet.get(k) == v)
								keep.set(k, v);
						}
						exitSet = keep;
					}
				}
				if (commonSuper != superOut[bi])
					commonSuper = null;
			}
		}
		if (hasReturn) {
			init.contained = allContained;
			if (commonSuper != null) {
				init.setCalled(commonSuper);
				init.after = 0;
			}
			if (exitSet != null) {
				var pairs = [for (k => v in exitSet) {name: k.name(), source: v}];
				pairs.sort((a, b) -> std.Comparison.compare(a.name, b.name));
				for (pair in pairs)
					init.set(pair.name, pair.source);
			}
		}
		return init;
	}

	static function passedAgainMap(body:IrBody, row:Int, aliases:Map<Int, Bool>):Bool {
		for (index in 1...body.operandCount(row))
			if (aliases.exists(body.operand(row, index)))
				return true;
		return false;
	}

	static function sameFieldMap(a:SymbolMap<Int>, b:SymbolMap<Int>):Bool {
		var countA = 0, countB = 0;
		for (k in a.keys()) {
			countA++;
			if (b.get(k) != a.get(k))
				return false;
		}
		for (_ in b.keys())
			countB++;
		return countA == countB;
	}

	/** Whether the call at `row` passes one of `aliases` again after its first argument. */
	static function passedAgain(body:IrBody, row:Int, aliases:Array<Int>):Bool {
		for (index in 1...body.operandCount(row))
			if (aliases.indexOf(body.operand(row, index)) >= 0)
				return true;
		return false;
	}

	/** Whether a row of a block other than `block` reads one of `values`. */
	static function usedAfter(body:IrBody, block:Int, values:Array<Int>):Bool {
		for (other in 0...body.blockCount())
			if (other != block) {
				var row = body.firstRow(other);
				while (row >= 0) {
					for (index in 0...body.operandCount(row))
						if (values.indexOf(body.operand(row, index)) >= 0)
							return true;
					row = body.nextRow(row);
				}
			}
		return false;
	}

	static inline final CONSTRUCTOR = ".new";

	static inline function isConstructor(name:String):Bool
		return name.endsWith(CONSTRUCTOR);

	/** What `fresh` gives for a value it cannot tell non-null. */
	static inline final NOT_FRESH = IrObjectInit.UNKNOWN;

	/**
	 * Whether `value` is non-null at a glance: `IrObjectInit.FRESH` when it is (a fresh object, a constant string, a closure, a new
	 * array, an enum value, a type, a boxed scalar, a method's receiver, with `phis` a phi of such values), the key of the field it
	 * reads when it is a field's value, the argument it is (`IrObjectInit.argument`), `NOT_FRESH` when none tells.
	 */
	static function fresh(body:IrBody, value:IrValueId, receiver:IrValueId, keys:IrFieldKeys, phis = true):Int {
		var depth = 0;
		while (depth++ < 16) {
			if (value == receiver)
				return IrObjectInit.FRESH;
			var row = body.definingRow(value);
			if (row < 0) {
				for (index in 0...body.argumentCount())
					if (body.argument(index) == value)
						return IrObjectInit.argument(index);
				return NOT_FRESH;
			}
			switch body.opcode(row) {
				case IrOpcode.NewObject, IrOpcode.ConstString, IrOpcode.StaticClosure, IrOpcode.InstanceClosure,
					IrOpcode.MakeEnum, IrOpcode.TypeValue, IrOpcode.TypeDescriptor:
					return IrObjectInit.FRESH;
				case IrOpcode.Upcast, IrOpcode.ExactCast, IrOpcode.SafeCast:
					value = body.operand(row, 0);
				// A boxed scalar is a new box; any other value stays itself, null or not.
				case IrOpcode.ToDyn:
					if (compiler.ir.IrTypeIds.isScalarId(body.valueTypeId(body.operand(row, 0))))
						return IrObjectInit.FRESH;
					value = body.operand(row, 0);
				case IrOpcode.Call:
					var sym = body.symbol(row);
					if (sym.hasFlag(IrSymbol.FLAG_NON_NULL_RETURN))
						return IrObjectInit.FRESH;
					return keys.callKeyBySymbol(sym);
				case IrOpcode.FieldGet:
					var objVal = body.operand(row, 0);
					return switch body.valueType(objVal) {
						case Obj(typeSym): var type = typeSym.name();
							var ownerId = body.valueSymbolId(objVal), fieldSym = body.symbol(row);
							!ownerId.isNone() ? keys.keyById(ownerId, type, fieldSym) : keys.key(type, fieldSym.name);
						default: NOT_FRESH;
					};
				case IrOpcode.GlobalGet:
					return keys.globalKeyBySymbol(body.symbol(row));
				// One level of phis only, so the walk stays linear in the inputs.
				case IrOpcode.Phi if (phis && body.operandCount(row) > 0):
					for (input in 0...body.operandCount(row))
						if (fresh(body, body.operand(row, input), receiver, keys, false) != IrObjectInit.FRESH)
							return NOT_FRESH;
					return IrObjectInit.FRESH;
				default:
					return NOT_FRESH;
			}
		}
		return NOT_FRESH;
	}

	static function isReference(type:IrType):Bool
		return switch type {
			case Obj(_), Array(_), Virtual(_), Structure(_), Function(_, _), Enum(_), Bytes, Dyn: true;
			default: false;
		};
}

/** An object's initialization (`IrObjectInit`) with the index of the function it is in, whose arguments its sources name. */
private class OwnedInit {
	public final init:IrObjectInit;
	public final owner:Int;

	public function new(init:IrObjectInit, owner:Int) {
		this.init = init;
		this.owner = owner;
	}
}

/** What tells which candidate fields every object is given (`IrNonNullFields.dropUnset`). */
private class FieldInits {
	/** By object index, whether something other than the program makes objects of it. */
	public final foreign:Array<Bool>;

	/** By class `SymbolId`, the initialization of its constructor. */
	public final constructors:SymbolMap<OwnedInit>;

	/** By object index, the initializations of the objects of it the program makes. */
	public final sites:Array<Null<Array<OwnedInit>>>;

	/** Field names written reflectively on unknown owners. */
	public final anyOwner:SymbolMap<Bool>;

	/** Pairs of `(owner, fieldName)` written reflectively on known classes. */
	public final written:Array<String>;

	public function new(foreign:Array<Bool>, constructors:SymbolMap<OwnedInit>, sites:Array<Null<Array<OwnedInit>>>,
			anyOwner:SymbolMap<Bool>, written:Array<String>) {
		this.foreign = foreign;
		this.constructors = constructors;
		this.sites = sites;
		this.anyOwner = anyOwner;
		this.written = written;
	}
}

/**
 * What `IrNonNullFields` solved a program from besides the functions' bodies: each function's contribution, copies of the lists
 * of objects, natives, C natives and functions, since a later stage may add to a program's list, and the entry.
 */
private class IrNonNullInputs {
	public final contributions:Array<IrFieldStores>;
	final objects:Array<IrObject>;
	final natives:Array<IrNative>;
	final cNatives:Array<IrCNative>;
	final staticFields:Array<IrStaticField>;
	public final functions:Array<IrFunction>;

	final entryPoint:String;

	public function new(contributions:Array<IrFieldStores>, objects:Array<IrObject>, natives:Array<IrNative>,
			cNatives:Array<IrCNative>, staticFields:Array<IrStaticField>, functions:Array<IrFunction>,
			entryPoint:String) {
		this.contributions = contributions;
		this.objects = objects.copy();
		this.natives = natives.copy();
		this.cNatives = cNatives.copy();
		this.staticFields = staticFields.copy();
		this.functions = functions.copy();
		this.entryPoint = entryPoint;
	}

	/**
	 * Whether `next` reads the same as these: each contribution, object, native and C native, the entry, and of each function what
	 * tells whether it is only called directly and which of its arguments are references.
	 */
	public function same(next:IrNonNullInputs):Bool {
		if (next.contributions.length != contributions.length || next.objects.length != objects.length
			|| next.natives.length != natives.length || next.cNatives.length != cNatives.length
			|| next.staticFields.length != staticFields.length || next.functions.length != functions.length
			|| next.entryPoint != entryPoint)
			return false;
		if (!Equality.sameStaticFields(staticFields, next.staticFields))
			return false;
		for (index in 0...functions.length)
			if (!sameSignature(functions[index], next.functions[index]))
				return false;
		for (index in 0...contributions.length) {
			var left = contributions[index], right = next.contributions[index];
			if (left != right && !left.same(right))
				return false;
		}
		for (index in 0...objects.length)
			if (!Equality.sameObject(objects[index], next.objects[index]))
				return false;
		for (index in 0...natives.length)
			if (!Equality.sameNative(natives[index], next.natives[index]))
				return false;
		for (index in 0...cNatives.length)
			if (!Equality.sameCNative(cNatives[index], next.cNatives[index]))
				return false;
		return true;
	}

	static function sameSignature(left:IrFunction, right:IrFunction):Bool {
		if (left == right)
			return true;
		if (left.name != right.name || left.retention != right.retention || left.nonNullMask != right.nonNullMask
			|| left.arguments.length != right.arguments.length
			|| !compiler.ir.IrTypeIdentity.same(left.result, right.result)
			|| IrNonNullFields.isUserFunction(left) != IrNonNullFields.isUserFunction(right))
			return false;
		for (index in 0...left.arguments.length)
			if (!compiler.ir.IrTypeIdentity.same(left.arguments[index].type, right.arguments[index].type))
				return false;
		return true;
	}
}

private typedef Equality = compiler.ir.IrDeclarationEquality;
