import compiler.Frontend;
import compiler.core.DynamicJson;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.analysis.IrLoopBounds;
import compiler.ir.codec.IrBodyCodec;
import compiler.ir.inspect.IrGraphLifetime;
import compiler.ir.inspect.IrOpportunityCensus;
import compiler.ir.passes.IrInliner;

@:access(compiler.ir.inspect.IrOpportunityCensus)
class OpportunityCensusMain {
	static function expect(ok:Bool, message:String):Void {
		if (!ok)
			throw message;
	}

	static function graphLifetimes():Void {
		var program = new IrProgram("caller");
		for (name in ["build", "leak"]) {
			var b = new IrBuilder(), stop = b.argument("stop", Bool), leaf = b.createBlock(), branch = b.createBlock();
			b.branch(stop, leaf, branch);
			b.select(leaf);
			b.returnValue(b.newObject("Link"));
			b.select(branch);
			var parent = b.newObject("Link"),
				child = b.call(name, [b.constBool(true)], Obj(SymbolTable.intern("Link")));
			b.fieldSet(parent, "next", child);
			if (name == "leak")
				b.globalSet("saved", child);
			b.returnValue(parent);
			program.functions.push(b.finish(name, Obj(SymbolTable.intern("Link")), Ordinary));
		}

		// Follow the child through a recursive call, including an escape after the back edge.
		for (name in ["visit", "publish"]) {
			var b = new IrBuilder();
			var link = b.argument("link", Obj(SymbolTable.intern("Link"))),
				next = b.fieldGet(link, "next", Obj(SymbolTable.intern("Link")));
			b.fieldSet(link, "count", b.constInt(1));
			b.call(name, [next], I32);
			if (name == "publish")
				b.globalSet("saved", next);
			b.returnValue(b.constInt(1));
			program.functions.push(b.finish(name, I32, Ordinary));
		}

		var b = new IrBuilder();
		for (name in ["visit", "publish", "external"]) {
			var root = b.call("build", [b.constBool(false)], Obj(SymbolTable.intern("Link")));
			b.call(name, [root], I32);
		}
		var retained = b.call("build", [b.constBool(false)], Obj(SymbolTable.intern("Link"))), later = b.createBlock();
		b.jump(later);
		b.select(later);
		b.call("visit", [retained], I32);
		var returned = b.call("build", [b.constBool(false)], Obj(SymbolTable.intern("Link")));
		b.returnValue(b.fieldGet(returned, "next", Obj(SymbolTable.intern("Link"))));
		var caller = b.finish("caller", Obj(SymbolTable.intern("Link")), Ordinary);
		program.functions.push(caller);
		var before = IrBodyCodec.encode(caller), lifetimes = new IrGraphLifetime(program);
		expect(!lifetimes.isBuilder("leak"), "a builder that publishes a child cannot produce a private graph");
		var row = IrOpportunityCensus.inspect(caller, [], IrObjectTable.of([]), true, null, lifetimes);
		expect(row.graphs.length == 5, "classify each call of the graph builder separately");
		expect(row.graphs[0].scope == "single block", "a recursive visitor may update scalar fields");
		expect(row.graphs[1].scope == "GlobalSet in publish", "a child published by a visitor escapes");
		expect(row.graphs[2].scope == "unknown call external", "unknown calls can retain a graph");
		expect(row.graphs[3].scope == "multiple blocks", "the graph outlives its defining block");
		expect(row.graphs[4].scope == "Return in caller", "returning a child keeps part of the graph alive");
		expect(before.compare(IrBodyCodec.encode(caller)) == 0, "graph census preserves the IR");
		expect(DynamicJson.parse(IrOpportunityCensus.encodeRow(row)).graphs[0].builder == "build",
			"the census names the builder");
	}

