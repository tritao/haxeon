package compiler.backend.wasm.gc;

import compiler.backend.wasm.WasmArraySemantics;
import compiler.backend.wasm.WasmValueLayout;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeIds;
import compiler.ir.IrTypeTools;

import compiler.ir.Ir.IrEnum;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrObjectField;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.IrFunction;
import compiler.runtime.RuntimeType;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmCompositeType;
import compiler.backend.wasm.WasmTypes.WasmFieldType;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmHeapType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmRefType;
import compiler.backend.wasm.WasmTypes.WasmStorageType;
import compiler.backend.wasm.WasmTypes.WasmSubtype;
import compiler.backend.wasm.runtime.WasmNumberBoxes;
import compiler.backend.wasm.WasmTypes.WasmTypeGroup;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.runtime.WasmReflectionTable;
import compiler.backend.wasm.runtime.WasmScalarAbi.WasmScalarSignature;
import compiler.backend.wasm.runtime.WasmScalarAbi.WasmScalarVirtual;
import compiler.backend.wasm.runtime.WasmScalarAbi;
import runtime.ValueText;

typedef WasmGcArrayTypePlan = {
	final wrapperTypeIndex:Int;
	final storageTypeIndex:Int;
}

/**
	Plans nominal GC types for an IR program independently from Linear32 byte offsets.
	The planned types are emitted as one recursive group so mutually referring Haxe types
	can use stable indices before function lowering begins.
 **/
class WasmGcTypePlan {
	public final program:IrProgram;
	public final runtimeTypeIds:compiler.backend.wasm.WasmTypeIdPlan;
	public final scalarSignatures:SymbolMap<WasmScalarSignature>;
	public final scalarClosures:SymbolMap<Bool>;
	public final scalarVirtuals:SymbolMap<WasmScalarVirtual>;
	/** Recursive scalar leaves for value locals, signatures and inline holder fields. */
	public final values:WasmValueLayout;
	public final typeGroups:Array<WasmTypeGroup> = [];
	public final objectTypeIndices:SymbolMap<Int> = new SymbolMap();
	public final objectFieldIndices:SymbolMap<SymbolMap<Int>> = new SymbolMap();
	public final enumTypeIndices:SymbolMap<Int> = new SymbolMap();
	/** Dense 0-based active enum IDs (`0 .. activeEnums.length - 1`), stored in `ENUM_META_FIELD`. */
	public final enumIds:SymbolMap<Int> = new SymbolMap();
	/** Boxed enum kind, independent of the concrete declaration and payload. */
	public var enumRootTypeIndex(default, null):Int = -1;
	/** Enum header field 0: 0-based constructor tag. */
	public static inline final ENUM_TAG_FIELD = 0;
	/** Enum header field 1: `(enumId << 1) | isNullary`, giving O(1) enum identity and nullary checks. */
	public static inline final ENUM_META_FIELD = 1;
	/** Fields before an enum constructor's payload: the tag and the enum id + nullary metadata word. */
	public static inline final ENUM_HEADER_FIELDS = 2;
	public final enumConstructorTypeIndices:SymbolMap<Array<Int>> = new SymbolMap();
	public final arrayTypes:Map<Int, WasmGcArrayTypePlan> = [];
	public final iteratorTypeIndices:Map<Int, Int> = [];
	public final functionTypeIndices:SymbolMap<Int> = new SymbolMap();
	public final boxedPrimitiveTypeIndices:Map<Int, Int> = [];
	final leafValueObjects:SymbolMap<Bool> = new SymbolMap();

	final implementorCache:SymbolMap<Array<Int>> = new SymbolMap();
	final closureSignatureIds:Map<Int, Int> = [];
	var nextClosureSignatureId:Int = 0;

	/** Closure cast targets distinguish source types even when their Wasm signatures coincide. */
	public function closureSignatureId(type:IrType):Int {
		var key = IrTypeIds.id(type), existing = closureSignatureIds.get(key);
		if (existing != null)
			return existing;
		var result = nextClosureSignatureId++;
		closureSignatureIds.set(key, result);
		return result;
	}

	/** 128-bit digest of all assigned closure signature IDs, for backend unit-cache invalidation. */
	public function closureSignatureDigest():Array<Int> {
		var entries = [
			for (typeId => sigId in closureSignatureIds)
				{text: IrTypeIdentity.text(IrTypeIds.type(typeId)), sig: sigId}
		];
		entries.sort((left, right) -> std.Comparison.compare(left.text, right.text));
		var digest = new compiler.core.WideDigest();
		digest.int(entries.length);
		for (entry in entries) {
			digest.string(entry.text);
			digest.int(entry.sig);
		}
		digest.finish();
		return [digest.first, digest.second, digest.third, digest.fourth];
	}

	/** 128-bit digest of all active enum IDs, for backend unit-cache invalidation. */
	public function enumIdsDigest():Array<Int> {
		var digest = new compiler.core.WideDigest();
		digest.int(activeEnums.length);
		for (index in 0...activeEnums.length) {
			digest.string(activeEnums[index].name);
			digest.int(index);
		}
		digest.finish();
		return [digest.first, digest.second, digest.third, digest.fourth];
	}

	public var byteArrayTypeIndex(default, null):Int = -1;

	/** The abstract base wrapper every `Array` subtypes (`len`, `elem_type`), or -1 for a program without arrays. */
	public var arrayWrapperTypeIndex(default, null):Int = -1;

	/** The concrete wrapper for shared `anyref` storage (which also holds `forward` for retyped `Array<Dynamic>`), or -1. */
	public var arrayAnyWrapperTypeIndex(default, null):Int = -1;

	/** Lane-array types are reserved only when a program contains an inline value-array allocator. */
	public var valueArrayWrapperTypeIndex(default, null):Int = -1;
	public var valueArrayI32LaneTypeIndex(default, null):Int = -1;
	public var valueArrayI64LaneTypeIndex(default, null):Int = -1;
	public var valueArrayReferenceLaneTypeIndex(default, null):Int = -1;
	public var valueArrayForwardLaneTypeIndex(default, null):Int = -1;
	public static inline final VALUE_ARRAY_REFERENCE_FIELD = 3;
	public static inline final VALUE_ARRAY_SCALAR_STRIDE_FIELD = 4;
	public static inline final VALUE_ARRAY_REFERENCE_STRIDE_FIELD = 5;
	public static inline final VALUE_ARRAY_WORD_BITS_FIELD = 6;
	public static inline final VALUE_ARRAY_VALIDITY_FIELD = 7;
	public static inline final VALUE_ARRAY_READ_BRIDGE_FIELD = 8;
	public static inline final VALUE_ARRAY_WRITE_BRIDGE_FIELD = 9;
	public static inline final VALUE_ARRAY_ACCEPTS_BRIDGE_FIELD = 10;
	public static inline final VALUE_ARRAY_CAPACITY_FIELD = 11;
	public static inline final VALUE_ARRAY_FORWARD_HEADER_FIELD = 12;

	/** The `i32` array of the positions a walk record says a map dropped (`WasmGcWalkRecords`). */
	public var walkDropsTypeIndex(default, null):Int = -1;

	/** The walk record of loops over maps (`WasmGcWalkRecords`): the successor record and the dropped positions. */
	public var walkRecordTypeIndex(default, null):Int = -1;

	/**
	 * Supertype of every class struct, whose first field is the module's class ID and second its identity hash
	 * (`IDENTITY_HASH_FIELD`). Reading the class ID from any Dynamic value is one test and one field read, which is what
	 * makes dispatch on a value's class independent of how many classes the program has. -1 when the program has no objects.
	 */
	public var objectRootTypeIndex(default, null):Int = -1;

