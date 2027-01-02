import compiler.backend.wasm.WasmEncoder;
import compiler.backend.wasm.WasmIndexPlan;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.lower.WasmBodyScratch;
import compiler.backend.wasm.lower.WasmExceptionLowering;
import compiler.backend.wasm.lower.WasmFailureOutlining;
import compiler.backend.wasm.lower.WasmOptimizer;
import platform.HostFiles;
import platform.ProcessStatus;
import std.bytes.Bytes;
import std.process.Environment;

/**
 * Local compaction preserves live values, keeps trapping computations, and keeps a value on the stack only across
 * instructions that leave the stack as they found it.
 */
class WasmLocalCompactionMain {
	/** Compacts `body`, whose only callee (function 0, `main`) takes and returns one i32. */
	static function compactBody(body:Array<WasmInstruction>, locals:Array<WasmLocal>, parameters:Int)
		return WasmOptimizer.compactLocals(body, locals, parameters, new WasmBodyScratch(),
			_ -> ({parameters: [I32], results: [I32]}:WasmFunctionType));

	/**
	 * The passes over a whole module: fields set right after an object is made become its `struct.new`, a load does not move past a
	 * store it could see, a dead load gives way to the next one, equal failures share a function, and a release module leaves out
	 * what nothing uses.
	 */
	static function wholeModule():Bytes {
		var module = new WasmModule("whole-module"),
			unused = module.addType({
				finalType: true,
				supertypes: [],
				composite: Struct([{type: Value(I64), mutable: true}])
			}),
			record = module.addType({
				finalType: true,
				supertypes: [],
				composite: Struct([
					{type: Value(I32), mutable: true},
					{type: Value(I32), mutable: true},
					{type: Value(F64), mutable: true}
				])
			}),
			unary:WasmFunctionType = {parameters: [I32], results: [I32]},
			object:WasmLocal = {type: Ref({nullable: true, heap: Type(record)})};
		function add(name:String, type:WasmFunctionType, locals:Array<WasmLocal>, body:Array<WasmInstruction>,
				exported:Bool = true):Int {
			var index:Int = module.addFunction(new WasmFunction(name, type, locals, body));
			if (exported)
				module.exports.push({name: name, functionIndex: index});
			return index;
		}
		add("unused", {parameters: [], results: []}, [object], [StructNewDefault(unused), Drop], false);
		var raise = add("raise", {parameters: [I32, I32], results: []}, [], [Unreachable], false);
		var construct = add("construct", unary, [object], [
			StructNewDefault(record), LocalSet(1),
			LocalGet(1), LocalGet(0), StructSet(record, 0),
			LocalGet(1), F64Const(3.0), StructSet(record, 2),
			LocalGet(1), StructGet(record, 0), LocalGet(1), StructGet(record, 1), I32Add,
			LocalGet(1), StructGet(record, 2), I32FromF64, I32Add, Return
		]);
		var clobbered = add("clobbered", unary, [object, {type: I32}], [
			LocalGet(0), I32Const(1), F64Const(0.0), StructNew(record), LocalSet(1),
			LocalGet(1), StructGet(record, 0), LocalSet(2),
			LocalGet(1), I32Const(900), StructSet(record, 0),
			LocalGet(1), StructGet(record, 0), LocalGet(2), I32Sub, Return
		]);
		var dead = add("dead", unary, [object], [
			LocalGet(0), If(null), LocalGet(0), LocalGet(0), F64Const(0.0), StructNew(record), LocalSet(1), End,
			LocalGet(1), StructGet(record, 0), Drop,
			LocalGet(1), StructGet(record, 2), Drop,
			LocalGet(1), StructGet(record, 1), Return
		]);
		add("constants", {parameters: [I32], results: [F64]}, [{type: F64}], [
			F64Const(-0.0), LocalSet(1),
			Loop(null),
			LocalGet(1), F64Const(64.0), F64Add, LocalSet(1),
			LocalGet(0), I32Const(1), I32Sub, LocalTee(0), BrIf(0),
			End,
			LocalGet(1), F64Const(-134217727.0), F64Add, F64Const(134217728.0), F64Add, F64Const(0.25), F64Add, Return
		]);
		add("negativeZero", {parameters: [], results: [F64]}, [], [F64Const(1.0), F64Const(-0.0), F64Div, Return]);
		for (limit in 0...8)
			add("check" + limit, unary, [], [
				LocalGet(0), I32Const(limit), I32LtS, If(null), I32Const(7), I32Const(70000), Call(raise), Unreachable,
				End,
				LocalGet(0), I32Const(limit), I32Sub, Return
			]);
		WasmOptimizer.compactAndOptimizeModule(module);
		function has(index:Int, matches:(WasmInstruction) -> Bool):Bool
			return (module.functionAt(index).body).any(matches);
		if (has(construct, i -> i.match(StructSet(_, _))) || !has(construct, i -> i.match(StructNew(_))))
			throw 'Field stores were not folded into struct.new: ${module.functionAt(construct).body}';
		if (!has(clobbered, i -> i.match(StructSet(_, _))))
			throw 'A field store was lost: ${module.functionAt(clobbered).body}';
		if ((module.functionAt(dead).body).count(i -> i.match(StructGet(_, _))) != 1)
			throw 'Dead loads were not removed: ${module.functionAt(dead).body}';
		var before:Int = module.functionCount();
		WasmFailureOutlining.run(module);
		if (module.functionCount() != before + 1)
			throw 'Expected one shared failure, got ${module.functionCount() - before}';
		var plan = new WasmIndexPlan(module), written = 0;
		for (group in plan.types)
			switch group {
				case Single(_): written++;
				case RecGroup(members): written += members.length;
			}
		if (plan.functions.length != module.functions.length - 1 || written >= module.typeCount())
			throw 'Unused functions or types were kept: ${plan.functions.length} functions, $written types';
		return WasmEncoder.encode(module, null, plan);
	}

