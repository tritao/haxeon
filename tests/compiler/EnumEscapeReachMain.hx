import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPosition;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIds;
import compiler.ir.analysis.IrEnumEscapeReach;
import compiler.ir.passes.arrays.IrArrayFactory;
import runtime.ValueText;

/** Both enum storage decisions consume the same reference, container and capture reach. */
class EnumEscapeReachMain {
	static function object(name:String, fields:Array<IrObjectField>, ?base:String, ?interfaces:Array<String>):IrObject
		return {
			name: name,
			isValue: false,
			base: base,
			interfaces: interfaces == null ? [] : interfaces,
			methods: [],
			fields: fields
		};

	static function main():Void {
		var program = new IrProgram("main");
		program.objects = [
			object("Leaf", [
				{name: "tag", type: EnumTag(SymbolTable.intern("Tag"))},
				{name: "payload", type: Enum(SymbolTable.intern("Payload"))}
			]),
			object("Branch", [{name: "children", type: Array(Obj(SymbolTable.intern("Leaf")))}]),
			object("Impl", [{name: "extra", type: EnumTag(SymbolTable.intern("DerivedTag"))}], "Branch",
				["ChildContract"]),
			object("Capture", [{name: "leaf", type: Obj(SymbolTable.intern("Leaf"))}])
		];
		program.interfaces = [
			{name: "Contract", bases: [], methods: []},
			{name: "ChildContract", bases: ["Contract"], methods: []}
		];
		var builder = new IrBuilder(),
			receiver = builder.argument("receiver", Obj(SymbolTable.intern("Capture"))),
			closure = builder.freshValue("v", Function([], Void));
		builder.rowsIn(builder.currentBlock()).unaryAux(IrOpcode.InstanceClosure, closure, receiver,
			IrSymbol.of("capture").id, IrPosition.generated("test"));
		builder.returnValue(builder.constVoid());
		program.functions = [builder.finish("capture", Void, Ordinary)];
		program.staticFields = [{name: "Branch.staticPayload", type: Enum(SymbolTable.intern("StaticPayload"))}];
		var reach = new IrEnumEscapeReach(program);
		for (root in [Obj(SymbolTable.intern("Branch")), Virtual(SymbolTable.intern("Contract")), Function([], Void)]) {
			var result = reach.collect([IrTypeIds.id(root)], _ -> false);
			if (!result.exists("Tag") || !result.exists("Payload"))
				throw "Lost transitive enum reach: " + ValueText.of(root);
		}
		if (!reach.collect([IrTypeIds.id(Obj(SymbolTable.intern("Branch")))], _ -> false).exists("DerivedTag"))
			throw "Lost derived-class field reach";
		if (!reach.collect([IrTypeIds.id(Virtual(SymbolTable.intern("Contract")))], _ -> false).exists("StaticPayload"))
			throw "Lost inherited static layout";
		if (compiler.ir.passes.enums.IrArrayRuntimeNatives.isStorage("__array_user_extension"))
			throw "Array classification must fail closed";
		program.enums = [
			{name: "Tag", cases: [{name: "Only", params: []}]},
			{name: "Payload", cases: [{name: "Value", params: [I32]}]}
		];
		var escaped = new IrBuilder(),
			owner = escaped.argument("owner", Obj(SymbolTable.intern("Impl")));
		escaped.toDyn(owner);
		escaped.returnValue(escaped.constInt(42));
		program.functions.push(escaped.finish("escape", I32, Ordinary));
		var eligibility = new compiler.ir.passes.enums.IrInlineEnumEligibility(program,
			new compiler.ir.passes.enums.IrInlineEnumLayout(program.enums, program.objects, 64, HashLink));
		if (eligibility.allowed.exists("Payload"))
			throw "Inline eligibility ignored transitive escape";
		var projected = compiler.ir.passes.enums.IrClosedEnumTagAbi.run(program);
		if (!compiler.ir.IrVerifier.sameType(Needed.present(projected.objects.find(entry -> entry.name == "Leaf"),
			"the projected Leaf object").fields[0].type,
			EnumTag(SymbolTable.intern("Tag"))))
			throw "Closed-tag ABI ignored the same transitive escape";
		var nativeRoots:Array<Int> = [];
		IrEnumEscapeReach.addNativeRoot(nativeRoots, Abstract(SymbolTable.intern("probe-handle")));
		if (nativeRoots.length != 0)
			throw "An opaque native handle became a reach root";
		checkSharedValueGraph();
		checkUnknownArrayNative();
		checkFactory();
		checkInvalidFactory();
		println("PASS: shared enum escape reach and typed array factory");
	}

