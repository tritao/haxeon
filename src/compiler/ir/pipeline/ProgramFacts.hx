package compiler.ir.pipeline;

import compiler.core.InternalError;
import compiler.core.StdlibNames;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrType;
import compiler.semantic.SemanticSignature;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedClass;
import compiler.types.TypedAst.TypedEnum;
import compiler.types.TypedAst.TypedErasedStorage;
import compiler.types.TypedAst.TypedInterface;
import compiler.types.TypedAst.TypedProgram;
import std.text.StringBuilder;

/** An array field held as an array of `Dynamic`: the class that declares it, its name and its declared element type. */
typedef ErasedArray = {
	final owner:String;
	final name:String;
	final element:CompilerType;
}

/** The erased arrays of a class and the type parameters their element types are in terms of. */
typedef ErasedArrays = {
	final parameters:Array<String>;
	final fields:Array<ErasedArray>;
}

/**
 * First-class IR opcode lowering for a `@:hlNative("haxeon_runtime", ...)` declaration (`ProgramFacts.nativeLowering`),
 * or a built-in `__math_*` intrinsic name (`IrNativeLowering.byIntrinsic`). Backed by `Int` for zero allocation.
 */
enum abstract IrNativeLowering(Int) from Int to Int {
	var None = 0;
	var StringLength = 1;
	var StringByteAt = 2;
	var FloatSqrt = 3;
	var FloatAbs = 4;
	var FloatFloor = 5;
	var FloatCeil = 6;
	var FloatTrunc = 7;
	var FloatNearest = 8;
	var BitCastF64ToI64 = 9;
	var BitCastI64ToF64 = 10;
	var BitCastF32ToI32 = 11;
	var BitCastI32ToF32 = 12;
	var FloatFloorInt = 13;
	var FloatCeilInt = 14;
	var FloatRoundInt = 15;
	var FloatIsNaN = 16;
	var FloatIsFinite = 17;

	/** Maps a `haxeon_runtime` `@:hlNative` symbol and arity to its direct IR opcode lowering. */
	public static function bySymbol(symbol:String, argCount:Int):IrNativeLowering {
		if (argCount == 2)
			return symbol == "__string_byte_at" ? StringByteAt : None;
		if (argCount != 1)
			return None;
		return switch symbol {
			case "__string_utf8_length": StringLength;
			case "__math_sqrt": FloatSqrt;
			case "__math_abs": FloatAbs;
			case "__math_floor": FloatFloorInt;
			case "__math_ceil": FloatCeilInt;
			case "__math_round": FloatRoundInt;
			case "__math_is_nan": FloatIsNaN;
			case "__math_is_finite": FloatIsFinite;
			case "__math_ffloor": FloatFloor;
			case "__math_fceil": FloatCeil;
			case "__math_ftrunc": FloatTrunc;
			case "__math_fnearest": FloatNearest;
			case "__f64_to_i64_bits": BitCastF64ToI64;
			case "__i64_to_f64_bits": BitCastI64ToF64;
			case "__f32_to_i32_bits": BitCastF32ToI32;
			case "__i32_to_f32_bits": BitCastI32ToF32;
			default: None;
		};
	}

	/** Maps a direct compiler-emitted `__math_*` intrinsic call name (when not declared in `typed.natives`) to its lowering. */
	public static function byIntrinsic(name:String, argCount:Int):IrNativeLowering {
		if (argCount != 1 || !name.startsWith("__math_"))
			return None;
		return switch name {
			case "__math_sqrt": FloatSqrt;
			case "__math_abs": FloatAbs;
			case "__math_floor": FloatFloorInt;
			case "__math_ceil": FloatCeilInt;
			case "__math_round": FloatRoundInt;
			case "__math_is_nan": FloatIsNaN;
			case "__math_is_finite": FloatIsFinite;
			case "__math_ffloor": FloatFloor;
			case "__math_fceil": FloatCeil;
			case "__math_ftrunc": FloatTrunc;
			case "__math_fnearest": FloatNearest;
			default: None;
		};
	}
}

/**
 * What the IR generator and the IR passes know about the whole typed program, derived from it once per build: enum layouts, which
 * classes are value classes, class bases, generic owners, equatable and observable hierarchies and interface contracts. Immutable
 * once built; `difference` compares two by their parts, and `inputState` renders all of it as one text, which `--check-reuse` holds
 * the comparison to.
 */
class ProgramFacts {
	public var enumConstructorCounts:SymbolMap<Int> = new SymbolMap();
	public var enumEquatableTypeIds:SymbolMap<Bool> = new SymbolMap();
	public var enumPayloadTypes:SymbolMap<Bool> = new SymbolMap();

	/**
	 * For each enum with a payload of type `Void`, whether each payload of each constructor is one: a `Void` payload has no
	 * storage, so the IR enum leaves it out (`IrProgramAssembler.enumsFrom`) and reading it gives the unit value.
	 */
	public var enumVoidPayloads:SymbolMap<Array<Array<Bool>>> = new SymbolMap();
	public var valueClassIds:SymbolMap<Bool> = new SymbolMap();
	public var classBases:SymbolMap<SymbolId> = new SymbolMap();
	public var genericOwnerAliases:Map<String, String> = [];

