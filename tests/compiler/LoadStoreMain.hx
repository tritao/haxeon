import compiler.CompileOptions;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrFunction.IrDebugBinding;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPosition;
import compiler.ir.SourceProvenance;
import compiler.ir.codec.IrBodyCodec;
import compiler.ir.passes.cleanup.IrLoadStoreForwarding;

class LoadStoreMain {
	/** The pass on a copy of `fn`'s body: `fn` itself when it changes nothing, else the function the edited copy is. */
	static function forward(fn:IrFunction, ?objects:IrObjectTable):IrFunction {
		var body = fn.body.thaw();
		return IrLoadStoreForwarding.runBody(body, objects, new compiler.ir.IrPassScratch())
			? IrFunction.ofBody(body.freeze(true)) : fn;
	}

	static function expect(ok:Bool, message:String):Void {
		if (!ok)
			throw message;
	}

	static function loads(fn:IrFunction):Int
		return IrRows.count(fn, IrOpcode.FieldGet) + IrRows.count(fn, IrOpcode.ArrayGet);

	static function finish(b:IrBuilder, out:IrValue, ?bindings:Array<IrDebugBinding>):IrFunction {
		b.returnValue(out);
		return b.finish("test", out.type, Ordinary, bindings);
	}

	static function fieldCase(name:String, gap:(IrBuilder, IrValue, IrValue) -> Void, expected:Int):Void {
		var b = new IrBuilder(),
			o = b.argument("o", Obj(SymbolTable.intern("Box"))),
			other = b.argument("alias", Obj(SymbolTable.intern("Box")));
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
		b.rowsIn(compiler.ir.IrBlockId.of(0)).binary(IrOpcode.ArrayGet, first, a, i,
			IrPosition.generated("test"));
		b.rowsIn(compiler.ir.IrBlockId.of(0)).store(IrOpcode.ArraySet, [alias ? other : a, j, b.constInt(8)], 0,
			IrPosition.generated("test"));
		b.rowsIn(compiler.ir.IrBlockId.of(0)).binary(IrOpcode.ArrayGet, last, a, i, IrPosition.generated("test"));
		expect(loads(forward(finish(b, b.add(first, last)))) == expected, name);
	}