	/**
	 * `dropRedundantChecks` preserves null checks across `block` early-branch exits, `if`/`else` `br 0` exits,
	 * `try`/`catch` and `try_table` exception handlers, loops containing `try`, and `local.tee` + `ref.is_null` +
	 * `br_if`, while still folding genuinely dominated `ref.is_null` checks.
	 */
	static function redundantCheckDataflow():Bytes {
		var module = new WasmModule("redundant-check-dataflow"),
			record = module.addType({
				finalType: true,
				supertypes: [],
				composite: Struct([{type: Value(I32), mutable: true}])
			}),
			unary:WasmFunctionType = {parameters: [I32], results: [I32]},
			refType:WasmValueType = Ref({nullable: true, heap: Type(record)}),
			object:WasmLocal = {type: refType};
		module.exceptionTagType = module.typeIndex({parameters: [I32], results: []});
		function add(name:String, locals:Array<WasmLocal>, body:Array<WasmInstruction>):Int {
			var index:Int = module.addFunction(new WasmFunction(name, unary, locals, body));
			module.exports.push({name: name, functionIndex: index});
			return index;
		}
		// 1. Early `br` from `block` after assigning null, while fallthrough assigns non-null.
		add("blockBrNull", [object], [
			StructNewDefault(record), LocalSet(1),
			Block(null),
			LocalGet(0), I32Eqz, If(null),
			RefNull(Type(record)), LocalSet(1), Br(1),
			End,
			StructNewDefault(record), LocalSet(1),
			End,
			LocalGet(1), RefIsNull, If(I32),
			I32Const(-1),
			Else,
			LocalGet(1), StructGet(record, 0),
			End,
			Return
		]);
		// 2. `try`/`catch`: local mutated to null in `try` before throwing must not stay non-null in `catch`.
		add("tryCatchKills", [object], [
			StructNewDefault(record), LocalSet(1),
			Try(null),
			RefNull(Type(record)), LocalSet(1),
			LocalGet(0), If(null), I32Const(1), Throw(0), End,
			StructNewDefault(record), LocalSet(1),
			Catch(0),
			Drop,
			LocalGet(1), RefIsNull, If(I32),
			I32Const(-2),
			Else,
			LocalGet(1), StructGet(record, 0),
			End,
			Return,
			End,
			LocalGet(1), StructGet(record, 0), Return
		]);
		// 3. `try`/`catch` inside `block`: scope stack stays balanced so inner `br_if` non-null fact does not leak.
		add("tryScopeBalance", [object], [
			Block(null),
			Try(null),
			LocalGet(0), If(null), StructNewDefault(record), LocalSet(1), End,
			Block(null),
			LocalGet(1), RefIsNull, BrIf(0),
			LocalGet(1), StructGet(record, 0), Drop,
			End,
			Catch(0),
			Drop,
			End,
			LocalGet(1), RefIsNull, If(I32), I32Const(-3), Else, I32Const(7), End, Return,
			End,
			I32Const(0), Return
		]);
		// 4. `loop` containing `try`: `End` of `try` must not stop the loop-write kill scan early.
		add("loopWithTryKills", [object], [
			StructNewDefault(record), LocalSet(1),
			Loop(null),
			Try(null), Nop, Catch(0), Drop, End,
			LocalGet(1), RefIsNull, If(null), I32Const(-4), Return, End,
			RefNull(Type(record)), LocalSet(1),
			LocalGet(0), I32Const(1), I32Sub, LocalTee(0), BrIf(0),
			End,
			I32Const(9), Return
		]);
		// 5. `local.tee` + `ref.is_null` + `br_if`: taken branch has null, fallthrough has non-null.
		add("localTeeBrIfNull", [object], [
			Block(null),
			LocalGet(0), If(refType), RefNull(Type(record)), Else, StructNewDefault(record), End,
			LocalTee(1), RefIsNull, BrIf(0),
			I32Const(11), Return,
			End,
			LocalGet(1), RefIsNull, If(I32), I32Const(-5), Else, I32Const(22), End, Return
		]);
		// 6. `try_table` catch branching to outer `block` after mutating local to null.
		add("tryTableCatchKills", [object], [
			StructNewDefault(record), LocalSet(1),
			Block(I32),
			TryTable(null, [Tag(0, 0)]),
			RefNull(Type(record)), LocalSet(1),
			LocalGet(0), If(null), I32Const(1), Throw(0), End,
			StructNewDefault(record), LocalSet(1),
			End,
			I32Const(0), Return,
			End,
			Drop,
			LocalGet(1), RefIsNull, If(I32), I32Const(-6), Else, I32Const(33), End, Return
		]);
		// 7. `if`/`else` with `br 0` exiting `then` with null while `else` keeps non-null.
		add("ifBrZeroNull", [object], [
			StructNewDefault(record), LocalSet(1),
			LocalGet(0), If(null),
			RefNull(Type(record)), LocalSet(1), Br(0),
			Else,
			Nop,
			End,
			LocalGet(1), RefIsNull, If(I32), I32Const(-7), Else, I32Const(44), End, Return
		]);
		// 8. Positive: dominated `ref.is_null` checks on a freshly allocated struct are still eliminated.
		var dominated = add("dominatedCheckRemoved", [object], [
			LocalGet(0), StructNew(record), LocalSet(1),
			Nop,
			LocalGet(1), StructGet(record, 0), Drop,
			LocalGet(1), RefIsNull, If(null), Unreachable, End,
			LocalGet(1), RefIsNull, If(I32), I32Const(-99), Else, LocalGet(1), StructGet(record, 0), End, Return
		]);
		WasmOptimizer.compactAndOptimizeModule(module);
		if (module.functionAt(dominated).body.any(i -> i.match(RefIsNull)))
			throw 'Dominated ref.is_null check was not removed: ${module.functionAt(dominated).body}';
		WasmExceptionLowering.lower(module);
		return WasmEncoder.encode(module);
	}

