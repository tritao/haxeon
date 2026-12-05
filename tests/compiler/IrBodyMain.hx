import compiler.ir.codec.IrFunctionStateEquality;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrBodyBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrSymbol;
import compiler.ir.model.IrValueId;
import compiler.ir.model.SourceProvenance;
import compiler.ir.model.SourceProvenance.Located;

/**
 * Every instruction and terminator kind round-trips through an `IrBody`, and the body's accessors read what was encoded. The
 * passes over bodies give what their object versions give.
 */
class IrBodyMain {
	static var nextId = 0;

	static function value(name:String, type:IrType):IrValue
		return new IrValue(nextId++, name, type);

	static function main():Void {
		var file = new compiler.core.Source.SourceFile("test.hx", "first\nsecond");
		var user = SourceProvenance.user(file.span(0, 5)),
			other = SourceProvenance.user(file.span(6, 12)),
			generated = SourceProvenance.generated("test");
		var a = value("a", I32),
			b = value("b", I32),
			f = value("f", F64),
			long = value("toLong", I64),
			o = value("o", Obj("Point")),
			d = value("d", Dyn),
			p = value("p", RawPtr),
			arr = value("arr", Array(I32)),
			e = value("e", Enum("Shape")),
			closure = value("closure", Function([I32], I32));
		var instructions:Array<IrInstruction> = [
			ConstVoid(value("void", Void)),
			ConstInt(value("int", I32), -7),
			ConstFloat(value("float", F64), 1.5),
			ConstFloat(value("negativeZero", F64), -0.0),
			ConstFloat(value("nan", F64), Math.NaN),
			ConstString(value("string", Bytes), "text"),
			StaticDataAddress(value("data", RawPtr), [0, 255, 7]),
			StaticDataAddress(value("empty", RawPtr), []),
			PointerOffset(value("offset", RawPtr), p, a),
			MemoryLoad(value("load", I32), p, 4, true),
			MemoryLoad(value("unsigned", I32), p, 2, false),
			MemoryStore(p, a, 8),
			ConstBool(value("yes", Bool), true),
			ConstBool(value("no", Bool), false),
			ConstNull(value("null", Dyn)),
			TypeValue(value("type", TypeRef), Nullable(Array(Obj("Point")))),
			ToDyn(value("toDyn", Dyn), a),
			IntToFloat(value("toFloat", F64), a),
			IntToInt64(long, a),
			Int64ToInt(value("lowWord", I32), long),
			Int64ToFloat(value("longToFloat", F64), long),
			FloatToInt(value("toInt", I32), f),
			FloatToFloat(value("toSingle", F32), f),
			SafeCast(value("cast", Obj("Point")), d),
			BeginTry(2, 3, true),
			EndTry(2, false),
			Catch(value("caught", Dyn)),
			GlobalGet(value("global", I32), "Main.counter"),
			TypeDescriptor(value("descriptor", Obj("runtime.TypeDescriptor")), "Main"),
			GlobalSet("Main.counter", a),
			Add(value("add", I32), a, b),
			Sub(value("sub", I32), a, b),
			Mul(value("mul", I32), a, b),
			Div(value("div", F64), f, f),
			Mod(value("mod", I32), a, b),
			BitAnd(value("and", I32), a, b),
			BitXor(value("xor", I32), a, b),
			BitOr(value("or", I32), a, b),
			ShiftLeft(value("shl", I32), a, b),
			ShiftRight(value("shr", I32), a, b),
			UnsignedShiftRight(value("ushr", I32), a, b),
			Less(value("less", Bool), a, b),
			LessEqual(value("lessEqual", Bool), a, b),
			Equal(value("equal", Bool), a, b),
			UnsignedLess(value("unsignedLess", Bool), a, b),
			UnsignedLessEqual(value("unsignedLessEqual", Bool), a, b),
			UnsignedDiv(value("unsignedDiv", I32), a, b),
			UnsignedMod(value("unsignedMod", I32), a, b),
			UnsignedToFloat(value("unsignedToFloat", F64), long),
			Call(value("call", I32), IrSymbol.of("Main.f"), [a, b]),
			Call(value("noArguments", Void), IrSymbol.of("Main.g"), []),
			CNativeCall(value("native", I32), "c_add", [a, b]),
			StaticClosure(value("static", Function([I32], I32)), IrSymbol.of("Main.f")),
			InstanceClosure(value("bound", Function([], I32)), IrSymbol.of("Point.get"), o),
			CallClosure(value("called", I32), closure, [a]),
			ToVirtual(value("virtual", Virtual("V")), o),
			Upcast(value("upcast", Obj("Base")), o),
			ClassId(value("classId", I32), o),
			MethodCall(value("method", I32), o, "get", [a], false),
			MethodCall(value("terminal", I32), o, "take", [], true),
			NewObject(value("object", Obj("Point")), "Point"),
			ValueInit(value("init", Obj("Point"))),
			FieldGet(value("field", I32), o, "x"),
			FieldSet(o, "x", a),
			ArrayGet(value("element", I32), arr, a),
			ArraySet(arr, a, b),
			ArraySize(value("size", I32), arr),
			IteratorNew(value("iterator", Iterator(I32)), arr),
			IteratorHasNext(value("hasNext", Bool), value("it", Iterator(I32))),
			IteratorNext(value("next", I32), value("it2", Iterator(I32))),
			MakeEnum(value("circle", Enum("Shape")), "Shape", 1, [f]),
			MakeEnum(value("none", Enum("Shape")), "Shape", 0, []),
			EnumIndex(value("index", I32), e),
			EnumField(value("radius", F64), e, 1, 0),
			Intrinsic(value("box", Dyn), EnumDynamicBox(Enum("Shape")), [e]),
			Intrinsic(value("view", Enum("Shape")), EnumDynamicView(Enum("Shape")), [d]),
			Intrinsic(value("tagBox", Dyn), EnumTagBox(EnumTag("Color")), [a]),
			Intrinsic(value("tagUnbox", EnumTag("Color")), EnumTagUnbox(EnumTag("Color")), [d]),
			Intrinsic(value("inlineBox", Enum("Shape")), InlineEnumBox(Enum("Shape")), [o]),
			Intrinsic(value("inlineUnbox", Obj("ShapeValue")), InlineEnumUnbox(Enum("Shape")), [e])
		];
		var phi = value("phi", I32);
		var entry = new IrBlock(0);
		entry.instructions.push(new Located(Phi(phi, [{block: 1, value: a}, {block: 2, value: b}]), user));
		for (index in 0...instructions.length)
			entry.instructions.push(new Located(instructions[index],
				index % 3 == 0 ? user : index % 3 == 1 ? other : generated));
		entry.terminator = new Located(Branch(value("condition", Bool), 1, 2), user);
		var terminators:Array<IrTerminator> = [
			Unreachable,
			Return(a),
			Throw(d),
			Rethrow(d),
			Jump(0),
			Switch(a, [3, 4, 5], 6)
		];
		var blocks = [entry];
		for (index in 0...terminators.length) {
			var block = new IrBlock(10 + index);
			block.terminator = new Located(terminators[index], generated);
			blocks.push(block);
		}
		var open = new IrBlock(20);
		open.instructions.push(new Located(ConstInt(value("pending", I32), 1), user));
		blocks.push(open);
		blocks.push(new IrBlock(21));
		var fn = new IrFunction("Main.probe", [a, b, f, o, d, p, arr, e, closure], I32, blocks,
			ClosureAdapter(Function([I32], I32), Function([Dyn], Dyn)), [
				{
					identity: "local:a",
					name: "a",
					value: a,
					anchor: compiler.core.SourceAnchor.file("test.hx"),
					scopeStart: 0,
					scopeEnd: 5
				},
				{
					identity: "local:phi",
					name: "phi",
					value: phi,
					anchor: compiler.core.SourceAnchor.file("test.hx"),
					scopeStart: 6,
					scopeEnd: 12
				}
			], true, Keep);
		check(fn);
		var opcodes:Map<Int, Bool> = [];
		var body = IrBodyBuilder.encode(fn);
		for (row in 0...body.rowLimit())
			opcodes.set(body.opcode(row), true);
		for (opcode in 0...compiler.ir.model.IrOpcode.COUNT)
			if (!opcodes.exists(opcode))
				throw 'The test covers no row with opcode $opcode';
		expect(body.blockCount() == blocks.length, "block count");
		expect(body.blockId(1) == 10 && body.terminatorRow(blocks.length - 2) == -1
			&& body.firstRow(blocks.length - 1) == -1
			&& body.terminatorRow(blocks.length - 1) == -1, "blocks without terminators");
		var branch = body.terminatorRow(0);
		expect(body.opcode(branch) == compiler.ir.model.IrOpcode.Branch && body.successorCount(branch) == 2
			&& body.successor(branch, 0) == 1
			&& body.successor(branch, 1) == 2, "branch successors");
		var switchRow = body.terminatorRow(6);
		expect(body.opcode(switchRow) == compiler.ir.model.IrOpcode.Switch && body.successorCount(switchRow) == 4
			&& body.successor(switchRow, 2) == 5 && body.successor(switchRow, 3) == 6, "switch successors");
		expect(body.definingRow(IrValueId.of(phi.id)) == 0 && body.definingRow(IrValueId.of(a.id)) == -1,
			"defining rows");
		expect(body.valueName(IrValueId.of(phi.id)) == "phi"
			&& body.valueTypeId(IrValueId.of(a.id)) == body.valueTypeId(IrValueId.of(b.id)), "value columns");
		expect(body.operandCount(0) == 2 && body.operand(0, 1) == IrValueId.of(b.id) && body.auxInt(0, 1) == 2,
			"phi inputs");
		var methodRow = -1, row = body.firstRow(0);
		while (row >= 0 && methodRow < 0) {
			if (body.opcode(row) == compiler.ir.model.IrOpcode.MethodCall)
				methodRow = row;
			row = body.nextRow(row);
		}
		expect(body.symbol(methodRow).name == "get" && body.operand(methodRow, 0) == IrValueId.of(o.id), "method call");
		edits(body);
		// A function with no blocks, no arguments and a second value table round-trips too.
		nextId = 0;
		check(new IrFunction("Main.empty", [], Void, [], Ordinary));
		// The check catches a value whose id carries two types: one column cannot hold both.
		var clash = new IrBlock(0);
		clash.instructions.push(new Located(ConstInt(new IrValue(0, "x", I32), 1), user));
		clash.terminator = new Located(Return(new IrValue(0, "x", I64)), user);
		if (IrBody.roundTripDifference(new IrFunction("Main.clash", [], I32, [clash], Ordinary)) == null)
			throw "A value id with two types must not round-trip";
		// The pipeline's round trip is its own option, off by default, and implies verification.
		var options = compiler.CompileOptions.fromArguments(["--no-verify-ir", "--check-ir-body"]);
		expect(!new compiler.CompileOptions().checkIrBody, "the body check is off by default");
		bodyPasses();
		expect(options.checkIrBody && options.verifyIr && options.arguments().join(" ") == "--check-ir-body",
			"the body check as a flag");
	}

