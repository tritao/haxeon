package compiler.backend.hl.incremental;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.backend.hl.incremental.HlSymbolRequest.HlRuntimeHeader;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeIds;
import compiler.ir.IrTypeTools;
import compiler.abi.NameRewrite;
import compiler.backend.hl.HlCode.HlTypeDef;
import compiler.backend.hl.HlCode.HlObjectMethod;
import compiler.backend.hl.HlCode.HlObjectField;
import compiler.backend.hl.HlCode.HlEnumConstructor;
import compiler.backend.hl.HlType;
import compiler.backend.hl.HlType.HlValueKind;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrInterface;
import compiler.ir.Ir.IrEnum;

/** Persisted association between a semantic name and an append-only index. */
typedef HlNamedIndex = {
	final name:String;
	final index:Int;
}

/** Persisted ordered member indices owned by one named type. */
typedef HlNamedSlots = {
	final name:String;
	final slots:Array<HlNamedIndex>;
}

/** How many entries each table has. */
typedef HlTableLengths = {
	final ints:Int;
	final floats:Int;
	final strings:Int;
	final types:Int;
	final globals:Int;
}

/** Complete persistable state of the HashLink symbol tables. */
typedef HlSymbolState = {
	final ints:Array<Int>;
	final strings:Array<String>;
	final floats:Array<Float>;
	final types:Array<HlTypeDef>;
	final globals:Array<Int>;
	final typeIndices:Array<HlNamedIndex>;
	final globalIndices:Array<HlNamedIndex>;
	final objectIndices:Array<HlNamedIndex>;
	final objectMethodIndices:Array<HlNamedSlots>;
}

/**
 * Interns constants, types, globals, and dispatch slots into stable arrays.
 * Published prefixes are append-only so patches can validate prior contents.
 */
class HlSymbolTable {
	public var ints(default, null):Array<Int> = [];
	public var floats(default, null):Array<Float> = [];
	public var types(default, null):Array<HlTypeDef> = [];

	/** How many strings this table has: the prefix of `stringEntries` it sees (`string`, `stringTable`). */
	public var stringCount(default, null) = 0;

	/** How many globals this table has: the prefix of `globalEntries` it sees (`globalTable`). */
	public var globalCount(default, null) = 0;

	/**
	 * The class ids of the program being lowered (`IrProgram.classIds`, which `HlLower` gives it), which each class's object type
	 * carries; a class without one, -1. A class keeps its id for the session, so a type interned in an earlier build has it too.
	 */
	public var classIds:Map<String, Int> = [];

	/** The strings and the globals only ever grow, so forked tables share them (`HlStringEntries`, `HlGlobalEntries`). */
	var stringEntries = new HlStringEntries([], new SymbolMap());

	var globalEntries = new HlGlobalEntries([], new SymbolMap(), []);

	/** The globals of the tables this one goes on from that nothing names any more (`retireGlobals`, `retireObject`). */
	public final dropped:Array<Int> = [];

	/** How many of `globalEntries.stringConstants` this table has, the literals among its `globalCount` globals. */
	public var stringConstantCount(default, null) = 0;

	var intIndices:Map<Int, Int> = [];
	var floatIndices = new SymbolMap<Int>();
	var typeIndices = new SymbolMap<Int>();

	/**
	 * `typeIndices` by type id (`IrTypeIds`), or -1, so interning a type it already has is an array read. It only learns facts
	 * that hold for every table sharing `typeIndices` (an index never changes once given), so it is shared and copied with
	 * them (`fork`, `writable`), and a server's next build keeps it; `renameTypes` drops it with the keys it rewrites.
	 */
	var typeIndex:Array<Int> = [];
	var objectIndices = new SymbolMap<Int>();
	var objectMethodIndices = new SymbolMap<SymbolMap<Int>>();
	var pendingTypes = new SymbolMap<Bool>();
	/** Counts are needed only while reserved boxed descriptors are still being assembled. */
	final pendingEnumCaseCounts = new SymbolMap<Int>();

	/**
	 * The groups of tables this table shares with a fork (`fork`): a group is copied before its first change, so changing one
	 * table copies only its own. The strings and globals are not among them: forks share those for good, each seeing its own
	 * prefix, and one that is not at their end copies its prefix before it appends (`appendableStrings`).
	 */
	var shared = 0;

	static inline final INTS = 1;
	static inline final FLOATS = 2;
	static inline final TYPES = 4;
	static inline final OBJECTS = 8;
	static inline final ALL = 15;

	/**
	 * Whether the String type names its `length` field, as Haxe's API (`--compat=haxe`) reads it: without the name the runtime
	 * leaves strings uncounted (`internStringObject`).
	 */
	public var countsStringLength:Bool = true;

	public function new() {}

	public function copy():HlSymbolTable {
		var result = new HlSymbolTable();
		result.countsStringLength = countsStringLength;
		result.classIds = classIds;
		for (value in ints)
			result.internInt(value);
		result.stringEntries = stringEntries.prefix(stringCount);
		result.stringCount = stringCount;
		for (value in floats)
			result.internFloat(value);
		for (index in 0...types.length)
			result.types.push(types[index]);
		copyMap(typeIndices, result.typeIndices);
		result.globalEntries = globalEntries.prefix(globalCount, stringConstantCount);
		result.globalCount = globalCount;
		result.stringConstantCount = stringConstantCount;
		copyMap(objectIndices, result.objectIndices);
		copyNestedMap(objectMethodIndices, result.objectMethodIndices);
		return result;
	}

	public function fork():HlSymbolTable {
		var result = new HlSymbolTable();
		result.ints = ints;
		result.floats = floats;
		result.types = types;
		result.stringEntries = stringEntries;
		result.stringCount = stringCount;
		result.globalEntries = globalEntries;
		result.globalCount = globalCount;
		result.stringConstantCount = stringConstantCount;
		result.intIndices = intIndices;
		result.floatIndices = floatIndices;
		result.typeIndices = typeIndices;
		result.typeIndex = typeIndex;
		result.objectIndices = objectIndices;
		result.objectMethodIndices = objectMethodIndices;
		result.classIds = classIds;
		result.countsStringLength = countsStringLength;
		result.pendingTypes = pendingTypes;
		shared = ALL;
		result.shared = ALL;
		return result;
	}

	/**
	 * Makes this table a fork of `other` (see `fork`), dropping what it held: a build that extends the last build's tables
	 * (`HlLoweredTables`) works on them without changing them for the tables that hold them.
	 */
	public function shareFrom(other:HlSymbolTable):Void {
		var forked = other.fork();
		ints = forked.ints;
		floats = forked.floats;
		types = forked.types;
		stringEntries = forked.stringEntries;
		stringCount = forked.stringCount;
		globalEntries = forked.globalEntries;
		globalCount = forked.globalCount;
		stringConstantCount = forked.stringConstantCount;
		intIndices = forked.intIndices;
		floatIndices = forked.floatIndices;
		typeIndices = forked.typeIndices;
		typeIndex = forked.typeIndex;
		objectIndices = forked.objectIndices;
		objectMethodIndices = forked.objectMethodIndices;
		classIds = forked.classIds;
		pendingTypes = forked.pendingTypes;
		pendingEnumCaseCounts.clear();
		shared = ALL;
	}

	public function lengths():HlTableLengths
		return {
			ints: ints.length,
			floats: floats.length,
			strings: stringCount,
			types: types.length,
			globals: globalCount
		};

	public static function sameLengths(left:HlTableLengths, right:HlTableLengths):Bool
		return left.ints == right.ints && left.floats == right.floats && left.strings == right.strings
			&& left.types == right.types && left.globals == right.globals;