	/**
	 * The header field of an object's identity hash (`runtime.IdentityHash`): 0 until the object is first hashed, then the
	 * number it was given. A reference has no address to hash on Wasm GC, so an object keeps its own.
	 */
	public static inline final IDENTITY_HASH_FIELD = 1;

	/** Fields before an object's own: the class id and the identity hash. */
	public static inline final OBJECT_HEADER_FIELDS = 2;

	/** The field of an object with a byte payload (`usesBytePayload`) that holds its byte array. */
	public static inline final PAYLOAD_BYTES_FIELD = OBJECT_HEADER_FIELDS;

	/** The field of an object with a byte payload that holds the payload's offset in its byte array. */
	public static inline final PAYLOAD_OFFSET_FIELD = OBJECT_HEADER_FIELDS + 1;

	/** Immutable `(array i32)` holding `RuntimeData.address` tables, or -1 when the program has none. */
	public var staticDataTypeIndex(default, null):Int = -1;

	public var bytesTypeIndex(default, null):Int = -1;
	public var managedBytesTypeIndex(default, null):Int = -1;
	public var nativePointerTypeIndex(default, null):Int = -1;
	public var closureTypeIndex(default, null):Int = -1;

	/** Closure field holding its source-language signature ID (WasmGcClosureAdapters). */
	public static inline final CLOSURE_SIGNATURE_FIELD = 2;

	final objectDeclarations:SymbolMap<IrObject> = new SymbolMap();
	/** Records still used as views into a containing byte payload. */
	final bytePayloadObjects:SymbolMap<Bool> = new SymbolMap();
	final enumDeclarations:SymbolMap<IrEnum> = new SymbolMap();
	public final activeEnums:Array<IrEnum> = [];
	final liveObjects:SymbolMap<Bool> = new SymbolMap();
	final liveEnums:SymbolMap<Bool> = new SymbolMap();
	final pendingObjects:Array<String> = [];
	final pendingEnums:Array<String> = [];
	final reachableFunctions:Null<SymbolMap<Bool>>;
	final usedNatives:Null<Map<String, Bool>>;
	final usedCNatives:Null<SymbolMap<Bool>>;
	final usedGlobals:Null<SymbolMap<Bool>>;
	final filterNamedTypes:Bool;
	final orderedObjects:Array<IrObject> = [];
	final flattenedObjectFields:SymbolMap<Array<IrObjectField>> = new SymbolMap();
	final physicalObjectFields:SymbolMap<Array<IrObjectField>> = new SymbolMap();
	public final inlineValueFields:Bool;
	final arrayElements:Array<IrType> = [];
	final iteratorElements:Array<IrType> = [];
	final collectedValueTypes:Array<IrType> = [];
	final functionSignatures:Array<WasmGcFunctionSignature> = [];
	final seenArrayElements:Map<Int, Bool> = [];
	final seenIteratorElements:Map<Int, Bool> = [];
	final seenValueTypes:Map<Int, Bool> = [];
	final seenRawTypes:Map<Int, Bool> = [];
	final subtypes:Array<WasmSubtype> = [];
	final plannedFunctionTypes:SymbolMap<WasmFunctionType> = new SymbolMap();
	final knownUsesStaticData:Null<Bool>;

	public function new(program:IrProgram, inlineValueFields = false,
			?scalarSignatures:SymbolMap<WasmScalarSignature>,
			?scalarClosures:SymbolMap<Bool>, ?scalarVirtuals:SymbolMap<WasmScalarVirtual>,
			?reachable:SymbolMap<Bool>, ?usedNatives:Map<String, Bool>, ?usedCNatives:SymbolMap<Bool>,
			?usedGlobals:SymbolMap<Bool>, ?knownTypeIdPlan:compiler.backend.wasm.WasmTypeIdPlan,
			?knownValues:WasmValueLayout, ?knownUsesStaticData:Null<Bool>) {
		this.program = program;
		this.runtimeTypeIds = knownTypeIdPlan != null
			? knownTypeIdPlan : compiler.backend.wasm.WasmTypeIdPlan.forProgram(program);
		this.scalarSignatures = scalarSignatures == null ? new SymbolMap() : scalarSignatures;
		this.scalarClosures = scalarClosures == null ? new SymbolMap() : scalarClosures;
		this.scalarVirtuals = scalarVirtuals == null ? new SymbolMap() : scalarVirtuals;
		this.inlineValueFields = inlineValueFields;
		this.reachableFunctions = reachable;
		this.usedNatives = usedNatives;
		this.usedCNatives = usedCNatives;
		this.usedGlobals = usedGlobals;
		this.knownUsesStaticData = knownUsesStaticData;
		var reflectsClasses = usedNatives != null
			&& (usedNatives.exists("__type_class_create") || usedNatives.exists("__type_class_create_empty"));
		this.filterNamedTypes = reachable != null && !reflectsClasses;
		for (object in program.objects) if (object.isValue) leafValueObjects.set(SymbolTable.intern(object.name), true);
		for (object in program.objects) if (object.base != null)
			leafValueObjects.remove(SymbolTable.intern(object.base));
		values = knownValues != null ? knownValues : new WasmValueLayout(program);
		indexDeclarations();
		planBytePayloads();
		collectProgramTypes();
		orderActiveDeclarations();
		reserveNamedTypes();
		reserveRuntimeTypes();
		reserveGenericTypes();
		validateCollectedValueTypes();
		defineNamedTypes();
		defineRuntimeTypes();
		defineGenericTypes();
		defineWalkRecordTypes();
		typeGroups.push(RecGroup(subtypes.copy()));
	}

	/** Appends the plan to a fresh module before function signatures are interned. */
	public function addTo(module:WasmModule):Void {
		if (module.typeCount() != 0)
			throw new InternalError("Wasm GC type plans must be added before other module types");
		for (group in typeGroups)
			switch group {
				case RecGroup(types):
					if (module.addRecGroup(types) != 0)
						throw new InternalError("Wasm GC type plan did not begin at type index zero");
				case Single(type):
					module.addType(type);
			}
	}

	public function objectType(name:String):Int
		return requireSymbolIndex(objectTypeIndices, SymbolTable.known(name), 'Unknown Wasm GC object type "$name"');

	public function hasObjectType(name:String):Bool {
		var id = SymbolTable.known(name);
		return !id.isNone() && objectTypeIndices.exists(id);
	}

	public function isLeafValueObject(name:String):Bool {
		var id = SymbolTable.known(name);
		return !id.isNone() && leafValueObjects.exists(id);
	}

	public function usesBytePayload(name:String):Bool {
		var id = SymbolTable.known(name);
		return !id.isNone() && bytePayloadObjects.exists(id);
	}

	function planBytePayloads():Void {
		if (inlineValueFields) return;
		// Until inline record places are flattened, a nested record and each view reachable from it must share bytes.
		var pending:Array<String> = [];
		for (object in program.objects) if (object.nativeLayout != null)
			for (field in object.fields) if (field.nativeLayout != null && field.nativeLayout.inlineRecord) {
			pending.push(object.name);
			break;
		}
		while (pending.length > 0) {
			var name = pending.pop();
			if (name == null) continue;
			var nameId = SymbolTable.intern(name);
			if (bytePayloadObjects.exists(nameId)) continue;
			bytePayloadObjects.set(nameId, true);
			var object = objectDeclarations.get(nameId);
			if (object == null) throw new InternalError('Missing Wasm GC record "$name"');
			for (field in object.fields) if (field.nativeLayout != null && field.nativeLayout.inlineRecord)
				switch IrTypeTools.valueType(field.type) {
				case Obj(childSym): var child = childSym.name();
					pending.push(child);
				default: throw new InternalError('Invalid inline record ${field.name}');
			}
		}
	}

