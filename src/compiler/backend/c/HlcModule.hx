package compiler.backend.c;

import compiler.backend.c.HlcTypes.HlcUsage;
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

/** One generated C file: its path in the output directory and its text. */
typedef HlcFile = {
	final path:String;
	final content:String;
}

private typedef HlcModuleGroupResult = {
	final files:Array<{file:HlcFile, usage:HlcUsage}>;
	final sourcePaths:Array<String>;
	final readsValueArrays:Bool;
	final units:Array<{name:String, unit:compiler.query.StoredBackendUnits.StoredBackendUnit}>;
	final reusedCount:Int;
	final loweredCount:Int;
}

/**
 * The C sources of one HashLink assembly (docs/design/AOT_BACKEND.md): `hlc.h` with what every file shares, one file per
 * Haxe source of the functions, each with the declarations it uses, and `image.c` (`HlcImage`) with the module image the
 * runtime builds its types from, the slot table and the layout checks. `code`, `symbols` and `slots` are the assembly's;
 * `program` is the program it lowered.
 */
@:allow(compiler.backend.c.HlcFunctionLower)
@:allow(compiler.backend.c.HlcImage)
@:allow(compiler.backend.c.HlcUnitCache)
@:nullSafety(Strict)
class HlcModule {
	public final code:HlCode;
	public final symbols:HlSymbolTable;
	public final types:HlcTypes;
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
	final cNames:Array<String> = [];
	final cNameSlots:SymbolMap<Int> = new SymbolMap();
	final native:Array<Bool> = [];

	/** The C symbol of each native the program calls directly (by slot), null for those called through the slot table. */
	final nativeSymbols:Array<Null<String>> = [];
	final objects:SymbolMap<IrObject> = new SymbolMap();

	/** The program's objects and typed interface entries as `HlLower`'s analyses read them. */
	public final view:compiler.backend.hl.lower.HlLoweringView;

	/** The program's natives whose calls resize no array, by symbol id (`IrLoopBounds.pureNativeCalls`). */
	public final pureCalls:Map<Int, Bool>;

	/** The program's ordinary C functions by name (`CNativeCall`). */
	public final cNatives:SymbolMap<compiler.ir.Ir.IrCNative> = new SymbolMap();

	/** Whether a function reads value arrays inline, which `hlc.h`'s view helper serves. */
	public var readsValueArrays = false;

	/** How many functions `emit` reused from `StoredBackendUnits` vs lowered fresh. */
	public var reusedFunctions(default, null) = 0;

	public var loweredFunctions(default, null) = 0;

	/** The object types allocated inline. */
	final allocationTypes:Map<Int, Bool> = [];

	/** Read-only snapshots populated during `collect()` so parallel lowering never mutates `symbols`. */
	final collectedTypes:Map<Int, Int> = [];
	final collectedRuntimeHeaders:Map<compiler.backend.hl.incremental.HlSymbolRequest.HlRuntimeHeader, Int> = [];
	final collectedStringConstants:SymbolMap<Int> = new SymbolMap();
	final collectedEnumConstants:SymbolMap<Int> = new SymbolMap();

	/** Pre-populated non-null field maps per class so parallel lowering only reads them. */
	final nonNullFieldsByClass:SymbolMap<SymbolMap<Bool>> = new SymbolMap();
	final emptyNonNullFields:SymbolMap<Bool> = new SymbolMap();

	/**
	 * Whether the functions are being collected (`HlcFunctionLower.collect`): their lowering interns what it uses and is
	 * handed no C names, as it writes nothing. `settleNames` ends it.
	 */
	var collecting = true;

	/**
	 * The type and global tables' lengths once the collection has interned everything the functions use (`emit`): lowering
	 * only reads the tables, and a type or global it would add is a difference between collecting and writing, reported as such.
	 */
	var typeLimit = 0x7FFFFFFF;

	var globalLimit = 0x7FFFFFFF;

	/** The C names of types, globals and natives (`HlcStableNames`), by table position, settled after the collection. */
	var typeNames:Array<String> = [];

	var globalNames:Array<String> = [];
	var allocationNames:Array<String> = [];
	var nativeNames:Array<Null<String>> = [];
	var nativePointers:Array<Null<String>> = [];

	/** What the text being written names (`use`), which its declarations are made from. */
	var usage:Null<HlcUsage>;

	/** What every file names, which `image.c` defines and the entry point fills. */
	final used = new HlcUsage();

	/** The source paths the `#line` directives name, as written, each with its C string literal. */
	final sourcePaths:SymbolMap<String> = new SymbolMap();

	/** Optional per-function sink for `#line` source paths recorded while lowering a single cached function. */
	var activeSourcePaths:Null<SymbolMap<Bool>> = null;

	/** The C string literal of `path` for a `#line` directive, recording that a directive names it. */
	public function linePath(path:String):String {
		var id = SymbolTable.intern(path);
		if (activeSourcePaths != null)
			activeSourcePaths.set(id, true);
		var quoted = sourcePaths.get(id);
		if (quoted == null) {
			quoted = quote(path);
			sourcePaths.set(id, quoted);
		}
		return quoted;
	}

	/** Whether objects are allocated inline (`CompileOptions.inlineAllocation`), else by `hl_alloc_obj`. */
	public final inlineAllocation:Bool;