	/**
	 * A local holding a value the function made (function 0 returns a new reference, function 1 reads one) is cleared at
	 * its last read when a loop that calls or allocates still follows, so a baseline tier that takes every local for a root
	 * can free the value.
	 */
	static function deadReferences():Void {
		var reference:WasmValueType = Ref({nullable: true, heap: Any}),
			one:Array<WasmLocal> = [{type: reference}];
		function compact(body:Array<WasmInstruction>, parameters:Int)
			return WasmOptimizer.compactLocals(body, one, parameters, new WasmBodyScratch(), index -> index == 0
				? ({parameters: [], results: [reference]}:WasmFunctionType)
				: {parameters: [reference], results: [I32]}).body;
		function clears(body:Array<WasmInstruction>):Int {
			var found = 0;
			for (index in 1...body.length)
				if (body[index - 1].match(RefNull(_)) && body[index].match(LocalSet(_)))
					found++;
			return found;
		}
		// Read twice, so it stays in a local: a null test and the use. Then a loop makes more objects.
		var made = compact([
			Call(0), LocalSet(1),
			LocalGet(1), RefIsNull, If(null), Unreachable, End,
			LocalGet(1), Call(1), Drop,
			Loop(null),
			Call(0), Call(1), Drop,
			LocalGet(0), I32Const(1), I32Sub, LocalTee(0), BrIf(0),
			End,
			I32Const(0), Return
		], 1);
		if (clears(made) != 1)
			throw 'A dead object stayed in its local: $made';
		// Made and read by each pass of a loop: cleared before the next one makes another.
		var each = compact([
			Loop(null),
			Call(0), LocalSet(1),
			LocalGet(1), RefIsNull, If(null), Unreachable, End,
			LocalGet(1), Call(1), Drop,
			LocalGet(0), I32Const(1), I32Sub, LocalTee(0), BrIf(0),
			End,
			I32Const(0), Return
		], 1);
		if (clears(each) != 1)
			throw 'A dead object survived into the next pass: $each';
		// A call follows the last read, but no loop: the one value is all the local can hold.
		var straight = compact([
			Call(0), LocalSet(0),
			LocalGet(0), RefIsNull, If(null), Unreachable, End,
			LocalGet(0), Call(1), Drop,
			Call(0), Call(1), Return
		], 0);
		if (clears(straight) != 0)
			throw 'A local was cleared with no loop left to allocate in: $straight';
		// The loop that follows neither calls nor allocates.
		var counting = compact([
			Call(0), LocalSet(1),
			LocalGet(1), RefIsNull, If(null), Unreachable, End,
			LocalGet(1), Call(1), Drop,
			Loop(null),
			LocalGet(0), I32Const(1), I32Sub, LocalTee(0), BrIf(0),
			End,
			I32Const(0), Return
		], 1);
		if (clears(counting) != 0)
			throw 'A local was cleared before a loop that cannot collect: $counting';
		// The loop is over by the last read.
		var after = compact([
			Loop(null),
			Call(0), Call(1), Drop,
			LocalGet(0), I32Const(1), I32Sub, LocalTee(0), BrIf(0),
			End,
			Call(0), LocalSet(1),
			LocalGet(1), RefIsNull, If(null), Unreachable, End,
			LocalGet(1), Call(1), Return
		], 1);
		if (clears(after) != 0)
			throw 'A local was cleared after the last loop: $after';
		// The parameter's value was not made here.
		var passed = compact([
			LocalGet(0), LocalSet(1),
			LocalGet(1), Call(1), Drop, LocalGet(1), Call(1), Drop,
			Call(0), Call(1), Return
		], 1);
		if (clears(passed) != 0)
			throw 'A value made elsewhere was cleared: $passed';
		// Read again by the next pass of the loop.
		var carried = compact([
			Call(0), LocalSet(1),
			Loop(null),
			LocalGet(1), Call(1), Drop,
			LocalGet(0), I32Const(1), I32Sub, LocalTee(0), BrIf(0),
			End,
			I32Const(0), Return
		], 1);
		if (clears(carried) != 0)
			throw 'A value the loop reads again was cleared: $carried';
		// The slot's first value was made here; its second is read out of a global, which holds it still.
		var mixed = compact([
			Loop(null),
			Call(0), LocalSet(1),
			LocalGet(1), RefIsNull, If(null), Unreachable, End,
			LocalGet(1), Call(1), Drop,
			GlobalGet(0), LocalSet(1),
			LocalGet(1), RefIsNull, If(null), Unreachable, End,
			LocalGet(1), Call(1), Drop,
			LocalGet(0), I32Const(1), I32Sub, LocalTee(0), BrIf(0),
			End,
			I32Const(0), Return
		], 1);
		if (clears(mixed) != 1)
			throw 'Only the made value is to be cleared: $mixed';
		// The last read stores the value, and what it is stored in holds it.
		var kept = compact([
			Loop(null),
			Call(0), LocalSet(1),
			LocalGet(1), RefIsNull, If(null), Unreachable, End,
			LocalGet(1), GlobalSet(0),
			LocalGet(0), I32Const(1), I32Sub, LocalTee(0), BrIf(0),
			End,
			I32Const(0), Return
		], 1);
		if (clears(kept) != 0)
			throw 'A stored value was cleared: $kept';
		// Read on the way out of the loop, which no pass follows.
		var leaving = compact([
			Loop(null),
			Call(0), Call(1), Drop,
			LocalGet(0), If(null),
			Call(0), LocalSet(1),
			LocalGet(1), RefIsNull, If(null), Unreachable, End,
			LocalGet(1), Call(1), Return,
			End,
			Br(0),
			End,
			Unreachable
		], 1);
		if (clears(leaving) != 0)
			throw 'A local was cleared on the way out of a loop: $leaving';
	}