	static function block(id:Int, instructions:Array<IrInstruction>, terminator:Null<IrTerminator>):IrBlock {
		var where = SourceProvenance.generated("body-pass-test"), result = new IrBlock(id);
		for (instruction in instructions)
			result.instructions.push(new Located(instruction, where));
		if (terminator != null)
			result.terminator = new Located(terminator, where);
		return result;
	}

	/**
	 * Runs a pass on `fn`'s body, which it must change. The edited body keeps a sound layout, and freezes to a compacted copy that
	 * decodes to the same function.
	 */
	static function editsSoundly(what:String, fn:IrFunction,
			bodyPass:(IrBody, compiler.ir.model.IrPassScratch) -> Bool):IrFunction {
		var scratch = new compiler.ir.model.IrPassScratch(), body = IrBodyBuilder.encode(fn);
		if (!bodyPass(body, scratch))
			throw 'IrBody: the $what test function must change';
		var layout = body.layoutDifference();
		if (layout != null)
			throw 'IrBody: $what left a broken layout: $layout';
		var edited = body.toFunction(), frozen = body.freeze(true, scratch.bodyBuilder);
		if (frozen == body || !frozen.frozen || frozen.layoutDifference() != null
			|| IrFunctionStateEquality.difference(edited, frozen.toFunction()) != null)
			throw 'IrBody: $what: the frozen body must be a compacted copy equal to the edited one';
		return edited;
	}

