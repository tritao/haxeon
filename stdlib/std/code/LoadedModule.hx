package std.code;

#if wasm
#error "std.code loads and patches HashLink modules: it is not available on Wasm"
#end
import std.bytes.Bytes;
import std.code.CodeNatives;
import std.code.CodeNatives.ModuleHandle;
import std.code.CodeNatives.NativeStatus;
import std.thread.Mutex;

/**
 * A compiled module loaded into this process (`load`), its functions called by stable id (`functionId`) and patched in place
 * (`apply`) while it runs. `dispose` retires it: the runtime frees it once nothing holds it any more, and modules that are
 * still held wait in a backlog that each load and `retryRetirements` retries.
 *
 * Calling a function id the module does not have, or with the wrong shape, or calling a disposed module, is a bug and
 * throws. What the called function throws reaches the caller as an error carrying its text: the thrown value belongs to the
 * module and does not cross into the host.
 */
class LoadedModule {
	static final retirementBacklog:Array<LoadedModule> = [];
	static final retirementMutex = new Mutex();

	/** Modules disposed but not yet freed: the backlog and those the runtime failed to free. */
	public static var pendingRetirementCount(get, never):Int;

	final mutex = new Mutex();
	var handle:Null<ModuleHandle>;
	var closeRequested = false;
	var borrowers = 0;

	function new(handle:ModuleHandle)
		this.handle = handle;

	/** Loads the module in `bytes`, which the compiler identified by `identity`; `BadFormat` when the runtime rejects it. */
	public static function load(bytes:Bytes, identity:Bytes):Result<LoadedModule, CodeError> {
		retryRetirements();
		var handle = CodeNatives.load(bytes.getData(), bytes.length, identity.getData(), identity.length);
		if (handle == null)
			return Err(BadFormat("the runtime rejected the module bytes"));
		return Ok(new LoadedModule(handle));
	}

	/** The stable id of the function named `name` (its key's member), or null when the module has none. */
	public function functionId(name:String):Null<Int> {
		var id = access(handle -> CodeNatives.functionId(handle, name));
		return id < 0 ? null : id;
	}

	/** The stable id of the function named `name`; throws when the module has none. */
	public function requireFunctionId(name:String):Int {
		var id = functionId(name);
		if (id == null)
			throw new Exception('the module has no function named $name');
		return id;
	}

	/** Calls function `id`, which takes nothing and returns an `Int`. */
	public function callInt(id:Int):Int
		return invoke(id, 0, handle -> CodeNatives.callI32(handle, id));

	/** Calls function `id`, which takes and returns nothing. */
	public function callVoid(id:Int):Void
		invoke(id, 1, handle -> {
			CodeNatives.callVoid(handle, id);
		});

	/** Calls function `id`, which takes nothing and returns a `String`. */
	public function callString(id:Int):Null<String>
		return invoke(id, 2, handle -> CodeNatives.callString(handle, id));

	/** Calls function `id`, which takes nothing and returns `Bytes`, and answers a copy of them. */
	public function callBytes(id:Int):Bytes
		return cast invoke(id, 7, handle -> CodeNatives.callManagedBytes(handle, id));

	/** Calls function `id`, which takes a `String` and returns nothing. */
	public function callStringArg(id:Int, argument:String):Void
		invoke(id, 3, handle -> {
			CodeNatives.callString1(handle, id, argument);
		});

	/** Calls function `id`, which takes an object `retainObject` answered and returns an `Int`. */
	public function callIntObject(id:Int, argument:RetainedValue):Int
		return invoke(id, 6, handle -> CodeNatives.callI32Object(handle, id, argument.get()));

	/** Calls function `id`, which returns a closure, and holds it; the module stays alive until it is released. */
	public function retainClosure(id:Int):RetainedValue
		return retain(id, 4, handle -> CodeNatives.callClosure(handle, id));

	/** Calls function `id`, which returns an object, and holds it; the module stays alive until it is released. */
	public function retainObject(id:Int):RetainedValue
		return retain(id, 5, handle -> CodeNatives.callObject(handle, id));

