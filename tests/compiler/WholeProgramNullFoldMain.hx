import compiler.core.Symbol.SymbolMap;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.analysis.IrReachability.IrBodyEdges;
import compiler.ir.passes.cleanup.IrWholeProgramNullFold;
import compiler.ir.passes.cleanup.IrWholeProgramNullFold.IrNullFoldCache;
import compiler.ir.passes.cleanup.IrWholeProgramNullFold.IrNullFoldFacts;
import compiler.query.WrittenQueryKind;

class WholeProgramNullFoldMain {
	static function writer(writes:Bool):IrFunction {
		var b = new IrBuilder();
		if (writes)
			b.globalSet("hook", b.constString("installed"));
		b.returnVoid();
		var fn = b.finish("install", Void, Ordinary);
		fn.encodedBody().freeze(false);
		return fn;
	}

	static function checkEdges():Void {
		var b = new IrBuilder();
		var receiver = b.argument("receiver", Obj("Owner"));
		b.call("before", [], I32);
		b.methodCall(receiver, "handle", [], I32);
		b.returnValue(b.call("after", [], I32));
		var fn = b.finish("caller", I32, Ordinary);
		var full = IrBodyEdges.of(fn);
		var dispatch = IrBodyEdges.forDispatchWalk(fn.encodedBody());
		var at = 0, mentioned = false;
		for (_ in 0...full.count) {
			if (full.kindAt(at) == IrBodyEdges.MENTION)
				mentioned = true;
			at = full.next(at);
		}
		if (!mentioned || dispatch.count != 3)
			throw "invalid dispatch edge count or missing mention";
		var first = 0, second = dispatch.next(first), third = dispatch.next(second);
		if (dispatch.kindAt(first) != IrBodyEdges.CALL || dispatch.kindAt(second) != IrBodyEdges.CLASS_DISPATCH
			|| dispatch.kindAt(third) != IrBodyEdges.CALL)
			throw "invalid dispatch edge sequence";
		if (dispatch.detailAt(first) != null || dispatch.detailAt(third) != null)
			throw "call unexpectedly has a detail";
		switch dispatch.detailAt(second) {
			case Obj("handle"):
			default: throw "missing dispatch method between ordinary calls";
		}
		if (!IrBodyEdges.same(full, IrBodyEdges.of(fn)))
			throw "unstable full edge summary";
	}

	/** Folding the source changes the last write to the target, which needs another round. */
	static function checkCascade(frozen:Bool):Void {
		var b = new IrBuilder();
		b.globalSet("target", b.globalGet("source", Dyn));
		b.returnValue(b.globalGet("target", Dyn));
		var fn = b.finish("main", Dyn, Ordinary);
		if (frozen)
			fn.encodedBody().freeze(false);
		var program = new IrProgram("main");
		program.functions = [fn];
		program.staticFields = [{name: "source", type: Dyn}, {name: "target", type: Dyn}];
		var store = new WrittenQueryKind<SymbolMap<IrNullFoldFacts>>("cascade", true);
		IrWholeProgramNullFold.run(program, null, new IrPassScratch(), true, new IrNullFoldCache(store));
		var body = program.functions[0].encodedBody();
		for (row in body.rows())
			if (body.opcode(row) == IrOpcode.GlobalGet)
				throw "stopped before the newly null write reached its reader";
	}

	static function main():Void {
		checkCascade(true);
		checkCascade(false);
		checkEdges();
		var b = new IrBuilder();
		b.returnValue(b.globalGet("hook", Dyn));
		var reader = b.finish("main", Dyn, Ordinary);
		reader.encodedBody().freeze(false);
		var store = new WrittenQueryKind<SymbolMap<IrNullFoldFacts>>("post-inline test", true);
		var previous:Null<IrNullFoldFacts> = null;

		function check(writes:Bool, known:Bool):Void {
			var install = writer(writes);
			var cache = new IrNullFoldCache(store);
			var facts = cache.facts(reader);
			if (previous != null && previous != facts)
				throw "lost unchanged frozen reader";
			previous = facts;
			for (warm in [true, false]) {
				var program = new IrProgram("main");
				program.functions = [reader, install];
				if (known)
					program.staticFields = [{name: "hook", type: Dyn}];
				var use = warm ? cache : null;
				var changed = IrWholeProgramNullFold.run(program, ["install"], new IrPassScratch(), true, use);
				if (changed != (known && !writes))
					throw "stale global write or declaration";
				var body = program.functions[0].encodedBody();
				for (row in body.rows())
					if (body.opcode(row) == (changed ? IrOpcode.GlobalGet : IrOpcode.ConstNull))
						throw "wrong reader";
			}
		}

		check(false, true);
		check(true, true);
		check(false, true);
		check(false, false);
		Sys.println("PASS: post-inline null folding tracks writer and declaration changes");
	}
}