	static function instructionCount(fn:IrFunction):Int {
		var count = 0;
		for (block in fn.blocks)
			count += block.instructions.length;
		return count;
	}

	/**
	 * Runs a pass on `fn` and on its body; both must change it, and the same way. The edited body keeps a sound layout, and
	 * compacts to an equal function.
	 */
	static function samePass(what:String, fn:IrFunction, objectPass:IrFunction->IrFunction,
			bodyPass:(IrBody, compiler.ir.model.IrPassScratch) -> Bool):Void {
		var scratch = new compiler.ir.model.IrPassScratch(),
			body = IrBodyBuilder.encode(fn),
			expected = objectPass(fn);
		if (expected == fn || !bodyPass(body, scratch))
			throw 'IrBody: the $what test function must change';
		var layout = body.layoutDifference();
		if (layout != null)
			throw 'IrBody: $what left a broken layout: $layout';
		var difference = differenceButIds(expected, body);
		if (difference != null)
			throw 'IrBody: $what on a body differs from its object version: $difference';
		var frozen = body.freeze(true, scratch.bodyBuilder);
		if (frozen == body || !frozen.frozen || frozen.layoutDifference() != null
			|| differenceButIds(expected, frozen) != null)
			throw 'IrBody: $what: the frozen body must be a compacted copy equal to the edited one';
	}

