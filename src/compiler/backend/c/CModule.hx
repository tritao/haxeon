package compiler.backend.c;

import std.text.StringBuilder;
import compiler.core.Paths;
import compiler.backend.c.CEmitState.CCollectOp;
import compiler.backend.c.CEmitState.CEmitTables;
import compiler.backend.c.CEmitState.CFunctionRecord;
import compiler.backend.c.CEmitState.CFunctionSource;
import compiler.backend.c.CEmitState.CGroupRecord;
import compiler.backend.c.CEmitState.CImageRecord;
import compiler.backend.c.CEmitState.CFunctionSites;
import compiler.backend.c.CInlineSites.CInlineSite;
import compiler.backend.c.CEmitState.CSettledNames;
import compiler.backend.c.CEmitState.CSlotTables;
import compiler.backend.c.CTypes.HlcUsage;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.backend.hl.HlCode;
import compiler.backend.hl.HlType;
import compiler.backend.hl.incremental.HlSymbolTable;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import runtime.ValueText;
import std.text.Format;

/** The functions of one Haxe module, by index into `CModule.emit`'s function list, in slot order. */
typedef HlcModuleGroup = {
	final module:String;
	final indices:Array<Int>;
}

/** What every module group's lowering reads (`CModule.lowerModuleGroup`), shared by the threads and never written. */
typedef HlcEmitInputs = {
	final functions:Array<compiler.ir.IrFunction>;
	final slots:Array<Int>;
	final cache:Null<CUnitCache>;
	final cachedUnits:Map<String, compiler.query.StoredBackendUnits.StoredBackendUnit>;
	final checkReuse:Bool;

	/** What the last build of this session left to take again, or null without a unit cache. */
	final memo:Null<CEmitMemo>;

	/** Where the files are written as they are made, or null to keep their text. */
	final directory:Null<HlcDirectory>;

	/** The record of each function for the next build, by index, or null when this build records none. */
	final records:Null<Array<CFunctionRecord>>;

	/** Whether each function's IR body is unchanged from `memo.state`, by index, or null when there is no previous state. */
	final sameAsPrev:Null<Array<Bool>>;

	/** Precomputed body digests for functions whose `IrFunction` identity changed, by index, or null. */
	final precomputedDigests:Null<Array<Null<CEmitMemo.CBodyDigest>>>;

	/** Whether a function with the same body and source places has the fingerprint it had. */
	final fingerprintsKept:Bool;

	/** Whether a module whose functions replay the same units has the files it had. */
	final filesKept:Bool;

	/** Where the last build's globals are now, or null when they are where they were. */
	final globalMoves:Null<Map<Int, Int>>;
}

/** What one thread lowers with: its own lowering state, fingerprint digest and texts, reused from file to file. */
private typedef HlcEmitWorker = {
	final lower:CFunctionLower;
	final digest:compiler.core.WideDigest;

	/** The functions of the file being made. */
	final functions:CText;

	/** The whole file: its declarations, then `functions`. */
	final file:CText;

	/** One function, for the unit cache. */
	final unit:CText;
}

/** One module group's files and what they name, merged into the module in group order once every group is lowered. */
typedef HlcModuleGroupResult = {
	final files:Array<{file:HlcFile, usage:HlcUsage}>;
	final sourcePaths:SymbolMap<Bool>;
	final inlineSites:Array<CFunctionSites>;
	final readsValueArrays:Bool;
	final units:Array<{name:String, unit:compiler.query.StoredBackendUnits.StoredBackendUnit}>;
	final bodies:Array<{name:String, digest:CEmitMemo.CBodyDigest}>;
	final reusedCount:Int;
	final loweredCount:Int;
	final record:Null<CGroupRecord>;
}

/**
 * The C sources of one HashLink assembly (docs/design/AOT_BACKEND.md): `hlc.h` with what every file shares, one file per
 * Haxe source of the functions, each with the declarations it uses, and `image.c` (`CImage`) with the module data the
 * runtime builds its types from, the slot table and the layout checks. `code`, `symbols` and `slots` are the assembly's;
 * `program` is the program it lowered.
 */
@:allow(compiler.backend.c.CFunctionLower)
@:allow(compiler.backend.c.CImage)
@:allow(compiler.backend.c.CModuleReuse)
@:allow(compiler.backend.c.CUnitCache)
class CModule {
	public final code:HlCode;
	public final symbols:HlSymbolTable;
	public final types:CTypes;
	public var globalOffsets(default, null):Array<Int> = [];
	public var i32(default, null):Int = 0;
	public var f64(default, null):Int = 0;
	public var bool(default, null):Int = 0;
	public var dyn(default, null):Int = 0;
	public var typeRef(default, null):Int = 0;

	final program:IrProgram;
	final slots:SymbolMap<Int> = new SymbolMap();
	final slotTypes:Array<Int> = [];
	final slotNames:Array<Null<String>> = [];
	var cNames:Array<String> = [];
	var cNameSlots:SymbolMap<Int> = new SymbolMap();
	final native:Array<Bool> = [];

	/** The C symbol of each native the program calls directly (by slot), null for those called through the slot table. */
	final nativeSymbols:Array<Null<String>> = [];
	final objects:SymbolMap<IrObject> = new SymbolMap();

	/** The program's objects and typed interface entries as `HlLower`'s analyses read them. */
	public final view:compiler.backend.hl.lower.HlLoweringView;

	/** The program's natives whose calls resize no array, by symbol id (`IrLoopBounds.pureNativeCalls`), computed lazily. */
	public var pureCalls(get, never):Map<Int, Bool>;

	var cachedPureCalls:Null<Map<Int, Bool>> = null;

	function get_pureCalls():Map<Int, Bool> {
		var known = cachedPureCalls;
		if (known == null)
			known = cachedPureCalls = compiler.ir.analysis.IrLoopBounds.pureNativeCalls(program.natives);
		return known;
	}

	/** The program's ordinary C functions by name (`CNativeCall`). */
	public final cNatives:SymbolMap<compiler.ir.Ir.IrCNative> = new SymbolMap();

	/** Whether a function reads value arrays inline, which `hlc.h`'s view helper serves. */
	public var readsValueArrays(default, null) = false;

	/** How many functions `emit` reused from `StoredBackendUnits` vs lowered fresh. */
	public var reusedFunctions(default, null) = 0;

	public var loweredFunctions(default, null) = 0;

	/** The object types allocated inline. */
	final allocationTypes:Map<Int, Bool> = [];

	/**
	 * What the collection interned (`CFunctionLower.collect`), which lowering only looks up, so it never writes `symbols` and
	 * may run on several threads: the HashLink type of each IR type by its id (-1 for none), the runtime headers, and the
	 * globals of the String literals and of the enum constants.
	 */
	final collectedTypes:Array<Int> = [];

	final collectedRuntimeHeaders:Map<compiler.backend.hl.incremental.HlSymbolRequest.HlRuntimeHeader, Int> = [];
	final collectedStringConstants:Map<String, Int> = [];
	final collectedEnumConstants:SymbolMap<Int> = new SymbolMap();

	/**
	 * Whether the functions are being collected (`CFunctionLower.collect`): only then are types and globals interned, and
	 * only after it (`settleNames`) are C names handed out.
	 */
	var collecting = true;

	/** Where the collection of the body being collected is recorded, or null. */
	var recorded:Null<Array<CCollectOp>> = null;

	final recordedTypes:Map<Int, Bool> = [];

	/**
	 * The type and global tables' lengths once the collection has interned everything the functions use (`emit`): lowering
	 * only reads the tables, and a type or global it would add is a difference between collecting and writing, reported as such.
	 */
	var typeLimit = 0x7FFFFFFF;

	var globalLimit = 0x7FFFFFFF;

	/** The C names of types, globals and natives (`CStableNames`), by table position, settled after the collection. */
	var typeNames:Array<String> = [];

	var globalNames:Array<String> = [];
	var allocationNames:Array<String> = [];
	var nativeNames:Array<Null<String>> = [];
	var nativePointers:Array<Null<String>> = [];

	/** What every file names, which `image.c` defines and the entry point fills. */
	public final used = new HlcUsage();

	/** The source paths the `#line` directives of every file name, as written. */
	final sourcePaths:SymbolMap<Bool> = new SymbolMap();

	/** The inline chains of the functions with IR-inlined code, by slot, which `image.c`'s table holds. */
	final inlineSites:Map<Int, Array<CInlineSite>> = [];

	/** Whether objects are allocated inline (`CompileOptions.inlineAllocation`), else by `hl_alloc_obj`. */
	public final inlineAllocation:Bool;

	/**
	 * Whether Haxe locals get C locals of their names (`CFunctionLower.declareSourceLocals`): in a development or an
	 * optimized-debug build.
	 */
	public final debugLocals:Bool;

	/** The fields of the program never null once constructed, and the arguments never null on entry. */
	/** The statics that hold one constant for every read (`CBootConstants`), by global name; set before any function is lowered. */
	var bootConstants:Map<String, CBootConstants.CBootConstant> = [];

	/** Functions proven to return a fresh, non-escaping array (`CFunctionAnalysis.computeFreshArrayReturns`). */
	var freshArrayReturns:SymbolMap<Bool> = new SymbolMap();

	public inline function returnsFreshArray(id:SymbolId):Bool
		return freshArrayReturns.exists(id);

	public function bootConstant(name:String):Null<CBootConstants.CBootConstant>
		return bootConstants.get(name);

	final nonNullFields:compiler.ir.analysis.IrNonNullFields;

	/** The indices of the arguments of function `id` never null on entry (`IrNonNullFields.argumentsOfId`). */
	public inline function nonNullArgumentsOfId(id:SymbolId):std.collections.ReadonlyArray<Int>
		return nonNullFields.argumentsOfId(id);

	/** The indices of the arguments of function `name` never null on entry (`IrNonNullFields.argumentsOf`). */
	public inline function nonNullArgumentsOf(name:String):std.collections.ReadonlyArray<Int>
		return nonNullFields.argumentsOf(name);

	/** Whether function `id` is proven to always return a non-null reference (`IrNonNullFields.returnsNonNullId`). */
	public inline function returnsNonNullId(id:SymbolId):Bool
		return nonNullFields.returnsNonNullId(id);

	/** Whether function `name` is proven to always return a non-null reference (`IrNonNullFields.returnsNonNull`). */
	public inline function returnsNonNull(name:String):Bool
		return nonNullFields.returnsNonNull(name);