	public var typedInterfaceContracts:SymbolMap<TypedInterface> = new SymbolMap();
	public var genericClassIds:SymbolMap<Bool> = new SymbolMap();
	public var genericOwnerOrigins:SymbolMap<String> = new SymbolMap();
	public var observableFieldBitsById:SymbolMap<SymbolMap<Int>> = new SymbolMap();
	var cachedObservableBitsInput:Null<String> = null;
	public var equatableTypeIds:SymbolMap<Bool> = new SymbolMap();
	public var observableClasses:SymbolMap<Bool> = new SymbolMap();
	public var observableStateOwners:SymbolMap<String> = new SymbolMap();
	/** Maps `@:hlNative("haxeon_runtime", ...)` declaration names lowered directly to IR opcodes (`IrNativeLowering`). */
	public var nativeLowerings:Map<String, Int> = [];

	/** Returns the direct IR opcode lowering for declaration `name`, or `IrNativeLowering.None`. */
	public inline function nativeLowering(name:String):IrNativeLowering {
		var op = nativeLowerings.get(name);
		return op == null ? IrNativeLowering.None : op;
	}

	/**
	 * Per class, its type parameters and the element types, in terms of them, of the array fields it or a class it extends holds
	 * erased (`TypedErasedStorage`), the bases' first. A class with none has no entry.
	 */
	final erasedArrays:SymbolMap<ErasedArrays> = new SymbolMap();

	/** What the names of the hidden fields beside erased arrays start with (`elementsField`). */
	public static inline final ELEMENTS_PREFIX = "$haxeonElements:";

	/**
	 * The hidden field beside the erased array field `field`, in the class that declares it: the element type the instance was
	 * made with, or null when the code that made it did not know. A store by name checks the array it stores against it
	 * (`IrObjectReflection`), as the field's own type says nothing of its elements.
	 */
	public static inline function elementsField(field:String):String
		return ELEMENTS_PREFIX + field;

	/** The erased array fields of the class `className`, inherited ones included, and its type parameters; null for none. */
	public function erasedArraysOf(className:String):Null<ErasedArrays> {
		var id = SymbolTable.known(className);
		return id.isNone() ? null : erasedArrays.get(id);
	}

	/** Class `className`'s erased arrays, spelt; "" for none. */
	function erasedArraysText(id:SymbolId):String {
		var arrays = erasedArrays.get(id);
		return arrays == null ? "" : arrays.parameters.join(",") + ";" + [
			for (field in arrays.fields)
				field.owner + "." + field.name + ":" + compiler.semantic.SemanticSignature.type(field.element)
		].join(",");
	}

	public static function sameGenericOwnerOrigins(left:ProgramFacts, right:ProgramFacts):Bool
		return left == right || sameSymbolTexts(left.genericOwnerOrigins, right.genericOwnerOrigins);

	/** Whether two `ProgramFacts` instances declare the exact same observable class field bitmaps. */
	public static function sameObservableFieldBits(left:ProgramFacts, right:ProgramFacts):Bool
		return left == right || sameSymbolFieldBits(left.observableFieldBitsById, right.observableFieldBitsById);

	/**
	 * What lowering reads of class `className` besides its declaration (`compiler.compilation.LoweringFacts.layouts`), spelt: where it
	 * lowers a field access, each observable field with its bit, in bit order; where it makes an instance, its erased arrays.
	 */
	public function classLayout(className:String):String {
		var id = SymbolTable.known(className);
		return id.isNone() ? "" : classLayoutOf(id);
	}

	/** `classLayout` of the class whose name is symbol `id`, without finding the symbol by its text. */
	public function classLayoutOf(id:SymbolId):String {
		var arrays = erasedArraysText(id), observable = observableLayout(id);
		var layout = arrays == "" ? observable : observable + "|" + arrays;
		return isExtendedId(id) ? layout + "|extended" : layout;
	}

	/** The bases of `classBases`, made at the first question and dropped when a class is added. */
	var extendedClasses:Null<SymbolMap<Bool>> = null;

	/** Whether a class of the program extends `className`, so its constructor may run on an object that is not newly made. */
	public function isExtended(className:String):Bool {
		var id = SymbolTable.known(className);
		return !id.isNone() && isExtendedId(id);
	}

	function isExtendedId(id:SymbolId):Bool {
		var bases = extendedClasses;
		if (bases == null) {
			bases = new SymbolMap<Bool>();
			for (derived in classBases.keys()) {
				var base = classBases.get(derived);
				if (base != null)
					bases.set(base, true);
			}
			extendedClasses = bases;
		}
		return bases.exists(id);
	}

	function observableLayout(id:SymbolId):String {
		var fields = observableFieldBitsById.get(id);
		if (fields == null)
			return "";
		var entries = [for (field => bit in fields) {name: field.name(), bit: bit}];
		entries.sort((left, right) -> left.bit - right.bit);
		return [for (entry in entries) entry.name + ":" + entry.bit].join(",");
	}

	/** Cached sorted observable field bit owners string for `IrPipeline.pruneDependencies`. */
	public function observableBitsInput(prefix:String):String {
		var known = cachedObservableBitsInput;
		if (known != null)
			return known;
		var observable = [for (id in observableFieldBitsById.keys()) id.name()];
		std.Comparison.sort(observable);
		return cachedObservableBitsInput = prefix + observable.join(" ");
	}

	/** The classes added. The facts keep no declaration: a declaration holds its methods' typed bodies, which die with typing. */
	final addedClasses:SymbolMap<Bool> = new SymbolMap();

