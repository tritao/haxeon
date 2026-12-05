import compiler.CompileOptions;
import compiler.ir.codec.IrBodyCodec;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrObjectTable;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPosition;
import compiler.ir.model.SourceProvenance;
import compiler.ir.model.SourceProvenance.Located;
import compiler.ir.passes.cleanup.IrLoadStoreForwarding;
import compiler.ir.passes.inlining.IrInliner;
import compiler.ir.passes.inlining.IrInliner.IrInlineCache;

class LoadStoreMain {
	/** The pass on `fn`'s body: `fn` itself when it changes nothing, else the edited body decoded. */
	static function forward(fn:IrFunction, ?objects:IrObjectTable):IrFunction {
		var body = compiler.ir.model.IrBodyBuilder.encode(fn);
		return IrLoadStoreForwarding.runBody(body, objects, new compiler.ir.model.IrPassScratch())
			? body.toFunction() : fn;
	}

	static function expect(ok:Bool, message:String):Void {
		if (!ok)
			throw message;
	}

	static function loads(fn:IrFunction):Int {
		var n = 0;
		for (b in fn.blocks)
			for (loc in b.instructions)
				switch loc.value {
					case FieldGet(_, _, _), ArrayGet(_, _, _):
						n++;
					default:
				}
		return n;
	}

	static function finish(b:IrBuilder, out:IrValue):IrFunction {
		b.returnValue(out);
		return b.finish("test", out.type, Ordinary);
	}

	static function fieldCase(name:String, gap:(IrBuilder, IrValue, IrValue) -> Void, expected:Int):Void {
		var b = new IrBuilder(),
			o = b.argument("o", Obj("Box")),
			other = b.argument("alias", Obj("Box"));
		var first = b.fieldGet(o, "n", I32);
		gap(b, o, other);
		var second = b.fieldGet(o, "n", I32),
			fn = finish(b, b.add(first, second));
		var bytes = IrBodyCodec.encode(fn);
		var result = forward(fn);
		expect(loads(result) == expected, name);
		expect(bytes.compare(IrBodyCodec.encode(fn)) == 0, "input mutated: " + name);
		expect(forward(result) == result, "idempotent identity: " + name);
	}

	static function arrayCase(name:String, unknown:Bool, alias:Bool, same:Bool, expected:Int):Void {
		var b = new IrBuilder(),
			a = b.argument("a", Array(I32)),
			other = b.argument("alias", Array(I32));
		var i = unknown ? b.argument("i", I32) : b.constInt(0);
		var j = same ? (unknown ? i : b.constInt(0)) : (unknown ? b.argument("j", I32) : b.constInt(1));
		var first = new IrValue(100, "first", I32),
			last = new IrValue(101, "last", I32);
		b.rowsIn(compiler.ir.model.IrBlockId.of(0)).binary(IrOpcode.ArrayGet, first, a, i,
			IrPosition.generated("test"));
		b.rowsIn(compiler.ir.model.IrBlockId.of(0)).store(IrOpcode.ArraySet, [alias ? other : a, j, b.constInt(8)], 0,
			IrPosition.generated("test"));
		b.rowsIn(compiler.ir.model.IrBlockId.of(0)).binary(IrOpcode.ArrayGet, last, a, i, IrPosition.generated("test"));
		expect(loads(forward(finish(b, b.add(first, last)))) == expected, name);
	}