	/** Whether static field `id` is proven non-null (`IrNonNullFields.isNonNullGlobalId`). */
	public inline function isNonNullGlobalId(id:SymbolId):Bool
		return nonNullFields.isNonNullGlobalId(id);

	/** Whether static field `name` is proven non-null (`IrNonNullFields.isNonNullGlobal`). */
	public inline function isNonNullGlobal(name:String):Bool
		return nonNullFields.isNonNullGlobal(name);

	/** The fields of class `id` never null once constructed (`IrNonNullFields.fieldsOfId`). */
	public inline function nonNullFieldsOfId(id:SymbolId):SymbolMap<Bool>
		return nonNullFields.fieldsOfId(id);

	public function new(code:HlCode, symbols:HlSymbolTable, program:IrProgram, slots:Map<String, Int>,
			inlineAllocation:Bool, debugLocals:Bool) {
		this.debugLocals = debugLocals;
		this.code = code;
		this.inlineAllocation = inlineAllocation;
		this.symbols = symbols;
		this.program = program;
		for (name => slot in slots)
			this.slots.set(SymbolTable.intern(name), slot);
		types = new CTypes(code);
		for (object in program.objects)
			objects.set(SymbolTable.intern(object.name), object);
		nonNullFields = compiler.ir.analysis.IrNonNullFields.of(program);
		view = new compiler.backend.hl
			.lower.HlLoweringView(new compiler.backend.hl.lower.HlTypedMethodTables(program).keys,
			objects);
		for (native in program.cNatives)
			cNatives.set(SymbolTable.intern(native.name), native);
		i32 = collectType(IrType.I32);
		f64 = collectType(IrType.F64);
		bool = collectType(IrType.Bool);
		dyn = collectType(IrType.Dyn);
		typeRef = collectType(IrType.TypeRef);
		var maxSlot = -1;
		for (fn in code.functions)
			if (fn.functionIndex > maxSlot)
				maxSlot = fn.functionIndex;
		for (entry in code.natives)
			if (entry.functionIndex > maxSlot)
				maxSlot = entry.functionIndex;
		if (maxSlot >= 0) {
			var size = maxSlot + 1;
			slotTypes.resize(size);
			slotNames.resize(size);
			native.resize(size);
			nativeSymbols.resize(size);
			for (i in 0...size) {
				slotTypes[i] = -1;
				native[i] = false;
			}
		}
		for (fn in code.functions)
			place(fn.functionIndex, fn.type, false);
		for (entry in code.natives) {
			place(entry.functionIndex, entry.type, true);
			nativeSymbols[entry.functionIndex] = nativeSymbol(code.strings[entry.library], code.strings[entry.name]);
		}
		for (name => slot in slots)
			if (slot < slotNames.length)
				slotNames[slot] = name;
	}

	/** Settles the functions' C names, the last build's when the slots have the names and native flags they had. */
	function nameFunctions(previous:Null<CEmitState>):Void {
		if (previous != null && CEmitTables.sameOptionalTexts(previous.slots.names, slotNames)
			&& CEmitTables.sameBools(previous.slots.native, native)) {
			cNames = previous.slots.cNames;
			cNameSlots = previous.slots.cNameSlots;
			return;
		}
		cNames = [];
		cNameSlots = new SymbolMap();
		// By the function's name, so a function keeps its C name when others are added or removed.
		var named = [for (slot in 0...slotTypes.length) slotNames[slot] ?? 'slot$slot'];
		var unique = CStableNames.unique([
			for (name in named)(name.startsWith("__") ? "hxf_" : "hx_") + CStableNames.part(name)
		], named);
		for (slot in 0...slotTypes.length) {
			cNames.push(unique[slot]);
			if (!native[slot])
				cNameSlots.set(SymbolTable.intern(unique[slot]), slot);
		}
	}

	function place(slot:Int, type:Int, isNative:Bool):Void {
		while (slotTypes.length <= slot) {
			slotTypes.push(-1);
			slotNames.push(null);
			native.push(false);
			nativeSymbols.push(null);
		}
		slotTypes[slot] = type;
		native[slot] = isNative;
	}

	/** A C identifier for a Haxe name. */
	public static function identifier(name:String):String {
		var buffer = new StringBuilder();
		// One `_` for each UTF-16 code unit a C identifier cannot hold.
		for (code in name.utf16Units()) {
			var valid = (code >= "a".code && code <= "z".code) || (code >= "A".code && code <= "Z".code)
				|| (code >= "0".code && code <= "9".code) || code == "_".code;
			buffer.appendChar(valid ? code : "_".code);
		}
		return buffer.toString();
	}

	/** A C string literal of `text`, for `#line` and messages. */
	public static function quote(text:String):String {
		var buffer = new StringBuilder();
		buffer.appendChar('"'.code);
		var bytes = std.bytes.Bytes.ofString(text);
		for (index in 0...bytes.length) {
			var byte = bytes.get(index);
			if (byte == '"'.code || byte == "\\".code) {
				buffer.appendChar("\\".code);
				buffer.appendChar(byte);
			} else if (byte < 32 || byte > 126)
				buffer.append("\\" + Format.hex((byte >> 6) & 3).toUpperCase()
					+ Format.hex((byte >> 3) & 7).toUpperCase()
					+ Format.hex(byte & 7).toUpperCase());
			else
				buffer.appendChar(byte);
		}
		buffer.appendChar('"'.code);
		return buffer.toString();
	}

	public function requireSlot(name:String):Int {
		var id = SymbolTable.known(name);
		var slot = id.isNone() ? null : slots.get(id);
		if (slot == null || slot >= slotTypes.length || slotTypes[slot] < 0)
			throw new InternalError('C backend: no function slot for $name');
		return slot;
	}

	public inline function slotType(slot:Int):Int
		return slotTypes[slot];

	public function slotName(slot:Int):String
		return slotNames[slot] ?? 'slot $slot';

	public function slotArguments(slot:Int):Array<Int>
		return types.arguments(slotTypes[slot]);

	public function slotArgument(slot:Int, index:Int):Int
		return slotArguments(slot)[index];

	public function slotResult(slot:Int):Int
		return types.result(slotTypes[slot]);

	/**
	 * The Haxeon runtime primitive name (`__string_starts_with`, `__math_floor`, ...) backing IR function `name` when it is
	 * a `haxeon_runtime` `@:hlNative`, or `name` itself otherwise.
	 */
	public function runtimeNativeName(name:String):String {
		var id = SymbolTable.known(name);
		var slot = id.isNone() ? null : slots.get(id);
		if (slot != null && slot >= 0 && slot < nativeSymbols.length) {
			var symbol = nativeSymbols[slot];
			if (symbol != null && symbol.startsWith("hx_"))
				return symbol.removePrefix("hx_");
		}
		return name;
	}

	/**
	 * The C function a native of `library` is, by the convention of its library's `HL_NAME`: the VM's own natives are `hl_`,
	 * the Haxeon runtime's `hx_`. Natives of other libraries, which load at run time, are called through the slot table.
	 */
	public static function nativeSymbol(library:String, name:String):Null<String>
		return switch library {
			case "std": "hl_" + name;
			case "haxeon_runtime": "hx_" + name;
			default: null;
		};

	/**
	 * What a C call of slot `slot` calls: the function itself, or a native under a name of its own (`nativeDeclaration`): a
	 * native of the VM or the runtime by its C symbol, so its C types never meet `hl.h`'s, another through the pointer the
	 * runtime resolved.
	 */
	public function functionPointer(slot:Int, target:Null<HlcUsage>):String {
		if (collecting)
			throw namedEarly('slot $slot');
		if (native[slot]) {
			if (target != null)
				target.natives.set(slot, true);
			var name = nativeNames[slot];
			if (name == null)
				throw new InternalError('C backend: missing native name for slot $slot');
			return name;
		}
		if (target != null)
			target.functions.set(slot, true);
		return cNames[slot];
	}

	/** The HashLink type of `type`, interned while the functions are collected (`CFunctionLower.collect`). */
	public inline function collectType(type:IrType):Int
		return collectTypeById(compiler.ir.IrTypeIds.id(type));

	/** The HashLink type of the IR type with id `id`, interned while the functions are collected. */
	public function collectTypeById(id:Int):Int {
		if (!collecting)
			throw internedLate('type ${compiler.ir.IrTypeIds.type(id)}');
		var ops = recorded;
		if (ops == null && id < collectedTypes.length) {
			var cached = collectedTypes[id];
			if (cached >= 0)
				return cached;
		}
		var index = symbols.internTypeId(id);
		if (ops != null && !recordedTypes.exists(id)) {
			recordedTypes.set(id, true);
			ops.push(CollectType(id));
		}
		while (collectedTypes.length <= id)
			collectedTypes.push(-1);
		collectedTypes[id] = index;
		return index;
	}

	/** The HashLink type of the IR type with id `id`, as the collection interned it. */
	public function typeIndexById(id:Int):Int {
		var index = id < collectedTypes.length ? collectedTypes[id] : -1;
		if (index < 0 || index >= typeLimit)
			throw new InternalError('C backend: HashLink type ${compiler.ir.IrTypeIds.type(id)} was not collected before lowering');
		return index;
	}

	/** The HashLink type of `type`, as the collection interned it. */
	public inline function typeIndex(type:IrType):Int
		return typeIndexById(compiler.ir.IrTypeIds.id(type));

	/** The runtime header type `kind` (`HlSymbolTable.internRuntimeHeader`), interned while the functions are collected. */
	public function collectRuntimeHeader(kind:compiler.backend.hl.incremental.HlSymbolRequest.HlRuntimeHeader):Int {
		if (!collecting)
			throw internedLate('runtime header $kind');
		var ops = recorded;
		if (ops == null) {
			var cached = collectedRuntimeHeaders.get(kind);
			if (cached != null)
				return cached;
		}
		var index = symbols.internRuntimeHeader(kind);
		if (ops != null)
			ops.push(CollectHeader(kind));
		collectedRuntimeHeaders.set(kind, index);
		return index;
	}

	/** The runtime header type `kind`, as the collection interned it. */
	public function runtimeHeader(kind:compiler.backend.hl.incremental.HlSymbolRequest.HlRuntimeHeader):Int {
		var index = collectedRuntimeHeaders.get(kind);
		if (index == null || index >= typeLimit)
			throw new InternalError('C backend: HashLink runtime header $kind was not collected before lowering');
		return index;
	}