	/**
	 * The names of each added class's own observable fields (physical, not static, not `@:unobservable`), in declaration
	 * order, for its subclasses' field bits; a class with none has no entry.
	 */
	final ownObservedFields:SymbolMap<Array<SymbolId>> = new SymbolMap();

	/** Classes that are `Observable` or ancestors of an `Observable` class, whose instance field order decides field bits. */
	final inObservableHierarchy:SymbolMap<Bool> = new SymbolMap();

	final interfaceBases:SymbolMap<Array<SymbolId>> = new SymbolMap();

	static final OBSERVABLE_ID:SymbolId = SymbolTable.intern(StdlibNames.OBSERVABLE);
	static final EQUATABLE_ID:SymbolId = SymbolTable.intern(StdlibNames.EQUATABLE);
	static final HASHABLE_ID:SymbolId = SymbolTable.intern(StdlibNames.HASHABLE);
	static final COMPARABLE_ID:SymbolId = SymbolTable.intern(StdlibNames.COMPARABLE);

	/** The native ABI the program's C types take their widths from (`HxiAbi.forTarget`); "" for none. */
	public var nativeAbiTarget = "";

	/** Structure shapes opened by conversions from Dynamic or another type (ADR 0040). */
	public var openStructures:Map<String, Bool> = [];

	/** Whether every structure shape stays open (live builds, ADR 0040 decision 3). */
	public var allStructuresOpen = false;

	public inline function isOpenStructure(name:String):Bool
		return allStructuresOpen || openStructures.exists(name);

	/** Derived on every build when declarations changed; kept across builds while `holdsFor` holds. */
	public static function of(typed:TypedProgram, allStructuresOpen = false,
			?openStructures:Map<String, Bool>):ProgramFacts {
		var facts = new ProgramFacts();
		for (enumDecl in typed.enums)
			facts.addEnum(enumDecl);
		for (interfaceDecl in typed.interfaces)
			facts.addInterface(interfaceDecl);
		var byId:SymbolMap<TypedClass> = new SymbolMap();
		for (classDecl in typed.classes)
			byId.set(SymbolTable.intern(classDecl.name), classDecl);
		function add(classDecl:TypedClass):Void {
			var id = SymbolTable.intern(classDecl.name);
			if (facts.addedClasses.exists(id))
				return;
			var base = classDecl.base == null ? null : byId.get(SymbolTable.intern(classDecl.base));
			if (base != null)
				add(base);
			facts.addClass(classDecl);
		}
		for (classDecl in typed.classes)
			add(classDecl);
		for (native in typed.natives) {
			var lowering = nativeLoweringOf(native);
			if (lowering != IrNativeLowering.None)
				facts.nativeLowerings.set(native.name, lowering);
		}
		facts.genericOwnerAliases = typed.genericOwnerAliases;
		facts.nativeAbiTarget = typed.nativeAbiTarget;
		facts.allStructuresOpen = allStructuresOpen;
		var opened = openStructures != null ? openStructures : typed.openStructures;
		if (opened != null)
			facts.openStructures = opened;
		return facts;
	}

	/**
	 * Whether these facts, derived from the program whose declarations are `previous`, are those of `current`: fast-pathed on
	 * declaration identity, comparing only the few fields `addEnum`/`addClass` read when a single class or specialized enum was
	 * refreshed. It reads the declarations alone, which a session keeps without the last program's function bodies.
	 */
	public function holdsFor(previous:compiler.types.TypedDeclarations, current:TypedProgram,
			currentAllStructuresOpen = false, ?currentOpenStructures:Map<String, Bool>):Bool {
		if (nativeAbiTarget != current.nativeAbiTarget || allStructuresOpen != currentAllStructuresOpen)
			return false;
		var nextOpened = currentOpenStructures != null ? currentOpenStructures : current.openStructures;
		if (!sameFlags(openStructures, nextOpened == null ? [] : nextOpened))
			return false;
		if (previous.enums == current.enums && previous.interfaces == current.interfaces
			&& previous.classes == current.classes && previous.genericOwnerAliases == current.genericOwnerAliases
			&& previous.natives == current.natives)
			return true;
		if (previous.natives != current.natives && !sameNativeLowerings(previous.natives, current.natives))
			return false;
		if (previous.enums.length != current.enums.length
			|| previous.interfaces.length != current.interfaces.length
			|| previous.classes.length != current.classes.length)
			return false;
		if (previous.genericOwnerAliases != current.genericOwnerAliases
			&& !sameTexts(previous.genericOwnerAliases, current.genericOwnerAliases))
			return false;
		for (index in 0...current.enums.length) {
			var left = previous.enums[index], right = current.enums[index];
			if (left != right && !sameEnumFacts(left, right))
				return false;
		}
		for (index in 0...current.interfaces.length)
			if (previous.interfaces[index] != current.interfaces[index])
				return false;
		for (index in 0...current.classes.length) {
			var left = previous.classes[index], right = current.classes[index];
			if (left != right
				&& !sameClassFacts(left, right, inObservableHierarchy.exists(SymbolTable.known(left.name))))
				return false;
		}
		return true;
	}

	static function sameEnumFacts(left:TypedEnum, right:TypedEnum):Bool {
		if (left.name != right.name || left.equatable != right.equatable || left.cases.length != right.cases.length)
			return false;
		for (i in 0...left.cases.length) {
			var a = left.cases[i].params, b = right.cases[i].params;
			if (a.length != b.length)
				return false;
			for (j in 0...a.length)
				if (isVoid(a[j]) != isVoid(b[j]))
					return false;
		}
		return true;
	}