	/**
	 * A release module fills only the table slots a reached `call_indirect` could call, by the types an engine tells apart,
	 * and has no table without one.
	 */
	static function tableSlots():Void {
		function build(calls:Bool):WasmModule {
			var module = new WasmModule(),
				nullary:WasmFunctionType = {parameters: [], results: [I32]},
				unary:WasmFunctionType = {parameters: [I32], results: [I32]},
				twins = [for (_ in 0...2) module.addType({finalType: true, supertypes: [], composite: Struct([])})],
				takesFirst:WasmFunctionType = {parameters: [Ref({nullable: true, heap: Type(twins[0])})], results: []},
				takesSecond:WasmFunctionType = {parameters: [Ref({nullable: true, heap: Type(twins[1])})], results: []},
				called = module.addFunction(new WasmFunction("called", unary, [], [LocalGet(0)])),
				uncalled = module.addFunction(new WasmFunction("uncalled", nullary, [], [I32Const(2)])),
				twin = module.addFunction(new WasmFunction("twin", takesSecond, [], [])),
				body:Array<WasmInstruction> = [I32Const(0)];
			if (calls)
				body = [
					RefNull(Type(twins[0])), I32Const(2), CallIndirect(module.typeIndex(takesFirst)), I32Const(1),
					I32Const(0), CallIndirect(module.typeIndex(unary))
				];
			module.exports.push({
				name: "main",
				functionIndex: module.addFunction(new WasmFunction("main", nullary, [], body))
			});
			for (index in [called, uncalled, twin])
				module.tableElements.push(index);
			module.tableMin = 3;
			return module;
		}
		var without = new WasmIndexPlan(build(false)), with = new WasmIndexPlan(build(true));
		if (without.needsTable || without.elementRuns.length != 0 || without.functions.length != 1)
			throw "A table without a call_indirect was kept";
		// The uncalled slot lies in a narrow gap, which repeats a function already in the run.
		if (!with.needsTable || with.functions.length != 3 || with.elementRuns.length != 1
			|| with.elementRuns[0].functions.length != 3
			|| with.elementRuns[0].functions[1] != with.elementRuns[0].functions[0])
			throw 'Unexpected table of ${with.functions.length} functions: ${with.elementRuns}';
		WasmEncoder.encode(build(false), null, without);
		WasmEncoder.encode(build(true), null, with);
	}

	/** A call of a function that only answers a constant gives way to it, and so do the branches the constant decides. */
	static function constantCalls():Void {
		var module = new WasmModule(),
			nullary:WasmFunctionType = {parameters: [], results: [I32]},
			length = module.addFunction(new WasmFunction("length", nullary, [], [I32Const(0)])),
			reader = module.addFunction(new WasmFunction("reader", nullary, [{type: I32}], [
				Call(length), LocalTee(0), If(null), Unreachable, End, LocalGet(0), Return
			]));
		WasmOptimizer.propagateConstantCalls(module);
		var body = module.functionAt(reader).body;
		if (body.any(instruction -> instruction.match(Call(_)) || instruction.match(If(_))
			|| instruction == Unreachable))
			throw 'A constant call was not propagated: $body';
	}