	/**
	 * A pipeline stage on bodies against its object version: it changes `fn` into a function that is its frozen body, decoding
	 * to the object result but for how values are numbered; and it gives back a function it leaves as it was as the same object.
	 */
	static function sameStage(what:String, fn:IrFunction, expected:IrFunction,
			stage:(IrFunction, compiler.ir.model.IrPassScratch) -> IrFunction):Void {
		var scratch = new compiler.ir.model.IrPassScratch();
		var result = stage(fn, scratch);
		if (expected == fn || result == fn)
			throw 'IrBody: the $what test function must change';
		var body = result.body;
		if (body == null || body.layoutDifference() != null)
			throw 'IrBody: $what must give a function that is its body';
		// A body no cache holds is the stage's own: edited in place, not copied.
		if (!body.frozen && fn.body != body)
			throw 'IrBody: $what must edit the body it owns in place';
		var difference = differenceButIds(expected, body);
		if (difference != null)
			throw 'IrBody: $what on a body differs from its object version: $difference';
		var unchanged = new IrFunction("Main.unchanged", [], Void, [block(0, [], Return(value("nothing", Void)))],
			Ordinary);
		if (stage(unchanged, scratch) != unchanged)
			throw 'IrBody: $what must give back a function it does not change';
	}

	/**
	 * Where `expected` and the function `body` is first differ, but for value ids: a pass on bodies numbers the values it adds
	 * from the body's next id, its object version from the decoding's, so both are compared renumbered (`IrBodyBuilder.renumbered`).
	 */
	static function differenceButIds(expected:IrFunction, body:IrBody):Null<String>
		return IrFunctionStateEquality.difference(IrBodyBuilder.renumbered(IrBodyBuilder.encode(expected)).toFunction(),
			IrBodyBuilder.renumbered(body).toFunction());

	/** A thaw of a frozen body shares its columns until its first edit, which leaves the frozen body as it was. */
	static function sharedThaw(fn:IrFunction):Void {
		var frozen = IrBodyBuilder.encode(fn).freeze(false);
		var copy = frozen.thaw(), untouched = frozen.thaw();
		if (copy.edited || IrFunctionStateEquality.difference(fn, untouched.toFunction()) != null)
			throw 'IrBody: a thaw must read as the body it was thawed from';
		copy.removeRow(0, copy.firstRow(0));
		if (IrFunctionStateEquality.difference(fn, frozen.toFunction()) != null
			|| IrFunctionStateEquality.difference(fn, untouched.toFunction()) != null)
			throw 'IrBody: an edit of a thaw changed the frozen body or another thaw of it';
		if (IrFunctionStateEquality.difference(fn, copy.toFunction()) == null)
			throw 'IrBody: the edit of a thaw must change it';
	}

	/**
	 * Rows made or copied here and linked before, after or into new blocks; a block's tail moved to another. The layout stays
	 * sound and the decoded function has the rows where they were linked.
	 */
	static function construction(body:IrBody):Void {
		var where = compiler.ir.model.IrPosition.generated("construction-test"), int = body.typeId(I32);
		var made = body.newValue("made", int);
		body.beginRow();
		var row = body.endRow(compiler.ir.model.IrOpcode.ConstInt, made, 42, where);
		var first = body.firstRow(0);
		body.linkBefore(0, body.nextRow(first), row);
		expect(body.nextRow(first) == row && body.definingRow(made) == row && body.layoutDifference() == null,
			"linking a made row");
		var sum = body.newValue("sum", int);
		body.beginRow();
		body.pushOperand(made);
		body.pushOperand(made);
		var add = body.endRow(compiler.ir.model.IrOpcode.Add, sum, 0, where);
		body.linkAfter(0, row, add);
		var values = [for (_ in 0...body.valueLimit()) -1];
		var copiedValue = body.newValue("copied", int);
		values[sum] = copiedValue;
		var copy = body.copyRow(body, add, values);
		var count = body.blockCount();
		body.addBlock(count, 99);
		body.linkAfter(count, -1, copy);
		expect(body.operand(copy, 0) == made && body.output(copy) == copiedValue && body.firstRow(count) == copy
			&& body.layoutDifference() == null, "copying a row into a new block");
		var moved = body.nextRow(add);
		body.moveTail(0, moved, count);
		expect(body.nextRow(add) == -1 && body.lastRow(0) == add && body.nextRow(copy) == moved
			&& body.layoutDifference() == null, "moving a block's tail");
		var decoded = body.toFunction();
		expect(decoded.blocks[0].instructions.length == 3 && decoded.blocks[0].terminator == null
			&& decoded.blocks[count].id == 99
			&& decoded.blocks[count].terminator != null, "the decoded rows are where they were linked");
	}