	static function sameErasedStorage(left:Null<TypedErasedStorage>, right:Null<TypedErasedStorage>):Bool {
		if (left == null || right == null)
			return left == right;
		if (left.parameters.join(",") != right.parameters.join(",") || left.arrays.length != right.arrays.length
			|| left.baseArguments.length != right.baseArguments.length)
			return false;
		for (index in 0...left.arrays.length)
			if (left.arrays[index].field != right.arrays[index].field
				|| !compiler.types.TypeRelations.equals(left.arrays[index].element, right.arrays[index].element))
				return false;
		for (index in 0...left.baseArguments.length)
			if (!compiler.types.TypeRelations.equals(left.baseArguments[index], right.baseArguments[index]))
				return false;
		return true;
	}

	static function sameClassFacts(left:TypedClass, right:TypedClass, checkObservedFields:Bool):Bool {
		if (left.name != right.name || left.base != right.base || left.isValue != right.isValue
			|| left.specializationOrigin != right.specializationOrigin)
			return false;
		var leftGeneric = left.genericParameters != null && left.genericParameters.length > 0,
			rightGeneric = right.genericParameters != null && right.genericParameters.length > 0;
		if (leftGeneric != rightGeneric)
			return false;
		if (left.interfaces != right.interfaces) {
			if (left.interfaces.length != right.interfaces.length)
				return false;
			for (i in 0...left.interfaces.length)
				if (left.interfaces[i] != right.interfaces[i])
					return false;
		}
		if (!sameErasedStorage(left.erasedStorage, right.erasedStorage))
			return false;
		if (!checkObservedFields || left.fields == right.fields)
			return true;
		var leftFields = left.fields, rightFields = right.fields, li = 0, ri = 0;
		while (true) {
			while (li < leftFields.length
				&& (leftFields[li].isStatic || !IrProgramAssembler.hasPhysicalStorage(leftFields[li])
				|| hasUnobservableMetadata(leftFields[li].metadata)))
				li++;
			while (ri < rightFields.length
				&& (rightFields[ri].isStatic || !IrProgramAssembler.hasPhysicalStorage(rightFields[ri])
				|| hasUnobservableMetadata(rightFields[ri].metadata)))
				ri++;
			var leftDone = li >= leftFields.length, rightDone = ri >= rightFields.length;
			if (leftDone || rightDone)
				return leftDone == rightDone;
			if (leftFields[li].name != rightFields[ri].name)
				return false;
			li++;
			ri++;
		}
	}

	/** No classes, enums or interfaces: for code that lowers types or runs a pass on a program built by hand. */
	public static function empty():ProgramFacts
		return new ProgramFacts();

	function new() {}

	/**
	 * Everything the IR passes read from this class, as one comparable text: the facts `addEnum`, `addInterface` and
	 * `addClass` derive from the typed program, and the target flags. The state a build produces while generating (generated
	 * objects, flat and inline value objects, serials) is not an input and is not part of it.
	 */
	public function inputState(profile:TargetProfile):String {
		var out = new StringBuilder();
		function section(label:String, keys:Array<String>, render:(String) -> String):Void {
			std.Comparison.sort(keys);
			out.append(label + "{");
			for (key in keys)
				out.append(key.byteLength() + ":" + key + "=" + render(key) + ",");
			out.append("}\n");
		}
		function symbolSection(label:String, ids:Array<SymbolId>, render:(SymbolId) -> String):Void {
			var entries = [for (id in ids) {name: id.name(), id: id}];
			entries.sort((a, b) -> std.Comparison.compare(a.name, b.name));
			out.append(label + "{");
			for (entry in entries)
				out.append(entry.name.byteLength() + ":" + entry.name + "=" + render(entry.id) + ",");
			out.append("}\n");
		}
		function flag(value:Null<Bool>):String {
			if (value == null)
				throw new InternalError("Missing Boolean fact while computing pipeline inputs");
			return value ? "1" : "0";
		}
		function text(value:Null<String>):String
			return value == null ? "-" : value.byteLength() + ":" + value;
		symbolSection("enumConstructorCounts", [for (id in enumConstructorCounts.keys()) id],
			id -> '${enumConstructorCounts.get(id)}');
		symbolSection("enumEquatableTypes", [for (id in enumEquatableTypeIds.keys()) id],
			id -> flag(enumEquatableTypeIds.get(id)));
		symbolSection("enumPayloadTypes", [for (id in enumPayloadTypes.keys()) id],
			id -> flag(enumPayloadTypes.get(id)));
		symbolSection("enumVoidPayloads", [for (id in enumVoidPayloads.keys()) id],
			id -> voidPayloadsText(enumVoidPayloads.get(id)));
		symbolSection("valueClasses", [for (id in valueClassIds.keys()) id], id -> flag(valueClassIds.get(id)));
		symbolSection("classBases", [for (id in classBases.keys()) id], id -> {
			var base = classBases.get(id);
			text(base == null ? null : base.name());
		});
		section("genericOwnerAliases", [for (key in genericOwnerAliases.keys()) key],
			key -> text(genericOwnerAliases.get(key)));
		section("nativeLowerings", [for (key in nativeLowerings.keys()) key],
			key -> '${nativeLowerings.get(key)}');
		symbolSection("genericClasses", [for (id in genericClassIds.keys()) id], id -> flag(genericClassIds.get(id)));
		symbolSection("genericOwnerOrigins", [for (id in genericOwnerOrigins.keys()) id],
			id -> text(genericOwnerOrigins.get(id)));
		symbolSection("equatableTypes", [for (id in equatableTypeIds.keys()) id],
			id -> flag(equatableTypeIds.get(id)));
		symbolSection("observableClasses", [for (id in observableClasses.keys()) id],
			id -> flag(observableClasses.get(id)));
		symbolSection("observableStateOwners", [for (id in observableStateOwners.keys()) id],
			id -> text(observableStateOwners.get(id)));
		symbolSection("erasedArrays", [for (id in erasedArrays.keys()) id], erasedArraysText);
		symbolSection("observableFieldBits", [for (id in observableFieldBitsById.keys()) id], id -> {
			var bits = observableFieldBitsById.get(id);
			if (bits == null)
				throw new InternalError('Missing Observable field facts for "${id.name()}"');
			var entries = [for (fid in bits.keys()) {name: fid.name(), bit: bits.get(fid)}];
			entries.sort((a, b) -> std.Comparison.compare(a.name, b.name));
			[for (entry in entries) entry.name + ":" + entry.bit].join(";");
		});
		symbolSection("typedInterfaceContracts", [for (id in typedInterfaceContracts.keys()) id],
			id -> contractText(typedInterfaceContracts.get(id)));
		out.append("allStructuresOpen{" + (allStructuresOpen ? "1" : "0") + "}\n");
		section("openStructures", [for (key in openStructures.keys()) key], key -> flag(openStructures.get(key)));
		out.append("nativeAbiTarget{" + nativeAbiTarget + "}");
		out.append("target{" + profile.key() + "}");
		return out.toString();
	}

