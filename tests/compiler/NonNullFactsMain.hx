import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPosition;
import compiler.ir.IrReceiverCheck;
import compiler.ir.IrSymbol;
import compiler.ir.analysis.IrNonNullFacts;
import compiler.ir.analysis.IrNonNullFields;
import compiler.ir.analysis.IrNonNullFields.IrFieldKeys;
import compiler.ir.analysis.IrNonNullFields.IrFieldStores;
import compiler.ir.passes.objects.IrStructureAccess;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;

class NonNullFactsMain {
	static function expect(value:Bool, message:String):Void
		if (!value)
			throw message;

	static function check(b:IrBuilder, receiver:IrValue):{block:Int, index:Int} {
		b.call(IrReceiverCheck.NAME, [receiver], Void);
		return {block: b.currentBlock().id, index: b.instructionCount() - 1};
	}

	static function sparseSummaries():Void {
		var keys = new IrFieldKeys(), empty = new IrFieldStores(), summary = new IrFieldStores();
		var key = keys.key("Box", "value");
		summary.nullable = IrFieldStores.append(summary.nullable, key);
		summary.methodCallees = [keys.key("Box", "set")];
		summary.methodPassed = [1, 1, key];
		summary.dynamicCalls = ["write", "Box", "value"];
		expect(empty.settled() == IrFieldStores.NONE && empty.nullable == null, "an empty summary stays empty");

		var output = @:privateAccess new QueryStoreWriter();
		IrFieldStores.write(empty.settled(), keys, output);
		IrFieldStores.write(summary, keys, output);
		var input = @:privateAccess QueryStoreReader.open(output.finish([]).bytes());
		if (input == null)
			throw "field summary segment did not open";
		expect(IrFieldStores.read(keys, input) == IrFieldStores.NONE, "empty summary marker survives restart");
		var restored = IrFieldStores.read(keys, input);
		expect(restored.same(summary) && restored.callees == null && restored.globalInits == null,
			"restart preserves populated lists and leaves absent lists unallocated");
		restored.nullable = IrFieldStores.append(restored.nullable, key);
		expect(!restored.same(summary) && IrFieldStores.ints(summary.nullable).length == 1,
			"restored storage belongs to its summary");
	}

