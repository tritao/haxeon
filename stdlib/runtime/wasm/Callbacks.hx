package runtime.wasm;

#if !wasm
#error "runtime.wasm is the Wasm host's: only a Wasm module has it"
#end
import runtime.NativeHandle;
import runtime.wasm.HaxeonHost;
import std.bytes.Bytes;

/** A callback handle is the host function-table index it was given; both Wasm backends keep it as an i32. */
@:hlNative("haxeon_runtime", "nativeCallbackFromIndex")
extern function handleOf(index:Int):runtime.NativeHandle<"native_callback">;

/** The function-table index behind the handle `callback`. */
@:hlNative("haxeon_runtime", "nativeCallbackIndex")
extern function indexOf(callback:runtime.NativeHandle<"native_callback">):Int;

/**
 * Closures a Wasm guest hands to native code as C function pointers.
 *
 * Generated HXI callback types register their closure here and ask the host for a function-table entry that
 * calls the type's exported entry function with the closure's id. Native code only ever sees the table index.
 * A closure's exception cannot unwind through native frames, so the entry function records it here for
 * errorKind and takeError.
 */
class Callbacks {
	static final closures:Array<Dynamic> = [null];
	static final tableIndices:Array<Int> = [0];
	static final errors:Array<Null<String>> = [null];
	static final freeIds:Array<Int> = [];
	/** The id behind each live function-table index, so a null closure is still found and released. */
	static final idsByIndex:Map<Int, Int> = new Map();
	static final hostCallbacks:Array<Null<Void->Void>> = [null];
	static final freeHostIds:Array<Int> = [];

	/** Registers a one-shot host callback (such as a timer) and returns its positive id. */
	public static function registerHost(@:escaping callback:Void->Void):Int {
		var id = freeHostIds.pop() ?? hostCallbacks.length;
		if (id == hostCallbacks.length)
			hostCallbacks.push(null);
		hostCallbacks[id] = callback;
		return id;
	}

	/** Removes a previously registered host callback without invoking it. */
	public static function unregisterHost(id:Int):Bool {
		if (id <= 0 || id >= hostCallbacks.length || hostCallbacks[id] == null)
			return false;
		hostCallbacks[id] = null;
		freeHostIds.push(id);
		return true;
	}

	/** Invokes and removes the registered host callback with `id`. Called by the JS host. */
	@:expose
	public static function invokeHost(id:Int):Void {
		if (id <= 0 || id >= hostCallbacks.length)
			return;
		final callback = hostCallbacks[id];
		if (callback == null)
			return;
		hostCallbacks[id] = null;
		freeHostIds.push(id);
		callback();
	}

	/** Registers a closure and returns the handle native code calls it through. */
	@:noWarning("catch-dynamic", "throw-non-exception")
	public static function create(entry:String, signature:String,
			closure:Dynamic):runtime.NativeHandle<"native_callback"> {
		var id = freeIds.pop() ?? closures.length;
		if (id == closures.length) {
			closures.push(null);
			tableIndices.push(0);
			errors.push(null);
		}
		closures[id] = closure;
		errors[id] = null;
		var index = try HaxeonHost.callback_create(entry, signature, id) catch (error:Exception) {
			closures[id] = null;
			freeIds.push(id);
			throw error;
		}
		tableIndices[id] = index;
		idsByIndex.set(index, id);
		return handleOf(index);
	}

	/** The closure an entry function was called for. */
	public static function closure(id:Int):Dynamic
		return closures[id];

	/** Records an exception thrown by the closure with this id. */
	public static function fail(id:Int, error:Dynamic):Void
		errors[id] = runtime.ValueText.of(error);

	/**
	 * Releases the handle `callback`: the host frees its table entry and the closure is dropped. False when it was
	 * already released.
	 */
	public static function close(callback:runtime.NativeHandle<"native_callback">):Bool {
		var index = indexOf(callback), id = idOf(index);
		if (id == 0)
			return false;
		HaxeonHost.callback_close(index);
		idsByIndex.remove(index);
		closures[id] = null;
		tableIndices[id] = 0;
		errors[id] = null;
		freeIds.push(id);
		return true;
	}

	/** 1 while the closure behind this handle has an unread exception, 0 otherwise. */
	public static function errorKind(callback:runtime.NativeHandle<"native_callback">):Int {
		var id = idOf(indexOf(callback));
		return id != 0 && errors[id] != null ? 1 : 0;
	}

	/** The unread exception of the closure behind `callback`, as UTF-8 text, now read; null when there is none. */
	public static function takeError(callback:runtime.NativeHandle<"native_callback">):Null<Bytes> {
		var id = idOf(indexOf(callback));
		if (id == 0)
			return null;
		var error = errors[id];
		if (error == null)
			return null;
		errors[id] = null;
		return Bytes.ofString(error);
	}

	static function idOf(index:Int):Int {
		var id = idsByIndex.get(index);
		return id == null ? 0 : id;
	}
}
