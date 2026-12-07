package compiler.hl.lower;

import compiler.core.InternalError;
import compiler.ir.model.Ir;
import compiler.ir.model.IrFunction;
import compiler.ir.passes.objects.IrTypedDispatch;
import compiler.ir.verify.IrVerifier;

/**
 * The typed method tables of the classes a typed dispatcher (`IrTypedDispatch`) reaches, interface or class: class-owned private
 * entries, found by the receiver's class in constant time; source methods and interface views retain their semantic ABI.
 */
@:nullSafety(Strict)
class HlTypedMethodTables {
	public static inline final SLOT_NATIVE = "__hl_typed_method_slot";
	public static inline final ENTRY_NATIVE = "__hl_typed_method_entry";
	public static inline final SLOT_TYPE = "haxeon_typed_method_slot";
	public static inline final ENTRY_TYPE = "haxeon_typed_method";
	public final keys:Map<String, String> = [];
	public final entries:Map<String, Array<IrObjectMethod>> = [];

	/** The tables of `program`, whose functions are found by number in `column`, the session's when it keeps one. */
	public function new(program:IrProgram, ?column:compiler.ir.pipeline.IrFunctionIndex.IrFunctionColumn) {
		var functions = new compiler.ir.pipeline.IrFunctionIndex("hl-typed-methods", program.functions, column);
		for (fn in program.functions) if (IrTypedDispatch.isDispatchEntry(fn.name)) {
			if (fn.arguments.length == 0) throw new InternalError("Typed dispatcher has no receiver");
			var logical = IrTypedDispatch.originalEntryName(fn.name);
			var prefix = fn.name.substr(0, fn.name.length - logical.length),
				key = "$typed-method:" + fn.name.length + ":" + fn.name + ":"
					+ compiler.ir.model.IrTypeIdentity
					.listText([for (i in 1...fn.arguments.length) fn.arguments[i].type])
					+ ":"
					+ compiler.ir.model.IrTypeIdentity.text(fn.result),
				found = false;
			for (object in program.objects) if (!object.isValue) {
				var name = prefix + IrTypedDispatch.adapterName(logical, object.name),
					entry = functions.find(name);
				if (entry == null) continue;
				if (!IrVerifier.sameType(entry.result, fn.result) || entry.arguments.length != fn.arguments.length
					|| !IrVerifier.sameType(entry.arguments[0].type, Dyn))
					throw new InternalError('Invalid private typed method entry "$name"');
				for (i in 1...fn.arguments.length) if (!IrVerifier.sameType(entry.arguments[i].type,
					fn.arguments[i].type))
					throw new InternalError('Wrong private typed method argument $i in "$name"');
				var methods = entries.get(object.name);
				if (methods == null) entries.set(object.name, methods = []);
				methods.push({name: key, functionName: compiler.ir.model.IrSymbol.of(name)});
				found = true;
			}
			if (found) keys.set(fn.name, key);
		}
	}
}