	/** The revision the module runs: 0 as loaded, then that of the last patch it took. */
	public var revision(get, never):Int;

	function get_revision():Int
		return access(CodeNatives.revision);

	/** Where the code function `id` runs now was compiled from, as function and opcode. */
	public function jitLocation(id:Int):Null<String>
		return access(handle -> CodeNatives.jitLocation(handle, id));

	/** What holds the module in the runtime. */
	public function retirementStatus():RetirementStatus
		return access(handle -> {
			// Four consecutive little-endian Int32 fields, in declaration order.
			var bytes = Bytes.alloc(16);
			CodeNatives.retirementStatus(handle, bytes.getData());
			return new RetirementStatus(bytes.getInt32(0), bytes.getInt32(4), bytes.getInt32(8), bytes.getInt32(12));
		});

	/** What the module holds in the runtime. */
	public function stats():ModuleStats
		return access(handle -> new ModuleStats(CodeNatives.allocationCount(handle),
			CodeNatives.retiredAllocationCount(handle), CodeNatives.patchJitCount(handle),
			CodeNatives.debugRegionCount(handle), CodeNatives.typeCount(handle), CodeNatives.typeCapacity(handle),
			CodeNatives.liveAllocationCount(handle), CodeNatives.nativeRootCount(handle)));

	/**
	 * How function `id`'s original entry was redirected by patches: 0 untouched, 1 by the 12-byte writer, 2 by the atomic
	 * jump, -1 when the module has no original entry for it. A test hook.
	 */
	@:noCompletion public function entryState(id:Int):Int
		return access(handle -> CodeNatives.entryState(handle, id));

	/** Whether the base code of `caller` calls the original entry of `callee` directly (1), not (0) or is unknown (-1). A test hook. */
	@:noCompletion public function callsDirectly(caller:Int, callee:Int):Int
		return access(handle -> CodeNatives.callsDirectly(handle, caller, callee));

	/** Makes the next patch fail at `stage`. A test hook. */
	@:noCompletion public function injectPatchFailure(stage:Int):Void
		access(handle -> {
			CodeNatives.setPatchFailureStage(handle, stage);
		});

	/**
	 * Applies `patch`. `MigrationFailed` means the patch applied but initializers of the fields it added threw on existing
	 * objects; every other error means nothing changed.
	 */
	public function apply(patch:Patch):Result<Void, CodeError> {
		var message:Null<String> = null;
		var status:NativeStatus = access(handle -> {
			var result:NativeStatus = CodeNatives.patch(handle, patch.bytes.getData(), patch.bytes.length);
			if (result != NativeStatus.Ok)
				message = CodeNatives.patchMessage(handle);
			return result;
		});
		var text = message == null ? "" : message;
		return switch status {
			case NativeStatus.Ok: Ok();
			case NativeStatus.MigrationFailed:
				Err(MigrationFailed('revision ${patch.revision} applied, but '
					+ (message == null ? "initializers of the fields it added threw" : message)));
			case NativeStatus.ClosuresHeld:
				Err(ClosuresHeld(message == null ? "stored closures still reach a function the patch drops" : message));
			case NativeStatus.BadFormat: Err(BadFormat(text));
			case NativeStatus.StalePatch: Err(StalePatch(text));
			case NativeStatus.Incompatible: Err(Incompatible(text));
			case NativeStatus.JitFailed: Err(JitFailed(text));
			case _: throw new Exception('the runtime failed the patch (status ${(status : Int)})'
				+ (text == "" ? "" : ': $text'));
		}
	}

