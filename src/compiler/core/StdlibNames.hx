package compiler.core;

import compiler.core.ByteText;

/**
 * The standard-library declarations the compiler knows by name: the types it checks for, the modules it loads, and the
 * functions it calls or recognizes. The compiler names them only through this table, so moving a declaration changes one
 * line here (ADR 0007). Each name is the declaration's path as the compiler sees it: a module's secondary type is
 * `package.Type`, as `haxe.EnumValueTools` for `haxe.EnumTools.EnumValueTools`.
 *
 * Types the compiler builds in (`Int`, `String`, `Array`, `Map`, `Iterator`, `Type`, ...) are not here: they have no
 * declaration in the standard library to move. Nor is the Haxe source the FFI binding generator writes, which names the
 * standard library as any source does.
 */
class StdlibNames {
	// The prelude's declarations (ADR 0007, section 2): the interfaces a type conforms to, and the types the compiler checks for.

	public static inline final EQUATABLE = "std.Equatable";
	public static inline final HASHABLE = "std.Hashable";
	public static inline final COMPARABLE = "std.Comparable";
	public static inline final NUMERIC = "std.Numeric";
	public static inline final SIGNED = "std.Signed";
	public static inline final INTEGER = "std.Integer";
	public static inline final FLOATING = "std.Floating";
	/** Objects with identity (ADR 0013): every class conforms without declaring it. */
	public static inline final REFERENCE = "std.Reference";
	/** A value of some enum: every enum conforms without declaring it, as a bound only (`haxe.EnumValueTools`). */
	public static inline final ENUM_VALUE = "std.EnumValue";
	public static inline final DIFFABLE = "std.Diffable";
	public static inline final DISPOSABLE = "std.Disposable";
	/** The interface an observable class implements, whose generated field access calls the reactive runtime. */
	public static inline final OBSERVABLE = "std.Observable";
	public static inline final MUST_USE = "std.MustUse";
	public static inline final FLAGS = "std.Flags";
	public static inline final ANY = "std.Any";
	public static inline final RESULT = "std.Result";

	/** A class and an enum as values (docs/design/TYPE_VALUES.md): abstracts over the runtime's type descriptor. */
	public static inline final CLASS = "std.Class";
	public static inline final ENUM = "std.Enum";
	public static inline final TYPE_VALUE = "std.TypeValue";

	/** The class a regular expression literal constructs. */
	public static inline final EREG = "EReg";

	public static inline final STD = "Std";

	/**
	 * Haxe's `Type` functions that make objects and enum values, intrinsics: on a class or enum named where they are called they
	 * are written out (`TypeReflection`, `EnumCreation`), and on one held as a value they call `runtime.ClassOf`'s or
	 * `runtime.EnumOf`'s function of the same name. Having no body, they reach nothing of it from a call on a named one.
	 */
	public static inline final TYPE_CREATE_INSTANCE = "Type.createInstance";

	public static inline final TYPE_CREATE_EMPTY_INSTANCE = "Type.createEmptyInstance";
	public static inline final TYPE_CREATE_ENUM = "Type.createEnum";
	public static inline final TYPE_CREATE_ENUM_INDEX = "Type.createEnumIndex";
	public static inline final TYPE_ALL_ENUMS = "Type.allEnums";

	public static inline final STD_INT = "Std.int";
	public static inline final STD_IS_OF_TYPE = "Std.isOfType";
	public static inline final STD_IS_EXACT_TYPE = "Std.isExactType";
	public static inline final STD_DOWNCAST = "Std.downcast";

	public static inline final REFLECT = "Reflect";
	public static inline final REFLECT_COMPARE = "Reflect.compare";

	public static inline final MATH = "std.Math";
	public static inline final MATH_CEIL = "std.Math.ceil";
	public static inline final MATH_FLOOR = "std.Math.floor";

	public static inline final STRING_TOOLS = "StringTools";

	// std.Int64

	public static inline final INT64 = "std.Int64";
	public static inline final INT64_MAKE = "std.Int64.make";
	public static inline final INT64_OF_INT = "std.Int64.ofInt";
	public static inline final INT64_FROM_FLOAT = "std.Int64.fromFloat";
	public static inline final INT64_HIGH = "std.Int64.int64High";
	public static inline final INT64_LOW = "std.Int64.int64Low";
	public static inline final INT64_ADD = "std.Int64.add";
	public static inline final INT64_SUB = "std.Int64.sub";
	public static inline final INT64_MUL = "std.Int64.mul";
	public static inline final INT64_DIV = "std.Int64.div";
	public static inline final INT64_MOD = "std.Int64.mod";
	public static inline final INT64_NEG = "std.Int64.neg";
	public static inline final INT64_AND = "std.Int64.and";
	public static inline final INT64_OR = "std.Int64.or";
	public static inline final INT64_XOR = "std.Int64.xor";
	public static inline final INT64_SHL = "std.Int64.shl";
	public static inline final INT64_SHR = "std.Int64.shr";
	public static inline final INT64_USHR = "std.Int64.ushr";
	public static inline final INT64_COMPARE = "std.Int64.compare";