	/** The fields of the program never null once constructed, and the arguments never null on entry. */
	final nonNullFields:compiler.ir.analysis.IrNonNullFields;

	/** The indices of the arguments of function `id` never null on entry (`IrNonNullFields.argumentsOfId`). */
	public inline function nonNullArgumentsOfId(id:SymbolId):haxe.ds.ReadOnlyArray<Int>
		return nonNullFields.argumentsOfId(id);

	/** The indices of the arguments of function `name` never null on entry (`IrNonNullFields.argumentsOf`). */
	public inline function nonNullArgumentsOf(name:String):haxe.ds.ReadOnlyArray<Int>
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
	public function nonNullFieldsOfId(id:SymbolId):SymbolMap<Bool> {
		var fields = nonNullFieldsByClass.get(id);
		return fields != null ? fields : emptyNonNullFields;
	}

	public function new(code:HlCode, symbols:HlSymbolTable, program:IrProgram, slots:Map<String, Int>,
			inlineAllocation:Bool) {
		this.code = code;
		this.inlineAllocation = inlineAllocation;
		this.symbols = symbols;
		this.program = program;
		for (name => slot in slots)
			this.slots.set(SymbolTable.intern(name), slot);
		types = new HlcTypes(code);
		for (object in program.objects)
			objects.set(SymbolTable.intern(object.name), object);
		nonNullFields = compiler.ir.analysis.IrNonNullFields.of(program);
		for (object in program.objects) {
			var id = SymbolTable.intern(object.name);
			nonNullFieldsByClass.set(id, nonNullFields.fieldsOfId(id));
		}
		view = new compiler.backend.hl.lower
			.HlLoweringView(new compiler.backend.hl.lower.HlTypedMethodTables(program).keys,
			objects);
		for (native in program.cNatives)
			cNatives.set(SymbolTable.intern(native.name), native);
		pureCalls = compiler.ir.analysis.IrLoopBounds.pureNativeCalls(program.natives);
		i32 = typeIndex(IrType.I32);
		f64 = typeIndex(IrType.F64);
		bool = typeIndex(IrType.Bool);
		dyn = typeIndex(IrType.Dyn);
		typeRef = typeIndex(IrType.TypeRef);
		for (fn in code.functions)
			place(fn.functionIndex, fn.type, false);
		for (entry in code.natives) {
			place(entry.functionIndex, entry.type, true);
			nativeSymbols[entry.functionIndex] = nativeSymbol(code.strings[entry.library], code.strings[entry.name]);
		}
		for (name => slot in slots)
			if (slot < slotNames.length)
				slotNames[slot] = name;
		// By the function's name, so a function keeps its C name when others are added or removed.
		var named = [for (slot in 0...slotTypes.length) slotNames[slot] ?? 'slot$slot'];
		var unique = HlcStableNames.unique([for (name in named) "hx_" + HlcStableNames.part(name)], named);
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
		var buffer = new StringBuf();
		for (index in 0...name.length) {
			var code = StringTools.fastCodeAt(name, index);
			var valid = (code >= "a".code && code <= "z".code) || (code >= "A".code && code <= "Z".code)
				|| (code >= "0".code && code <= "9".code) || code == "_".code;
			buffer.addChar(valid ? code : "_".code);
		}
		return buffer.toString();
	}