	/** Edits keep the layout sound and say what changed; a frozen body refuses them; a thawed copy takes them. */
	static function edits(source:IrBody):Void {
		var body = source.thaw();
		var last = body.lastRow(0), before = body.previousRow(last);
		var removedOutput = body.output(before);
		body.removeRow(0, before);
		expect(body.previousRow(last) != before && body.definingRow(removedOutput) == -1
			&& body.layoutDifference() == null, "removing a row");
		body.addPhiInput(body.firstRow(0), 7, body.argument(0));
		expect(body.operandCount(body.firstRow(0)) == 3 && body.auxInt(body.firstRow(0), 2) == 7
			&& body.layoutDifference() == null, "adding a phi input moves its runs");
		body.removePhiInput(body.firstRow(0), 0);
		expect(body.operandCount(body.firstRow(0)) == 2 && body.auxInt(body.firstRow(0), 0) == 2,
			"removing a phi input");
		var blocks = body.blockCount();
		body.removeBlock(blocks - 1);
		expect(body.blockCount() == blocks - 1 && body.layoutDifference() == null, "removing a block");
		var dropped = body.thaw();
		dropped.removeRow(0, dropped.previousRow(dropped.lastRow(0)));
		expect(dropped.freeze(false) == dropped && dropped.frozen, "a body the compile drops freezes as it is");
		var frozen = body.freeze(true);
		expect(frozen != body && frozen.frozen && frozen.layoutDifference() == null
			&& IrFunctionStateEquality.difference(body.toFunction(), frozen.toFunction()) == null,
			"freezing a retained body compacts");
		var refused = false;
		try
			frozen.setAux(frozen.firstRow(0), 0)
		catch (_:compiler.core.InternalError)
			refused = true;
		expect(refused, "a frozen body refuses edits");
		construction(source.thaw());
		var shared = source.freeze(true),
			row = shared.firstRow(0),
			aux = shared.aux(row),
			changed = shared.withAuxes([row], [aux + 1]);
		expect(changed.frozen && changed.aux(row) == aux + 1 && shared.aux(row) == aux
			&& changed.opcode(row) == shared.opcode(row), "a body that shares columns but for its auxiliary fields");
		var unedited = source.thaw();
		expect(unedited.freeze(true) == unedited, "freezing an unedited body keeps it");
		renumbering(source.thaw());
	}

	/** A body renumbered (`IrBodyBuilder.renumbered`) names its arguments first, then each row's output in row order. */
	static function renumbering(body:IrBody):Void {
		// A value made now takes the next id, above every other, though its row goes first.
		var first = body.firstRow(0);
		while (body.opcode(first) == compiler.ir.model.IrOpcode.Phi)
			first = body.nextRow(first);
		var made = body.newValue("made", body.typeId(I32));
		body.beginRow();
		body.linkBefore(0, first, body.endRow(compiler.ir.model.IrOpcode.ConstInt, made, 3, body.position(first)));
		var renumbered = IrBodyBuilder.renumbered(body), next = 0, ordered = true, named = false;
		for (index in 0...renumbered.argumentCount())
			ordered = ordered && (renumbered.argument(index):Int) == next++;
		for (block in 0...renumbered.blockCount()) {
			var row = renumbered.firstRow(block);
			while (row >= 0) {
				var output = renumbered.output(row);
				if (output.exists() && (output:Int) >= renumbered.argumentCount()) {
					ordered = ordered && (output:Int) == next++;
					named = named || renumbered.valueName(output) == "made"
						&& (output:Int) < renumbered.valueLimit() - 1;
				}
				row = renumbered.nextRow(row);
			}
		}
		expect(ordered && named && renumbered.layoutDifference() == null,
			"renumbering names values in the order they first appear");
		expect(renumbered.instructionCount() == body.instructionCount()
			&& IrFunctionStateEquality.sameBodies(renumbered, IrBodyBuilder.renumbered(renumbered)),
			"renumbering keeps every row and is stable");
	}

