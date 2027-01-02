import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrVerifier;
import compiler.ir.inspect.IrInterpreter;
import compiler.ir.passes.IrLoopFieldCarry;

/** What the loop of `step` does besides adding one to `box.x`. */
private enum Also {
	Nothing;
	WritesOther;
	Calls;
	NoEarlierAccess;
}

/** `IrLoopFieldCarry`: which loads of a field a loop writes go, which stay, and that the loop computes what it did before. */
class IrLoopFieldCarryMain {
	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function boxObject():IrObject
		return {
			name: "Box",
			base: null,
			interfaces: [],
			isValue: false,
			fields: [{name: "x", type: I32, nativeLayout: null}],
			methods: []
		};

	static function boxType():IrType
		return Obj(SymbolTable.intern("Box"));

	/**
	 * `step(box, other, n)`: adds one to `box.x` in each of `n` turns and returns the sum of what `box.x` was. With `Calls`,
	 * each turn also calls `bump(box)`, which adds ten; with `WritesOther`, each also writes `other.x`, which may be `box`.
	 */
	static function step(also:Also):IrFunction {
		var b = new IrBuilder();
		var box = b.argument("box", boxType()), other = b.argument("other", boxType()), n = b.argument("n", I32);
		if (also != NoEarlierAccess)
			b.fieldGet(box, "x", I32);
		var entry = b.currentBlock(), header = b.createBlock(), inside = b.createBlock(), exit = b.createBlock();
		var zero = b.constInt(0), one = b.constInt(1);
		b.jump(header);
		b.select(header);
		var indices:Array<IrPhiInput> = [{block: entry.id, value: zero}],
			sums:Array<IrPhiInput> = [{
				block: entry.id,
				value: zero
			}];
		var i = b.phi(I32, indices), sum = b.phi(I32, sums);
		b.branch(b.less(i, n), inside, exit);
		b.select(inside);
		var x = b.fieldGet(box, "x", I32);
		b.fieldSet(box, "x", b.add(x, one));
		if (also == Calls)
			b.call("bump", [box], Void);
		if (also == WritesOther)
			b.fieldSet(other, "x", b.fieldGet(box, "x", I32));
		sums.push({block: inside.id, value: b.add(sum, b.fieldGet(box, "x", I32))});
		indices.push({block: inside.id, value: b.add(i, one)});
		b.jump(header);
		b.select(exit);
		b.returnValue(sum);
		return b.finish("step", I32, Ordinary);
	}

	static function bump():IrFunction {
		var b = new IrBuilder();
		var box = b.argument("box", boxType());
		b.fieldSet(box, "x", b.add(b.fieldGet(box, "x", I32), b.constInt(10)));
		b.returnValue(b.constVoid());
		return b.finish("bump", Void, Ordinary);
	}

	static function outcome(fn:IrFunction, n:Int):Int {
		var b = new IrBuilder();
		var box = b.newObject("Box");
		b.fieldSet(box, "x", b.constInt(3));
		var sum = b.call("step", [box, box, b.constInt(n)], I32);
		b.returnValue(b.add(b.add(sum, sum), b.fieldGet(box, "x", I32)));
		var program = new IrProgram("main");
		program.objects = [boxObject()];
		program.functions = [b.finish("main", I32, Ordinary), fn, bump()];
		IrVerifier.verify(program);
		var result:Dynamic = new IrInterpreter(program).run("main", []);
		return result;
	}

	static function objectTable():IrObjectTable {
		var program = new IrProgram("main");
		program.objects = [boxObject()];
		return IrObjectTable.ofIndex(IrProgramIndex.of(program));
	}

	static function run(fn:IrFunction):IrFunction {
		var scratch = new IrPassScratch(), body = fn.encodedBody();
		var edited = IrLoopFieldCarry.run(body, new IrBodyGraph(), objectTable(),
			() -> IrBodyEdit.acquireBody(body, scratch.bodyBuilder));
		return edited == null ? fn : IrFunction.ofOwnedBody(edited, fn);
	}

	/** The loads in the blocks of the loop: the entry's one is outside it. */
	static function loads(body:IrBody):Int {
		var count = 0;
		for (block in 1...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.FieldGet)
					count++;
				row = body.nextRow(row);
			}
		}
		return count;
	}

	static function check(also:Also, expectedLoads:Int):Void {
		var fn = step(also), rewritten = run(fn);
		var left = loads(rewritten.encodedBody());
		expect(left == expectedLoads, '$also: $left loads in the loop, not $expectedLoads');
		for (n in [0, 1, 5]) {
			var was = outcome(fn, n), now = outcome(rewritten, n);
			expect(was == now, '$also($n): gave $was, now $now');
		}
	}

	static function testCaptureCellNeedsNoPriorAccess():Void {
		var cellName = "$cell:test.fn:sum#0";
		var cellObj:IrObject = {
			name: cellName,
			base: null,
			interfaces: [],
			isValue: false,
			fields: [{name: "value", type: I32, nativeLayout: null}],
			methods: []
		};
		var cellTy:IrType = Obj(SymbolTable.intern(cellName));
		var b = new IrBuilder();
		var cell = b.argument("cell", cellTy), n = b.argument("n", I32);
		var entry = b.currentBlock(), header = b.createBlock(), inside = b.createBlock(), exit = b.createBlock();
		var zero = b.constInt(0), one = b.constInt(1);
		b.jump(header);
		b.select(header);
		var indices:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, indices);
		b.branch(b.less(i, n), inside, exit);
		b.select(inside);
		var v = b.fieldGet(cell, "value", I32);
		b.fieldSet(cell, "value", b.add(v, one));
		indices.push({block: inside.id, value: b.add(i, one)});
		b.jump(header);
		b.select(exit);
		b.returnValue(b.constVoid());
		var fn = b.finish("bumpCell", Void, Ordinary);
		var program = new IrProgram("bumpCell");
		program.objects = [cellObj];
		var scratch = new IrPassScratch(), body = fn.encodedBody();
		var edited = IrLoopFieldCarry.run(body, new IrBodyGraph(), IrObjectTable.ofIndex(IrProgramIndex.of(program)),
			() -> IrBodyEdit.acquireBody(body, scratch.bodyBuilder));
		if (edited == null)
			throw "capture cell must be carried without a prior preheader access";
		expect(loads(edited) == 0, 'capture cell: expected 0 loop loads, got ${loads(edited)}');
		program.functions = [IrFunction.ofOwnedBody(edited, fn)];
		IrVerifier.verify(program);
	}

	static function main():Void {
		// Every load is carried; the one that adding the preheader's makes is not in a loop block.
		check(Nothing, 0);
		// Another reference writes the field: it may be the same object, so every load stays.
		check(WritesOther, 3);
		// The call may write the field: one load after it gives what it left.
		check(Calls, 1);
		// Nothing shows `box` is not null before the loop, which may run no turn: a load there could trap where none did.
		check(NoEarlierAccess, 2);
		testCaptureCellNeedsNoPriorAccess();
		println("IrLoopFieldCarry ok");
	}
}