	/**
	 * Applies `patch` to an app that rebuilds what holds its callbacks, its UI say. A patch that drops a function is refused
	 * while a stored closure still reaches it (`ClosuresHeld`), and closures the UI holds would refuse every such patch,
	 * though the UI is about to be rebuilt from the new code anyway. So `release` (a function of the app, by stable id, or
	 * null) runs first and lets go of what the app will rebuild; the patch then checks only what the app still holds; and
	 * `rebuild` runs after, whether the patch applied or not, so the app rebuilds from whichever code now runs. Nothing has
	 * to be rolled back: a refused patch changed nothing, and the app rebuilds from the code it had.
	 *
	 * The result is the patch's alone, as `apply` answers it. A hook that throws is the app's error, not the patch's:
	 * `hookFailed` gets it (`rebuilding` false for `release`) and the patch goes on. Once `release` ran, `rebuild` runs
	 * whatever `release` or the patch did, so the app never stays released.
	 *
	 * Every patch calls `release` before applying and `rebuild` after, even when the patch carries no closure guards: an
	 * edit that changes a custom painter or view body without dropping functions still needs retained paint keys and caches
	 * invalidated before the rebuilt frame draws.
	 */
	public function applyRebuilding(patch:Patch, release:Null<Int>, rebuild:Null<Int>,
			hookFailed:(rebuilding:Bool, error:String) -> Void):Result<Void, CodeError> {
		// Whatever `release` let go of before it threw stays let go; the guard check sees what the app still holds.
		if (release != null)
			try
				callVoid(release)
			catch (error:Exception)
				hookFailed(false, Std.string(error));
		var failure:Null<Exception> = null;
		var result:Result<Void, CodeError> = Ok();
		try
			result = apply(patch)
		catch (error:Exception)
			failure = error;
		if (rebuild != null)
			try
				callVoid(rebuild)
			catch (error:Exception)
				hookFailed(true, Std.string(error));
		if (failure != null)
			throw failure;
		return result;
	}

	/**
	 * Retires the module: the runtime frees it now when nothing holds it, or once the values it retained are released and
	 * nothing else does (`retryRetirements`).
	 */
	public function dispose():Void {
		// The collection that decides scans the stack conservatively: clear what earlier calls left below this frame, then
		// decide in frames laid on the cleared stack (this frame was laid before the clearing).
		CodeNatives.clearUnusedStack();
		disposeOnClearedStack();
	}

	function disposeOnClearedStack():Void {
		retirementMutex.acquire();
		try {
			if (!tryRetire() && retirementBacklog.indexOf(this) < 0)
				retirementBacklog.push(this);
			retirementMutex.release();
		} catch (error:Exception) {
			retirementMutex.release();
			throw error;
		}
	}

	/** Retries the modules waiting to retire, and answers how many still wait. */
	public static function retryRetirements():Int {
		// As in dispose: clear the stack, then decide in frames laid on it.
		CodeNatives.clearUnusedStack();
		return retryRetirementsOnClearedStack();
	}

	static function retryRetirementsOnClearedStack():Int {
		retirementMutex.acquire();
		try {
			var write = 0;
			for (read in 0...retirementBacklog.length) {
				var module = retirementBacklog[read];
				if (!module.tryRetire())
					retirementBacklog[write++] = module;
			}
			retirementBacklog.truncate(write);
			write += CodeNatives.retryFailedRetirements();
			retirementMutex.release();
			return write;
		} catch (error:Exception) {
			retirementMutex.release();
			throw error;
		}
	}

	/** Retires every module waiting to; `RetirementBlocked`, saying what holds them, when some still wait. */
	public static function drainRetirements():Result<Void, CodeError> {
		var pending = retryRetirements();
		if (pending != 0)
			return Err(RetirementBlocked('$pending module retirement(s) remain blocked: ${describeBlockedRetirements()}'));
		return Ok();
	}

	/** What keeps each module waiting to retire from retiring: its live blocks, their types and what holds them. */
	public static function describeBlockedRetirements():String {
		retirementMutex.acquire();
		try {
			var descriptions = [for (module in retirementBacklog) {
				var description = module.describeBorrowers();
				description == null ? "a module with nothing of its own live" : description;
			}];
			retirementMutex.release();
			return descriptions.length == 0 ? "no module in the backlog" : descriptions.join("; ");
		} catch (error:Exception) {
			retirementMutex.release();
			throw error;
		}
	}

	static function get_pendingRetirementCount():Int {
		retirementMutex.acquire();
		var count = retirementBacklog.length + CodeNatives.failedRetirementCount();
		retirementMutex.release();
		return count;
	}