	static function main():Void {
		sparseSummaries();
		var b = new IrBuilder(), receiver = b.argument("receiver", Obj(SymbolTable.intern("Box")));
		var unknown = check(b, receiver),
			repeated = check(b, receiver),
			fresh = b.newObject("Box"),
			allocated = check(b, fresh);
		b.returnValue(b.constInt(42));
		var facts = new IrNonNullFacts(b.finish("fresh", I32, Ordinary));
		expect(!facts.has(unknown.block, unknown.index)
			&& facts.has(repeated.block, repeated.index)
			&& facts.has(allocated.block, allocated.index),
			"fresh and successful checks");

		b = new IrBuilder();
		receiver = b.argument("receiver", Obj(SymbolTable.intern("Box")));
		var yes = b.createBlock(),
			no = b.createBlock(),
			join = b.createBlock();
		b.branch(b.equal(receiver, b.constNull(Obj(SymbolTable.intern("Box")))), yes, no);
		b.select(yes);
		b.jump(join);
		b.select(no);
		var nonnull = check(b, receiver);
		b.jump(join);
		b.select(join);
		var merged = check(b, receiver);
		b.returnValue(b.constInt(42));
		facts = new IrNonNullFacts(b.finish("branch", I32, Ordinary));
		expect(facts.has(nonnull.block, nonnull.index)
			&& !facts.has(merged.block, merged.index), "only the non-null branch establishes a fact");

		for (pre in [false, true]) {
			b = new IrBuilder();
			receiver = b.argument("receiver", Obj(SymbolTable.intern("Box")));
			var condition = b.argument("condition", Bool);
			var header = b.createBlock(),
				body = b.createBlock(),
				exit = b.createBlock();
			if (pre)
				check(b, receiver);
			b.jump(header);
			b.select(header);
			b.branch(condition, body, exit);
			b.select(body);
			var inside = check(b, receiver);
			b.jump(header);
			b.select(exit);
			var after = check(b, receiver);
			b.returnValue(b.constInt(42));
			facts = new IrNonNullFacts(b.finish("loop", I32, Ordinary));
			expect(facts.has(inside.block, inside.index) == pre && facts.has(after.block, after.index) == pre,
				"loop facts must hold before the first iteration");
		}

		for (bothFresh in [false, true]) {
			b = new IrBuilder();
			var condition = b.argument("condition", Bool),
				maybe = b.argument("maybe", Obj(SymbolTable.intern("Box")));
			yes = b.createBlock();
			no = b.createBlock();
			join = b.createBlock();
			b.branch(condition, yes, no);
			b.select(yes);
			var left = b.newObject("Box");
			b.jump(join);
			b.select(no);
			var right = bothFresh ? b.newObject("Box") : maybe;
			b.jump(join);
			b.select(join);
			var value = b.phi(Obj(SymbolTable.intern("Box")), [
				{block: yes.id, value: left},
				{block: no.id, value: right}
			]);
			var phiCheck = check(b, value);
			b.returnValue(b.constInt(42));
			facts = new IrNonNullFacts(b.finish("phi", I32, Ordinary));
			expect(facts.has(phiCheck.block, phiCheck.index) == bothFresh,
				"phi requires a non-null value on every incoming edge");
		}

		b = new IrBuilder();
		receiver = b.argument("receiver", Obj(SymbolTable.intern("Box")));
		b.fieldGet(receiver, "value", I32);
		var afterField = check(b, receiver);
		b.returnValue(b.constInt(42));
		var fn = b.finish("field", I32, Ordinary);
		expect(new IrNonNullFacts(fn).has(afterField.block, afterField.index),
			"a completed field read proves its receiver non-null");

		b = new IrBuilder();
		receiver = b.argument("receiver", Obj(SymbolTable.intern("Box")));
		var allocatedValue = b.newObject("Box"),
			tryBody = b.createBlock(),
			normalExit = b.createBlock(),
			handler = b.createBlock(),
			done = b.createBlock();
		b.beginTry(handler, done);
		b.jump(tryBody);
		b.select(tryBody);
		check(b, receiver);
		b.endTry(handler);
		b.jump(normalExit);
		b.select(normalExit);
		var onSuccess = check(b, receiver);
		b.jump(done);
		b.select(handler);
		b.caught();
		var onFailure = check(b, receiver),
			freshInHandler = check(b, allocatedValue);
		b.jump(done);
		b.select(done);
		b.returnValue(b.constInt(42));
		facts = new IrNonNullFacts(b.finish("handler", I32, Ordinary));
		expect(facts.has(onSuccess.block, onSuccess.index), "a successful check holds on the normal exit from try");
		expect(!facts.has(onFailure.block, onFailure.index),
			"the check itself may have thrown before reaching the handler");
		expect(facts.has(freshInHandler.block, freshInHandler.index),
			"fresh SSA values remain non-null across exception regions");

		b = new IrBuilder();
		receiver = b.argument("receiver", Obj(SymbolTable.intern("Box")));
		var first = b.fieldGet(receiver, "a", I32),
			second = b.fieldGet(receiver, "b", I32);
		b.returnValue(b.add(first, second));
		var program = new IrProgram("main");
		program.functions = [b.finish("main", I32, Ordinary)];
		program.objects = [
			{
				name: "Box",
				isValue: false,
				base: null,
				interfaces: [],
				fields: [{name: "a", type: I32}, {name: "b", type: I32}],
				methods: []
			}
		];
		var checks = 0;
		for (function_ in compiler.backend.hl.lower.HlLower.lower(program).functions)
			for (opcode in function_.opcodes)
				switch opcode {
					case NullCheck(_):
						checks++;
					default:
				}
		expect(checks == 1, "HashLink keeps the first null check and omits the repeated field check");
		checkAllocationScaling();
		checkProgramFacts();
		checkInstanceAllocations();
		checkStructureWrites();
		checkPackedValueFieldsAndStringEqual();
		Sys.println("PASS: non-null facts respect branches, loops, allocation and handlers");
	}

