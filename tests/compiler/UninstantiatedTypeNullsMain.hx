import compiler.core.Symbol.SymbolMap;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.passes.cleanup.IrUninstantiatedTypeNulls;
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

		var checkUnusedEnum = buildNullCheck("checkUnusedEnum", Enum("UnusedIcon"), "deadEnum"),
			checkUsedEnum = buildNullCheck("checkUsedEnum", Enum("UsedIcon"), "liveEnum"),
			checkUnusedClass = buildNullCheck("checkUnusedClass", Obj("UnusedTooltip"), "deadClass"),
			checkBaseClass = buildNullCheck("checkBaseClass", Obj("BaseOverlay"), "liveBase"),
			checkUnusedIface = buildNullCheck("checkUnusedIface", Virtual("UnusedDelegate"), "deadIface"),
			checkBaseIface = buildNullCheck("checkBaseIface", Virtual("BaseDelegate"), "liveBaseIface");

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
		Sys.println("PASS: uninstantiated type nulls fold enums, classes, and interfaces soundly");
	}
}