	public function objectFieldIndex(objectName:String, fieldName:String):Int {
		var objId = SymbolTable.known(objectName),
			fieldId = SymbolTable.known(fieldName),
			fields = objId.isNone() ? null : objectFieldIndices.get(objId),
			index = fields == null || fieldId.isNone() ? null : fields.get(fieldId);
		if (index == null)
			throw new InternalError('Unknown field "$objectName.$fieldName" in Wasm GC type plan');
		return index;
	}

	public function objectField(objectName:String, fieldName:String):IrObjectField {
		var objId = SymbolTable.known(objectName),
			fields = objId.isNone() ? null : physicalObjectFields.get(objId);
		if (fields != null)
			for (field in fields)
				if (field.name == fieldName)
					return field;
		throw new InternalError('Unknown field "$objectName.$fieldName" in Wasm GC type plan');
	}

	public function physicalFields(objectName:String):Array<IrObjectField> {
		var objId = SymbolTable.known(objectName),
			fields = objId.isNone() ? null : physicalObjectFields.get(objId);
		if (fields == null) throw new InternalError('Unknown Wasm GC object "$objectName"');
		return fields;
	}

	public function hasPhysicalField(objectName:String, fieldName:String):Bool {
		var objId = SymbolTable.known(objectName),
			fieldId = SymbolTable.known(fieldName),
			fields = objId.isNone() ? null : objectFieldIndices.get(objId);
		return fields != null && !fieldId.isNone() && fields.exists(fieldId);
	}

	/** Returns class type indices that can satisfy a Haxe virtual interface cast. */
	/** Classes implementing an interface, cached: every interface type test over Dynamic values asks for them. */
	public function interfaceImplementors(interfaceName:String):Array<Int> {
		var id = SymbolTable.intern(interfaceName),
			cached = implementorCache.get(id);
		if (cached != null)
			return cached;
		var result:Array<Int> = [];
		for (object in orderedObjects)
			if (objectImplementsInterface(object.name, interfaceName))
				result.push(objectType(object.name));
		implementorCache.set(id, result);
		return result;
	}

	/** Interface implementors that do not have a dense class id (e.g. value structs or un-numbered classes). */
	public function nonClassIdInterfaceImplementors(interfaceName:String):Array<Int> {
		var classIds = program.classIds.ids, result:Array<Int> = [];
		for (object in orderedObjects)
			if (!classIds.exists(object.name) && objectImplementsInterface(object.name, interfaceName))
				result.push(objectType(object.name));
		return result;
	}

	public function enumType(name:String):Int
		return requireSymbolIndex(enumTypeIndices, SymbolTable.known(name), 'Unknown Wasm GC enum type "$name"');

	public function enumId(name:String):Int
		return requireSymbolIndex(enumIds, SymbolTable.known(name), 'Unknown Wasm GC enum id "$name"');

	public function hasEnumType(name:String):Bool {
		var id = SymbolTable.known(name);
		return !id.isNone() && enumTypeIndices.exists(id);
	}

	public function enumConstructorType(name:String, constructor:Int):Int {
		var id = SymbolTable.known(name),
			constructors = id.isNone() ? null : enumConstructorTypeIndices.get(id);
		if (constructors == null || constructor < 0 || constructor >= constructors.length)
			throw new InternalError('Unknown constructor $constructor in Wasm GC enum "$name"');
		return constructors[constructor];
	}

	/** Enum constructors inherit the shared tag and metadata header; payload fields start at `ENUM_HEADER_FIELDS`. */
	public function enumFieldIndex(name:String, constructor:Int, field:Int):Int {
		var nameId = SymbolTable.known(name);
		var declaration = nameId.isNone() ? null : enumDeclarations.get(nameId);
		if (declaration == null || constructor < 0 || constructor >= declaration.cases.length)
			throw new InternalError('Unknown constructor $constructor in Wasm GC enum "$name"');
		if (field < 0 || field >= declaration.cases[constructor].params.length)
			throw new InternalError('Unknown field $field in Wasm GC enum constructor $constructor of "$name"');
		return field + ENUM_HEADER_FIELDS;
	}

	/** Whether `Array<element>` may alias arrays of arbitrary concrete storage classes via `$ArrayBase`. */
	public static function isDynamicArrayElement(element:IrType):Bool
		return switch element {
			case Dyn, SharedRef, Nullable(_), Structure(_): true;
			default: false;
		};

	/** Whether `Array<element>` uses the abstract `$ArrayBase` wrapper (dynamic views, erased slots, or value-array candidates). */
	public function isBaseWrapperArrayElement(element:IrType):Bool {
		if (isDynamicArrayElement(element))
			return true;
		if (valueArrayWrapperTypeIndex < 0)
			return false;
		return switch element {
			case Obj(nameSym):
				var decl = objectDeclarations.get(nameSym);
				decl != null && decl.isValue;
			case Enum(nameSym):
				var decl = enumDeclarations.get(nameSym);
				decl != null && decl.inlineStorage != null;
			case EnumTag(_):
				true;
			default: false;
		};
	}

	/** Concrete typed wrapper `$ArrayWrapper<S>` for typed arrays, or abstract `$ArrayBase` for dynamic/value-array views. */
	public function arrayType(element:IrType):Int
		return isBaseWrapperArrayElement(element) ? arrayWrapperTypeIndex : arrayPlan(element).wrapperTypeIndex;

	/** Concrete typed wrapper `$ArrayWrapper<S>` for `element`'s storage class (including `$ArrayWrapper<anyref>` for `Dyn`). */
	public function arrayWrapperType(element:IrType):Int
		return arrayPlan(element).wrapperTypeIndex;

	/**
	 * Whether this module can ever set `array.forward`: via `__array_check_cast`, value-array retyping, or an array
	 * adopting the element type of the nested-array storage it is held in (ADR 0034), which retypes unboxed storage.
	 */
	public function canForwardArrays():Bool {
		if (arrayAnyWrapperTypeIndex < 0)
			return false;
		if (usedNatives == null || valueArrayWrapperTypeIndex >= 0)
			return true;
		return usedNatives.exists("__array_check_cast") || usedNatives.exists("__value_array_retype")
			|| WasmArraySemantics.nestedArrayTypes(arrayElements,
			true).any(nested -> !usesSharedAnyStorage(nested.element));
	}

	/** Whether `$ArrayWrapper<S>` for `element` carries the nullable `$forward` field used when retyping `Array<Dynamic>`. */
	public function hasArrayForwardField(element:IrType):Bool
		return usesSharedAnyStorage(element) && canForwardArrays();

	public function arrayStorageType(element:IrType):Int
		return arrayPlan(element).storageTypeIndex;

	/** Element types with planned array storage, in first-use order. */
	public function arrayElementTypes():Array<IrType>
		return arrayElements.copy();

	/**
	 * Runtime type IDs of non-class, non-enum types that reachable code or dynamic array checks can pass to
	 * `__std_is_of_type` / `__std_is_exact_type` in a release build.
	 */
	public function queriedDynamicTypeIds():Map<Int, Bool> {
		var ids:Map<Int, Bool> = [];
		function addType(type:IrType):Void {
			ids.set(runtimeTypeIds.id(type), true);
			if (type.match(Array(_)))
				ids.set(runtimeTypeIds.id(Array(Dyn)), true);
		}
		for (fn in program.functions) {
			if (reachableFunctions != null && !reachableFunctions.exists(fn.symbol.symbolId()))
				continue;
			var ir = fn.encodedBody();
			for (row in ir.rows())
				if (ir.opcode(row) == IrOpcode.TypeValue)
					addType(ir.typeOperand(row));
		}
		var checksDynamicArrays = usedNatives == null
			|| usedNatives.exists("__array_check_cast")
			|| usedNatives.exists("__array_set_any")
			|| usedNatives.exists("__array_push_any")
			|| usedNatives.exists("__array_unshift_any")
			|| usedNatives.exists("__array_insert_any");
		if (checksDynamicArrays) {
			for (element in arrayElements)
				addType(element);
			for (nested in WasmArraySemantics.nestedArrayTypes(arrayElements, true))
				addType(nested.element);
		}
		return ids;
	}