	static function checkAllocationScaling():Void {
		var b = new IrBuilder(),
			unknown = b.argument("unknown", Obj(SymbolTable.intern("Box"))),
			current = b.newObject("Box"),
			last = b.currentBlock(),
			freshReads:Array<{block:Int, index:Int}> = [],
			unknownReads:Array<{block:Int, index:Int}> = [];
		for (i in 0...128) {
			if (i > 0) {
				var block = b.createBlock();
				b.jump(block);
				b.select(block);
				current = b.phi(Obj(SymbolTable.intern("Box")), [{block: last.id, value: current}]);
				last = block;
			}
			freshReads.push({block: last.id, index: b.instructionCount()});
			b.fieldGet(current, "value", I32);
			unknownReads.push({block: last.id, index: b.instructionCount()});
			b.fieldGet(unknown, "value", I32);
			// Many scalar definitions must not become hash-map entries in every block's top lattice value.
			for (j in 0...32)
				b.constInt(j);
		}
		b.returnValue(b.constInt(42));
		var fn = b.finish("wide", I32, Ordinary),
			before = compiler.core.AllocationMeter.sample();
		var facts = new IrNonNullFacts(fn),
			bytes = compiler.core.AllocationMeter.sample().bytes - before.bytes;
		expect(bytes > 0 && bytes < 8 * 1024 * 1024,
			'Non-null fact propagation allocated $bytes bytes for 128 blocks');
		for (i in 0...freshReads.length) {
			var freshRead = freshReads[i], unknownRead = unknownReads[i];
			expect(facts.has(freshRead.block, freshRead.index), "fresh phi facts cross word and block boundaries");
			expect(facts.has(unknownRead.block, unknownRead.index) == (i > 0),
				"unknown receiver facts require an earlier checked dereference");
		}
	}

	/** A method's receiver and a value read from a field never null once constructed need no check; other values do. */
	static function checkProgramFacts():Void {
		var box:IrObject = {
			name: "Box",
			isValue: false,
			base: null,
			interfaces: [],
			fields: [
				{name: "next", type: Obj(SymbolTable.intern("Box"))},
				{name: "other", type: Obj(SymbolTable.intern("Box"))}
			],
			methods: [{name: "read", functionName: IrSymbol.of("Box.read")}]
		};
		var objects:Map<String, IrObject> = ["Box" => box],
			none:SymbolMap<Bool> = new SymbolMap(),
			boxId = SymbolTable.intern("Box"),
			boxFields:SymbolMap<Bool> = new SymbolMap();
		boxFields.set(SymbolTable.intern("next"), true);
		function fields(type:SymbolId):SymbolMap<Bool>
			return type == boxId ? boxFields : none;
		for (name in ["Box.read", "Box.new", "helper"]) {
			var b = new IrBuilder(), receiver = b.argument("this", Obj(SymbolTable.intern("Box")));
			var first = check(b, receiver),
				next = b.fieldGet(receiver, "next", Obj(SymbolTable.intern("Box"))),
				fromField = check(b, next),
				other = b.fieldGet(receiver, "other", Obj(SymbolTable.intern("Box"))),
				unknown = check(b, other);
			b.returnValue(b.constInt(42));
			var fn = b.finish(name, I32, Ordinary),
				facts = new IrNonNullFacts(fn, objects.get, fields);
			expect(facts.has(first.block, first.index) == (name != "helper"),
				'the receiver of $name is known non-null only for a method or a constructor');
			expect(facts.has(fromField.block, fromField.index), "a value read from a non-null field needs no check");
			expect(!facts.has(unknown.block, unknown.index), "a value read from another field is checked");
		}
	}

	/**
	 * A field every constructor sets is never null (`IrNonNullFields`), unless a native can make an object of any class without
	 * its constructor (HashLink's `alloc_obj`, behind `Type.createEmptyInstance`): then no field is.
	 */
	static function checkInstanceAllocations():Void {
		function program(allocates:Bool):IrProgram {
			var made = new IrProgram("main");
			made.objects.push({
				name: "Holder",
				isValue: false,
				base: null,
				interfaces: [],
				fields: [{name: "label", type: Bytes}],
				methods: []
			});
			var b = new IrBuilder(), receiver = b.argument("this", Obj(SymbolTable.intern("Holder")));
			b.fieldSet(receiver, "label", b.constString("set"));
			b.returnValue(b.constVoid());
			made.functions.push(b.finish("Holder.new", Void, Ordinary));
			b = new IrBuilder();
			var holder = b.newObject("Holder");
			b.call("Holder.new", [holder], Void);
			b.returnValue(b.constVoid());
			made.functions.push(b.finish("main", Void, Ordinary));
			if (allocates)
				made.natives.push({
					name: "allocObject",
					library: "std",
					symbol: "alloc_obj",
					arguments: [TypeRef],
					result: Dyn
				});
			return made;
		}
		expect(IrNonNullFields.of(program(false)).hasField("Holder", "label"),
			"a field the constructor sets is never null");
		expect(!IrNonNullFields.of(program(true)).hasField("Holder", "label"),
			"no field is never null when a native makes objects without their constructor");
	}

