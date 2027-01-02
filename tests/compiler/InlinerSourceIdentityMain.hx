import compiler.core.AllocationMeter;
import compiler.ir.Ir;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.codec.IrBodyCodec;
import compiler.ir.passes.IrInliner;

class InlinerSourceIdentityMain {
	static function program(amount:Int):IrProgram {
		var p = new IrProgram("caller0"),
			b = new IrBuilder(),
			value = b.argument("value", I32);
		for (_ in 0...8)
			value = b.add(value, b.constInt(amount));
		b.returnValue(value);
		p.functions.push(b.finish("leaf", I32, Ordinary));
		for (i in 0...200) {
			b = new IrBuilder();
			value = b.argument("value", I32);
			for (_ in 0...32)
				value = b.call("leaf", [value], I32);
			b.returnValue(value);
			p.functions.push(b.finish("caller" + i, I32, Ordinary));
		}
		return p;
	}

	/**
	 * Callers that each splice `maker`, whose form makes a closure of `target` that the caller calls: `target` is a callee only
	 * a spliced form brings in, and the callers are enough for the parallel memoized waves.
	 */
	static function closureProgram(amount:Int):IrProgram {
		var p = new IrProgram("caller0"),
			b = new IrBuilder(),
			value = b.argument("value", I32);
		b.returnValue(b.add(value, b.constInt(1)));
		p.functions.push(b.finish("target", I32, Ordinary));
		b = new IrBuilder();
		b.returnValue(b.staticClosure("target", Function([I32], I32)));
		p.functions.push(b.finish("maker", Function([I32], I32), Ordinary));
		for (i in 0...200) {
			b = new IrBuilder();
			value = b.argument("value", I32);
			var made = b.call("maker", [], Function([I32], I32));
			b.returnValue(b.add(b.callClosure(made, [value], I32), b.constInt(amount)));
			p.functions.push(b.finish("caller" + i, I32, Ordinary));
		}
		return p;
	}

	/**
	 * `main` branches on `test(1, 1)`. A straight-line `test` (`splices`) is spliced into `main`, whose cleanup folds the branch; a
	 * branching one no caller splices, which leaves `main` as it is.
	 */
	static function foldProgram(splices:Bool):IrProgram {
		var p = new IrProgram("main"),
			b = new IrBuilder(),
			equal = b.equal(b.argument("x", I32), b.argument("y", I32));
		if (splices)
			b.returnValue(equal);
		else {
			var yes = b.createBlock(), no = b.createBlock();
			b.branch(equal, yes, no);
			b.select(yes);
			b.returnValue(b.constBool(true));
			b.select(no);
			b.returnValue(b.constBool(false));
		}
		p.functions.push(b.finish("test", Bool, Ordinary));
		b = new IrBuilder();
		var yes = b.createBlock(), no = b.createBlock();
		b.branch(b.call("test", [b.constInt(1), b.constInt(1)], Bool), yes, no);
		b.select(yes);
		b.returnValue(b.constInt(42));
		b.select(no);
		b.returnValue(b.constInt(1));
		p.functions.push(b.finish("main", I32, Ordinary));
		return p;
	}

	/** Whether function `name` of `program` still calls something. */
	static function calls(program:IrProgram, name:String):Bool {
		for (fn in program.functions)
			if (fn.name == name) {
				var body = fn.encodedBody();
				for (block in 0...body.blockCount()) {
					var row = body.firstRow(block);
					while (row >= 0) {
						if (body.opcode(row) == IrOpcode.Call)
							return true;
						row = body.nextRow(row);
					}
				}
			}
		return false;
	}

	/**
	 * A caller the inlining leaves as it was again keeps the cleaned form of a build that left it so, never that of a build between
	 * them that spliced a callee and folded it: the memo keeps the older form then, as the two are the same to callers. With
	 * `--check-reuse` the source of a cleaned form kept so is cleaned up again, which a kept form that is not its cleanup fails.
	 */
	static function keptCleanups():Void {
		for (checks in [false, true]) {
			var session = new InlinerSession(), options = new compiler.CompileOptions({checkReuse: checks});
			for (splices in [false, true, false]) {
				var warm = foldProgram(splices), cold = foldProgram(splices);
				session.run(warm, null, options);
				IrInliner.run(cold, compiler.ir.pipeline.TargetProfile.wasm);
				if (calls(cold, "main") == splices)
					throw 'main ${splices ? "still calls a spliced test" : "no longer calls test"} in a cold run';
				same(warm, cold,
					'main after test ${splices ? "starts" : "stops"} splicing differs from a cold run (checks: $checks)');
			}
		}
		var session = new InlinerSession(), folded = foldProgram(true);
		session.run(foldProgram(false));
		IrInliner.run(folded, compiler.ir.pipeline.TargetProfile.wasm);
		session.keepCleaned("main", [for (fn in folded.functions) if (fn.name == "main") fn][0]);
		try {
			// Other settings: the memo of main does not hold, and its inlining leaves it as it was.
			session.run(foldProgram(false), null, new compiler.CompileOptions({
				checkReuse: true,
				strengthReduction: false
			}));
		} catch (error:compiler.core.InternalError) {
			if (!error.message.contains("kept for its unchanged source"))
				throw error;
			return;
		}
		throw "--check-reuse took a kept cleaned form that is not the cleanup of its unchanged source";
	}