	/**
	 * The first part of `inputState` that reads otherwise in `other`, by its label, or null when every part reads the same: the
	 * pipeline's root compares the facts so, without rendering them, and `--check-reuse` holds the answer to the texts.
	 */
	public function difference(other:ProgramFacts):Null<String> {
		if (other == this)
			return null;
		if (nativeAbiTarget != other.nativeAbiTarget)
			return "nativeAbiTarget";
		if (allStructuresOpen != other.allStructuresOpen)
			return "allStructuresOpen";
		if (!sameFlags(openStructures, other.openStructures))
			return "openStructures";
		if (!sameSymbolCounts(enumConstructorCounts, other.enumConstructorCounts))
			return "enumConstructorCounts";
		if (!sameSymbolFlags(enumEquatableTypeIds, other.enumEquatableTypeIds))
			return "enumEquatableTypes";
		if (!sameSymbolFlags(enumPayloadTypes, other.enumPayloadTypes))
			return "enumPayloadTypes";
		if (!sameSymbolVoidPayloads(enumVoidPayloads, other.enumVoidPayloads))
			return "enumVoidPayloads";
		if (!sameSymbolFlags(valueClassIds, other.valueClassIds))
			return "valueClasses";
		if (!sameSymbolIds(classBases, other.classBases))
			return "classBases";
		if (!sameTexts(genericOwnerAliases, other.genericOwnerAliases))
			return "genericOwnerAliases";
		if (!sameIntMaps(nativeLowerings, other.nativeLowerings))
			return "nativeLowerings";
		if (!sameSymbolFlags(genericClassIds, other.genericClassIds))
			return "genericClasses";
		if (!sameSymbolTexts(genericOwnerOrigins, other.genericOwnerOrigins))
			return "genericOwnerOrigins";
		if (!sameSymbolFlags(equatableTypeIds, other.equatableTypeIds))
			return "equatableTypes";
		if (!sameSymbolFlags(observableClasses, other.observableClasses))
			return "observableClasses";
		if (!sameSymbolTexts(observableStateOwners, other.observableStateOwners))
			return "observableStateOwners";
		if (!sameErasedArrays(other))
			return "erasedArrays";
		if (!sameSymbolFieldBits(observableFieldBitsById, other.observableFieldBitsById))
			return "observableFieldBits";
		if (!sameSymbolContracts(typedInterfaceContracts, other.typedInterfaceContracts))
			return "typedInterfaceContracts";
		return null;
	}

	/**
	 * Where `inputState` reads otherwise in `other`: the part `difference` names, then each text from the first character the two
	 * part, for `--check-reuse` to say what differs.
	 */
	public function differenceAt(other:ProgramFacts, profile:TargetProfile):Null<String> {
		var label = difference(other);
		if (label == null)
			return null;
		var mine = inputState(profile), theirs = other.inputState(profile), start = 0;
		var mineBytes = mine.utf8Bytes(), theirBytes = theirs.utf8Bytes();
		while (start < mineBytes.length && start < theirBytes.length && mineBytes.get(start) == theirBytes.get(start))
			start++;
		while (start > 0 && start < mineBytes.length && mineBytes.get(start) & 0xC0 == 0x80)
			start--;
		function from(text:String):String {
			var bytes = text.utf8Bytes(), end = start;
			while (end < bytes.length && end - start < 160 && bytes.get(end) != "\n".code)
				end++;
			while (end < bytes.length && bytes.get(end) & 0xC0 == 0x80)
				end--;
			return text.slice(bytes.textIndex(start), bytes.textIndex(end));
		}
		return '$label: "${from(mine)}" against "${from(theirs)}"';
	}