	/**
	 * A structure's field write stores into its record or, for a value that is not one, into whatever object holds a field of
	 * that name: a null written so makes the field of every class of that name nullable.
	 */
	static function checkStructureWrites():Void {
		function program(written:Bool):IrProgram {
			var made = new IrProgram("main");
			made.objects.push({
				name: "Holder",
				isValue: false,
				base: null,
				interfaces: [],
				fields: [{name: "label", type: Bytes}],
				methods: []
			});
			var b = new IrBuilder(), receiver = b.argument("this", Obj(SymbolTable.intern("Holder")));
			b.fieldSet(receiver, "label", b.constString("set"));
			b.returnValue(b.constVoid());
			made.functions.push(b.finish("Holder.new", Void, Ordinary));
			b = new IrBuilder();
			var shaped = b.argument("shaped", Structure(SymbolTable.intern("Shape")));
			if (written) {
				var rows = b.rowsIn(b.currentBlock());
				rows.store(IrOpcode.StructureSet, [shaped, b.constNull(Bytes)],
					rows.symbolPair(IrSymbol.of("label"), IrSymbol.of(IrStructureAccess.helperName(true, Bytes))),
					IrPosition.generated("a test's write"));
			}
			var holder = b.newObject("Holder");
			b.call("Holder.new", [holder], Void);
			b.returnValue(b.constVoid());
			made.functions.push(b.finish("main", Void, Ordinary));
			return made;
		}
		expect(IrNonNullFields.of(program(false)).hasField("Holder", "label"),
			"a field the constructor sets is never null with no structure write");
		expect(!IrNonNullFields.of(program(true)).hasField("Holder", "label"),
			"a structure write of null to a field of the name makes it nullable");
	}

