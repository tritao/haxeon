import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.passes.cleanup.IrUninstantiatedTypeNulls;
import compiler.ir.passes.cleanup.IrUninstantiatedTypeNulls.IrTypeCreation;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.reuse.IrFactReader;

class UninstantiatedTypeNullsMain {
	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function buildNullCheck(name:String, paramType:IrType, deadCallee:String):IrFunction {
		var b = new IrBuilder(),
			x = b.argument("x", paramType),
			isNullBlock = b.createBlock(),
			nonNullBlock = b.createBlock();
		b.branch(b.equal(x, b.constNull(paramType)), isNullBlock, nonNullBlock);
		b.select(isNullBlock);
		b.returnValue(b.constInt(1));
		b.select(nonNullBlock);
		b.returnValue(b.call(deadCallee, [], I32));
		return b.finish(name, I32, Ordinary);
	}

	static function hasCall(fn:IrFunction, target:String):Bool {
		var body = fn.encodedBody();
		for (row in body.rows())
			if (body.opcode(row) == IrOpcode.Call && body.symbol(row).name == target)
				return true;
		return false;
	}

	/** Compare what a session's summary keeps of the reached functions with a fresh scan after each change. */
	static function warmEdits(objects:Array<IrObject>, interfaces:Array<IrInterface>, creator:IrFunction,
			dead:IrFunction):Void {
		var db = new compiler.query.QueryDatabase(),
			summary = new compiler.query.QuerySummary("test type creations");
		var kept = new compiler.ir.reuse.IrStageMemos.IrContributionSummary<IrTypeCreation>(db.register(summary));
		// The revision a function was last read at: each read gives its contribution again, though it be the same.
		function readAt(fn:IrFunction):Int
			return @:privateAccess summary.givenAt[fn.symbol.functionKey()];
		var reached = new SymbolMap<Bool>();
		reached.set(creator.symbol.symbolId(), true);
		var functions = [creator, dead];
		function check(expected:Bool, what:String):Void {
			db.newRevision(false);
			var warm = new IrUninstantiatedTypeNulls(new IrPassScratch(), reached,
				compiler.ir.IrProgramIndex.ofTables(objects, interfaces), db, kept);
			var cold = new IrUninstantiatedTypeNulls(new IrPassScratch(), reached,
				compiler.ir.IrProgramIndex.ofTables(objects, interfaces));
			var index = new IrFunctionIndex("uninstantiated-type-nulls", functions);
			var summaries = [for (fn in functions) warm.summarize(fn)];
			warm.prepare(functions, summaries, index);
			cold.prepare(functions, summaries, index);
			for (name in ["UsedIcon", "UnusedIcon", "ActiveOverlay", "BaseOverlay", "BaseDelegate", "UnusedTooltip"])
				expect(warm.fact(0, name) == cold.fact(0, name), "creation differs for " + name + ": " + what);
			expect((warm.fact(0, "UnusedIcon") == 1) == expected, "last creator or external call changed: " + what);
			db.commit();
		}
		check(false, "only the creator reached");
		var first = readAt(creator);
		expect(kept.namedBy(creator).length > 0 && kept.namedBy(dead).length == 0, "only a reached function is read");
		reached.set(dead.symbol.symbolId(), true);
		check(true, "a second function reached");
		expect(readAt(creator) == first && readAt(dead) > first && kept.namedBy(dead).length > 0,
			"the creator kept, the reached function read");
		reached.remove(dead.symbol.symbolId());
		// What a function creates stays valid while the class and interface inheritance edges change.
		var derived = objects[2], sub = interfaces[2];
		objects[2] = {name: "ActiveOverlay", isValue: false, base: null, interfaces: [], fields: [], methods: []};
		interfaces[2] = {name: "SubDelegate", bases: [], methods: []};
		check(false, "inheritance edges changed");
		expect(kept.namedBy(dead).length == 0, "a function no longer reached gives nothing");
		objects[2] = derived;
		interfaces[2] = sub;
		check(false, "inheritance edges restored");
		reached.set(dead.symbol.symbolId(), true);
		check(true, "reached again");
		var b = new IrBuilder();
		b.returnVoid();
		functions[1] = b.finish(dead.name, Void, Ordinary);
		check(false, "the second function's body replaced by an empty one");
		b = new IrBuilder();
		b.call("__reflect_create", [], Dyn);
		b.returnVoid();
		functions[1] = b.finish(dead.name, Void, Ordinary);
		check(true, "creation by reflection");
		check(true, "nothing changed");
		b = new IrBuilder();
		b.call("provider", [], Enum(SymbolTable.intern("UnusedIcon")));
		b.returnVoid();
		functions[1] = b.finish(dead.name, Void, Ordinary);
		check(true, "a call to a function the program does not define");
		// The caller is not read again: whether its callee is the program's is asked of each run's functions.
		var calling = readAt(functions[1]);
		b = new IrBuilder();
		b.returnVoid();
		functions.push(b.finish("provider", Void, Ordinary));
		reached.set(functions[2].symbol.symbolId(), true);
		check(false, "the callee defined");
		functions.pop();
		check(true, "the callee gone again");
		expect(kept.namedBy(functions[1]).length > 0 && readAt(functions[1]) == calling && readAt(creator) == first,
			"callers read again when a callee came and went");
	}