	/** The global holding String literal `value`, interned while the functions are collected. */
	public function collectStringConstant(value:String):Int {
		if (!collecting)
			throw internedLate('the String literal global of "$value"');
		var ops = recorded;
		if (ops == null) {
			var cached = collectedStringConstants.get(value);
			if (cached != null)
				return cached;
		}
		var global = symbols.internStringConstant(value);
		if (ops != null)
			ops.push(CollectText(value));
		collectedStringConstants.set(value, global);
		return global;
	}

	/** The global holding String literal `value`, as the collection interned it. */
	public function stringConstant(value:String):Int {
		var global = collectedStringConstants.get(value);
		if (global == null || global >= globalLimit)
			throw new InternalError('C backend: the String literal global of "$value" was not collected before lowering');
		return global;
	}

	/** The global caching enum `name`'s constructor `constructor` without fields, interned while the functions are collected. */
	public function collectEnumConstant(name:String, constructor:Int):Int {
		if (!collecting)
			throw internedLate('the global of $name constructor $constructor');
		var ops = recorded;
		var key = SymbolTable.intern(name + ":" + constructor);
		if (ops == null) {
			var cached = collectedEnumConstants.get(key);
			if (cached != null)
				return cached;
		}
		var global = symbols.internEnumConstant(name, constructor);
		if (ops != null)
			ops.push(CollectEnumConstant(name, constructor));
		collectedEnumConstants.set(key, global);
		return global;
	}

	/** The global caching enum `name`'s constructor `constructor`, as the collection interned it. */
	public function enumConstant(name:String, constructor:Int):Int {
		var id = SymbolTable.known(name + ":" + constructor),
			global = id.isNone() ? null : collectedEnumConstants.get(id);
		if (global == null || global >= globalLimit)
			throw new InternalError('C backend: the global of $name constructor $constructor was not collected before lowering');
		return global;
	}

	/** Records that object type `type`, the IR type with id `id`, is allocated inline, while the functions are collected. */
	public function collectAllocation(type:Int, id:Int):Void {
		if (!collecting)
			throw internedLate('the inline allocation of type $type');
		allocationTypes.set(type, true);
		var ops = recorded;
		if (ops != null)
			ops.push(CollectAllocation(id));
	}

	/** Interns again what collecting a body did, in the same order. */
	function collectAgain(ops:Array<CCollectOp>):Void
		for (op in ops)
			switch op {
				case CollectType(id):
					collectTypeById(id);
				case CollectHeader(kind):
					collectRuntimeHeader(kind);
				case CollectText(value):
					collectStringConstant(value);
				case CollectEnumConstant(name, constructor):
					collectEnumConstant(name, constructor);
				case CollectAllocation(id):
					collectAllocation(collectTypeById(id), id);
			}

	static function internedLate(what:String):InternalError
		return new InternalError('C backend: $what interned after the names were settled');

	static function namedEarly(what:String):InternalError
		return new InternalError('C backend: $what named before the names were settled');

	/** The descriptor of type `type` (`hl_type*`), a pointer the entry point sets before anything runs (`CImage`). */
	public function typeDescriptor(type:Int, target:Null<HlcUsage>):String {
		if (collecting)
			throw namedEarly('type $type');
		if (target != null)
			target.types.set(type, true);
		return typeNames[type];
	}

	/** The address of global `global`'s value (`void*`), a pointer the entry point sets before anything runs (`CImage`). */
	public function globalPointer(global:Int, target:Null<HlcUsage>):String {
		if (collecting)
			throw namedEarly('global $global');
		if (target != null)
			target.globals.set(global, true);
		return globalNames[global];
	}

	/**
	 * The inline allocation descriptor of object type `type` (`hl_jit_alloc_data`), recorded while the functions are collected:
	 * the entry point fills it with the collector's own description of the fast path (`hl_jit_alloc_prepare`) before anything
	 * runs.
	 */
	public function allocation(type:Int, target:Null<HlcUsage>):String {
		if (collecting || !allocationTypes.exists(type))
			throw new InternalError('C backend: the inline allocation of ${types.typeName(type)} was not collected before lowering');
		if (target != null)
			target.allocations.set(type, true);
		return allocationNames[type];
	}

	/**
	 * Settles every C name once the collection has interned all that the functions use: the last build's when the types, globals
	 * and natives they are derived from are the same, which `checkReuse` derives anyway to compare.
	 */
	function settleNames(previous:Null<CEmitState>, typesSame:Bool, globalSymbols:Null<Array<Null<String>>>,
			checkReuse:Bool):CSettledNames {
		collecting = false;
		typeLimit = symbols.types.length;
		globalLimit = symbols.globalCount;
		// In layout-only assemblies (`HlModuleAssembler.layoutOnly`), HL function lowering was skipped, so `code.constants`
		// has not yet been populated from the String literal globals collected by `collectFunctions`.
		var addedStrings = false;
		if (code.constants.length == 0) {
			var literals = symbols.stringConstantGlobals();
			if (literals.length > 0) {
				for (literal in literals)
					code.constants.push({
						global: literal.global,
						fields: [
							symbols.internString(literal.value),
							symbols.internInt(HlSymbolTable.utf8ByteLength(literal.value)),
							symbols.internInt(0)
						]
					});
				code.ints = symbols.ints;
				addedStrings = true;
			}
		}
		// Collecting the functions can intern entries the lowering did not: the module takes the tables as they are now.
		if (addedStrings)
			code.strings = symbols.stringTable();
		code.globals = symbols.globalTable();
		if (code.types.length != typeLimit || code.globals.length != globalLimit)
			throw new InternalError("C backend: the module's tables are not the symbol table's");
		var reusedFields = previous != null && typesSame ? previous.fieldCache : null;
		types.populateFieldCache(reusedFields != null && !checkReuse ? reusedFields : null);
		if (reusedFields != null && checkReuse && !CTypes.sameFieldCache(reusedFields, types.currentFieldCache()))
			throw new InternalError("--check-reuse: kept HLC field cache differs from a fresh one");
		var kept = CModuleReuse.keptNames(this, previous, typesSame, globalSymbols);
		var settled = kept != null && !checkReuse ? kept : deriveNames();
		if (kept != null && checkReuse && !CModuleReuse.sameNames(kept, settled))
			throw new InternalError("--check-reuse: kept HLC C names differ from fresh ones");
		globalOffsets = settled.globalOffsets;
		types.nameStructs(settled.structs, settled.structPointers);
		typeNames = settled.types;
		allocationNames = settled.allocations;
		globalNames = settled.globals;
		nativeNames = settled.natives;
		nativePointers = settled.pointers;
		return settled;
	}

	function deriveNames():CSettledNames {
		var names = new CStableNames(code, symbols.namedGlobals());
		var structs = [for (name in names.types) "hlc_obj_" + name];
		return {
			structs: structs,
			structPointers: [for (name in structs) name + "*"],
			types: [for (name in names.types) "hlc_t_" + name],
			globals: [for (name in names.globals) "hlc_g_" + name],
			allocations: [for (name in names.types) "hlc_a_" + name],
			natives: [for (slot in 0...slotTypes.length) native[slot]
				? "hlc_native_" + names.natives.get(slot) : null],
			pointers: [for (slot in 0...slotTypes.length) native[slot] ? "hlc_np_" + names.natives.get(slot) : null],
			globalOffsets: types.globalOffsets()
		};
	}

	/**
	 * Writes the C declarator of the function in slot `slot` to `output`, its parameters named as the values `names` are (`v3`), or
	 * unnamed, recording the structs it names in `target`.
	 */
	public function writePrototype(slot:Int, names:Null<Array<compiler.ir.IrValueId>>, target:HlcUsage,
			output:CText):Void {
		var arguments = types.arguments(slotTypes[slot]);
		output.add(types.cType(types.result(slotTypes[slot]), target)).add(" ").add(cNames[slot]).add("(");
		for (index in 0...arguments.length) {
			if (index > 0)
				output.add(", ");
			output.add(types.cType(arguments[index], target));
			if (names != null)
				output.add(" v").int(names[index]);
		}
		output.add(arguments.length == 0 ? "void)" : ")");
	}

	/** The object named `name`, or null. */
	public inline function object(name:String):Null<IrObject> {
		var id = SymbolTable.known(name);
		return id.isNone() ? null : objects.get(id);
	}

	/** The function a value class's method `name` is, called directly as `HlLower` calls it; null for other receivers. */
	public function valueMethod(type:IrType, name:String):Null<String> {
		var object = switch type {
			case Obj(objectSym): this.object(objectSym.name());
			default: null;
		};
		if (object == null || !object.isValue)
			return null;
		for (method in object.methods)
			if (method.name == name)
				return method.functionName.name;
		return null;
	}

	/** The native storage of field `name` of object type `type` or a base (`IrFieldStorage.scalar`), or null. */
	public function fieldStorage(type:IrType, name:String):Null<compiler.ir.Ir.IrScalarStorage> {
		var owner = switch type {
			case Obj(objectSym): object(objectSym.name());
			default: null;
		};
		while (owner != null) {
			for (field in owner.fields)
				if (field.name == name)
					return compiler.ir.IrFieldStorage.scalar(field.type, field.nativeLayout);
			owner = owner.base == null ? null : object(ValueText.of(owner.base));
		}
		return null;
	}

	/** The slot of the function at prototype slot `index` of object type `type` or its nearest base that has it. */
	public function prototypeFunction(type:Int, index:Int):Int {
		var current = type;
		while (current >= 0)
			switch code.types[current] {
				case Object(_, base, _, _, methods, _, _, _):
					for (method in methods)
						if (method.prototype == index)
							return method.functionIndex;
					current = base;
				default:
					break;
			}
		throw new InternalError('C backend: no method at prototype slot $index of ${types.typeName(type)}');
	}

	/** Whether slot `slot` has the signature the runtime takes as an object's `__compare` (`hl_get_obj_rt`). */
	public function isCompare(slot:Int):Bool {
		var signature = types.signature(slotTypes[slot]);
		return signature.arguments.length == 2 && types.kind(signature.arguments[1]) == HlType.Dyn
			&& types.kind(signature.result) == HlType.I32;
	}

	/** The slot of the function `name`, which every function being written has. */
	function slotOf(name:String):Int
		return slots.get(SymbolTable.intern(name)) ?? throw new InternalError('Function $name has no slot');

