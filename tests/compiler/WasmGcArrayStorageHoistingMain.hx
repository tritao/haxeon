import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.WasmValidator;
import compiler.backend.wasm.gc.WasmGcArrayStorageHoisting;
import compiler.backend.wasm.gc.WasmGcTypePlan;

/**
 * An array's storage is loaded before a loop only where nothing the loop can run again may replace it, and the module
 * still validates.
 */
class WasmGcArrayStorageHoistingMain {
	static function main():Void {
		var module = new WasmModule("array-storage"),
			storage = module.addType({
				finalType: true,
				supertypes: [],
				composite: Array({type: Value(I32), mutable: true})
			}),
			baseWrapper = module.addType({
				finalType: false,
				supertypes: [],
				composite: Struct([
					{type: Value(I32), mutable: true},
					{type: Value(I32), mutable: true}
				])
			}),
			wrapper = module.addType({
				finalType: true,
				supertypes: [baseWrapper],
				composite: Struct([
					{type: Value(I32), mutable: true},
					{type: Value(I32), mutable: true},
					{type: Value(Ref({nullable: false, heap: Type(storage)})), mutable: true}
				])
			}),
			array:WasmValueType = Ref({nullable: true, heap: Type(baseWrapper)}),
			typedArray:WasmValueType = Ref({nullable: true, heap: Type(wrapper)}),
			nothing:WasmFunctionType = {parameters: [], results: []},
			reader:WasmFunctionType = {parameters: [array, I32], results: []},
			typedReader:WasmFunctionType = {parameters: [typedArray, I32], results: []},
			imported:Int = module.addImport("host", "call", nothing);
		function add(name:String, type:WasmFunctionType, body:Array<WasmInstruction>):Int
			return module.addFunction(new WasmFunction(name, type, [], body));
		var replace:Array<WasmInstruction> = [
			LocalGet(0),
			RefCast({nullable: false, heap: Type(wrapper)}),
			I32Const(1),
			ArrayNewDefault(storage),
			StructSet(wrapper, WasmGcTypePlan.arrayDataFieldIndex())
		],
			replacing = add("replacing", {parameters: [array], results: []}, replace),
			fails = add("fails", {parameters: [array], results: []}, replace.concat([Unreachable])),
			quiet = add("quiet", nothing, [Nop]),
			indirect = add("through", nothing, [Call(quiet), Call(imported)]);
		var read:Array<WasmInstruction> = [
			LocalGet(0),
			RefCast({nullable: false, heap: Type(wrapper)}),
			StructGet(wrapper, WasmGcTypePlan.arrayDataFieldIndex()),
			LocalGet(1),
			ArrayGet(storage),
			Drop
		];
		var typedRead:Array<WasmInstruction> = [
			LocalGet(0),
			StructGet(wrapper, WasmGcTypePlan.arrayDataFieldIndex()),
			LocalGet(1),
			ArrayGet(storage),
			Drop
		];
		/** A loop that reads the array and runs `extra`, and the number of casts/loads left inside it. */
		function looping(name:String, extra:Array<WasmInstruction>):Int
			return add(name, reader, [Loop(null)].concat(read).concat(extra).concat([LocalGet(1), BrIf(0), End]));
		var call = [LocalGet(0), Call(replacing)],
			failing = [LocalGet(0), Call(fails)],
			cases:Array<{index:Int, hoisted:Bool, name:String}> = [];
		function expect(name:String, hoisted:Bool, extra:Array<WasmInstruction>):Void
			cases.push({index: looping(name, extra), hoisted: hoisted, name: name});
		expect("reads", true, []);
		expect("quiet call", true, [Call(quiet)]);
		expect("stores storage", false, replace);
		expect("call replaces", false, call);
		expect("host call", false, [Call(imported)]);
		expect("call reaches host", false, [Call(indirect)]);
		expect("call never returns", true, failing);
		expect("never returns under a handler", false, [Block(null), TryTable(null, [CatchAll(0)])].concat(failing)
			.concat([End, End]));
		expect("writes the array", false, [LocalGet(0), LocalSet(0)]);
		expect("leaving arm replaces", true, [LocalGet(1), If(null)].concat(call).concat([Return, End]));
		expect("staying arm replaces", false, [LocalGet(1), If(null)].concat(call).concat([End]));
		expect("arm repeats after replacing", false, [LocalGet(1), If(null)].concat(call).concat([Br(1), End]));
		var typedCase = add("typed reads", typedReader,
			[Loop(null)].concat(typedRead).concat([LocalGet(1), BrIf(0), End]));
		WasmGcArrayStorageHoisting.run(module, baseWrapper);
		WasmValidator.validate(module);
		for (test in cases) {
			var body = module.functions[test.index - module.imports.length].body,
				depth = 0,
				inLoop = false,
				loads = 0;
			for (instruction in body)
				switch instruction {
					case Loop(_):
						inLoop = true;
						depth = 1;
					case Block(_) | If(_) | TryTable(_, _) if (inLoop): depth++;
					case End if (inLoop):
						if (--depth == 0)
							inLoop = false;
					case StructGet(type, field) if (inLoop && type == wrapper
						&& field == WasmGcTypePlan.arrayDataFieldIndex()):
						loads++;
					default:
				}
			if (loads != (test.hoisted ? 0 : 1))
				throw 'Wrong hoisting of "${test.name}": $body';
		}
		var typedBody = module.functions[typedCase - module.imports.length].body,
			typedInLoop = false,
			typedDepth = 0,
			typedLoads = 0;
		for (instruction in typedBody)
			switch instruction {
				case Loop(_):
					typedInLoop = true;
					typedDepth = 1;
				case Block(_) | If(_) | TryTable(_, _) if (typedInLoop): typedDepth++;
				case End if (typedInLoop):
					if (--typedDepth == 0)
						typedInLoop = false;
				case StructGet(type, field) if (typedInLoop && type == wrapper
					&& field == WasmGcTypePlan.arrayDataFieldIndex()):
					typedLoads++;
				default:
			}
		if (typedLoads != 0)
			throw 'Wrong hoisting of "typed reads": $typedBody';
		println("PASS: array storage is hoisted only out of loops that keep it");
	}
}