	/** Whether two type definitions are the same, with the same indices. */
	public static function sameType(left:HlTypeDef, right:HlTypeDef):Bool
		return switch [left, right] {
			case [Simple(a), Simple(b)]: a == b;
			case [Flavored(a, aValue), Flavored(b, bValue)]: a == b && aValue == bValue;
			case [EnumTag(a, aGlobals), EnumTag(b, bGlobals)]: a == b && sameInts(aGlobals, bGlobals);
			case [Parameterized(a, aParameter), Parameterized(b, bParameter)]: a == b && aParameter == bParameter;
			case [Abstract(a), Abstract(b)]: a == b;
			case [Function(aArguments, a), Function(bArguments, b)] | [Method(aArguments, a), Method(bArguments, b)]:
				a == b && sameInts(aArguments, bArguments);
			case [
				Object(aName, aBase, aGlobal, aFields, aMethods, aBindings, aClass, aInterfaces),
				Object(bName, bBase, bGlobal, bFields, bMethods, bBindings, bClass, bInterfaces)
			]:
				aName == bName && aBase == bBase && aGlobal == bGlobal && aClass == bClass
					&& sameFields(aFields, bFields)
					&& sameMethods(aMethods, bMethods) && sameInts(aBindings, bBindings)
					&& sameInts(aInterfaces, bInterfaces);
			case [
				Structure(aName, aGlobal, aFields, aMethods, aBindings, aInterfaces),
				Structure(bName, bGlobal, bFields, bMethods, bBindings, bInterfaces)
			]:
				aName == bName && aGlobal == bGlobal && sameFields(aFields, bFields) && sameMethods(aMethods, bMethods)
					&& sameInts(aBindings, bBindings) && sameInts(aInterfaces, bInterfaces);
			case [Virtual(aName, aFields), Virtual(bName, bFields)]:
				if (aName != bName || aFields.length != bFields.length) false;
				else {
					var same = true;
					for (index in 0...aFields.length)
						if (aFields[index].name != bFields[index].name || aFields[index].type != bFields[index].type)
							same = false;
					same;
				}
			case [Enum(aName, aGlobal, aConstructors), Enum(bName, bGlobal, bConstructors)]:
				if (aName != bName || aGlobal != bGlobal || aConstructors.length != bConstructors.length) false;
				else {
					var same = true;
					for (index in 0...aConstructors.length)
						if (aConstructors[index].name != bConstructors[index].name
							|| !sameInts(aConstructors[index].params, bConstructors[index].params))
							same = false;
					same;
				}
			default: false;
		};

	/** The table pools floats by their bits: a NaN is never taken for another, nor 0 for -0. */
	public static function sameFloat(left:Float, right:Float):Bool {
		if (Math.isNaN(left) && Math.isNaN(right))
			return haxe.io.FPHelper.doubleToI64(left) == haxe.io.FPHelper.doubleToI64(right);
		return left == right && (left != 0 || 1 / left == 1 / right);
	}