	/**
	 * Inline packed value-object fields (`HPACKED` in HL) are non-null once their owner is checked, while nullable value
	 * fields still get a null check; `__string_equal` branches specialize constant literals (including `""`) and elide
	 * null checks when both operands are proven non-null.
	 */
	static function checkPackedValueFieldsAndStringEqual():Void {
		// 1. Packed value field omits NullCheck on inner dereference; nullable value field keeps it.
		var program = new IrProgram("main");
		program.objects = [
			{
				name: "Inner",
				isValue: true,
				base: null,
				interfaces: [],
				fields: [{name: "n", type: I32}],
				methods: []
			},
			{
				name: "Outer",
				isValue: false,
				base: null,
				interfaces: [],
				fields: [
					{name: "packed", type: Obj(SymbolTable.intern("Inner"))},
					{name: "optional", type: Nullable(Obj(SymbolTable.intern("Inner")))}
				],
				methods: []
			}
		];
		var b = new IrBuilder(),
			outer = b.argument("outer", Obj(SymbolTable.intern("Outer"))),
			packed = b.fieldGet(outer, "packed", Obj(SymbolTable.intern("Inner"))),
			v1 = b.fieldGet(packed, "n", I32),
			optRaw = b.fieldGet(outer, "optional", Nullable(Obj(SymbolTable.intern("Inner")))),
			opt = b.safeCast(optRaw, Obj(SymbolTable.intern("Inner"))),
			v2 = b.fieldGet(opt, "n", I32);
		b.returnValue(b.add(v1, v2));
		program.functions = [b.finish("main", I32, Ordinary)];
		var lowered = compiler.backend.hl.lower.HlLower.lower(program);
		var checks = 0;
		for (op in lowered.functions[0].opcodes)
			switch op {
				case NullCheck(_): checks++;
				default:
			}
		// Expect 2 NullChecks: one on `outer`, one on `opt` (NOT on `packed`!).
		expect(checks == 2, 'expected 2 NullChecks (outer + optional), got $checks');

		// 2. Fused StringEqual branch against ConstString (non-null arg vs nullable arg, plus empty string `""`).
		var strProgram = new IrProgram("main");
		strProgram.natives = [
			{
				name: "__string_equal",
				library: "haxeon_runtime",
				symbol: "__string_equal",
				arguments: [Bytes, Bytes],
				result: Bool
			}
		];
		function buildEqBranch(name:String, literal:String, checkFirst:Bool):compiler.ir.IrFunction {
			var sb = new IrBuilder(),
				s = sb.argument("s", Bytes),
				yes = sb.createBlock(),
				no = sb.createBlock();
			if (checkFirst)
				sb.call(compiler.ir.IrReceiverCheck.NAME, [s], Void);
			var eq = sb.call("__string_equal", [s, sb.constString(literal)], Bool);
			sb.branch(eq, yes, no);
			sb.select(yes);
			sb.returnValue(sb.constInt(1));
			sb.select(no);
			sb.returnValue(sb.constInt(0));
			return sb.finish(name, I32, Ordinary);
		}
		function buildConstConstEqBranch(name:String, left:String, right:String):compiler.ir.IrFunction {
			var sb = new IrBuilder(),
				yes = sb.createBlock(),
				no = sb.createBlock(),
				eq = sb.call("__string_equal", [sb.constString(left), sb.constString(right)], Bool);
			sb.branch(eq, yes, no);
			sb.select(yes);
			sb.returnValue(sb.constInt(1));
			sb.select(no);
			sb.returnValue(sb.constInt(0));
			return sb.finish(name, I32, Ordinary);
		}
		var caller = new IrBuilder();
		var c1 = caller.call("nonNullLit", [caller.constString("x")], I32);
		var c2 = caller.call("nullableLit", [caller.constNull(Bytes)], I32);
		var c3 = caller.call("emptyCheck", [caller.constString("x")], I32);
		var c4 = caller.call("constConstEq", [], I32);
		caller.returnValue(caller.add(caller.add(caller.add(c1, c2), c3), c4));
		strProgram.functions = [
			caller.finish("main", I32, Ordinary),
			buildEqBranch("nonNullLit", "hello", true),
			buildEqBranch("nullableLit", "hello", false),
			buildEqBranch("emptyCheck", "", true),
			buildConstConstEqBranch("constConstEq", "abc", "abc")
		];
		var loweredStr = compiler.backend.hl.lower.HlLower.lower(strProgram);
		for (index in 1...loweredStr.functions.length) {
			var fn = loweredStr.functions[index],
				loadBools = 0,
				jumpNulls = 0,
				fieldGets = 0,
				calls = 0,
				condJumps = 0;
			for (op in fn.opcodes)
				switch op {
					case LoadBool(_, _): loadBools++;
					case JumpNull(_, _): jumpNulls++;
					case FieldGet(_, _, _): fieldGets++;
					case Call2(_, _, _, _): calls++;
					case JumpFalse(_, _), JumpTrue(_, _): condJumps++;
					default:
				}
			if (index == 1) {
				expect(loadBools == 0, "fused non-null literal StringEqual emits no LoadBool");
				expect(jumpNulls == 0, "fused non-null literal StringEqual emits no JumpNull");
				expect(fieldGets == 1, "fused literal StringEqual reads byte_length only from variable operand");
				expect(calls == 1, "non-empty literal StringEqual keeps one runtime fallback call");
			} else if (index == 2) {
				expect(loadBools == 0, "fused nullable literal StringEqual emits no LoadBool");
				expect(jumpNulls == 1, "fused nullable literal StringEqual checks only the variable operand for null");
				expect(fieldGets == 1, "fused nullable literal StringEqual reads byte_length only once");
			} else if (index == 3) {
				expect(loadBools == 0 && jumpNulls == 0 && fieldGets == 1 && calls == 0,
					"fused empty-string StringEqual uses byte_length == 0 with zero runtime calls");
			} else {
				expect(loadBools == 1 && condJumps == 1 && calls == 0,
					"fused ConstString-ConstString StringEqual keeps a conditional jump so both HL blocks stay reachable");
			}
		}
	}
}
