package std.code;

#if wasm
#error "std.code loads and patches HashLink modules: it is not available on Wasm"
#end
import std.code.CodeNatives;
import std.code.CodeNatives.ModuleHandle;

/**
 * A closure or object a loaded module's function returned (`LoadedModule.retainClosure`, `retainObject`), held for the host.
 * It keeps its module alive, disposed or not, until `release`.
 */
class RetainedValue {
	final module:LoadedModule;
	var value:Dynamic;
	var released = false;

	internal function new(module:LoadedModule, value:Dynamic) {
		this.module = module;
		this.value = value;
	}

	/** Calls the retained closure, which takes nothing and returns an `Int`. */
	public function callInt():Int
		return access(CodeNatives.callClosureI32);

	/** Lets go of the value; its module may retire once nothing else holds it. */
	public function release():Void {
		// Tested by a flag, not by reading `value`: a copy of the value left in a register or on the stack would keep it alive
		// through the conservative scan of the collection that decides whether the module retires.
		if (released)
			return;
		released = true;
		value = null;
		module.release();
	}

	internal function get():Dynamic {
		if (released)
			throw new Exception("the retained value is released");
		return value;
	}

	function access<T>(operation:ModuleHandle->Dynamic->T):T {
		if (released)
			throw new Exception("the retained value is released");
		var retained = value;
		return module.accessBorrowed(handle -> operation(handle, retained));
	}
}