	/**
	 * Lowers every function of the program and writes the files. Everything the functions use is interned first
	 * (`CFunctionLower.collect`), in slot order, so the names are settled before any C is written; then every module's
	 * functions are lowered, on several threads when there are enough, each only reading the tables and recording what it
	 * names in its own files' usage, which is merged here once all are done. With a `directory` each file is written there as soon
	 * as it is made, and the files returned hold no text; without one they do.
	 */
	public function emit(?unitCache:compiler.query.StoredBackendUnits, checkReuse:Bool = false,
			?directory:HlcDirectory):Array<HlcFile> {
		reusedFunctions = 0;
		loweredFunctions = 0;
		var memo = unitCache != null ? CEmitMemo.of(unitCache) : null,
			warm = memo != null && memo.warm,
			previous = memo == null ? null : memo.state;
		nameFunctions(previous);
		var bySlot:Array<Null<compiler.ir.IrFunction>> = [];
		bySlot.resize(slotTypes.length);
		for (fn in program.functions) {
			var slot = slots.get(fn.symbol.symbolId());
			if (slot != null && !native[slot])
				bySlot[slot] = fn;
		}
		var functions:Array<compiler.ir.IrFunction> = [], functionSlots:Array<Int> = [];
		for (slot in 0...bySlot.length) {
			var fn = bySlot[slot];
			if (fn != null) {
				functions.push(fn);
				functionSlots.push(slot);
			}
		}
		var declarationDigest = unitCache == null ? null : CUnitCache.walkTablesDigest(program);
		var sameDeclarations = previous != null && declarationDigest != null
			&& CUnitCache.sameFingerprint(previous.declarations, declarationDigest);
		if (sameDeclarations && previous != null && previous.pureCalls != null)
			cachedPureCalls = previous.pureCalls;
		// Classify each function against `previous`: frozen pointer-equal functions match in O(1) without decoding;
		// re-wrapped functions whose IR body is identical match via a zero-allocation streaming body digest.
		var sameAsPrev:Null<Array<Bool>> = null;
		var precomputedDigests:Null<Array<Null<CEmitMemo.CBodyDigest>>> = null;
		if (previous != null && memo != null) {
			sameAsPrev = [];
			sameAsPrev.resize(functions.length);
			precomputedDigests = [];
			precomputedDigests.resize(functions.length);
			var bodyHasher:Null<compiler.core.WideDigest> = null;
			for (index in 0...functions.length) {
				var fn = functions[index], name = fn.name;
				var last = previous.functions.get(name), prevDigest = memo.bodies.get(name);
				if (last != null && last.fn == fn && last.frozen && fn.bodyFrozen()) {
					sameAsPrev[index] = true;
					precomputedDigests[index] = prevDigest;
				} else if (last != null && prevDigest != null) {
					if (bodyHasher == null)
						bodyHasher = new compiler.core.WideDigest();
					var encoded = CUnitCache.bodyDigest(fn, prevDigest, bodyHasher);
					precomputedDigests[index] = encoded;
					sameAsPrev[index] = CUnitCache.sameBodyDigest(prevDigest, encoded);
				} else {
					sameAsPrev[index] = false;
				}
			}
		}
		var keptBoot = CModuleReuse.keptBoot(previous, sameDeclarations, program, functions, sameAsPrev);
		var bootResult = keptBoot != null && !checkReuse ? keptBoot : CBootConstants.analyze(program, functions);
		if (keptBoot != null && checkReuse && !CModuleReuse.sameMap(keptBoot.keys, bootResult.keys))
			throw new InternalError("--check-reuse: kept HLC boot constants differ from fresh analysis");
		bootConstants = bootResult.constants;
		var keptFresh = CModuleReuse.keptFreshArrayReturns(previous, functions, sameAsPrev);
		var freshReturnKeys:Map<String, String>;
		var freshCandidateCount:Int;
		if (keptFresh != null && !checkReuse) {
			freshArrayReturns = keptFresh.returns;
			freshReturnKeys = keptFresh.keys;
			freshCandidateCount = keptFresh.candidateCount;
		} else {
			freshArrayReturns = CFunctionAnalysis.computeFreshArrayReturns(functions);
			freshReturnKeys = [
				for (fn in functions) if (freshArrayReturns.exists(fn.symbol.symbolId())) fn.name => "1"
			];
			var count = 0;
			for (fn in functions)
				if (fn.result.match(Array(_)))
					count++;
			freshCandidateCount = count;
			if (keptFresh != null && checkReuse && !CModuleReuse.sameMap(keptFresh.keys, freshReturnKeys))
				throw new InternalError("--check-reuse: kept HLC fresh-array returns differ from fresh analysis");
		}
		var collected = collectFunctions(functions, functionSlots, previous, sameAsPrev, sameDeclarations, warm,
			checkReuse);
		var globalSymbols = warm ? symbols.globalNames() : null;
		code.strings = symbols.stringTable();
		var typesSame = previous != null && symbols.types.length == code.types.length
			&& CEmitTables.sameTypes(previous.code, code);
		var settled = settleNames(previous, typesSame, globalSymbols, checkReuse);
		var slotTables:CSlotTables = {
			names: slotNames,
			types: slotTypes,
			native: native,
			symbols: nativeSymbols,
			cNames: cNames,
			cNameSlots: cNameSlots
		};
		var slotsSame = previous != null && CEmitTables.sameSlots(previous.slots, slotTables);
		var keptEnv = CModuleReuse.keptEnvironment(this, previous, sameDeclarations, typesSame, slotsSame, settled);
		if (keptEnv == null || checkReuse)
			nonNullFields.warm();
		var cache = declarationDigest == null
			? null : new CUnitCache(this, declarationDigest,
			previous != null && previous.settled == settled ? previous.indexes : null,
			keptEnv != null && !checkReuse ? keptEnv : null);
		if (keptEnv != null && checkReuse && cache != null
			&& !CUnitCache.sameFingerprint(keptEnv, cache.environment()))
			throw new InternalError("--check-reuse: kept HLC environment digest differs from a fresh one");
		var bootKeys = bootResult.keys;
		var globals = previous == null || globalSymbols == null
			? null : CModuleReuse.movedGlobals(this, previous, globalSymbols);
		var fingerprintsKept = previous != null && cache != null && globals != null && slotsSame
			&& CUnitCache.sameFingerprint(previous.environment, cache.environment())
			&& CModuleReuse.sameMap(previous.boot.keys, bootKeys)
			&& CModuleReuse.sameMap(previous.freshReturnKeys, freshReturnKeys);
		var inputs:HlcEmitInputs = {
			functions: functions,
			slots: functionSlots,
			cache: cache,
			cachedUnits: unitCache != null ? unitCache.entriesFor(CUnitCache.FORMAT) : new Map(),
			checkReuse: checkReuse,
			directory: directory,
			memo: memo,
			records: collected.records,
			sameAsPrev: sameAsPrev,
			precomputedDigests: precomputedDigests,
			fingerprintsKept: fingerprintsKept,
			filesKept: previous != null && directory == null && typesSame && slotsSame && globals != null
				&& previous.inlineAllocation == inlineAllocation && previous.debugLocals == debugLocals
				&& CEmitTables.sameOptionalTexts(previous.settled.natives, settled.natives),
			globalMoves: globals == null ? null : globals.moved
		};
		// A module's functions go to its own files, so the modules are lowered independently, the largest first so the threads
		// finish together.
		var functionPaths = collected.paths;
		var fileNames = previous != null && CEmitTables.sameTexts(previous.functionPaths, functionPaths)
			? previous.functionFiles : sourceFiles(functionPaths);
		var groupOf = new SymbolMap<Int>(), groups:Array<HlcModuleGroup> = [];
		for (index in 0...functions.length) {
			var moduleId = SymbolTable.intern(fileNames[index]), group = groupOf.get(moduleId);
			if (group == null) {
				group = groups.length;
				groupOf.set(moduleId, group);
				groups.push({module: fileNames[index], indices: []});
			}
			groups[group].indices.push(index);
		}
		groups.sort((a, b) -> b.indices.length - a.indices.length);
		var keptRecords:Array<Null<CGroupRecord>> = [for (_ in 0...groups.length) null];
		var dirtyIndices:Array<Int> = [];
		var canFastKeep = inputs.filesKept && inputs.fingerprintsKept && !checkReuse && inputs.globalMoves == null;
		for (groupIndex in 0...groups.length) {
			var kept = canFastKeep ? CModuleReuse.fastKeptGroup(this, groups[groupIndex], inputs) : null;
			if (kept != null)
				keptRecords[groupIndex] = kept;
			else
				dirtyIndices.push(groupIndex);
		}
		var results:Array<Null<HlcModuleGroupResult>> = [for (_ in 0...groups.length) null];
		var threads = 1;
		if (dirtyIndices.length > 0) {
			nonNullFields.warm();
			// Ensure `pureCalls` is initialized before worker threads read it.
			var _ = pureCalls;
			var module = this;
			if (dirtyIndices.length == 1) {
				var singleWorker:HlcEmitWorker = {
					lower: collected.collector ?? new CFunctionLower(module),
					digest: new compiler.core.WideDigest(),
					functions: new CText(4096),
					file: new CText(4096),
					unit: new CText(4096)
				};
				var gi = dirtyIndices[0];
				results[gi] = module.lowerModuleGroup(groups[gi], inputs, singleWorker);
			} else {
				threads = functions.length >= PARALLEL_MIN_FUNCTIONS
					? compiler.ir.pipeline.IrFunctionStages.irThreads() : 1;
				if (threads > dirtyIndices.length)
					threads = dirtyIndices.length;
				compiler.core.Parallel.forEachWith(dirtyIndices.length, threads, () -> ({
					lower: new CFunctionLower(module),
					digest: new compiler.core.WideDigest(),
					functions: new CText(),
					file: new CText(),
					unit: new CText()
				}:HlcEmitWorker), (dirtyPos, worker) -> {
					var gi = dirtyIndices[dirtyPos];
					results[gi] = module.lowerModuleGroup(groups[gi], inputs, worker);
				}, 1);
			}
		}
		var files:Array<HlcFile> = [];
		var defined:Array<Bool> = [for (_ in 0...slotTypes.length) false];
		var sameGroupSet = previous != null && CModuleReuse.sameGroupNames(previous.groups, groups);
		var allMetadataSame = previous != null && directory == null && !checkReuse && typesSame && slotsSame
			&& inputs.globalMoves == null && sameGroupSet
			&& CUnitCache.sameIntSet(previous.allocationTypes, allocationTypes);
		if (allMetadataSame && previous != null) {
			for (gi in dirtyIndices) {
				var res = results[gi], rec = res == null ? null : res.record;
				var prevGroup = previous.groups.get(groups[gi].module);
				if (rec == null || prevGroup == null || !CModuleReuse.sameGroupMetadata(prevGroup, rec)) {
					allMetadataSame = false;
					break;
				}
			}
		}
		var lastFiles:Map<String, HlcFile> = memo == null ? [] : memo.files;
		var canFastHeader = allMetadataSame && previous != null && previous.inlineAllocation == inlineAllocation
			&& previous.settled == settled && lastFiles.get("hlc.h") != null;
		var canFastImage = allMetadataSame && canFastHeader && previous != null
			&& CModuleReuse.keptImageTablesMatch(this, previous, typesSame && slotsSame, settled);
		var updateMapsInPlace = slotsSame && previous != null && memo != null && sameGroupSet && !checkReuse;
		var nextUnits:Null<Map<String, compiler.query.StoredBackendUnits.StoredBackendUnit>> =
			unitCache != null && !(dirtyIndices.length == 0 && slotsSame
			&& unitCache.currentFormat() == CUnitCache.FORMAT) ? [] : null;
		var nextBodies:Map<String, CEmitMemo.CBodyDigest> = updateMapsInPlace && memo != null ? memo.bodies : [];
		var nextGroups:Map<String, CGroupRecord> = updateMapsInPlace && previous != null ? previous.groups : [];
		for (groupIndex in 0...groups.length) {
			var group = groups[groupIndex], kept = keptRecords[groupIndex];
			for (index in group.indices)
				defined[functionSlots[index]] = true;
			if (kept != null) {
				for (entry in kept.files) {
					files.push(entry.file);
					if (!canFastImage)
						markUsed(entry.usage);
				}
				if (!canFastImage) {
					for (path in kept.sourcePaths.keys())
						sourcePaths.set(path, true);
					for (entry in kept.inlineSites)
						inlineSites.set(entry.slot, entry.sites);
				}
				if (kept.readsValueArrays)
					readsValueArrays = true;
				if (nextUnits != null)
					for (pos in 0...kept.names.length)
						nextUnits.set(kept.names[pos], kept.units[pos]);
				if (!updateMapsInPlace && memo != null) {
					for (pos in 0...kept.names.length) {
						var name = kept.names[pos], d = memo.bodies.get(name);
						if (d != null)
							nextBodies.set(name, d);
					}
					nextGroups.set(group.module, kept);
				}
				reusedFunctions += kept.names.length;
			} else {
				var result = results[groupIndex];
				if (result == null)
					throw new InternalError('C backend: no lowering of ${group.module}');
				for (entry in result.files) {
					files.push(entry.file);
					if (!canFastImage)
						markUsed(entry.usage);
				}
				if (!canFastImage) {
					for (path in result.sourcePaths.keys())
						sourcePaths.set(path, true);
					for (entry in result.inlineSites)
						inlineSites.set(entry.slot, entry.sites);
				}
				if (result.readsValueArrays)
					readsValueArrays = true;
				if (nextUnits != null)
					for (unit in result.units)
						nextUnits.set(unit.name, unit.unit);
				if (!updateMapsInPlace) {
					for (body in result.bodies)
						nextBodies.set(body.name, body.digest);
					var record = result.record;
					if (record != null)
						nextGroups.set(group.module, record);
				}
				reusedFunctions += result.reusedCount;
				loweredFunctions += result.loweredCount;
			}
		}
		if (unitCache != null && nextUnits != null)
			unitCache.recordUnits(CUnitCache.FORMAT, nextUnits);
		for (slot in 0...slotTypes.length)
			if (slotTypes[slot] >= 0 && !native[slot] && !defined[slot])
				throw new InternalError('C backend: slot $slot (${slotName(slot)}) has no IR function');
		files.sort((a, b) -> std.Comparison.compare(a.path, b.path));
		var smallText:Null<CText> = null;
		var headerFile:HlcFile;
		if (canFastHeader && previous != null && previous.readsValueArrays == readsValueArrays) {
			var prevHeader = lastFiles.get("hlc.h");
			if (prevHeader != null) {
				headerFile = prevHeader;
			} else {
				smallText = new CText(2048);
				header(smallText);
				headerFile = HlcFile.of("hlc.h", smallText, directory, null);
			}
		} else {
			smallText = new CText(2048);
			header(smallText);
			headerFile = HlcFile.of("hlc.h", smallText, directory, lastFiles.get("hlc.h"));
		}
		var result = [headerFile];
		for (file in files)
			result.push(file);
		var image:CImageRecord;
		if (canFastImage && previous != null) {
			image = previous.image;
		} else {
			var imageText = new CText();
			image = imageFile(imageText, previous, typesSame && slotsSame, settled, lastFiles.get("image.c"),
				directory, checkReuse);
		}
		result.push(image.file);
		if (!canFastImage)
			markUsed(image.usage);
		var nativesFile:HlcFile;
		var prevNatives = lastFiles.get("natives.txt");
		if (canFastImage && previous != null && sameDeclarations && prevNatives != null
			&& CEmitTables.sameNatives(previous.code, code) && CEmitTables.sameTexts(previous.code.strings,
			code.strings)
			&& !hasDispatchedCNatives(program)) {
			nativesFile = prevNatives;
		} else {
			if (canFastImage)
				for (slot in image.usedNatives)
					used.natives.set(slot, true);
			if (smallText == null)
				smallText = new CText(2048);
			else
				smallText.clear();
			smallText.add(new CNativeList(code, program, functions, used.natives).write());
			nativesFile = HlcFile.of("natives.txt", smallText, directory, prevNatives);
		}
		result.push(nativesFile);
		if (unitCache != null) {
			var state:Null<CEmitState> = null, records = collected.records;
			if (updateMapsInPlace && previous != null) {
				if (precomputedDigests != null)
					for (index in 0...functions.length) {
						var d = precomputedDigests[index];
						if (d != null) {
							var name = functions[index].name;
							if (nextBodies.get(name) != d)
								nextBodies.set(name, d);
						}
					}
				for (gi in dirtyIndices) {
					var res = results[gi];
					if (res != null) {
						for (body in res.bodies)
							nextBodies.set(body.name, body.digest);
						var rec = res.record;
						if (rec != null)
							nextGroups.set(groups[gi].module, rec);
					}
				}
			}
			var nextFiles:Map<String, HlcFile>;
			if (updateMapsInPlace && memo != null && sameFileKeys(memo.files, result)) {
				nextFiles = memo.files;
				for (file in result)
					if (nextFiles.get(file.path) != file)
						nextFiles.set(file.path, file);
			} else {
				nextFiles = [for (file in result) file.path => file];
			}
			if (records != null && cache != null && declarationDigest != null && globalSymbols != null) {
				var nextFunctions:Map<String, CFunctionRecord>;
				if (updateMapsInPlace && previous != null) {
					nextFunctions = previous.functions;
					for (index in 0...functions.length) {
						var name = functions[index].name, rec = records[index];
						if (nextFunctions.get(name) != rec)
							nextFunctions.set(name, rec);
					}
				} else {
					nextFunctions = [for (index in 0...functions.length) functions[index].name => records[index]];
				}
				var programNames = previous != null && sameProgramFunctionNames(previous.programFunctionNames,
					program.functions) ? previous.programFunctionNames : [for (fn in program.functions) fn.name];
				state = {
					declarations: declarationDigest,
					environment: cache.environment(),
					entryPoint: program.entryPoint,
					inlineAllocation: inlineAllocation,
					debugLocals: debugLocals,
					readsValueArrays: readsValueArrays,
					code: CEmitTables.snapshot(code),
					functionSlots: previous != null && typesSame && slotsSame
						&& CEmitTables.sameInts(previous.functionSlots, CEmitTables.functionSlots(code))
						? previous.functionSlots : CEmitTables.functionSlots(code),
					globalSymbols: globalSymbols,
					slots: slotTables,
					settled: settled,
					fieldCache: types.currentFieldCache(),
					indexes: cache.indexes,
					boot: bootResult,
					freshArrayReturns: freshArrayReturns,
					freshReturnKeys: freshReturnKeys,
					freshArrayCandidateCount: freshCandidateCount,
					nonNullFields: nonNullFields,
					allocationTypes: previous != null && CUnitCache.sameIntSet(previous.allocationTypes,
						allocationTypes)
						? previous.allocationTypes : allocationTypes,
					programFunctionNames: programNames,
					pureCalls: cachedPureCalls,
					functions: nextFunctions,
					groups: nextGroups,
					functionPaths: functionPaths,
					functionFiles: fileNames,
					image: image
				};
			}
			new CEmitMemo(unitCache, nextBodies, nextFiles, true, state).keep();
		}
		return result;
	}