	static function crossBlockCases():Void {
		for (kind in 0...4) {
			var b = new IrBuilder(),
				object = b.argument("object", Obj("Box")),
				alias = b.argument("alias", Obj("Box")),
				condition = b.argument("condition", Bool),
				first = b.fieldGet(object, "n", I32),
				yes = b.createBlock(),
				no = b.createBlock(),
				join = b.createBlock();
			b.branch(condition, yes, no);
			b.select(yes);
			if (kind == 1) b.call("mutate", [object], Void);
			if (kind == 2) b.fieldSet(alias, "n", b.constInt(0));
			if (kind == 3) b.fieldSet(alias, "other", b.constInt(0));
			b.jump(join);
			b.select(no);
			b.jump(join);
			b.select(join);
			var second = b.fieldGet(object, "n", I32),
				result = forward(finish(b, b.add(first, second)));
			expect(loads(result) == (kind == 1 || kind == 2 ? 2 : 1), 'join clobber case $kind');
		}
		for (clobber in [false, true]) for (before in [false, true]) {
			var b = new IrBuilder(),
				object = b.argument("object", Obj("Box")),
				condition = b.argument("condition", Bool),
				header = b.createBlock(),
				body = b.createBlock(),
				exit = b.createBlock();
			if (before) b.fieldGet(object, "n", I32);
			b.jump(header);
			b.select(header);
			var value = b.fieldGet(object, "n", I32);
			b.branch(condition, body, exit);
			b.select(body);
			if (clobber) b.fieldSet(object, "n", b.constInt(2));
			b.jump(header);
			b.select(exit);
			var result = forward(finish(b, value));
			expect(loads(result) == (before && clobber ? 2 : 1), 'loop before=$before clobber=$clobber');
		}
		var b = new IrBuilder(),
			object = b.argument("object", Obj("Box")),
			condition = b.argument("condition", Bool),
			yes = b.createBlock(),
			no = b.createBlock(),
			join = b.createBlock();
		b.branch(condition, yes, no);
		b.select(yes);
		b.fieldGet(object, "n", I32);
		b.jump(join);
		b.select(no);
		b.jump(join);
		b.select(join);
		expect(loads(forward(finish(b, b.fieldGet(object, "n", I32)))) == 2,
			"a load on one branch does not dominate the join");
		b = new IrBuilder();
		object = b.argument("object", Obj("Box"));
		var storeNext = b.createBlock();
		b.fieldSet(object, "n", b.constInt(7));
		b.jump(storeNext);
		b.select(storeNext);
		expect(loads(forward(finish(b, b.fieldGet(object, "n", I32)))) == 1,
			"a store does not create a cross-block load fact");
		b = new IrBuilder();
		object = b.argument("object", Obj("Box"));
		var next = b.createBlock();
		b.fieldGet(object, "n", I32);
		b.rowsIn(compiler.ir.model.IrBlockId.of(0)).endTry(0, false, IrPosition.generated("test"));
		b.jump(next);
		b.select(next);
		expect(loads(forward(finish(b, b.fieldGet(object, "n", I32)))) == 2,
			"exception regions do not propagate field facts across blocks");
	}