	/** Reference to element-typed storage; each concrete wrapper's data field holds it directly. */
	public function arrayStorageReference(element:IrType):WasmRefType
		return {nullable: false, heap: Type(arrayStorageType(element))};

	public static inline function arrayLengthFieldIndex():Int
		return 0;

	/** Runtime type id of the storage element type, the counterpart of HashLink's `varray.at`. */
	public static inline function arrayElementTypeFieldIndex():Int
		return 1;

	/** Backing storage array field on every concrete `$ArrayWrapper<S>` and `$ValueArrayWrapper`. */
	public static inline function arrayDataFieldIndex():Int
		return 2;

	/** Forwarding pointer on `$ArrayWrapper<anyref>` when a `Dyn` array is retyped to another storage class or value array. */
	public static inline function arrayForwardFieldIndex():Int
		return 3;

	public function iteratorType(element:IrType):Int
		return requireIntIndex(iteratorTypeIndices, canonicalTypeId(element), 'Unknown Wasm GC iterator type');

	public static inline function iteratorArrayFieldIndex():Int
		return 0;

	public static inline function iteratorPositionFieldIndex():Int
		return 1;

	public function functionTypeIndex(arguments:Array<IrType>, result:IrType):Int {
		var type = wasmFunctionType(arguments, result),
			key = SymbolTable.known(wasmFunctionTypeKey(type));
		return requireSymbolIndex(functionTypeIndices, key,
			"Wasm GC function signature was not reserved by the type plan");
	}

	public function wasmFunctionType(arguments:Array<IrType>, result:IrType):WasmFunctionType {
		return {parameters: [for (argument in arguments) valueType(argument)],
			results: switch result {
				case Void: [];
				default: [valueType(result)];
			}
		};
	}

	/** The unboxed calling convention for direct value arguments and results. */
	public function scalarFunctionType(arguments:Array<IrType>, result:IrType):WasmFunctionType {
		var parameters:Array<WasmValueType> = [];
		for (argument in arguments)
			for (part in scalarValueTypes(argument)) parameters.push(part);
		return {parameters: parameters, results: (switch (result) {
			case Void: true;
			default: false;
		}) ? [] : scalarValueTypes(result)};
	}

	public function scalarSignatureType(signature:WasmScalarSignature):WasmFunctionType {
		var parameters:Array<WasmValueType> = [];
		for (argument in signature.arguments) for (part in scalarValueTypes(argument)) parameters.push(part);
		return {parameters: parameters, results: scalarResultTypes(signature)};
	}

	public function scalarResultTypes(signature:WasmScalarSignature):Array<WasmValueType> {
		var result:Array<WasmValueType> = [];
		if (signature.mutatesReceiver) for (part in scalarValueTypes(signature.arguments[0])) result.push(part);
		if ((switch (signature.result) {
			case Void: false;
			default: true;
		})) for (part in scalarValueTypes(signature.result)) result.push(part);
		if (signature.throwsReceiver) {
			result.push(valueType(Dyn));
			result.push(I32);
		}
		return result;
	}

	public function scalarValueTypes(type:IrType):Array<WasmValueType> {
		if (!values.isValue(type)) return [valueType(type)];
		return [for (slot in values.leaves(type)) valueType(slot.type)];
	}

	public function closureFunctionType(type:IrType):WasmFunctionType
		return switch type {
			case Function(arguments, result):
				var id = SymbolTable.known(IrTypeIdentity.text(type));
				!id.isNone() && scalarClosures.exists(id)
					? scalarFunctionType(arguments, result) : wasmFunctionType(arguments, result);
			default: throw new InternalError('Not a Wasm GC closure type: $type');
		};

	public function valueType(type:IrType):WasmValueType {
		return switch type {
			case Void:
				throw new InternalError("Void has no Wasm GC value type");
			// A native callback is the host's function-table index, like a raw pointer an i32 whose null is 0.
			case I32, EnumTag(_), Bool, RawPtr: I32;
			case Abstract(sym) if (sym == compiler.ir.IrTypeTools.NATIVE_CALLBACK): I32;
			case I64: I64;
			case F32: F32;
			case F64: F64;
			case TypeRef: I32;
			case Obj(nameSym): var name = nameSym.name();
				Ref(nullableType(objectType(name)));
			case Enum(nameSym): var name = nameSym.name();
				Ref(nullableType(enumType(name)));
			case Array(element): Ref(nullableType(arrayType(element)));
			case Iterator(element): Ref(nullableType(iteratorType(element)));
			case Function(_, _): Ref(nullableType(closureTypeIndex));
			case Bytes: Ref(nullableType(bytesTypeIndex));
			case ManagedBytes: Ref(nullableType(managedBytesTypeIndex));
			// Native pointer values wrap a raw host pointer with explicit ownership state.
			case Abstract(sym) if (sym == compiler.ir.IrTypeTools.NATIVE_POINTER)
				: Ref(nullableType(nativePointerTypeIndex));
			// Abstracts and virtual interfaces retain Haxe's existing dispatch metadata and begin as opaque anyrefs; an interface or
			// structure value is its object, held as any value is.
			case Dyn, SharedRef, Nullable(_), Abstract(_), Virtual(_), Structure(_): Ref({nullable: true, heap: Any});
			// An integer storage type's value is held in its compute type; only array storage keeps its width.
			case I8, U8, I16, U16, U32: I32;
			case U64: I64;
		};
	}

	/**
	 * Whether `element` shares the universal `(array (mut anyref))` backing storage. Primitives keep packed/unboxed
	 * arrays; all reference elements (including `ManagedBytes`) share `anyref` storage while keeping their exact
	 * runtime element type id on the wrapper struct.
	 */
	public function usesSharedAnyStorage(element:IrType):Bool {
		return switch element {
			case Array(_): true;
			default:
				switch valueType(compiler.ir.IrTypeTools.valueType(element)) {
					case Ref(_): true;
					default: false;
				}
		};
	}

	/** Narrows a value loaded from shared `anyref` array storage back to `element`'s Wasm reference type, when needed. */
	public function arrayElementCast(element:IrType):Array<WasmInstruction> {
		if (!usesSharedAnyStorage(element))
			return [];
		return switch valueType(compiler.ir.IrTypeTools.valueType(element)) {
			case Ref(reference):
				switch reference.heap {
					case Any: [];
					default: [RefCast(reference)];
				}
			default: [];
		};
	}

	/** Reads an element of an array that keeps `element`: a packed one sign- or zero-extended as its type says. */
	public function arrayElementGet(element:IrType):WasmInstruction
		return switch element {
			case I8, I16: ArrayGetSigned(arrayStorageType(element));
			case U8, U16: ArrayGetUnsigned(arrayStorageType(element));
			default: ArrayGet(arrayStorageType(element));
		};

	/** How an array's storage keeps `element`: an 8- or 16-bit integer packed, read back signed or unsigned. */
	public function arrayElementStorage(element:IrType):WasmStorageType {
		if (usesSharedAnyStorage(element))
			return Value(Ref({nullable: true, heap: Any}));
		return switch element {
			case I8, U8: I8;
			case I16, U16: I16;
			default: Value(valueType(compiler.ir.IrTypeTools.valueType(element)));
		};
	}