	static function hasDispatchedCNatives(program:IrProgram):Bool {
		for (native in program.cNatives)
			if (compiler.backend.hl.lower.HlLoweringDecisions.directCNative(native) == null)
				return true;
		return false;
	}

	static function sameFileKeys(previous:Map<String, HlcFile>, files:Array<HlcFile>):Bool {
		var count = 0;
		for (_ in previous.keys())
			count++;
		if (count != files.length)
			return false;
		for (file in files)
			if (!previous.exists(file.path))
				return false;
		return true;
	}

	static function sameProgramFunctionNames(previous:Array<String>,
			current:Array<compiler.ir.IrFunction>):Bool {
		if (previous.length != current.length)
			return false;
		for (i in 0...previous.length)
			if (previous[i] != current[i].name)
				return false;
		return true;
	}

	/** Interns again the staged operations collected on a worker thread, in exact order. */
	function replayStaged(buffer:CFunctionLower.CCollectStageBuffer, start:Int, end:Int,
			ops:Null<Array<CCollectOp>>):Void {
		if (ops != null) {
			recordedTypes.clear();
			recorded = ops;
		} else {
			recorded = null;
		}
		var kinds = buffer.kinds;
		var payloads = buffer.payloads;
		var strings = buffer.strings;
		var enumNames = buffer.enumNames;
		var enumCtors = buffer.enumCtors;
		for (i in start...end) {
			var payload = payloads[i];
			switch kinds[i] {
				case CFunctionLower.CCollectStageBuffer.OP_TYPE:
					collectTypeById(payload);
				case CFunctionLower.CCollectStageBuffer.OP_HEADER:
					collectRuntimeHeader(CFunctionLower.CCollectStageBuffer.headerFromInt(payload));
				case CFunctionLower.CCollectStageBuffer.OP_TEXT:
					collectStringConstant(strings[payload]);
				case CFunctionLower.CCollectStageBuffer.OP_ENUM_CONST:
					collectEnumConstant(enumNames[payload], enumCtors[payload]);
				case CFunctionLower.CCollectStageBuffer.OP_ALLOC:
					var type = collectTypeById(payload);
					if (types.kind(type) == HlType.Obj)
						collectAllocation(type, payload);
				case CFunctionLower.CCollectStageBuffer.OP_CALL_ERROR_IF_DYN:
					var type = collectTypeById(payload);
					if (types.kind(type) == HlType.Dyn)
						collectStringConstant(compiler.backend.hl.lower.HlLoweringDecisions.CALL_ERROR);
				default:
			}
		}
		recorded = null;
	}

