import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.codec.IrFunctionStateEquality;
import compiler.ir.passes.cleanup.IrWholeProgramNullFold;
import compiler.ir.reuse.IrStageMemos;
import compiler.query.ComputedQueryKind;
import compiler.query.QueryDatabase;

/** The reads of a scalar static that fold to the constant it was initialized to, and those that must stay. */
class StaticConstantFoldMain {
	static function session():{database:QueryDatabase, memos:IrStageMemos} {
		var database = new QueryDatabase();
		return {
			database: database,
			memos: new IrStageMemos(database,
				database.register(new ComputedQueryKind<IrFunction>("ir-generation", IrFunctionStateEquality.same)),
				database.registerTable(new compiler.ir.codec.IrFunctionTable()),
				compiler.ir.pipeline.IrPipeline.memoDeclarations())
		};
	}

	static function finish(b:IrBuilder, name:String, result:IrType):IrFunction {
		var fn = b.finish(name, result, Ordinary);
		fn.encodedBody().freeze(false);
		return fn;
	}

	static function expect(ok:Bool, message:String):Void
		if (!ok)
			throw message;

	static function find(program:IrProgram, name:String):IrFunction {
		for (fn in program.functions)
			if (fn.name == name)
				return fn;
		throw 'no $name';
	}

	static function count(program:IrProgram, name:String, opcode:IrOpcode):Int {
		var body = find(program, name).encodedBody(), found = 0;
		for (row in body.rows())
			if (body.opcode(row) == opcode)
				found++;
		return found;
	}

	/** The `ConstInt` the function returns. */
	static function returned(program:IrProgram, name:String):Null<Int> {
		var body = find(program, name).encodedBody();
		for (row in body.rows())
			if (body.opcode(row) == IrOpcode.ConstInt)
				return body.aux(row);
		return null;
	}

	/** `__init`, which runs `before` and then stores `value` to `M`. */
	static function init(value:IrBuilder->IrValue, ?before:IrBuilder->Void):IrFunction {
		var b = new IrBuilder();
		if (before != null)
			before(b);
		b.globalSet("M", value(b));
		b.returnVoid();
		return finish(b, "__init", Void);
	}

	static function reader(name:String, ?type:IrType):IrFunction {
		var b = new IrBuilder(), held = type ?? I32;
		b.returnValue(b.globalGet("M", held));
		return finish(b, name, held);
	}

	static function mainCalling(calls:Array<String>):IrFunction {
		var b = new IrBuilder();
		b.call("__init", [], Void);
		for (name in calls)
			b.call(name, [], I32);
		b.returnVoid();
		return finish(b, "main", Void);
	}

	static function programOf(functions:Array<IrFunction>, ?type:IrType):IrProgram {
		var program = new IrProgram("main");
		program.functions = functions;
		program.staticFields = [{name: "M", type: type ?? I32}, {name: "other", type: I32}];
		return program;
	}

	static function fold(functions:Array<IrFunction>, ?type:IrType):IrProgram {
		var program = programOf(functions, type);
		IrWholeProgramNullFold.run(program, null, new IrPassScratch());
		return program;
	}

	static function folds(functions:Array<IrFunction>, label:String):Void
		expect(count(fold(functions), "read", IrOpcode.GlobalGet) == 0, '$label: the read did not fold');

	static function keeps(functions:Array<IrFunction>, label:String):Void
		expect(count(fold(functions), "read", IrOpcode.GlobalGet) == 1, '$label: the read folded');

	static function shifted(b:IrBuilder):IrValue
		return b.shiftLeft(b.constInt(1), b.constInt(31));

	// Keep the branch input from folding to the default value of an unwritten static.
	static function withOtherWriter(boot:IrFunction):Array<IrFunction> {
		var sets = new IrBuilder();
		sets.globalSet("other", sets.constInt(4));
		sets.returnValue(sets.constInt(0));
		return [mainCalling(["sets", "read"]), boot, finish(sets, "sets", I32), reader("read")];
	}

	static function loopInit(storeInside:Bool):IrFunction {
		var b = new IrBuilder(), header = b.createBlock(), back = b.createBlock(), done = b.createBlock();
		b.jump(header);
		b.select(header);
		if (storeInside)
			b.globalSet("M", b.constInt(9));
		b.branch(b.equal(b.globalGet("other", I32), b.constInt(0)), back, done);
		b.select(back);
		b.jump(header);
		b.select(done);
		if (!storeInside)
			b.globalSet("M", b.constInt(9));
		b.returnVoid();
		return finish(b, "__init", Void);
	}

