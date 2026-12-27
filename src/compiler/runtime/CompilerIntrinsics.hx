package compiler.runtime;

import compiler.Compiler.NativeFunction;
import compiler.core.StdlibNames;
import compiler.types.Type.CompilerType;

/** Native operations emitted directly by primitive and language lowering. */
class CompilerIntrinsics {
	public static inline final VERSION:Int = 1;

	/**
		Whether intrinsic `name` only reads its operands or allocates fresh values, as its definition says (`pureNative`).
		Calls that can reach user code (`__std_string` and `__dynamic_equal` may run `toString` or comparisons) are not.
	 **/
	public static function isPure(name:String):Bool
		return name == compiler.ir.IrReferenceIdentity.NAME || pureNames.exists(name);

	static final pureNames:Map<String, Bool> =
		[for (definition in definitions()) if (definition.pure) definition.native.name => true];

	/** Immutable native definitions shared by compiler snapshots and services. */
	public static function configuration():Array<NativeFunction>
		return [for (definition in definitions()) definition.native];

	static function definitions():Array<IntrinsicDefinition> {
		var definitions:Array<IntrinsicDefinition> = [];
		// Language primitives.
		definitions.push(native("trace", "haxeon_runtime", "__sys_print", [TString], TVoid));
		// The prelude's printing (ADR 0007 section 2): text to the standard output, println with a newline (`CallResolver`).
		definitions.push(native("print", "haxeon_runtime", "__sys_print", [TString], TVoid));
		definitions.push(native("println", "haxeon_runtime", "__sys_print", [TString], TVoid));
		// Std calls the native by its symbol, as it calls every intrinsic, where `print` would mean its own `Sys.print`.
		definitions.push(native("__sys_print", "haxeon_runtime", "__sys_print", [TString], TVoid));
		definitions.push(pureNative("__std_int_f64", "haxeon_runtime", "__std_int_f64", [TFloat], TInt));
		definitions.push(native("__std_int_dynamic", "haxeon_runtime", "__std_int_dynamic", [TDynamic], TInt));
		definitions.push(native("__std_string", "haxeon_runtime", "__std_string", [TDynamic], TString, [
			StdlibNames.FLOAT_TEXT_FORMAT,
			StdlibNames.VALUE_TEXT_OF_ARRAY,
			StdlibNames.WASM_STRINGS_INT_TO_STRING,
			StdlibNames.WASM_STRINGS_INT64_TO_STRING,
			StdlibNames.WASM_STRINGS_UINT64_TO_STRING
		]));
		definitions.push(native("__dynamic_equal", "haxeon_runtime", "__dynamic_equal", [TDynamic, TDynamic], TBool));
		// An anonymous object built field by field: lowering emits these for object literals with dynamic fields.
		definitions.push(native("__reflect_dynamic_object", "haxeon_runtime", "__reflect_dynamic_object", [],
			TDynamic));
		definitions.push(native("__reflect_set_field", "haxeon_runtime", "__reflect_set_field",
			[TDynamic, TString, TDynamic], TVoid));
		// A literal's own fields, the runtime's store too: the object is the runtime's dynamic object, never a class instance, so its
		// stores skip the per-class dispatch that field reflection may put in place of `__reflect_set_field` (IrObjectReflection).
		definitions.push(native(compiler.ir.passes.IrTargetLowering.DYNAMIC_OBJECT_SET_FIELD, "haxeon_runtime",
			"__reflect_set_field",
			[TDynamic, TString, TDynamic], TVoid));
		definitions.push(native("__iterator_new", "haxeon_runtime", "__iterator_new", [TDynamic],
			TNativeAbstract("hx_iterator")));
		definitions.push(pureNative("__iterator_has_next", "haxeon_runtime", "__iterator_has_next",
			[TNativeAbstract("hx_iterator")], TBool));
		definitions.push(native("__iterator_next", "haxeon_runtime", "__iterator_next",
			[TNativeAbstract("hx_iterator")], TDynamic));
		definitions.push(pureNative("__reflect_is_object", "haxeon_runtime", "__reflect_is_object", [TDynamic], TBool));
		definitions.push(pureNative("__math_ceil", "haxeon_runtime", "__math_ceil", [TFloat], TInt));
		definitions.push(pureNative("__math_floor", "haxeon_runtime", "__math_floor", [TFloat], TInt));
		definitions.push(pureNative("__math_fmod", "haxeon_runtime", "__math_fmod", [TFloat, TFloat], TFloat));
		definitions.push(pureNative("__math_sqrt", "haxeon_runtime", "__math_sqrt", [TFloat], TFloat));

		// Primitive String methods lowered directly by the typer.
		definitions.push(pureNative("__string_compare_full", "haxeon_runtime", "__string_compare_full", [
			TString,
			TString
		],
			TInt));
		definitions.push(pureNative("__string_last_index_of", "haxeon_runtime", "__string_last_index_of",
			[TString, TString], TInt));
		definitions.push(pureNative("__string_last_index_of_from", "haxeon_runtime", "__string_last_index_of_from", [
			TString,
			TString,
			TInt
		], TInt));
		definitions.push(pureNative("__string_index_of_from", "haxeon_runtime", "__string_index_of_from", [
			TString,
			TString,
			TInt
		], TInt));
		definitions.push(pureNative("__string_split", "haxeon_runtime", "__string_split", [TString, TString],
			TArray(TString)));
		definitions.push(pureNative("__string_from_bytes", "haxeon_runtime", "__string_from_bytes", [THlBytes, TInt],
			TString));
		definitions.push(pureNative("__string_bytes", "haxeon_runtime", "__string_bytes", [TString], THlBytes));
		definitions.push(pureNative("__hl_bytes_ucs2_length", "std", "ucs2length", [THlBytes, TInt], TInt));
		var bytes:CompilerType = TBytes;

		// Specialized Bytes representation and instance operations.
		definitions.push(pureNative("__bytes_length", "haxeon_runtime", "__bytes_length", [bytes], TInt));
		definitions.push(pureNative("__bytes_get_data", "haxeon_runtime", "__bytes_get_data", [bytes], THlBytes));
		definitions.push(pureNative("__bytes_get", "haxeon_runtime", "__bytes_get", [bytes, TInt], TInt));
		definitions.push(pureNative("__bytes_get_i32", "haxeon_runtime", "__bytes_get_i32", [bytes, TInt], TInt));
		definitions.push(pureNative("__bytes_get_float", "haxeon_runtime", "__bytes_get_float", [bytes, TInt], TFloat));
		definitions.push(pureNative("__bytes_get_double", "haxeon_runtime", "__bytes_get_double", [bytes, TInt],
			TFloat));
		// Writers return whether the range was inside the bytes; the typer throws Haxe's OutsideBounds when not.
		definitions.push(native("__bytes_try_set", "haxeon_runtime", "__bytes_try_set", [bytes, TInt, TInt], TBool));
		definitions.push(native("__bytes_try_set_i32", "haxeon_runtime", "__bytes_try_set_i32", [bytes, TInt, TInt],
			TBool));
		definitions.push(native("__bytes_try_set_float", "haxeon_runtime", "__bytes_try_set_float",
			[bytes, TInt, TFloat], TBool));
		definitions.push(native("__bytes_try_set_double", "haxeon_runtime", "__bytes_try_set_double",
			[bytes, TInt, TFloat], TBool));
		definitions.push(native("__bytes_try_blit", "haxeon_runtime", "__bytes_try_blit",
			[bytes, TInt, bytes, TInt, TInt], TBool));
		definitions.push(pureNative("__bytes_compare", "haxeon_runtime", "__bytes_compare", [bytes, bytes], TInt));
		definitions.push(pureNative("__bytes_to_string", "haxeon_runtime", "__bytes_to_string", [bytes], TString));
		return definitions;
	}

	static function native(name:String, library:String, symbol:String, arguments:Array<CompilerType>,
			result:CompilerType,
			?generatedFunctionDependencies:Array<String>):IntrinsicDefinition
		return {
			native: {
				name: name,
				library: library,
				symbol: symbol,
				arguments: arguments,
				result: result,
				generatedFunctionDependencies: generatedFunctionDependencies == null
					? null : generatedFunctionDependencies.copy()
			},
			pure: false
		};

	/** An intrinsic that only reads its operands or allocates fresh values: purity inference may assume so. */
	static function pureNative(name:String, library:String, symbol:String, arguments:Array<CompilerType>,
			result:CompilerType):IntrinsicDefinition
		return {native: native(name, library, symbol, arguments, result).native, pure: true};
}

private typedef IntrinsicDefinition = {
	final native:NativeFunction;
	final pure:Bool;
}