	static function main():Void {
		var b = new IrBuilder(),
			o = b.argument("o", Obj("Box")),
			stored = b.constInt(42);
		b.fieldSet(o, "n", stored);
		var reload = b.fieldGet(o, "n", I32), fn = finish(b, reload);
		var binding:IrDebugBinding = {
			identity: "n",
			name: "n",
			value: reload,
			anchor: compiler.core.SourceAnchor.file("test.hx"),
			scopeStart: 0,
			scopeEnd: 10
		};
		fn = new IrFunction(fn.name, fn.arguments, fn.result, fn.blocks, Ordinary, [binding]);
		var result = forward(fn);
		expect(loads(result) == 0, "store then load");
		expect(result.debugBindings[0].value.id == stored.id, "debug binding substitution");
		switch Needed.present(result.blocks[0].terminator, "result.blocks[0].terminator").value {
			case Return(v):
				expect(v.id == stored.id, "return substitution");
			default:
				throw "return";
		}
		expect(compiler.ir.model.IrPosition.of(result.blocks[0].instructions[1].provenance)
			.toInt() == compiler.ir.model.IrPosition.of(fn.blocks[0].instructions[1].provenance).toInt(),
			"surviving provenance");
		fieldCase("repeat", (b, o, a) -> {}, 1);
		fieldCase("alias", (b, o, a) -> b.fieldSet(a, "n", b.constInt(8)), 2);
		fieldCase("other field", (b, o, a) -> b.fieldSet(a, "m", b.constInt(8)), 1);
		fieldCase("call", (b, o, a) -> b.call("mutate", [o], Void), 2);
		fieldCase("receiver check preserves loaded fields",
			(b, o, a) -> b.call(compiler.ir.names.IrReceiverCheck.NAME, [a], Void), 1);
		fieldCase("native call", (b, o, a) -> b.cNativeCall("mutate", [o], Void), 2);
		fieldCase("closure", (b, o, a) -> b.callClosure(b.argument("closure", Function([], Void)), [], Void), 2);
		fieldCase("method",
			(b, o, a) -> b.rowsIn(compiler.ir.model.IrBlockId.of(0)).methodCall(new IrValue(100, "call", Void), o,
			"mutate", [], false, IrPosition.generated("test")), 2);
		fieldCase("try", (b, o, a) -> b.rowsIn(compiler.ir.model.IrBlockId.of(0)).beginTry(1, 2, false,
			IrPosition.generated("test")), 2);
		fieldCase("end try",
			(b, o, a) -> b.rowsIn(compiler.ir.model.IrBlockId.of(0)).endTry(1, false, IrPosition.generated("test")), 2);
		fieldCase("catch",
			(b, o, a) -> b.rowsIn(compiler.ir.model.IrBlockId.of(0)).plain(IrOpcode.Catch,
			new IrValue(100, "error", Dyn), 0, IrPosition.generated("test")),
			2);
		fieldCase("raw store", (b, o,
			a) -> b.rowsIn(compiler.ir.model.IrBlockId.of(0)).store(IrOpcode.MemoryStore, [
				b.argument("ptr", RawPtr),
				b.constInt(8)
			], 4, IrPosition.generated("test")), 2);
		fieldCase("fresh allocation", (b, o, a) -> b.newObject("Box"), 1);
		arrayCase("same constant", false, false, true, 1);
		arrayCase("distinct constants", false, false, false, 1);
		arrayCase("same SSA index", true, false, true, 1);
		arrayCase("unknown indices", true, false, false, 2);
		arrayCase("array alias constants", false, true, false, 2);
		arrayCase("array alias indices", true, true, false, 2);
		b = new IrBuilder();
		o = b.argument("o", Obj("Box"));
		var nullable = b.argument("nullable", Nullable(I32));
		b.fieldSet(o, "dyn", nullable);
		expect(loads(forward(finish(b, b.fieldGet(o, "dyn", Dyn)))) == 1, "exact types only");
		var objects:Map<String, IrObject> = [];
		objects.set("Value", {
			name: "Value",
			isValue: true,
			base: null,
			interfaces: [],
			fields: [{name: "n", type: I32}],
			methods: []
		});
		b = new IrBuilder();
		o = b.argument("o", Obj("Box"));
		var value = b.argument("v", Obj("Value"));
		b.fieldSet(o, "v", value);
		var _ = b.fieldGet(o, "v", Obj("Value")),
			v2 = b.fieldGet(o, "v", Obj("Value"));
		expect(loads(forward(finish(b, v2), IrObjectTable.of(objects))) == 2,
			"inline value fields must not be forwarded");
		objects.set("Narrow", {
			name: "Narrow", isValue: true, base: null, interfaces: [], methods: [],
			fields: [
				{
					name: "small",
					type: I32,
					nativeLayout: {size: 2, alignment: 2, offset: 0, signed: true, inlineRecord: false}
				},
				{
					name: "wide",
					type: I32,
					nativeLayout: {size: 4, alignment: 4, offset: 4, signed: true, inlineRecord: false}
				},
				{
					name: "fraction",
					type: F32,
					nativeLayout: {size: 4, alignment: 4, offset: 8, signed: true, inlineRecord: false}
				}
			]
		});
		b = new IrBuilder();
		o = b.argument("narrow", Obj("Narrow"));
		stored = b.constInt(65535);
		b.fieldSet(o, "small", stored);
		expect(loads(forward(finish(b, b.fieldGet(o, "small", I32)), IrObjectTable.of(objects))) == 1,
			"a narrow native store must be loaded back after truncation and sign extension");
		b = new IrBuilder();
		o = b.argument("wide", Obj("Narrow"));
		stored = b.constInt(65535);
		b.fieldSet(o, "wide", stored);
		expect(loads(forward(finish(b, b.fieldGet(o, "wide", I32)), IrObjectTable.of(objects))) == 0,
			"a full-width native store can still be forwarded");
		b = new IrBuilder();
		o = b.argument("float", Obj("Narrow"));
		var f32 = b.argument("fraction", F32);
		b.fieldSet(o, "fraction", f32);
		expect(loads(forward(finish(b, b.fieldGet(o, "fraction", F32)), IrObjectTable.of(objects)))
			== 1,
			"a native Float32 store must be read after rounding");
		objects.set("ManagedFloat", {
			name: "ManagedFloat", isValue: true, base: null, interfaces: [], methods: [],
			fields: [
				{name: "fraction", type: F32},
				{name: "text", type: Bytes}
			]
		});
		b = new IrBuilder();
		o = b.argument("managed", Obj("ManagedFloat"));
		f32 = b.argument("fraction", F32);
		b.fieldSet(o, "fraction", f32);
		expect(loads(forward(finish(b, b.fieldGet(o, "fraction", F32)), IrObjectTable.of(objects)))
			== 1,
			"Float32 storage rounds even in an object without a native layout");
		// Replacing an inline value also changes primitive fields reached through interior pointers.
		b = new IrBuilder();
		o = b.argument("holder", Obj("Box"));
		var interior = b.argument("interior", Obj("Value"));
		value = b.argument("replacement", Obj("Value"));
		b.fieldGet(interior, "n", I32);
		b.fieldSet(o, "v", value);
		expect(loads(forward(finish(b, b.fieldGet(interior, "n", I32)), IrObjectTable.of(objects)))
			== 2,
			"inline copies kill interior facts");
		// Available field facts cross clean edges, and eliminated values are substituted in successor phis.
		b = new IrBuilder();
		o = b.argument("o", Obj("Box"));
		stored = b.constInt(42);
		b.fieldSet(o, "n", stored);
		reload = b.fieldGet(o, "n", I32);
		var next = b.createBlock();
		b.jump(next);
		b.select(next);
		var phi = b.phi(I32, [{block: 0, value: reload}]);
		var later = b.fieldGet(o, "n", I32);
		result = forward(finish(b, b.add(phi, later)));
		expect(loads(result) == 0, "a field store dominates the reload across the edge");
		switch result.blocks[1].instructions[0].value {
			case Phi(_, inputs):
				expect(inputs[0].value.id == stored.id, "phi substitution");
			default:
				throw "phi";
		}
		// Disabled inlining still publishes forwarding, and changing its switch invalidates memoized output.
		var forwarding = new CompileOptions({inlining: false}),
			notForwarding = new CompileOptions({inlining: false, loadStoreForwarding: false});
		var program = new IrProgram("test"), cache = new IrInlineCache();
		program.functions = [fn];
		IrInliner.run(program, cache, compiler.ir.pipeline.TargetProfile.wasm, forwarding);
		expect(loads(program.functions[0]) == 0, "forward with inliner off");
		program.functions = [fn];
		expect(IrInliner.run(program, cache, compiler.ir.pipeline.TargetProfile.wasm,
			forwarding).length == 0, "memo unchanged");
		program.functions = [fn];
		expect(IrInliner.run(program, cache, compiler.ir.pipeline.TargetProfile.wasm,
			notForwarding).indexOf("test") >= 0,
			"switch changes published bytes");
		expect(program.functions[0] == fn, "disabled pass identity");
		crossBlockCases();
		Sys.println("PASS: load/store forwarding");
	}
}