	/** The module declaring `std.bytes.Bytes`, whose methods the platform implements (`haxe.io.Bytes` names it too). */
	public static inline final BYTES = "std.bytes.Bytes";

	/** The buffer whose writes end the views of it (`BorrowedViewFlow`). */
	public static inline final BYTES_BUFFER = "std.bytes.BytesBuffer";

	public static inline final BYTES_ALLOC = "std.bytes.Bytes.alloc";
	public static inline final BYTES_SUB = "std.bytes.BytesBounds.sub";
	public static inline final BYTES_GET = "std.bytes.BytesBounds.get";
	public static inline final BYTES_GET_INT32 = "std.bytes.BytesBounds.getInt32";
	public static inline final BYTES_GET_FLOAT = "std.bytes.BytesBounds.getFloat";
	public static inline final BYTES_GET_DOUBLE = "std.bytes.BytesBounds.getDouble";
	public static inline final BYTES_SET_INT32 = "std.bytes.BytesBounds.setInt32";
	public static inline final BYTES_SET_FLOAT = "std.bytes.BytesBounds.setFloat";
	public static inline final BYTES_SET_DOUBLE = "std.bytes.BytesBounds.setDouble";
	public static inline final BYTES_COMPARE = "std.bytes.BytesBounds.compare";
	public static inline final BYTES_GET_STRING = "std.bytes.BytesBounds.getString";

	/** The function that throws for a position or range outside the bytes. */
	public static inline final BYTES_OUTSIDE_BOUNDS = "std.bytes.BytesBounds.outsideBounds";

	public static inline final BYTES_FILL = "std.bytes.BytesAccess.fill";
	public static inline final BYTES_GET_UINT16 = "std.bytes.BytesAccess.getUInt16";
	public static inline final BYTES_SET_UINT16 = "std.bytes.BytesAccess.setUInt16";
	public static inline final BYTES_GET_INT64 = "std.bytes.BytesAccess.getInt64";
	public static inline final BYTES_SET_INT64 = "std.bytes.BytesAccess.setInt64";
	public static inline final BYTES_VIEW = "std.bytes.BytesAccess.view";
	/** The borrowed view of bytes that `bytes.view()` gives. */
	public static inline final BYTES_VIEW_TYPE = "std.bytes.BytesView";
	/** The runtime's `__bytes_held`, as views declare it: the memory of a `Bytes` while it reaches an end, else null. */
	public static inline final BYTES_HELD = "std.bytes.BytesView.nativeHeld";

	public static inline final BYTES_TO_HEX = "std.bytes.BytesHex.toHex";
	public static inline final ENCODING = "std.bytes.Encoding";
	public static inline final JSON = "haxe.Json";
	public static inline final FILE = "sys.io.File";
	public static inline final REST = "std.Rest";

	/** The class whose statics turn a thrown value into what a catch clause tests (`TypedCatchSubject`). */
	public static inline final EXCEPTION = "std.Exception";

	/** `Exception.caught(value)`: the thrown exception, or a `ValueException` wrapping any other value. */
	public static inline final EXCEPTION_CAUGHT = "std.Exception.caught";

	/** `Exception.caughtValue(value)`: what `caught(value).unwrap()` gives, without wrapping a value that is no exception. */
	public static inline final EXCEPTION_CAUGHT_VALUE = "std.Exception.caughtValue";

	/** What a catch of `Exception` sees of a thrown value that is no exception. */
	public static inline final VALUE_EXCEPTION = "std.ValueException";

	/** What a failed runtime check throws (ADR 0033), and what it found. */
	public static inline final RUNTIME_ERROR = "std.RuntimeError";

	public static inline final RUNTIME_ERROR_KIND = "std.RuntimeErrorKind";

	/** `RuntimeError.raise(kind, message)`: every runtime's way to throw a failed check. */
	public static inline final RUNTIME_ERROR_RAISE = "std.RuntimeError.raise";

	/** `RuntimeError.install()`: HashLink's runtime throws through `raise` once the program's entry calls it. */
	public static inline final RUNTIME_ERROR_INSTALL = "std.RuntimeError.install";

	/** Where a call was written, which the compiler fills in for an optional argument of the type. */
	public static inline final SOURCE_LOCATION = "std.SourceLocation";

	/**
	 * The prelude (ADR 0007, section 2): the declarations every module sees by their simple names without an import, below its
	 * own declarations, its imports, its package's types and the root package's, so a program's own name shadows them.
	 */
	public static final PRELUDE:Array<String> = [
		ANY,
		MATH,
		RESULT,
		CLASS,
		ENUM,
		TYPE_VALUE,
		ENUM_VALUE,
		MUST_USE,
		EQUATABLE,
		HASHABLE,
		COMPARABLE,
		NUMERIC,
		SIGNED,
		INTEGER,
		FLOATING,
		REFERENCE,
		DIFFABLE,
		OBSERVABLE,
		FLAGS,
		DISPOSABLE,
		EXCEPTION,
		VALUE_EXCEPTION,
		RUNTIME_ERROR,
		RUNTIME_ERROR_KIND,
		SOURCE_LOCATION
	];

