import compiler.CompileOptions;
import compiler.backend.BackendTarget;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPosition;
import compiler.ir.IrVerifier;
import compiler.ir.passes.enums.IrEnumTagLowering;
import compiler.ir.passes.enums.IrEnumTagStorage;
import compiler.ir.passes.scalars.IrScalarWordBits;
import platform.HostFiles;
import runtime.SystemRandom;
import runtime.ValueText;
import std.process.Environment;

/** The tag retains nominal identity while its physical carrier is exactly I32. */
class EnumTagStorageMain {
	static function declaration():IrEnum
		return {name: "Mode", cases: [{name: "Off", params: []}, {name: "On", params: []}]};

	static function program():IrProgram {
		var b = new IrBuilder(),
			first = b.freshValue("v", EnumTag(SymbolTable.intern("Mode"))),
			second = b.freshValue("v", EnumTag(SymbolTable.intern("Mode")));
		b.rowsIn(b.currentBlock()).makeEnum(first, "Mode", 0, [], IrPosition.generated("test"));
		b.rowsIn(b.currentBlock()).makeEnum(second, "Mode", 1, [], IrPosition.generated("test"));
		var index = b.freshValue("v", I32);
		b.rowsIn(b.currentBlock()).unary(IrOpcode.EnumIndex, index, second, IrPosition.generated("test"));
		var checks = [
			b.equal(index, b.constInt(1)),
			b.equal(first, first),
			b.equal(b.equal(first, second), b.constBool(false)),
			b.equal(b.call(IrScalarWordBits.PACK, [first], I32), b.constInt(1)),
			b.equal(b.call(IrScalarWordBits.PACK, [b.constNull(EnumTag(SymbolTable.intern("Mode")))], I32),
				b.constInt(0))
		];
		// The adapters are called before they exist: the escape rewrite adds what is called.
		for (value in [first, second, b.constNull(EnumTag(SymbolTable.intern("Mode")))]) {
			var boxed = b.call(IrEnumTagStorage.boxName("Mode"), [value], Dyn),
				roundtrip = b.call(IrEnumTagStorage.unboxName("Mode"), [boxed], EnumTag(SymbolTable.intern("Mode")));
			checks.push(b.equal(value, roundtrip));
		}
		var failed = b.createBlock();
		for (check in checks) {
			var next = b.createBlock();
			b.branch(check, next, failed);
			b.select(next);
		}
		b.returnValue(b.constInt(42));
		b.select(failed);
		b.returnValue(b.constInt(1));
		var p = new IrProgram("main");
		p.enums = [declaration()];
		p.natives = [
			{
				name: "__std_is_exact_type",
				library: "haxeon_runtime",
				symbol: "__std_is_exact_type",
				arguments: [Dyn, TypeRef],
				result: Bool
			}
		];
		p.functions = [b.finish("main", I32, Ordinary)];
		IrEnumTagLowering.escapes(p);
		if (!p.functions.any(fn -> fn.name == IrEnumTagStorage.boxName("Mode"))
			|| !p.functions.any(fn -> fn.name == IrEnumTagStorage.unboxName("Mode")))
			throw "A call of a tag adapter did not add it";
		if (new compiler.ir.inspect.IrInterpreter(p).run() != 42) throw "Interpreter failed enum tag roundtrip";
		return p;
	}