	static function checkFolds():Void {
		var program = fold([mainCalling(["read"]), init(shifted), reader("read")]);
		expect(count(program, "read", IrOpcode.GlobalGet) == 0, "constant: the read did not fold");
		expect(returned(program, "read") == -2147483648, "constant: folded to another value");

		var real = fold([mainCalling(["read"]), init(b -> b.constFloat(-0.0)), reader("read", F64)], F64);
		expect(count(real, "read", IrOpcode.GlobalGet) == 0, "float: the read did not fold");
		var flag = fold([mainCalling(["read"]), init(b -> b.constBool(true)), reader("read", Bool)], Bool);
		expect(count(flag, "read", IrOpcode.GlobalGet) == 0, "bool: the read did not fold");

		folds(withOtherWriter(loopInit(false)), "a store after a loop");

		// A part runs in its turn, so a store in it is as good as one in `__init` itself.
		var part = new IrBuilder();
		part.globalSet("M", part.constInt(7));
		part.returnVoid();
		var parts = new IrBuilder();
		parts.call("__init$part0", [], Void);
		parts.returnVoid();
		folds([mainCalling(["read"]), finish(parts, "__init", Void), finish(part, "__init$part0", Void),
			reader("read")], "a boot part");
	}

	static function checkKeeps():Void {
		// Written again later.
		var writer = new IrBuilder();
		writer.globalSet("M", writer.constInt(3));
		writer.returnValue(writer.constInt(0));
		keeps([mainCalling(["write", "read"]), init(shifted), finish(writer, "write", I32), reader("read")],
			"mutated");
		var zeroing = new IrBuilder();
		zeroing.globalSet("M", zeroing.constInt(0));
		zeroing.returnValue(zeroing.constInt(0));
		keeps([mainCalling(["write", "read"]), init(shifted), finish(zeroing, "write", I32), reader("read")],
			"reset to zero");

		// Not a constant: what a call returns, and what another written static holds.
		var made = new IrBuilder();
		made.returnValue(made.constInt(5));
		keeps([mainCalling(["read"]), init(b -> b.call("make", [], I32)), finish(made, "make", I32), reader("read")],
			"a call's result");
		keeps(withOtherWriter(init(b -> b.globalGet("other", I32))), "another written static");

		// Read before the store, where it is still zero: directly, through calls, and through a closure made earlier.
		keeps([mainCalling([]), init(shifted, b -> b.call("read", [], I32)), reader("read")],
			"read by an earlier call");
		var between = new IrBuilder();
		between.returnValue(between.call("read", [], I32));
		keeps([
			mainCalling([]),
			init(shifted, b -> b.call("between", [], I32)),
			finish(between, "between", I32),
			reader("read")
		], "read two calls earlier");
		keeps([mainCalling(["read"]), init(shifted, b -> b.staticClosure("read", Function([], I32))), reader("read")],
			"a closure made earlier");
		var early = new IrBuilder();
		early.call("read", [], I32);
		early.returnVoid();
		var parts = new IrBuilder();
		parts.call("__init$part0", [], Void);
		parts.call("__init$part1", [], Void);
		parts.returnVoid();
		var late = new IrBuilder();
		late.globalSet("M", late.constInt(7));
		late.returnVoid();
		keeps([
			mainCalling([]),
			finish(parts, "__init", Void),
			finish(early, "__init$part0", Void),
			finish(late, "__init$part1", Void),
			reader("read")
		], "read by an earlier part");

		// C code an initializer calls may call an export back before the store.
		var exporting = programOf([mainCalling([]), init(shifted), reader("read")]);
		IrWholeProgramNullFold.run(exporting, ["read"], new IrPassScratch());
		expect(count(exporting, "read", IrOpcode.GlobalGet) == 1, "an export: the read folded");

		keeps(withOtherWriter(loopInit(true)), "a repeated store on every return path");

		var split = new IrBuilder(), earlyExit = split.createBlock(), store = split.createBlock();
		split.branch(split.equal(split.globalGet("other", I32), split.constInt(0)), earlyExit, store);
		split.select(earlyExit);
		split.returnVoid();
		split.select(store);
		split.globalSet("M", split.constInt(9));
		split.returnVoid();
		keeps(withOtherWriter(finish(split, "__init", Void)), "an early return");

		// Stored on one path only.
		var b = new IrBuilder(), flag = b.globalGet("other", I32);
		var yes = b.createBlock(), after = b.createBlock();
		b.branch(b.equal(flag, b.constInt(0)), yes, after);
		b.select(yes);
		b.globalSet("M", b.constInt(9));
		b.jump(after);
		b.select(after);
		b.returnVoid();
		keeps(withOtherWriter(finish(b, "__init", Void)),
			"a conditional store");

		// A store outside what runs from the entry in order says nothing of when it runs.
		var unrun = new IrBuilder();
		unrun.globalSet("M", unrun.constInt(9));
		unrun.returnValue(unrun.constInt(0));
		var empty = new IrBuilder();
		empty.returnVoid();
		keeps([mainCalling(["set", "read"]), finish(empty, "__init", Void), finish(unrun, "set", I32), reader("read")],
			"a store in a plain function");
	}