	public function boxedPrimitiveType(type:IrType):Int {
		switch type {
			case I32, Bool, RawPtr, I64, F64, TypeRef,
				I8, U8, I16, U16, U32, U64, F32:
			case Abstract(sym) if (sym == compiler.ir.IrTypeTools.NATIVE_CALLBACK):
			default:
				throw new InternalError('No Wasm GC primitive box exists for $type');
		}
		return requireIntIndex(boxedPrimitiveTypeIndices, IrTypeIds.id(type), 'Missing Wasm GC box type "$type"');
	}

	static function needsCanonicalization(type:IrType):Bool {
		return switch type {
			case SharedRef | Nullable(_) | Structure(_): true;
			case Array(element) | Iterator(element): needsCanonicalization(element);
			case Function(arguments, result):
				if (needsCanonicalization(result))
					return true;
				for (arg in arguments)
					if (needsCanonicalization(arg))
						return true;
				false;
			default: false;
		};
	}

	static function canonicalType(type:IrType):IrType {
		if (!needsCanonicalization(type))
			return type;
		return switch type {
			case SharedRef | Nullable(_) | Structure(_): Dyn;
			case Array(element): Array(canonicalType(element));
			case Iterator(element): Iterator(canonicalType(element));
			case Function(arguments, result):
				Function([for (arg in arguments) canonicalType(arg)], canonicalType(result));
			default: type;
		};
	}

	static inline function canonicalTypeId(type:IrType):Int
		return IrTypeIds.id(canonicalType(type));

	public static function typeKey(type:IrType):String {
		return switch type {
			case Void: "v";
			case I32: "i";
			case I64: "l";
			case Bool: "b";
			case F32: "f";
			case F64: "d";
			case I8: "c";
			case U8: "C";
			case I16: "s";
			case U16: "S";
			case U32: "u";
			case U64: "U";
			case RawPtr: "p";
			case Bytes: "B";
			case ManagedBytes: "M";
			// A structure is any object, held as a dynamic value is: arrays and signatures of structures share Dyn's types, so a
			// Dynamic retyped to a structure (or an array of one shape to another's) keeps a storage its reader accepts.
			case Dyn, SharedRef, Nullable(_), Structure(_): "D";
			case TypeRef: "T";
			case Array(element): "A" + segment(typeKey(element));
			case Enum(nameSym): var name = nameSym.name();
				"E" + segment(name);
			case EnumTag(nameSym): var name = nameSym.name();
				"e" + segment(name);
			case Obj(nameSym): var name = nameSym.name();
				"O" + segment(name);
			case Abstract(nameSym): var name = nameSym.name();
				"H" + segment(name);
			case Virtual(nameSym): var name = nameSym.name();
				"V" + segment(name);
			case Iterator(element): "R" + segment(typeKey(element));
			case Function(arguments, result):
				"F"
					+ arguments.length
					+ ":"
					+ [for (argument in arguments) segment(typeKey(argument))].join("") + segment(typeKey(result));
		};
	}

	function indexDeclarations():Void {
		for (object in program.objects) {
			var id = SymbolTable.intern(object.name);
			if (objectDeclarations.exists(id))
				throw new InternalError('Duplicate Wasm GC object declaration "${object.name}"');
			objectDeclarations.set(id, object);
		}
		for (enumDecl in program.enums) {
			var id = SymbolTable.intern(enumDecl.name);
			if (enumDeclarations.exists(id))
				throw new InternalError('Duplicate Wasm GC enum declaration "${enumDecl.name}"');
			var caseNames = new SymbolMap<Bool>();
			for (constructor in enumDecl.cases) {
				var caseId = SymbolTable.intern(constructor.name);
				if (caseNames.exists(caseId))
					throw new InternalError('Duplicate constructor "${constructor.name}" in Wasm GC enum "${enumDecl.name}"');
				caseNames.set(caseId, true);
			}
			enumDeclarations.set(id, enumDecl);
		}
	}

	function orderActiveDeclarations():Void {
		var states = new SymbolMap<Int>();
		if (filterNamedTypes) {
			for (object in program.objects)
				if (liveObjects.exists(SymbolTable.intern(object.name)))
					visitObject(object, states);
			for (enumDecl in program.enums)
				if (liveEnums.exists(SymbolTable.intern(enumDecl.name)))
					activeEnums.push(enumDecl);
		} else {
			for (object in program.objects)
				visitObject(object, states);
			for (enumDecl in program.enums)
				activeEnums.push(enumDecl);
		}
	}

	function objectImplementsInterface(objectName:String, interfaceName:String):Bool {
		var id = SymbolTable.known(objectName);
		var object = id.isNone() ? null : objectDeclarations.get(id);
		if (object == null)
			return false;
		for (implemented in object.interfaces)
			if (interfaceExtends(implemented, interfaceName))
				return true;
		return object.base != null && objectImplementsInterface(object.base, interfaceName);
	}

	function interfaceExtends(actual:String, expected:String):Bool
		return IrProgramIndex.of(program).interfaceExtends(actual, expected);

	function visitObject(object:IrObject, states:SymbolMap<Int>):Void {
		var objId = SymbolTable.intern(object.name),
			state = states.get(objId);
		if (state == 2)
			return;
		if (state == 1)
			throw new InternalError('Cyclic Wasm GC object inheritance at "${object.name}"');
		states.set(objId, 1);
		if (object.base != null) {
			var baseId = SymbolTable.known(object.base);
			var base = baseId.isNone() ? null : objectDeclarations.get(baseId);
			if (base == null)
				throw new InternalError('Unknown Wasm GC base object "${object.base}" for "${object.name}"');
			visitObject(base, states);
		}
		states.set(objId, 2);
		orderedObjects.push(object);
	}

	function markLiveObject(name:String):Void {
		var id = SymbolTable.intern(name);
		if (liveObjects.exists(id) || !objectDeclarations.exists(id))
			return;
		liveObjects.set(id, true);
		pendingObjects.push(name);
	}

	function markLiveEnum(name:String):Void {
		var id = SymbolTable.intern(name);
		if (liveEnums.exists(id) || !enumDeclarations.exists(id))
			return;
		liveEnums.set(id, true);
		pendingEnums.push(name);
	}

	function drainLiveDeclarations():Void {
		while (pendingObjects.length > 0 || pendingEnums.length > 0) {
			while (pendingObjects.length > 0) {
				var name = pendingObjects.pop();
				if (name == null) continue;
				var object = objectDeclarations.get(SymbolTable.intern(name));
				if (object == null) continue;
				if (object.base != null)
					markLiveObject(object.base);
				for (field in object.fields)
					collectType(IrTypeTools.valueType(field.type));
			}
			while (pendingEnums.length > 0) {
				var name = pendingEnums.pop();
				if (name == null) continue;
				var enumDecl = enumDeclarations.get(SymbolTable.intern(name));
				if (enumDecl == null) continue;
				for (constructor in enumDecl.cases)
					for (parameter in constructor.params)
						collectType(parameter);
			}
		}
	}

