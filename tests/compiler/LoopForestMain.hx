import compiler.ir.analysis.IrLoopForest;
import compiler.ir.cfg.IrBodyGraph;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPosition;

/** The loops of a body (`IrLoopForest`): nesting, innermost loops and membership. */
class LoopForestMain {
	static function expect(value:Bool, message:String):Void
		if (!value)
			throw message;

	static function checkSharedBackEdges():Void {
		var b = new IrBuilder(), choice = b.argument("choice", I32);
		var header = b.createBlock(),
			split = b.createBlock(),
			left = b.createBlock(),
			right = b.createBlock(),
			dead = b.createBlock(),
			exit = b.createBlock();
		b.jump(header);
		b.select(header);
		b.switchOn(choice, [header, split], exit);
		b.select(split);
		b.branch(b.constBool(true), left, right);
		for (block in [left, right]) {
			b.select(block);
			b.jump(header);
		}
		b.select(dead);
		b.jump(split);
		b.select(exit);
		b.returnValue(choice);
		var body = b.finish("shared", I32, Ordinary).body;
		var forest = new IrLoopForest(body, new IrBodyGraph().reset(body));
		expect(forest.count() == 1 && forest.header(0) == header.id && forest.parent(0) == -1,
			"self edge and both latches belong to one loop");
		for (block in [header, split, left, right])
			expect(forest.loopOf(block.id) == 0, "back edges share their predecessor");
		expect(forest.loopOf(dead.id) == -1 && forest.loopOf(exit.id) == -1, "exclude dead and exit blocks");
	}

	/** Two nested counted loops: `i` from 0 by 1 outside, `j` from `n` by -2 inside. */
	static function main():Void {
		checkSharedBackEdges();
		var b = new IrBuilder(),
			n = b.argument("n", I32),
			zero = b.constInt(0),
			entry = b.currentBlock(),
			outer = b.createBlock(),
			inner = b.createBlock(),
			innerBody = b.createBlock(),
			latch = b.createBlock(),
			exit = b.createBlock();
		b.jump(outer);
		b.select(outer);
		var i = b.freshValue("i", I32),
			j = b.freshValue("j", I32),
			iNext = b.freshValue("iNext", I32),
			jNext = b.freshValue("jNext", I32);
		b.rowsIn(b.currentBlock()).phi(i, [
			{block: entry.id, value: zero},
			{block: latch.id, value: iNext}
		], IrPosition.generated("test"));
		b.branch(b.less(i, n), inner, exit);
		b.select(inner);
		b.rowsIn(b.currentBlock()).phi(j, [
			{block: outer.id, value: n},
			{block: innerBody.id, value: jNext}
		], IrPosition.generated("test"));
		b.branch(b.less(zero, j), innerBody, latch);
		b.select(innerBody);
		b.rowsIn(b.currentBlock()).binary(IrOpcode.Sub, jNext, j, b.constInt(2),
			IrPosition.generated("test"));
		b.jump(inner);
		b.select(latch);
		b.rowsIn(b.currentBlock()).binary(IrOpcode.Add, iNext, i, b.constInt(1),
			IrPosition.generated("test"));
		b.jump(outer);
		b.select(exit);
		b.returnValue(i);
		var body = b.finish("loops", I32, Ordinary).body,
			forest = new IrLoopForest(body, new IrBodyGraph().reset(body));
		expect(forest.count() == 2, 'two loops, found ${forest.count()}');
		var outerLoop = forest.loopOf(outer.id), innerLoop = forest.loopOf(inner.id);
		expect(outerLoop >= 0 && innerLoop >= 0 && outerLoop != innerLoop, "each header has its own loop");
		expect(forest.parent(innerLoop) == outerLoop && forest.depth(innerLoop) == 2,
			"the inner loop nests in the outer one");
		expect(forest.loopOf(latch.id) == outerLoop && forest.loopOf(innerBody.id) == innerLoop, "innermost loops");
		expect(forest.contains(outerLoop, innerBody.id) && !forest.contains(innerLoop, latch.id)
			&& forest.depthOf(exit.id) == 0, "membership");
	}
}