	/** An edit of an initializer changes no function's writes, only the value: the next build must not keep the old one. */
	static function checkWarmEdit(checks:Bool):Void {
		var kept = session(), main = mainCalling(["read"]), read = reader("read");

		function build(initializer:IrFunction, expected:Null<Int>, label:String):IrFunction {
			var program = programOf([main, initializer, read]), fresh = programOf([main, initializer, read]);
			kept.database.newRevision(checks);
			kept.memos.startBuild(program.functions, checks);
			IrWholeProgramNullFold.run(program, null, new IrPassScratch(), kept.memos);
			IrWholeProgramNullFold.run(fresh, null, new IrPassScratch());
			for (index in 0...fresh.functions.length)
				expect(IrFunctionStateEquality.same(program.functions[index], fresh.functions[index]),
					'$label: ${fresh.functions[index].name} differs from a fresh build');
			if (expected == null)
				expect(count(program, "read", IrOpcode.GlobalGet) == 1, '$label: the read folded');
			else
				expect(returned(program, "read") == expected, '$label: the read is not $expected');
			return find(program, "read");
		}

		var first = build(init(b -> b.constInt(10)), 10, "first build");
		expect(build(init(b -> b.constInt(10)), 10, "same initializer") == first, "an unchanged constant folded again");
		build(init(b -> b.constInt(11)), 11, "edited initializer");
		build(init(b -> b.call("read", [], I32)), null, "initializer reads itself");
		build(init(b -> b.constInt(12)), 12, "constant again");
		build(init(b -> b.constInt(12), b -> b.call("read", [], I32)), null, "a read moves before the store");
	}

	/**
	 * An edit of what a function the initializers run calls: the constant stands only while no added or removed call moves a
	 * read of it across its store, whichever shortcut the next build takes (`IrStaticConstantResult.holdsForCalls`).
	 */
	static function checkCallEdit(checks:Bool):Void {
		var kept = session(), read = reader("read");
		function caller(name:String, calls:Array<String>):IrFunction {
			var b = new IrBuilder();
			for (callee in calls)
				b.call(callee, [], I32);
			b.returnVoid();
			return finish(b, name, Void);
		}
		function leaf(name:String):IrFunction {
			var b = new IrBuilder();
			b.returnValue(b.constInt(1));
			return finish(b, name, I32);
		}
		// `main` keeps every function reached, so the prune leaves the list the same from build to build.
		var main = mainCalling(["after", "read", "other", "reached"]), initializer = init(b -> b.constInt(12), b -> {
			b.call("reached", [], I32);
			b.call("helper", [], Void);
		}), reached = leaf("reached"), other = leaf("other"), plain = caller("after", []);

		function build(helper:IrFunction, after:IrFunction, expected:Null<Int>, label:String):Void {
			var functions = [main, initializer, helper, after, reached, other, read],
				program = programOf(functions.copy()),
				fresh = programOf(functions.copy());
			kept.database.newRevision(checks);
			kept.memos.startBuild(program.functions, checks);
			IrWholeProgramNullFold.run(program, null, new IrPassScratch(), kept.memos);
			IrWholeProgramNullFold.run(fresh, null, new IrPassScratch());
			for (index in 0...fresh.functions.length)
				expect(IrFunctionStateEquality.same(program.functions[index], fresh.functions[index]),
					'$label: ${fresh.functions[index].name} differs from a fresh build');
			if (expected == null)
				expect(count(program, "read", IrOpcode.GlobalGet) == 1, '$label: the read folded');
			else
				expect(returned(program, "read") == expected, '$label: the read is not $expected');
		}

		build(caller("helper", []), plain, 12, "first build");
		build(caller("helper", ["reached"]), plain, 12, "a call of what ran already");
		build(caller("helper", ["reached", "other"]), plain, 12, "a call of what had not run");
		build(caller("helper", ["reached", "read"]), plain, null, "a call that reads before the store");
		build(caller("helper", ["reached"]), plain, 12, "that call removed");
		build(caller("helper", ["reached"]), caller("after", ["read", "other"]), 12, "a call after the store");
		build(caller("helper", ["read"]), caller("after", ["read", "other"]), null, "one call for another");
		build(caller("helper", []), plain, 12, "no calls again");
	}

	static function main():Void {
		checkFolds();
		checkKeeps();
		checkWarmEdit(false);
		checkWarmEdit(true);
		checkCallEdit(false);
		checkCallEdit(true);
		println("PASS: statics that hold one constant fold, and no others");
	}
}