	static function checkSharedValueGraph():Void {
		var program = new IrProgram("main");
		// Each pair points to the same next shape. A path-local visited set expands
		// this graph exponentially; shared reach must visit each declaration once.
		for (index in 0...32)
			program.enums.push({
				name: "Shared" + index,
				cases: [
					{
						name: "Pair",
						params: [
							Enum(SymbolTable.intern("Shared" + (index + 1))),
							Enum(SymbolTable.intern("Shared" + (index + 1)))
						]
					}
				]
			});
		program.enums.push({name: "Shared32", cases: [{name: "End", params: []}]});
		var reached = new IrEnumEscapeReach(program).collect([IrTypeIds.id(Enum(SymbolTable.intern("Shared0")))],
			_ -> false);
		for (index in 0...33)
			if (!reached.exists("Shared" + index))
				throw "Lost shared value graph leaf " + index;
	}

	static function checkUnknownArrayNative():Void {
		var program = new IrProgram("main"), builder = new IrBuilder();
		program.enums = [{name: "Tag", cases: [{name: "Only", params: []}]}];
		program.natives = [
			{
				name: "__array_user_extension",
				library: "probe",
				symbol: "array_extension",
				arguments: [Array(EnumTag(SymbolTable.intern("Tag"))), Dyn],
				result: Void
			}
		];
		var array = builder.argument("array", Array(EnumTag(SymbolTable.intern("Tag")))),
			tag = builder.argument("tag", EnumTag(SymbolTable.intern("Tag")));
		builder.call("__array_user_extension", [array, tag], Void);
		builder.returnValue(builder.constVoid());
		program.functions = [builder.finish("main", Void, Ordinary)];
		compiler.ir.passes.enums.IrEnumTagLowering.escapes(program);
		var adapted = false, body = program.functions[0].body;
		for (row in IrRows.of(program.functions[0], IrOpcode.Call))
			if (body.symbol(row).name == "__array_user_extension")
				adapted = compiler.ir.IrVerifier.sameType(body.valueType(body.operand(row, 1)), Dyn);
		if (!adapted)
			throw "An unknown array-prefixed native bypassed tag escape adaptation";
	}

	static function checkFactory():Void {
		var program = new IrProgram("main"), builder = new IrBuilder();
		program.enums = [{name: "Tag", cases: [{name: "Only", params: []}]}];
		var array = builder.call(IrArrayFactory.NAME, [builder.constInt(3)], Array(EnumTag(SymbolTable.intern("Tag"))));
		// No erased allocation, descriptor or adjacent instruction protocol exists to match.
		builder.constString("unrelated instruction");
		var size = builder.freshValue("v", I32);
		builder.rowsIn(builder.currentBlock()).unary(IrOpcode.ArraySize, size, array, IrPosition.generated("test"));
		builder.returnValue(size);
		program.functions = [builder.finish("main", I32, Ordinary)];
		compiler.ir.IrVerifier.verify(program);
		if (new compiler.ir.inspect.IrInterpreter(program).run("main") != 3)
			throw "Semantic array factory interpreter result";
		program = compiler.ir.passes.enums.IrClosedEnumTagAbi.run(program);
		IrArrayFactory.lower(program);
		var found = false;
		for (fn in program.functions) {
			var body = fn.body;
			for (row in body.rows())
				switch body.opcode(row) {
					case IrOpcode.Call if (body.symbol(row).name == "__array_alloc_i32"):
						found = body.operandCount(row) == 1
							&& compiler.ir.IrVerifier.sameType(body.valueType(body.output(row)), Array(I32));
					case IrOpcode.Call if (body.symbol(row).name == IrArrayFactory.NAME):
						throw "Logical factory survived allocation emission";
					case IrOpcode.TypeValue, IrOpcode.ToDyn, IrOpcode.SafeCast:
						throw "Closed tag allocation acquired a descriptor or erase/cast";
					default:
				}
		}
		if (!found)
			throw "Closed tag factory did not emit the I32 allocator";
	}

	static function checkInvalidFactory():Void {
		var invalid = new IrBuilder(), program = new IrProgram("main");
		invalid.call(IrArrayFactory.NAME, [], Array(I32));
		invalid.returnValue(invalid.constInt(0));
		program.functions = [invalid.finish("main", I32, Ordinary)];
		var rejected = false;
		try
			compiler.ir.IrVerifier.verify(program)
		catch (error:Dynamic) {
			if (ValueText.of(error) != "IR verification failed for main: Invalid typed array factory signature")
				throw error;
			rejected = true;
		}
		if (!rejected)
			throw "Verifier accepted an invalid typed array factory";
	}
}
