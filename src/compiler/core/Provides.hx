package compiler.core;

/** What a generated function does for a type, as its generator states it when it creates the function. */
enum abstract ProviderOperation(String) to String {
	var Equals = "equals";
	var ReflectEquals = "reflect-equals";
	var ReflectParameters = "reflect-parameters";
	var ReflectCreate = "reflect-create";
	var ReflectConstruct = "reflect-construct";
	var ReflectConstructEmpty = "reflect-construct-empty";
	var Hash = "hash";
	var Compare = "compare";
	var CustomMethod = "custom-method";
	var Wire = "wire";
	var Json = "json";
	// The JSON schema of a type (`JsonSchemaGenerator`); detailed by the type's key, for its role names no subject (`namesSubject`).
	var JsonSchema = "json-schema";
	// The `typeInfo` descriptor of a type (`TypeInfoGenerator`); detailed by its helper's key, as its role names no subject.
	var TypeInfo = "type-info";
	var MapKeyCompare = "map-key-compare";
	var BoxDynamic = "box-dynamic";
	var ViewDynamic = "view-dynamic";
	var DynamicTest = "dynamic-test";
	var DynamicUnbox = "dynamic-unbox";
	var EnumTagBox = "enum-tag-box";
	var EnumTagUnbox = "enum-tag-unbox";
	var DynamicDispatch = "dynamic-dispatch";
	var KeyPath = "keypath";
	/** A key path literal's function or one of its accessors: shared by every use of the path, whichever module. */
	var KeyPathLiteral = "keypath-literal";
	/** The constructor of an enum's adapter to an interface: shared by every conversion of the enum to it, whichever module. */
	var EnumInterfaceAdapter = "enum-interface-adapter";
	var TypedDispatchEntry = "typed-dispatch-entry";
	var InterfaceCall = "interface-call";
	var ClassCall = "class-call";
	var InlineEnumHelper = "inline-enum-helper";
	var InterfaceBox = "interface-box";
	var InterfaceUnbox = "interface-unbox";
	var InterfaceCast = "interface-cast";
	var InterfaceTypeTest = "interface-type-test";
	var ClassTypeTest = "class-type-test";
	// Shared helpers take a Dynamic value and a runtime type, so their subject is Dyn.
	var ClassRangeTest = "class-range-test";
	var NullableCastCheck = "nullable-cast-check";
	var OptionalCopy = "optional-copy";
	var OptionalBox = "optional-box";
	var OptionalUnbox = "optional-unbox";
	var OptionalFieldHelper = "optional-field-helper";
	var NullableScalarHelper = "nullable-scalar-helper";
	var CheckedCast = "checked-cast";
	// A value array's element boundaries (`IrValueArrayElements`), each on `Array<element>` and the element's storage.
	var ValueArrayGet = "value-array-get";
	var ValueArraySet = "value-array-set";
	var ValueArrayPush = "value-array-push";
	var ValueArrayInsert = "value-array-insert";
	var ValueArrayUnshift = "value-array-unshift";
	var ValueArrayPop = "value-array-pop";
	var ValueArrayShift = "value-array-shift";
	var ValueArrayIteratorNext = "value-array-iterator-next";
	// The same boundaries of an array of optional value objects, taking and giving the element's components wrapper
	// (`IrValueArrayOptionalComponents`).
	var ValueArrayOptionalGet = "value-array-optional-get";
	var ValueArrayOptionalSet = "value-array-optional-set";
	var ValueArrayOptionalPush = "value-array-optional-push";
	var ValueArrayOptionalInsert = "value-array-optional-insert";
	var ValueArrayOptionalUnshift = "value-array-optional-unshift";
	var ValueArrayOptionalPop = "value-array-optional-pop";
	var ValueArrayOptionalShift = "value-array-optional-shift";
	// A projection of an element read or written whole (`IrValueArrayPlaceMethods`); detailed, as there is one per projection.
	var ValueArrayPlaceRead = "value-array-place-read";
	var ValueArrayPlaceWrite = "value-array-place-write";
	var ValueArraySlot = "value-array-slot";
	// A value method specialized for a receiver in an array (`IrValueArrayPlaceMethods`); detailed, as there is one per method and path.
	var ValueArrayMethod = "value-array-method";
	// A value array's constructors (`IrValueArrayFactory`) and the Dynamic bridge the runtime calls (`IrValueArrayBridge`).
	var ValueArrayAllocate = "value-array-allocate";
	var ValueArrayRetype = "value-array-retype";
	var ValueArrayBridgeRead = "value-array-bridge-read";
	var ValueArrayBridgeWrite = "value-array-bridge-write";
	var ValueArrayBridgeAccepts = "value-array-bridge-accepts";
	var GenericErased = "generic-erased";
	var StructureAccess = "structure-access";
	var GenericTypeTest = "generic-type-test";
	var MethodReference = "method-reference";
	var OverrideBridge = "override-bridge";
	var StaticInitializer = "static-initializer";
	var ReceiverCheck = "receiver-check";
	var RawEnum = "raw-enum";
	var Flags = "flags";
	var StructureString = "structure-string";
	var EnumText = "enum-text";
}

/** Operations on the names of provider operations (kept out of the enum abstract: the compiler's own front end reads these sources). */
class ProviderOperations {
	/**
	 * Whether the helpers of this operation are generated on demand from a request in one module and called from others, so a module
	 * that is no longer reachable still holds helpers that reachable code calls (`ProgramUnits`).
	 */
	public static function sharedAcrossModules(operation:String):Bool {
		var colon = operation.find(":"),
			base = colon == null ? operation : operation.slice(operation.startIndex(), colon);
		return base == ProviderOperation.Equals
			|| base == ProviderOperation.ReflectEquals
			|| base == ProviderOperation.ReflectParameters
			|| base == ProviderOperation.ReflectCreate
			|| base == ProviderOperation.ReflectConstruct
			|| base == ProviderOperation.ReflectConstructEmpty
			|| base == ProviderOperation.CustomMethod
			|| base == ProviderOperation.Hash
			|| base == ProviderOperation.EnumText
			|| base == ProviderOperation.Compare
			|| base == ProviderOperation.Wire
			|| base == ProviderOperation.Json
			|| base == ProviderOperation.JsonSchema
			|| base == ProviderOperation.TypeInfo
			|| base == ProviderOperation.RawEnum
			|| base == ProviderOperation.Flags
			|| base == ProviderOperation.KeyPathLiteral
			|| base == ProviderOperation.EnumInterfaceAdapter;
	}

	/**
	 * Whether the role of a helper of this operation names the type the helper is for. A JSON schema's and a type descriptor's do
	 * not: the program may make no value of the type, and a subject is lowered to an IR type. Only the helper's origin names it.
	 */
	public static function namesSubject(operation:String):Bool
		return !StringTools.startsWith(operation, ProviderOperation.JsonSchema + ":")
			&& !StringTools.startsWith(operation, ProviderOperation.TypeInfo + ":");

	/** An operation with a further word that tells apart the helpers of one family for a type: `custom-method:hash`, `wire:value-encode`. */
	public static inline function detailed(base:String, detail:String):ProviderOperation
		return cast(base + ":" + detail);
}

/**
 * Whether a function is a helper that serves an operation on a type, and which: the view of `IrFunction.kind` that the provider table
 * (`IrProviders`) reads. `K` is how the type is named; on a function it is the IR type (`IrType`).
 */
enum Provides<K> {
	/** Not a helper for a type: a user function, a lambda, a clone of another function, an adapter, a marker. */
	None;

	Serves(type:K, operation:ProviderOperation);
}
