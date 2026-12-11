package compiler.backend.hl.lower;

import compiler.core.InternalError;
import compiler.ir.model.Ir;
import compiler.ir.model.IrFunction;
import compiler.ir.passes.objects.IrTypedDispatch;
import compiler.ir.verify.IrVerifier;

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
	public final keys:Map<String, String> = [];
	public final entries:Map<String, Array<IrObjectMethod>> = [];

	/**
	 * The tables of `program`. Each private entry's name holds its dispatcher and its class (`IrTypedDispatch.adapterName`), so
	 * the entries are read off the functions in one walk rather than looked up for every dispatcher and class: a build pays for
	 * the entries there are, not for dispatchers times classes. They are added in dispatcher order, then class order.
	 */
	public function new(program:IrProgram) {
		var dispatchers:Array<IrFunction> = [],
			dispatcherAt:Map<String, Int> = [],
			adapters:Array<{entry:IrFunction, original:String}> = [];
		for (fn in program.functions) {
			var original = IrTypedDispatch.originalEntryName(fn.name);
			if (StringTools.startsWith(original, IrTypedDispatch.PREFIX)) {
				if (fn.arguments.length == 0) throw new InternalError("Typed dispatcher has no receiver");
				dispatcherAt.set(fn.name, dispatchers.length);
				dispatchers.push(fn);
			} else if (StringTools.startsWith(original, IrTypedDispatch.ADAPTER_PREFIX))
				adapters.push({entry: fn, original: original});
		}
		if (dispatchers.length == 0 || adapters.length == 0) return;
		var objectAt:Map<String, Int> = [];
		for (index in 0...program.objects.length) {
			var object = program.objects[index];
			if (!object.isValue) objectAt.set(object.name, index);
		}
		var found:Array<{dispatcher:Int, object:Int, entry:IrFunction}> = [];
		for (adapter in adapters) {
			var parts = IrTypedDispatch.adapterParts(adapter.original);
			if (parts == null) continue;
			// An entry carries its dispatcher's ABI prefix.
			var name = adapter.entry.name,
				dispatcher = dispatcherAt.get(name.substr(0, name.length - adapter.original.length) + parts.dispatch),
				object = objectAt.get(parts.object);
			if (dispatcher != null && object != null)
				found.push({dispatcher: dispatcher, object: object, entry: adapter.entry});
		}
		found.sort((a, b) -> a.dispatcher != b.dispatcher ? a.dispatcher - b.dispatcher : a.object - b.object);
		var at = 0;
		while (at < found.length) {
			var dispatcher = found[at].dispatcher,
				fn = dispatchers[dispatcher],
				key = "$typed-method:" + fn.name.length + ":" + fn.name + ":"
					+ compiler.ir.model.IrTypeIdentity
					.listText([for (i in 1...fn.arguments.length) fn.arguments[i].type])
					+ ":"
					+ compiler.ir.model.IrTypeIdentity.text(fn.result);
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
				methods.push({name: key, functionName: compiler.ir.model.IrSymbol.of(entry.name)});
			}
			keys.set(fn.name, key);
		}
	}
}