	function collectProgramTypes():Void {
		if (!filterNamedTypes) {
			for (object in program.objects)
				for (field in object.fields)
					collectType(IrTypeTools.valueType(field.type));
			for (enumDecl in program.enums)
				for (constructor in enumDecl.cases)
					for (parameter in constructor.params)
						collectType(parameter);
			for (interfaceDecl in program.interfaces)
				for (method in interfaceDecl.methods) {
					for (argument in method.arguments)
						collectType(argument);
					collectType(method.result);
				}
		}
		var globalFilter = filterNamedTypes ? usedGlobals : null,
			nativeFilter = filterNamedTypes ? usedNatives : null,
			cNativeFilter = filterNamedTypes ? usedCNatives : null,
			functionFilter = filterNamedTypes ? reachableFunctions : null;
		for (field in program.staticFields)
			if (globalFilter == null || globalFilter.exists(SymbolTable.intern(field.name)))
				collectType(IrTypeTools.valueType(field.type));
		for (native in program.natives)
			if (nativeFilter == null || nativeFilter.exists(native.name)) {
				for (argument in native.arguments)
					collectType(argument);
				collectType(native.result);
			}
		for (native in program.cNatives)
			if (cNativeFilter == null || cNativeFilter.exists(SymbolTable.intern(native.name))) {
				for (argument in native.arguments)
					collectType(argument);
				collectType(native.result);
			}
		for (fn in program.functions)
			if (functionFilter == null || functionFilter.exists(fn.symbol.symbolId()))
				collectFunction(fn);
		if (filterNamedTypes)
			drainLiveDeclarations();
	}

	inline function collectTypeId(typeId:Int):Void {
		if (!seenRawTypes.exists(typeId)) {
			seenRawTypes.set(typeId, true);
			collectType(IrTypeIds.type(typeId));
		}
	}

	/** Collects the types `fn` mentions, in the order the type plan numbers them: signature, bindings, then rows. */
	function collectFunction(fn:IrFunction):Void {
		var body = fn.encodedBody();
		for (index in 0...body.argumentCount())
			collectTypeId(body.valueTypeId(body.argument(index)));
		collectTypeId(body.result);
		for (binding in 0...body.bindingCount())
			collectTypeId(body.valueTypeId(body.bindingValue(binding)));
		for (row in body.rows()) {
			var output = body.output(row);
			if (output.exists())
				collectTypeId(body.valueTypeId(output));
			for (index in 0...body.operandCount(row))
				collectTypeId(body.valueTypeId(body.operand(row, index)));
			var op = body.opcode(row);
			if (op == IrOpcode.TypeValue)
				collectTypeId(body.aux(row));
			if (filterNamedTypes && (op == IrOpcode.TypeDescriptor || op == IrOpcode.NewObject))
				markLiveObject(body.symbol(row).name);
		}
	}

	function collectType(type:IrType):Void {
		if ((switch (type) {
			case Void: false;
			default: true;
		})) {
			var key = canonicalTypeId(type);
			if (!seenValueTypes.exists(key)) {
				seenValueTypes.set(key, true);
				collectedValueTypes.push(type);
			}
		}
		switch type {
			case Obj(nameSym), Structure(nameSym): var name = nameSym.name();
				if (filterNamedTypes) markLiveObject(name);
			case Enum(nameSym), EnumTag(nameSym): var name = nameSym.name();
				if (filterNamedTypes) markLiveEnum(name);
			case Nullable(inner):
				collectType(inner);
			case Array(element):
				recordArrayElement(element);
				collectType(element);
			case Iterator(element):
				recordIteratorElement(element);
				recordArrayElement(element);
				collectType(element);
			case Function(arguments, result):
				for (argument in arguments)
					collectType(argument);
				collectType(result);
			default:
		}
	}

	function validateCollectedValueTypes():Void {
		for (type in collectedValueTypes)
			valueType(type);
	}

	function recordArrayElement(element:IrType):Void {
		var key = canonicalTypeId(element);
		if (!seenArrayElements.exists(key)) {
			seenArrayElements.set(key, true);
			arrayElements.push(element);
		}
	}

	function recordIteratorElement(element:IrType):Void {
		var key = canonicalTypeId(element);
		if (!seenIteratorElements.exists(key)) {
			seenIteratorElements.set(key, true);
			iteratorElements.push(element);
		}
	}

	function reserveNamedTypes():Void {
		if (orderedObjects.length > 0)
			objectRootTypeIndex = reserveType();
		for (object in orderedObjects)
			objectTypeIndices.set(SymbolTable.intern(object.name), reserveType());
		if (activeEnums.length > 0) enumRootTypeIndex = reserveType();
		for (index in 0...activeEnums.length) {
			var enumDecl = activeEnums[index],
				enumIdValue = SymbolTable.intern(enumDecl.name);
			enumIds.set(enumIdValue, index);
			enumTypeIndices.set(enumIdValue, reserveType());
			var constructorTypes:Array<Int> = [];
			for (_ in enumDecl.cases)
				constructorTypes.push(reserveType());
			enumConstructorTypeIndices.set(enumIdValue, constructorTypes);
		}
		for (object in orderedObjects) {
			var objId = SymbolTable.intern(object.name);
			var inherited:Array<IrObjectField>;
			if (object.base == null) {
				inherited = [];
			} else {
				var baseFields = flattenedObjectFields.get(SymbolTable.known(object.base));
				if (baseFields == null)
					throw new InternalError('Missing flattened fields for base "${object.base}"');
				inherited = baseFields.copy();
			}
			inherited = inherited.concat(object.fields);
			flattenedObjectFields.set(objId, inherited);
			var physical = inlineValueFields ? values.fields(inherited) : inherited;
			physicalObjectFields.set(objId, physical);
			var fieldIndices = new SymbolMap<Int>();
			for (index in 0...physical.length) {
				var fieldId = SymbolTable.intern(physical[index].name);
				if (!fieldIndices.exists(fieldId))
					fieldIndices.set(fieldId, index + OBJECT_HEADER_FIELDS);
			}
			objectFieldIndices.set(objId, fieldIndices);
		}
	}

	function usesStaticData():Bool {
		if (knownUsesStaticData != null)
			return knownUsesStaticData;
		for (fn in program.functions) {
			var body = fn.encodedBody();
			for (row in body.rows())
				if (body.opcode(row) == IrOpcode.StaticDataAddress)
					return true;
		}
		return false;
	}

	function reserveRuntimeTypes():Void {
		if (usesStaticData()
			|| WasmReflectionTable.tableSize(program, runtimeTypeIds, usedNatives, reachableFunctions) > 0
			|| runtimeTypeIds.classHashes.length > 0)
			staticDataTypeIndex = reserveType();
		byteArrayTypeIndex = reserveType();
		bytesTypeIndex = reserveType();
		managedBytesTypeIndex = reserveType();
		nativePointerTypeIndex = reserveType();
		closureTypeIndex = reserveType();
		boxedPrimitiveTypeIndices.set(IrTypeIds.id(I32), reserveType());
		boxedPrimitiveTypeIndices.set(IrTypeIds.id(RawPtr), reserveType());
		boxedPrimitiveTypeIndices.set(IrTypeIds.id(Abstract(compiler.ir.IrTypeTools.NATIVE_CALLBACK)), reserveType());
		boxedPrimitiveTypeIndices.set(IrTypeIds.id(Bool), reserveType());
		boxedPrimitiveTypeIndices.set(IrTypeIds.id(I64), reserveType());
		boxedPrimitiveTypeIndices.set(IrTypeIds.id(F64), reserveType());
		boxedPrimitiveTypeIndices.set(IrTypeIds.id(TypeRef), reserveType());
		for (width in WasmNumberBoxes.WIDTHS)
			boxedPrimitiveTypeIndices.set(IrTypeIds.id(width), reserveType());
		for (native in program.natives)
			if (RuntimeType.walkOperation(native.symbol) != null) {
				walkDropsTypeIndex = reserveType();
				walkRecordTypeIndex = reserveType();
				break;
			}
	}