	static function sameInts(left:Array<Int>, right:Array<Int>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	static function sameFields(left:Array<HlObjectField>, right:Array<HlObjectField>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index].name != right[index].name || left[index].type != right[index].type)
				return false;
		return true;
	}

	static function sameMethods(left:Array<HlObjectMethod>, right:Array<HlObjectMethod>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length) {
			var a = left[index], b = right[index];
			if (a.name != b.name || a.functionIndex != b.functionIndex || a.prototype != b.prototype)
				return false;
		}
		return true;
	}

	function ensureWritable():Void
		writable(ALL);

	/** Copies the groups of `groups` this table shares, so changing them leaves the tables it shares them with as they are. */
	function writable(groups:Int):Void {
		var copied = shared & groups;
		if (copied == 0)
			return;
		if (copied & INTS != 0) {
			ints = ints.copy();
			intIndices = [for (key => value in intIndices) key => value];
		}
		if (copied & FLOATS != 0) {
			floats = floats.copy();
			floatIndices = floatIndices.copy();
		}
		if (copied & TYPES != 0) {
			types = types.copy();
			typeIndices = typeIndices.copy();
			typeIndex = typeIndex.copy();
			pendingTypes = pendingTypes.copy();
		}
		if (copied & OBJECTS != 0) {
			objectIndices = objectIndices.copy();
			var objectMethods = new SymbolMap<SymbolMap<Int>>();
			copyNestedMap(objectMethodIndices, objectMethods);
			objectMethodIndices = objectMethods;
		}
		shared &= ~copied;
	}

	/**
	 * Lets this table append strings: a table that does not end where the shared strings end (a fork older than another that
	 * appended) copies its prefix, so the strings past it, which it never had, stay the other's.
	 */
	function appendableStrings():Void
		if (stringCount != stringEntries.values.length)
			stringEntries = stringEntries.prefix(stringCount);

	/** Lets this table append globals, as `appendableStrings` strings. */
	function appendableGlobals():Void
		if (globalCount != globalEntries.types.length)
			globalEntries = globalEntries.prefix(globalCount, stringConstantCount);

	/** String `index`, below `stringCount`. */
	public inline function string(index:Int):String
		return stringEntries.values[index];

	/**
	 * The strings as a module holds them (`HlCode.strings`): this table's, which no later append reaches. Tables with as many
	 * strings have the same ones, so they share it.
	 */
	public function stringTable():Array<String> {
		var entries = stringEntries;
		if (entries.table.length != stringCount)
			entries.table = entries.values.slice(0, stringCount);
		return entries.table;
	}

	/** The type of each global, as `stringTable` gives the strings (`HlCode.globals`). */
	public function globalTable():Array<Int> {
		var entries = globalEntries;
		if (entries.table.length != globalCount)
			entries.table = entries.types.slice(0, globalCount);
		return entries.table;
	}

	/** The index of string `value`, or null when this table does not have it. */
	inline function stringIndex(value:String):Null<Int> {
		var id = SymbolTable.known(value);
		if (!value.isEmpty() && id.isNone())
			return null;
		var index = stringEntries.indices.get(id);
		return index != null && index < stringCount ? index : null;
	}

	/** The index of the global named `name`, or null when this table does not have it. */
	inline function globalIndex(name:String):Null<Int> {
		var id = SymbolTable.known(name);
		if (id.isNone())
			return null;
		var index = globalEntries.indices.get(id);
		return index != null && index < globalCount ? index : null;
	}

	public function exportState():HlSymbolState
		return {
			ints: ints.copy(),
			strings: stringEntries.values.slice(0, stringCount),
			floats: floats.copy(),
			types: types.copy(),
			globals: globalEntries.types.slice(0, globalCount),
			typeIndices: orderedMap(typeIndices),
			globalIndices: orderedGlobalMap(),
			objectIndices: orderedMap(objectIndices),
			objectMethodIndices: orderedNestedMap(objectMethodIndices)
		};

	public static function fromState(state:HlSymbolState):HlSymbolTable {
		var result = new HlSymbolTable();
		for (value in state.ints)
			result.ints.push(value);
		for (index in 0...state.ints.length)
			if (result.intIndices.exists(state.ints[index]))
				throw new InternalError("Duplicate persisted integer symbol");
			else
				result.intIndices.set(state.ints[index], index);
		var strings = result.stringEntries;
		for (value in state.strings)
			strings.values.push(value);
		for (index in 0...state.strings.length) {
			var strId = SymbolTable.intern(state.strings[index]);
			if (strings.indices.exists(strId))
				throw new InternalError("Duplicate persisted string symbol");
			else
				strings.indices.set(strId, index);
		}
		result.stringCount = state.strings.length;
		for (value in state.floats)
			result.floats.push(value);
		for (index in 0...state.floats.length) {
			// The key `internFloat` looks constants up by: a decoded table must find the floats it already holds.
			var key = SymbolTable.intern(floatKey(state.floats[index]));
			if (result.floatIndices.exists(key))
				throw new InternalError("Duplicate persisted float symbol");
			else
				result.floatIndices.set(key, index);
		}
		for (type in state.types)
			result.types.push(type);
		var globals = result.globalEntries;
		for (global in state.globals)
			globals.types.push(global);
		result.globalCount = state.globals.length;
		loadMap(state.typeIndices, result.typeIndices, "type");
		loadMap(state.globalIndices, globals.indices, "global");
		for (constant in collectStringConstants(globals.indices))
			globals.stringConstants.push(constant);
		result.stringConstantCount = globals.stringConstants.length;
		loadMap(state.objectIndices, result.objectIndices, "object");
		loadNestedMap(state.objectMethodIndices, result.objectMethodIndices, "object method");
		return result;
	}

	function orderedGlobalMap():Array<HlNamedIndex> {
		var result:Array<HlNamedIndex> = [
			for (sym => index in globalEntries.indices)
				if (index < globalCount) {name: sym.name(), index: index}
		];
		result.sort((a, b) -> Reflect.compare(a.name, b.name));
		return result;
	}

	static function orderedMap(values:SymbolMap<Int>):Array<HlNamedIndex> {
		var result:Array<HlNamedIndex> = [for (sym => index in values) {
			name: sym.name(), index: index
		}];
		result.sort((a, b) -> Reflect.compare(a.name, b.name));
		return result;
	}

	static function orderedNestedMap(values:SymbolMap<SymbolMap<Int>>):Array<HlNamedSlots> {
		var result:Array<HlNamedSlots> = [for (sym => slots in values) {
			name: sym.name(), slots: orderedMap(slots)
		}];
		result.sort((a, b) -> Reflect.compare(a.name, b.name));
		return result;
	}

	static function loadMap(entries:Array<HlNamedIndex>, target:SymbolMap<Int>, kind:String):Void
		for (entry in entries) {
			var id = SymbolTable.intern(entry.name);
			if (entry.name.isEmpty() || entry.index < 0 || target.exists(id))
				throw new InternalError('Invalid persisted $kind index');
			target.set(id, entry.index);
		}

	static function loadNestedMap(entries:Array<HlNamedSlots>, target:SymbolMap<SymbolMap<Int>>, kind:String):Void
		for (entry in entries) {
			var id = SymbolTable.intern(entry.name);
			if (entry.name.isEmpty() || target.exists(id))
				throw new InternalError('Invalid persisted $kind owner');
			var slots = new SymbolMap<Int>();
			loadMap(entry.slots, slots, kind);
			target.set(id, slots);
		}

	static function copyMap(source:SymbolMap<Int>, target:SymbolMap<Int>):Void
		for (key => value in source)
			target.set(key, value);

	static function copyNestedMap(source:SymbolMap<SymbolMap<Int>>, target:SymbolMap<SymbolMap<Int>>):Void
		for (name => values in source) {
			var copied = new SymbolMap<Int>();
			copyMap(values, copied);
			target.set(name, copied);
		}

	public function internInt(value:Int):Int {
		var existing = intIndices.get(value);
		if (existing != null)
			return existing;
		writable(INTS);
		var index = ints.length;
		ints.push(value);
		intIndices.set(value, index);
		return index;
	}

	public function internString(value:String):Int {
		var known = stringIndex(value);
		if (known != null)
			return known;
		appendableStrings();
		var index = stringCount;
		stringEntries.values.push(value);
		stringEntries.indices.set(SymbolTable.intern(value), index);
		stringCount = index + 1;
		return index;
	}

	/**
	 * Floats are pooled by their exact IEEE-754 bits. `Std.string` is not a round-trip
	 * representation on every host (HashLink prints 0.49999999999999994 as "0.5"), so a
	 * string key merged distinct constants when the compiler itself ran on HashLink.
	 */
	public function internFloat(value:Float):Int {
		var key = SymbolTable.intern(floatKey(value));
		var existing = floatIndices.get(key);
		if (existing != null)
			return existing;
		writable(FLOATS);
		var index = floats.length;
		floats.push(value);
		floatIndices.set(key, index);
		return index;
	}

	/** Read-only lookups for parallel lowering workers; none of these mutate the table. */
	public inline function findInt(value:Int):Null<Int>
		return intIndices.get(value);

	public inline function findFloatKey(key:String):Null<Int> {
		var id = SymbolTable.known(key);
		return id.isNone() ? null : floatIndices.get(id);
	}

	public inline function findString(value:String):Null<Int>
		return stringIndex(value);

	public inline function findGlobal(name:String):Null<Int>
		return globalIndex(name);

	public inline function findTypeKey(key:String):Null<Int> {
		var id = SymbolTable.known(key);
		return id.isNone() ? null : typeIndices.get(id);
	}

	public inline function findTypeIdCached(id:Int):Int
		return id < typeIndex.length ? typeIndex[id] : -1;

	/** Populates `typeIndex` for types already in `typeIndices` (primitives, objects, enums) so parallel workers hit it directly. */
	public function warmTypeIndex(objects:Array<IrObject>, enums:Array<IrEnum>):Void {
		for (id in 0...17) {
			var known = id < typeIndex.length ? typeIndex[id] : -1;
			if (known < 0) {
				var keyId = SymbolTable.known(typeKey(IrTypeIds.type(id)));
				var found = keyId.isNone() ? null : typeIndices.get(keyId);
				if (found != null) {
					while (typeIndex.length <= id)
						typeIndex.push(-1);
					typeIndex[id] = found;
				}
			}
		}
		for (object in objects) {
			var keyId = SymbolTable.known('obj:${object.name}');
			var found = keyId.isNone() ? null : typeIndices.get(keyId);
			if (found != null) {
				var id = IrTypeIds.id(IrType.Obj(SymbolTable.intern(object.name)));
				while (typeIndex.length <= id)
					typeIndex.push(-1);
				typeIndex[id] = found;
			}
		}
		for (enumDecl in enums) {
			var keyId = SymbolTable.known('enum:${enumDecl.name}');
			var found = keyId.isNone() ? null : typeIndices.get(keyId);
			if (found != null) {
				var id = IrTypeIds.id(IrType.Enum(SymbolTable.intern(enumDecl.name)));
				while (typeIndex.length <= id)
					typeIndex.push(-1);
				typeIndex[id] = found;
			}
		}
	}

	public static inline function runtimeHeaderKey(kind:HlRuntimeHeader):String
		return RUNTIME_HEADER_PREFIX + Std.string(kind);

	public static function floatKey(value:Float):String {
		var bits = haxe.io.FPHelper.doubleToI64(value);
		return bits.low + ":" + bits.high;
	}

	public static inline final STRING_BYTES_FIELD = 0;
	public static inline final STRING_LENGTH_FIELD = 1;

	/** The field of a String, and of `StringHeader`, that keeps its hash (`__string_hash`), 0 until computed. */
	public static inline final STRING_HASH_FIELD = 2;

	/** The field of a String, and of `StringHeader`, that keeps its UTF-8 byte length (ASCII iff `byte_length == length`). */
	public static inline final STRING_BYTE_LENGTH_FIELD = 3;

	/** Compiler-only references used to access runtime headers with pointer-size-aware HashLink instructions. */
	public function internReference(type:IrType):Int
		return internReferenceId(IrTypeIds.id(type));

	/** `internReference` of the type with id `id`; `key` is its `typeKey` when the caller has it already (`HlRequestAnswers`). */
	public function internReferenceId(id:Int, ?key:String):Int {
		var reference = SymbolTable.intern("ref:" + (key ?? typeKey(IrTypeIds.type(id))));
		var existing = typeIndices.get(reference);
		if (existing != null)
			return existing;
		writable(TYPES);
		var parameter = internTypeId(id), index = types.length;
		types.push(HlTypeDef.Parameterized(HlType.Ref, parameter));
		typeIndices.set(reference, index);
		return index;
	}

	/** Release-only tags with no boxed use have exactly the ordinary I32 runtime type. */
	public function internScalarEnumTag(name:String):Void {
		var key = SymbolTable.intern(typeKey(EnumTag(SymbolTable.intern(name))));
		if (typeIndices.exists(key)) return;
		writable(TYPES);
		typeIndices.set(key, internType(I32));
	}

	/** Whether the enum `name` has a tag type of its own, whose definition names every constant of the enum. */
	public function hasEnumTag(name:String):Bool {
		var key = SymbolTable.known(typeKey(EnumTag(SymbolTable.intern(name))));
		return !key.isNone() && typeIndices.exists(key);
	}

	public function internType(type:IrType):Int
		return internTypeId(IrTypeIds.id(type));

	/** `internType` of the type with id `id`; `key` is its `typeKey` when the caller has it already (`HlRequestAnswers`). */
	public function internTypeId(id:Int, ?key:String):Int {
		var known = id < typeIndex.length ? typeIndex[id] : -1;
		if (known >= 0)
			return known;
		var type = IrTypeIds.type(id), index = internTypeByKey(type, key ?? typeKey(type));
		while (typeIndex.length <= id)
			typeIndex.push(-1);
		typeIndex[id] = index;
		return index;
	}

	function internTypeByKey(type:IrType, key:String):Int {
		var keyId = SymbolTable.intern(key);
		var existing = typeIndices.get(keyId);
		if (existing != null)
			return existing;
		writable(TYPES);
		switch type {
			case EnumTag(nameSym):
				var name = nameSym.name();
				var boxedKey = SymbolTable.known('enum:$name');
				var boxed = boxedKey.isNone() ? null : typeIndices.get(boxedKey);
				if (boxed == null)
					throw new InternalError('Enum tag "$name" must be registered before use');
				var caseCount:Int = switch types[boxed] {
					case HlTypeDef.Enum(_, _, constructors): constructors.length;
					default:
						var pendingCount = nameSym.isNone() ? null : pendingEnumCaseCounts.get(nameSym);
						if (pendingCount == null)
							throw new InternalError('Missing enum tag declaration "$name"');
						var count:Int = pendingCount;
						count;
				};
				var cacheGlobals = [for (i in 0...caseCount) internEnumConstant(name, i)];
				var index = types.length;
				types.push(HlTypeDef.EnumTag(boxed, cacheGlobals));
				typeIndices.set(keyId, index);
				return index;
			case Function(arguments, result):
				return internFunctionByKey(arguments, result, keyId);
			case Enum(nameSym):
				throw new InternalError('Enum type "${nameSym.name()}" must be registered before use');
			case Virtual(_), Structure(_), SharedRef:
				// An interface or structure value is its object (docs/design/INTERFACE_VALUES.md, STRUCTURE_VALUES.md), and a
				// shared reference the reference itself; the interface's own type is what type tests name (`interfaceType`).
				var dynamicIndex = internType(Dyn);
				typeIndices.set(keyId, dynamicIndex);
				return dynamicIndex;
			case Nullable(element):
				// Nullable value objects retain their payload type in IR, but still use the previous Dyn ABI.
				// HashLink's HNULL describes primitive boxes, not an inline nullable HSTRUCT.
				switch element {
					case Obj(_) | Virtual(_) | Structure(_):
						var dynamicIndex = internType(Dyn);
						typeIndices.set(keyId, dynamicIndex);
						return dynamicIndex;
					default:
				}
				// HashLink's own Null<T>: the same boxed representation as a dynamic value, with the primitive recorded.
				var parameter = internType(element);
				var nullIndex = types.length;
				types.push(HlTypeDef.Parameterized(HlType.Null, parameter));
				typeIndices.set(keyId, nullIndex);
				return nullIndex;
			default:
		}
		switch type {
			case Bytes:
				return internStringObject(keyId);
			default:
		}
		var index = types.length;
		if (typeKey(type).startsWith("obj:"))
			throw new InternalError('Object type "${key.removePrefix("obj:")}" must be registered before use');
		types.push(switch type {
			case ManagedBytes: HlTypeDef.Abstract(internString("hx_bytes"));
			case RawPtr: HlTypeDef.Simple(HlType.Bytes);
			case Abstract(_) if (compiler.ir.passes.scalars.IrHlFrameStorage.isArea(type))
				: HlTypeDef.Simple(HlType.Bytes);
			case Abstract(nameSym): HlTypeDef.Abstract(internString(nameSym.name()));
			case Iterator(_): HlTypeDef.Abstract(internString("hx_iterator"));
			default: HlTypeDef.Simple(switch type {
					case Void: HlType.Void;
					case I32: HlType.I32;
					case EnumTag(_): throw new InternalError("Enum tag must be interned with its descriptor");
					case I64: HlType.I64;
					case Bool: HlType.Bool;
					case F32: HlType.F32;
					case F64: HlType.F64;
					case Bytes: throw new InternalError('String type must be interned as an object');
					case I8, U8, I16, U16, U32,
						U64: throw new InternalError('An integer storage type is only an array element');
					case RawPtr: HlType.Bytes;
					case ManagedBytes: throw new InternalError('Managed byte type must be handled by the outer type switch');
					case Dyn, SharedRef: HlType.Dyn;
					case Nullable(_): throw new InternalError('Nullable type must be handled by the outer type switch');
					case TypeRef: HlType.Type;
					case Array(_): HlType.Array;
					case Iterator(_): throw new InternalError('Iterator type must be handled by the outer type switch');
					case Obj(nameSym): throw new InternalError('Object type "${nameSym.name()}" must be registered before use');
					case Abstract(nameSym): throw new InternalError('Abstract type "${nameSym.name()}" must be handled by the outer type switch');
					case Virtual(nameSym),
						Structure(nameSym): throw new InternalError('View type "${nameSym.name()}" must be registered before use');
					case Function(_, _): throw new InternalError('Function type must be interned with internFunction');
					case Enum(nameSym): throw new InternalError('Enum type "${nameSym.name()}" must be registered before use');
				});
		});
		typeIndices.set(keyId, index);
		return index;
	}

	/**
	 * HashLink's String layout, `_STRING` in native signatures: NUL-terminated UTF-8 data, its length in UTF-16 code units,
	 * the cached hash string maps keep once computed (0 until then), and its UTF-8 byte length (ASCII iff `byte_length == length`).
	 * The hash and byte_length fields have no name, so reflection and dynamic access do not see them, as in a stock String.
	 * The length is Haxe's API: without it (`countsStringLength`) its field has no name either, and the runtime makes
	 * strings without counting it, -1 until something asks (ADR 0012). Natives recognize the type by name and shape.
	 */
	function classId(name:String):Int {
		var id = classIds.get(name);
		return id == null ? -1 : id;
	}

	/** Gives the String type the class id the program has for it (`classIds`); returns its index when it had another, else -1. */
	public function renumberString():Int {
		var key = SymbolTable.known(typeKey(Bytes)), index = key.isNone() ? null : typeIndices.get(key);
		if (index != null)
			switch types[index] {
				case Object(name, base, global, fields, methods, bindings, id, interfaces) if (id != classId("String")):
					writable(TYPES);
					types[index] = Object(name, base, global, fields, methods, bindings, classId("String"), interfaces);
					return index;
				default:
			}
		return -1;
	}

	function internStringObject(keyId:SymbolId):Int {
		var fields:Array<HlObjectField> = [
			{name: internString("bytes"), type: internType(RawPtr)},
			{name: internString(countsStringLength ? "length" : ""), type: internType(I32)},
			{name: internString(""), type: internType(I32)},
			{name: internString(""), type: internType(I32)}
		],
			index = types.length;
		types.push(HlTypeDef.Object(internString("String"), -1, 0, fields, [], [], classId("String"), []));
		typeIndices.set(keyId, index);
		return index;
	}

	/**
	 * An object type laid out like the runtime header `kind`, so a fast path reads and writes its fields with one field access each
	 * instead of addressing them as slots. No value ever has this type; a register is cast to it.
	 */
	public function internRuntimeHeader(kind:HlRuntimeHeader):Int {
		var key = RUNTIME_HEADER_PREFIX + Std.string(kind);
		var keyId = SymbolTable.intern(key);
		var existing = typeIndices.get(keyId);
		if (existing != null)
			return existing;
		writable(TYPES);
		var fields:Array<HlObjectField> = switch kind {
			case BytesHeader: [
				{name: internString("data"), type: internType(RawPtr)},
				{name: internString("length"), type: internType(I32)}
			];
			case ArrayHeader: [
				{name: internString("elementType"), type: internType(RawPtr)},
				{name: internString("size"), type: internType(I32)},
				{name: internString("capacity"), type: internType(I32)}
			];
			case StringHeader: [
				{name: internString("bytes"), type: internType(RawPtr)},
				{name: internString("length"), type: internType(I32)},
				{name: internString("hash"), type: internType(I32)},
				{name: internString("byte_length"), type: internType(I32)}
			];
		},
			index = types.length;
		types.push(HlTypeDef.Object(internString(key), -1, 0, fields, [], [], -1, []));
		typeIndices.set(keyId, index);
		return index;
	}

	/** Length in UTF-16 code units and UTF-8 bytes in one pass. */
	public static function stringLengths(value:String):{utf16:Int, utf8:Int} {
		var bytes = value.utf8Bytes(), utf16 = 0;
		for (index in 0...bytes.length) {
			var byte = bytes.get(index);
			if ((byte & 0xC0) != 0x80)
				utf16 += byte >= 0xF0 ? 2 : 1;
		}
		return {utf16: utf16, utf8: bytes.length};
	}

	/** Length in UTF-16 code units, independent of the host's own String encoding. */
	public static function utf16Length(value:String):Int {
		var bytes = haxe.io.Bytes.ofString(value), length = 0;
		for (index in 0...bytes.length) {
			var byte = bytes.get(index);
			if ((byte & 0xC0) != 0x80)
				length += byte >= 0xF0 ? 2 : 1;
		}
		return length;
	}

	/** Length in UTF-8 bytes, independent of the host's own String encoding. */
	public static function utf8ByteLength(value:String):Int
		return haxe.io.Bytes.ofString(value).length;

	public function internEnum(enumDecl:IrEnum):Int {
		var key = SymbolTable.intern('enum:${enumDecl.name}');
		var nameId = SymbolTable.intern(enumDecl.name);
		var existing = typeIndices.get(key);
		if (existing != null && !pendingTypes.exists(key)) {
			pendingEnumCaseCounts.remove(nameId);
			return existing;
		}
		ensureWritable();
		var constructors:Array<HlEnumConstructor> = [for (constructor in enumDecl.cases)
			{
				name: internString(constructor.name),
				params: [for (param in constructor.params) internDeclaredType(param, true)]
			}];
		var index:Int = existing ?? types.length;
		if (pendingTypes.exists(key)) {
			types[index] = Enum(internString(enumDecl.name), 0, constructors);
			pendingTypes.remove(key);
		} else {
			types.push(Enum(internString(enumDecl.name), 0, constructors));
			typeIndices.set(key, index);
		}
		pendingEnumCaseCounts.remove(nameId);
		return index;
	}

	/**
	 * The type of interface `interfaceDecl`: a HashLink virtual with no fields, which only names the interface. An interface value is its
	 * object (docs/design/INTERFACE_VALUES.md) and its calls go through dispatch entries, so the type is what type tests and the
	 * classes' `implements` lists name; its identity digests the interface's contract, so a live patch that changes the contract
	 * makes another type. Its bases are interned first (`HlLower`).
	 */
	public function internInterface(interfaceDecl:IrInterface):Int {
		var name = interfaceDecl.name, key = SymbolTable.intern('virt:$name');
		var existing = typeIndices.get(key);
		if (existing != null && !pendingTypes.exists(key))
			return existing;
		ensureWritable();
		var contract = [name];
		for (base in interfaceDecl.bases) {
			var baseIndex = interfaceType(base);
			switch types[baseIndex] {
				case Virtual(baseIdentity, _): contract.push(string(baseIdentity));
				default: throw new InternalError('Base interface "$base" has no virtual identity');
			}
		}
		for (method in interfaceDecl.methods)
			contract.push(method.name + ":" + IrTypeIdentity.listText(method.arguments) + "->"
				+ IrTypeIdentity.text(method.result));
		var identity = internString(name + "#" + compiler.core.TextDigest.sha256(contract.join("\n")));
		var index:Int = existing ?? types.length;
		if (pendingTypes.exists(key)) {
			types[index] = Virtual(identity, []);
			pendingTypes.remove(key);
		} else {
			types.push(Virtual(identity, []));
			typeIndices.set(key, index);
		}
		return index;
	}

	/**
	 * `reserve` unnamed Dynamic fields go after the object's own fields: room a live patch can give fields added later, in instances
	 * that already exist (see `assignReservedField`). `interfaces`: those the class implements that its base does not, which its type
	 * lists for a reflective type test (`HlTypeDef.Object`).
	 */
	public function internObject(object:IrObject, functionIndices:Map<String, Int>, ?valueObjects:SymbolMap<Bool>,
			?interfaces:Array<String>,
			reserve:Int = 0, ?typedEntries:Array<compiler.ir.Ir.IrObjectMethod>):Int {
		var objectId = SymbolTable.intern(object.name);
		var existingObject = objectIndices.get(objectId);
		if (existingObject != null)
			return existingObject;
		ensureWritable();
		var fields:Array<HlObjectField> = [for (field in object.fields)
			{
				name: internString(field.name),
				type: internObjectFieldType(field.type, valueObjects,
					compiler.ir.IrFieldStorage.scalar(field.type, field.nativeLayout))
			}];
		var implemented:Array<Int> = [];
		if (interfaces != null)
			for (name in interfaces) {
				var virtKey = SymbolTable.known('virt:$name');
				var virtualType = virtKey.isNone() ? null : typeIndices.get(virtKey);
				if (virtualType == null)
					throw new InternalError('Interface "$name" must be registered before "${object.name}"');
				implemented.push(virtualType);
			}
		if (reserve > 0 && !object.isValue) {
			var reserved = internType(IrType.Dyn), unnamed = internString("");
			for (_ in 0...reserve)
				fields.push({name: unnamed, type: reserved});
		}
		var key = SymbolTable.intern('obj:${object.name}'),
			index:Int = typeIndices.get(key) ?? types.length,
			held = index < types.length ? valueGlobal(types[index]) : 0,
			global = held > 0 ? held : globalCount + 1;
		var base = -1, slots = new SymbolMap<Int>(), nextSlot = 0;
		if (object.base != null) {
			var baseName = Std.string(object.base);
			var baseKey = SymbolTable.known('obj:$baseName');
			var baseIndex = baseKey.isNone() ? null : typeIndices.get(baseKey);
			if (baseIndex == null)
				throw new InternalError('Object base "$baseName" must be registered before "${object.name}"');
			base = baseIndex;
			var baseId = SymbolTable.known(baseName);
			var baseMethods = baseId.isNone() ? null : objectMethodIndices.get(baseId);
			if (baseMethods != null)
				for (name => slot in baseMethods) {
					slots.set(name, slot);
					if (slot >= nextSlot)
						nextSlot = slot + 1;
				}
		}
		var methods:Array<HlObjectMethod> = [];
		for (method in object.methods) {
			var methodId = SymbolTable.intern(method.name);
			var existingSlot = slots.get(methodId);
			var slot:Int;
			if (existingSlot != null)
				slot = existingSlot;
			else {
				slot = nextSlot++;
				slots.set(methodId, slot);
			}
			var functionIndex = functionIndices.get(method.functionName.name);
			if (functionIndex == null)
				throw new InternalError('Unknown object method function "${method.functionName}"');
			var fnIndex:Int = functionIndex;
			methods.push({name: internString(method.name), functionIndex: fnIndex, prototype: slot});
		}
		if (typedEntries != null) for (entry in typedEntries) {
			var typedIndex = functionIndices.get(entry.functionName.name);
			if (typedIndex == null) throw new InternalError('Unknown typed method entry "${entry.functionName}"');
			var nonNullTypedIndex:Int = typedIndex;
			methods.push({
				name: internString(entry.name),
				functionIndex: nonNullTypedIndex,
				prototype: compiler.backend.hl.HlCode.TYPED_METHOD_PROTOTYPE
			});
		}

		var definition:HlTypeDef = object.isValue ? Structure(internString(object.name), global, fields, methods,
			[], implemented) : Object(internString(object.name), base, global, fields, methods, [],
			classId(object.name),
			implemented);
		if (pendingTypes.exists(key)) {
			types[index] = definition;
			pendingTypes.remove(key);
		} else {
			types.push(definition);
			typeIndices.set(key, index);
		}
		objectIndices.set(objectId, index);
		objectMethodIndices.set(objectId, slots);
		if (held == 0)
			appendGlobal(index);
		return index;
	}

	/** The global holding the value of the class or struct `definition` is of, counted from 1, or 0. */
	static function valueGlobal(definition:HlTypeDef):Int
		return switch definition {
			case Object(_, _, global, _, _, _, _, _) | Structure(_, global, _, _, _, _): global;
			default: 0;
		};

	/** Lets the object `name` be defined again (`internObject`), at the index it has and with the global of its value. */
	public function reopenObject(name:String):Void {
		var id = SymbolTable.known(name), key = SymbolTable.known('obj:$name');
		if (id.isNone() || key.isNone() || !objectIndices.exists(id))
			return;
		writable(TYPES | OBJECTS);
		objectIndices.remove(id);
		objectMethodIndices.remove(id);
		pendingTypes.set(key, true);
	}

	/**
	 * Takes away the definition of the object `name`, which the program has no more: its index is as reserved (`reserveObject`)
	 * until the program has the object again, and nothing names the global its value had.
	 */
	public function retireObject(name:String):Void {
		var definition = objectDefinition(name);
		if (definition == null)
			return;
		reopenObject(name);
		types[definition.index] = HlTypeDef.Simple(HlType.Void);
		var value = valueGlobal(definition.definition);
		if (value > 0)
			dropped.push(value - 1);
	}

	/**
	 * Gives types new names as `rewrite` says (see `compiler.abi.LambdaAlignment`): the keys of objects, and of the types made
	 * from them (`fun(obj:...)`, `null:obj:...`), move to the new names and keep their indices. A name the rewrite frees is
	 * interned afresh when a build uses it.
	 *
	 * The definitions keep the names they were published with, on purpose. This table mirrors the types the running module
	 * holds, and every patch carries a hash of the published type prefix, names included, which the module checks
	 * (`hash_type_prefix` in hlpatch.c: "Patch symbol prefix hash does not match module"); a patch cannot rename a loaded
	 * type either, it only appends. So a renamed object's definition still carries its old name, and once a build interns
	 * the freed name afresh, a module written from this table has two types with that name. Nothing resolves these types by
	 * name: HashLink addresses types by index, the program never looks a closure environment up by its name, and a reload
	 * discards the table (`HlModuleAssembler.discardPublishedSymbols`), so the stale names only show in tools that print
	 * type names.
	 */
	public function renameTypes(rewrite:NameRewrite):Array<{from:String, to:String}> {
		if (rewrite.isEmpty())
			return [];
		var renamed:Array<{from:String, to:String}> = [];
		for (sym => index in objectIndices) {
			var name = sym.name();
			var next = rewrite.apply(name);
			if (next == name)
				continue;
			renamed.push({from: name, to: next});
			// A module of sections keys an object's class value by the object's key (`HlSectionWriter.globalKey`).
			switch types[index] {
				case Object(_, _, global, _, _, _, _, _) | Structure(_, global, _, _, _, _) if (global > 0):
					renamed.push({from: CLASS_VALUE + name, to: CLASS_VALUE + next});
				default:
			}
		}
		renamed.sort((left, right) -> Reflect.compare(left.from, right.from));
		ensureWritable();
		var nextTypeIndices = new SymbolMap<Int>();
		for (key => index in typeIndices)
			nextTypeIndices.set(SymbolTable.intern(rewrite.apply(key.name())), index);
		typeIndices = nextTypeIndices;
		typeIndex = [];
		var nextObjectIndices = new SymbolMap<Int>();
		for (sym => index in objectIndices)
			nextObjectIndices.set(SymbolTable.intern(rewrite.apply(sym.name())), index);
		objectIndices = nextObjectIndices;
		var methods = new SymbolMap<SymbolMap<Int>>();
		for (sym => slots in objectMethodIndices)
			methods.set(SymbolTable.intern(rewrite.apply(sym.name())), slots);
		objectMethodIndices = methods;
		var pending = new SymbolMap<Bool>();
		for (key => value in pendingTypes)
			pending.set(SymbolTable.intern(rewrite.apply(key.name())), value);
		pendingTypes = pending;
		return renamed;
	}

	/** The key prefix of an object's class value global in a module of sections (`HlSectionWriter.globalKey`). */
	public static inline final CLASS_VALUE = "$class:";

	/**
	 * The objects a rename (`renameTypes`) gave names other than the ones their definitions keep, by type index: a module of
	 * sections keys them by the name they have now, so the name the rename freed can key the type a build interns afresh.
	 */
	public function renamedTypeKeys():Map<Int, String> {
		var keys:Map<Int, String> = [];
		for (sym => index in objectIndices) {
			var name = sym.name();
			switch types[index] {
				case Object(defined, _, _, _, _, _, _, _) | Structure(defined, _, _, _, _,
					_) if (string(defined) != name):
					keys.set(index, name);
				default:
			}
		}
		return keys;
	}

	/** The published definition of object `name`, or null when no published type has that name. */
	public function objectDefinition(name:String):Null<{index:Int, definition:HlTypeDef}> {
		var id = SymbolTable.known(name);
		if (id.isNone())
			return null;
		var index = objectIndices.get(id);
		return index == null ? null : {index: index, definition: types[index]};
	}

	/** Slot indices of the methods `name` dispatches through its prototype, its own and inherited, or null for an unknown object. */
	public function objectMethodSlots(name:String):Null<SymbolMap<Int>> {
		var id = SymbolTable.known(name);
		return id.isNone() ? null : objectMethodIndices.get(id);
	}

	/** Whether `field` is a reserved slot no field has taken yet. */
	public function isReservedField(field:HlObjectField):Bool
		return string(field.name) == "" && switch types[field.type] {
			case Simple(kind): kind == HlType.Dyn;
			default: false;
		};

	/**
	 * Gives field `fieldName` of type `fieldType` the first free reserved slot among object `objectName`'s own fields,
	 * returning its index there, or -1 when every slot is taken. The definition is replaced, never changed in place:
	 * forked tables share definitions.
	 */
	public function assignReservedField(objectName:String, fieldName:String, fieldType:Int):Int {
		var found = objectDefinition(objectName);
		if (found == null)
			return -1;
		switch found.definition {
			case Object(name, base, global, fields, methods, bindings, classId, interfaces):
				for (index in 0...fields.length)
					if (isReservedField(fields[index])) {
						ensureWritable();
						var next = fields.copy();
						next[index] = {name: internString(fieldName), type: fieldType};
						types[found.index] = Object(name, base, global, next, methods, bindings, classId, interfaces);
						return index;
					}
			default:
		}
		return -1;
	}

	/**
	 * HashLink's index of field `fieldName` declared by object `objectName`: the fields of its bases come first. Null when
	 * the object's published type has no field of that name.
	 */
	public function objectFieldIndex(objectName:String, fieldName:String):Null<Int> {
		var found = objectDefinition(objectName);
		if (found == null)
			return null;
		var fields:Array<HlObjectField> = [];
		switch found.definition {
			case Object(_, _, _, own, _, _, _, _):
				fields = own;
			case Structure(_, _, own, _, _, _):
				fields = own;
			default:
		}
		for (index in 0...fields.length)
			if (string(fields[index].name) == fieldName)
				return inheritedFieldCount(found.definition) + index;
		return null;
	}

	function inheritedFieldCount(definition:HlTypeDef):Int
		return switch definition {
			case Object(_, base, _, _, _, _, _, _) if (base >= 0): totalFieldCount(types[base]);
			default: 0;
		};

	function totalFieldCount(definition:HlTypeDef):Int
		return switch definition {
			case Object(_, _, _, fields, _, _, _, _): inheritedFieldCount(definition) + fields.length;
			case Structure(_, _, fields, _, _, _): fields.length;
			default: 0;
		};

	public function internObjectFieldType(type:IrType, valueObjects:Null<SymbolMap<Bool>>,
			nativeLayout:Null<compiler.ir.Ir.IrScalarStorage>):Int {
		return switch type {
			case Obj(objId) if (valueObjects != null && !objId.isNone() && valueObjects.exists(objId)):
				var parameter = internType(type), key = SymbolTable.intern('packed:obj:${objId.name()}');
				var existing = typeIndices.get(key);
				if (existing != null) existing;
				else {
					writable(TYPES);
					var index = types.length;
					types.push(Parameterized(HlType.Packed, parameter));
					typeIndices.set(key, index);
					index;
				}
			default:
				var held = IrTypeTools.valueType(type);
				internNarrowStorage(held, nativeLayout) ?? internType(held);
		};
	}

	/**
	 * The HashLink type of a slot that holds `type` and stores it as `nativeLayout`, when that differs from `type`'s own: a
	 * narrower width, or a value kind its bits do not say. Every declared slot maps through it: a field by its declared width
	 * or C layout, a result and an enum payload by their width types (`internDeclaredType`).
	 */
	public function internNarrowStorage(type:IrType,
			nativeLayout:Null<compiler.ir.Ir.IrScalarStorage>):Null<Int> {
		var code = narrowStorageCode(type, nativeLayout);
		return code < 0 ? null : internNarrowStorageCode(code);
	}

	/** Compact code (0..6) for a narrow storage type, or -1 when `nativeLayout` needs no narrow storage type. */
	public static function narrowStorageCode(type:IrType,
			nativeLayout:Null<compiler.ir.Ir.IrScalarStorage>):Int {
		if (nativeLayout == null)
			return -1;
		// A signed byte or short, or an unsigned 32- or 64-bit value, is flavored so reflection reads the value its bits hold.
		return switch type {
			case I32 if (nativeLayout.size == 1 && nativeLayout.signed): 0;
			case I32 if (nativeLayout.size == 1): 1;
			case I32 if (nativeLayout.size == 2 && nativeLayout.signed): 2;
			case I32 if (nativeLayout.size == 2): 3;
			case I32 | I64 if (nativeLayout.size == 4 && !nativeLayout.signed): 4;
			case I64 if (nativeLayout.size == 4): 5;
			case I64 if (nativeLayout.size == 8 && !nativeLayout.signed): 6;
			default: -1;
		};
	}

	/** The `typeIndices` key for a `narrowStorageCode` (0..6). */
	public static function narrowStorageKeyOf(code:Int):String
		return switch code {
			case 0: "native-storage:i8";
			case 1: "native-storage:ui8";
			case 2: "native-storage:i16";
			case 3: "native-storage:ui16";
			case 4: "native-storage:u32";
			case 5: "native-storage:i32";
			default: "native-storage:u64";
		};

	/** Interns the narrow storage type for `code` (0..6, from `narrowStorageCode`). */
	public function internNarrowStorageCode(code:Int):Int
		return switch code {
			case 0: internStorageType("i8", HlTypeDef.Flavored(HlType.Ui8, HlValueKind.Signed));
			case 1: internStorageType("ui8", HlTypeDef.Simple(HlType.Ui8));
			case 2: internStorageType("i16", HlTypeDef.Flavored(HlType.Ui16, HlValueKind.Signed));
			case 3: internStorageType("ui16", HlTypeDef.Simple(HlType.Ui16));
			case 4: internStorageType("u32", HlTypeDef.Flavored(HlType.I32, HlValueKind.Unsigned));
			case 5: internStorageType("i32", HlTypeDef.Simple(HlType.I32));
			default: internStorageType("u64", HlTypeDef.Flavored(HlType.I64, HlValueKind.Unsigned));
		};

	/**
	 * The type of a function's result or, `registerWide`, an enum payload declared as `declared`. A result is declared at its
	 * width, so a dynamic call or a closure called through `Dynamic` boxes it at its width (ADR 0024 decision 5); the function
	 * returns its compute register, and a call stores the result by its destination's type. The runtime stores a payload at
	 * its register's size, so only the value kind of a `UInt32` or `UInt64` one is named, for reflection to box its bits as
	 * the value they hold.
	 */
	function internDeclaredType(declared:IrType, registerWide:Bool):Int {
		var held = IrTypeTools.valueType(declared), storage = compiler.ir.IrFieldStorage.ofType(declared);
		if (registerWide && storage != null && storage.size < (held.match(I64) ? 8 : 4))
			storage = null;
		return internNarrowStorage(held, storage) ?? internType(held);
	}

	function internStorageType(key:String, type:HlTypeDef):Int {
		var typeKey = SymbolTable.intern('native-storage:$key');
		var existing = typeIndices.get(typeKey);
		if (existing != null)
			return existing;
		writable(TYPES);
		var index = types.length;
		types.push(type);
		typeIndices.set(typeKey, index);
		return index;
	}

	public function hasType(key:String):Bool {
		var id = SymbolTable.known(key);
		return !id.isNone() && typeIndices.exists(id);
	}

	/** Whether interface `name`'s type is interned (`internInterface`). */
	public function hasInterface(name:String):Bool {
		var key = SymbolTable.known('virt:$name');
		return !key.isNone() && typeIndices.exists(key) && !pendingTypes.exists(key);
	}

	public function hasObjectMethods(name:String):Bool {
		var id = SymbolTable.known(name);
		return !id.isNone() && objectMethodIndices.exists(id);
	}

	public function reserveEnum(declaration:IrEnum):Int {
		pendingEnumCaseCounts.set(SymbolTable.intern(declaration.name), declaration.cases.length);
		return reserveType('enum:${declaration.name}');
	}

	public function reserveInterface(name:String):Int
		return reserveType('virt:$name');

	/**
	 * The type of the interface `name` (`internInterface`): what a type test of it names and what a class's type lists when it implements
	 * it. A value of the interface is not of this type: it is its object, a Dyn.
	 */
	public function interfaceType(name:String):Int {
		var key = SymbolTable.known('virt:$name');
		var index = key.isNone() ? null : typeIndices.get(key);
		if (index == null)
			throw new InternalError('Interface "$name" must be registered before use');
		return index;
	}

	public function reserveObject(name:String):Int
		return reserveType('obj:$name');

	function reserveType(key:String):Int {
		var keyId = SymbolTable.intern(key);
		var existing = typeIndices.get(keyId);
		if (existing != null)
			return existing;
		writable(TYPES);
		var index = types.length;
		types.push(HlTypeDef.Simple(HlType.Void));
		typeIndices.set(keyId, index);
		pendingTypes.set(keyId, true);
		return index;
	}

	public function internGlobal(name:String, type:IrType):Int {
		var known = globalIndex(name);
		if (known != null)
			return known;
		// HFUN globals are raw-function slots: the VM initializes them with a code pointer, not a closure.
		// Data globals hold nullable closure references. HNULL retains the signature without adding a box.
		var storage = switch type {
			case Function(_, _): Nullable(type);
			default: type;
		};
		var index = appendGlobal(internType(storage));
		globalEntries.indices.set(SymbolTable.intern(name), index);
		if (StringTools.startsWith(name, STRING_CONSTANT_PREFIX)) {
			globalEntries.stringConstants.push({global: index, value: name.removePrefix(STRING_CONSTANT_PREFIX)});
			stringConstantCount++;
		}
		return index;
	}

	/**
	 * Takes the names `names` from their globals, which nothing of the program names any more: a global of that name is another
	 * from then on. The names are shared with the tables this one goes on from, which keep theirs.
	 */
	public function retireGlobals(names:Array<String>):Void {
		if (names.length == 0)
			return;
		globalEntries = globalEntries.prefix(globalCount, stringConstantCount);
		for (name in names) {
			var index = globalIndex(name);
			if (index != null)
				dropped.push(index);
			globalEntries.indices.remove(SymbolTable.intern(name));
		}
	}

	/** Adds a global of type `type`, named or not, and returns its index. */
	function appendGlobal(type:Int):Int {
		appendableGlobals();
		var index = globalCount;
		globalEntries.types.push(type);
		globalCount = index + 1;
		return index;
	}

	/** Globals named after a string literal hold that literal's String object, created once when the module loads. */
	public static inline final STRING_CONSTANT_PREFIX = "$string:";

	/** Globals named after an enum constructor without fields hold the one value it denotes, made the first time it is used. */
	public static inline final ENUM_CONSTANT_PREFIX = "$enum:";

	public static inline function enumConstant(enumName:String, constructor:Int):String
		return ENUM_CONSTANT_PREFIX + enumName + ":" + constructor;

	public function internEnumConstant(enumName:String, constructor:Int):Int
		return internGlobal(enumConstant(enumName, constructor), IrType.Enum(SymbolTable.intern(enumName)));

	public function internStringConstant(value:String):Int
		return internGlobal(STRING_CONSTANT_PREFIX + value, IrType.Bytes);

	/** The name of each global by index (`HlCode.globalNames`): null for a class value, which its object type names. */
	public function globalNames():Array<Null<String>> {
		var names:Array<Null<String>> = [for (_ in 0...globalCount) null];
		for (sym => index in globalEntries.indices)
			if (index < globalCount)
				names[index] = sym.name();
		return names;
	}

	/**
	 * Whether the object type named `name` is defined by every module section that uses it rather than owned by one
	 * (`HlSectionWriter`): String, the runtime headers and the anonymous structures, which no declaration owns.
	 */
	public static function isSharedDefinition(name:String):Bool
		return name == "String" || StringTools.startsWith(name, RUNTIME_HEADER_PREFIX)
			|| compiler.semantic.SemanticSignature.isAnonymousName(name);

	static inline final RUNTIME_HEADER_PREFIX = "runtime-header:";

	public inline function hasGlobal(name:String):Bool
		return globalIndex(name) != null;

	/** Visit the named globals added by this build's functions. */
	public function eachNewGlobal(fromIndex:Int, visit:(String) -> Void):Void {
		if (globalCount > fromIndex)
			for (sym => index in globalEntries.indices)
				if (index >= fromIndex && index < globalCount)
					visit(sym.name());
	}

	/** Every named global (the static fields), by name: what a refused patch names a stored closure's holder by. */
	public function namedGlobals():Map<String, Int>
		return [for (sym => index in globalEntries.indices) if (index < globalCount) sym.name() => index];

	/** The literal globals, in index order, with the literal each one holds; read at once, as later globals can extend it. */
	public function stringConstantGlobals():Array<{global:Int, value:String}> {
		var constants = globalEntries.stringConstants;
		return constants.length == stringConstantCount ? constants : constants.slice(0, stringConstantCount);
	}

	/** Whether this table has the literal globals `other` has, so a module's constants made for one hold for the other. */
	public function sameStringConstants(other:HlSymbolTable):Bool
		return globalEntries == other.globalEntries && stringConstantCount == other.stringConstantCount;

	static function collectStringConstants(globalIndices:SymbolMap<Int>):Array<{global:Int, value:String}> {
		var result:Array<{global:Int, value:String}> = [];
		for (sym => index in globalIndices) {
			var name = sym.name();
			if (StringTools.startsWith(name, STRING_CONSTANT_PREFIX))
				result.push({global: index, value: name.removePrefix(STRING_CONSTANT_PREFIX)});
		}
		result.sort((left, right) -> left.global < right.global ? -1 : left.global > right.global ? 1 : 0);
		return result;
	}

	public function requireGlobalIndex(name:String):Int {
		var index = globalIndex(name);
		if (index == null)
			throw new InternalError('Unknown static field global "$name"');
		return index;
	}

	public function requireObjectMethodIndex(objectName:String, methodName:String):Int {
		var index = objectMethodIndex(objectName, methodName);
		if (index == null)
			throw new InternalError('Unknown IR method "$objectName.$methodName"');
		return index;
	}

	/** The prototype slot of `methodName` in the object `objectName`, or null when it has none. */
	public function objectMethodIndex(objectName:String, methodName:String):Null<Int> {
		var methods = objectMethodSlots(objectName), methodId = SymbolTable.known(methodName);
		return methods == null || methodId.isNone() ? null : methods.get(methodId);
	}

	public function internFunction(arguments:Array<IrType>, result:IrType):Int
		return internType(Function(arguments, result));

	function internFunctionByKey(arguments:Array<IrType>, result:IrType, keyId:SymbolId):Int {
		var args = [for (a in arguments) internType(a)],
			ret = internDeclaredType(result, false),
			index = types.length;
		types.push(Function(args, ret));
		typeIndices.set(keyId, index);
		return index;
	}

	public static function typeKey(type:IrType):String
		return switch type {
			case Void: "void";
			case I32: "i32";
			case I64: "i64";
			case Bool: "bool";
			case F32: "f32";
			case F64: "f64";
			case I8: "i8";
			case U8: "u8";
			case I16: "i16";
			case U16: "u16";
			case U32: "u32";
			case U64: "u64";
			case Bytes: "bytes";
			case RawPtr: "raw-pointer";
			case ManagedBytes: "abstract:hx_bytes";
			case Dyn: "dyn";
			// Nullable objects, interfaces, and structures lower to `dyn` (`internTypeByKey`), so their key must match `dyn`
			// to keep parallel `HlLowerOverlay` type indices identical to sequential lowering.
			case Nullable(Obj(_) | Virtual(_) | Structure(_)): "dyn";
			case Nullable(element): 'null:${typeKey(element)}';
			case TypeRef: "type";
			case Array(element): 'array:${typeKey(element)}';
			case Iterator(_): 'abstract:hx_iterator';
			case Obj(sym): 'obj:${sym.name()}';
			case Abstract(sym): 'abstract:${sym.name()}';
			case Enum(sym): 'enum:${sym.name()}';
			case EnumTag(sym): 'enum-tag:${sym.name()}';
			// An interface, structure or shared reference value is held as a `dyn`.
			case Virtual(_), Structure(_), SharedRef: "dyn";
			case Function(arguments,
				result): 'fun(${[for (argument in arguments) typeKey(argument)].join(",")})->${typeKey(result)}';
		};
}