	/** How a diagnostic names declaration `name`: a prelude declaration by the simple name a program writes for it. */
	public static function displayName(name:String):String
		return PRELUDE.indexOf(name) >= 0 ? QualifiedName.last(name) : name;

	/** The prelude declaration a simple name, as written in a module, names when nothing nearer declares it; each is its own module. */
	public static function preludeDeclaration(simpleName:String):Null<String>
		return PRELUDE_BY_SIMPLE_NAME.get(simpleName);

	static final PRELUDE_BY_SIMPLE_NAME:Map<String, String> = {var bySimpleName: Map<String, String> = [];
	for (declaration in PRELUDE) {
		var simpleName = QualifiedName.last(declaration);
		if (!bySimpleName.exists(simpleName))
			bySimpleName.set(simpleName, declaration);
	}
	bySimpleName;
	};

	public static inline final OBJECT_MAP = "runtime.ObjectMap";

	/** The module that implements `String.fromCharCode` in Haxe on a target whose runtime does not (Wasm). */
	public static inline final STRING_CODES = "runtime.StringCodes";

	public static inline final STRING_CODES_FROM_CHAR_CODE = "runtime.StringCodes.fromCharCode";
	public static inline final STRING_FROM_CHAR_CODE = "std.builtin.StringMethods.fromCharCode";

	/** The module of enum extensions, which a call of one of their names loads (`ENUM_VALUE_TOOL_NAMES`). */
	public static inline final ENUM_TOOLS = "runtime.EnumTools";

	/** The extensions every enum value has without a `using` (`runtime.EnumValueTools`). */
	public static final ENUM_VALUE_TOOL_NAMES:Array<String> = ["getName", "getParameters", "getIndex", "equals"];

	/** The class `runtime.EnumTools.EnumValueTools` is, as the compiler names a module's secondary type. */
	public static inline final ENUM_VALUE_TOOLS = "runtime.EnumValueTools";

	// hl (legacy Haxe 4 compat)

	public static inline final HL_BYTES = "hl.Bytes";
	public static inline final HL_ABSTRACT = "hl.Abstract";

	// runtime: the implementation the compiler lowers to.

	public static inline final RAW_BYTES = "runtime.RawBytes";
	public static inline final NATIVE_HANDLE = "runtime.NativeHandle";

	/** The bits of a Float, which a generated hash of a Float reads as an Int64. */
	public static inline final FLOAT_BITS = "runtime.FloatBits";

	public static inline final FLOAT_BITS_TO_INT64 = "runtime.FloatBits.toInt64";
	public static inline final FLOAT_BITS_FROM_INT64 = "runtime.FloatBits.fromInt64";
	public static inline final FLOAT_TEXT_FORMAT = "runtime.FloatText.format";

	/** Values as text where the static type does not say how: a Float or a Dynamic value (`StringConversion`). */
	public static inline final VALUE_TEXT = "runtime.ValueText";

	/** Field access and method calls on a Dynamic value, and its copy into an anonymous structure, call these. */
	public static inline final DYNAMIC_ACCESS = "runtime.DynamicAccess";

	/** The runtime value of a class, interface or enum declaration, which `Class<T>` and `Enum<T>` hold. */
	public static inline final TYPE_DESCRIPTOR = "runtime.TypeDescriptor";

	/** What `typeInfo<T>()` gives, and the function that makes it from the table the compiler writes (`TypeInfoGenerator`). */
	public static inline final TYPE_INFO = "runtime.TypeInfo";

	public static inline final TYPE_INFO_OF = "runtime.TypeInfo.of";
	public static inline final TYPE_TEST = "runtime.TypeTest";
	public static inline final TYPE_TEST_IS_INSTANCE = "runtime.TypeTest.isInstance";
	public static inline final TYPE_TEST_IS_EXACT_INSTANCE = "runtime.TypeTest.isExactInstance";
	public static inline final DYNAMIC_ACCESS_FIELD = "runtime.DynamicAccess.field";
	public static inline final DYNAMIC_ACCESS_SET_FIELD = "runtime.DynamicAccess.setField";
	public static inline final DYNAMIC_ACCESS_HAS_FIELD = "runtime.DynamicAccess.hasField";
	public static inline final DYNAMIC_ACCESS_IS_FUNCTION = "runtime.DynamicAccess.isFunction";

	public static inline final VALUE_TEXT_OF = "runtime.ValueText.of";
	public static inline final VALUE_TEXT_OF_UNSIGNED = "runtime.ValueText.ofUnsigned";
	public static inline final VALUE_TEXT_OF_NULLABLE_UNSIGNED = "runtime.ValueText.ofNullableUnsigned";