	/**
	 * The types a session's run holds (`IrCreatedTypes`) through edits told as a stage's runs tell them, each compared with a fresh
	 * scan: they stay the same object while the edited bodies create the same between them, and are worked out again otherwise.
	 */
	static function heldTypes(objects:Array<IrObject>, interfaces:Array<IrInterface>, creator:IrFunction,
			dead:IrFunction):Void {
		var db = new compiler.query.QueryDatabase(),
			kept = new compiler.ir
				.reuse.IrStageMemos.IrContributionSummary<IrTypeCreation>(db.register(new compiler.query.QuerySummary("test held creations"))),
			held = new compiler.ir.reuse.IrStageMemos.IrWarmCache<compiler.ir.reuse.IrStageMemos.IrCreatedTypes>([],
				"test held types");
		held.register(db);
		var declarations = compiler.ir.IrProgramIndex.ofTables(objects, interfaces),
			reached = new SymbolMap<Bool>(),
			functions = [creator, dead],
			number = 0,
			committed = 0;
		for (fn in functions)
			reached.set(fn.symbol.symbolId(), true);
		function run(changed:Null<Array<Int>>, holds:Bool, what:String, commits:Bool = true):Void {
			db.newRevision(false);
			var last = held.get(),
				before:Null<Map<String, Bool>> = last == null ? null : last.types,
				warm = new IrUninstantiatedTypeNulls(new IrPassScratch(), reached, declarations, db, kept, held),
				cold = new IrUninstantiatedTypeNulls(new IrPassScratch(), reached, declarations),
				index = new IrFunctionIndex("uninstantiated-type-nulls", functions);
			number++;
			warm.prepareRun(functions, [0, 0], index,
				new compiler.ir.pipeline.IrFunctionPass.IrStageRun(number, number - 1, changed));
			cold.prepare(functions, [0, 0], index);
			for (name in ["UsedIcon", "UnusedIcon", "ActiveOverlay", "BaseOverlay", "BaseDelegate", "UnusedTooltip"])
				expect(warm.fact(0, name) == cold.fact(0, name), 'held creation differs for $name: $what');
			var now = held.get();
			expect((before != null && now != null && now.types == before) == holds,
				'types ${holds ? "made again" : "held"}: $what');
			if (commits)
				committed = db.commit();
			else {
				db.rollBack(committed);
				number--;
			}
		}
		function creates(fn:IrFunction, enums:Array<String>):IrFunction {
			var b = new IrBuilder();
			for (name in enums)
				b.makeEnum(name, 0, []);
			b.returnVoid();
			return b.finish(fn.name, Void, Ordinary);
		}
		run(null, false, "first run");
		run([], true, "nothing changed");
		functions[1] = creates(dead, ["UsedIcon"]);
		run([1], false, "the last creator of an enum creates another");
		functions[1] = creates(dead, ["UsedIcon", "UsedIcon"]);
		run([1], true, "a body that creates the same");
		functions[1] = creates(dead, []);
		run([1], true, "a creator gone, with another left");
		functions[0] = creates(creator, []);
		run([0], false, "the other gone too");
		functions[0] = creator;
		run([0], false, "back again");
		// A build that fails leaves its contribution in the summary, though the types do not change with it.
		functions[1] = creates(dead, ["UsedIcon"]);
		run(null, false, "a build that fails", false);
		functions[1] = creates(dead, []);
		run([], false, "after a build that failed");
		functions[0] = creates(creator, []);
		run([0], false, "the last creator gone after it");
	}