	static function main():Void {
		tableSlots();
		constantCalls();
		deadReferences();
		var locals:Array<WasmLocal> = [{type: I32}, {type: I32}, {type: I32}],
			body:Array<WasmInstruction> = [
				I32Const(5), LocalSet(1), LocalGet(1), LocalGet(0), I32Add, LocalSet(3),
				I32Const(123), LocalSet(2), LocalGet(3), LocalGet(3), I32Add, Return
			],
			trapBody:Array<WasmInstruction> = [I32Const(0), I32Const(0), I32DivS, LocalSet(2), I32Const(42), Return],
			compact = compactBody(body, locals, 1),
			compactTrap = compactBody(trapBody, locals, 0),
			module = new WasmModule("local-compaction");
		if (compact.locals.length != 1 || compactTrap.locals.length != 0)
			throw "Unused local slots were not removed";
		// The unread division can still trap, so it stays, its result dropped.
		if (!compactTrap.body.any(instruction -> instruction.match(I32DivS)))
			throw "A trapping computation was removed";
		var mainType:WasmFunctionType = {parameters: [I32], results: [I32]},
			trapType:WasmFunctionType = {parameters: [], results: [I32]},
			pairType:WasmFunctionType = {parameters: [I32, I32], results: [I32]},
			exceptionBody:Array<WasmInstruction> = [
				I32Const(17), LocalSet(0), Try(null), I32Const(9), Throw(0), Catch(0), LocalSet(1),
				LocalGet(0), LocalGet(1), I32Add, Return, End, I32Const(-1), Return
			],
			pairBody:Array<WasmInstruction> = [
				I32Const(4), LocalSet(2), LocalGet(2), LocalGet(0), I32Add, LocalSet(4),
				I32Const(100), LocalSet(3), LocalGet(4), LocalGet(1), I32Sub, Return
			],
			referenceLocals:Array<WasmLocal> = [
				{
					type: Ref({nullable: true, heap: Any})
				},
				{type: I32}
			],
			referenceBody:Array<WasmInstruction> = [
				I32Const(9),
				LocalSet(1),
				RefNull(Any),
				LocalSet(0),
				LocalGet(0),
				RefIsNull,
				Return
			],
			exception = compactBody(exceptionBody, locals, 0),
			pair = compactBody(pairBody, locals, 2),
			reference = compactBody(referenceBody, referenceLocals, 0),
			// Local 2 is written once and read once with a stack-balanced call and add between: it stays on the stack.
			// Local 3's read comes while a value pushed after its write is still on the stack, so it stays a local.
			acrossBody:Array<WasmInstruction> = [
				LocalGet(0), I32Const(3), I32Mul, LocalSet(2),
				LocalGet(0), Call(0), LocalGet(0), I32Add, LocalSet(1),
				LocalGet(2), LocalGet(1), I32Sub, LocalSet(3),
				LocalGet(1), LocalGet(3), I32Add, Return
			],
			across = compactBody(acrossBody, locals, 1),
			// Local 1 is read with another value above it, so its constant product moves down to the read. Local 2 reads
			// the parameter, which is written before local 2's read, so it stays.
			sinkBody:Array<WasmInstruction> = [
				I32Const(6), I32Const(7), I32Mul, LocalSet(1),
				LocalGet(0), I32Const(7), I32Add, LocalSet(2),
				LocalGet(0), I32Const(100), I32Add, LocalSet(0),
				LocalGet(0), LocalGet(1), I32Sub, LocalGet(2), I32Add, Return
			],
			sink = compactBody(sinkBody, locals, 1);
		if (sink.locals.length != 1)
			throw 'Expected one computation sunk to its read and one kept: ${sink.body}';
		// Coalescing: locals 1 and 2 are read twice each, so they stay locals, but 1 is dead once 2 is written.
		var sharedBody:Array<WasmInstruction> = [
			LocalGet(0), I32Const(1), I32Add, LocalSet(1),
			LocalGet(1), LocalGet(1), I32Mul, LocalSet(2),
			LocalGet(2), LocalGet(2), I32Add, Return
		],
			shared = compactBody(sharedBody, locals, 1),
			// Local 1 is read early in every pass of the loop and written only before it, so only the back edge keeps it live
			// where local 4 is written. Local 3, the accumulator, starts at its zero.
			loopBody:Array<WasmInstruction> = [
				LocalGet(0), LocalSet(2),
				LocalGet(0), I32Const(7), I32Add, LocalSet(1),
				Loop(null),
				LocalGet(3), LocalGet(1), I32Add, LocalSet(3),
				LocalGet(3), LocalGet(1), I32Add, LocalSet(3),
				LocalGet(2), I32Const(3), I32Mul, LocalSet(4),
				LocalGet(3), LocalGet(4), I32Add, LocalSet(3),
				LocalGet(3), LocalGet(4), I32Add, LocalSet(3),
				LocalGet(2), I32Const(1), I32Sub, LocalSet(2),
				LocalGet(2), BrIf(0),
				End,
				LocalGet(3), Return
			],
			loop = compactBody(loopBody, locals.concat([{type: I32}]), 1),
			// Local 1 is read only by the handler, so it is live across the try body, where local 2 is written.
			handlerBody:Array<WasmInstruction> = [
				LocalGet(0), I32Const(10), I32Add, LocalSet(1),
				Try(null),
				LocalGet(0), I32Const(3), I32Mul, LocalSet(2),
				LocalGet(2), LocalGet(2), I32Add, Drop,
				LocalGet(2), Throw(0),
				Catch(0),
				LocalGet(1), I32Add, LocalGet(1), I32Add, Return,
				End,
				I32Const(-1), Return
			],
			handler = compactBody(handlerBody, locals, 1);
		if (shared.locals.length != 1)
			throw 'Locals never live at once did not share a slot: ${shared.body}';
		if (loop.locals.length != 4 || handler.locals.length != 2)
			throw 'Locals live at once shared a slot: ${loop.body} ${handler.body}';
		if (across.locals.length != 2)
			throw 'Expected one local forwarded and one kept: ${across.body}';
		// Peephole & control-flow optimizations: algebraic identities, i32.const 0 + i32.eq -> i32.eqz,
		// local.set/get -> local.tee, local.tee + drop -> local.set, redundant fallthrough br + unreferenced block,
		// if/br -> br_if, i32.eqz + if/else branch swap, dead tail after return, and trailing return removal.
		var peepBody:Array<WasmInstruction> = [
			LocalGet(0), I32Const(0), I32Add, I32Const(1), I32Mul, LocalSet(1),
			LocalGet(1), I32Const(0), I32Eq,
			If(null),
			I32Const(100), Return, I32Const(999), Drop,
			Else,
			LocalGet(1), LocalTee(2), Drop,
			LocalGet(2), I32Const(0), I32Or, LocalSet(1),
			LocalGet(1), I32Eqz, I32Eqz,
			If(null),
			LocalGet(1), I32Const(10), I32Add, Return,
			End,
			End,
			I32Const(-1), Return
		],
			peep = WasmOptimizer.optimize(peepBody);
		if (peep.any(i -> i.match(I32Eq) || i.match(I32Mul) || i.match(I32Or) || i.match(Drop)))
			throw 'Peephole did not fold redundant instructions: $peep';
		if (peep[peep.length - 1] == Return)
			throw 'Trailing return was not removed: $peep';
		var cfBody:Array<WasmInstruction> = [
			Block(null),
			Block(null),
			LocalGet(0), I32Const(0), I32LtS,
			If(null),
			Br(1),
			Else,
			LocalGet(0), I32Const(5), I32Add, LocalSet(1),
			Br(2),
			End,
			End,
			LocalGet(0), I32Const(10), I32Sub, LocalSet(1),
			End,
			LocalGet(1), Return
		],
			cf = WasmOptimizer.optimize(cfBody);
		if (cf.any(i -> i.match(If(_)) || i.match(Else)))
			throw 'Control-flow pass did not simplify if/br into br_if: $cf';
		if (!cf.any(i -> i.match(BrIf(_))))
			throw 'Control-flow pass did not emit br_if: $cf';
		// Interleaved local types all live at once: coalescing cannot reduce their count,
		// but groups identical types contiguously for compact local declarations.
		var groupedLocals:Array<WasmLocal> = [{type: I32}, {type: F64}, {type: I32}, {type: F64}],
			groupedBody:Array<WasmInstruction> = [
				LocalGet(0), I32Const(1), I32Add, LocalSet(1),
				LocalGet(0), F64ConvertI32S, LocalSet(2),
				LocalGet(0), I32Const(2), I32Add, LocalSet(3),
				LocalGet(2), F64Const(3.0), F64Add, LocalSet(4),
				LocalGet(1), LocalGet(1), I32Add,
				LocalGet(3), LocalGet(3), I32Add, I32Add,
				LocalGet(2), LocalGet(4), F64Add, LocalGet(4), F64Add, I32FromF64, I32Add, Return
			],
			grouped = compactBody(groupedBody, groupedLocals, 1);
		if (grouped.locals.length != 4)
			throw 'Expected 4 live locals in grouped test: ${grouped.locals}';
		var groupedRuns = 1;
		for (i in 1...grouped.locals.length)
			if (WasmModule.valueTypeKey(grouped.locals[i].type) != WasmModule.valueTypeKey(grouped.locals[i - 1].type))
				groupedRuns++;
		if (groupedRuns != 2)
			throw 'Coalesced locals were not grouped by type: ${grouped.locals}';
		// Redundant ref.cast after struct.new and duplicate ref.cast.
		var pairStruct = module.addType({
			finalType: true,
			supertypes: [],
			composite: Struct([{type: Value(I32), mutable: false}])
		}),
			gcCastBody:Array<WasmInstruction> = [
				LocalGet(0),
				StructNew(pairStruct),
				RefCast({nullable: false, heap: Type(pairStruct)}),
				RefCast({nullable: false, heap: Type(pairStruct)}),
				StructGet(pairStruct, 0),
				Return
			],
			gcCast = WasmOptimizer.optimize(gcCastBody);
		if (gcCast.any(i -> i.match(RefCast(_))))
			throw 'Redundant ref.cast after struct.new was not removed: $gcCast';
		// Extended peepholes: pure producer + drop, constant br_if, constant if, empty if,
		// boolean materialization if, fallthrough br_if, i64 folding/identities, unary const conversions,
		// ref.null + ref.is_null, and triple i32.eqz.
		var extPeepBody:Array<WasmInstruction> = [
			LocalGet(0), Drop,
			I32Const(99), Drop,
			I64Const(std.Int64.ofInt(5)), I64Const(std.Int64.ofInt(0)), I64Add, I64Const(std.Int64.ofInt(1)), I64Mul,
			I64Const(std.Int64.ofInt(3)), I64Add, I32WrapI64, Drop,
			RefNull(Any), RefIsNull, Drop,
			Block(null),
			I32Const(0), BrIf(0),
			LocalGet(0), I32Const(-1), I32And, I32Const(1), I32DivS,
			If(null), End,
			LocalGet(0), BrIf(0),
			End,
			I32Const(0), If(null), I32Const(999), Return, End,
			I32Const(1), If(I32),
			LocalGet(0), I32Const(10), I32LtS, If(I32), I32Const(1), Else, I32Const(0), End,
			Else,
			I32Const(777),
			End,
			I32Eqz, I32Eqz, I32Eqz,
			Return
		],
			extPeep = WasmOptimizer.optimize(extPeepBody);
		if (extPeep.any(i -> i.match(Drop) || i.match(If(_)) || i.match(BrIf(_)) || i.match(Block(_))
			|| i.match(I64Add) || i.match(I64Mul) || i.match(I32WrapI64) || i.match(RefIsNull)))
			throw 'Extended peepholes did not fold redundant instructions: $extPeep';
		// Constant non-zero br_if -> br + dead tail removal.
		var constBrBody:Array<WasmInstruction> = [
			Block(null),
			I32Const(1), BrIf(0),
			I32Const(999), Return,
			End,
			I32Const(7), I64ExtendI32S, I64Const(std.Int64.ofInt(3)), I64Add, I32WrapI64,
			LocalGet(0), I32Add, Return
		],
			constBr = WasmOptimizer.optimize(constBrBody);
		if (constBr.any(i -> i.match(BrIf(_)) || i.match(Br(_)) || i.match(Block(_)) || i.match(I64Add)))
			throw 'Constant br_if + i64 const folding did not simplify: $constBr';
		// Empty-then if/else and void if boolean assignment.
		var boolSetBody:Array<WasmInstruction> = [
			LocalGet(0), I32Const(0), I32LtS,
			If(null), I32Const(0), LocalSet(1), Else, I32Const(1), LocalSet(1), End,
			LocalGet(1), Return
		],
			boolSet = WasmOptimizer.optimize(boolSetBody);
		if (boolSet.any(i -> i.match(If(_)) || i.match(Else)))
			throw 'Boolean assignment if/else did not fold to i32.eqz: $boolSet';
		module.addFunction(new WasmFunction("main", mainType, compact.locals, compact.body));
		module.addFunction(new WasmFunction("trap", trapType, compactTrap.locals, compactTrap.body));
		module.exceptionTagType = module.typeIndex({parameters: [I32], results: []});
		module.addFunction(new WasmFunction("exception", trapType, exception.locals, exception.body));
		module.addFunction(new WasmFunction("pair", pairType, pair.locals, pair.body));
		module.addFunction(new WasmFunction("reference", trapType, reference.locals, reference.body));
		module.exports.push({name: "main", functionIndex: 0});
		module.exports.push({name: "trap", functionIndex: 1});
		module.exports.push({name: "exception", functionIndex: 2});
		module.exports.push({name: "pair", functionIndex: 3});
		module.addFunction(new WasmFunction("across", mainType, across.locals, across.body));
		module.exports.push({name: "reference", functionIndex: 4});
		module.exports.push({name: "across", functionIndex: 5});
		module.addFunction(new WasmFunction("sink", mainType, sink.locals, sink.body));
		module.exports.push({name: "sink", functionIndex: 6});
		module.addFunction(new WasmFunction("shared", mainType, shared.locals, shared.body));
		module.addFunction(new WasmFunction("loop", mainType, loop.locals, loop.body));
		module.addFunction(new WasmFunction("handler", mainType, handler.locals, handler.body));
		module.exports.push({name: "shared", functionIndex: 7});
		module.exports.push({name: "loop", functionIndex: 8});
		module.exports.push({name: "handler", functionIndex: 9});
		module.addFunction(new WasmFunction("peep", mainType, [{type: I32}, {type: I32}], peep));
		module.addFunction(new WasmFunction("cf", mainType, [{type: I32}], cf));
		module.addFunction(new WasmFunction("grouped", mainType, grouped.locals, grouped.body));
		module.addFunction(new WasmFunction("gcCast", mainType, [], gcCast));
		module.addFunction(new WasmFunction("extPeep", mainType, [], extPeep));
		module.addFunction(new WasmFunction("constBr", mainType, [], constBr));
		module.addFunction(new WasmFunction("boolSet", mainType, [{type: I32}], boolSet));
		module.exports.push({name: "peep", functionIndex: 10});
		module.exports.push({name: "cf", functionIndex: 11});
		module.exports.push({name: "grouped", functionIndex: 12});
		module.exports.push({name: "gcCast", functionIndex: 13});
		module.exports.push({name: "extPeep", functionIndex: 14});
		module.exports.push({name: "constBr", functionIndex: 15});
		module.exports.push({name: "boolSet", functionIndex: 16});
		var root = Environment.variable("TMPDIR");
		if (root == null || root == "")
			throw "TMPDIR is required";
		var temp = new TestProcess("mktemp", ["-d", root + "/wasm-gc-locals.XXXXXX"]),
			dir = (temp.stdout.text()).trim(),
			status = temp.exitCode();
		temp.close();
		if (status != 0 || dir == "")
			throw "Cannot create Wasm local test directory";
		var path = dir + "/module.wasm";
		try {
			HostFiles.writeBytes(path, WasmEncoder.encode(module));
			var js =
				'let e=new WebAssembly.Instance(new WebAssembly.Module(require("fs").readFileSync(process.argv[1]))).exports;for(let x of [-7,0,4])if(e.main(x)!==(x+5)*2)throw Error("local value changed");if(e.exception()!==26||e.pair(20,3)!==21||e.reference()!==1)throw Error("local changed across exception, parameters or reference");for(let x of [-2,0,5])if(e.across(x)!==x*3)throw Error("value kept on the stack changed: "+e.across(x));for(let x of [-3,0,9])if(e.sink(x)!==2*x+65)throw Error("sunk value changed: "+e.sink(x));for(let x of [1,3,5])if(e.shared(x)!==2*(x+1)*(x+1)||e.loop(x)!==2*(x+7)*x+3*x*(x+1)||e.handler(x)!==5*x+20)throw Error("coalesced locals changed a value: "+[e.shared(x),e.loop(x),e.handler(x)]);for(let x of [-4,0,7,12])if(e.peep(x)!==(x===0?100:x+10)||e.cf(x)!==(x<0?x-10:x+5)||e.grouped(x)!==7*x+12||e.gcCast(x)!==x||e.extPeep(x)!==(x<10?0:1)||e.constBr(x)!==x+10||e.boolSet(x)!==(x<0?0:1))throw Error("optimized Wasm changed behavior for "+x+": "+[e.peep(x),e.cf(x),e.grouped(x),e.gcCast(x),e.extPeep(x),e.constBr(x),e.boolSet(x)]);let trapped=false;try{e.trap()}catch(e){if(e instanceof WebAssembly.RuntimeError)trapped=true;else throw e}if(!trapped)throw Error("trap removed")';
			if (ProcessStatus.run("node", ["-e", js, path]) != 0)
				throw "Compacted Wasm changed behavior";
			HostFiles.writeBytes(path, wholeModule());
			var js =
				'let e=new WebAssembly.Instance(new WebAssembly.Module(require("fs").readFileSync(process.argv[1]))).exports,traps=(f,x)=>{try{f(x)}catch(e){if(e instanceof WebAssembly.RuntimeError)return true;throw e}return false};if(e.unused||e.construct(4)!==7||e.clobbered(5)!==895||e.dead(6)!==6||!traps(e.dead,0)||e.constants(2)!==129.25||e.negativeZero()!==-Infinity)throw Error("a whole-module pass changed a value: "+[e.construct(4),e.clobbered(5),e.dead(6),e.constants(2),e.negativeZero()]);for(let i=0;i<8;i++)if(e["check"+i](i+2)!==2||!traps(e["check"+i],i-1))throw Error("shared failure "+i)';
			if (ProcessStatus.run("node", ["-e", js, path]) != 0)
				throw "The passes over a whole module changed behavior";
			HostFiles.writeBytes(path, redundantCheckDataflow());
			var dataflowJs =
				'let e=new WebAssembly.Instance(new WebAssembly.Module(require("fs").readFileSync(process.argv[1]))).exports;if(e.blockBrNull(0)!==-1||e.blockBrNull(1)!==0)throw Error("blockBrNull: "+[e.blockBrNull(0),e.blockBrNull(1)]);if(e.tryCatchKills(1)!==-2||e.tryCatchKills(0)!==0)throw Error("tryCatchKills: "+[e.tryCatchKills(1),e.tryCatchKills(0)]);if(e.tryScopeBalance(0)!==-3||e.tryScopeBalance(1)!==7)throw Error("tryScopeBalance: "+[e.tryScopeBalance(0),e.tryScopeBalance(1)]);if(e.loopWithTryKills(2)!==-4||e.loopWithTryKills(1)!==9)throw Error("loopWithTryKills: "+[e.loopWithTryKills(2),e.loopWithTryKills(1)]);if(e.localTeeBrIfNull(1)!==-5||e.localTeeBrIfNull(0)!==11)throw Error("localTeeBrIfNull: "+[e.localTeeBrIfNull(1),e.localTeeBrIfNull(0)]);if(e.tryTableCatchKills(1)!==-6||e.tryTableCatchKills(0)!==0)throw Error("tryTableCatchKills: "+[e.tryTableCatchKills(1),e.tryTableCatchKills(0)]);if(e.ifBrZeroNull(1)!==-7||e.ifBrZeroNull(0)!==44)throw Error("ifBrZeroNull: "+[e.ifBrZeroNull(1),e.ifBrZeroNull(0)]);if(e.dominatedCheckRemoved(42)!==42)throw Error("dominatedCheckRemoved: "+e.dominatedCheckRemoved(42))';
			if (ProcessStatus.run("node", ["-e", dataflowJs, path]) != 0)
				throw "dropRedundantChecks dataflow changed behavior";
		} catch (error:Dynamic) {
			if (HostFiles.exists(path))
				HostFiles.deleteFile(path);
			HostFiles.deleteDirectory(dir);
			throw error;
		}
		HostFiles.deleteFile(path);
		HostFiles.deleteDirectory(dir);
		println("PASS: Wasm local compaction preserves values and traps");
	}
}