	/** An array as text on Wasm, which the runtime's conversion of a Dynamic value calls. */
	public static inline final VALUE_TEXT_OF_ARRAY = "runtime.ValueText.ofArray";
	public static inline final RUNTIME_DATA_ADDRESS = "runtime.RuntimeData.address";
	public static inline final RUNTIME_DATA_LOAD_I32 = "runtime.RuntimeData.loadI32";
	public static inline final RUNTIME_DATA_ASCII_STRING = "runtime.RuntimeData.asciiString";
	public static inline final RUNTIME_DATA_SET_ASCII = "runtime.RuntimeData.setAscii";

	/** The class implementing `{...}` literals typed as Dynamic where the runtime has no dynamic objects. */
	public static inline final DYNAMIC_OBJECT = "runtime.DynamicObject";
	public static inline final DYNAMIC_OBJECT_CREATE = "runtime.DynamicObject.create";
	public static inline final DYNAMIC_OBJECT_INITIALIZE = "runtime.DynamicObject.initialize";

	/** Shared Wasm String algorithms implemented on top of the minimal string representation primitives. */
	public static inline final WASM_STRINGS = "runtime.WasmStrings";
	public static inline final WASM_STRINGS_COMPARE = "runtime.WasmStrings.compare";
	public static inline final WASM_STRINGS_SPLIT = "runtime.WasmStrings.split";
	public static inline final WASM_STRINGS_CHAR_AT = "runtime.WasmStrings.charAt";
	public static inline final WASM_STRINGS_SUBSTRING = "runtime.WasmStrings.substring";
	public static inline final WASM_STRINGS_SUBSTRING_TO_END = "runtime.WasmStrings.substringToEnd";
	public static inline final WASM_STRINGS_INDEX_OF = "runtime.WasmStrings.indexOf";
	public static inline final WASM_STRINGS_LAST_INDEX_OF = "runtime.WasmStrings.lastIndexOf";
	public static inline final WASM_STRINGS_INT_TO_STRING = "runtime.WasmStrings.intToString";
	public static inline final WASM_STRINGS_INT64_TO_STRING = "runtime.WasmStrings.int64ToString";
	public static inline final WASM_STRINGS_UINT64_TO_STRING = "runtime.WasmStrings.uint64ToString";

	/** Shared Wasm Array algorithms implemented on top of the minimal array representation primitives. */
	public static inline final WASM_ARRAYS = "runtime.WasmArrays";
	public static inline final WASM_ARRAYS_JOIN_STRINGS = "runtime.WasmArrays.joinStrings";
	public static inline final WASM_ARRAYS_INDEX_OF = "runtime.WasmArrays.indexOf";
	public static inline final WASM_ARRAYS_REMOVE = "runtime.WasmArrays.remove";
	public static inline final WASM_ARRAYS_REVERSE = "runtime.WasmArrays.reverse";
	public static inline final WASM_ARRAYS_UNSHIFT = "runtime.WasmArrays.unshift";
	public static inline final WASM_ARRAYS_INSERT = "runtime.WasmArrays.insert";
	public static inline final WASM_ARRAYS_SHIFT = "runtime.WasmArrays.shift";

	public static inline final NATIVE_SPAN = "runtime.memory.NativeSpan";
	public static inline final RAW_PTR = "runtime.memory.RawPtr";
	public static inline final SPAN = "runtime.memory.Span";
	public static inline final SPAN_GET = "runtime.memory.Span.get";

	// haxeon

	/** The operators whose operand is Dynamic, which the typer calls where an operand is Dynamic. */
	public static inline final DYNAMIC_OPS = "runtime.DynamicOps";

	public static inline final DYNAMIC_OPS_INDEX = "runtime.DynamicOps.index";
	public static inline final DYNAMIC_OPS_SET_INDEX = "runtime.DynamicOps.setIndex";
	public static inline final ARRAY_METHODS = "std.builtin.ArrayMethods";
	public static inline final MAP_METHODS = "std.builtin.MapMethods";
	public static inline final STRING_METHODS = "std.builtin.StringMethods";
	public static inline final STRING_SPAN_METHODS = "std.builtin.StringSpanMethods";
	public static inline final ITERATOR_METHODS = "std.builtin.IteratorMethods";
	public static inline final INT_METHODS = "std.builtin.IntMethods";
	public static inline final FLOAT_METHODS = "std.builtin.FloatMethods";
	public static inline final FLOAT32_METHODS = "std.builtin.Float32Methods";
	public static inline final INT64_METHODS = "std.builtin.Int64Methods";
	public static inline final INT8_METHODS = "std.builtin.Int8Methods";
	public static inline final UINT8_METHODS = "std.builtin.UInt8Methods";
	public static inline final INT16_METHODS = "std.builtin.Int16Methods";
	public static inline final UINT16_METHODS = "std.builtin.UInt16Methods";
	public static inline final UINT32_METHODS = "std.builtin.UInt32Methods";
	public static inline final UINT64_METHODS = "std.builtin.UInt64Methods";
	/** `value.toInt()` and `value.toFloat()` on an Int64: the targets' own conversions, which the compiler expands. */
	public static inline final INT64_TO_INT = "std.builtin.Int64Methods.toInt";
	public static inline final INT64_TO_FLOAT = "std.builtin.Int64Methods.toFloat";
	/** A Float cast to a UInt32 or UInt64 (ADR 0024): its unsigned value truncated toward zero, as 64 bits. */
	public static inline final FLOAT_TO_UNSIGNED_BITS = "std.builtin.FloatMethods.unsignedBits";
	public static inline final HASH_MAP = "std.collections.HashMap";

