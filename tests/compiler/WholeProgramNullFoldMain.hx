import compiler.core.Symbol.SymbolMap;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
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

	static function main():Void {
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
				IrWholeProgramNullFold.prunePreservingMethodDeclarations(program, ["install"], use);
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