	static function bodyPasses():Void {
		nextId = 0;
		var condition = value("condition", Bool),
			x = value("x", I32),
			dead = value("dead", I32),
			deadSum = value("deadSum", I32),
			kept = value("kept", I32);
		expect(instructionCount(editsSoundly("dead pure values", new IrFunction("Main.dead", [condition, x], I32, [
			block(0, [ConstInt(dead, 1), Add(deadSum, dead, x), Add(kept, x, x)], Return(kept))
		], Ordinary), (body, scratch) -> compiler.ir.passes.cleanup.IrDeadPureValues.runBody(body, scratch))) == 1,
			"dead pure values leave the one used");
		editsSoundly("jump threading", new IrFunction("Main.bridges", [condition, x], I32, [
			block(0, [], Branch(condition, 1, 2)),
			block(1, [], Jump(3)),
			block(2, [], Jump(4)),
			block(4, [], Jump(3)),
			block(3, [], Return(x))
		], Ordinary), (body, scratch) -> compiler.ir.passes.cleanup.IrJumpThreading.runBody(body, scratch));
		var yes = value("yes", Bool),
			no = value("no", Bool),
			joined = value("joined", Bool),
			one = value("one", I32),
			two = value("two", I32);
		editsSoundly("constant branches", new IrFunction("Main.constants", [condition, x], I32, [
			block(0, [], Branch(condition, 1, 2)),
			block(1, [ConstBool(yes, true)], Jump(3)),
			block(2, [ConstBool(no, false)], Jump(3)),
			block(3, [Phi(joined, [{block: 1, value: yes}, {block: 2, value: no}])], Branch(joined, 4, 5)),
			block(4, [ConstInt(one, 1)], Return(one)),
			block(5, [ConstInt(two, 2)], Return(two))
		], Ordinary),
			(body, scratch) -> compiler.ir.passes.cleanup.IrJumpThreading.threadConstantBranchesBody(body, scratch));
		var area = value("area", compiler.ir.passes.scalars.IrHlFrameStorage.AREA),
			size = value("size", I32),
			offset = value("offset", I32),
			stored = value("stored", Void),
			loaded = value("loaded", I32),
			make = IrSymbol.of(compiler.ir.passes.scalars.IrHlFrameStorage.RESULT_AREA),
			store = IrSymbol.of(compiler.ir.passes.scalars.IrHlFrameStorage.AREA_STORE),
			load = IrSymbol.of(compiler.ir.passes.scalars.IrHlFrameStorage.AREA_LOAD);
		expect(instructionCount(editsSoundly("result area promotion", new IrFunction("Main.area", [
			condition,
			x
		], I32, [
			block(0, [
				ConstInt(size, 8),
				ConstInt(offset, 0),
				Call(area, make, [size]),
				Call(stored, store, [area, offset, x]),
				Call(loaded, load, [area, offset])
			], Return(loaded))
		], Ordinary), (body, _) -> compiler.ir.passes.scalars.IrResultAreaPromotion.runBody(body))) == 2,
			"a promoted result area leaves only its constants");
		var receiver = value("receiver", Obj("Point")),
			firstCheck = value("firstCheck", Void),
			secondCheck = value("secondCheck", Void),
			check = IrSymbol.of(compiler.ir.names.IrReceiverCheck.NAME);
		expect(instructionCount(editsSoundly("receiver check elision", new IrFunction("Main.checks", [
			condition,
			x,
			receiver
		], I32, [
			block(0, [Call(firstCheck, check, [receiver])], Jump(1)),
			block(1, [Call(secondCheck, check, [receiver])], Return(x))
		], Ordinary), (body, scratch) -> compiler.ir.passes.cleanup.IrReceiverCheckElision.runBody(body, scratch)))
			== 1,
			"the second receiver check goes");
		var point = value("point", Obj("Point")), reloaded = value("reloaded", I32);
		expect(instructionCount(editsSoundly("load-store forwarding", new IrFunction("Main.fields", [
			condition,
			x,
			point
		], I32, [
			block(0, [FieldSet(point, "x", x), FieldGet(reloaded, point, "x")], Return(reloaded))
		], Ordinary), (body, scratch) -> compiler.ir.passes.cleanup.IrLoadStoreForwarding.runBody(body, null, scratch)))
			== 1,
			"the reload is forwarded");
		var real = value("real", F64), two = value("two", F64), half = value("half", F64);
		editsSoundly("strength reduction", new IrFunction("Main.halve", [real], F64, [
			block(0, [ConstFloat(two, 2.0), Div(half, real, two)], Return(half))
		], Ordinary), (body, scratch) -> compiler.ir.passes.cleanup.IrStrengthReduction.runBody(body));
		scalarReplacement();
		copyElision();
		var shared = value("shared", F64);
		sharedThaw(new IrFunction("Main.shared", [real], F64, [
			block(0, [ConstFloat(two, 2.0), Div(shared, real, two)], Return(shared))
		], Ordinary));
	}