	function invoke<T>(id:Int, shape:Int, operation:ModuleHandle->T):T
		return access(handle -> {
			validateCall(handle, id, shape);
			return operation(handle);
		});

	function retain(id:Int, shape:Int, operation:ModuleHandle->Dynamic):RetainedValue
		return accessRetained(handle -> {
			validateCall(handle, id, shape);
			return operation(handle);
		});

	static function validateCall(handle:ModuleHandle, id:Int, shape:Int):Void {
		var status:NativeStatus = CodeNatives.validateCall(handle, id, shape);
		if (status != NativeStatus.Ok)
			throw new Exception('function $id cannot be called this way (status ${(status : Int)})');
	}

	function access<T>(operation:ModuleHandle->T):T {
		mutex.acquire();
		var current = handle;
		if (current == null || closeRequested) {
			mutex.release();
			throw new Exception("the module is disposed");
		}
		try {
			var result = operation(current);
			mutex.release();
			return result;
		} catch (error:Exception) {
			mutex.release();
			throw error;
		}
	}

	/**
	 * Calls `operation` and holds what it returns. The value is wrapped here, in this frame, and never passes through the
	 * caller's: a copy left in a frame the host keeps would hold the module's object through the conservative scan that
	 * decides whether the module retires.
	 */
	function accessRetained(operation:ModuleHandle->Dynamic):RetainedValue {
		mutex.acquire();
		var current = handle;
		if (current == null || closeRequested) {
			mutex.release();
			throw new Exception("the module is disposed");
		}
		try {
			var result = new RetainedValue(this, operation(current));
			borrowers++;
			mutex.release();
			return result;
		} catch (error:Exception) {
			mutex.release();
			throw error;
		}
	}

	internal function accessBorrowed<T>(operation:ModuleHandle->T):T {
		mutex.acquire();
		var current = handle;
		if (current == null || borrowers <= 0) {
			mutex.release();
			throw new Exception("the retained value's module is gone");
		}
		try {
			var result = operation(current);
			mutex.release();
			return result;
		} catch (error:Exception) {
			mutex.release();
			throw error;
		}
	}

	/** Lets go of one retained value; the last one retires a disposed module. */
	internal function release():Void {
		mutex.acquire();
		if (borrowers <= 0) {
			mutex.release();
			throw new Exception("the module's retained values are already released");
		}
		borrowers--;
		try {
			if (borrowers == 0 && closeRequested)
				retireHandle();
			mutex.release();
		} catch (error:Exception) {
			mutex.release();
			throw error;
		}
	}

	/** What keeps the module from retiring: retained values not yet released, then what the runtime says holds it. */
	function describeBorrowers():Null<String> {
		mutex.acquire();
		try {
			var current = handle, parts = [];
			if (borrowers > 0)
				parts.push('$borrowers retained value${borrowers == 1 ? "" : "s"} not released');
			var native = current == null ? "its handle is gone" : CodeNatives.describeBorrowers(current);
			if (native != null)
				parts.push(native);
			mutex.release();
			return parts.length == 0 ? null : parts.join(", ");
		} catch (error:Exception) {
			mutex.release();
			throw error;
		}
	}

	/** Asks the runtime to free the module; whether it is gone, or waits on retained values or other borrowers. */
	function tryRetire():Bool {
		mutex.acquire();
		try {
			closeRequested = true;
			var retired = handle == null || (borrowers == 0 && retireHandle());
			mutex.release();
			return retired;
		} catch (error:Exception) {
			mutex.release();
			throw error;
		}
	}

	/** Frees the handle, under the module's lock; false while the runtime still sees borrowers. */
	function retireHandle():Bool {
		var current = handle;
		if (current == null)
			return true;
		CodeNatives.clearUnusedStack();
		var status:NativeStatus = CodeNatives.dispose(current);
		if (status == NativeStatus.RetirementBlocked)
			return false;
		if (status != NativeStatus.Ok)
			throw new Exception('the runtime failed to retire the module (status ${(status : Int)})');
		handle = null;
		return true;
	}
}