	/**
	 * Interns everything the functions use, in slot order (`CFunctionLower.collect`): a frozen function the last build
	 * collected, under the same declarations, interns again what it did then without decoding a packed or stored body. When
	 * enough functions need fresh collection, worker threads stage their collection ops and source anchors in parallel, and
	 * the main thread replays them into the module tables in exact slot order.
	 */
	function collectFunctions(functions:Array<compiler.ir.IrFunction>, functionSlots:Array<Int>,
			previous:Null<CEmitState>, sameAsPrev:Null<Array<Bool>>, sameDeclarations:Bool, warm:Bool,
			checkReuse:Bool):{
				records:Null<Array<CFunctionRecord>>,
				paths:Array<String>,
				collector:Null<CFunctionLower>
			} {
		var threads = functions.length >= PARALLEL_MIN_FUNCTIONS
			? compiler.ir.pipeline.IrFunctionStages.irThreads() : 1;
		var dirtyIndices:Null<Array<Int>> = null;
		var prevRecords:Null<Array<Null<CFunctionRecord>>> = null;
		var prevOps:Null<Array<Null<Array<CCollectOp>>>> = null;
		if (threads > 1) {
			dirtyIndices = [];
			prevRecords = [];
			prevRecords.resize(functions.length);
			prevOps = [];
			prevOps.resize(functions.length);
			for (index in 0...functions.length) {
				var fn = functions[index],
					frozen = fn.bodyFrozen(),
					last = previous == null ? null : previous.functions.get(fn.name);
				var unchanged = last != null && (sameAsPrev != null ? sameAsPrev[index]
					: (last.fn == fn && last.frozen && frozen));
				if (!unchanged)
					last = null;
				prevRecords[index] = last;
				var before = last != null && sameDeclarations ? last.ops : null;
				prevOps[index] = before;
				if (before == null || checkReuse)
					dirtyIndices.push(index);
			}
		}
		if (dirtyIndices != null && prevRecords != null && prevOps != null
			&& dirtyIndices.length >= PARALLEL_MIN_FUNCTIONS && threads > 1) {
			if (threads > dirtyIndices.length)
				threads = dirtyIndices.length;
			// Ensure `pureCalls` is initialized before worker threads construct `CFunctionLower`.
			var _ = pureCalls;
			var stagedBuffers:Array<Null<CFunctionLower.CCollectStageBuffer>> = [];
			stagedBuffers.resize(dirtyIndices.length);
			var stagedStarts:Array<Int> = [];
			stagedStarts.resize(dirtyIndices.length);
			var stagedEnds:Array<Int> = [];
			stagedEnds.resize(dirtyIndices.length);
			var stagedSources:Array<Null<CFunctionSource>> = [];
			stagedSources.resize(dirtyIndices.length);
			var module = this;
			var dirtyPosOf:Array<Int> = [];
			dirtyPosOf.resize(functions.length);
			for (i in 0...functions.length)
				dirtyPosOf[i] = -1;
			for (pos in 0...dirtyIndices.length)
				dirtyPosOf[dirtyIndices[pos]] = pos;
			compiler.core.Parallel.forEachWith(dirtyIndices.length, threads, () -> ({
				lower: new CFunctionLower(module),
				seenTypes: new Map<Int, Bool>(),
				stage: new CFunctionLower.CCollectStageBuffer()
			}), (dirtyPos, worker) -> {
				var index = dirtyIndices[dirtyPos];
				var fn = functions[index];
				var last = prevRecords[index];
				var stage = worker.stage;
				var start = stage.opCount();
				var decodedBody = fn.encodedBody();
				try
					worker.lower.collectStaged(decodedBody, stage, worker.seenTypes)
				catch (error:CFunctionLower.HlcUnsupported)
					throw error
				catch (error:InternalError)
					throw new InternalError('C backend, collecting ${decodedBody.name}: ${error.message}');
				stagedBuffers[dirtyPos] = stage;
				stagedStarts[dirtyPos] = start;
				stagedEnds[dirtyPos] = stage.opCount();
				stagedSources[dirtyPos] = module.functionSource(fn, decodedBody, last, warm);
			}, 1);
			var records:Array<CFunctionRecord> = [], paths:Array<String> = [];
			for (index in 0...functions.length) {
				var fn = functions[index],
					frozen = fn.bodyFrozen(),
					last = prevRecords[index],
					before = prevOps[index],
					dirtyPos = dirtyPosOf[index];
				var ops:Null<Array<CCollectOp>> = null;
				var source:CFunctionSource;
				if (dirtyPos < 0 && before != null) {
					collectAgain(before);
					ops = before;
					source = functionSource(fn, null, last, warm);
				} else {
					var stagedBuffer = stagedBuffers[dirtyPos];
					var stagedSource = stagedSources[dirtyPos];
					if (stagedBuffer == null || stagedSource == null)
						throw new InternalError('C backend: missing staged collection for ${fn.name}');
					if (warm)
						ops = [];
					replayStaged(stagedBuffer, stagedStarts[dirtyPos], stagedEnds[dirtyPos], ops);
					if (before != null && ops != null && !CModuleReuse.sameOps(before, ops))
						throw new InternalError('--check-reuse: kept HLC collection of ${fn.name} differs from a fresh one');
					source = stagedSource;
				}
				paths.push(source.file);
				if (warm) {
					if (last != null && last.ops == ops && last.source == source && last.fn == fn
						&& last.frozen == frozen)
						records.push(last);
					else {
						var rec = new CFunctionRecord(fn, frozen, source, ops);
						if (last != null && last.ops == ops && last.source == source) {
							rec.interfaceKey = last.interfaceKey;
							rec.fingerprint = last.fingerprint;
						}
						records.push(rec);
					}
				}
			}
			return {records: warm ? records : null, paths: paths, collector: null};
		}
		var collector:Null<CFunctionLower> = null,
			records:Array<CFunctionRecord> = [],
			paths:Array<String> = [];
		for (index in 0...functions.length) {
			var fn = functions[index],
				frozen = fn.bodyFrozen(),
				last = previous == null ? null : previous.functions.get(fn.name);
			var unchanged = last != null && (sameAsPrev != null ? sameAsPrev[index]
				: (last.fn == fn && last.frozen && frozen));
			if (!unchanged)
				last = null;
			var before = last != null && sameDeclarations ? last.ops : null,
				ops:Null<Array<CCollectOp>> = null,
				decodedBody:Null<compiler.ir.IrBody> = null;
			if (before != null && !checkReuse) {
				collectAgain(before);
				ops = before;
			} else {
				if (collector == null)
					collector = new CFunctionLower(this);
				if (warm) {
					ops = [];
					recordedTypes.clear();
					recorded = ops;
				}
				decodedBody = fn.encodedBody();
				try
					collector.collect(decodedBody, functionSlots[index])
				catch (error:CFunctionLower.HlcUnsupported)
					throw error
				catch (error:InternalError)
					throw new InternalError('C backend, collecting ${decodedBody.name}: ${error.message}');
				recorded = null;
				if (before != null && ops != null && !CModuleReuse.sameOps(before, ops))
					throw new InternalError('--check-reuse: kept HLC collection of ${decodedBody.name} differs from a fresh one');
			}
			var source = functionSource(fn, decodedBody, last, warm);
			paths.push(source.file);
			if (warm) {
				if (last != null && last.ops == ops && last.source == source && last.fn == fn && last.frozen == frozen)
					records.push(last);
				else {
					var rec = new CFunctionRecord(fn, frozen, source, ops);
					if (last != null && last.ops == ops && last.source == source) {
						rec.interfaceKey = last.interfaceKey;
						rec.fingerprint = last.fingerprint;
					}
					records.push(rec);
				}
			}
		}
		return {records: warm ? records : null, paths: paths, collector: collector};
	}

	static function sortedKeys(set:Map<Int, Bool>):Array<Int> {
		var keys = [for (key in set.keys()) key];
		keys.sort((a, b) -> a - b);
		return keys;
	}

	/**
	 * `image.c`, and what it was made of: the last build's when every table and name it is written from is the same
	 * (`tablesSame` answers for the types and slots).
	 */
	function imageFile(text:CText, previous:Null<CEmitState>, tablesSame:Bool, settled:CSettledNames,
			lastFile:Null<HlcFile>, directory:Null<HlcDirectory>, checkReuse:Bool):CImageRecord {
		var usedTypes = sortedKeys(used.types),
			usedGlobals = sortedKeys(used.globals),
			usedNatives = sortedKeys(used.natives),
			allocations = sortedKeys(allocationTypes);
		var paths = [for (pathId in sourcePaths.keys()) pathId.name()];
		std.Comparison.sort(paths);
		var prevImage = previous == null ? null : previous.image;
		var keptSites = prevImage != null && tablesSame
			&& CModuleReuse.sameInlineSites(prevImage.inlineSites, inlineSites);
		var inlineTable = prevImage != null && keptSites && !checkReuse
			? prevImage.inlineTable
			: CInlineTable.encode([for (slot in inlineSites.keys()) slot], cNames, inlineSites);
		if (keptSites && checkReuse && prevImage != null && !CModuleReuse.sameTable(prevImage.inlineTable, inlineTable))
			throw new InternalError("--check-reuse: kept HLC inline table differs from a fresh one");
		var kept = CModuleReuse.keptImage(this, previous, tablesSame, settled, directory, usedTypes, usedGlobals,
			usedNatives, allocations, paths, inlineTable);
		if (kept != null && !checkReuse)
			return kept;
		var image = new CImage(this), usage = image.named();
		text.clear();
		declarations(usage, text);
		image.write(text, inlineTable);
		var file = HlcFile.of("image.c", text, directory, lastFile);
		if (kept != null && !file.same(kept.file))
			throw new InternalError("--check-reuse: kept HLC image.c differs from a fresh one");
		return {
			file: file,
			usage: usage,
			usedTypes: usedTypes,
			usedGlobals: usedGlobals,
			usedNatives: usedNatives,
			allocationTypes: allocations,
			sourcePaths: paths,
			inlineTable: inlineTable,
			inlineSites: inlineSites
		};
	}