	static function field(name:String, type:IrType, ?nativeSize:Int):IrObjectField
		return nativeSize == null ? {name: name, type: type} : {
			name: name,
			type: type,
			nativeLayout: {
				offset: 0,
				size: nativeSize,
				alignment: nativeSize,
				signed: true,
				inlineRecord: false
			}
		};

	static function object(name:String, isValue:Bool, fields:Array<IrObjectField>):IrObject
		return {
			name: name,
			isValue: isValue,
			base: null,
			interfaces: [],
			fields: fields,
			methods: []
		};

	/**
	 * Scalar replacement with phis, zero defaults and narrowed stores; phis declined, the ids they took skipped; nested values,
	 * one declined and rolled back before another goes through; a fresh value copied into a parent's inline slot, expanded and through `placeInSlot`.
	 */
	static function scalarReplacement():Void {
		nextId = 0;
		var objects = compiler.ir.model.IrObjectTable.of([
			"Point" => object("Point", true, [field("x", I32, 1), field("y", F32), field("z", I32)]),
			"Inner" => object("Inner", true, [field("a", I32), field("b", I32)]),
			"Outer" => object("Outer", true, [field("inner", Obj("Inner")), field("w", I32)]),
			"Pair" => object("Pair", true, [field("x", I32), field("y", I32)]),
			"Loose" => object("Loose", true, [field("x", I32), field("o", Nullable(Obj("Pair")))]),
			"Holder" => object("Holder", false, [field("pair", Obj("Pair")), field("loose", Obj("Loose"))])
		]);
		var condition = value("condition", Bool),
			x = value("x", I32),
			single = value("single", F32),
			point = value("point", Obj("Point")),
			read = value("read", I32),
			one = value("one", I32),
			bumped = value("bumped", I32),
			readY = value("readY", F32),
			readZ = value("readZ", I32),
			sum = value("sum", I32);
		var loop = new IrFunction("Main.loop", [condition, x, single], I32, [
			block(0, [ValueInit(point), FieldSet(point, "x", x), FieldSet(point, "y", single)], Jump(1)),
			block(1, [FieldGet(read, point, "x")], Branch(condition, 2, 3)),
			block(2, [ConstInt(one, 1), Add(bumped, read, one), FieldSet(point, "x", bumped)], Jump(1)),
			block(3, [FieldGet(readY, point, "y"), FieldGet(readZ, point, "z"), Add(sum, read, readZ)], Return(sum))
		], Ordinary);
		samePass("scalar replacement with phis", loop,
			fn -> compiler.ir.passes.scalars.IrScalarReplacement.rewrite(fn, objects, true),
			(body, scratch) -> compiler.ir.passes.scalars.IrScalarReplacement.runBody(body, objects, scratch, true));
		var declinedPair = value("declinedPair", Obj("Pair")),
			pairRead = value("pairRead", I32),
			declined = value("declined", Obj("Outer")),
			declinedInner = value("declinedInner", Obj("Inner")),
			joined = value("joined", I32),
			outer = value("outer", Obj("Outer")),
			inner = value("inner", Obj("Inner")),
			a = value("a", I32),
			b = value("b", I32),
			total = value("total", I32);
		var nested = new IrFunction("Main.nested", [condition, x], I32, [
			block(0, [
				ValueInit(declinedPair),
				ValueInit(declined),
				FieldGet(declinedInner, declined, "inner"),
				ValueInit(outer),
				FieldGet(inner, outer, "inner"),
				FieldSet(inner, "a", x),
				FieldGet(a, inner, "a"),
				FieldGet(b, inner, "b"),
				Add(total, a, b)
			], Branch(condition, 1, 2)),
			block(1, [FieldSet(declinedInner, "a", x), FieldSet(declinedPair, "x", x)], Jump(2)),
			block(2, [FieldGet(joined, declinedInner, "a"), FieldGet(pairRead, declinedPair, "x")], Return(total))
		], Ordinary);
		samePass("nested scalar replacement", nested,
			fn -> compiler.ir.passes.scalars.IrScalarReplacement.rewrite(fn, objects),
			(body, scratch) -> compiler.ir.passes.scalars.IrScalarReplacement.runBody(body, objects, scratch));
		var holder = value("holder", Obj("Holder")),
			pair = value("pair", Obj("Pair")),
			loose = value("loose", Obj("Loose"));
		var construct = new IrFunction("Main.construct", [holder, x], I32, [
			block(0, [
				ValueInit(pair),
				FieldSet(pair, "x", x),
				FieldSet(holder, "pair", pair),
				ValueInit(loose),
				FieldSet(loose, "x", x),
				FieldSet(holder, "loose", loose)
			], Return(x))
		], Ordinary);
		samePass("construction in place", construct,
			fn -> compiler.ir.passes.scalars.IrScalarReplacement.rewrite(fn, objects, false, true),
			(body, scratch) -> compiler.ir.passes.scalars.IrScalarReplacement.runBody(body, objects, scratch, false,
			true));
		sameStage("scalar replacement stage", construct,
			compiler.ir.passes.scalars.IrScalarReplacement.rewrite(construct, objects, false, true),
			(fn, scratch) -> compiler.ir.passes.scalars.IrScalarReplacement.rewriteBody(fn, objects, scratch, true));
	}