	function reserveGenericTypes():Void {
		var wrapperTypeIndex = arrayElements.length == 0 ? -1 : reserveType();
		arrayWrapperTypeIndex = wrapperTypeIndex;
		// Each element type has an iterator type of its own: a type test or a checked cast tells an iterator's element type
		// by it, as the iterator carries nothing else that names it.
		for (element in iteratorElements)
			iteratorTypeIndices.set(canonicalTypeId(element), reserveType());
		var storageByKey:Map<String, Int> = [];
		var wrapperByStorage:Map<Int, Int> = [];
		for (element in arrayElements) {
			var key = canonicalTypeId(element),
				storageKey = arrayElementStorageKey(element, wrapperTypeIndex),
				storageTypeIndex = storageByKey.get(storageKey);
			if (storageTypeIndex == null) {
				storageTypeIndex = reserveType();
				storageByKey.set(storageKey, storageTypeIndex);
			}
			var typedWrapper = wrapperByStorage.get(storageTypeIndex);
			if (typedWrapper == null) {
				typedWrapper = reserveType();
				wrapperByStorage.set(storageTypeIndex, typedWrapper);
			}
			if (usesSharedAnyStorage(element))
				arrayAnyWrapperTypeIndex = typedWrapper;
			arrayTypes.set(key, {storageTypeIndex: storageTypeIndex, wrapperTypeIndex: typedWrapper});
		}
		var needsValueArrays = false;
		for (native in program.natives) if (native.symbol == "__value_array_alloc") needsValueArrays = true;
		// A program with no array has no value array either, though its natives may still declare the allocation.
		if (needsValueArrays && wrapperTypeIndex >= 0) {
			valueArrayWrapperTypeIndex = reserveType();
			valueArrayI32LaneTypeIndex = reserveType();
			valueArrayI64LaneTypeIndex = reserveType();
			valueArrayReferenceLaneTypeIndex = reserveType();
			valueArrayForwardLaneTypeIndex = reserveType();
		}
	}

	function arrayElementStorageKey(element:IrType, wrapperTypeIndex:Int):String {
		if (usesSharedAnyStorage(element))
			return "ref_null_any";
		return switch element {
			case I8, U8: "i8";
			case I16, U16: "i16";
			default:
				var vt = valueType(compiler.ir.IrTypeTools.valueType(element));
				switch vt {
					case Ref(r): (r.nullable ? "ref_null_" : "ref_") + ValueText.of(r.heap);
					default: ValueText.of(vt);
				}
		};
	}

	/** The constructor tag and `(enumId << 1) | isNullary` metadata word (`ENUM_HEADER_FIELDS`). */
	static function enumHeaderFields():Array<WasmFieldType>
		return [{type: Value(I32), mutable: false}, {type: Value(I32), mutable: false}];

	/** The class id and the identity hash, which every class struct starts with (`OBJECT_HEADER_FIELDS`). */
	static function objectHeaderFields():Array<WasmFieldType>
		return [{type: Value(I32), mutable: true}, {type: Value(I32), mutable: true}];

	function defineNamedTypes():Void {
		for (object in orderedObjects) {
			var objId = SymbolTable.known(object.name),
				fields = objId.isNone() ? null : physicalObjectFields.get(objId);
			if (fields == null)
				throw new InternalError('Missing flattened fields for Wasm GC object "${object.name}"');
			var baseIndex = object.base == null ? null : objectTypeIndices.get(SymbolTable.known(object.base)),
				supertypes:Array<Int> = [baseIndex == null ? objectRootTypeIndex : baseIndex],
				wasmFields = objectHeaderFields();
			if (usesBytePayload(object.name))
				wasmFields = wasmFields.concat([
					{type: Value(Ref({nullable: true, heap: Type(byteArrayTypeIndex)})), mutable: true},
					{type: Value(I32), mutable: true}
				]);
			else
				for (field in fields)
					wasmFields.push({type: Value(valueType(field.type)), mutable: true});
			setType(objectType(object.name), false, supertypes, Struct(wasmFields));
		}
		if (objectRootTypeIndex >= 0)
			setType(objectRootTypeIndex, false, [], Struct(objectHeaderFields()));
		if (enumRootTypeIndex >= 0)
			setType(enumRootTypeIndex, false, [], Struct(enumHeaderFields()));
		for (enumDecl in activeEnums) {
			var base = enumType(enumDecl.name),
				baseFields = enumHeaderFields();
			setType(base, false, [enumRootTypeIndex], Struct(baseFields));
			var constructorTypes = enumConstructorTypeIndices.get(SymbolTable.known(enumDecl.name));
			if (constructorTypes == null)
				throw new InternalError('Missing Wasm GC enum constructor types for "${enumDecl.name}"');
			for (index in 0...enumDecl.cases.length) {
				var fields = baseFields.copy();
				for (parameter in enumDecl.cases[index].params)
					fields.push({type: Value(valueType(parameter)), mutable: false});
				setType(constructorTypes[index], true, [base], Struct(fields));
			}
		}
	}

	function defineRuntimeTypes():Void {
		if (staticDataTypeIndex >= 0)
			setType(staticDataTypeIndex, true, [], Array({type: Value(I32), mutable: false}));
		setType(byteArrayTypeIndex, true, [], Array({type: I8, mutable: true}));
		// A string: its bytes, their offset and length.
		setType(bytesTypeIndex, true, [], Struct([
			{type: Value(Ref({nullable: false, heap: Type(byteArrayTypeIndex)})), mutable: true},
			{type: Value(I32), mutable: true},
			{type: Value(I32), mutable: true}
		]));
		setType(managedBytesTypeIndex, true, [], Struct([
			{type: Value(Ref({nullable: false, heap: Type(byteArrayTypeIndex)})), mutable: true},
			{type: Value(I32), mutable: true},
			{type: Value(I32), mutable: true},
			{type: Value(Ref({nullable: true, heap: Any})), mutable: true}
		]));
		setType(nativePointerTypeIndex, true, [], Struct([{type: Value(I32), mutable: true}, // Raw host pointer value.
			{
				type: Value(I32),
				mutable: true
			}, // Release import function index, or -1 for borrowed pointers.
			{
				type: Value(I32),
				mutable: true
			} // Closed state.
		]));
		// Table slot (low bit set for a static target), receiver, and the signature it was created with.
		setType(closureTypeIndex, true, [], Struct([
			{type: Value(I32), mutable: true},
			{type: Value(Ref({nullable: true, heap: Any})), mutable: true},
			{type: Value(I32), mutable: false}
		]));
		var boxedEntries:Array<{irType:IrType, type:WasmValueType, finalType:Bool}> = [
			{irType: I32, type: I32, finalType: false},
			{irType: RawPtr, type: I32, finalType: true},
			{irType: Abstract(compiler.ir.IrTypeTools.NATIVE_CALLBACK), type: I32, finalType: true},
			{irType: Bool, type: I32, finalType: true},
			{irType: I64, type: I64, finalType: false},
			{irType: F64, type: F64, finalType: false},
			{irType: TypeRef, type: I32, finalType: true}
		];
		// The Int, Int64 and Float boxes are open: a sized number's box is a subtype of its family's (WasmNumberBoxes), so
		// a reader of the family reads it, and a type test tells the width.
		for (entry in boxedEntries)
			setType(requireIntIndex(boxedPrimitiveTypeIndices, IrTypeIds.id(entry.irType),
				'Missing boxed primitive type "${entry.irType}"'),
				entry.finalType, [],
				Struct([{
					type: Value(entry.type),
					mutable: false
				}]));
		for (width in WasmNumberBoxes.WIDTHS) {
			var family = WasmNumberBoxes.family(width);
			if (family == null)
				throw new InternalError('Missing Wasm number box family for $width');
			setType(boxedPrimitiveType(width), true, [boxedPrimitiveType(family)], Struct([{type: Value(switch family {
				case I64: I64;
				case F64: F64;
				default: I32;
			}),
				mutable: false}]));
		}
	}

