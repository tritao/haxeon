package compiler.backend.hl.incremental;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrType;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrTypeIdentity;
import compiler.ir.codec.IrBodyCodec;
import std.text.StringBuilder;

/** Serialized SSA body associated with a cached function name. */
typedef HlCachedFunctionState = {
	final name:String;
	final bytes:std.bytes.Bytes;
}

/** Cached semantic signature used to classify function changes. */
typedef HlFunctionSignatureState = {
	final name:String;
	final signature:String;
}

/** Complete persistable state of append-only function slots and bodies. */
typedef HlFunctionCacheState = {
	final slots:Array<String>;
	final signatures:Array<HlFunctionSignatureState>;
	final functions:Array<HlCachedFunctionState>;
}

/**
 * Owns append-only user-function slots. Removed names retain their slots until an explicit assembler compaction. The runtime's
 * stable ids are the loader's: each function's slot, which a rename keeps.
 */
class HlFunctionCache {
	public var userSlots(default, null):Map<String, Int> = [];
	public var slots(default, null):Array<String> = [];
	public var functions(default, null):SymbolMap<IrFunction> = new SymbolMap();

	/** Whether the slots, and the functions, may be shared with a copy: a change copies them first (`ownSlots`, `ownFunctions`). */
	var slotsShared = false;

	var functionsShared = false;

	public function new() {}

	/** A cache with the same slots and functions, which neither shares a change to with the other. */
	public function copy():HlFunctionCache {
		var result = new HlFunctionCache();
		result.userSlots = userSlots;
		result.slots = slots;
		result.functions = functions;
		slotsShared = true;
		functionsShared = true;
		result.slotsShared = true;
		result.functionsShared = true;
		return result;
	}

	function ownSlots():Void
		if (slotsShared) {
			userSlots = userSlots.copy();
			slots = slots.copy();
			slotsShared = false;
		}

	function ownFunctions():Void
		if (functionsShared) {
			functions = functions.copy();
			functionsShared = false;
		}

	public inline function functionOf(name:String):Null<IrFunction> {
		var id = SymbolTable.known(name);
		return id.isNone() ? null : functions.get(id);
	}

	public function exportState():HlFunctionCacheState {
		var signatureState:Array<HlFunctionSignatureState> = [for (sym => fn in functions) {
			name: sym.name(), signature: signature(fn)
		}];
		var functionState:Array<HlCachedFunctionState> = [for (sym => fn in functions)
			{
				name: sym.name(), bytes: IrBodyCodec.encode(fn)
			}];
		signatureState.sort((a, b) -> std.Comparison.compare(a.name, b.name));
		functionState.sort((a, b) -> std.Comparison.compare(a.name, b.name));
		return {
			slots: slots.copy(),
			signatures: signatureState,
			functions: functionState
		};
	}

	public static function fromState(state:HlFunctionCacheState):HlFunctionCache {
		var result = new HlFunctionCache();
		for (slot in 0...state.slots.length) {
			var name = state.slots[slot];
			if (name.isEmpty() || result.userSlots.exists(name))
				throw new InternalError("Invalid function slot state");
			result.slots.push(name);
			result.userSlots.set(name, slot);
		}
		for (entry in state.functions) {
			var nameId = SymbolTable.intern(entry.name);
			if (!result.userSlots.exists(entry.name) || result.functions.exists(nameId))
				throw new InternalError("Invalid cached function state");
			var fn = IrBodyCodec.decode(entry.bytes);
			if (fn.name != entry.name)
				throw new InternalError("Cached function name mismatch");
			result.functions.set(nameId, fn);
		}
		var signed:Map<String, Bool> = [];
		for (entry in state.signatures) {
			var fn = result.functionOf(entry.name);
			if (fn == null || signed.exists(entry.name))
				throw new InternalError("Invalid function signature state");
			if (entry.signature != signature(fn))
				throw new InternalError("Cached function signature mismatch");
			signed.set(entry.name, true);
		}
		for (name in result.slots)
			if (result.functionOf(name) == null || !signed.exists(name))
				throw new InternalError("Incomplete function cache state");
		return result;
	}

	public function update(incoming:Array<IrFunction>):Void {
		for (fn in incoming) {
			if (!userSlots.exists(fn.name)) {
				ownSlots();
				userSlots.set(fn.name, slots.length);
				slots.push(fn.name);
			}
			var id = fn.symbol.symbolId();
			if (functions.get(id) != fn) {
				ownFunctions();
				functions.set(id, fn);
			}
		}
	}

	/** The signature of the code the cache has for `name` (`signature`), or null when it has none. */
	public function signatureOf(name:String):Null<String> {
		var fn = functionOf(name);
		return fn == null ? null : signature(fn);
	}

