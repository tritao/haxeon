package std.ffi;

#if wasm
#error "std.ffi calls C functions of shared libraries: it is not available on Wasm"
#end
import std.bytes.Bytes;
import std.ffi.FfiNatives;
import std.ffi.FfiNatives.FunctionHandle;

/**
 * A C function of a shared library (`Library.resolve`) with its signature, prepared for calls. A call whose values do not
 * match the signature is a bug and throws.
 */
class Function {
	static inline final SLOT_SIZE = 8;

	final handle:FunctionHandle;
	final arguments:Array<AbiType>;

	/** The C type of the result. */
	public final result:AbiType;

	internal function new(handle:FunctionHandle, arguments:Array<AbiType>, result:AbiType) {
		this.handle = handle;
		this.arguments = arguments.copy();
		this.result = result;
	}

	/**
	 * Calls the function with its arguments in `argumentSlots`, eight bytes each in the machine's byte order, and answers the
	 * result in eight bytes the same way.
	 */
	public function callRaw(argumentSlots:Bytes):Bytes {
		if (argumentSlots.length != arguments.length * SLOT_SIZE)
			throw new Exception("the argument buffer has the wrong size for the signature");
		var output = Bytes.alloc(SLOT_SIZE),
			status = FfiNatives.call(handle, argumentSlots.getData(), argumentSlots.length, output.getData(),
				output.length);
		if (status != 0)
			throw new Exception(FfiNatives.lastError());
		return output;
	}

	/** Calls a function whose arguments and result are all 32-bit integers. */
	public function callI32(values:Array<Int>):Int {
		if (values.length != arguments.length)
			throw new Exception("Native argument count does not match the function signature");
		var slots = Bytes.alloc(values.length * SLOT_SIZE);
		for (index in 0...values.length) {
			if (arguments[index] != AbiType.I32 && arguments[index] != AbiType.U32)
				throw new Exception("callI32 only accepts 32-bit integer arguments");
			slots.setInt32(index * SLOT_SIZE, values[index]);
		}
		if (result != AbiType.I32 && result != AbiType.U32)
			throw new Exception("callI32 requires a 32-bit integer result");
		return callRaw(slots).getInt32(0);
	}

	/** Calls a function whose arguments and result are all doubles. */
	public function callF64(values:Array<Float>):Float {
		if (values.length != arguments.length)
			throw new Exception("Native argument count does not match the function signature");
		var slots = Bytes.alloc(values.length * SLOT_SIZE);
		for (index in 0...values.length) {
			if (arguments[index] != AbiType.F64)
				throw new Exception("callF64 only accepts double arguments");
			slots.setDouble(index * SLOT_SIZE, values[index]);
		}
		if (result != AbiType.F64)
			throw new Exception("callF64 requires a double result");
		return callRaw(slots).getDouble(0);
	}
}
