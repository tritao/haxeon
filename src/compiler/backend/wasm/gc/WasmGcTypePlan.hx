package compiler.backend.wasm.gc;

import compiler.backend.wasm.WasmValueLayout;
import compiler.core.InternalError;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrProgramIndex;
import compiler.ir.model.IrTypeIdentity;
import compiler.ir.model.IrTypeIds;
import compiler.ir.model.IrTypeTools;

import compiler.ir.model.Ir.IrEnum;
import compiler.ir.model.Ir.IrObject;
import compiler.ir.model.Ir.IrObjectField;
import compiler.ir.model.Ir.IrProgram;
import compiler.ir.model.Ir.IrType;
import compiler.ir.model.IrFunction;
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

typedef WasmGcArrayTypePlan = {
	final wrapperTypeIndex:Int;
	final storageTypeIndex:Int;
}

typedef WasmGcMapTypePlan = {
	final wrapperTypeIndex:Int;
	final keyType:IrType;
	final valueType:IrType;
}

/**
	Plans nominal GC types for an IR program independently from Linear32 byte offsets.
	The planned types are emitted as one recursive group so mutually referring Haxe types
	can use stable indices before function lowering begins.
**/
class WasmGcTypePlan {
	public final program:IrProgram;
	public final runtimeTypeIds:compiler.backend.wasm.WasmTypeIdPlan;
	public final scalarSignatures:Map<String, WasmScalarSignature>;
	public final scalarClosures:Map<String, Bool>;
	public final scalarVirtuals:Map<String, WasmScalarVirtual>;
	/** Recursive scalar leaves for value locals, signatures and inline holder fields. */
	public final values:WasmValueLayout;
	public final typeGroups:Array<WasmTypeGroup>;
	public final objectTypeIndices:Map<String, Int> = [];
	public final objectFieldIndices:Map<String, Map<String, Int>> = [];
	public final enumTypeIndices:Map<String, Int> = [];
	/** Boxed enum kind, independent of the concrete declaration and payload. */
	public var enumRootTypeIndex(default, null):Int = -1;
	public final enumConstructorTypeIndices:Map<String, Array<Int>> = [];
	public final arrayTypes:Map<String, WasmGcArrayTypePlan> = [];
	public final mapTypes:Map<String, WasmGcMapTypePlan> = [];
	public final iteratorTypeIndices:Map<String, Int> = [];
	public final functionTypeIndices:Map<String, Int> = [];
	public final boxedPrimitiveTypeIndices:Map<String, Int> = [];
	final leafValueObjects:Map<String, Bool> = [];

	final implementorCache:Map<String, Array<Int>> = [];
	final closureSignatureIds:Map<String, Int> = [];
	var nextClosureSignatureId:Int = 0;

	/** Closure cast targets distinguish source types even when their Wasm signatures coincide. */
	public function closureSignatureId(type:IrType):Int {
		var key = IrTypeIdentity.text(type), existing = closureSignatureIds.get(key);
		if (existing != null)
			return existing;
		var result = nextClosureSignatureId++;
		closureSignatureIds.set(key, result);
		return result;
	}

	public var byteArrayTypeIndex(default, null):Int = -1;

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

	/** The `i32` array behind every map's hash index: a slot holds an entry position plus one, and zero means empty. */
	public var mapIndexTypeIndex(default, null):Int = -1;

	/** The walk record of loops over maps (`WasmGcMaps.recordMove`): the successor record and the dropped positions. */
	public var mapWalkTypeIndex(default, null):Int = -1;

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