	/** A C string literal of `text`, for `#line` and messages. */
	public static function quote(text:String):String {
		var buffer = new StringBuf();
		buffer.addChar('"'.code);
		var bytes = haxe.io.Bytes.ofString(text);
		for (index in 0...bytes.length) {
			var byte = bytes.get(index);
			if (byte == '"'.code || byte == "\\".code) {
				buffer.addChar("\\".code);
				buffer.addChar(byte);
			} else if (byte < 32 || byte > 126)
				buffer.add("\\" + StringTools.hex((byte >> 6) & 3) + StringTools.hex((byte >> 3) & 7)
					+ StringTools.hex(byte & 7));
			else
				buffer.addChar(byte);
		}
		buffer.addChar('"'.code);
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
		return types.signature(slotTypes[slot]).arguments;

	public function slotArgument(slot:Int, index:Int):Int
		return slotArguments(slot)[index];

	public function slotResult(slot:Int):Int
		return types.signature(slotTypes[slot]).result;

	/**
	 * The Haxeon runtime primitive name (`__string_starts_with`, `__math_floor`, ...) backing IR function `name` when it is
	 * a `haxeon_runtime` `@:hlNative`, or `name` itself otherwise.
	 */
	public function runtimeNativeName(name:String):String {
		var id = SymbolTable.known(name);
		var slot = id.isNone() ? null : slots.get(id);
		if (slot != null && slot >= 0 && slot < nativeSymbols.length) {
			var symbol = nativeSymbols[slot];
			if (symbol != null && StringTools.startsWith(symbol, "realtime_"))
				return symbol.substr("realtime_".length);
		}
		return name;
	}

	/**
	 * The C function a native of `library` is, by the convention of its library's `HL_NAME`: the VM's own natives are `hl_`,
	 * the Haxeon runtime's `realtime_`. Natives of other libraries, which load at run time, are called through the slot table.
	 */
	static function nativeSymbol(library:String, name:String):Null<String>
		return switch library {
			case "std": "hl_" + name;
			case "haxeon_runtime": "realtime_" + name;
			default: null;
		};

	/**
	 * What a C call of slot `slot` calls: the function itself, or a native under a name of its own (`nativeDeclaration`): a
	 * native of the VM or the runtime by its C symbol, so its C types never meet `hl.h`'s, another through the pointer the
	 * runtime resolved.
	 */
	public function functionPointer(slot:Int):String
		return functionPointerInto(slot, usage);

	/** Parallel-safe variant of `functionPointer` that records usage into `target` without mutating `this`. */
	public function functionPointerInto(slot:Int, target:Null<HlcUsage>):String {
		if (collecting)
			return "";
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

	/** Records what the C text written from now on names in `text`. */
	function use(text:Null<HlcUsage>):Void {
		usage = text;
		types.usage = text;
	}

	/** The HashLink type of `type`, interned while the functions are collected and only looked up after. */
	public function typeIndex(type:IrType):Int {
		var index = collected(symbols.internType(type), 'type $type');
		if (collecting)
			collectedTypes.set(compiler.ir.IrTypeIds.id(type), index);
		return index;
	}

	/** Parallel-safe read-only lookup of a type collected before `settleNames()`. */
	public function lookupTypeIndex(type:IrType):Int {
		var index = collectedTypes.get(compiler.ir.IrTypeIds.id(type));
		if (index == null || index >= typeLimit)
			throw new InternalError('C backend: HashLink type $type was not collected before lowering');
		return index;
	}

	/** The runtime header type `kind` (`HlSymbolTable.internRuntimeHeader`), as `typeIndex`. */
	public function runtimeHeader(kind:compiler.backend.hl.incremental.HlSymbolRequest.HlRuntimeHeader):Int {
		var index = collected(symbols.internRuntimeHeader(kind), 'runtime header $kind');
		if (collecting)
			collectedRuntimeHeaders.set(kind, index);
		return index;
	}

	/** Parallel-safe read-only lookup of a runtime header collected before `settleNames()`. */
	public function lookupRuntimeHeader(kind:compiler.backend.hl.incremental.HlSymbolRequest.HlRuntimeHeader):Int {
		var index = collectedRuntimeHeaders.get(kind);
		if (index == null || index >= typeLimit)
			throw new InternalError('C backend: HashLink runtime header $kind was not collected before lowering');
		return index;
	}

	/** The global holding String literal `value`, interned while the functions are collected and only looked up after. */
	public function stringConstant(value:String):Int {
		var global = symbols.internStringConstant(value);
		if (global >= globalLimit)
			throw new InternalError('C backend: the String literal global of "$value" was not collected before lowering');
		if (collecting)
			collectedStringConstants.set(SymbolTable.intern(value), global);
		return global;
	}

	/** Parallel-safe read-only lookup of a String literal global collected before `settleNames()`. */
	public function lookupStringConstant(value:String):Int {
		var global = collectedStringConstants.get(SymbolTable.intern(value));
		if (global == null || global >= globalLimit)
			throw new InternalError('C backend: the String literal global of "$value" was not collected before lowering');
		return global;
	}

	/** The global caching enum `name`'s constructor `constructor` without fields, as `stringConstant`. */
	public function enumConstant(name:String, constructor:Int):Int {
		var global = symbols.internEnumConstant(name, constructor);
		if (global >= globalLimit)
			throw new InternalError('C backend: the global of $name constructor $constructor was not collected before lowering');
		if (collecting)
			collectedEnumConstants.set(SymbolTable.intern(name + ":" + constructor), global);
		return global;
	}

	/** Parallel-safe read-only lookup of an enum constant global collected before `settleNames()`. */
	public function lookupEnumConstant(name:String, constructor:Int):Int {
		var global = collectedEnumConstants.get(SymbolTable.intern(name + ":" + constructor));
		if (global == null || global >= globalLimit)
			throw new InternalError('C backend: the global of $name constructor $constructor was not collected before lowering');
		return global;
	}

	function collected(type:Int, what:String):Int {
		if (type >= typeLimit)
			throw new InternalError('C backend: HashLink $what was not collected before lowering');
		return type;
	}

	/** The descriptor of type `type` (`hl_type*`), a pointer the entry point sets before anything runs (`HlcImage`). */
	public function typeDescriptor(type:Int):String
		return typeDescriptorInto(type, usage);

	/** Parallel-safe variant of `typeDescriptor` recording usage in `target`. */
	public function typeDescriptorInto(type:Int, target:Null<HlcUsage>):String {
		if (collecting)
			return "";
		if (target != null)
			target.types.set(type, true);
		return typeNames[type];
	}

	/** The address of global `global`'s value (`void*`), a pointer the entry point sets before anything runs (`HlcImage`). */
	public function globalPointer(global:Int):String
		return globalPointerInto(global, usage);

	/** Parallel-safe variant of `globalPointer` recording usage in `target`. */
	public function globalPointerInto(global:Int, target:Null<HlcUsage>):String {
		if (collecting)
			return "";
		if (target != null)
			target.globals.set(global, true);
		return globalNames[global];
	}

	/**
	 * The inline allocation descriptor of object type `type` (`hl_jit_alloc_data`), recorded while the functions are collected:
	 * the entry point fills it with the collector's own description of the fast path (`hl_jit_alloc_prepare`) before anything
	 * runs.
	 */
	public function allocation(type:Int):String {
		if (collecting) {
			allocationTypes.set(type, true);
			return "";
		}
		return allocationInto(type, usage);
	}

	/** Parallel-safe read-only variant of `allocation` recording usage in `target`. */
	public function allocationInto(type:Int, target:Null<HlcUsage>):String {
		if (!allocationTypes.exists(type))
			throw new InternalError('C backend: the inline allocation of ${types.typeName(type)} was not collected before lowering');
		if (target != null)
			target.allocations.set(type, true);
		return allocationNames[type];
	}

	/** Settles every C name once the collection has interned all that the functions use. */
	function settleNames():Void {
		collecting = false;
		typeLimit = symbols.types.length;
		globalLimit = symbols.globalCount;
		// Collecting the functions can intern entries the lowering did not: the module takes the tables as they are now.
		code.strings = symbols.stringTable();
		code.globals = symbols.globalTable();
		if (code.types.length != typeLimit || code.globals.length != globalLimit)
			throw new InternalError("C backend: the module's tables are not the symbol table's");
		types.populateFieldCache();
		globalOffsets = types.globalOffsets();
		var names = new HlcStableNames(code, symbols.namedGlobals());
		types.structNames = [for (name in names.types) "hlc_obj_" + name];
		typeNames = [for (name in names.types) "hlc_t_" + name];
		allocationNames = [for (name in names.types) "hlc_a_" + name];
		globalNames = [for (name in names.globals) "hlc_g_" + name];
		nativeNames = [for (slot in 0...slotTypes.length) native[slot]
			? "hlc_native_" + names.natives.get(slot) : null];
		nativePointers = [for (slot in 0...slotTypes.length) native[slot] ? "hlc_np_" + names.natives.get(slot) : null];
	}

	/** The C declarator of the function in slot `slot`, its parameters named `names` (or left unnamed). */
	public function prototype(slot:Int, ?names:Array<String>):String
		return prototypeInto(slot, names, usage);

	/** Parallel-safe variant of `prototype` recording struct usage in `target`. */
	public function prototypeInto(slot:Int, ?names:Array<String>, ?target:HlcUsage):String {
		var signature = types.signature(slotTypes[slot]);
		var parameters = [
			for (index in 0...signature.arguments.length)
				types.cTypeInto(signature.arguments[index], target) + (names == null ? "" : " " + names[index])
		];
		return '${types.cTypeInto(signature.result, target)} ${cNames[slot]}(${parameters.length == 0 ? "void" : parameters.join(", ")})';
	}

	/** The object named `name`, or null. */
	public inline function object(name:String):Null<IrObject> {
		var id = SymbolTable.known(name);
		return id.isNone() ? null : objects.get(id);
	}

	/** The function a value class's method `name` is, called directly as `HlLower` calls it; null for other receivers. */
	public function valueMethod(type:IrType, name:String):Null<String> {
		var object = switch type {
			case Obj(objectName): this.object(objectName);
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
			case Obj(objectName): object(objectName);
			default: null;
		};
		while (owner != null) {
			for (field in owner.fields)
				if (field.name == name)
					return compiler.ir.IrFieldStorage.scalar(field.type, field.nativeLayout);
			owner = owner.base == null ? null : object(Std.string(owner.base));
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

	/** Lowers every function of the program and writes the files. */
	public function emit(?unitCache:compiler.query.StoredBackendUnits, checkReuse:Bool = false):Array<HlcFile> {
		reusedFunctions = 0;
		loweredFunctions = 0;
		var lowering = new HlcFunctionLower(this),
			files = new SymbolMap<StringBuf>(),
			fileOrder:Array<String> = [];
		var functions:Array<compiler.ir.IrFunction> = [];
		for (fn in program.functions) {
			var slot = slots.get(fn.symbol.symbolId());
			if (slot != null && !native[slot])
				functions.push(fn);
		}
		functions.sort((a, b) -> (slots.get(a.symbol.symbolId()) ?? 0) - (slots.get(b.symbol.symbolId()) ?? 0));
		var defined:Map<Int, Bool> = [];
		var bodies = [for (fn in functions) fn.encodedBody()];
		// Everything the functions use is interned first, in slot order, so the names are settled before any C is written and
		// lowering only reads the tables.
		for (index in 0...functions.length)
			try
				lowering.collect(bodies[index], slotOf(functions[index].name))
			catch (error:HlcFunctionLower.HlcUnsupported)
				throw error
			catch (error:InternalError)
				throw new InternalError('C backend, collecting ${bodies[index].name}: ${error.message}');
		settleNames();
		var cacheHelper = unitCache != null ? new HlcUnitCache(this) : null,
			nextUnits:Map<String, compiler.query.StoredBackendUnits.StoredBackendUnit> = [];
		var fileNames = sourceFiles(bodies), usages = new SymbolMap<HlcUsage>();
		// A module's functions are split into files of about FILE_SIZE characters, which compile in parallel: a C compiler's
		// time grows with a file's functions, and the largest modules would otherwise be the whole build's time.
		var parts = new SymbolMap<Int>();
		var parallelFiles:Null<Array<HlcFile>> = null;
		var parallelThreads = functions.length >= PARALLEL_MIN_FUNCTIONS
			? compiler.ir.pipeline.IrFunctionStages.irThreads() : 1;
		if (parallelThreads > 1) {
			var functionSlots = [for (fn in functions) slotOf(fn.name)];
			var groupIndicesByModule = new SymbolMap<Array<Int>>();
			var groups:Array<{module:String, indices:Array<Int>}> = [];
			for (index in 0...functions.length) {
				var moduleName = fileNames[index], moduleId = SymbolTable.intern(moduleName);
				var list = groupIndicesByModule.get(moduleId);
				if (list == null) {
					list = [];
					groupIndicesByModule.set(moduleId, list);
					groups.push({module: moduleName, indices: list});
				}
				list.push(index);
			}
			// Largest modules first so workers finish evenly with chunk = 1.
			groups.sort((a, b) -> b.indices.length - a.indices.length);
			var cachedEntries = unitCache != null ? unitCache.entriesFor(HlcUnitCache.FORMAT) : null;
			var groupResults:Array<Null<HlcModuleGroupResult>> = [for (_ in 0...groups.length) null];
			var hasCache = cacheHelper != null && cachedEntries != null;
			var moduleRef = this;
			compiler.core.Parallel.forEachWith(groups.length, parallelThreads, () -> {
				lower: new HlcFunctionLower(moduleRef),
				digest: hasCache ? new compiler.query.WideDigest() : null
			}, (groupIndex, worker) -> {
				var group = groups[groupIndex];
				var moduleName = group.module;
				var part = 1;
				var currentFile = moduleName;
				var buffer = new StringBuf();
				var fileUsage = new HlcUsage();
				var partEntries:Array<{path:String, text:StringBuf, usage:HlcUsage}> = [
					{path: currentFile, text: buffer, usage: fileUsage}
				];
				var modulePaths = new SymbolMap<Bool>();
				var moduleReadsValueArrays = false;
				var moduleUnits:Array<{name:String, unit:compiler.query.StoredBackendUnits.StoredBackendUnit}> = [];
				var reusedCount = 0;
				var loweredCount = 0;
				for (index in group.indices) {
					var fn = functions[index], body = bodies[index], slot = functionSlots[index];
					if (buffer.length >= FILE_SIZE) {
						part++;
						currentFile = haxe.io.Path.withoutExtension(moduleName) + '.part$part.c';
						buffer = new StringBuf();
						fileUsage = new HlcUsage();
						partEntries.push({path: currentFile, text: buffer, usage: fileUsage});
					}
					fileUsage.functions.set(slot, true);
					var helper = cacheHelper;
					var entries = cachedEntries;
					var workerDigest = worker.digest;
					if (helper != null && entries != null && workerDigest != null) {
						var fp = helper.fingerprintWith(fn, body, slot, workerDigest);
						var entry = entries.get(fn.name);
						var cached = entry != null && entry.fingerprint.first == fp.first
							&& entry.fingerprint.second == fp.second && entry.fingerprint.third == fp.third
							&& entry.fingerprint.fourth == fp.fourth ? entry : null;
						var reused = false;
						if (cached != null) {
							var decoded = HlcUnitCache.decode(cached.bytes);
							var replayedUsage = new HlcUsage();
							if (helper.replayUsage(decoded, replayedUsage)) {
								if (checkReuse) {
									var freshBuf = new StringBuf(),
										freshUsage = new HlcUsage(),
										freshPaths = new SymbolMap<Bool>();
									worker.lower.lowerInto(body, slot, freshBuf, freshUsage, freshPaths);
									var freshReads = worker.lower.readsValueArrays;
									var freshText = freshBuf.toString();
									if (freshText != decoded.cText || freshReads != decoded.readsValueArrays
										|| !HlcUnitCache.sameUsage(freshUsage, replayedUsage)
										|| !HlcUnitCache.samePaths(freshPaths, decoded.sourcePaths))
										throw new InternalError('--check-reuse: cached HLC unit for ${fn.name} differs from fresh lowering');
								}
								buffer.add(decoded.cText);
								HlcUnitCache.mergeUsage(replayedUsage, fileUsage);
								for (path in decoded.sourcePaths)
									modulePaths.set(SymbolTable.intern(path), true);
								if (decoded.readsValueArrays)
									moduleReadsValueArrays = true;
								moduleUnits.push({name: fn.name, unit: cached});
								reusedCount++;
								reused = true;
							}
						}
						if (!reused) {
							var fnBuf = new StringBuf(),
								fnUsage = new HlcUsage(),
								fnPaths = new SymbolMap<Bool>();
							try
								worker.lower.lowerInto(body, slot, fnBuf, fnUsage, fnPaths)
							catch (error:HlcFunctionLower.HlcUnsupported)
								throw error
							catch (error:InternalError)
								throw new InternalError('C backend, lowering ${body.name}: ${error.message}');
							var fnReads = worker.lower.readsValueArrays;
							if (fnReads)
								moduleReadsValueArrays = true;
							var cText = fnBuf.toString();
							buffer.add(cText);
							HlcUnitCache.mergeUsage(fnUsage, fileUsage);
							for (pathId in fnPaths.keys())
								modulePaths.set(pathId, true);
							moduleUnits.push({
								name: fn.name,
								unit: compiler.query.StoredBackendUnits.makeUnit(fn.name, fp,
									helper.encode(cText, fnReads, fnUsage, fnPaths))
							});
							loweredCount++;
						}
					} else {
						try
							worker.lower.lowerInto(body, slot, buffer, fileUsage, modulePaths)
						catch (error:HlcFunctionLower.HlcUnsupported)
							throw error
						catch (error:InternalError)
							throw new InternalError('C backend, lowering ${body.name}: ${error.message}');
						if (worker.lower.readsValueArrays)
							moduleReadsValueArrays = true;
						loweredCount++;
					}
				}
				var emittedFiles:Array<{file:HlcFile, usage:HlcUsage}> = [];
				for (partEntry in partEntries)
					emittedFiles.push({
						file: {
							path: partEntry.path,
							content: moduleRef.withDeclarationsInto(partEntry.text.toString(), partEntry.usage)
						},
						usage: partEntry.usage
					});
				var sortedPaths = [for (pathId in modulePaths.keys()) pathId.name()];
				sortedPaths.sort(Reflect.compare);
				groupResults[groupIndex] = {
					files: emittedFiles,
					sourcePaths: sortedPaths,
					readsValueArrays: moduleReadsValueArrays,
					units: moduleUnits,
					reusedCount: reusedCount,
					loweredCount: loweredCount
				};
			}, 1);
			parallelFiles = [];
			for (groupIndex in 0...groups.length) {
				var res = groupResults[groupIndex];
				if (res == null)
					throw new InternalError('C backend: missing parallel lowering result for ${groups[groupIndex].module}');
				for (slotIndex in groups[groupIndex].indices)
					defined.set(functionSlots[slotIndex], true);
				for (entry in res.files) {
					parallelFiles.push(entry.file);
					for (index in entry.usage.types.keys())
						used.types.set(index, true);
					for (index in entry.usage.globals.keys())
						used.globals.set(index, true);
					for (index in entry.usage.natives.keys())
						used.natives.set(index, true);
				}
				for (path in res.sourcePaths)
					linePath(path);
				if (res.readsValueArrays)
					readsValueArrays = true;
				for (u in res.units)
					nextUnits.set(u.name, u.unit);
				reusedFunctions += res.reusedCount;
				loweredFunctions += res.loweredCount;
			}
			parallelFiles.sort((a, b) -> Reflect.compare(a.path, b.path));
		} else
			for (index in 0...functions.length) {
				var fn = functions[index], body = bodies[index], slot = slotOf(fn.name), module = fileNames[index];
				var moduleId = SymbolTable.intern(module);
				var part = parts.get(moduleId) ?? 1;
				var file = part == 1 ? module : haxe.io.Path.withoutExtension(module) + '.part$part.c';
				var fileId = SymbolTable.intern(file);
				var existingBuffer = files.get(fileId);
				if (existingBuffer != null && existingBuffer.length >= FILE_SIZE) {
					parts.set(moduleId, ++part);
					file = haxe.io.Path.withoutExtension(module) + '.part$part.c';
					fileId = SymbolTable.intern(file);
					existingBuffer = null;
				}
				var existingUsage = usages.get(fileId);
				var buffer:StringBuf;
				var fileUsage:HlcUsage;
				if (existingBuffer == null || existingUsage == null) {
					buffer = new StringBuf();
					fileUsage = new HlcUsage();
					files.set(fileId, buffer);
					usages.set(fileId, fileUsage);
					fileOrder.push(file);
				} else {
					buffer = existingBuffer;
					fileUsage = existingUsage;
				}
				// A file declares its own functions too: the prototype puts each in the generated code's section (`HLC_FUNCTION`).
				fileUsage.functions.set(slot, true);
				if (cacheHelper != null && unitCache != null) {
					var fp = cacheHelper.fingerprint(fn, body, slot),
						cached = unitCache.lookup(HlcUnitCache.FORMAT, fn.name, fp),
						reused = false;
					if (cached != null) {
						var decoded = HlcUnitCache.decode(cached.bytes);
						var replayedUsage = new HlcUsage();
						if (cacheHelper.replayUsage(decoded, replayedUsage)) {
							if (checkReuse) {
								var freshBuf = new StringBuf(),
									freshUsage = new HlcUsage(),
									freshPaths = new SymbolMap<Bool>(),
									prevReads = readsValueArrays;
								readsValueArrays = false;
								activeSourcePaths = freshPaths;
								use(freshUsage);
								lowering.lower(body, slot, freshBuf);
								activeSourcePaths = null;
								var freshReads = readsValueArrays;
								readsValueArrays = prevReads;
								var freshText = freshBuf.toString();
								if (freshText != decoded.cText || freshReads != decoded.readsValueArrays
									|| !HlcUnitCache.sameUsage(freshUsage, replayedUsage)
									|| !HlcUnitCache.samePaths(freshPaths, decoded.sourcePaths))
									throw new InternalError('--check-reuse: cached HLC unit for ${fn.name} differs from fresh lowering');
							}
							buffer.add(decoded.cText);
							HlcUnitCache.mergeUsage(replayedUsage, fileUsage);
							for (path in decoded.sourcePaths)
								linePath(path);
							if (decoded.readsValueArrays)
								readsValueArrays = true;
							nextUnits.set(fn.name, cached);
							reusedFunctions++;
							reused = true;
						}
					}
					if (!reused) {
						var fnBuf = new StringBuf(),
							fnUsage = new HlcUsage(),
							fnPaths = new SymbolMap<Bool>(),
							prevReads = readsValueArrays;
						readsValueArrays = false;
						activeSourcePaths = fnPaths;
						use(fnUsage);
						try
							lowering.lower(body, slot, fnBuf)
						catch (error:HlcFunctionLower.HlcUnsupported) {
							activeSourcePaths = null;
							throw error;
						} catch (error:InternalError) {
							activeSourcePaths = null;
							throw new InternalError('C backend, lowering ${body.name}: ${error.message}');
						}
						activeSourcePaths = null;
						var fnReads = readsValueArrays;
						readsValueArrays = prevReads || fnReads;
						var cText = fnBuf.toString();
						buffer.add(cText);
						HlcUnitCache.mergeUsage(fnUsage, fileUsage);
						nextUnits.set(fn.name, compiler.query.StoredBackendUnits.makeUnit(fn.name, fp,
							cacheHelper.encode(cText, fnReads, fnUsage, fnPaths)));
						loweredFunctions++;
					}
				} else {
					use(fileUsage);
					try
						lowering.lower(body, slot, buffer)
					catch (error:HlcFunctionLower.HlcUnsupported)
						throw error
					catch (error:InternalError)
						throw new InternalError('C backend, lowering ${body.name}: ${error.message}');
					loweredFunctions++;
				}
				defined.set(slot, true);
			}
		if (unitCache != null)
			unitCache.recordUnits(HlcUnitCache.FORMAT, nextUnits);
		for (slot in 0...slotTypes.length)
			if (slotTypes[slot] >= 0 && !native[slot] && !defined.exists(slot))
				throw new InternalError('C backend: slot $slot (${slotName(slot)}) has no IR function');
		var result:Array<HlcFile> = [{path: "hlc.h", content: header()}];
		if (parallelFiles != null) {
			for (file in parallelFiles)
				result.push(file);
		} else {
			fileOrder.sort(Reflect.compare);
			for (file in fileOrder) {
				var fileId = SymbolTable.intern(file), text = files.get(fileId), names = usages.get(fileId);
				if (text == null || names == null)
					throw new InternalError('C backend: no text for $file');
				result.push({path: file, content: withDeclarations(text.toString(), names)});
			}
		}
		var imageUsage = new HlcUsage();
		use(imageUsage);
		result.push({path: "image.c", content: withDeclarations(new HlcImage(this).write(), imageUsage)});
		use(null);
		return result;
	}

	static final INCLUDE = '#include "hlc.h"\n\n';
	static inline final FILE_SIZE = 600000;
	static inline final PARALLEL_MIN_FUNCTIONS = 32;

	/** Each function's file: the Haxe source most of its rows come from, so functions group by module. */
	function sourceFiles(bodies:Array<compiler.ir.IrBody>):Array<String> {
		var paths:Array<String> = [], sources = code.sources;
		for (body in bodies) {
			var counts = new SymbolMap<Int>(), best = "", bestCount = 0;
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					var position = body.position(row);
					if (position.located()) {
						var path = sources.path(position.anchor()),
							pathId = SymbolTable.intern(path),
							count = (counts.get(pathId) ?? 0) + 1;
						counts.set(pathId, count);
						if (count > bestCount || count == bestCount && path < best) {
							best = path;
							bestCount = count;
						}
					}
					row = body.nextRow(row);
				}
			}
			paths.push(best);
		}
		var distinct = new SymbolMap<Bool>(), names = new SymbolMap<String>(), taken = new SymbolMap<Bool>();
		for (path in paths)
			distinct.set(SymbolTable.intern(path), true);
		var sorted = [for (id in distinct.keys()) id.name()];
		sorted.sort(Reflect.compare);
		for (path in sorted) {
			var base = path == "" ? "generated" : haxe.io.Path.withoutExtension(haxe.io.Path.withoutDirectory(path));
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
	function header():String {
		var buffer = new StringBuf();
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
		buffer.add("#define HLC_LIKELY(x) __builtin_expect(!!(x), 1)\n");
		buffer.add("#define HLC_UNLIKELY(x) __builtin_expect(!!(x), 0)\n");
		buffer.add("void hl_jit_null_field_access( int fhash ) __attribute__((noreturn));\n");
		buffer.add("#else\n");
		buffer.add("#define HLC_LIKELY(x) (x)\n");
		buffer.add("#define HLC_UNLIKELY(x) (x)\n");
		buffer.add("#endif\n\n");
		if (readsValueArrays) {
			var helper = new StringBuf();
			var helperUsage = new HlcUsage();
			use(helperUsage);
			valueArrayHelper(helper);
			buffer.add(withDeclarations(helper.toString(), helperUsage, false));
		}
		buffer.add("\n#endif\n");
		return buffer.toString();
	}

	/**
	 * A native under a name of its own (`functionPointer`): with gcc and clang a native of the VM or the runtime is its C symbol
	 * (an asm label), with MSVC's compilers on 64-bit Windows the linker binds the name to it (`/alternatename`, as C symbols
	 * there have no prefix), else the native is the pointer the runtime resolved for its slot, which the entry point copies to
	 * `hlc_np_` before anything runs (`HlcImage`).
	 */
	function nativeDeclaration(slot:Int, buffer:StringBuf):Void
		nativeDeclarationInto(slot, buffer, usage);

	/** Parallel-safe variant of `nativeDeclaration` recording struct usage in `target`. */
	function nativeDeclarationInto(slot:Int, buffer:StringBuf, target:Null<HlcUsage>):Void {
		var signature = types.signature(slotTypes[slot]);
		var result = types.cTypeInto(signature.result, target),
			arguments = [for (type in signature.arguments) types.cTypeInto(type, target)].join(",");
		if (arguments == "")
			arguments = "void";
		var name = nativeNames[slot], pointer = nativePointers[slot];
		buffer.add('extern void *$pointer;\n');
		if (nativeSymbols[slot] != null)
			buffer.add('#if defined(__GNUC__)\nextern $result $name($arguments) HLC_SYMBOL("${nativeSymbols[slot]}");\n'
				+ '#elif defined(_MSC_VER) && defined(_WIN64)\nextern $result $name($arguments);\n'
				+ '#pragma comment(linker, "/alternatename:$name=${nativeSymbols[slot]}")\n#else\n');
		buffer.add('#define $name (($result (*)($arguments))$pointer)\n');
		if (nativeSymbols[slot] != null)
			buffer.add("#endif\n");
	}

	/**
	 * C text `text` with the declarations of what it names (`text`'s usage, recorded while it was written) before it: the
	 * typedefs and definitions of its structs, the type descriptors, globals and allocation descriptors it reads, the natives
	 * it calls and the prototypes of the generated functions it names, each kind sorted by name. Each file declares only what
	 * it uses, so a file is not compiled again when a declaration it does not use changes, and no file parses the whole
	 * program's. The declarations record the structs they name in turn.
	 */
	function withDeclarations(text:String, names:HlcUsage, include = true):String {
		var content = withDeclarationsInto(text, names, include, false);
		for (index in names.types.keys())
			used.types.set(index, true);
		for (index in names.globals.keys())
			used.globals.set(index, true);
		for (index in names.natives.keys())
			used.natives.set(index, true);
		return content;
	}

	/** Parallel-safe variant of `withDeclarations` that does not mutate `this.usage`, `types.usage`, or `this.used`. */
	function withDeclarationsInto(text:String, names:HlcUsage, include = true, readOnlyFields = true):String {
		var calls = new StringBuf();
		var natives = sorted(names.natives, slot -> {
			var name = nativeNames[slot];
			if (name == null)
				throw new InternalError('C backend: missing native name for slot $slot');
			name;
		}),
			functions = sorted(names.functions, slot -> cNames[slot]);
		for (slot in natives)
			nativeDeclarationInto(slot, calls, names);
		for (slot in functions)
			calls.add('HLC_FUNCTION ${prototypeInto(slot, null, names)}; /* ${slotName(slot)} */\n');
		var structNames = types.structNames;
		if (structNames == null)
			throw new InternalError("C backend: struct names not settled");
		var definitions = new StringBuf();
		types.structDefinitionsInto(sorted(names.structs, index -> structNames[index]), definitions, names,
			readOnlyFields);
		var buffer = new StringBuf();
		if (include)
			buffer.add(INCLUDE);
		// The definitions name the structs of their fields, which need typedefs too.
		for (index in sorted(names.structs, index -> structNames[index]))
			buffer.add('typedef struct ${structNames[index]} ${structNames[index]};\n');
		buffer.add(definitions.toString());
		for (index in sorted(names.types, index -> typeNames[index]))
			buffer.add('extern hl_type *${typeNames[index]};\n');
		for (index in sorted(names.globals, index -> globalNames[index]))
			buffer.add('extern void *${globalNames[index]};\n');
		for (index in sorted(names.allocations, index -> allocationNames[index]))
			buffer.add('extern hl_jit_alloc_data ${allocationNames[index]};\n');
		buffer.add(calls.toString());
		buffer.add("\n");
		buffer.add(text);
		return buffer.toString();
	}

	/** The indices of `set` sorted by their C names, so declarations are in the same order in every build. */
	static function sorted(set:Map<Int, Bool>, name:Int->String):Array<Int> {
		var keyed = [for (index in set.keys()) {
			index: index, name: name(index)
		}];
		keyed.sort((a, b) -> Reflect.compare(a.name, b.name));
		return [for (entry in keyed) entry.index];
	}

	/**
	 * `hlc_value_array_view`: the value array a header leads to, as `HlLower.resolveValueArrayView` resolves it (the header
	 * itself, or a forwarding header's data; null for anything else), and its stride in bytes.
	 */
	function valueArrayHelper(buffer:StringBuf):Void {
		var header =
			functionPointer(requireSlot(compiler.backend.hl.lower.HlLoweringDecisions.VALUE_ARRAY_HEADER_TYPE)),
			forward =
				functionPointer(requireSlot(compiler.backend.hl.lower.HlLoweringDecisions.VALUE_ARRAY_FORWARD_TYPE));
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