	static function arrayProgram(target:compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget):IrProgram {
		var p = program(),
			b = new IrBuilder(),
			array = b.call("__array_alloc_ref", [b.constInt(2)], Array(EnumTag(SymbolTable.intern("Mode")))),
			value = b.freshValue("v", EnumTag(SymbolTable.intern("Mode")));
		// The bridge must request its own adapters even when no earlier escape did.
		p.functions = [p.functions[0]];
		b.rowsIn(b.currentBlock()).makeEnum(value, "Mode", 1, [], IrPosition.generated("test"));
		b.rowsIn(b.currentBlock()).store(IrOpcode.ArraySet, [array, b.constInt(0), value], 0,
			IrPosition.generated("test"));
		b.rowsIn(b.currentBlock()).store(IrOpcode.ArraySet, [
			array,
			b.constInt(1),
			b.constNull(EnumTag(SymbolTable.intern("Mode")))
		], 0,
			IrPosition.generated("test"));
		var loaded = b.freshValue("v", EnumTag(SymbolTable.intern("Mode"))),
			nil = b.freshValue("v", EnumTag(SymbolTable.intern("Mode")));
		b.rowsIn(b.currentBlock()).binary(IrOpcode.ArrayGet, loaded, array, b.constInt(0),
			IrPosition.generated("test"));
		b.rowsIn(b.currentBlock()).binary(IrOpcode.ArrayGet, nil, array, b.constInt(1), IrPosition.generated("test"));
		var owner = b.newObject("Holder");
		b.fieldSet(owner, "mode", value);
		b.fieldSet(owner, "number", b.constInt(42));
		var inField = b.fieldGet(owner, "mode", EnumTag(SymbolTable.intern("Mode")));
		if (target == HashLink) {
			p.natives.push({
				name: "nativeObjectSize",
				library: "std",
				symbol: "type_data_size",
				arguments: [TypeRef],
				result: I32
			});
			var sized = b.createBlock(), wrongSize = b.createBlock();
			b.branch(b.equal(b.call("nativeObjectSize", [b.typeValue(Obj(SymbolTable.intern("Holder")))], I32),
				b.constInt(16)), sized,
				wrongSize);
			b.select(wrongSize);
			b.returnValue(b.constInt(3));
			b.select(sized);
		}
		var fieldOkay = b.createBlock(), fieldBad = b.createBlock();
		b.branch(b.equal(inField, loaded), fieldOkay, fieldBad);
		b.select(fieldBad);
		b.returnValue(b.constInt(2));
		b.select(fieldOkay);
		p.objects.push({
			name: "Holder",
			isValue: false,
			base: null,
			interfaces: [],
			methods: [],
			fields: [
				{name: "mode", type: EnumTag(SymbolTable.intern("Mode"))},
				{name: "number", type: I32}
			]
		});
		var bad = b.createBlock(), next = b.createBlock();
		b.branch(b.equal(loaded, value), next, bad);
		b.select(next);
		var good = b.createBlock();
		b.branch(b.equal(nil, b.constNull(EnumTag(SymbolTable.intern("Mode")))), good, bad);
		b.select(good);
		b.returnValue(b.constInt(42));
		b.select(bad);
		b.returnValue(b.constInt(1));
		p.functions[0] = b.finish("main", I32, Ordinary);
		p.natives.push({
			name: "__array_alloc_ref",
			library: "haxeon_runtime",
			symbol: "__array_alloc_ref",
			arguments: [I32],
			result: Array(EnumTag(SymbolTable.intern("Mode")))
		});
		compiler.ir.passes.arrays.IrValueArrayProgramRewrite.rewrite(p, EnumTag(SymbolTable.intern("Mode")),
			target == HashLink ? 64 : 32,
			target);
		IrVerifier.verifyValueArraysLowered(p);
		return p;
	}

	/** Model a native that receives/returns the nominal boxed ABI, independently of typed source storage. */
	static function nativeProgram():IrProgram {
		var p = new IrProgram("main"),
			b = new IrBuilder(),
			value = b.freshValue("v", Enum(SymbolTable.intern("Mode")));
		p.enums = [declaration()];
		p.natives = [
			{
				name: "nativeRoundtrip",
				library: "test",
				symbol: "roundtrip",
				arguments: [Enum(SymbolTable.intern("Mode"))],
				result: Enum(SymbolTable.intern("Mode"))
			}
		];
		b.rowsIn(b.currentBlock()).makeEnum(value, "Mode", 1, [], IrPosition.generated("test"));
		var returned = b.call("nativeRoundtrip", [value], Enum(SymbolTable.intern("Mode"))),
			index = b.freshValue("v", I32);
		b.rowsIn(b.currentBlock()).unary(IrOpcode.EnumIndex, index, returned, IrPosition.generated("test"));
		b.returnValue(b.add(index, b.constInt(41)));
		p.functions = [b.finish("main", I32, Ordinary)];
		compiler.ir.passes.enums.IrEnumTagLowering.run(p);
		compiler.ir.passes.enums.IrEnumTagLowering.escapes(p);
		// Supply a deterministic boxed-ABI stub so the same wrapper executes on every target.
		p.natives = [for (native in p.natives) if (native.name != "nativeRoundtrip") native];
		var stub = new IrBuilder(),
			input = stub.argument("input", Enum(SymbolTable.intern("Mode")));
		stub.returnValue(input);
		p.functions.push(stub.finish("nativeRoundtrip", Enum(SymbolTable.intern("Mode")), Ordinary));
		return p;
	}