	final objectDeclarations:Map<String, IrObject> = [];
	/** Records still used as views into a containing byte payload. */
	final bytePayloadObjects:Map<String, Bool> = [];
	final enumDeclarations:Map<String, IrEnum> = [];
	final orderedObjects:Array<IrObject> = [];
	final flattenedObjectFields:Map<String, Array<IrObjectField>> = [];
	final physicalObjectFields:Map<String, Array<IrObjectField>> = [];
	public final inlineValueFields:Bool;
	final arrayElements:Array<IrType> = [];
	final iteratorElements:Array<IrType> = [];
	final collectedValueTypes:Array<IrType> = [];
	final functionSignatures:Array<WasmGcFunctionSignature> = [];
	final seenArrayElements:Map<String, Bool> = [];
	final seenIteratorElements:Map<String, Bool> = [];
	final seenValueTypes:Map<String, Bool> = [];
	final seenFunctionSignatures:Map<String, Bool> = [];
	final subtypes:Array<WasmSubtype> = [];
	final plannedFunctionTypes:Map<String, WasmFunctionType> = [];

	public function new(program:IrProgram, inlineValueFields = false,
			?scalarSignatures:Map<String, WasmScalarSignature>,
			?scalarClosures:Map<String, Bool>, ?scalarVirtuals:Map<String, WasmScalarVirtual>) {
		this.program = program;
		this.runtimeTypeIds = compiler.backend.wasm.WasmTypeIdPlan.forProgram(program);
		this.scalarSignatures = scalarSignatures == null ? [] : scalarSignatures;
		this.scalarClosures = scalarClosures == null ? [] : scalarClosures;
		this.scalarVirtuals = scalarVirtuals == null ? [] : scalarVirtuals;
		this.inlineValueFields = inlineValueFields;
		for (object in program.objects) if (object.isValue) leafValueObjects.set(object.name, true);
		for (object in program.objects) if (object.base != null) leafValueObjects.remove(object.base);
		values = new WasmValueLayout(program);
		indexDeclarations();
		planBytePayloads();
		collectProgramTypes();
		reserveNamedTypes();
		reserveRuntimeTypes();
		reserveGenericTypes();
		validateCollectedValueTypes();
		reserveFunctionTypes();
		defineNamedTypes();
		defineRuntimeTypes();
		defineGenericTypes();
		defineMapTypes();
		defineFunctionTypes();
		typeGroups = [RecGroup(subtypes.copy())];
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
		return requireIndex(objectTypeIndices, name, 'Unknown Wasm GC object type "$name"');

	public function isLeafValueObject(name:String):Bool return leafValueObjects.exists(name);

	public function usesBytePayload(name:String):Bool
		return bytePayloadObjects.exists(name);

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
			if (bytePayloadObjects.exists(name)) continue;
			bytePayloadObjects.set(name, true);
			var object = objectDeclarations.get(name);
			if (object == null) throw new InternalError('Missing Wasm GC record "$name"');
			for (field in object.fields) if (field.nativeLayout != null && field.nativeLayout.inlineRecord)
				switch IrTypeTools.valueType(field.type) {
				case Obj(child): pending.push(child);
				default: throw new InternalError('Invalid inline record ${field.name}');
			}
		}
	}

	public function objectFieldIndex(objectName:String, fieldName:String):Int {
		var fields = objectFieldIndices.get(objectName);
		if (fields == null || !fields.exists(fieldName))
			throw new InternalError('Unknown field "$objectName.$fieldName" in Wasm GC type plan');
		return fields.get(fieldName);
	}

	public function objectField(objectName:String, fieldName:String):IrObjectField {
		var fields = physicalObjectFields.get(objectName);
		if (fields != null)
			for (field in fields)
				if (field.name == fieldName)
					return field;
		throw new InternalError('Unknown field "$objectName.$fieldName" in Wasm GC type plan');
	}

	public function physicalFields(objectName:String):Array<IrObjectField> {
		var fields = physicalObjectFields.get(objectName);
		if (fields == null) throw new InternalError('Unknown Wasm GC object "$objectName"');
		return fields;
	}

	public function hasPhysicalField(objectName:String, fieldName:String):Bool {
		var fields = objectFieldIndices.get(objectName);
		return fields != null && fields.exists(fieldName);
	}

	/** Returns class type indices that can satisfy a Haxe virtual interface cast. */
	/** Classes implementing an interface, cached: every interface type test over Dynamic values asks for them. */
	public function interfaceImplementors(interfaceName:String):Array<Int> {
		var cached = implementorCache.get(interfaceName);
		if (cached != null)
			return cached;
		var result:Array<Int> = [];
		for (object in orderedObjects)
			if (objectImplementsInterface(object.name, interfaceName))
				result.push(objectType(object.name));
		implementorCache.set(interfaceName, result);
		return result;
	}

	public function enumType(name:String):Int
		return requireIndex(enumTypeIndices, name, 'Unknown Wasm GC enum type "$name"');

	public function enumConstructorType(name:String, constructor:Int):Int {
		var constructors = enumConstructorTypeIndices.get(name);
		if (constructors == null || constructor < 0 || constructor >= constructors.length)
			throw new InternalError('Unknown constructor $constructor in Wasm GC enum "$name"');
		return constructors[constructor];
	}

	/** Enum constructors inherit the shared tag at field zero; payload fields start at one. */
	public function enumFieldIndex(name:String, constructor:Int, field:Int):Int {
		var declaration = enumDeclarations.get(name);
		if (declaration == null || constructor < 0 || constructor >= declaration.cases.length)
			throw new InternalError('Unknown constructor $constructor in Wasm GC enum "$name"');
		if (field < 0 || field >= declaration.cases[constructor].params.length)
			throw new InternalError('Unknown field $field in Wasm GC enum constructor $constructor of "$name"');
		return field + 1;
	}

	/** Every Haxe array shares one wrapper, so `Array<T>` and `Array<Dynamic>` views alias one object. */
	public function arrayType(element:IrType):Int
		return arrayPlan(element).wrapperTypeIndex;

	public function arrayStorageType(element:IrType):Int
		return arrayPlan(element).storageTypeIndex;

	public function mapType(name:String):Int
		return requireMapPlan(name).wrapperTypeIndex;

	public function mapPlan(name:String):WasmGcMapTypePlan
		return requireMapPlan(name);

	/** Element types with planned array storage, in first-use order. */
	public function arrayElementTypes():Array<IrType>
		return arrayElements.copy();

	/** Reference to element-typed storage; the wrapper's data field holds it as an abstract `arrayref`. */
	public function arrayStorageReference(element:IrType):WasmRefType
		return {nullable: false, heap: Type(arrayStorageType(element))};

	public static inline function arrayLengthFieldIndex():Int
		return 0;

	public static inline function arrayDataFieldIndex():Int
		return 1;

	/** Runtime type id of the storage element type, the counterpart of HashLink's `varray.at`. */
	public static inline function arrayElementTypeFieldIndex():Int
		return 2;

	public function iteratorType(element:IrType):Int
		return requireIndex(iteratorTypeIndices, typeKey(element), 'Unknown Wasm GC iterator type');

	public static inline function iteratorArrayFieldIndex():Int
		return 0;

	public static inline function iteratorPositionFieldIndex():Int
		return 1;

	public function functionTypeIndex(arguments:Array<IrType>, result:IrType):Int {
		var type = wasmFunctionType(arguments, result),
			key = wasmFunctionTypeKey(type);
		return requireIndex(functionTypeIndices, key, "Wasm GC function signature was not reserved by the type plan");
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
			case Function(arguments, result): scalarClosures.exists(IrTypeIdentity.text(type))
				? scalarFunctionType(arguments, result) : wasmFunctionType(arguments, result);
			default: throw new InternalError('Not a Wasm GC closure type: $type');
		};

	public function valueType(type:IrType):WasmValueType {
		return switch type {
			case Void:
				throw new InternalError("Void has no Wasm GC value type");
			// A native callback is the host's function-table index, like a raw pointer an i32 whose null is 0.
			case I32, EnumTag(_), Bool, RawPtr, Abstract("native_callback"): I32;
			case I64: I64;
			case F32: F32;
			case F64: F64;
			case TypeRef: I32;
			case Obj(name): Ref(nullableType(objectType(name)));
			case Enum(name): Ref(nullableType(enumType(name)));
			case Array(element): Ref(nullableType(arrayType(element)));
			case Iterator(element): Ref(nullableType(iteratorType(element)));
			case Function(_, _): Ref(nullableType(closureTypeIndex));
			case Bytes: Ref(nullableType(bytesTypeIndex));
			case ManagedBytes: Ref(nullableType(managedBytesTypeIndex));
			// Native pointer values wrap a raw host pointer with explicit ownership state.
			case Abstract("native_pointer"): Ref(nullableType(nativePointerTypeIndex));
			case Abstract(name) if (mapTypes.exists(name)): Ref(nullableType(mapType(name)));
			// Abstracts and virtual interfaces retain Haxe's existing dispatch metadata and begin as opaque anyrefs; an interface or
			// structure value is its object, held as any value is.
			case Dyn, SharedRef, Nullable(_), Abstract(_), Virtual(_), Structure(_): Ref({nullable: true, heap: Any});
			// An integer storage type's value is held in its compute type; only array storage keeps its width.
			case I8, U8, I16, U16, U32: I32;
			case U64: I64;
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
	public function arrayElementStorage(element:IrType):WasmStorageType
		return switch element {
			case I8, U8: I8;
			case I16, U16: I16;
			default: Value(valueType(compiler.ir.model.IrTypeTools.valueType(element)));
		};

	public function boxedPrimitiveType(type:IrType):Int {
		var key = switch type {
			case I32: "i32";
			case Bool: "bool";
			case RawPtr: "raw-ptr";
			case Abstract("native_callback"): "native-callback";
			case I64: "i64";
			case F64: "f64";
			case TypeRef: "type-ref";
			case I8 | U8 | I16 | U16 | U32 | U64 | F32: widthBoxKey(type);
			default: throw new InternalError('No Wasm GC primitive box exists for $type');
		};
		return requireIndex(boxedPrimitiveTypeIndices, key, 'Missing Wasm GC box type "$key"');
	}

	static function widthBoxKey(width:IrType):String
		return 'box-' + typeKey(width);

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
			case Enum(name): "E" + segment(name);
			case EnumTag(name): "e" + segment(name);
			case Obj(name): "O" + segment(name);
			case Abstract(name): "H" + segment(name);
			case Virtual(name): "V" + segment(name);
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
			if (objectDeclarations.exists(object.name))
				throw new InternalError('Duplicate Wasm GC object declaration "${object.name}"');
			objectDeclarations.set(object.name, object);
		}
		for (enumDecl in program.enums) {
			if (enumDeclarations.exists(enumDecl.name))
				throw new InternalError('Duplicate Wasm GC enum declaration "${enumDecl.name}"');
			var caseNames:Map<String, Bool> = [];
			for (constructor in enumDecl.cases) {
				if (caseNames.exists(constructor.name))
					throw new InternalError('Duplicate constructor "${constructor.name}" in Wasm GC enum "${enumDecl.name}"');
				caseNames.set(constructor.name, true);
			}
			enumDeclarations.set(enumDecl.name, enumDecl);
		}
		var states:Map<String, Int> = [];
		for (object in program.objects)
			visitObject(object, states);
	}

	function objectImplementsInterface(objectName:String, interfaceName:String):Bool {
		var object = objectDeclarations.get(objectName);
		if (object == null)
			return false;
		for (implemented in object.interfaces)
			if (interfaceExtends(implemented, interfaceName))
				return true;
		return object.base != null && objectImplementsInterface(object.base, interfaceName);
	}

	function interfaceExtends(actual:String, expected:String):Bool
		return IrProgramIndex.of(program).interfaceExtends(actual, expected);

	function visitObject(object:IrObject, states:Map<String, Int>):Void {
		var state = states.get(object.name);
		if (state == 2)
			return;
		if (state == 1)
			throw new InternalError('Cyclic Wasm GC object inheritance at "${object.name}"');
		states.set(object.name, 1);
		if (object.base != null) {
			var base = objectDeclarations.get(object.base);
			if (base == null)
				throw new InternalError('Unknown Wasm GC base object "${object.base}" for "${object.name}"');
			visitObject(base, states);
		}
		states.set(object.name, 2);
		orderedObjects.push(object);
	}

	function collectProgramTypes():Void {
		for (object in program.objects)
			for (field in object.fields)
				collectType(IrTypeTools.valueType(field.type));
		for (enumDecl in program.enums)
			for (constructor in enumDecl.cases)
				for (parameter in constructor.params)
					collectType(parameter);
		for (interfaceDecl in program.interfaces)
			for (method in interfaceDecl.methods) {
				addFunctionSignature(method.arguments, method.result);
				for (argument in method.arguments)
					collectType(argument);
				collectType(method.result);
			}
		for (field in program.staticFields)
			collectType(IrTypeTools.valueType(field.type));
		for (native in program.natives) {
			addFunctionSignature(native.arguments, native.result);
			for (argument in native.arguments)
				collectType(argument);
			collectType(native.result);
		}
		for (native in program.cNatives) {
			addFunctionSignature(native.arguments, native.result);
			for (argument in native.arguments)
				collectType(argument);
			collectType(native.result);
		}
		for (fn in program.functions)
			collectFunction(fn);
	}

	/** Collects the types `fn` mentions, in the order the type plan numbers them: signature, bindings, then rows. */
	function collectFunction(fn:IrFunction):Void {
		var body = fn.encodedBody(),
			result = IrTypeIds.type(body.result),
			arguments = [for (index in 0...body.argumentCount()) body.valueType(body.argument(index))];
		addFunctionSignature(arguments, result);
		for (argument in arguments)
			collectType(argument);
		collectType(result);
		for (binding in 0...body.bindingCount())
			collectType(body.valueType(body.bindingValue(binding)));
		for (row in body.rows()) {
			var output = body.output(row);
			if (output.exists())
				collectType(body.valueType(output));
			for (index in 0...body.operandCount(row))
				collectType(body.valueType(body.operand(row, index)));
			if (body.opcode(row) == IrOpcode.TypeValue)
				collectType(body.typeOperand(row));
		}
	}

	function collectType(type:IrType):Void {
		if ((switch (type) {
			case Void: false;
			default: true;
		})) {
			var key = typeKey(type);
			if (!seenValueTypes.exists(key)) {
				seenValueTypes.set(key, true);
				collectedValueTypes.push(type);
			}
		}
		switch type {
			case Array(element):
				recordArrayElement(element);
				collectType(element);
			case Iterator(element):
				recordIteratorElement(element);
				recordArrayElement(element);
				collectType(element);
			case Function(arguments, result):
				addFunctionSignature(arguments, result);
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
		var key = typeKey(element);
		if (!seenArrayElements.exists(key)) {
			seenArrayElements.set(key, true);
			arrayElements.push(element);
		}
	}

	function recordIteratorElement(element:IrType):Void {
		var key = typeKey(element);
		if (!seenIteratorElements.exists(key)) {
			seenIteratorElements.set(key, true);
			iteratorElements.push(element);
		}
	}

	function addFunctionSignature(arguments:Array<IrType>, result:IrType):Void {
		var key = irFunctionSignatureKey(arguments, result);
		if (!seenFunctionSignatures.exists(key)) {
			seenFunctionSignatures.set(key, true);
			functionSignatures.push({arguments: arguments.copy(), result: result});
		}
	}

	function reserveNamedTypes():Void {
		if (orderedObjects.length > 0)
			objectRootTypeIndex = reserveType();
		for (object in orderedObjects)
			objectTypeIndices.set(object.name, reserveType());
		if (program.enums.length > 0) enumRootTypeIndex = reserveType();
		for (enumDecl in program.enums) {
			enumTypeIndices.set(enumDecl.name, reserveType());
			var constructorTypes:Array<Int> = [];
			for (_ in enumDecl.cases)
				constructorTypes.push(reserveType());
			enumConstructorTypeIndices.set(enumDecl.name, constructorTypes);
		}
		for (object in orderedObjects) {
			var inherited:Array<IrObjectField> = object.base == null
				? [] : flattenedObjectFields.get(object.base).copy();
			inherited = inherited.concat(object.fields);
			flattenedObjectFields.set(object.name, inherited);
			var physical = inlineValueFields ? values.fields(inherited) : inherited;
			physicalObjectFields.set(object.name, physical);
			var fieldIndices:Map<String, Int> = [];
			for (index in 0...physical.length)
				if (!fieldIndices.exists(physical[index].name))
					fieldIndices.set(physical[index].name, index + OBJECT_HEADER_FIELDS);
			objectFieldIndices.set(object.name, fieldIndices);
		}
	}

	function usesStaticData():Bool {
		for (fn in program.functions) {
			var body = fn.encodedBody();
			for (row in body.rows())
				if (body.opcode(row) == IrOpcode.StaticDataAddress)
					return true;
		}
		return false;
	}

	function reserveRuntimeTypes():Void {
		if (usesStaticData() || WasmReflectionTable.declares(program) || runtimeTypeIds.classHashes.length > 0)
			staticDataTypeIndex = reserveType();
		byteArrayTypeIndex = reserveType();
		bytesTypeIndex = reserveType();
		managedBytesTypeIndex = reserveType();
		nativePointerTypeIndex = reserveType();
		closureTypeIndex = reserveType();
		boxedPrimitiveTypeIndices.set("i32", reserveType());
		boxedPrimitiveTypeIndices.set("raw-ptr", reserveType());
		boxedPrimitiveTypeIndices.set("native-callback", reserveType());
		boxedPrimitiveTypeIndices.set("bool", reserveType());
		boxedPrimitiveTypeIndices.set("i64", reserveType());
		boxedPrimitiveTypeIndices.set("f64", reserveType());
		boxedPrimitiveTypeIndices.set("type-ref", reserveType());
		for (width in WasmNumberBoxes.WIDTHS)
			boxedPrimitiveTypeIndices.set(widthBoxKey(width), reserveType());
		var mapNames:Map<String, Bool> = [];
		var walks = false;
		for (native in program.natives) {
			var mapName = mapNameFromNative(native.name);
			if (mapName != null)
				mapNames.set(mapName, true);
			if (RuntimeType.walkOperation(native.symbol) != null)
				walks = true;
		}
		var orderedMapNames = [for (name in mapNames.keys()) name];
		orderedMapNames.sort(Reflect.compare);
		if (orderedMapNames.length > 0 || walks) {
			mapIndexTypeIndex = reserveType();
			mapWalkTypeIndex = reserveType();
		}
		for (mapName in orderedMapNames)
			mapTypes.set(mapName, {
				wrapperTypeIndex: reserveType(),
				keyType: mapName.indexOf("map_string_") == 0 ? Bytes : I32,
				valueType: mapValueIrType(mapName)
			});
	}

	function reserveGenericTypes():Void {
		var wrapperTypeIndex = arrayElements.length == 0 ? -1 : reserveType();
		for (element in arrayElements) {
			var key = typeKey(element);
			arrayTypes.set(key, {storageTypeIndex: reserveType(), wrapperTypeIndex: wrapperTypeIndex});
		}
		var needsValueArrays = false;
		for (native in program.natives) if (native.symbol == "__value_array_alloc") needsValueArrays = true;
		if (needsValueArrays) {
			if (wrapperTypeIndex < 0) throw new InternalError("Inline value arrays require an array wrapper type");
			valueArrayWrapperTypeIndex = reserveType();
			valueArrayI32LaneTypeIndex = reserveType();
			valueArrayI64LaneTypeIndex = reserveType();
			valueArrayReferenceLaneTypeIndex = reserveType();
			valueArrayForwardLaneTypeIndex = reserveType();
		}
		for (element in iteratorElements)
			iteratorTypeIndices.set(typeKey(element), reserveType());
	}

	function reserveFunctionTypes():Void {
		for (signature in functionSignatures) {
			var type = wasmFunctionType(signature.arguments, signature.result),
				key = wasmFunctionTypeKey(type);
			if (!functionTypeIndices.exists(key)) {
				functionTypeIndices.set(key, reserveType());
				plannedFunctionTypes.set(key, type);
			}
		}
	}

	/** The class id and the identity hash, which every class struct starts with (`OBJECT_HEADER_FIELDS`). */
	static function objectHeaderFields():Array<WasmFieldType>
		return [{type: Value(I32), mutable: true}, {type: Value(I32), mutable: true}];

	function defineNamedTypes():Void {
		for (object in orderedObjects) {
			var fields = physicalObjectFields.get(object.name);
			if (fields == null)
				throw new InternalError('Missing flattened fields for Wasm GC object "${object.name}"');
			var baseIndex = object.base == null ? null : objectTypeIndices.get(object.base),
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
			setType(enumRootTypeIndex, false, [], Struct([{type: Value(I32), mutable: false}]));
		for (enumDecl in program.enums) {
			var base = enumType(enumDecl.name),
				baseFields:Array<WasmFieldType> = [{type: Value(I32), mutable: false}];
			setType(base, false, [enumRootTypeIndex], Struct(baseFields));
			var constructorTypes = enumConstructorTypeIndices.get(enumDecl.name);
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
		// A string: its bytes, their offset and length, and its count of UTF-16 units, cached by the integer methods
		// (WasmUtf16Strings), negative until counted.
		setType(bytesTypeIndex, true, [], Struct([
			{type: Value(Ref({nullable: false, heap: Type(byteArrayTypeIndex)})), mutable: true},
			{type: Value(I32), mutable: true},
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
		var boxedEntries:Array<{key:String, type:WasmValueType}> = [
			{key: "i32", type: I32},
			{key: "raw-ptr", type: I32},
			{key: "native-callback", type: I32},
			{key: "bool", type: I32},
			{key: "i64", type: I64},
			{key: "f64", type: F64},
			{key: "type-ref", type: I32}
		];
		// The Int, Int64 and Float boxes are open: a sized number's box is a subtype of its family's (WasmNumberBoxes), so
		// a reader of the family reads it, and a type test tells the width.
		for (entry in boxedEntries)
			setType(requireIndex(boxedPrimitiveTypeIndices, entry.key, 'Missing boxed primitive type "${entry.key}"'),
				entry.key != "i32" && entry.key != "i64" && entry.key != "f64", [],
				Struct([{
					type: Value(entry.type),
					mutable: false
				}]));
		for (width in WasmNumberBoxes.WIDTHS) {
			var family = WasmNumberBoxes.family(width);
			setType(boxedPrimitiveType(width), true, [boxedPrimitiveType(family)], Struct([{type: Value(switch family {
				case I64: I64;
				case F64: F64;
				default: I32;
			}),
				mutable: false}]));
		}
	}

	function defineGenericTypes():Void {
		for (element in arrayElements) {
			var plan = arrayPlan(element);
			setType(plan.storageTypeIndex, true, [], Array({type: arrayElementStorage(element), mutable: true}));
		}
		if (arrayElements.length != 0) {
			var wrapper = arrayPlan(arrayElements[0]).wrapperTypeIndex,
				base:Array<WasmFieldType> = [
					{type: Value(I32), mutable: true},
					{type: Value(Ref({nullable: false, heap: WasmHeapType.Array})), mutable: true},
					{type: Value(I32), mutable: true}
				];
			setType(wrapper, valueArrayWrapperTypeIndex < 0, [], Struct(base));
			if (valueArrayWrapperTypeIndex >= 0) {
				// The inherited data field holds the scalar lane, or the reference lane when there are no scalar words.
				// The extra lane is nullable so a one-lane value does not allocate a second backing array.
				setType(valueArrayWrapperTypeIndex, true, [wrapper], Struct(base.concat([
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
						type: Value(Ref({nullable: true, heap: Type(wrapper)})),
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

	function defineMapTypes():Void {
		if (mapIndexTypeIndex >= 0) {
			setType(mapIndexTypeIndex, true, [], Array({type: Value(I32), mutable: true}));
			setType(mapWalkTypeIndex, true, [], Struct([
				{type: Value(Ref({nullable: true, heap: Type(mapWalkTypeIndex)})), mutable: true},
				{type: Value(Ref({nullable: true, heap: Type(mapIndexTypeIndex)})), mutable: true}
			]));
		}
		for (mapName in mapTypes.keys()) {
			var map = mapTypes.get(mapName);
			setType(map.wrapperTypeIndex, true, [], Struct([
				{type: Value(I32), mutable: true},
				{type: Value(I32), mutable: true},
				{type: Value(Ref({nullable: false, heap: Type(arrayType(map.keyType))})), mutable: true},
				{type: Value(Ref({nullable: false, heap: Type(arrayType(map.valueType))})), mutable: true},
				{type: Value(Ref({nullable: false, heap: Type(mapIndexTypeIndex)})), mutable: true},
				{type: Value(I32), mutable: true},
				{type: Value(Ref({nullable: false, heap: Type(mapIndexTypeIndex)})), mutable: true},
				{type: Value(Ref({nullable: true, heap: Type(mapWalkTypeIndex)})), mutable: true}
			]));
		}
	}

	function defineFunctionTypes():Void {
		for (key in plannedFunctionTypes.keys())
			setType(requireIndex(functionTypeIndices, key, 'Missing Wasm GC function type "$key"'), true, [],
				Func(plannedFunctionTypes.get(key)));
	}

	function arrayPlan(element:IrType):WasmGcArrayTypePlan {
		var key = typeKey(element), plan = arrayTypes.get(key);
		if (plan == null)
			throw new InternalError('Array element type $element was not present when the Wasm GC type plan was built');
		return plan;
	}

	function requireMapPlan(name:String):WasmGcMapTypePlan {
		var plan = mapTypes.get(name);
		if (plan == null)
			throw new InternalError('Unknown Wasm GC map type "$name"');
		return plan;
	}

	static function mapNameFromNative(name:String):Null<String> {
		if (!StringTools.startsWith(name, "__map_"))
			return null;
		var separator = name.lastIndexOf("_");
		return separator <= 6 || separator == name.length - 1 ? null : name.substring(2, separator);
	}

	static function mapValueIrType(mapName:String):IrType {
		return if (StringTools.endsWith(mapName,
			"_i32")) I32 else if (StringTools.endsWith(mapName,
			"_i64")) I64 else if (StringTools.endsWith(mapName,
			"_bool")) Bool else if (StringTools.endsWith(mapName,
			"_f64")) F64 else if (StringTools.endsWith(mapName,
			"_bytes")) Bytes else if (StringTools.endsWith(mapName, "_ref")) Dyn
			else throw new InternalError('Unknown Wasm GC map value type "$mapName"');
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

	static function requireIndex(values:Map<String, Int>, key:String, message:String):Int {
		if (!values.exists(key))
			throw new InternalError(message);
		return values.get(key);
	}

	static function segment(value:String):String
		return value.length + ":" + value;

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
