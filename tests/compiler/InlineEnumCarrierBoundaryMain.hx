import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrVerifier;
import compiler.ir.passes.scalars.IrScalarArguments;
import compiler.ir.passes.values.IrValueLaneReference;
import runtime.SystemRandom;
import runtime.ValueText;
import std.process.Environment;

/** Private payload references may cross only a verified scalar ABI. */
class InlineEnumCarrierBoundaryMain {
	static function tempRoot():String {
		var root = Environment.variable("TMPDIR");
		return root == null ? "/tmp" : root;
	}

	static final uniqueStem = "InlineEnumCarrierBoundaryMain-" + SystemRandom.next(0x7fffffff) + "-";

	static function reject(label:String, build:IrProgram->Void, expected:String):Void {
		var p = new IrProgram("main");
		build(p);
		var message = "";
		try
			IrVerifier.verify(p)
		catch (error:Dynamic)
			message = ValueText.of(error);
		if (!message.contains(expected))
			throw label + ": expected " + expected + ", got " + message;
		println("PASS: rejects " + label);
	}

	static function main():Void {
		reject("ordinary carrier argument", p -> {
			var b = new IrBuilder();
			b.argument("value", IrValueLaneReference.type());
			b.returnValue(b.constInt(42));
			p.functions = [b.finish("main", I32, Ordinary)];
		}, "A value lane reference cannot cross an ordinary function boundary");
		reject("scalar function returning a carrier", p -> {
			p.entryPoint = IrScalarArguments.PREFIX + "bad";
			var b = new IrBuilder();
			b.returnValue(b.constNull(IrValueLaneReference.type()));
			p.functions = [
				b.finish(p.entryPoint, IrValueLaneReference.type(), ScalarArguments("bad", GeneratedHelper))
			];
		}, "A value lane reference cannot be returned");
		for (name in ["nativeEscape", IrScalarArguments.PREFIX + "fakeNative"])
			reject(name, p -> {
				p.natives = [
					{
						name: name,
						library: "test",
						symbol: "escape",
						arguments: [IrValueLaneReference.type()],
						result: Void
					}
				];
				var b = new IrBuilder();
				b.call(name, [b.constNull(IrValueLaneReference.type())], Void);
				b.returnValue(b.constInt(42));
				p.functions = [b.finish("main", I32, Ordinary)];
			}, "A value lane reference cannot escape its operation");
		reject("wrong private argument signature", p -> {
			var name = IrScalarArguments.PREFIX + "typed",
				callee = new IrBuilder();
			callee.argument("value", I32);
			callee.returnValue(callee.constVoid());
			var b = new IrBuilder();
			b.call(name, [b.constNull(IrValueLaneReference.type())], Void);
			b.returnValue(b.constInt(42));
			p.functions = [
				b.finish("main", I32, Ordinary),
				callee.finish(name, Void, ScalarArguments("typed", GeneratedHelper))
			];
		}, "Wrong IR argument type");
		for (array in [false, true])
			reject(array ? "scalar enum storage array boxed as Dynamic" : "scalar enum storage boxed as Dynamic",
				p -> {
					var name = "$inline-enum:Scalar";
					p.objects = [
						{
							name: name,
							isValue: true,
							base: null,
							interfaces: [],
							methods: [],
							fields: [{name: "tag", type: I32}, {name: "scalar0", type: I32}],
							inlineEnum: "Scalar"
						}
					];
					var b = new IrBuilder(),
						value = array ? b.argument("array", Array(Obj(SymbolTable.intern(name)))) : b.valueInit(name);
					b.returnValue(b.toDyn(value));
					p.functions = [b.finish("main", Dyn, Ordinary)];
				}, "requires a logical Dynamic adapter");
		for (nested in [false, true])
			reject(nested ? "nested carrier record boxed as Dynamic" : "carrier record boxed as Dynamic", p -> {
				var packet:IrObject = {
					name: "Packet",
					isValue: true,
					base: null,
					interfaces: [],
					methods: [],
					fields: [{name: "reference0", type: IrValueLaneReference.type()}]
				};
				var outer:IrObject = {
					name: "Outer",
					isValue: true,
					base: null,
					interfaces: [],
					methods: [],
					fields: [{name: "packet", type: Obj(SymbolTable.intern("Packet"))}]
				};
				p.objects = [packet, outer];
				var b = new IrBuilder(), value = b.valueInit("Packet");
				b.fieldSet(value, "reference0", b.constNull(IrValueLaneReference.type()));
				if (nested) {
					var wrapper = b.valueInit("Outer");
					b.fieldSet(wrapper, "packet", value);
					value = wrapper;
				}
				b.returnValue(b.toDyn(value));
				p.functions = [b.finish("main", Dyn, Ordinary)];
			}, "requires a logical Dynamic adapter");
		reject("carrier record recovered from Dynamic without an adapter", p -> {
			p.objects = [
				{
					name: "Packet",
					isValue: true,
					base: null,
					interfaces: [],
					methods: [],
					fields: [{name: "reference0", type: IrValueLaneReference.type()}]
				}
			];
			var b = new IrBuilder();
			b.safeCast(b.constNull(Dyn), Obj(SymbolTable.intern("Packet")));
			b.returnValue(b.constInt(42));
			p.functions = [b.finish("main", I32, Ordinary)];
		}, "requires a logical cast adapter");
		reject("negative slot namespace", p -> {
			var b = new IrBuilder();
			b.returnValue(b.constInt(42));
			p.functions = [
				b.finish("main", I32, ValueArraySlot(-1, Obj(SymbolTable.intern("Packet")), Read(0, [], false)))
			];
		}, "Invalid value-array slot namespace");
		reject("negative slot index", p -> {
			var b = new IrBuilder();
			b.returnValue(b.constInt(42));
			p.functions = [
				b.finish("main", I32, ValueArraySlot(0, Obj(SymbolTable.intern("Packet")), Read(-1, [], false)))
			];
		}, "Invalid value-array slot");
		for (wrongPath in [false, true])
			reject(wrongPath ? "forged lane field path" : "wrong lane array signature", p -> {
				var element:IrType = Obj(SymbolTable.intern("Packet"));
				var packet:IrObject = {
					name: "Packet",
					isValue: true,
					base: null,
					interfaces: [],
					methods: [],
					fields: [
						{name: "optional", type: Nullable(I32)},
						{name: "value", type: I32},
						{name: "owner", type: IrValueLaneReference.type()}
					]
				};
				var objects = compiler.ir.IrObjectTable.of([packet.name => packet]),
					shape = new compiler.ir.passes.values.IrValueLaneLayout(objects, 64, HashLink).shape(element);
				var helpers = new compiler.ir.passes.arrays.IrValueArraySlotHelpers(0, element, shape),
					slot = helpers.slot(["owner"]),
					name = helpers.getter(slot);
				var b = new IrBuilder();
				b.argument("array", Array(wrongPath ? element : Dyn));
				b.argument("index", I32);
				b.returnValue(b.constNull(IrValueLaneReference.type()));
				p.entryPoint = name;
				p.objects = [packet];
				p.functions = [
					b.finish(name, IrValueLaneReference.type(),
						ValueArraySlot(0, element, Read(slot, wrongPath ? ["value"] : ["owner"], true)))
				];
			}, "Invalid lane carrier accessor signature");
	}
}