	/**
	 * Lowers the functions of one module into its files: in slot order, a new part file once one holds FILE_SIZE bytes,
	 * as a C compiler's time grows with a file's functions and the largest modules would otherwise be the whole build's time.
	 * A function whose stored unit has the same fingerprint replays it. It reads the module and writes only what it returns,
	 * so the modules may be lowered on several threads.
	 */
	function lowerModuleGroup(group:HlcModuleGroup, inputs:HlcEmitInputs, worker:HlcEmitWorker):HlcModuleGroupResult {
		var memo = inputs.memo, cache = inputs.cache, records = inputs.records;
		var digests:Array<CEmitMemo.CBodyDigest> = [];
		var fingerprints:Array<compiler.query.StoredBackendUnits.BackendUnitFingerprint> = [];
		if (cache != null) {
			var precomputed = inputs.precomputedDigests;
			for (index in group.indices) {
				var fn = inputs.functions[index];
				var cached = precomputed == null ? null : precomputed[index];
				var encoded = cached != null ? cached
					: CUnitCache.bodyDigest(fn, memo == null ? null : memo.bodies.get(fn.name), worker.digest);
				digests.push(encoded);
				fingerprints.push(CModuleReuse.fingerprintOf(this, inputs, cache, index, encoded, worker.digest));
			}
		}
		var last = CModuleReuse.lastGroup(group, inputs, fingerprints);
		if (last != null && !inputs.checkReuse)
			return CModuleReuse.keptGroup(group, last, digests);
		var lastFiles:Map<String, HlcFile> = memo == null ? [] : memo.files;
		var lower = worker.lower, buffer = worker.functions, fileUsage = new HlcUsage(), path = group.module, part = 1;
		var files:Array<{file:HlcFile, usage:HlcUsage}> = [];
		// Makes the file of the functions in `buffer`, which the next one's then take.
		function finish():Void {
			var text = worker.file;
			text.clear();
			declarations(fileUsage, text);
			text.addText(buffer);
			files.push({file: HlcFile.of(path, text, inputs.directory, lastFiles.get(path)), usage: fileUsage});
			buffer.clear();
		}
		buffer.clear();
		var paths = new SymbolMap<Bool>(), reads = false, reusedCount = 0, loweredCount = 0;
		var sites:Array<CFunctionSites> = [];
		var units:Array<{name:String, unit:compiler.query.StoredBackendUnits.StoredBackendUnit}> = [];
		var bodies:Array<{name:String, digest:CEmitMemo.CBodyDigest}> = [];
		var position = 0;
		for (index in group.indices) {
			var fn = inputs.functions[index], slot = inputs.slots[index];
			if (buffer.length >= FILE_SIZE) {
				finish();
				part++;
				path = Paths.withoutExtension(group.module) + '.part$part.c';
				fileUsage = new HlcUsage();
			}
			// A file declares its own functions too: the prototype puts each in the generated code's section (`HLC_FUNCTION`).
			fileUsage.functions.set(slot, true);
			if (cache == null) {
				lowerFunction(lower, fn.encodedBody(), slot, buffer, fileUsage, paths);
				var lowered = lower.inlineSites;
				if (lowered != null)
					sites.push({slot: slot, sites: lowered});
				if (lower.readsValueArrays)
					reads = true;
				loweredCount++;
			} else {
				bodies.push({name: fn.name, digest: digests[position]});
				var fingerprint = fingerprints[position++],
					stored = inputs.cachedUnits.get(fn.name);
				var decoded = stored != null && CUnitCache.sameFingerprint(stored.fingerprint, fingerprint)
					? CUnitCache.decode(stored.bytes) : null;
				var replayed = decoded != null ? new HlcUsage() : null;
				if (stored != null && decoded != null && replayed != null && cache.replayUsage(decoded, replayed)) {
					if (inputs.checkReuse) {
						var fresh = worker.unit, freshUsage = new HlcUsage(), freshPaths = new SymbolMap<Bool>();
						fresh.clear();
						lowerFunction(lower, fn.encodedBody(), slot, fresh, freshUsage, freshPaths);
						if (!CUnitCache.hasText(decoded, fresh) || lower.readsValueArrays != decoded.readsValueArrays
							|| !CUnitCache.sameUsage(freshUsage, replayed)
							|| !CUnitCache.samePaths(freshPaths, decoded.sourcePaths)
							|| !CUnitCache.sameSites(lower.inlineSites, decoded.inlineSites))
							throw new InternalError('--check-reuse: cached HLC unit for ${fn.name} differs from fresh lowering');
					}
					buffer.addBytes(decoded.bytes, decoded.textStart, decoded.textLength);
					var cachedSites = decoded.inlineSites;
					if (cachedSites != null)
						sites.push({slot: slot, sites: cachedSites});
					CUnitCache.mergeUsage(replayed, fileUsage);
					for (path in decoded.sourcePaths)
						paths.set(SymbolTable.intern(path), true);
					if (decoded.readsValueArrays)
						reads = true;
					units.push({name: fn.name, unit: stored});
					reusedCount++;
				} else {
					var text = worker.unit, unitUsage = new HlcUsage(), unitPaths = new SymbolMap<Bool>();
					text.clear();
					lowerFunction(lower, fn.encodedBody(), slot, text, unitUsage, unitPaths);
					var unitReads = lower.readsValueArrays, unitSites = lower.inlineSites;
					if (unitSites != null)
						sites.push({slot: slot, sites: unitSites});
					buffer.addText(text);
					CUnitCache.mergeUsage(unitUsage, fileUsage);
					for (path in unitPaths.keys())
						paths.set(path, true);
					if (unitReads)
						reads = true;
					units.push({
						name: fn.name,
						unit: compiler.query.StoredBackendUnits.makeUnit(fn.name, fingerprint,
							cache.encode(text, unitReads, unitUsage, unitPaths, unitSites))
					});
					loweredCount++;
				}
			}
		}
		finish();
		if (last != null && !CModuleReuse.sameFiles(last.files, files))
			throw new InternalError('--check-reuse: kept HLC files of ${group.module} differ from fresh ones');
		return {
			files: files,
			sourcePaths: paths,
			inlineSites: sites,
			readsValueArrays: reads,
			units: units,
			bodies: bodies,
			reusedCount: reusedCount,
			loweredCount: loweredCount,
			record: records == null || cache == null ? null : {
				names: [for (unit in units) unit.name],
				units: [for (unit in units) unit.unit],
				files: files,
				sourcePaths: paths,
				inlineSites: sites,
				readsValueArrays: reads
			}
		};
	}

	static function lowerFunction(lower:CFunctionLower, body:compiler.ir.IrBody, slot:Int, output:CText,
			usage:HlcUsage, paths:SymbolMap<Bool>):Void
		try
			lower.lower(body, slot, output, usage, paths)
		catch (error:CFunctionLower.HlcUnsupported)
			throw error
		catch (error:InternalError)
			throw new InternalError('C backend, lowering ${body.name}: ${error.message}');

	/** Records what a file names among what every file names (`used`), which `image.c` defines. */
	function markUsed(names:HlcUsage):Void {
		for (index in names.types.keys())
			used.types.set(index, true);
		for (index in names.globals.keys())
			used.globals.set(index, true);
		for (index in names.natives.keys())
			used.natives.set(index, true);
		if (names.memberNames)
			used.memberNames = true;
	}

	static final INCLUDE = '#include "hlc.h"\n\n';
	static inline final FILE_SIZE = 600000;
	static inline final PARALLEL_MIN_FUNCTIONS = 32;

