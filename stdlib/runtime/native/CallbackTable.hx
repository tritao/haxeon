package runtime.native;

#if wasm
#error "runtime.native.CallbackTable is for native code calling the VM and HL/C: Wasm callbacks use haxeon.wasm.Callbacks"
#end

import runtime.memory.RawPtr;
import std.bytes.Bytes;

/**
 * The closures native code calls back of one callback type, by id (ADR 0017, decision 5). The type's generated entry
 * function is what native code calls; `user_data` carries the id, and the entry calls the closure the id names here.
 * A closure stays here, reachable, until it is removed, as native code may keep its pointer until then.
 */
class CallbackTable<F> {
	static inline final NONE = 0;
	static inline final EXCEPTION = 1;
	static inline final WRONG_THREAD = 2;

	// Slot 0 is never used: native code passing a null `user_data` names no closure.
	final closures:Array<Null<F>> = [null];
	final threads:Array<RawPtr<Dynamic>> = [RawPtr.nullPtr()];
	final errorKinds:Array<Int> = [NONE];
	final errorMessages:Array<Null<String>> = [null];
	final freeIds:Array<Int> = [];

	/** An empty table. */
	public function new() {}

	/** Adds `closure`, called back on this thread, and answers its id. */
	public function add(closure:F):Int {
		var id = freeIds.pop() ?? closures.length;
		if (id == closures.length) {
			closures.push(null);
			threads.push(RawPtr.nullPtr());
			errorKinds.push(NONE);
			errorMessages.push(null);
		}
		closures[id] = closure;
		threads[id] = currentThread();
		errorKinds[id] = NONE;
		errorMessages[id] = null;
		return id;
	}

	/** Removes the closure `id` names; false when it names none. */
	public function remove(id:Int):Bool {
		if (!live(id))
			return false;
		closures[id] = null;
		threads[id] = RawPtr.nullPtr();
		errorKinds[id] = NONE;
		errorMessages[id] = null;
		freeIds.push(id);
		return true;
	}

	/** The closure `id` names, or null. */
	public inline function closure(id:Int):Null<F>
		return live(id) ? closures[id] : null;

	/** The thread the closure `id` names is called back on, or null. */
	public inline function thread(id:Int):RawPtr<Dynamic>
		return live(id) ? threads[id] : RawPtr.nullPtr();

	/** Records that native code called the closure `id` names on another thread. Allocates nothing: it runs on that thread. */
	public inline function calledOnWrongThread(id:Int):Void
		if (live(id))
			errorKinds[id] = WRONG_THREAD;

	/** Records `error`, thrown by the closure `id` names, which must not unwind through native frames. */
	public function fail(id:Int, error:Dynamic):Void {
		if (!live(id))
			return;
		errorKinds[id] = EXCEPTION;
		errorMessages[id] = Std.string(error);
	}

	/** The kind of the unread error of the closure `id` names: 0 for none, 1 an exception, 2 a call on another thread. */
	public function errorKind(id:Int):Int
		return live(id) ? errorKinds[id] : NONE;

	/** The unread error of the closure `id` names, as UTF-8 text, now read; null when there is none. */
	public function takeError(id:Int):Null<Bytes> {
		if (!live(id) || errorKinds[id] == NONE)
			return null;
		var message = errorKinds[id] == WRONG_THREAD
			? "Native callback invoked on a different thread" : errorMessages[id];
		errorKinds[id] = NONE;
		errorMessages[id] = null;
		return Bytes.ofString(message == null ? "" : message);
	}

	inline function live(id:Int):Bool
		return id > 0 && id < closures.length && closures[id] != null;
}

/** The calling thread, which a callback entry compares with the closure's. */
@:hlNative("haxeon_runtime", "callbackThread")
extern function currentThread():RawPtr<Dynamic>;
