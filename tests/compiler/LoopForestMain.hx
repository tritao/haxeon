import compiler.ir.analysis.IrLoopForest;
import compiler.ir.cfg.IrBodyGraph;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBodyBuilder;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPosition;
import compiler.ir.model.SourceProvenance;
import compiler.ir.model.SourceProvenance.Located;

/** The loops of a body (`IrLoopForest`): nesting, innermost loops and membership. */
class LoopForestMain {
	static function expect(value:Bool, message:String):Void
		if (!value)
			throw message;

	/** Two nested counted loops: `i` from 0 by 1 outside, `j` from `n` by -2 inside. */
	static function main():Void {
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
		], IrPosition.of(SourceProvenance.generated("test")));
		b.branch(b.less(i, n), inner, exit);
		b.select(inner);
		b.rowsIn(b.currentBlock()).phi(j, [
			{block: outer.id, value: n},
			{block: innerBody.id, value: jNext}
		], IrPosition.of(SourceProvenance.generated("test")));
		b.branch(b.less(zero, j), innerBody, latch);
		b.select(innerBody);
		b.rowsIn(b.currentBlock()).binary(IrOpcode.Sub, jNext, j, b.constInt(2),
			IrPosition.of(SourceProvenance.generated("test")));
		b.jump(inner);
		b.select(latch);
		b.rowsIn(b.currentBlock()).binary(IrOpcode.Add, iNext, i, b.constInt(1),
			IrPosition.of(SourceProvenance.generated("test")));
		b.jump(outer);
		b.select(exit);
		b.returnValue(i);
		var body = IrBodyBuilder.encode(b.finish("loops", I32, Ordinary)),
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