	/** A kept form can be the working body itself after a layout-preserving edit. */
	static function keptInPlace():Void {
		var scratch = new compiler.ir.IrPassScratch();
		for (dead in [false, true]) {
			var b = new IrBuilder(), value = b.constInt(1);
			if (dead)
				b.constInt(3);
			b.returnValue(value);
			var body = IrBodyEdit.acquireBody(b.finish("kept", I32, Ordinary).body, null, false, true);
			body.setAux(body.firstRow(0), 2);
			var prepared = body.prepareForRetention(scratch.bodyBuilder);
			if (prepared != body || prepared.frozen || prepared.edited)
				throw "Preparing an already compact body should keep it mutable until publication";
			var kept = prepared.freeze(true, scratch.bodyBuilder);
			var before = IrBodyCodec.encode(IrFunction.ofBody(kept));
			var cleaned = @:privateAccess IrInliner.cleanUpKept(body, scratch);
			var loans = @:privateAccess kept.lends;
			if (loans != 0)
				throw "Cleanup left the kept form on loan";
			if (kept != body || IrBodyCodec.encode(IrFunction.ofBody(kept)).compare(before) != 0)
				throw "Cleanup changed the kept form";
			if (dead) {
				if (cleaned == null || !cleaned.frozen || cleaned.layoutDifference() != null
					|| IrRows.count(IrFunction.ofBody(cleaned), IrOpcode.ConstInt) != 1)
					throw "Cleanup should publish a separate compact body without the dead constant";
			} else if (cleaned != null)
				throw "Unchanged cleanup should reuse the kept form";
		}
	}

	static function main():Void {
		keptInPlace();
		keptCleanups();
		var session = new InlinerSession(), first = program(1);
		session.run(first);
		var entry = session.computedIn("caller0");
		if (entry == 0)
			throw "The inliner kept no entry for caller0";
		var again = program(1),
			before = AllocationMeter.sample();
		var changed = session.run(again);
		var bytes = AllocationMeter.sample().bytes - before.bytes;
		if (session.computedIn("caller0") != entry || changed.length != 0)
			throw "Regenerated identical input must reuse the inlining memo";
		if (bytes > 8 * 1024 * 1024)
			throw 'Regenerated input allocated $bytes bytes, expected less than 8 MiB';
		var edited = program(2);
		changed = session.runDiscarded(edited);
		if (changed.length != 201)
			throw 'A callee edit changed ${changed.length} functions, not the callee and its 200 callers';
		var fresh = program(2);
		IrInliner.run(fresh, compiler.ir.pipeline.TargetProfile.wasm);
		same(edited, fresh, "Callee edit differs from a cold inlining run");
		var unchanged = program(1), cold = program(1);
		session.run(unchanged);
		IrInliner.run(cold, compiler.ir.pipeline.TargetProfile.wasm);
		same(unchanged, cold,
			"The program before the edit, built again after a build that was not taken, differs from a cold run");
		// A function the program loses for a build comes back as the object it was: its memo, swept with the build that lost it,
		// leaves its slot to it, and it is inlined again.
		var whole = program(1), functions = whole.functions.copy();
		session.run(whole);
		var lost = new IrProgram("caller0");
		lost.functions = [for (fn in functions) if (fn.name != "caller7") fn];
		session.run(lost);
		var gone = session.memos.inputs.kept(compiler.ir.IrSymbol.of("caller7").id);
		session.memos.database.sweep();
		if (gone == null || session.computedIn("caller7") != 0)
			throw "The memo of a function the last build lost was not swept";
		var back = new IrProgram("caller0");
		back.functions = [for (fn in functions) fn.name == "caller7" ? gone : fn];
		session.run(back);
		var coldBack = program(1);
		IrInliner.run(coldBack, compiler.ir.pipeline.TargetProfile.wasm);
		same(back, coldBack, "A function that came back differs from a cold inlining run");
		// Callers inlined again splice what a cold run splices, a callee a form they splice brings in among it, though this build
		// holds that callee's form from the last one: a parallel wave cannot read a held form it did not decode first.
		var closures = new InlinerSession();
		closures.run(closureProgram(1));
		var editedClosures = closureProgram(2), coldClosures = closureProgram(2);
		closures.run(editedClosures);
		IrInliner.run(coldClosures, compiler.ir.pipeline.TargetProfile.wasm);
		same(editedClosures, coldClosures,
			"Callers splicing a held callee that a spliced form brings in differ from a cold inlining run");
		println("PASS: regenerated IR reuses inlining while callee edits invalidate its callers");
	}

	static function same(left:IrProgram, right:IrProgram, message:String):Void {
		for (i in 0...right.functions.length)
			if (IrBodyCodec.encode(left.functions[i])
				.compare(IrBodyCodec.encode(right.functions[i])) != 0)
				throw message;
	}
}