	/** The read-only array view, whose empty literal is one shared array per element, as `haxe.ds.ReadOnlyArray`'s is. */
	public static inline final READONLY_ARRAY = "std.collections.ReadonlyArray";

	/** The read-only map view, which a wire format has as the `Map` it is. */
	public static inline final READONLY_MAP = "std.collections.ReadonlyMap";

	/** The views of part of an array, which a loop walks by index rather than through their iterators (`IterationProtocol.indexed`). */
	public static inline final ARRAY_SPAN = "std.collections.Span";
	public static inline final READONLY_ARRAY_SPAN = "std.collections.ReadonlySpan";

	/** The argument of a `@:generic` class's shared specialization (`GenericSpecializationPolicy.SHARED_REFERENCE`). */
	public static inline final SHARED_REFERENCE = "runtime.SharedReference";
	public static inline final OBSERVABLE_SOURCE = "std.reactive.ObservableSource";
	public static inline final REACTIVE_RUNTIME = "std.reactive.ReactiveRuntime";
	public static inline final OBSERVABLE_WRITE_STATUS = "std.reactive.ReactiveRuntime.observableWriteStatus";
	public static inline final RECORD_OBSERVABLE_CREATION = "std.reactive.ReactiveRuntime.recordObservableCreation";
	public static inline final RECORD_OBSERVABLE_READ = "std.reactive.ReactiveRuntime.recordObservableRead";
	public static inline final CREATE_OBSERVABLE_SOURCE = "std.reactive.ReactiveRuntime.createObservableSource";
	public static inline final INVALIDATE_OBSERVABLE = "std.reactive.ReactiveRuntime.invalidateObservable";
	public static inline final IS_TRACKING = "std.reactive.ReactiveRuntime.isTracking";
	public static inline final EQUALITY_EQUALS = "std.Equality.equals";
	public static inline final EQUALITY_SAME_FOR_CHANGE = "std.Equality.sameForChange";
	public static inline final HASHING_HASH = "std.Hashing.hash";
	public static inline final HASHING_KEY_EQUALS = "std.Hashing.keyEquals";
	public static inline final COMPARISON_COMPARE = "std.Comparison.compare";
	public static inline final DIFF_COPY = "std.Diff.copy";
	public static inline final DIFF_MASK = "std.Diff.mask";
	public static inline final DIFF_APPLY = "std.Diff.apply";
	public static inline final DIFF_ASSIGN = "std.Diff.assign";
	public static inline final DIFF_BIT = "std.Diff.bit";
	public static inline final DIFF_ALL = "std.Diff.all";
	public static inline final DIFF_FINGERPRINT = "std.Diff.fingerprint";

	/** What a switch over a closed set throws for a value none of its cases name (`BodyTyper.unmatchedValue`). */
	public static inline final UNMATCHED_VALUE = "std.UnmatchedValue";