	/** A value copy passed to a callee that only reads it is replaced by its source, and the callee is consulted. */
	static function copyElision():Void {
		nextId = 0;
		var parameter = value("parameter", Obj("Pair")), field = value("field", I32);
		var reader = new IrFunction("Main.reader", [parameter], I32, [block(0, [FieldGet(field, parameter, "x")],
			Return(field))], Ordinary);
		var source = value("source", Obj("Pair")),
			copy = value("copy", Obj("Pair")),
			fed = value("fed", I32),
			result = value("result", I32);
		var main = block(0, [], Return(result));
		main.instructions.push(new Located(ValueInit(copy), SourceProvenance.generated("value-copy")));
		for (instruction in [
			FieldGet(fed, source, "x"),
			FieldSet(copy, "x", fed),
			Call(result, IrSymbol.of("Main.reader"), [copy])
		])
			main.instructions.push(new Located(instruction, SourceProvenance.generated("body-pass-test")));
		var fn = new IrFunction("Main.copies", [source], I32, [main], Ordinary);
		var readerBody = IrBodyBuilder.encode(reader);
		var callees = new KnownCallees(["Main.reader" => readerBody]);
		expect(compiler.ir.passes.cleanup.IrCopyElision.hasCopiesBody(IrBodyBuilder.encode(fn))
			&& !compiler.ir.passes.cleanup.IrCopyElision.hasCopiesBody(readerBody), "finding value copies");
		var elided = editsSoundly("copy elision", fn,
			(body, scratch) -> compiler.ir.passes.cleanup.IrCopyElision.runBody(body, callees, scratch));
		expect(!compiler.ir.passes.cleanup.IrCopyElision.hasCopiesBody(IrBodyBuilder.encode(elided))
			&& callees.consulted.indexOf("Main.reader") >= 0, "copy elision passes the source and consults the callee");
	}

	static function check(fn:IrFunction):Void {
		var difference = IrBody.roundTripDifference(fn);
		if (difference != null)
			throw 'Round trip of ${fn.name} failed: $difference';
		var decoded = IrBodyBuilder.encode(fn).toFunction();
		if (!IrFunctionStateEquality.same(decoded, fn))
			throw 'Round trip of ${fn.name} is not symmetric';
	}

	static function expect(condition:Bool, what:String):Void
		if (!condition)
			throw 'IrBody: $what';
}

/** Callees for copy elision: the bodies given, no methods, and each name consulted. */
class KnownCallees implements compiler.ir.passes.cleanup.IrCopyElision.IrCopyElisionCallees {
	final bodies:Map<String, IrBody>;
	public final consulted:Array<String> = [];

	public function new(bodies:Map<String, IrBody>)
		this.bodies = bodies;

	public function bodyOf(name:String):Null<IrBody>
		return bodies.get(name);

	public function resolveMethod(receiver:IrType, method:String):Null<String>
		return null;

	public function consult(name:String):Void
		consulted.push(name);
}