	static function reject(type:IrType, expected:String):Void {
		var p = program(), b = new IrBuilder();
		b.argument("bad", type);
		b.returnValue(b.constInt(42));
		p.functions.push(b.finish("bad", I32, Ordinary));
		var message = "";
		try
			IrVerifier.verify(p)
		catch (error:Dynamic)
			message = ValueText.of(error);
		if (!message.contains(expected))
			throw 'Expected $expected, got $message';
	}

	static function rejected(p:IrProgram, expected:String):Void {
		var message = "";
		try
			IrVerifier.verify(p)
		catch (error:Dynamic)
			message = ValueText.of(error);
		if (!message.contains(expected))
			throw 'Expected $expected, got $message';
	}

	static function main():Void {
		var expanded = program(),
			original = Needed.present(IrEnumTagStorage.adapterNames(expanded).get("Mode"), "original");
		if (original.box != IrEnumTagStorage.boxName("Mode") || original.unbox != IrEnumTagStorage.unboxName("Mode"))
			throw "Tag adapters are named by their enum";
		expanded.enums.push({name: "Earlier", cases: [{name: "Only", params: []}]});
		var additional = IrEnumTagStorage.request(expanded, "Earlier"),
			preserved = Needed.present(IrEnumTagStorage.adapterNames(expanded).get("Mode"), "preserved");
		if (preserved.box != original.box
			|| preserved.unbox != original.unbox || additional.box == original.box
			|| additional.unbox == original.unbox)
			throw "Adding an enum must preserve existing tag adapter linkage";
		IrEnumTagLowering.escapes(expanded);
		var afterEscape = Needed.present(IrEnumTagStorage.adapterNames(expanded).get("Mode"), "afterEscape");
		if (afterEscape.box != original.box || afterEscape.unbox != original.unbox)
			throw "Finishing later escapes changed existing tag adapter linkage";
		IrVerifier.verify(expanded);
		// The adapters' prefix is theirs: another function with an adapter's name is an internal error, not a renamed adapter.
		var occupied = program();
		occupied.enums.push({name: "Taken", cases: [{name: "Only", params: []}]});
		occupied.functions.push(occupied.functions[0].copyAs(IrEnumTagStorage.boxName("Taken"), Ordinary));
		var occupiedMessage = "";
		try
			IrEnumTagStorage.adapterNames(occupied)
		catch (error:Dynamic)
			occupiedMessage = ValueText.of(error);
		if (!occupiedMessage.contains("has the name of an enum tag adapter"))
			throw "A function with a tag adapter's name was accepted";
		var logical = new IrProgram("logical"),
			body = new IrBuilder(),
			nominal = body.freshValue("v", Enum(SymbolTable.intern("Mode")));
		logical.enums = [declaration()];
		body.rowsIn(body.currentBlock()).makeEnum(nominal, "Mode", 1, [], IrPosition.generated("test"));
		var roundtrip = body.safeCast(body.toDyn(nominal), Enum(SymbolTable.intern("Mode"))),
			logicalIndex = body.freshValue("v", I32);
		body.rowsIn(body.currentBlock()).unary(IrOpcode.EnumIndex, logicalIndex, roundtrip,
			IrPosition.generated("test"));
		body.returnValue(body.add(logicalIndex, body.constInt(41)));
		logical.functions = [body.finish("logical", I32, Ordinary)];
		compiler.ir.passes.enums.IrEnumTagLowering.run(logical);
		compiler.ir.passes.enums.IrEnumTagLowering.escapes(logical);
		IrVerifier.verify(logical);
		if (new compiler.ir.inspect.IrInterpreter(logical).run() != 42)
			throw "Logical tag lowering failed";
		if (IrVerifier.sameType(EnumTag(SymbolTable.intern("Mode")), I32)
			|| IrVerifier.sameType(EnumTag(SymbolTable.intern("Mode")), EnumTag(SymbolTable.intern("Other"))))
			throw "Tag identity erased";
		var encoded = compiler.ir.codec.IrTypeCodec.encode(Function([Array(EnumTag(SymbolTable.intern("Mode")))],
			EnumTag(SymbolTable.intern("Mode"))));
		if (!IrVerifier.sameType(compiler.ir.codec.IrTypeCodec.decode(encoded),
			Function([Array(EnumTag(SymbolTable.intern("Mode")))], EnumTag(SymbolTable.intern("Mode")))))
			throw "Tag codec lost identity";
		var nullCheck = program(), checkBody = new IrBuilder();
		checkBody.call(compiler.ir.IrReceiverCheck.NAME, [checkBody.constNull(EnumTag(SymbolTable.intern("Mode")))],
			Void);
		checkBody.returnValue(checkBody.constInt(42));
		nullCheck.functions.push(checkBody.finish("nullCheck", I32, Ordinary));
		IrVerifier.verify(nullCheck);
		var nullMessage = "";
		try
			new compiler.ir.inspect.IrInterpreter(nullCheck).run("nullCheck")
		catch (error:Dynamic)
			nullMessage = ValueText.of(error);
		if (!nullMessage.contains("Null access"))
			throw "Interpreter accepted a tag-zero receiver";
		var referenceCheck = program(), referenceBody = new IrBuilder();
		referenceCheck.objects.push({
			name: "Reference",
			isValue: false,
			base: null,
			interfaces: [],
			methods: [],
			fields: []
		});
		referenceBody.call(compiler.ir.IrReceiverCheck.NAME, [referenceBody.newObject("Reference")], Void);
		referenceBody.returnValue(referenceBody.constInt(42));
		referenceCheck.functions.push(referenceBody.finish("referenceCheck", I32, Ordinary));
		IrVerifier.verify(referenceCheck);
		if (new compiler.ir.inspect.IrInterpreter(referenceCheck).run("referenceCheck") != 42)
			throw "Interpreter reinterpreted a reference receiver as a numeric tag";
		reject(EnumTag(SymbolTable.intern("Missing")), "requires a payload-free enum");
		for (operation in 0...3) {
			var malformed = program(),
				access = new IrBuilder(),
				array = access.argument("array", Array(EnumTag(SymbolTable.intern("Mode")))),
				index = access.constInt(0);
			switch operation {
				case 0:
					access.rowsIn(access.currentBlock()).binary(IrOpcode.ArrayGet,
						access.freshValue("v", EnumTag(SymbolTable.intern("Mode"))),
						array, index, IrPosition.generated("test"));
				case 1:
					access.rowsIn(access.currentBlock()).store(IrOpcode.ArraySet, [
						array,
						index,
						access.constNull(EnumTag(SymbolTable.intern("Mode")))
					], 0, IrPosition.generated("test"));
				case 2:
					access.rowsIn(access.currentBlock()).unary(IrOpcode.IteratorNew,
						access.freshValue("v", Iterator(EnumTag(SymbolTable.intern("Mode")))), array,
						IrPosition.generated("test"));
			}
			access.returnValue(access.constInt(42));
			malformed.functions.push(access.finish("badLaneAccess", I32, Ordinary));
			var message = "";
			try
				IrVerifier.verifyValueArraysLowered(malformed)
			catch (error:Dynamic)
				message = ValueText.of(error);
			if (!message.contains("ordinary array operation on inline value lanes"))
				throw "Unlowered tag array operation was accepted";
		}
		reject(Nullable(EnumTag(SymbolTable.intern("Mode"))), "nullability must use tag zero");
		var badPayload = program();
		badPayload.enums[0].cases[0].params.push(I32);
		rejected(badPayload, "requires a payload-free enum");
		var escape = program(),
			escaped = new IrBuilder(),
			tag = escaped.argument("value", EnumTag(SymbolTable.intern("Mode")));
		escaped.returnValue(escaped.toDyn(tag));
		escape.functions.push(escaped.finish("badEscape", Dyn, Ordinary));
		rejected(escape, "requires a box adapter");
		var castProgram = program(),
			caster = new IrBuilder(),
			input = caster.argument("value", Dyn);
		caster.returnValue(caster.safeCast(input, EnumTag(SymbolTable.intern("Mode"))));
		castProgram.functions.push(caster.finish("badCast", EnumTag(SymbolTable.intern("Mode")), Ordinary));
		rejected(castProgram, "requires an unbox adapter");
		for (target in [HashLink, Wasm32, WasmGc])
			for (inlineEnabled in [false, true])
				for (variant in 0...3) {
					var arrays = variant == 1;
					var laneTarget:compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget = switch target {
						case HashLink: HashLink;
						case Wasm32: Wasm32;
						case WasmGc: WasmGc;
						case Wasm64 | HashLinkC: throw "Unsupported target";
					};
					var p = arrays ? arrayProgram(laneTarget) : variant == 2 ? nativeProgram() : program();
					p = compiler.ir.codec.CanonicalIrCodec.decode(compiler.ir.codec.CanonicalIrCodec.encode(p));
					compiler.ir.passes.IrInliner.run(p,
						target == HashLink
						? compiler.ir.pipeline.TargetProfile.hashLink : compiler.ir.pipeline.TargetProfile.wasm,
						new CompileOptions({inlining: inlineEnabled}));
					IrVerifier.verify(p);
					if (!arrays && new compiler.ir.inspect.IrInterpreter(p).run() != 42)
						throw "Interpreter tag roundtrip failed";
					var laneTarget:compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget = switch target {
						case HashLink: HashLink;
						case Wasm32: Wasm32;
						case WasmGc: WasmGc;
						case Wasm64 | HashLinkC: throw "Unsupported target";
					};
					var shape = new compiler.ir.passes.values.IrValueLaneLayout(compiler.ir.IrObjectTable.of([]),
						target == HashLink ? 64 : 32,
						laneTarget).shape(EnumTag(SymbolTable.intern("Mode")));
					if (shape.scalarStrideBits != 32 || shape.references != 0 || shape.slots.length != 1
						|| shape.slots[0].isReference)
						throw "Tag is not a four-byte scalar lane";
					var root = Environment.variable("TMPDIR");
					if (root == null)
						root = "/tmp";
					var path = root + '/enum-tag-$target-$inlineEnabled-' + SystemRandom.next(0x7fffffff)
						+ (target == HashLink ? ".hl" : ".wasm");
					try {
						if (target == HashLink) {
							var entry = new IrBuilder();
							entry.call("exit", [entry.call("main", [], I32)], Void);
							entry.returnValue(entry.constVoid());
							p.functions.push(entry.finish("entry", Void, Ordinary));
							p.entryPoint = "entry";
							p.natives.push({
								name: "exit",
								library: "std",
								symbol: "sys_exit",
								arguments: [I32],
								result: Void
							});
						}
						var bytes = target == HashLink ? new compiler.backend.hl.HlBackend().compile(p, {
							target: target,
							debugNames: true
						})
							.bytes : new compiler.backend.wasm.WasmBackend().compile(p, {
								target: target,
								debugNames: true,
								wasmGcAllocationCount: target == WasmGc,
								wasmMemoryStats: target == Wasm32
							}).bytes;
						HostFiles.writeBytes(path, bytes);
						var vm = TestHashLink.directory(),
							command = target == HashLink ? (vm == null ? TestHashLink.vm() : vm + "/hl") : "node";
						var script =
							'const fs=require("fs");const e=new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(process.argv[1]))).exports;if(e.main()!==42)throw Error("tag roundtrip failed");';
						if (!arrays)
							script +=
								'const count=e.__allocation_count||e["haxeon.memory.allocation_count"];const before=count();for(let i=0;i<1024;i++)if(e.main()!==42)throw Error("tag roundtrip changed");if(count()!==before)throw Error("tag or cached escape allocated");';
						var child = new TestProcess(command, target == HashLink ? [path] : ["-e", script, path]);
						var output = child.stdout.text(),
							error = child.stderr.text(),
							code = child.exitCode();
						child.close();
						if (code != (target == HashLink ? 42 : 0))
							throw '$target tag storage failed: $code $output $error';
					} catch (error:Dynamic) {
						if (HostFiles.exists(path))
							HostFiles.deleteFile(path);
						throw error;
					}
					HostFiles.deleteFile(path);
					println('PASS: $target inline=$inlineEnabled variant=$variant nominal tags, scalar lanes and boxed roundtrip');
				}
	}
}
