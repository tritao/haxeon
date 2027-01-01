package compiler.backend.c;

import compiler.backend.hl.lower.HlLoweringDecisions;
import compiler.backend.hl.lower.HlTypedMethodTables;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrNative;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.IrArrayNatives;
import compiler.ir.IrOpcode;
import compiler.ir.IrTypeTools;
import compiler.ir.passes.objects.IrTypedDispatch;

/**
 * Explicit runtime native contract for the C/AOT backend (`CFunctionLower`, `CModule`).
 *
 * Ensures every synthesized runtime helper that the C backend requests via `CModule.requireSlot` is present in
 * `program.natives` with its exact library, symbol, and signature *before* `HlModuleAssembler` runs. This keeps the C backend
 * self-contained so future HashLink opcode additions in `HlNativeLower` cannot silently drop a native slot that C lowering
 * still depends on.
 *
 * Natives that are already registered in `program.natives` are left untouched (zero duplicates, zero slot churn).
 */
class CRuntimeNatives {
	/**
	 * Adds any missing synthesized runtime natives required by `program` to `program.natives`.
	 * Returns the number of natives added (0 when every required native was already present).
	 */
	public static function ensure(program:IrProgram):Int {
		var known = new SymbolMap<Bool>();
		for (native in program.natives)
			known.set(SymbolTable.intern(native.name), true);
		var added:Array<IrNative> = [];
		function add(name:String, arguments:Array<IrType>, result:IrType, ?library:String,
				?symbol:String):Void {
			var id = SymbolTable.intern(name);
			if (known.exists(id))
				return;
			known.set(id, true);
			added.push({
				name: name,
				library: library ?? "haxeon_runtime",
				symbol: symbol ?? name,
				arguments: arguments,
				result: result
			});
		}
		var accesses = new compiler.backend.hl.lower.HlLoweringDecisions.ValueArrayAccessSymbols();
		var hasTypedDispatch = false, hasBlockingDirectC = false;
		for (native in program.cNatives)
			if (native.blocking && HlLoweringDecisions.directCNative(native) != null) {
				hasBlockingDirectC = true;
				break;
			}
		if (hasBlockingDirectC)
			add(HlLoweringDecisions.BLOCKING_NATIVE, [IrType.Bool], IrType.Void, "std", "blocking");
		for (fn in program.functions) {
			if (!hasTypedDispatch && IrTypedDispatch.isDispatcher(fn.kind)) {
				hasTypedDispatch = true;
				var slotType = IrType.Abstract(SymbolTable.intern(HlTypedMethodTables.SLOT_TYPE));
				var entryType = IrType.Abstract(SymbolTable.intern(HlTypedMethodTables.ENTRY_TYPE));
				add(HlTypedMethodTables.SLOT_NATIVE, [IrType.TypeRef], slotType, "std", "typed_method_slot");
				add(HlTypedMethodTables.ENTRY_NATIVE, [IrType.Dyn, slotType], entryType, "std", "typed_method_entry");
			}
			var body = fn.body;
			if (body == null)
				continue;
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					switch body.opcode(row) {
						case IrOpcode.NewArray:
							var element = switch body.valueType(body.output(row)) {
								case Array(e): e;
								default: IrType.Dyn;
							};
							var kind = IrArrayNatives.kindOf(element);
							if (kind == "i8" || kind == "u8" || kind == "i16" || kind == "u16" || kind == "u32"
								|| kind == "u64" || kind == "bytes")
								add("__array_alloc_" + kind, [IrType.I32], IrType.Array(element));
							else
								addTypeValueNatives(element, add);
						case IrOpcode.TypeValue:
							addTypeValueNatives(body.typeOperand(row), add);
						case IrOpcode.IteratorNew:
							add("__iterator_new", [IrType.Dyn], IrType.Abstract(IrTypeTools.HX_ITERATOR));
						case IrOpcode.IteratorHasNext:
							add("__iterator_has_next", [IrType.Abstract(IrTypeTools.HX_ITERATOR)], IrType.Bool);
						case IrOpcode.IteratorNext:
							var next = HlLoweringDecisions.iteratorNextNative(body.valueType(body.output(row)));
							add(next.name, [IrType.Abstract(IrTypeTools.HX_ITERATOR)], next.result);
						case IrOpcode.CallClosure:
							switch body.valueType(body.operand(row, 0)) {
								case IrType.Dyn: add("__reflect_is_function", [IrType.Dyn], IrType.Bool);
								default:
							}
						case IrOpcode.Unreachable:
							add("__unreachable", [], IrType.Void);
						case IrOpcode.Call if (accesses.isInline(body, row)):
							add(HlLoweringDecisions.VALUE_ARRAY_HEADER_TYPE, [], IrType.TypeRef);
							add(HlLoweringDecisions.VALUE_ARRAY_FORWARD_TYPE, [], IrType.TypeRef);
						default:
					}
					row = body.nextRow(row);
				}
			}
		}
		if (added.length == 0)
			return 0;
		var next = program.natives.copy();
		for (native in added)
			next.push(native);
		program.natives = next;
		return added.length;
	}

	static function addTypeValueNatives(type:IrType,
			add:(name:String, arguments:Array<IrType>, result:IrType, ?library:String, ?symbol:String) -> Void):Void {
		var nested = HlLoweringDecisions.nestedArrayElement(type);
		while (nested != null) {
			add(HlLoweringDecisions.ARRAY_TYPE_OF, [IrType.TypeRef], IrType.TypeRef);
			type = nested;
			nested = HlLoweringDecisions.nestedArrayElement(type);
		}
		var sizedNative = HlLoweringDecisions.sizedElementTypeNative(type);
		if (sizedNative != null)
			add(sizedNative, [], IrType.TypeRef);
	}
}
