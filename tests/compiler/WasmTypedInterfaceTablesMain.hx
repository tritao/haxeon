import compiler.backend.wasm.WasmEncoder;
import compiler.backend.wasm.WasmModule;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModuleSupport;
import compiler.backend.wasm.WasmTypeIdPlan;
import compiler.backend.wasm.WasmTypes;
import compiler.backend.wasm.runtime.WasmTypedInterfaceTables;
import compiler.core.DynamicJson;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Provides.ProviderOperations;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.passes.objects.IrTypedDispatch;
import platform.HostFiles;
import platform.ProcessStatus;

class WasmTypedInterfaceTablesMain {
	/** An IR function named `name` declaring `kind`, which the tables read for what each Wasm function of its name is. */
	static function declared(name:String, receiver:IrType, kind:IrFunctionKind):IrFunction {
		var builder = new IrBuilder();
		builder.argument("receiver", receiver);
		builder.returnValue(builder.constInt(0));
		return builder.finish(name, I32, kind);
	}

	static function main():Void {
		for (gc in [false, true]) {
			var module = new WasmModule(),
				classes = [for (i in 0...128) 'Implementation$i'],
				functions:Map<String, Int>= [],
				dispatch = IrTypedDispatch.callName("Reader", "read", [], I32);
			var root = module.addType({
				finalType: false,
				supertypes: [],
				composite: Struct([{type: Value(I32), mutable: true}])
			});
			var receiver:WasmValueType = gc ? Ref({nullable: true, heap: Any}) : I32;
			var signature:WasmFunctionType = {parameters: [receiver], results: [I32]};
			var program = new IrProgram("main");
			program.functions.push(declared(dispatch, Virtual(SymbolTable.intern("Reader")),
				Provider(Virtual(SymbolTable.intern("Reader")),
				ProviderOperations.detailed(ProviderOperation.DynamicDispatch, dispatch))));
			function entryKind(name:String):IrFunctionKind
				return Provider(Obj(SymbolTable.intern(name)),
					ProviderOperations.detailed(ProviderOperation.TypedDispatchEntry, dispatch));
			functions.set(dispatch, module.addFunction(new WasmFunction(dispatch, signature, [], [
				I32Const(-100),
				Return
			])));
			for (name in classes) {
				var entry = IrTypedDispatch.adapterName(dispatch, name);
				program.functions.push(declared(entry, Dyn, entryKind(name)));
				// Distinct reference-type records must canonicalize to the same ABI.
				var parameter:WasmValueType = gc ? Ref({nullable: true, heap: Any}) : I32;
				functions.set(entry, module.addFunction(new WasmFunction(entry, {
					parameters: [parameter],
					results: [I32]
				}, [], [
					I32Const(42),
					Return
				])));
			}
			var invalid = IrTypedDispatch.adapterName(dispatch, "InvalidSignature");
			program.functions.push(declared(invalid, Dyn, entryKind("InvalidSignature")));
			functions.set(invalid,
				module.addFunction(new WasmFunction(invalid, {parameters: [receiver], results: [I64]}, [], [
					I64Const(0),
					Return
				])));
			module.runtimeTypeIds =
				new WasmTypeIdPlan([for (name in classes.concat(["InvalidSignature"])) Obj(SymbolTable.intern(name))]);
			var slots = WasmModuleSupport.buildTableSlots(module, functions);
			WasmTypedInterfaceTables.lower(module, program, functions, slots, gc ? root : null);
			var query:Null<WasmFunction>= null;
			for (fn in module.functions) if (fn.name.startsWith("$typed-interface-table:")) query = fn;
			if (query == null) throw "No static class table was generated";
			var standalone = new WasmModule();
			standalone.addFunction(query);
			standalone.exports.push({name: "lookup", functionIndex: 0});
			var path = 'out/typed-method-table-${gc?"gc":"linear"}.wasm';
			HostFiles.writeBytes(path, WasmEncoder.encode(standalone));
			var expected = [for (name in classes) {
				id: module.runtimeTypeId(Obj(SymbolTable.intern(name))),
				slot: slots.get(IrTypedDispatch.adapterName(dispatch, name))
			}];
			var cases = DynamicJson.stringify(expected),
				missing = module.runtimeTypeId(Obj(SymbolTable.intern("InvalidSignature")));
			var js =
				'const e=new WebAssembly.Instance(new WebAssembly.Module(require("fs").readFileSync(process.argv[1])),{}).exports;const cases=$cases;for(const x of cases)if(e.lookup(x.id)!==x.slot)throw Error("Wrong slot "+x.id);if(e.lookup($missing)!==-1)throw Error("Wrong ABI accepted");const ids=new Set(cases.map(x=>x.id));for(let i=0;i<10000;i++)if(!ids.has(i)&&e.lookup(i)!==-1)throw Error("Unknown class accepted "+i);';
			var status = ProcessStatus.run("node", ["-e", js, path]);
			HostFiles.deleteFile(path);
			if (status != 0) throw "Static typed class table failed";
		}
		println("PASS: typed class tables check complete IDs and canonical signatures for scalar and GC reference receivers");
	}
}