/**
 * The strings of tables forked from one another (`HlSymbolTable.fork`). A table only appends strings, so the tables share these
 * for good: each sees the first `HlSymbolTable.stringCount`, and an index past it is one it never had. Only the table at the end
 * appends here; any other copies its prefix first (`prefix`), which is how a build retracted or rolled back to an older table
 * leaves alone what the newer ones added.
 */
private class HlStringEntries {
	public final values:Array<String>;
	public final indices:SymbolMap<Int>;

	/** A copy of a prefix of `values`, given to the modules of tables that long (`HlSymbolTable.stringTable`). */
	public var table:Array<String> = [];

	public function new(values:Array<String>, indices:SymbolMap<Int>) {
		this.values = values;
		this.indices = indices;
	}

	/** The first `count` strings, apart from the rest. */
	public function prefix(count:Int):HlStringEntries {
		var next = new SymbolMap<Int>();
		for (value => index in indices)
			if (index < count)
				next.set(value, index);
		return new HlStringEntries(values.slice(0, count), next);
	}
}

/** The globals of forked tables, shared as `HlStringEntries` shares their strings: each table sees its `globalCount`. */
private class HlGlobalEntries {
	/** The type of each global. */
	public final types:Array<Int>;

	/** The named globals by name: the static fields and the constants. */
	public final indices:SymbolMap<Int>;

	/** The literal globals in index order, so a build reads only these and a patch only the ones past the published globals. */
	public final stringConstants:Array<{global:Int, value:String}>;

	/** A copy of a prefix of `types`, as `HlStringEntries.table`. */
	public var table:Array<Int> = [];

	public function new(types:Array<Int>, indices:SymbolMap<Int>, stringConstants:Array<{global:Int, value:String}>) {
		this.types = types;
		this.indices = indices;
		this.stringConstants = stringConstants;
	}

	/** The first `count` globals, with the first `constants` literals among them, apart from the rest. */
	public function prefix(count:Int, constants:Int):HlGlobalEntries {
		var next = new SymbolMap<Int>();
		for (name => index in indices)
			if (index < count)
				next.set(name, index);
		return new HlGlobalEntries(types.slice(0, count), next, stringConstants.slice(0, constants));
	}
}