	public static inline final MESSAGE_PACK_ENCODE = "std.wire.MessagePack.encode";
	public static inline final MESSAGE_PACK_DECODE = "std.wire.MessagePack.decode";
	public static inline final MESSAGE_PACK_WRITER = "std.wire.MessagePackWriter";
	public static inline final MESSAGE_PACK_COMPARE_UTF8 = "std.wire.MessagePackWriter.compareUtf8";
	public static inline final MESSAGE_PACK_READER = "std.wire.MessagePackReader";
	public static inline final JSON_WIRE_ENCODE = "std.wire.JsonWire.encode";
	public static inline final JSON_WIRE_DECODE = "std.wire.JsonWire.decode";
	public static inline final JSON_WIRE_WRITER = "std.wire.JsonWireWriter";
	public static inline final JSON_WIRE_READER = "std.wire.JsonWireReader";
	public static inline final JSON_VALUE = "std.json.JsonValue";
	public static inline final JSON_PRINT = "std.json.Json.print";
	public static inline final JSON_ENCODE = "std.json.Json.encode";
	public static inline final JSON_DECODE = "std.json.Json.decode";
	public static inline final JSON_CODEC_WRITER = "std.json.JsonCodecWriter";
	public static inline final JSON_CODEC_READER = "std.json.JsonCodecReader";
	public static inline final TOML_DECODE = "std.toml.Toml.decode";
	public static inline final TOML_CODEC_READER = "std.toml.TomlCodecReader";
	public static inline final WIRE_FAILURE = "std.wire.WireFailure";
	public static inline final WIRE_FAILURE_MALFORMED = "std.wire.WireFailure.malformed";
	public static inline final WIRE_FAILURE_SETTLE = "std.wire.WireFailure.settle";
	public static inline final WIRE_FAILURE_DECODING = "std.wire.WireFailure.decoding";
	public static inline final JSON_SCHEMA_OF = "std.wire.JsonSchema.of";
	public static inline final JSON_SCHEMA_TO_JSON = "std.wire.JsonSchema.toJson";
	public static inline final JSON_SCHEMA_PARSE = "std.wire.JsonSchema.parseSchema";
	public static inline final RPC_CONNECTION = "std.rpc.RpcConnection";
	public static inline final RPC_SERVE = "std.rpc.RpcConnection.serve";
	public static inline final RPC_OF = "std.rpc.RpcConnection.of";
	public static inline final RPC_CONTEXT = "std.rpc.RpcContext";
	public static inline final RPC_METHOD = "std.rpc.RpcMethod";
	public static inline final RPC_METHOD_WIRE = "std.rpc.RpcMethod.wire";
	public static inline final SERVICE_DISPATCH_OF = "std.rpc.ServiceDispatch.of";
	public static inline final SERVICE_DISPATCH_OF_ASYNC = "std.rpc.ServiceDispatch.ofAsync";
	public static inline final PROGRESS_REPORTER = "std.rpc.ProgressReporter";
	/** Stackless `async` / `await` runtime types (ADR 0045). */
	public static inline final FUTURE = "std.async.Future";
	/** What a future is whatever it settles with, as which the step of an async function knows its task (`AsyncLowerer`). */
	public static inline final FUTURE_STATE = "std.async.FutureState";
	/** What a call of an async function that awaits makes: its future and its frame (`AsyncLowerer`). */
	public static inline final ASYNC_TASK = "std.async.AsyncTask";
	public static inline final OUTCOME = "std.async.Outcome";

	/** A value made at most once, which the lint of shared statics judges by the value's type (`TypedSharedMutableStatics`). */
	public static inline final THREAD_ONCE = "std.thread.Once";

	/** The module the compiler rewrites with each compile's code identities. */
	public static inline final CODE_IDENTITY_TABLE = "std.build.CodeIdentityTable";

	public static inline final WASM_HOST_ERROR = "runtime.wasm.HostError";
	public static inline final WASM_UNCAUGHT = "runtime.wasm.Uncaught";
	public static inline final WASM_UNCAUGHT_STACK = "runtime.wasm.UncaughtStack";

	/**
	 * The functions the compiler expands at each call. The standard library declares each as an `extern` without a body or
	 * a native binding, so it has a signature and documentation but no function value; the typer checks both directions.
	 */
	static final intrinsics:Map<String, Bool> = [
		for (name in [
			STD_IS_OF_TYPE,
			STD_IS_EXACT_TYPE,
			STD_DOWNCAST,
			TYPE_CREATE_INSTANCE,
			TYPE_CREATE_EMPTY_INSTANCE,
			TYPE_CREATE_ENUM,
			TYPE_CREATE_ENUM_INDEX,
			TYPE_ALL_ENUMS,
			EQUALITY_EQUALS,
			EQUALITY_SAME_FOR_CHANGE,
			HASHING_HASH,
			HASHING_KEY_EQUALS,
			COMPARISON_COMPARE,
			SPAN_GET,
			DIFF_COPY,
			DIFF_MASK,
			DIFF_APPLY,
			DIFF_ASSIGN,
			DIFF_BIT,
			DIFF_ALL,
			DIFF_FINGERPRINT,
			JSON_WIRE_ENCODE,
			JSON_WIRE_DECODE,
			JSON_ENCODE,
			JSON_DECODE,
			TOML_DECODE,
			MESSAGE_PACK_ENCODE,
			MESSAGE_PACK_DECODE,
			RPC_METHOD_WIRE,
			RPC_SERVE,
			RPC_OF,
			JSON_SCHEMA_OF,
			JSON_SCHEMA_TO_JSON,
			SERVICE_DISPATCH_OF,
			SERVICE_DISPATCH_OF_ASYNC
		])
			name => true
	];

	/** Whether the function `name` (`std.Diff.copy`) is one the compiler expands at each call. */
	public static function isIntrinsic(name:String):Bool
		return intrinsics.exists(name);

	/** The intrinsics the type `owner` declares, by member name. */
	public static function intrinsicsOf(owner:String):Array<String>
		return [
			for (name in intrinsics.keys())
				if (name.byteLength() > owner.byteLength() + 1 && StringTools.startsWith(name, owner)
				&& ByteText.at(name, owner.byteLength()) == ".".code
				&& QualifiedName.parent(name) == owner) QualifiedName.last(name)
		];