	function defineGenericTypes():Void {
		var definedStorage:Map<Int, Bool> = [];
		var definedWrapper:Map<Int, Bool> = [];
		for (element in arrayElements) {
			var plan = arrayPlan(element);
			if (!definedStorage.exists(plan.storageTypeIndex)) {
				definedStorage.set(plan.storageTypeIndex, true);
				setType(plan.storageTypeIndex, true, [], Array({type: arrayElementStorage(element), mutable: true}));
			}
		}
		if (arrayElements.length != 0) {
			var base:Array<WasmFieldType> = [
				{type: Value(I32), mutable: true},
				{type: Value(I32), mutable: true}
			];
			setType(arrayWrapperTypeIndex, false, [], Struct(base));
			for (element in arrayElements) {
				var plan = arrayPlan(element);
				if (!definedWrapper.exists(plan.wrapperTypeIndex)) {
					definedWrapper.set(plan.wrapperTypeIndex, true);
					var fields:Array<WasmFieldType> = base.concat([
						{type: Value(Ref({nullable: false, heap: Type(plan.storageTypeIndex)})), mutable: true}
					]);
					if (hasArrayForwardField(element))
						fields.push({
							type: Value(Ref({nullable: true, heap: Type(arrayWrapperTypeIndex)})),
							mutable: true
						});
					setType(plan.wrapperTypeIndex, true, [arrayWrapperTypeIndex], Struct(fields));
				}
			}
			if (valueArrayWrapperTypeIndex >= 0) {
				// The inherited data field holds the scalar lane, or the reference lane when there are no scalar words.
				// The extra lane is nullable so a one-lane value does not allocate a second backing array.
				var valueBase:Array<WasmFieldType> = base.concat([
					{type: Value(Ref({nullable: false, heap: WasmHeapType.Array})), mutable: true}
				]);
				setType(valueArrayWrapperTypeIndex, true, [arrayWrapperTypeIndex], Struct(valueBase.concat([
					{
						type: Value(Ref({nullable: true, heap: WasmHeapType.Array})),
						mutable: true
					},
					{
						type: Value(I32),
						mutable: false
					}, {
						type: Value(I32),
						mutable: false
					},
					{
						type: Value(I32),
						mutable: false
					}, {
						type: Value(I32),
						mutable: false
					},
					{
						type: Value(Ref({nullable: true, heap: Type(closureTypeIndex)})),
						mutable: true
					},
					{
						type: Value(Ref({nullable: true, heap: Type(closureTypeIndex)})),
						mutable: true
					},
					{
						type: Value(Ref({nullable: true, heap: Type(closureTypeIndex)})),
						mutable: true
					},
					{
						type: Value(I32),
						mutable: true
					},
					{
						type: Value(Ref({nullable: true, heap: Type(arrayWrapperTypeIndex)})),
						mutable: true
					}
				])));
				setType(valueArrayI32LaneTypeIndex, true, [], Array({type: Value(I32), mutable: true}));
				setType(valueArrayI64LaneTypeIndex, true, [], Array({type: Value(I64), mutable: true}));
				setType(valueArrayReferenceLaneTypeIndex, true, [], Array({
					type: Value(Ref({nullable: true, heap: Any})),
					mutable: true
				}));
				// An ordinary dynamic header can forward to a lane descriptor without changing its identity.
				setType(valueArrayForwardLaneTypeIndex, true, [], Array({
					type: Value(Ref({nullable: true, heap: Type(valueArrayWrapperTypeIndex)})),
					mutable: true
				}));
			}
		}
		for (element in iteratorElements) {
			var arrayIndex = arrayType(element),
				iteratorIndex = iteratorType(element);
			// Haxe arrays are nullable references, so iterators preserve that in their source field.
			setType(iteratorIndex, true, [], Struct([
				{type: Value(Ref({nullable: true, heap: Type(arrayIndex)})), mutable: true},
				{type: Value(I32), mutable: true}
			]));
		}
	}

	function defineWalkRecordTypes():Void {
		if (walkRecordTypeIndex < 0)
			return;
		setType(walkDropsTypeIndex, true, [], Array({type: Value(I32), mutable: true}));
		setType(walkRecordTypeIndex, true, [], Struct([
			{type: Value(Ref({nullable: true, heap: Type(walkRecordTypeIndex)})), mutable: true},
			{type: Value(Ref({nullable: true, heap: Type(walkDropsTypeIndex)})), mutable: true}
		]));
	}

	function defineFunctionTypes():Void {
		for (key in plannedFunctionTypes.keys()) {
			var fnType = plannedFunctionTypes.get(key);
			if (fnType == null)
				throw new InternalError('Missing Wasm GC function type "${key.name()}"');
			setType(requireSymbolIndex(functionTypeIndices, key, 'Missing Wasm GC function type "${key.name()}"'),
				true, [], Func(fnType));
		}
	}

	function arrayPlan(element:IrType):WasmGcArrayTypePlan {
		var key = canonicalTypeId(element), plan = arrayTypes.get(key);
		if (plan == null)
			throw new InternalError('Array element type $element was not present when the Wasm GC type plan was built');
		return plan;
	}

	function reserveType():Int {
		var index = subtypes.length;
		subtypes.push({finalType: true, supertypes: [], composite: Struct([])});
		return index;
	}

	function setType(index:Int, finalType:Bool, supertypes:Array<Int>, composite:WasmCompositeType):Void {
		subtypes[index] = {finalType: finalType, supertypes: supertypes, composite: composite};
	}

	static function nullableType(index:Int):WasmRefType
		return {nullable: true, heap: Type(index)};

	static function requireSymbolIndex(values:SymbolMap<Int>, key:SymbolId, message:String):Int {
		var index = key.isNone() ? null : values.get(key);
		if (index == null)
			throw new InternalError(message);
		return index;
	}

	static function requireIntIndex(values:Map<Int, Int>, key:Int, message:String):Int {
		var index = values.get(key);
		if (index == null)
			throw new InternalError(message);
		return index;
	}

	static function segment(value:String):String
		return value.byteLength() + ":" + value;

	static function irFunctionSignatureKey(arguments:Array<IrType>, result:IrType):String
		return arguments.length + ":" + [for (argument in arguments) segment(typeKey(argument))].join("")
			+ segment(typeKey(result));

	static function wasmFunctionTypeKey(type:WasmFunctionType):String
		return type.parameters.length
			+ ":"
			+ [for (parameter in type.parameters) segment(wasmValueTypeKey(parameter))].join("")
			+ ">"
			+ type.results.length
			+ ":"
			+ [for (result in type.results) segment(wasmValueTypeKey(result))].join("");

	static function wasmValueTypeKey(type:WasmValueType):String {
		return switch type {
			case I32: "i";
			case I64: "l";
			case F32: "f";
			case F64: "d";
			case Ref(ref): (ref.nullable ? "?" : "!") + wasmHeapTypeKey(ref.heap);
		};
	}

	static function wasmHeapTypeKey(type:WasmHeapType):String {
		return switch type {
			case Any: "a";
			case Eq: "e";
			case I31: "j";
			case Struct: "s";
			case Array: "r";
			case Func: "f";
			case Extern: "x";
			case None: "n";
			case NoExtern: "o";
			case NoFunc: "q";
			case Exn: "z";
			case NoExn: "w";
			case Type(index): "t" + index;
		};
	}
}

private typedef WasmGcFunctionSignature = {
	final arguments:Array<IrType>;
	final result:IrType;
}