	static function sameSymbolCounts(a:SymbolMap<Int>, b:SymbolMap<Int>):Bool {
		if ((cast a:Map<Int, Int>) == (cast b:Map<Int, Int>))
			return true;
		var count = 0;
		for (key => value in a) {
			var other = b.get(key);
			if (other == null || other != value)
				return false;
			count++;
		}
		return symbolMapSize(b) == count;
	}

	static function sameSymbolFlags(a:SymbolMap<Bool>, b:SymbolMap<Bool>):Bool {
		if ((cast a:Map<Int, Bool>) == (cast b:Map<Int, Bool>))
			return true;
		var count = 0;
		for (key => value in a) {
			var other = b.get(key);
			if (other == null || other != value)
				return false;
			count++;
		}
		return symbolMapSize(b) == count;
	}

	static function sameSymbolIds(a:SymbolMap<SymbolId>, b:SymbolMap<SymbolId>):Bool {
		if ((cast a:Map<Int, Int>) == (cast b:Map<Int, Int>))
			return true;
		var count = 0;
		for (key => value in a) {
			var other = b.get(key);
			if (other == null || other != value)
				return false;
			count++;
		}
		return symbolMapSize(b) == count;
	}

	function sameErasedArrays(other:ProgramFacts):Bool {
		if (symbolMapSize(erasedArrays) != symbolMapSize(other.erasedArrays))
			return false;
		for (id in erasedArrays.keys())
			if (erasedArraysText(id) != other.erasedArraysText(id))
				return false;
		return true;
	}

	static function sameSymbolTexts(a:SymbolMap<String>, b:SymbolMap<String>):Bool {
		if ((cast a:Map<Int, String>) == (cast b:Map<Int, String>))
			return true;
		var count = 0;
		for (key => value in a) {
			var other = b.get(key);
			if (other == null || other != value)
				return false;
			count++;
		}
		return symbolMapSize(b) == count;
	}

	static function sameSymbolVoidPayloads(a:SymbolMap<Array<Array<Bool>>>, b:SymbolMap<Array<Array<Bool>>>):Bool {
		var count = 0;
		for (key => value in a) {
			var other = b.get(key);
			if (other == null || voidPayloadsText(value) != voidPayloadsText(other))
				return false;
			count++;
		}
		return symbolMapSize(b) == count;
	}

	static function sameSymbolFieldBits(a:SymbolMap<SymbolMap<Int>>, b:SymbolMap<SymbolMap<Int>>):Bool {
		var count = 0;
		for (key => value in a) {
			var other = b.get(key);
			if (other == null || !sameSymbolCounts(value, other))
				return false;
			count++;
		}
		return symbolMapSize(b) == count;
	}

	/**
	 * An interface's contract as one canonical text. Its types are spelled by `SemanticSignature`, which names a structure
	 * instead of walking its fields: a typedef that reaches itself has a cyclic field graph, which formatting the contract as
	 * a value would follow until the stack overflows.
	 */
	static function contractText(contract:Null<TypedInterface>):String {
		if (contract == null)
			throw new InternalError("Missing interface contract fact while computing pipeline inputs");
		var out = new StringBuilder();
		function text(value:String):Void
			out.append(value.byteLength() + ":" + value);
		text(contract.name);
		for (base in contract.bases)
			text(base);
		for (method in contract.methods) {
			out.append(";");
			text(method.name);
			for (argument in method.arguments)
				text(SemanticSignature.type(argument));
			out.append("->");
			text(SemanticSignature.type(method.result));
		}
		return out.toString();
	}

	/** A contract is the typed program's, the same object while its module is kept; one made again compares as it renders. */
	static function sameSymbolContracts(a:SymbolMap<TypedInterface>, b:SymbolMap<TypedInterface>):Bool {
		var count = 0;
		for (key => value in a) {
			var other = b.get(key);
			if (other == null || (other != value && contractText(other) != contractText(value)))
				return false;
			count++;
		}
		return symbolMapSize(b) == count;
	}

	static function symbolMapSize<T>(map:SymbolMap<T>):Int {
		var count = 0;
		for (_ in map)
			count++;
		return count;
	}

	static function sameFlags(a:Map<String, Bool>, b:Map<String, Bool>):Bool {
		if (a == b)
			return true;
		var count = 0;
		for (key => value in a) {
			var other = b.get(key);
			if (other == null || other != value)
				return false;
			count++;
		}
		return sizeOf(b) == count;
	}

	static function sameTexts(a:Map<String, String>, b:Map<String, String>):Bool {
		if (a == b)
			return true;
		var count = 0;
		for (key => value in a) {
			var other = b.get(key);
			if (other == null || other != value)
				return false;
			count++;
		}
		return sizeOf(b) == count;
	}

	static function sizeOf<T>(map:Map<String, T>):Int {
		var count = 0;
		for (_ in map)
			count++;
		return count;
	}