	/**
	 * Whether `callee`, a call's name as written, names the function `declaration`: in full, or as `Type.member` where the
	 * module is imported.
	 */
	public static function names(callee:String, declaration:String):Bool {
		if (callee == declaration)
			return true;
		var start = declaration.byteLength() - callee.byteLength();
		return start > 0
			&& ByteText.at(declaration, start - 1) == ".".code
			&& callee.contains(".")
			&& !callee.startsWith(".")
			&& declaration.endsWith(callee);
	}

	/**
	 * Every name above, which demand typing reaches from any program (docs/design/DEMAND_TYPING.md): lowering may call or build
	 * what the compiler names without the source naming it. `tests/compiler/StdlibNamesMain.hx` checks that it lists them all.
	 */
	public static final ALL:Array<String> = [
		EQUATABLE,
		HASHABLE,
		COMPARABLE,
		NUMERIC,
		SIGNED,
		INTEGER,
		FLOATING,
		REFERENCE,
		ENUM_VALUE,
		DIFFABLE,
		DISPOSABLE,
		OBSERVABLE,
		MUST_USE,
		FLAGS,
		ANY,
		RESULT,
		CLASS,
		ENUM,
		TYPE_VALUE,
		EREG,
		STD,
		STD_INT,
		STD_IS_OF_TYPE,
		STD_IS_EXACT_TYPE,
		STD_DOWNCAST,
		TYPE_CREATE_INSTANCE,
		TYPE_CREATE_EMPTY_INSTANCE,
		TYPE_CREATE_ENUM,
		TYPE_CREATE_ENUM_INDEX,
		TYPE_ALL_ENUMS,
		REFLECT,
		REFLECT_COMPARE,
		MATH,
		MATH_CEIL,
		MATH_FLOOR,
		STRING_TOOLS,
		INT64,
		INT64_MAKE,
		INT64_OF_INT,
		INT64_TO_INT,
		INT64_TO_FLOAT,
		INT64_FROM_FLOAT,
		INT64_HIGH,
		INT64_LOW,
		FLOAT_TO_UNSIGNED_BITS,
		INT64_ADD,
		INT64_SUB,
		INT64_MUL,
		INT64_DIV,
		INT64_MOD,
		INT64_NEG,
		INT64_AND,
		INT64_OR,
		INT64_XOR,
		INT64_SHL,
		INT64_SHR,
		INT64_USHR,
		INT64_COMPARE,
		BYTES,
		BYTES_BUFFER,
		BYTES_ALLOC,
		BYTES_SUB,
		BYTES_GET,
		BYTES_GET_INT32,
		BYTES_GET_FLOAT,
		BYTES_GET_DOUBLE,
		BYTES_SET_INT32,
		BYTES_SET_FLOAT,
		BYTES_SET_DOUBLE,
		BYTES_COMPARE,
		BYTES_GET_STRING,
		BYTES_OUTSIDE_BOUNDS,
		BYTES_FILL,
		BYTES_GET_UINT16,
		BYTES_SET_UINT16,
		BYTES_GET_INT64,
		BYTES_SET_INT64,
		BYTES_VIEW,
		BYTES_VIEW_TYPE,
		BYTES_HELD,
		BYTES_TO_HEX,
		ENCODING,
		JSON,
		FILE,
		REST,
		EXCEPTION,
		EXCEPTION_CAUGHT,
		EXCEPTION_CAUGHT_VALUE,
		VALUE_EXCEPTION,
		RUNTIME_ERROR,
		RUNTIME_ERROR_KIND,
		RUNTIME_ERROR_RAISE,
		RUNTIME_ERROR_INSTALL,
		SOURCE_LOCATION,
		OBJECT_MAP,
		STRING_CODES,
		STRING_CODES_FROM_CHAR_CODE,
		STRING_FROM_CHAR_CODE,
		ENUM_TOOLS,
		ENUM_VALUE_TOOLS,
		HL_BYTES,
		HL_ABSTRACT,
		RAW_BYTES,
		NATIVE_HANDLE,
		FLOAT_BITS,
		FLOAT_BITS_TO_INT64,
		FLOAT_BITS_FROM_INT64,
		FLOAT_TEXT_FORMAT,
		VALUE_TEXT,
		DYNAMIC_ACCESS,
		TYPE_DESCRIPTOR,
		TYPE_INFO,
		TYPE_INFO_OF,
		TYPE_TEST,
		TYPE_TEST_IS_INSTANCE,
		TYPE_TEST_IS_EXACT_INSTANCE,
		DYNAMIC_ACCESS_FIELD,
		DYNAMIC_ACCESS_SET_FIELD,
		DYNAMIC_ACCESS_HAS_FIELD,
		DYNAMIC_ACCESS_IS_FUNCTION,
		VALUE_TEXT_OF,
		VALUE_TEXT_OF_UNSIGNED,
		VALUE_TEXT_OF_NULLABLE_UNSIGNED,
		VALUE_TEXT_OF_ARRAY,
		RUNTIME_DATA_ADDRESS,
		RUNTIME_DATA_LOAD_I32,
		RUNTIME_DATA_ASCII_STRING,
		RUNTIME_DATA_SET_ASCII,
		DYNAMIC_OBJECT,
		DYNAMIC_OBJECT_CREATE,
		DYNAMIC_OBJECT_INITIALIZE,
		WASM_STRINGS,
		WASM_STRINGS_COMPARE,
		WASM_STRINGS_SPLIT,
		WASM_STRINGS_CHAR_AT,
		WASM_STRINGS_SUBSTRING,
		WASM_STRINGS_SUBSTRING_TO_END,
		WASM_STRINGS_INDEX_OF,
		WASM_STRINGS_LAST_INDEX_OF,
		WASM_STRINGS_INT_TO_STRING,
		WASM_STRINGS_INT64_TO_STRING,
		WASM_STRINGS_UINT64_TO_STRING,
		WASM_ARRAYS,
		WASM_ARRAYS_JOIN_STRINGS,
		WASM_ARRAYS_INDEX_OF,
		WASM_ARRAYS_REMOVE,
		WASM_ARRAYS_REVERSE,
		WASM_ARRAYS_UNSHIFT,
		WASM_ARRAYS_INSERT,
		WASM_ARRAYS_SHIFT,
		NATIVE_SPAN,
		RAW_PTR,
		SPAN,
		SPAN_GET,
		DYNAMIC_OPS,
		DYNAMIC_OPS_INDEX,
		DYNAMIC_OPS_SET_INDEX,
		ARRAY_METHODS,
		STRING_METHODS,
		STRING_SPAN_METHODS,
		ITERATOR_METHODS,
		INT_METHODS,
		FLOAT_METHODS,
		FLOAT32_METHODS,
		INT64_METHODS,
		INT8_METHODS,
		UINT8_METHODS,
		INT16_METHODS,
		UINT16_METHODS,
		UINT32_METHODS,
		UINT64_METHODS,
		MAP_METHODS,
		HASH_MAP,
		READONLY_ARRAY,
		READONLY_MAP,
		ARRAY_SPAN,
		READONLY_ARRAY_SPAN,
		SHARED_REFERENCE,
		OBSERVABLE_SOURCE,
		REACTIVE_RUNTIME,
		OBSERVABLE_WRITE_STATUS,
		RECORD_OBSERVABLE_CREATION,
		RECORD_OBSERVABLE_READ,
		CREATE_OBSERVABLE_SOURCE,
		INVALIDATE_OBSERVABLE,
		IS_TRACKING,
		EQUALITY_EQUALS,
		EQUALITY_SAME_FOR_CHANGE,
		HASHING_HASH,
		HASHING_KEY_EQUALS,
		COMPARISON_COMPARE,
		DIFF_COPY,
		DIFF_MASK,
		DIFF_APPLY,
		DIFF_ASSIGN,
		DIFF_BIT,
		DIFF_ALL,
		DIFF_FINGERPRINT,
		UNMATCHED_VALUE,
		MESSAGE_PACK_ENCODE,
		MESSAGE_PACK_DECODE,
		MESSAGE_PACK_WRITER,
		MESSAGE_PACK_COMPARE_UTF8,
		MESSAGE_PACK_READER,
		JSON_WIRE_ENCODE,
		JSON_WIRE_DECODE,
		JSON_WIRE_WRITER,
		JSON_WIRE_READER,
		JSON_VALUE,
		JSON_PRINT,
		JSON_ENCODE,
		JSON_DECODE,
		JSON_CODEC_WRITER,
		JSON_CODEC_READER,
		TOML_DECODE,
		TOML_CODEC_READER,
		WIRE_FAILURE,
		WIRE_FAILURE_MALFORMED,
		WIRE_FAILURE_SETTLE,
		WIRE_FAILURE_DECODING,
		JSON_SCHEMA_OF,
		JSON_SCHEMA_TO_JSON,
		JSON_SCHEMA_PARSE,
		SERVICE_DISPATCH_OF,
		SERVICE_DISPATCH_OF_ASYNC,
		PROGRESS_REPORTER,
		RPC_CONNECTION,
		RPC_SERVE,
		RPC_OF,
		RPC_CONTEXT,
		RPC_METHOD,
		RPC_METHOD_WIRE,
		FUTURE,
		FUTURE_STATE,
		ASYNC_TASK,
		OUTCOME,
		THREAD_ONCE,
		CODE_IDENTITY_TABLE,
		WASM_HOST_ERROR,
		WASM_UNCAUGHT,
		WASM_UNCAUGHT_STACK
	];

}
