import compiler.backend.wasm.WasmEncoder;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.WasmValidator;
import compiler.backend.wasm.incremental.WasmBodyDecoder;
import compiler.backend.wasm.lower.WasmOptimizer;

/**
 * A `ref.test` of a value its producer already types is answered at compile time, and an integer comparison that only
 * feeds `i32.eqz` is written as the opposite one, which a stored body reads back.
 */
class WasmGcKnownTypeTestMain {
	static function main():Void {
		knownTests();
		negatedComparisons();
		selectAndSignedTruncation();
		println("PASS: proven type tests are dropped and negated comparisons survive a stored body");
	}

	static function knownTests():Void {
		var module = new WasmModule("known-tests"),
			box = module.addType({finalType: true, supertypes: [], composite: Struct([])}),
			other = module.addType({
				finalType: true,
				supertypes: [],
				composite: Struct([{type: Value(I32), mutable: true}])
			}),
			boxed:WasmValueType = Ref({nullable: false, heap: Type(box)}),
			anything:WasmValueType = Ref({nullable: true, heap: Any}),
			made = module.addFunction(new WasmFunction("made", {parameters: [], results: [boxed]}, [],
				[StructNewDefault(box), Return]));
		function testing(name:String, expected:Int):Int
			return module.addFunction(new WasmFunction(name, {parameters: [], results: [I32]}, [{type: anything}], [
				Call(made),
				LocalSet(0),
				LocalGet(0),
				RefTest({nullable: false, heap: Type(expected)}),
				Return
			]));
		var proven = testing("proven", box), unproven = testing("unproven", other);
		WasmOptimizer.optimizeModule(module);
		WasmValidator.validate(module);
		function tests(index:Int):Int {
			var count = 0;
			for (instruction in module.functions[index - module.imports.length].body)
				switch instruction {
					case RefTest(_): count++;
					default:
				}
			return count;
		}
		if (tests(proven) != 0)
			throw 'A test the call result satisfies was kept: ${module.functions[proven - module.imports.length].body}';
		if (tests(unproven) != 1)
			throw 'A test nothing proves was dropped: ${module.functions[unproven - module.imports.length].body}';
	}

	static function negatedComparisons():Void {
		var comparisons:Array<WasmInstruction> = [
			I32Eq,
			I32LtS,
			I32LeS,
			I32LtU,
			I32LeU,
			I64Eq,
			I64LtS,
			I64LeS,
			I64LtU,
			I64LeU
		];
		var type:WasmFunctionType = {parameters: [I32, I64], results: []};
		for (comparison in comparisons) {
			var wide = switch comparison {
				case I64Eq | I64LtS | I64LeS | I64LtU | I64LeU: 1;
				default: 0;
			};
			var fn = new WasmFunction("negated", type, [], [LocalGet(wide), LocalGet(wide), comparison, I32Eqz, Drop]),
				written = WasmEncoder.encodeFunctionBody(fn),
				again = WasmEncoder.encodeFunctionBody(WasmBodyDecoder.decode("negated", type, written));
			// No locals, two reads, the one comparison, `drop` and `end`.
			if (written.length != 8)
				throw 'A negated $comparison takes ${written.length} bytes';
			if (again.compare(written) != 0)
				throw 'A negated $comparison is not read back as written';
		}
	}

	static function selectAndSignedTruncation():Void {
		var selectType:WasmFunctionType = {parameters: [I32, I32, I32], results: [I32]};
		var plainSelect = new WasmFunction("plain_select", selectType, [],
			[LocalGet(0), LocalGet(1), LocalGet(2), Select, Return]);
		var writtenSelect = WasmEncoder.encodeFunctionBody(plainSelect),
			decodedSelect = WasmBodyDecoder.decode("plain_select", selectType, writtenSelect),
			againSelect = WasmEncoder.encodeFunctionBody(decodedSelect);
		if (againSelect.compare(writtenSelect) != 0)
			throw 'Plain Select did not survive WasmBodyDecoder round-trip';

		var mixedType:WasmFunctionType = {parameters: [F64, F64, I32], results: [I32]};
		var mixed = new WasmFunction("select_and_trunc", mixedType, [], [
			LocalGet(0),
			LocalGet(1),
			LocalGet(2),
			Select,
			I32FromF64,
			LocalGet(0),
			I64FromF64,
			I32WrapI64,
			I32Add,
			Return
		]);
		var writtenMixed = WasmEncoder.encodeFunctionBody(mixed),
			decodedMixed = WasmBodyDecoder.decode("select_and_trunc", mixedType, writtenMixed),
			againMixed = WasmEncoder.encodeFunctionBody(decodedMixed);
		if (againMixed.compare(writtenMixed) != 0)
			throw 'Combined Select + signed truncation did not survive WasmBodyDecoder round-trip';
	}
}