	/** Adds the facts of enum `enumDecl`: its layout, which compiler-generated key adapters and enum lowering read. */
	public function addEnum(enumDecl:TypedEnum):Void {
		var id = SymbolTable.intern(enumDecl.name);
		if (enumConstructorCounts.exists(id))
			throw new InternalError('Enum "${enumDecl.name}" already has its facts');
		for (constructor in enumDecl.cases)
			if (constructor.params.length > 0)
				enumPayloadTypes.set(id, true);
		if (enumDecl.cases.any(constructor -> constructor.params.any(isVoid)))
			enumVoidPayloads.set(id, [
				for (constructor in enumDecl.cases)
					[for (param in constructor.params) isVoid(param)]
			]);
		if (enumDecl.equatable == true)
			enumEquatableTypeIds.set(id, true);
		enumConstructorCounts.set(id, enumDecl.cases.length);
	}

	static function isVoid(type:compiler.types.Type.CompilerType):Bool
		return type.match(TVoid);

	/** `enumVoidPayloads` of one enum as text: per constructor, a 1 for each `Void` payload and a 0 for each other. */
	static function voidPayloadsText(constructors:Null<Array<Array<Bool>>>):String {
		if (constructors == null)
			throw new InternalError("Missing enum payload fact while computing pipeline inputs");
		var parts:Array<String> = [];
		for (payloads in constructors)
			parts.push([for (unit in payloads) unit ? "1" : "0"].join(""));
		return parts.join(".");
	}

	/** Adds interface `interfaceDecl`: its contract, and the bases a class implementing it reaches through it. */
	public function addInterface(interfaceDecl:TypedInterface):Void {
		var id = SymbolTable.intern(interfaceDecl.name);
		if (typedInterfaceContracts.exists(id))
			throw new InternalError('Interface "${interfaceDecl.name}" already has its facts');
		interfaceBases.set(id, [for (base in interfaceDecl.bases) SymbolTable.intern(base)]);
		typedInterfaceContracts.set(id, interfaceDecl);
	}

	/**
	 * Adds the facts of class `classDecl`: whether it is a value class (see `isHeaderlessValueClass`), what it extends (see
	 * `isUpcast`), and what it inherits: equality, observability and its observable fields' bits. Its interfaces and its base, when
	 * the program has it, are added first; a base the program does not have adds nothing.
	 */
	public function addClass(classDecl:TypedClass):Void {
		var name = classDecl.name, id = SymbolTable.intern(name);
		if (addedClasses.exists(id))
			throw new InternalError('Class "$name" already has its facts');
		addedClasses.set(id, true);
		extendedClasses = null;
		var own = [
			for (field in classDecl.fields)
				if (!field.isStatic && IrProgramAssembler.hasPhysicalStorage(field)
				&& !hasUnobservableMetadata(field.metadata))
				SymbolTable.intern(field.name)
		];
		if (own.length > 0)
			ownObservedFields.set(id, own);
		if (classDecl.specializationOrigin != null)
			genericOwnerOrigins.set(id, classDecl.specializationOrigin);
		if (classDecl.genericParameters != null && classDecl.genericParameters.length > 0)
			genericClassIds.set(id, true);
		if (classDecl.isValue)
			valueClassIds.set(id, true);
		var base = classDecl.base, baseId = base == null ? SymbolId.NONE : SymbolTable.intern(base);
		if (!baseId.isNone())
			classBases.set(id, baseId);
		addErasedArrays(classDecl, id, baseId);
		var equatableBase = !baseId.isNone() && equatableTypeIds.exists(baseId);
		if (equatableBase
			|| classDecl.interfaces.any(interfaceName -> extendsInterface(SymbolTable.intern(interfaceName), false,
			new SymbolMap())))
			equatableTypeIds.set(id, true);
		var observableBase = !baseId.isNone() && observableClasses.exists(baseId) ? baseId : SymbolId.NONE;
		if (observableBase.isNone() && !classDecl.interfaces
			.any(interfaceName -> extendsInterface(SymbolTable.intern(interfaceName), true, new SymbolMap())))
			return;
		observableClasses.set(id, true);
		var cur:Null<SymbolId> = id, steps = 0;
		while (cur != null && !cur.isNone() && !inObservableHierarchy.exists(cur) && steps++ < 64) {
			inObservableHierarchy.set(cur, true);
			cur = classBases.get(cur);
		}
		var fields = observedFields(id), byField:SymbolMap<Int> = new SymbolMap();
		for (index in 0...fields.length)
			byField.set(fields[index], index);
		observableFieldBitsById.set(id, byField);
		observableStateOwners.set(id, observableBase.isNone() ? name : observableStateOwners.get(observableBase)
			?? throw new InternalError('Observable class "${observableBase.name()}" has no state owner'));
	}

	/** Adds the erased arrays of `classDecl`: those of its base at the arguments it extends it with, then its own. */
	function addErasedArrays(classDecl:TypedClass, id:SymbolId, baseId:SymbolId):Void {
		var storage = classDecl.erasedStorage,
			inherited = baseId.isNone() ? null : erasedArrays.get(baseId),
			fields:Array<ErasedArray> = [];
		if (inherited != null) {
			var arguments = storage == null ? [] : storage.baseArguments,
				substitutions:Map<String, CompilerType> = [
					for (index in 0...inherited.parameters.length)
						if (index < arguments.length) inherited.parameters[index] => arguments[index]
				];
			for (field in inherited.fields)
				fields.push({
					owner: field.owner,
					name: field.name,
					element: compiler.types.typing.GenericElaboration.substitute(field.element, null, substitutions)
				});
		}
		if (storage != null && classDecl.nativeLayouts.length == 0)
			for (array in storage.arrays)
				if (classDecl.fields.any(field -> field.name == array.field
					&& IrProgramAssembler.hasPhysicalStorage(field)))
					fields.push({owner: classDecl.name, name: array.field, element: array.element});
		if (fields.length > 0)
			erasedArrays.set(id, {parameters: storage == null ? [] : storage.parameters, fields: fields});
	}

