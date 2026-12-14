package std.ffi;

#if wasm
#error "std.ffi calls C functions of shared libraries: it is not available on Wasm"
#end
import std.bytes.Bytes;
import std.ffi.FfiNatives;
import std.ffi.FfiNatives.LibraryHandle;

/** A shared library opened for calls into its C functions (`resolve`), until `close`. */
class Library {
	var handle:Null<LibraryHandle>;

	function new(handle:LibraryHandle) {
		this.handle = handle;
	}

	/**
	 * Opens the library at `path`, a file name or path, or a name such as `"z"` that gets the platform's prefix and
	 * extension (`libz.so`, `z.dll`, `libz.dylib`).
	 */
	public static function open(path:String):Result<Library, FfiError> {
		var encoded = Bytes.ofString(path), handle = FfiNatives.open(encoded.getData(), encoded.length);
		if (handle == null)
			return Err(OpenFailed(FfiNatives.lastError()));
		return Ok(new Library(handle));
	}

	/**
	 * The function `symbol` with the C signature `arguments` to `result`, prepared for calls. It stays callable after the
	 * library is closed. Throws when the library is closed.
	 */
	public function resolve(symbol:String, arguments:Array<AbiType>, result:AbiType):Result<Function, FfiError> {
		var library = handle;
		if (library == null)
			throw new Exception("the library is closed");
		var encodedSymbol = Bytes.ofString(symbol), encodedTypes = Bytes.alloc(arguments.length);
		for (index in 0...arguments.length)
			encodedTypes.set(index, arguments[index]);
		var resolved = FfiNatives.resolve(library, encodedSymbol.getData(), encodedSymbol.length,
			encodedTypes.getData(),
			encodedTypes.length, result);
		if (resolved == null)
			return Err(ResolveFailed(FfiNatives.lastError()));
		return Ok(new Function(resolved, arguments, result));
	}

	/** Lets go of the library. Functions already resolved stay valid. */
	public function close():Void {
		var library = handle;
		if (library == null)
			return;
		FfiNatives.close(library);
		handle = null;
	}
}
