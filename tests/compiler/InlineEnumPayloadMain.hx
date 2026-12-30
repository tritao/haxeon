import compiler.CompileOptions;
import compiler.core.DynamicJson;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.passes.enums.IrInlineEnumCaseAccess;
import compiler.ir.passes.enums.IrInlineEnumLayout;
import compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget;
import platform.HostFiles;
import runtime.SystemRandom;
import runtime.ValueText;
import std.process.Environment;

class InlineEnumPayloadMain {
	static final scalarScratch = new compiler.ir.IrPassScratch();

	static function tempRoot():String {
		var root = Environment.variable("TMPDIR");
		return root == null ? "/tmp" : root;
	}

	static final uniqueStem = "InlineEnumPayloadMain-" + SystemRandom.next(0x7fffffff) + "-";

	static function main() {
		for (inlineEnabled in [false, true])
			for (target in [HashLink, Wasm32, WasmGc])
				check(target, inlineEnabled);
		println("PASS: direct inline enum case construction/projection on all targets, with and without inlining");
	}

	static function check(target:IrValueLaneTarget, inlineEnabled:Bool) {
		var source:IrObject = {
			name: "Source",
			isValue: false,
			base: null,
			interfaces: [],
			methods: [],
			fields: []
		};
		var small:IrObject = {
			name: "Small",
			isValue: true,
			base: null,
			interfaces: [],
			methods: [],
			fields: [
				{name: "tiny", type: I8},
				{name: "owner", type: Obj(SymbolTable.intern("Source"))}
			]
		};
		var declarations:Array<IrEnum> = [
			{
				name: "Mixed",
				cases: [
					{name: "Empty", params: []},
					{
						name: "Payload",
						params: [
							I32,
							Obj(SymbolTable.intern("Small")),
							Nullable(I32),
							Nullable(Obj(SymbolTable.intern("Small"))),
							F32
						]
					},
					{name: "Wide", params: [F64, RawPtr, TypeRef, Abstract(SymbolTable.intern("native_callback"))]}
				]
			},
			{name: "Outer", cases: [{name: "Wrapped", params: [Enum(SymbolTable.intern("Mixed"))]}]}
		];
		var planner = new IrInlineEnumLayout(declarations, [source, small], target == HashLink ? 64 : 32, target);
		var mixed = planner.shape("Mixed"), outer = planner.shape("Outer");
		if (mixed == null || outer == null)
			throw "Expected inline shape";
		var objects = [source, small].concat(planner.generatedObjects()),
			table = IrObjectTable.of([for (o in objects) o.name => o]);
		var access = new IrInlineEnumCaseAccess(mixed, table),
			outside = new IrInlineEnumCaseAccess(outer, table);
		var b = new IrBuilder(),
			owner = b.newObject("Source"),
			record = b.valueInit("Small");
		b.fieldSet(record, "tiny", b.constInt(-2));
		b.fieldSet(record, "owner", owner);
		var f32 = b.constFloat(-0.125, F32),
			raw = b.call(compiler.ir.passes.scalars.IrScalarWordBits.UNPACK, [b.constInt(0x12345678, I64)], RawPtr),
			type = b.typeValue(Obj(SymbolTable.intern("Source"))),
			callback = b.constNull(Abstract(SymbolTable.intern("native_callback")));
		var optional = b.toDyn(b.constInt(-7), Nullable(I32)),
			none = b.constNull(Nullable(Obj(SymbolTable.intern("Small"))));
		var value = access.construct(b, 1, [b.constInt(1234), record, optional, none, f32]);
		var relayed = b.call(compiler.ir.passes.enums.IrInlineEnumCaseAccess.HELPER_PREFIX + "forward", [value],
			Obj(SymbolTable.intern(mixed.valueObject.name)));
		var wrapped = outside.construct(b, 0, [relayed]),
			restored = outside.field(b, wrapped, 0, 0);
		var restoredRecord = access.field(b, restored, 1, 1),
			restoredOptional = access.field(b, restored, 1, 2),
			restoredNone = access.field(b, restored, 1, 3);
		var empty = access.construct(b, 0, []), nil = access.nullValue(b);
		var checks = [
			b.equal(access.field(b, restored, 1, 0), b.constInt(1234)),
			b.equal(b.fieldGet(restoredRecord, "tiny", I32), b.constInt(-2)),
			b.equal(b.fieldGet(restoredRecord, "owner", Obj(SymbolTable.intern("Source"))), owner),
			b.equal(b.safeCast(restoredOptional, I32), b.constInt(-7)),
			b.equal(restoredNone, b.constNull(Nullable(Obj(SymbolTable.intern("Small"))))),
			b.equal(b.fieldGet(empty, "tag", I32), b.constInt(1)),
			b.equal(b.fieldGet(nil, "tag", I32), b.constInt(0))
		];
		checks.push(b.equal(b.call("__f32_to_i32_bits", [access.field(b, restored, 1, 4)], I32),
			b.call("__f32_to_i32_bits", [f32], I32)));
		var someRecord = b.toDyn(record, Nullable(Obj(SymbolTable.intern("Small"))));
		var other = access.construct(b, 1, [b.constInt(4321), record, b.constNull(Nullable(I32)), someRecord, f32]);
		var otherRecord = b.safeCast(access.field(b, other, 1, 3), Obj(SymbolTable.intern("Small")));
		checks.push(b.equal(b.fieldGet(otherRecord, "tiny", I32), b.constInt(-2)));
		checks.push(b.equal(b.fieldGet(otherRecord, "owner", Obj(SymbolTable.intern("Source"))), owner));
		checks.push(b.equal(access.field(b, other, 1, 2), b.constNull(Nullable(I32))));
		for (number in [-12.5, -0.0, Math.NaN]) {
			var floating = b.constFloat(number),
				wide = b.call(compiler.ir.passes.enums.IrInlineEnumCaseAccess.HELPER_PREFIX + "forward",
					[access.construct(b, 2, [
						floating,
						raw,
						type,
						callback
					])],
					Obj(SymbolTable.intern(mixed.valueObject.name)));
			checks.push(b.equal(b.call(compiler.ir.passes.scalars.IrScalarWordBits.PACK, [access.field(b, wide, 2, 1)],
				I64),
				b.call(compiler.ir.passes.scalars.IrScalarWordBits.PACK, [raw], I64)));
			checks.push(b.equal(b.call(compiler.ir.passes.scalars.IrScalarWordBits.PACK, [access.field(b, wide, 2, 2)],
				I64),
				b.call(compiler.ir.passes.scalars.IrScalarWordBits.PACK, [type], I64)));
			checks.push(b.equal(access.field(b, wide, 2, 3), callback));
			checks.push(b.equal(b.call("__f64_to_i64_bits", [access.field(b, wide, 2, 0)], I64),
				b.call("__f64_to_i64_bits", [floating], I64)));
			for (index in 0...mixed.references)
				checks.push(b.equal(compiler.ir.passes.enums.IrInlineEnumCaseAccess.IrInlineEnumReferenceAccess.read(b,
					wide, index,
					Obj(SymbolTable.intern("Source"))),
					b.constNull(Obj(SymbolTable.intern("Source")))));
		}
		var bad = b.createBlock();
		for (check in checks) {
			var next = b.createBlock();
			b.branch(check, next, bad);
			b.select(next);
		}
		b.returnValue(b.constInt(42));
		b.select(bad);
		b.returnValue(b.constInt(1));
		var p = new IrProgram("main");
		p.objects = objects;
		p.functions = [b.finish("main", I32, Ordinary)];
		p.natives = compiler.ir.passes.enums.IrInlineEnumWordAccess.natives();
		var relay = new IrBuilder(),
			input = relay.argument("value", Obj(SymbolTable.intern(mixed.valueObject.name))),
			output = relay.valueInit(mixed.valueObject.name);
		for (field in mixed.valueObject.fields)
			relay.fieldSet(output, field.name, relay.fieldGet(input, field.name, field.type));
		relay.returnValue(output);
		p.functions.push(relay.finish(compiler.ir.passes.enums.IrInlineEnumCaseAccess.HELPER_PREFIX + "relay",
			Obj(SymbolTable.intern(mixed.valueObject.name)), Provider(Obj(SymbolTable.intern(mixed.valueObject.name)),
			compiler.core.Provides.ProviderOperations
			.detailed(compiler.core.Provides.ProviderOperation.InlineEnumHelper,
			"relay"))));
		var forward = new IrBuilder(),
			input = forward.argument("value", Obj(SymbolTable.intern(mixed.valueObject.name)));
		forward.returnValue(forward.call(compiler.ir.passes.enums.IrInlineEnumCaseAccess.HELPER_PREFIX + "relay",
			[input],
			Obj(SymbolTable.intern(mixed.valueObject.name))));
		p.functions.push(forward.finish(compiler.ir.passes.enums.IrInlineEnumCaseAccess.HELPER_PREFIX + "forward",
			Obj(SymbolTable.intern(mixed.valueObject.name)), Provider(Obj(SymbolTable.intern(mixed.valueObject.name)),
			compiler.core.Provides.ProviderOperations
			.detailed(compiler.core.Provides.ProviderOperation.InlineEnumHelper,
			"forward"))));
		compiler.ir.IrVerifier.verify(p);
		// Raw host pointers are intentionally not interpreted in target-independent IR.
		p.functions = new compiler.ir.passes.nullability.IrOptionalScalarFlow(compiler.ir.IrProgramIndex.of(p))
			.rewrite(p.functions);
		compiler.ir.passes.values.IrValueConstructors.rewrite(p);
		compiler.ir.passes.values.IrValuePhiScalarization.rewrite(p);
		compiler.ir.passes.scalars.IrScalarArguments.rewrite(p, target != HashLink);
		var table = IrObjectTable.of([for (o in p.objects) o.name => o]);
		p.functions = [
			for (fn in p.functions)
				compiler.ir.passes.scalars.IrScalarReplacement.rewriteBody(fn, table, scalarScratch, false,
				target == HashLink)
		];
		compiler.ir.passes.nullability.IrNullableScalarFlow.rewrite(p);
		compiler.ir.passes.IrInliner.run(p,
			compiler.ir.pipeline.TargetProfile.wasm,
			new CompileOptions({inlining: inlineEnabled}));
		compiler.ir.IrVerifier.verify(p);
		var entry = new IrBuilder(),
			censusPaths:Array<{path:String, count:Int}> = [];
		var result = entry.call("main", [], I32);
		if (target == HashLink) {
			p.natives.push({
				name: "censusStart",
				library: "std",
				symbol: "gc_census_start",
				arguments: [I32],
				result: Void
			});
			p.natives.push({
				name: "censusStop",
				library: "std",
				symbol: "gc_census_stop",
				arguments: [],
				result: Void
			});
			p.natives.push({
				name: "censusReset",
				library: "std",
				symbol: "gc_census_reset",
				arguments: [],
				result: Void
			});
			p.natives.push({
				name: "censusDump",
				library: "haxeon_runtime",
				symbol: "__gc_census_dump",
				arguments: [Bytes],
				result: Void
			});
			for (count in [8, 1024]) {
				var path = tempRoot() + "/" + uniqueStem + "complete-case-probe-" + inlineEnabled + "-" + count
					+ ".json";
				censusPaths.push({path: path, count: count});
				entry.call("censusReset", [], Void);
				entry.call("censusStart", [entry.constInt(0)], Void);
				for (_ in 0...count)
					entry.call("main", [], I32);
				entry.call("censusStop", [], Void);
				entry.call("censusDump", [entry.constString(path)], Void);
			}
		}
		entry.call("__exit", [result], Void);
		entry.returnValue(entry.constVoid());
		p.functions.push(entry.finish("entry", Void, Ordinary));
		p.natives.push({
			name: "__exit",
			library: "std",
			symbol: "sys_exit",
			arguments: [I32],
			result: Void
		});
		p.entryPoint = target == HashLink ? "entry" : "main";
		var backendTarget:compiler.backend.BackendTarget = target == HashLink ? HashLink : target == Wasm32
			? Wasm32 : WasmGc;
		var bytes = target == HashLink ? new compiler.backend.hl.HlBackend().compile(p, {
			target: backendTarget,
			debugNames: true
		})
			.bytes : new compiler.backend.wasm.WasmBackend().compile(p, {
				target: backendTarget,
				debugNames: true,
				wasmGcAllocationCount: target == WasmGc,
				wasmMemoryStats: target == Wasm32
			}).bytes;
		var path = tempRoot()
			+ "/"
			+ uniqueStem
			+ "complete-case-payload-probe-"
			+ ValueText.of(target)
			+ (target == HashLink ? ".hl" : ".wasm");
		HostFiles.writeBytes(path, bytes);
		var js =
			'const fs=require("fs"),e=new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(process.argv[1]))).exports;const count=e.__allocation_count||e["haxeon.memory.allocation_count"];for(const n of [8,1024]){const before=count();for(let i=0;i<n;i++)if(e.main()!==42)throw Error("case result");const allocated=count()-before;if(allocated!==n)throw Error("extra enum payload boxes: "+allocated+" / "+n);}';
		var child = new TestProcess(target == HashLink ? TestHashLink.vm() : "node", target == HashLink ? [path] : [
			"-e",
			js,
			path
		]);
		var output = child.stdout.text(),
			error = child.stderr.text(),
			code = child.exitCode();
		child.close();
		HostFiles.deleteFile(path);
		if (code != (target == HashLink ? 42 : 0))
			throw ValueText.of(target) + " inline=" + inlineEnabled + ": " + code + " " + output + " " + error;
		for (capture in censusPaths) {
			var census:Dynamic = DynamicJson.parse(HostFiles.readText(capture.path));
			HostFiles.deleteFile(capture.path);
			var unexpected:Array<String> = [];
			for (item in (census.types:Array<Dynamic>))
				if (item.type != "Source")
					unexpected.push(ValueText.of(item.type) + "=" + item.count);
			if (census.allocations != capture.count || unexpected.length != 0)
				throw "HashLink case boxes: " + census.allocations + " / " + capture.count + " " + unexpected.join(",");
			println("HashLink inline="
				+ inlineEnabled
				+ " exact census: "
				+ census.allocations
				+ " Source objects / "
				+ capture.count
				+ " calls");
		}
		println(ValueText.of(target) + " inline=" + inlineEnabled + " direct cases passed");
	}
}