	/** Whether interface `id` is `Observable` (`observable`) or one of the equality interfaces, or extends one. */
	function extendsInterface(id:SymbolId, observable:Bool, visiting:SymbolMap<Bool>):Bool {
		if (observable ? id == OBSERVABLE_ID : id == EQUATABLE_ID || id == HASHABLE_ID || id == COMPARABLE_ID)
			return true;
		if (visiting.exists(id))
			return false;
		visiting.set(id, true);
		var bases = interfaceBases.get(id);
		if (bases != null)
			for (base in bases)
				if (extendsInterface(base, observable, visiting))
					return true;
		return false;
	}

	/** The `SymbolId`s of the observable fields of class `id` and its bases, bases' first, in declaration order. */
	function observedFields(id:SymbolId):Array<SymbolId> {
		if (!addedClasses.exists(id))
			return [];
		var base = classBases.get(id),
			result = base == null ? [] : observedFields(base),
			own = ownObservedFields.get(id);
		if (own != null)
			for (field in own)
				result.push(field);
		return result;
	}

	public inline function isValueClass(name:String):Bool {
		var id = SymbolTable.known(name);
		return !id.isNone() && valueClassIds.exists(id);
	}

	public inline function classBase(name:String):Null<String> {
		var id = SymbolTable.known(name);
		if (id.isNone())
			return null;
		var base = classBases.get(id);
		return base == null ? null : base.name();
	}

	public inline function classBaseId(id:SymbolId):SymbolId {
		var base = id.isNone() ? null : classBases.get(id);
		return base == null ? SymbolId.NONE : base;
	}

	public inline function typedInterfaceContract(name:String):Null<TypedInterface> {
		var id = SymbolTable.known(name);
		return id.isNone() ? null : typedInterfaceContracts.get(id);
	}

	public inline function enumConstructorCount(name:String):Null<Int> {
		var id = SymbolTable.known(name);
		return id.isNone() ? null : enumConstructorCounts.get(id);
	}

	public inline function hasEnumPayload(name:String):Bool {
		var id = SymbolTable.known(name);
		return !id.isNone() && enumPayloadTypes.exists(id);
	}

	public inline function enumVoidPayloadOf(name:String):Null<Array<Array<Bool>>> {
		var id = SymbolTable.known(name);
		return id.isNone() ? null : enumVoidPayloads.get(id);
	}

	public function genericOwnerOrigin(name:String):String {
		var id = SymbolTable.known(name);
		var origin = id.isNone() ? null : genericOwnerOrigins.get(id);
		return origin == null ? name : origin;
	}

	static function hasUnobservableMetadata(metadata:Array<compiler.syntax.Ast.AstMetadata>):Bool {
		for (entry in metadata)
			if (entry.name == "unobservable")
				return true;
		return false;
	}

	/** The object field carrying this observable hierarchy's shared dependency source. */
	public function observableStateOwner(className:String):Null<String> {
		var id = SymbolTable.known(className);
		return id.isNone() ? null : observableStateOwners.get(id);
	}

	public function observableNamedFieldBit(className:String, fieldName:String):Null<Int> {
		var id = SymbolTable.known(className);
		if (id.isNone())
			return null;
		var fields = observableFieldBitsById.get(id);
		if (fields == null)
			return null;
		var fid = SymbolTable.known(fieldName);
		return fid.isNone() ? null : fields.get(fid);
	}

	/** Field reservation for an object's concrete Observable class. */
	public function observableClassFieldCount(className:String):Null<Int> {
		var id = SymbolTable.known(className);
		var fields = id.isNone() ? null : observableFieldBitsById.get(id);
		if (fields == null)
			return null;
		var count = 0;
		for (bit in fields)
			if (bit >= count)
				count = bit + 1;
		return count < 1 ? 1 : count;
	}

	static function nativeLoweringOf(native:compiler.types.TypedAst.TypedNative):IrNativeLowering {
		if (native.library != "haxeon_runtime" || !native.convention.match(HashLinkNative))
			return IrNativeLowering.None;
		return IrNativeLowering.bySymbol(native.symbol, native.arguments.length);
	}

	static function sameNativeLowerings(left:Array<compiler.types.TypedAst.TypedNative>,
			right:Array<compiler.types.TypedAst.TypedNative>):Bool {
		var leftMap:Map<String, Int> = [];
		for (native in left) {
			var lowering = nativeLoweringOf(native);
			if (lowering != IrNativeLowering.None)
				leftMap.set(native.name, lowering);
		}
		var rightMap:Map<String, Int> = [];
		for (native in right) {
			var lowering = nativeLoweringOf(native);
			if (lowering != IrNativeLowering.None)
				rightMap.set(native.name, lowering);
		}
		return sameIntMaps(leftMap, rightMap);
	}

	static function sameIntMaps(left:Map<String, Int>, right:Map<String, Int>):Bool {
		var count = 0;
		for (key => value in left) {
			count++;
			if (right.get(key) != value)
				return false;
		}
		for (_ in right.keys())
			count--;
		return count == 0;
	}
}