	static function main():Void {
		var objects:Array<IrObject> = [
			{
				name: "UnusedTooltip",
				isValue: false,
				base: null,
				interfaces: [],
				fields: [],
				methods: []
			},
			{
				name: "BaseOverlay",
				isValue: false,
				base: null,
				interfaces: [],
				fields: [],
				methods: []
			},
			{
				name: "ActiveOverlay",
				isValue: false,
				base: "BaseOverlay",
				interfaces: [],
				fields: [],
				methods: []
			},
			{
				name: "ActiveDelegate",
				isValue: false,
				base: null,
				interfaces: ["SubDelegate"],
				fields: [],
				methods: []
			}
		];
		var interfaces:Array<IrInterface> = [
			{name: "UnusedDelegate", bases: [], methods: []},
			{name: "BaseDelegate", bases: [], methods: []},
			{name: "SubDelegate", bases: ["BaseDelegate"], methods: []}
		];

		var creatorBuilder = new IrBuilder();
		creatorBuilder.makeEnum("UsedIcon", 0, []);
		creatorBuilder.newObject("ActiveOverlay");
		creatorBuilder.newObject("ActiveDelegate");
		creatorBuilder.returnVoid();
		var creator = creatorBuilder.finish("creator", Void, Ordinary);

		// Unreached function instantiates UnusedIcon and UnusedTooltip; must be ignored when excluded from `reached`.
		var deadCreatorBuilder = new IrBuilder();
		deadCreatorBuilder.makeEnum("UnusedIcon", 0, []);
		deadCreatorBuilder.newObject("UnusedTooltip");
		deadCreatorBuilder.returnVoid();
		var deadCreator = deadCreatorBuilder.finish("deadCreator", Void, Ordinary);

		var checkUnusedEnum = buildNullCheck("checkUnusedEnum", Enum(SymbolTable.intern("UnusedIcon")), "deadEnum"),
			checkUsedEnum = buildNullCheck("checkUsedEnum", Enum(SymbolTable.intern("UsedIcon")), "liveEnum"),
			checkUnusedClass = buildNullCheck("checkUnusedClass", Obj(SymbolTable.intern("UnusedTooltip")),
				"deadClass"),
			checkBaseClass = buildNullCheck("checkBaseClass", Obj(SymbolTable.intern("BaseOverlay")), "liveBase"),
			checkUnusedIface = buildNullCheck("checkUnusedIface", Virtual(SymbolTable.intern("UnusedDelegate")),
				"deadIface"),
			checkBaseIface = buildNullCheck("checkBaseIface", Virtual(SymbolTable.intern("BaseDelegate")),
				"liveBaseIface");

		var functions = [
			creator,
			deadCreator,
			checkUnusedEnum,
			checkUsedEnum,
			checkUnusedClass,
			checkBaseClass,
			checkUnusedIface,
			checkBaseIface
		];
		var reached = new SymbolMap<Bool>();
		for (fn in functions)
			if (fn != deadCreator)
				reached.set(fn.symbol.symbolId(), true);

		var pass = new IrUninstantiatedTypeNulls(new IrPassScratch(), reached,
			compiler.ir.IrProgramIndex.ofTables(objects, interfaces));
		var summaries = [for (fn in functions) pass.summarize(fn)];
		var index = new IrFunctionIndex("uninstantiated-type-nulls", functions);
		pass.prepare(functions, summaries, index);
		var reader = new IrFactReader(pass, null, null);

		var outUnusedEnum = pass.transform(checkUnusedEnum, summaries[2], reader),
			outUsedEnum = pass.transform(checkUsedEnum, summaries[3], reader),
			outUnusedClass = pass.transform(checkUnusedClass, summaries[4], reader),
			outBaseClass = pass.transform(checkBaseClass, summaries[5], reader),
			outUnusedIface = pass.transform(checkUnusedIface, summaries[6], reader),
			outBaseIface = pass.transform(checkBaseIface, summaries[7], reader);

		expect(!hasCall(outUnusedEnum, "deadEnum"), "uninstantiated enum null check should fold (ignoring unreached)");
		expect(hasCall(outUsedEnum, "liveEnum"), "instantiated enum null check must not fold");
		expect(!hasCall(outUnusedClass, "deadClass"), "uninstantiated class null check should fold");
		expect(hasCall(outBaseClass, "liveBase"), "base class with instantiated subclass must not fold");
		expect(!hasCall(outUnusedIface, "deadIface"), "uninstantiated interface null check should fold");
		expect(hasCall(outBaseIface, "liveBaseIface"), "super-interface of instantiated implementor must not fold");
		// The driver skips transforms on branchless functions, but preparation must still see their creations.
		var filtered = compiler.ir.pipeline.IrFunctionStages.apply("uninstantiated-type-nulls",
			new IrUninstantiatedTypeNulls(new IrPassScratch(), null,
			compiler.ir.IrProgramIndex.ofTables(objects, interfaces)),
			[
				creator,
				buildNullCheck("used", Obj(SymbolTable.intern("ActiveOverlay")), "keep"),
				buildNullCheck("unused", Obj(SymbolTable.intern("UnusedTooltip")), "remove")
			]);
		expect(filtered[0] == creator && hasCall(filtered[1], "keep") && !hasCall(filtered[2], "remove"),
			"branch filtering must preserve contributions from skipped creators");
		warmEdits(objects, interfaces, creator, deadCreator);
		heldTypes(objects, interfaces, creator, deadCreator);
		Sys.println("PASS: uninstantiated type nulls fold enums, classes, and interfaces soundly");
	}
}