	/**
	 * The Haxe source most of `fn`'s rows come from, which its function is grouped by, and the anchors that say so; `last`'s
	 * record of the same frozen function when its anchors are still of the same files and lines, without decoding a packed body.
	 */
	function functionSource(fn:compiler.ir.IrFunction, decodedBody:Null<compiler.ir.IrBody>,
			last:Null<CFunctionRecord>, recording:Bool):CFunctionSource {
		var sources = code.sources;
		if (last != null) {
			var kept = CModuleReuse.keptSource(sources, last);
			if (kept != null)
				return kept;
		}
		var body = decodedBody ?? fn.encodedBody();
		var counts = new SymbolMap<Int>(), best = "", bestCount = 0;
		var callAnchors:Array<Int> = [];
		var anchors:Array<Int> = [], anchorPaths:Array<String> = [], lines:Array<Int> = [];
		// Rows of one anchor mostly follow each other: each run is counted once, so its path is looked up once.
		var anchor = -1, run = 0;
		function count():Void {
			if (run == 0)
				return;
			var path = sources.path(anchor),
				pathId = SymbolTable.intern(path),
				total = (counts.get(pathId) ?? 0) + run;
			counts.set(pathId, total);
			if (total > bestCount || (total == bestCount && path < best)) {
				best = path;
				bestCount = total;
			}
			// Only a build that records them needs the anchors.
			if (recording && !anchors.contains(anchor)) {
				anchors.push(anchor);
				anchorPaths.push(path);
				lines.push(sources.line(anchor));
			}
			run = 0;
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var position = body.position(row);
				if (position.located()) {
					if (position.anchor() != anchor) {
						count();
						anchor = position.anchor();
					}
					run++;
				}
				// The calls an inlined row went through are lines of the inline table, which move with their anchors.
				var at = position;
				while (recording && at.isInlined()) {
					at = at.inlinedAt();
					if (at.located() && !callAnchors.contains(at.anchor()))
						callAnchors.push(at.anchor());
				}
				row = body.nextRow(row);
			}
		}
		count();
		for (call in callAnchors)
			if (!anchors.contains(call)) {
				anchors.push(call);
				anchorPaths.push(sources.path(call));
				lines.push(sources.line(call));
			}
		return {
			anchors: anchors,
			paths: anchorPaths,
			lines: lines,
			file: best
		};
	}

	/** Each function's file, from the source it comes from (`functionSource`), so functions group by module. */
	function sourceFiles(paths:Array<String>):Array<String> {
		var distinct = new SymbolMap<Bool>(), names = new SymbolMap<String>(), taken = new SymbolMap<Bool>();
		for (path in paths)
			distinct.set(SymbolTable.intern(path), true);
		var sorted = [for (id in distinct.keys()) id.name()];
		std.Comparison.sort(sorted);
		for (path in sorted) {
			var base = path == "" ? "generated" : Paths.withoutExtension(Paths.withoutDirectory(path));
			var name = identifier(base), suffix = 1;
			while (taken.exists(SymbolTable.intern(name.toLowerCase())) || name == "image" || name == "hlc")
				name = identifier(base) + "_" + (++suffix);
			taken.set(SymbolTable.intern(name.toLowerCase()), true);
			names.set(SymbolTable.intern(path), name + ".c");
		}
		return [for (path in paths) {
			var name = names.get(SymbolTable.intern(path));
			if (name == null)
				throw new InternalError('C backend: missing file name for $path');
			name;
		}];
	}

	/**
	 * `hlc.h`: the SDK's `hlc_prelude.h`, what every program's C shares, with this program's options defined before it, and
	 * after it what depends on the program.
	 */
	function header(buffer:CText):Void {
		buffer.add("/* Generated by Haxeon's C backend (docs/design/AOT_BACKEND.md). */\n");
		buffer.add("#ifndef HLC_GENERATED_H\n#define HLC_GENERATED_H\n");
		if (inlineAllocation)
			buffer.add("#define HLC_INLINE_ALLOCATION\n");
		// the generated code's stores are a family of write barriers of their own (gc_write.h)
		buffer.add('#define HL_GC_WRITE_FAMILY "aot"\n');
		buffer.add("#include <hlc_prelude.h>\n");
		buffer.add("#ifndef hlc_atomic_load\n");
		buffer.add("#if defined(__GNUC__)\n");
		buffer.add("#define hlc_atomic_load(p) __atomic_load_n((p), __ATOMIC_ACQUIRE)\n");
		buffer.add("#define hlc_atomic_store(p, v) __atomic_store_n((p), (v), __ATOMIC_RELEASE)\n");
		buffer.add("#else\n");
		buffer.add("#define hlc_atomic_load(p) (*(p))\n");
		buffer.add("#define hlc_atomic_store(p, v) (*(p) = (v))\n");
		buffer.add("#endif\n");
		buffer.add("#endif\n\n");
		// Branch hints for inline fast paths and noreturn on hl_jit_null_field_access so null-check error paths stay cold
		// and the C compiler can propagate non-nullness past field checks.
		buffer.add("#if defined(__GNUC__)\n");
		buffer.add("#ifndef HLC_LIKELY\n");
		buffer.add("#define HLC_LIKELY(x) __builtin_expect(!!(x), 1)\n");
		buffer.add("#define HLC_UNLIKELY(x) __builtin_expect(!!(x), 0)\n");
		buffer.add("#endif\n");
		buffer.add("void hl_jit_null_field_access( int fhash ) __attribute__((noreturn));\n");
		buffer.add("#else\n");
		buffer.add("#ifndef HLC_LIKELY\n");
		buffer.add("#define HLC_LIKELY(x) (x)\n");
		buffer.add("#define HLC_UNLIKELY(x) (x)\n");
		buffer.add("#endif\n");
		buffer.add("#endif\n\n");
		if (readsValueArrays) {
			var helper = new CText(), helperUsage = new HlcUsage();
			valueArrayHelper(helper, helperUsage);
			declarations(helperUsage, buffer, false);
			buffer.addText(helper);
			markUsed(helperUsage);
		}
		buffer.add("\n#endif\n");
	}

	/**
	 * A native under a name of its own (`functionPointer`): with gcc and clang a native of the VM or the runtime is its C symbol
	 * (an asm label), with MSVC's compilers on 64-bit Windows the linker binds the name to it (`/alternatename`, as C symbols
	 * there have no prefix), else the native is the pointer the runtime resolved for its slot, which the entry point copies to
	 * `hlc_np_` before anything runs (`CImage`).
	 */
	function nativeDeclaration(slot:Int, buffer:CText, target:HlcUsage):Void {
		var signature = types.signature(slotTypes[slot]);
		var result = types.cType(signature.result, target),
			arguments = [for (type in signature.arguments) types.cType(type, target)].join(",");
		if (arguments == "")
			arguments = "void";
		var name = nativeNames[slot], pointer = nativePointers[slot];
		buffer.add('extern void *$pointer;\n');
		if (nativeSymbols[slot] != null)
			buffer.add('#if defined(__GNUC__)\nextern HLC_NOMERGE $result $name($arguments) HLC_SYMBOL("${nativeSymbols[slot]}");\n'
				+ '#elif defined(_MSC_VER) && defined(_WIN64)\nextern HLC_NOMERGE $result $name($arguments);\n'
				+ '#pragma comment(linker, "/alternatename:$name=${nativeSymbols[slot]}")\n#else\n');
		buffer.add('#define $name (($result (*)($arguments))$pointer)\n');
		if (nativeSymbols[slot] != null)
			buffer.add("#endif\n");
	}

	/**
	 * Writes to `output` the declarations of what a C text names (its usage, recorded while it was written), which come before it: the
	 * typedefs and definitions of its structs, the type descriptors, globals and allocation descriptors it reads, the natives
	 * it calls and the prototypes of the generated functions it names, each kind sorted by name. Each file declares only what
	 * it uses, so a file is not compiled again when a declaration it does not use changes, and no file parses the whole
	 * program's. The declarations record the structs they name in turn. It changes nothing but `names`, so the files may be made
	 * on several threads; what every file names is recorded by `markUsed`.
	 */
	function declarations(names:HlcUsage, output:CText, include = true):Void {
		var natives = sorted(names.natives, slot -> {
			var name = nativeNames[slot];
			if (name == null)
				throw new InternalError('C backend: missing native name for slot $slot');
			name;
		}),
			functions = sorted(names.functions, slot -> cNames[slot]);
		// The structs that the natives' and the functions' signatures name, which their declarations record as they are written: the
		// typedefs come first, so they are recorded before.
		for (slot in natives)
			nameSignature(slot, names);
		for (slot in functions)
			nameSignature(slot, names);
		var structNames = types.structNames;
		if (structNames == null)
			throw new InternalError("C backend: struct names not settled");
		var defined = sorted(names.structs, index -> structNames[index]);
		types.nameFields(defined, names);
		if (include)
			output.add(INCLUDE);
		// The definitions name the structs of their fields, which need typedefs too.
		for (index in sorted(names.structs, index -> structNames[index]))
			output.add("typedef struct ").add(structNames[index]).add(" ").add(structNames[index]).add(";\n");
		types.structDefinitions(defined, output, names);
		for (index in sorted(names.types, index -> typeNames[index]))
			output.add("extern hl_type *").add(typeNames[index]).add(";\n");
		for (index in sorted(names.globals, index -> globalNames[index]))
			output.add("extern void *").add(globalNames[index]).add(";\n");
		for (index in sorted(names.allocations, index -> allocationNames[index]))
			output.add("extern hl_jit_alloc_data ").add(allocationNames[index]).add(";\n");
		for (slot in natives)
			nativeDeclaration(slot, output, names);
		for (slot in functions) {
			output.add("HLC_FUNCTION ");
			writePrototype(slot, null, names, output);
			output.add("; /* ").add(slotName(slot)).add(" */\n");
		}
		output.add("\n");
	}

	/** Records the structs the signature of slot `slot` names in `target`. */
	function nameSignature(slot:Int, target:HlcUsage):Void {
		types.cType(types.result(slotTypes[slot]), target);
		for (type in types.arguments(slotTypes[slot]))
			types.cType(type, target);
	}

	/** The indices of `set` sorted by their C names, so declarations are in the same order in every build. */
	static function sorted(set:Map<Int, Bool>, name:(Int) -> String):Array<Int> {
		var keyed = [for (index in set.keys()) {
			index: index, name: name(index)
		}];
		keyed.sort((a, b) -> std.Comparison.compare(a.name, b.name));
		return [for (entry in keyed) entry.index];
	}

	/**
	 * `hlc_value_array_view`: the value array a header leads to, as `HlArrayLower.resolveValueArrayView` resolves it (the header
	 * itself, or a forwarding header's data; null for anything else), and its stride in bytes.
	 */
	function valueArrayHelper(buffer:CText, usage:HlcUsage):Void {
		var header =
			functionPointer(requireSlot(compiler.backend.hl.lower.HlLoweringDecisions.VALUE_ARRAY_HEADER_TYPE), usage),
			forward =
				functionPointer(requireSlot(compiler.backend.hl.lower.HlLoweringDecisions.VALUE_ARRAY_FORWARD_TYPE),
				usage);
		buffer.add("static hl_type *hlc_value_array_header_t, *hlc_value_array_forward_t;\n");
		buffer.add("static inline vbyte *hlc_value_array_view( void *header, int *stride ) {\n");
		buffer.add("\thl_type *t = header ? ((vdynamic*)header)->t : &hlt_void;\n\tvbyte *a;\n");
		buffer.add('\thl_type *ht = hlc_atomic_load(&hlc_value_array_header_t);\n');
		buffer.add('\tif( !ht ) { ht = (hl_type*)$header(); hlc_atomic_store(&hlc_value_array_header_t, ht); }\n');
		buffer.add("\tif( t == ht ) a = (vbyte*)header;\n\telse {\n");
		buffer.add('\t\thl_type *ft = hlc_atomic_load(&hlc_value_array_forward_t);\n');
		buffer.add('\t\tif( !ft ) { ft = (hl_type*)$forward(); hlc_atomic_store(&hlc_value_array_forward_t, ft); }\n');
		buffer.add('\t\tif( t != ft ) return NULL;\n');
		buffer.add('\t\ta = *(vbyte**)((vbyte*)header + ${compiler.backend.hl.lower.HlLoweringDecisions.ARRAY_DATA_OFFSET});\n\t}\n');
		buffer.add('\tif( a ) *stride = (int)(*(unsigned int*)(a + ${compiler.backend.hl.lower.HlLoweringDecisions.VALUE_ARRAY_STRIDE_OFFSET}) >> 3);\n');
		buffer.add("\treturn a;\n}\n\n");
	}
}
