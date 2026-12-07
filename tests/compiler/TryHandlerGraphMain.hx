import compiler.core.InternalError;
import compiler.ir.cfg.IrBodyGraph;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.verify.IrVerifier;

/**
 * The handlers of a body's graph with handler edges (`IrBodyGraph.reset`): the innermost handler at each block's entry,
 * an edge from every block a handler covers, and handler states that differ by path, which make them dynamic and which
 * the IR verifier rejects, as it rejects a handler that does not begin with its Catch (`IrVerifier.verifyHandlers`).
 */
class TryHandlerGraphMain {
	static function expect(value:Bool, message:String):Void
		if (!value)
			throw message;

	static function successors(graph:IrBodyGraph, id:Int):Array<Int>
		return [for (index in 0...graph.successorCount(id)) graph.successor(id, index)];

	/** Verifies a program of just `fn`, expecting the verifier to reject it with a message containing `expected`. */
	static function expectRejected(fn:IrFunction, expected:String):Void {
		var program = new IrProgram(fn.name);
		program.functions = [fn];
		try {
			IrVerifier.verify(program);
		} catch (error:InternalError) {
			if (error.message.indexOf(expected) < 0)
				throw '${fn.name} was rejected for another reason: ${error.message}';
			return;
		}
		throw '${fn.name} verified, though $expected';
	}

	static function main():Void {
		nested();
		differingJoin();
		endingOuterFirst();
		handlerPhi();
		Sys.println("PASS: try handler graph");
	}

	/** An inner try inside an outer one; the inner handler is covered by the outer. */
	static function nested():Void {
		var b = new IrBuilder(),
			outerHandler = b.createBlock(),
			afterOuter = b.createBlock(),
			region = b.createBlock(),
			innerHandler = b.createBlock(),
			innerBody = b.createBlock(),
			afterInner = b.createBlock();
		b.beginTry(outerHandler, afterOuter);
		b.jump(region);
		b.select(region);
		b.beginTry(innerHandler, afterInner);
		b.jump(innerBody);
		b.select(innerBody);
		b.endTry(innerHandler);
		b.jump(afterInner);
		b.select(innerHandler);
		b.caught();
		b.jump(afterInner);
		b.select(afterInner);
		b.endTry(outerHandler);
		b.jump(afterOuter);
		b.select(outerHandler);
		b.caught();
		b.jump(afterOuter);
		b.select(afterOuter);
		b.returnValue(b.constInt(0));
		var body = b.finish("nested", I32, Ordinary).body, graph = new IrBodyGraph().reset(body, true);
		expect(graph.staticHandlers, "nested tries have one handler per point");
		expect(graph.handlerAtEntry(region.id) == outerHandler.id, "the outer try covers the inner one's start");
		expect(graph.handlerAtEntry(innerBody.id) == innerHandler.id, "the inner try covers its body");
		expect(graph.handlerAtEntry(innerHandler.id) == outerHandler.id, "the outer try covers the inner handler");
		expect(graph.handlerAtEntry(afterInner.id) == outerHandler.id,
			"the inner try's end restores the outer handler");
		expect(graph.handlerAtEntry(outerHandler.id) == -1 && graph.handlerAtEntry(afterOuter.id) == -1,
			"nothing covers the outer handler or what follows the outer try");
		expect(graph.outerHandler(innerHandler.id) == outerHandler.id && graph.outerHandler(outerHandler.id) == -1,
			"each handler knows the one its try began under");
		expect(graph.isHandler(innerHandler.id) && graph.isHandler(outerHandler.id) && !graph.isHandler(region.id),
			"only the handlers are handlers");
		expect(successors(graph, innerHandler.id).indexOf(outerHandler.id) >= 0,
			"an exception in the inner handler reaches the outer handler");
		expect(successors(graph, afterInner.id).indexOf(outerHandler.id) >= 0,
			"the outer handler covers what follows the inner try");
		expect(successors(graph, afterOuter.id).indexOf(outerHandler.id) < 0,
			"what follows the outer try does not reach its handler");
		var plain = new IrBodyGraph().reset(body);
		expect(successors(plain, region.id).indexOf(outerHandler.id) < 0,
			"without handler edges only the block beginning a try reaches its handler");
	}

	/** A join entered from inside a try on one path and outside it on the other. */
	static function differingJoin():Void {
		var b = new IrBuilder(),
			condition = b.argument("condition", Bool),
			inside = b.createBlock(),
			outside = b.createBlock(),
			handler = b.createBlock(),
			after = b.createBlock(),
			join = b.createBlock();
		b.branch(condition, inside, outside);
		b.select(inside);
		b.beginTry(handler, after);
		b.jump(join);
		b.select(outside);
		b.jump(join);
		b.select(join);
		b.returnValue(b.constInt(0));
		b.select(handler);
		b.caught();
		b.jump(after);
		b.select(after);
		b.returnValue(b.constInt(1));
		var fn = b.finish("differing", I32, Ordinary);
		expect(!new IrBodyGraph().reset(fn.body, true).staticHandlers, "a join with two handler states is dynamic");
		expectRejected(fn, "differs by path");
	}

	/** A try that ends before the try begun inside it; every path then agrees, so only the end itself is wrong. */
	static function endingOuterFirst():Void {
		var b = new IrBuilder(),
			outerHandler = b.createBlock(),
			innerHandler = b.createBlock(),
			after = b.createBlock();
		b.beginTry(outerHandler, after);
		b.beginTry(innerHandler, after);
		b.endTry(outerHandler);
		b.jump(after);
		b.select(outerHandler);
		b.caught();
		b.jump(after);
		b.select(innerHandler);
		b.caught();
		b.endTry(outerHandler);
		b.jump(after);
		b.select(after);
		b.returnValue(b.constInt(0));
		var fn = b.finish("crossed", I32, Ordinary);
		expect(!new IrBodyGraph().reset(fn.body, true).staticHandlers,
			"ending a try that is not the innermost is dynamic");
		expectRejected(fn, "differs by path");
	}

	/** A handler with a phi before its Catch, which no edge an exception takes into it could assign. */
	static function handlerPhi():Void {
		var b = new IrBuilder(),
			entry = b.currentBlock(),
			handler = b.createBlock(),
			after = b.createBlock();
		var one = b.constInt(1);
		b.beginTry(handler, after);
		b.endTry(handler);
		b.jump(after);
		b.select(handler);
		var value = b.phi(I32, [{block: entry.id, value: one}]);
		b.caught();
		b.returnValue(value);
		b.select(after);
		b.returnValue(b.constInt(0));
		expectRejected(b.finish("handlerPhi", I32, Ordinary), "does not begin with its Catch");
	}
}