	static function collectionLifetimes():Void {
		var program = new IrProgram("use");
		// A prepend loop, with a second variant that retains a node separately.
		for (name in ["chain", "retained"]) {
			var b = new IrBuilder(),
				entry = b.currentBlock(),
				header = b.createBlock(),
				step = b.createBlock(),
				done = b.createBlock();
			var empty = b.constNull(Obj(SymbolTable.intern("Link")));
			var heads:Array<IrPhiInput> = [{block: entry.id, value: empty}];
			b.jump(header);
			b.select(header);
			var head = b.phi(Obj(SymbolTable.intern("Link")), heads);
			b.branch(b.equal(head, empty), step, done);
			b.select(step);
			var node = b.newObject("Link");
			b.fieldSet(node, "next", head);
			if (name == "retained")
				b.globalSet("saved", node);
			heads.push({block: step.id, value: node});
			b.jump(header);
			b.select(done);
			b.returnValue(head);
			program.functions.push(b.finish(name, Obj(SymbolTable.intern("Link")), Ordinary));
		}

		var b = new IrBuilder(), numbers = b.call("__array_alloc_i32", [b.constInt(0)], Array(I32));
		b.call("__array_push_i32", [numbers, b.constInt(42)], I32);
		b.returnValue(numbers);
		program.functions.push(b.finish("numbers", Array(I32), Ordinary));

		b = new IrBuilder();
		var list = b.call("chain", [], Obj(SymbolTable.intern("Link")));
		b.fieldGet(list, "next", Obj(SymbolTable.intern("Link")));
		var data = b.call("numbers", [], Array(I32));
		b.arraySize(data);
		b.arrayGet(data, b.constInt(0), I32);
		for (mode in ["local", "alias", "read"]) {
			var array = b.call("__array_alloc_ref", [b.constInt(1)], Array(Obj(SymbolTable.intern("Link"))));
			var view = b.safeCast(b.toDyn(array), Array(Obj(SymbolTable.intern("Link"))));
			var element = b.newObject("Link");
			if (mode == "alias")
				b.globalSet("saved", element);
			b.arraySet(view, b.constInt(0), element);
			var read = b.arrayGet(view, b.constInt(0), Obj(SymbolTable.intern("Link")));
			if (mode == "read")
				b.globalSet("saved", read);
		}
		b.returnValue(b.constInt(0));
		var caller = b.finish("use", I32, Ordinary);
		program.functions.push(caller);
		var lifetimes = new IrGraphLifetime(program);
		expect(lifetimes.isBuilder("chain") && !lifetimes.isBuilder("retained"), "only private chains qualify");
		var sites = IrOpportunityCensus.inspect(caller, [], IrObjectTable.of([]), true, null, lifetimes).graphs;
		expect(sites.length == 5 && sites[0].kind == "chain" && sites[0].scope == "single block",
			"follow a chain returned from a loop");
		expect(sites[1].kind == "array" && sites[1].builder == "numbers" && sites[1].scope == "single block",
			"follow the result of an array builder");
		expect(sites[2].scope == "single block", "a fresh element can stay in a temporary array");
		expect(sites[3].scope == "GlobalSet in use" && sites[4].scope == "GlobalSet in use",
			"track publication before insertion and after a read through a cast");
	}