	static function crossBlockCases():Void {
		for (kind in 0...4) {
			var b = new IrBuilder(),
				object = b.argument("object", Obj(SymbolTable.intern("Box"))),
				alias = b.argument("alias", Obj(SymbolTable.intern("Box"))),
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
				object = b.argument("object", Obj(SymbolTable.intern("Box"))),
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
			object = b.argument("object", Obj(SymbolTable.intern("Box"))),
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
		object = b.argument("object", Obj(SymbolTable.intern("Box")));
		var storeNext = b.createBlock();
		b.fieldSet(object, "n", b.constInt(7));
		b.jump(storeNext);
		b.select(storeNext);
		expect(loads(forward(finish(b, b.fieldGet(object, "n", I32)))) == 1,
			"a store does not create a cross-block load fact");
		b = new IrBuilder();
		object = b.argument("object", Obj(SymbolTable.intern("Box")));
		var next = b.createBlock();
		b.fieldGet(object, "n", I32);
		b.rowsIn(compiler.ir.IrBlockId.of(0)).endTry(0, false, IrPosition.generated("test"));
		b.jump(next);
		b.select(next);
		expect(loads(forward(finish(b, b.fieldGet(object, "n", I32)))) == 2,
			"exception regions do not propagate field facts across blocks");
	}

	static function runtimePurityAndEqualCases():Void {
		// Pure Equal (null check, Bytes, Array, Nullable(I32)) preserves block-local FieldGet.
		fieldCase("null check Equal preserves fields",
			(b, o, a) -> b.equal(o, b.constNull(Obj(SymbolTable.intern("Box")))), 1);
		fieldCase("Bytes Equal preserves fields",
			(b, o, a) -> b.equal(b.argument("s1", Bytes), b.argument("s2", Bytes)), 1);
		fieldCase("Nullable I32 Equal preserves fields",
			(b, o, a) -> b.equal(b.argument("n1", Nullable(I32)), b.argument("n2", Nullable(I32))), 1);
		// Non-null Obj Equal can invoke __compare: MUST invalidate FieldGet!
		fieldCase("non-null Obj Equal invalidates fields",
			(b, o, a) -> b.equal(o, a), 2);
		fieldCase("Dyn Equal invalidates fields",
			(b, o, a) -> b.equal(b.argument("d1", Dyn), b.argument("d2", Dyn)), 2);

		// haxeon_runtime helpers preserve block-local FieldGet.
		fieldCase("__string_length preserves fields",
			(b, o, a) -> b.call("__string_length", [b.argument("s", Bytes)], I32), 1);
		fieldCase("__string_concat preserves fields",
			(b, o, a) -> b.call("__string_concat", [b.argument("s1", Bytes), b.argument("s2", Bytes)], Bytes), 1);
		fieldCase("__bytes_length preserves fields",
			(b, o, a) -> b.call("__bytes_length", [b.argument("bs", ManagedBytes)], I32), 1);
		fieldCase("__array_alloc_i32 preserves fields",
			(b, o, a) -> b.call("__array_alloc_i32", [b.constInt(4)], Array(I32)), 1);
		fieldCase("__array_push_i32 preserves fields",
			(b, o, a) -> b.call("__array_push_i32", [b.argument("arr", Array(I32)), b.constInt(1)], I32), 1);

		// Non-writing opcodes preserve FieldGet; StructureSet MUST invalidate FieldGet!
		fieldCase("Upcast preserves fields",
			(b, o, a) -> b.upcast(o, Obj(SymbolTable.intern("Base"))), 1);
		fieldCase("ClassId preserves fields",
			(b, o, a) -> b.classId(o), 1);
		fieldCase("GlobalGet preserves fields",
			(b, o, a) -> b.globalGet("g", I32), 1);
		fieldCase("GlobalSet preserves fields",
			(b, o, a) -> b.globalSet("g", b.constInt(1)), 1);
		fieldCase("StructureGet preserves fields",
			(b, o, a) -> b.fieldGet(b.argument("s", Structure(SymbolTable.intern("S"))), "n", I32), 1);
		fieldCase("StructureSet invalidates fields",
			(b, o, a) -> b.fieldSet(b.argument("s", Structure(SymbolTable.intern("S"))), "n", b.constInt(9)), 2);

		// Block-local ArrayGet across runtime calls:
		// __string_length preserves ArrayGet, whereas __array_push_i32 MUST invalidate ArrayGet!
		for (mutatesArray in [false, true]) {
			var b = new IrBuilder(),
				arr = b.argument("arr", Array(I32)),
				s = b.argument("s", Bytes),
				idx = b.constInt(0);
			var first = new IrValue(100, "first", I32),
				second = new IrValue(101, "second", I32);
			b.rowsIn(compiler.ir.IrBlockId.of(0)).binary(IrOpcode.ArrayGet, first, arr, idx,
				IrPosition.generated("test"));
			if (mutatesArray)
				b.call("__array_push_i32", [arr, b.constInt(7)], I32);
			else
				b.call("__string_length", [s], I32);
			b.rowsIn(compiler.ir.IrBlockId.of(0)).binary(IrOpcode.ArrayGet, second, arr, idx,
				IrPosition.generated("test"));
			expect(loads(forward(finish(b, b.add(first, second)))) == (mutatesArray ? 2 : 1),
				'array get across runtime call mutatesArray=$mutatesArray');
		}

		// Cross-block FieldGet across pure runtime calls and null-check Equal vs impure Obj Equal!
		for (kind in 0...4) {
			var b = new IrBuilder(),
				object = b.argument("object", Obj(SymbolTable.intern("Box"))),
				alias = b.argument("alias", Obj(SymbolTable.intern("Box"))),
				s = b.argument("s", Bytes),
				arr = b.argument("arr", Array(I32)),
				condition = b.argument("condition", Bool),
				first = b.fieldGet(object, "n", I32),
				yes = b.createBlock(),
				no = b.createBlock(),
				join = b.createBlock();
			b.branch(condition, yes, no);
			b.select(yes);
			switch kind {
				case 0: b.call("__string_concat", [s, s], Bytes);
				case 1: b.call("__array_push_i32", [arr, b.constInt(1)], I32);
				case 2: b.equal(object, b.constNull(Obj(SymbolTable.intern("Box"))));
				case 3: b.equal(object, alias); // impure! must kill cross-block field fact
				default:
			}
			b.jump(join);
			b.select(no);
			b.jump(join);
			b.select(join);
			var second = b.fieldGet(object, "n", I32),
				result = forward(finish(b, b.add(first, second)));
			expect(loads(result) == (kind == 3 ? 2 : 1), 'cross-block runtime/equal case $kind');
		}
	}

	static function defaultInitializers():Void {
		var objects:Map<String, IrObject> = [];
		objects.set("Node", {
			name: "Node", isValue: false, base: null, interfaces: [], methods: [],
			fields: [
				{name: "left", type: Obj(SymbolTable.intern("Node"))},
				{name: "right", type: Obj(SymbolTable.intern("Node"))},
				{name: "number", type: I32},
				{name: "flag", type: Bool}
			]
		});
		var table = IrObjectTable.of(objects);
		for (kind in 0...7) {
			var b = new IrBuilder(),
				other = b.argument("other", Obj(SymbolTable.intern("Node"))),
				node = b.newObject("Node");
			switch kind {
				case 0: b.fieldSet(node, "left", b.constNull(Obj(SymbolTable.intern("Node"))));
				case 1: b.fieldSet(node, "right", other);
				case 2: b.call("mutate", [node], Void);
				case 3: b.fieldSet(other, "left", node);
				case 4:
					var next = b.createBlock();
					b.jump(next);
					b.select(next);
				case 5:
				case 6: for (i in 0...40) b.constInt(i);
			}
			b.fieldSet(node, "right", b.constNull(Obj(SymbolTable.intern("Node"))));
			var fn = finish(b, node);
			var result = forward(fn, kind == 5 ? null : table);
			var expected = [0, 2, 1, 2, 1, 1, 0];
			expect(IrRows.count(result, IrOpcode.FieldSet) == expected[kind], 'null initializer case $kind');
		}
		for (overwrite in [false, true]) {
			var b = new IrBuilder(), node = b.newObject("Node");
			if (overwrite) {
				b.fieldSet(node, "number", b.constInt(1));
				b.fieldSet(node, "flag", b.constBool(true));
			}
			b.fieldSet(node, "number", b.constInt(0));
			b.fieldSet(node, "flag", b.constBool(false));
			var result = forward(finish(b, b.fieldGet(node, "number", I32)), table);
			expect(IrRows.count(result, IrOpcode.FieldSet) == (overwrite ? 4 : 0),
				"only first stores use allocation defaults");
			expect(loads(result) == 0, "an omitted default store still supplies a forwarding fact");
		}
	}

	static function main():Void {
		var b = new IrBuilder(),
			o = b.argument("o", Obj(SymbolTable.intern("Box"))),
			stored = b.constInt(42);
		b.fieldSet(o, "n", stored);
		var reload = b.fieldGet(o, "n", I32);
		var fn = finish(b, reload, [
			{
				identity: "n",
				name: "n",
				value: reload,
				anchor: compiler.core.SourceAnchor.file("test.hx"),
				scopeStart: 0,
				scopeEnd: 10
			}
		]);
		var result = forward(fn);
		expect(loads(result) == 0, "store then load");
		expect(result.body.bindingValue(0) == stored.id, "debug binding substitution");
		var returned = result.body.terminatorRow(0);
		expect(returned >= 0 && result.body.opcode(returned) == IrOpcode.Return, "return");
		expect(result.body.operand(returned, 0) == stored.id, "return substitution");
		expect(result.body.position(IrRows.instructions(result, 0)[1]).toInt()
			== fn.body.position(IrRows.instructions(fn, 0)[1])
			.toInt(),
			"surviving provenance");
		fieldCase("repeat", (b, o, a) -> {}, 1);
		fieldCase("alias", (b, o, a) -> b.fieldSet(a, "n", b.constInt(8)), 2);
		fieldCase("other field", (b, o, a) -> b.fieldSet(a, "m", b.constInt(8)), 1);
		fieldCase("call", (b, o, a) -> b.call("mutate", [o], Void), 2);
		fieldCase("receiver check preserves loaded fields",
			(b, o, a) -> b.call(compiler.ir.IrReceiverCheck.NAME, [a], Void), 1);
		fieldCase("native call", (b, o, a) -> b.cNativeCall("mutate", [o], Void), 2);
		fieldCase("closure", (b, o, a) -> b.callClosure(b.argument("closure", Function([], Void)), [], Void), 2);
		fieldCase("method",
			(b, o, a) -> b.rowsIn(compiler.ir.IrBlockId.of(0)).methodCall(new IrValue(100, "call", Void), o,
			"mutate", [], false, IrPosition.generated("test")), 2);
		fieldCase("try", (b, o, a) -> b.rowsIn(compiler.ir.IrBlockId.of(0)).beginTry(1, 2, false,
			IrPosition.generated("test")), 2);
		fieldCase("end try",
			(b, o, a) -> b.rowsIn(compiler.ir.IrBlockId.of(0)).endTry(1, false, IrPosition.generated("test")), 2);
		fieldCase("catch",
			(b, o, a) -> b.rowsIn(compiler.ir.IrBlockId.of(0)).plain(IrOpcode.Catch,
			new IrValue(100, "error", Dyn), 0, IrPosition.generated("test")),
			2);
		fieldCase("raw store", (b, o,
			a) -> b.rowsIn(compiler.ir.IrBlockId.of(0)).store(IrOpcode.MemoryStore, [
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
		o = b.argument("o", Obj(SymbolTable.intern("Box")));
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
		o = b.argument("o", Obj(SymbolTable.intern("Box")));
		var value = b.argument("v", Obj(SymbolTable.intern("Value")));
		b.fieldSet(o, "v", value);
		var _ = b.fieldGet(o, "v", Obj(SymbolTable.intern("Value"))),
			v2 = b.fieldGet(o, "v", Obj(SymbolTable.intern("Value")));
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
		objects.set("ByteBox", {
			name: "ByteBox", isValue: false, base: null, interfaces: [], methods: [],
			fields: [{name: "small", type: U8}]
		});
		for (owner in ["ByteBox", "Narrow"]) {
			var low = owner == "ByteBox" ? 0 : -32768, high = owner == "ByteBox" ? 255 : 32767;
			for (n in [low - 1, low, high, high + 1]) {
				var test = new IrBuilder(), box = test.argument("box", Obj(SymbolTable.intern(owner)));
				test.fieldSet(box, "small", test.constInt(n));
				var result = forward(finish(test, test.fieldGet(box, "small", I32)), IrObjectTable.of(objects));
				expect(loads(result) == (n >= low && n <= high ? 0 : 1), 'constant range $owner $n');
			}
			for (mask in [-1, high, high + 1]) {
				var test = new IrBuilder(),
					box = test.argument("box", Obj(SymbolTable.intern(owner))),
					arg = test.argument("x", I32);
				test.fieldSet(box, "small", test.bitAnd(arg, test.constInt(mask)));
				var result = forward(finish(test, test.fieldGet(box, "small", I32)), IrObjectTable.of(objects));
				expect(loads(result) == (mask == high ? 0 : 1), 'masked range $owner $mask');
			}
		}
		b = new IrBuilder();
		o = b.argument("narrow", Obj(SymbolTable.intern("Narrow")));
		stored = b.constInt(65535);
		b.fieldSet(o, "small", stored);
		expect(loads(forward(finish(b, b.fieldGet(o, "small", I32)), IrObjectTable.of(objects))) == 1,
			"a narrow native store must be loaded back after truncation and sign extension");
		b = new IrBuilder();
		o = b.argument("wide", Obj(SymbolTable.intern("Narrow")));
		stored = b.constInt(65535);
		b.fieldSet(o, "wide", stored);
		expect(loads(forward(finish(b, b.fieldGet(o, "wide", I32)), IrObjectTable.of(objects))) == 0,
			"a full-width native store can still be forwarded");
		b = new IrBuilder();
		o = b.argument("float", Obj(SymbolTable.intern("Narrow")));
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
		o = b.argument("managed", Obj(SymbolTable.intern("ManagedFloat")));
		f32 = b.argument("fraction", F32);
		b.fieldSet(o, "fraction", f32);
		expect(loads(forward(finish(b, b.fieldGet(o, "fraction", F32)), IrObjectTable.of(objects)))
			== 1,
			"Float32 storage rounds even in an object without a native layout");
		// Replacing an inline value also changes primitive fields reached through interior pointers.
		b = new IrBuilder();
		o = b.argument("holder", Obj(SymbolTable.intern("Box")));
		var interior = b.argument("interior", Obj(SymbolTable.intern("Value")));
		value = b.argument("replacement", Obj(SymbolTable.intern("Value")));
		b.fieldGet(interior, "n", I32);
		b.fieldSet(o, "v", value);
		expect(loads(forward(finish(b, b.fieldGet(interior, "n", I32)), IrObjectTable.of(objects)))
			== 2,
			"inline copies kill interior facts");
		// Available field facts cross clean edges, and eliminated values are substituted in successor phis.
		b = new IrBuilder();
		o = b.argument("o", Obj(SymbolTable.intern("Box")));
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
		var phiRow = IrRows.instructions(result, 1)[0];
		expect(result.body.opcode(phiRow) == IrOpcode.Phi, "phi");
		expect(result.body.operand(phiRow, 0) == stored.id, "phi substitution");
		// Disabled inlining still publishes forwarding in a session, and changing its switch invalidates memoized output.
		var forwarding = new CompileOptions({inlining: false}),
			notForwarding = new CompileOptions({inlining: false, loadStoreForwarding: false});
		var program = new IrProgram("test"), session = new InlinerSession();
		program.functions = [fn];
		session.run(program, compiler.ir.pipeline.TargetProfile.wasm, forwarding);
		expect(loads(program.functions[0]) == 0, "forward with inliner off");
		program.functions = [fn];
		expect(session.run(program, compiler.ir.pipeline.TargetProfile.wasm, forwarding).length == 0, "memo unchanged");
		program.functions = [fn];
		expect(session.run(program, compiler.ir.pipeline.TargetProfile.wasm, notForwarding).indexOf("test") >= 0,
			"switch changes published bytes");
		expect(program.functions[0] == fn, "disabled pass identity");
		defaultInitializers();
		crossBlockCases();
		runtimePurityAndEqualCases();
		Sys.println("PASS: load/store forwarding");
	}
}
