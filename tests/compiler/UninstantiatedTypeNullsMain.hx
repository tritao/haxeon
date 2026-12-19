import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.passes.cleanup.IrUninstantiatedTypeNulls;
import compiler.ir.passes.cleanup.IrUninstantiatedTypeNulls.IrTypeCreationCache;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass.IrStageRun;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos.IrWarmCache;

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

	/** Compare the session's direct contributions with a fresh scan after each change. */
	static function warmEdits(objects:Array<IrObject>, interfaces:Array<IrInterface>, creator:IrFunction,
			dead:IrFunction):Void {
		var db = new compiler.query.QueryDatabase();
		var cache = new IrWarmCache<IrTypeCreationCache>([], "test type creation");
		cache.register(db);
		var reached = new SymbolMap<Bool>();
		reached.set(creator.symbol.symbolId(), true);
		var functions = [creator, dead];
		var run = 0;
		function check(changed:Null<Array<Int>>, expected:Bool):Void {
			db.newRevision(false);
			var warm = new IrUninstantiatedTypeNulls(new IrPassScratch(), reached, objects, interfaces, cache);
			var cold = new IrUninstantiatedTypeNulls(new IrPassScratch(), reached, objects, interfaces);
			var index = new IrFunctionIndex("uninstantiated-type-nulls", functions);
			var summaries = [for (fn in functions) warm.summarize(fn)];
			var previous = run++;
			warm.prepareRun(functions, summaries, index, new IrStageRun(run, previous, changed));
			cold.prepare(functions, summaries, index);
			for (name in ["UsedIcon", "UnusedIcon", "ActiveOverlay", "BaseOverlay", "BaseDelegate", "UnusedTooltip"])
				expect(warm.fact(0, name) == cold.fact(0, name), "creation differs for " + name);
			expect((warm.fact(0, "UnusedIcon") == 1) == expected, "last creator or external call changed");
		}
		check(null, false);
		var state = cache.value(0);
		if (state == null) throw "missing creation cache";
		var first = state.byPosition[0];
		var commit = db.commit();
		reached.set(dead.symbol.symbolId(), true);
		check([], true);
		expect(cache.value(0) == state && first != null && state.byPosition[0] == first, "unchanged creator reused");
		reached.remove(dead.symbol.symbolId());
		// Direct creation facts stay valid while the class and interface inheritance edges change.
		var derived = objects[2], sub = interfaces[2];
		objects[2] = {name: "ActiveOverlay", isValue: false, base: null, interfaces: [], fields: [], methods: []};
		interfaces[2] = {name: "SubDelegate", bases: [], methods: []};
		check([], false);
		objects[2] = derived;
		interfaces[2] = sub;
		check([], false);
		db.rollBack(commit);
		expect(cache.value(0) == null, "rollback drops mutated contributions");
		reached.set(dead.symbol.symbolId(), true);
		check([], true);
		var b = new IrBuilder();
		b.returnVoid();
		functions[1] = b.finish(dead.name, Void, Ordinary);
		check([1], false);
		b = new IrBuilder();
		b.call("__reflect_create", [], Dyn);
		b.returnVoid();
		functions[1] = b.finish(dead.name, Void, Ordinary);
		check([1], true);
		check([], true);
		b = new IrBuilder();
		b.call("provider", [], Enum(SymbolTable.intern("UnusedIcon")));
		b.returnVoid();
		functions[1] = b.finish(dead.name, Void, Ordinary);
		check([1], true);
		b = new IrBuilder();
		b.returnVoid();
		functions.push(b.finish("provider", Void, Ordinary));
		check(null, false);
		functions.pop();
		check(null, true);
		db.commit();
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

		var pass = new IrUninstantiatedTypeNulls(new IrPassScratch(), reached, objects, interfaces);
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
			new IrUninstantiatedTypeNulls(new IrPassScratch(), null, objects, interfaces),
			[
				creator,
				buildNullCheck("used", Obj(SymbolTable.intern("ActiveOverlay")), "keep"),
				buildNullCheck("unused", Obj(SymbolTable.intern("UnusedTooltip")), "remove")
			]);
		expect(filtered[0] == creator && hasCall(filtered[1], "keep") && !hasCall(filtered[2], "remove"),
			"branch filtering must preserve contributions from skipped creators");
		warmEdits(objects, interfaces, creator, deadCreator);
		Sys.println("PASS: uninstantiated type nulls fold enums, classes, and interfaces soundly");
	}
}