	static function main():Void {
		collectionLifetimes();
		graphLifetimes();
		var source =
			'class Box { public var value:Int; public function new() { value=7; } } function scan():Int { var b=new Box(); var sum=0; for(i in 0...10) sum+=b.value; return sum; } function main():Int return 0;';
		var program = Frontend.compile(source);
		IrInliner.run(program, compiler.ir.pipeline.TargetProfile.wasm);
		var objects = IrObjectTable.of([for (object in program.objects) object.name => object]);
		var fn:Null<IrFunction> = null;
		for (candidate in program.functions)
			if (candidate.name == Frontend.functionName("scan"))
				fn = candidate;
		if (fn == null)
			throw "missing scan";
		var before = IrBodyCodec.encode(fn),
			pure = IrLoopBounds.pureNativeCalls(program.natives);
		var row = IrOpportunityCensus.inspect(fn, pure, objects, true);
		expect(row.counts[5] == 1 && row.counts[6] == 1, "fresh ordinary object stays local");
		expect(row.allocations.length == 1 && row.allocations[0].local, "report allocation scope");
		expect(row.allocations[0].reason.contains("ordinary heap objects"), "explain scalar replacement exclusion");
		expect(row.counts[7] >= 1, "count a constant field in a loop");
		var instructions = 0, histogramTotal = 0, previous = "";
		instructions = fn.encodedBody().instructionCount();
		for (entry in row.histogram) {
			expect(previous < entry.opcode, "histogram is sorted and has unique opcodes");
			previous = entry.opcode;
			histogramTotal += entry.count;
		}
		expect(histogramTotal == instructions, "histogram accounts for every IR instruction");
		var b = new IrBuilder(), condition = b.constBool(true);
		b.constInt(123); // An unused definition, distinct from the branch's used condition.
		b.call("sideEffect", [], I32); // An unused result is not proof that its instruction is dead.
		var yes = b.createBlock(), no = b.createBlock(), bridge = b.createBlock(), exit = b.createBlock();
		b.branch(condition, yes, no);
		b.select(yes);
		b.jump(bridge);
		b.select(no);
		b.jump(exit);
		b.select(bridge);
		b.jump(exit);
		b.select(exit);
		b.returnValue(b.constInt(42));
		var flow = b.finish("flow", I32, Ordinary),
			flowRow = IrOpportunityCensus.inspect(flow, pure, objects, true);
		expect(flowRow.counts[9] == 2, "unused call results count even when the call may have side effects");
		expect(flowRow.counts[13] == 1, "pure unused results exclude side-effecting calls");
		expect(flowRow.counts[11] == 1, "count the constant branch");
		expect(flowRow.counts[12] == 1, "count the jump through an empty jump block");
		b = new IrBuilder();
		var fresh = b.newObject("Box"), unknown = b.argument("unknown", Obj(SymbolTable.intern("Box")));
		b.call(compiler.ir.IrReceiverCheck.NAME, [fresh], Void);
		b.call(compiler.ir.IrReceiverCheck.NAME, [unknown], Void);
		b.safeCast(fresh, Obj(SymbolTable.intern("Box")));
		b.safeCast(fresh, Dyn);
		b.returnValue(b.constInt(42));
		var checks = IrOpportunityCensus.inspect(b.finish("checks", I32, Ordinary), pure,
			objects, true);
		expect(checks.counts[14] == 1, "only a receiver check on a fresh value is counted");
		expect(checks.counts[15] == 1, "count casts with identical source and destination types");
		b = new IrBuilder();
		unknown = b.argument("unknown", Obj(SymbolTable.intern("Box")));
		b.fieldSet(unknown, "value", b.constInt(1));
		b.fieldSet(unknown, "value", b.constInt(2));
		b.fieldGet(unknown, "value", I32);
		b.fieldSet(unknown, "value", b.constInt(3));
		b.call("small", [], I32);
		b.returnValue(b.constInt(42));
		var stores = IrOpportunityCensus.inspect(b.finish("stores", I32, Ordinary), pure,
			objects, true, ["small" => true]);
		expect(stores.counts[16] == 1, "a field read stops the overwritten-store candidate scan");
		expect(stores.counts[17] == 1, "count direct calls to small known functions");
		expect(before.compare(IrBodyCodec.encode(fn)) == 0, "diagnostics do not mutate IR");
		expect(IrOpportunityCensus.encodeRow(row) == IrOpportunityCensus.encodeRow(IrOpportunityCensus.inspect(fn, pure,
			objects, true)), "deterministic report");
		expect(DynamicJson.parse(IrOpportunityCensus.encodeRow(row)).name == fn.name, "stable row is valid JSON");
		expect(IrOpportunityCensus.isPowerOfTwo(2.0) && IrOpportunityCensus.isPowerOfTwo(-0.5), "signed normal powers");
		expect(IrOpportunityCensus.isPowerOfTwo(8.98846567431158e307),
			"large power excluded from strength reduction remains a power");
		expect(IrOpportunityCensus.isPowerOfTwo(5e-324), "subnormal power");
		expect(!IrOpportunityCensus.isPowerOfTwo(3.0) && !IrOpportunityCensus.isPowerOfTwo(0.0), "nonpowers and zero");
		expect(!IrOpportunityCensus.isPowerOfTwo(Math.NaN)
			&& !IrOpportunityCensus.isPowerOfTwo(Math.POSITIVE_INFINITY), "NaN and infinity");
		println("PASS: census explains allocations and counts constant fields without changing IR");
	}
}
