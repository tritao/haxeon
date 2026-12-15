package compiler.backend.hl.lower;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolMap;
import compiler.ir.Ir;
import compiler.ir.IrFunction;
import compiler.ir.IrVerifier;
import compiler.ir.passes.objects.IrTypedDispatch;

/**
 * The typed method tables of the classes a typed interface dispatcher (`IrTypedDispatch`) reaches: class-owned private entries,
 * found by the receiver's class in constant time; source methods and interface views retain their semantic ABI.
 */
@:nullSafety(Strict)
class HlTypedMethodTables {
	public static inline final SLOT_NATIVE = "__hl_typed_method_slot";
	public static inline final ENTRY_NATIVE = "__hl_typed_method_entry";
	public static inline final SLOT_TYPE = "haxeon_typed_method_slot";
	public static inline final ENTRY_TYPE = "haxeon_typed_method";
	public final keys:SymbolMap<String> = new SymbolMap();
	public final entries:Map<String, Array<IrObjectMethod>> = [];

	/**
	 * The tables of `program`. Each private entry declares its dispatcher and its class (`IrTypedDispatch.entryOf`), also as a copy
	 * in another ABI, so the entries are read off the functions in one walk rather than looked up for every dispatcher and class: a
	 * build pays for the entries there are, not for dispatchers times classes. An entry belongs to the dispatcher copied the same
	 * way (`IrFunction.copyPath`). They are added in dispatcher order, then class order.
	 */
	public function new(program:IrProgram) {
		var dispatchers:Array<IrFunction> = [],
			dispatcherAt:Map<String, Int> = [],
			classEntries:Array<{entry:IrFunction, dispatch:String, object:String}> = [];
		for (fn in program.functions) {
			var dispatch = IrTypedDispatch.dispatcherOf(fn.kind);
			if (dispatch != null) {
				if (fn.arguments.length == 0) throw new InternalError("Typed dispatcher has no receiver");
				var key = IrFunction.copyPath(fn.kind) + dispatch;
				if (dispatcherAt.exists(key))
					throw new InternalError('Two copies of typed dispatcher "$dispatch" in one ABI: "${fn.name}"');
				dispatcherAt.set(key, dispatchers.length);
				dispatchers.push(fn);
				continue;
			}
			var entry = IrTypedDispatch.entryOf(fn.kind);
			if (entry != null)
				classEntries.push({
					entry: fn,
					dispatch: IrFunction.copyPath(fn.kind) + entry.dispatch,
					object: entry.object
				});
		}
		if (dispatchers.length == 0 || classEntries.length == 0) return;
		var objectAt:Map<String, Int> = [];
		for (index in 0...program.objects.length) {
			var object = program.objects[index];
			if (!object.isValue) objectAt.set(object.name, index);
		}
		var found:Array<{dispatcher:Int, object:Int, entry:IrFunction}> = [];
		for (entry in classEntries) {
			var dispatcher = dispatcherAt.get(entry.dispatch), object = objectAt.get(entry.object);
			if (dispatcher != null && object != null)
				found.push({dispatcher: dispatcher, object: object, entry: entry.entry});
		}
		found.sort((a, b) -> a.dispatcher != b.dispatcher ? a.dispatcher - b.dispatcher : a.object - b.object);
		var at = 0;
		while (at < found.length) {
			var dispatcher = found[at].dispatcher,
				fn = dispatchers[dispatcher],
				key = "$typed-method:" + fn.name.length + ":" + fn.name + ":"
					+ compiler.ir.IrTypeIdentity
					.listText([for (i in 1...fn.arguments.length) fn.arguments[i].type])
					+ ":"
					+ compiler.ir.IrTypeIdentity.text(fn.result);
			while (at < found.length && found[at].dispatcher == dispatcher) {
				var entry = found[at].entry, objectName = program.objects[found[at].object].name;
				at++;
				if (!IrVerifier.sameType(entry.result, fn.result) || entry.arguments.length != fn.arguments.length
					|| !IrVerifier.sameType(entry.arguments[0].type, Dyn))
					throw new InternalError('Invalid private typed method entry "${entry.name}"');
				for (i in 1...fn.arguments.length) if (!IrVerifier.sameType(entry.arguments[i].type,
					fn.arguments[i].type))
					throw new InternalError('Wrong private typed method argument $i in "${entry.name}"');
				var methods = entries.get(objectName);
				if (methods == null) entries.set(objectName, methods = []);
				methods.push({name: key, functionName: entry.symbol});
			}
			keys.set(fn.symbol.symbolId(), key);
		}
	}
}