	/**
	 * Renames functions, all at once: each key of `names` that the cache knows takes the value as its name, keeping its slot,
	 * code and signature. A name nothing is renamed away from must not be taken.
	 */
	public function rename(names:SymbolMap<String>):Void {
		var moved:Array<{fromId:compiler.core.Symbol.SymbolId, from:String, to:String}> = [];
		for (fromId => to in names) {
			var from = fromId.name();
			if (from != to && userSlots.exists(from))
				moved.push({fromId: fromId, from: from, to: to});
		}
		if (moved.length == 0)
			return;
		ownSlots();
		ownFunctions();
		var sources = new SymbolMap<Bool>();
		for (entry in moved)
			sources.set(entry.fromId, true);
		for (entry in moved) {
			var toId = SymbolTable.known(entry.to);
			if ((toId.isNone() || !sources.exists(toId)) && userSlots.exists(entry.to))
				throw new InternalError('Cannot rename function ${entry.from} to ${entry.to}, which exists');
		}
		var slotsOf = new SymbolMap<Int>(),
			bodies = new SymbolMap<IrFunction>();
		for (entry in moved) {
			var slot = userSlots.get(entry.from);
			if (slot != null)
				slotsOf.set(entry.fromId, slot);
			var body = functions.get(entry.fromId);
			if (body != null)
				bodies.set(entry.fromId, body);
			userSlots.remove(entry.from);
			functions.remove(entry.fromId);
		}
		for (entry in moved) {
			var slot = slotsOf.get(entry.fromId);
			if (slot != null) {
				userSlots.set(entry.to, slot);
				slots[slot] = entry.to;
			}
			var body = bodies.get(entry.fromId);
			if (body != null)
				functions.set(SymbolTable.intern(entry.to), body.copyAs(entry.to));
		}
	}

	/** Gives function `name`, which the cache has, the code `fn`, with the same signature (an adapter, say). */
	public function replaceBody(name:String, fn:IrFunction):Void {
		var id = SymbolTable.known(name);
		if (id.isNone() || !functions.exists(id))
			throw new InternalError('Cannot replace the code of unknown function $name');
		if (signature(fn) != signatureOf(name))
			throw new InternalError('The new code of $name has another signature');
		ownFunctions();
		functions.set(id, fn);
	}

	/**
	 * Keeps of function `name` only what its slot needs once no code the running module can call reaches it: its signature, with
	 * its arguments' names, which an adapter matches (`HlModuleAssembler.signatureAdapter`), and a body that throws null. A
	 * session resumed from this cache lowers that body for the slot, so it uses no native and no constant the running module may
	 * lack. Returns that stand-in, or null when the cache has no code for `name`.
	 */
	public function vacate(name:String):Null<IrFunction> {
		var id = SymbolTable.known(name);
		var fn = id.isNone() ? null : functions.get(id);
		if (fn == null)
			return null;
		var builder = new IrBuilder();
		for (argument in fn.arguments)
			builder.argument(argument.name, argument.type);
		builder.throwValue(builder.constNull(IrType.Dyn));
		var vacant = builder.finish(name, fn.result, fn.kind, null, false, fn.retention);
		ownFunctions();
		functions.set(id, vacant);
		return vacant;
	}

	/**
	 * Forgets the functions `isRetired` names: their slots and code. Only a fresh module may drop them, since the
	 * slots of the functions after them move. Returns whether any went.
	 */
	public function dropRetired(isRetired:(String) -> Bool):Bool {
		var kept = [for (name in slots) if (!isRetired(name)) name];
		if (kept.length == slots.length)
			return false;
		ownSlots();
		ownFunctions();
		for (name in slots)
			if (isRetired(name)) {
				userSlots.remove(name);
				var id = SymbolTable.known(name);
				if (!id.isNone())
					functions.remove(id);
			}
		slots.truncate(0);
		for (name in kept) {
			userSlots.set(name, slots.length);
			slots.push(name);
		}
		return true;
	}

	public function ordered():Array<IrFunction>
		return [for (name in slots) {
			var fn = functionOf(name);
			if (fn == null)
				throw new InternalError('Missing cached function $name');
			fn;
		}];

	/** `(a,b)->r` with each type's identity text (`IrTypeIdentity`), the same whichever compiler built the compiler. */
	public static function signature(fn:IrFunction):String {
		var out = new StringBuilder();
		out.append("(");
		for (index in 0...fn.arguments.length) {
			if (index > 0)
				out.append(",");
			IrTypeIdentity.write(out, fn.arguments[index].type);
		}
		out.append(")->");
		IrTypeIdentity.write(out, fn.result);
		return out.toString();
	}
}
