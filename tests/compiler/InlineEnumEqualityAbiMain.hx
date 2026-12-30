import compiler.CompileOptions;
import compiler.core.DynamicJson;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPosition;
import compiler.ir.IrSymbol;
import compiler.ir.passes.enums.IrInlineEnumCaseAccess;
import compiler.ir.passes.enums.IrInlineEnumLayout;
import compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.typing.enums.EnumEqualityGenerator;
import platform.HostFiles;
import runtime.SystemRandom;
import std.process.Environment;

/** Generated equality participates in the ordinary value ABI, including genuine escape round trips. */
class InlineEnumEqualityAbiMain {
	static final scalarScratch = new compiler.ir.IrPassScratch();

	static function get(builder:IrBuilder, name:String, type:IrType):IrValue {
		var value = builder.freshValue("v", type);
		builder.rowsIn(builder.currentBlock()).plain(IrOpcode.GlobalGet, value, IrSymbol.of(name).id,
			IrPosition.generated("test"));
		return value;
	}
	static function set(builder:IrBuilder, name:String, value:IrValue):Void builder.rowsIn(builder.currentBlock())
		.store(IrOpcode.GlobalSet, [value], IrSymbol.of(name).id, IrPosition.generated("test"));

	static function main():Void {
		for (target in ([HashLink, Wasm32, WasmGc]:Array<IrValueLaneTarget>))
			for (inlineEnabled in [false, true]) check(target, inlineEnabled);
		println("PASS: inline enum equality uses scalar/reference arguments; only genuine Dynamic boxes allocate");
	}

	static function check(target:IrValueLaneTarget, inlineEnabled:Bool):Void {
		var owner:IrObject = {
			name: "EqualityOwner",
			isValue: false,
			base: null,
			interfaces: [],
			methods: [],
			fields: [{name: "id", type: I32}]
		},
			declaration:IrEnum = {
				name: "EqualityValue",
				cases: [{name: "Empty", params: []}, {name: "Code", params: [I32, Obj(SymbolTable.intern(owner.name))]}]
			},
			planner = new IrInlineEnumLayout([declaration], [owner], target == HashLink ? 64 : 32, target),
			shape = Needed.present(planner.shape(declaration.name), "shape"),
			objects = [owner].concat(planner.generatedObjects()),
			table = IrObjectTable.of([for (object in objects) object.name => object]),
			access = new IrInlineEnumCaseAccess(shape, table),
			storage:IrType = Obj(SymbolTable.intern(shape.valueObject.name)),
			logical = compiler.types.Type.CompilerType.TInstance(compiler.types.Type.NominalKind.Enum,
				DeclarationId.of(declaration.name),
				[]),
			equality = EnumEqualityGenerator.equalsName(logical),
			reflective = EnumEqualityGenerator.reflectiveName(logical),
			tagName = IrInlineEnumCaseAccess.HELPER_PREFIX + "equality-tag",
			numberName = IrInlineEnumCaseAccess.HELPER_PREFIX + "equality-number",
			ownerName = IrInlineEnumCaseAccess.HELPER_PREFIX + "equality-owner";
		var program = new IrProgram("main");
		program.objects = objects;
		program.enums = [{
			name: declaration.name,
			cases: declaration.cases,
			isRecursive: false,
			inlineStorage: shape.valueObject.name
		}];
		program.staticFields = [for (name in ["first", "same", "different", "empty", "nil"]) {
			name: name, type: storage
		}];
		program.natives = compiler.ir.passes.enums.IrInlineEnumWordAccess.natives();
		for (field in ["tag", "number", "owner"]) {
			var b = new IrBuilder(), value = b.argument("value", storage), result = switch field {
				case "tag": b.fieldGet(value, "tag", I32);
				case "number": access.field(b, value, 1, 0);
				default: access.field(b, value, 1, 1);
			};
			b.returnValue(result);
			program.functions.push(b.finish(field == "tag" ? tagName : field == "number" ? numberName : ownerName,
				result.type, compiler.ir.IrFunction.IrFunctionKind.Provider(Obj(SymbolTable.intern(Needed.present(shape,
				"shape").valueObject.name)),
				compiler.core.Provides.ProviderOperations
				.detailed(compiler.core.Provides.ProviderOperation.InlineEnumHelper,
				field))));
		}
		for (name in [equality, reflective]) {
			var b = new IrBuilder(),
				a = b.argument("first", storage),
				z = b.argument("second", storage),
				left = b.call(tagName, [a], I32),
				right = b.call(tagName, [z], I32),
				same = b.createBlock(),
				different = b.createBlock(),
				payload = b.createBlock(),
				noPayload = b.createBlock(),
				owners = b.createBlock();
			b.branch(b.equal(left, right), same, different);
			b.select(different);
			b.returnValue(b.constBool(false));
			b.select(same);
			b.branch(b.equal(left, b.constInt(2)), payload, noPayload);
			b.select(noPayload);
			b.returnValue(b.constBool(true));
			b.select(payload);
			b.branch(b.equal(b.call(numberName, [a], I32), b.call(numberName, [z], I32)), owners, different);
			b.select(owners);
			b.returnValue(b.equal(b.call(ownerName, [a], Obj(SymbolTable.intern(owner.name))),
				b.call(ownerName, [z], Obj(SymbolTable.intern(owner.name)))));
			program.functions.push(b.finish(name, Bool, Provider(Enum(SymbolTable.intern(declaration.name)),
				name == equality
				? compiler.core.Provides.ProviderOperation.Equals
				: compiler.core.Provides.ProviderOperation.ReflectEquals)));
		}
		var prepare = new IrBuilder(), reference = prepare.newObject(owner.name);
		prepare.fieldSet(reference, "id", prepare.constInt(2));
		set(prepare, "first", access.construct(prepare, 1, [prepare.constInt(40), reference]));
		set(prepare, "same", access.construct(prepare, 1, [prepare.constInt(40), reference]));
		set(prepare, "different", access.construct(prepare, 1, [prepare.constInt(41), reference]));
		set(prepare, "empty", access.construct(prepare, 0, []));
		set(prepare, "nil", access.nullValue(prepare));
		prepare.returnValue(prepare.constVoid());
		program.functions.push(prepare.finish("prepare", Void, Ordinary, null, false, Expose));
		for (dynamicEscape in [false, true]) {
			var b = new IrBuilder(),
				count = b.argument("count", I32),
				initial = b.currentBlock().id,
				header = b.createBlock(),
				body = b.createBlock(),
				done = b.createBlock(),
				failure = b.createBlock(),
				iterations:Array<IrPhiInput> = [{block: initial, value: b.constInt(0)}],
				sums:Array<IrPhiInput> = [{
					block: initial,
					value: b.constInt(0)
				}];
			b.jump(header);
			b.select(header);
			var index = b.phi(I32, iterations), total = b.phi(I32, sums);
			b.branch(b.less(index, count), body, done);
			b.select(body);
			var first = get(b, "first", storage), same = get(b, "same", storage);
			if (dynamicEscape) {
				first = b.call(compiler.ir.passes.enums.IrInlineEnumEscapes.unboxName(declaration.name),
					[b.call(compiler.ir.passes.enums.IrInlineEnumEscapes.boxName(declaration.name), [first], Dyn)],
					storage);
				same = b.call(compiler.ir.passes.enums.IrInlineEnumEscapes.unboxName(declaration.name),
					[b.call(compiler.ir.passes.enums.IrInlineEnumEscapes.boxName(declaration.name), [same], Dyn)],
					storage);
			}
			var ownerAlive = b.createBlock();
			b.branch(b.equal(b.fieldGet(b.call(ownerName, [first], Obj(SymbolTable.intern(owner.name))), "id", I32),
				b.constInt(2)),
				ownerAlive, failure);
			b.select(ownerAlive);
			for (name in [equality, reflective]) {
				var matched = b.createBlock(),
					rejected = b.createBlock(),
					nulls = b.createBlock(),
					empty = b.createBlock(),
					next = b.createBlock();
				b.branch(b.call(name, [first, same], Bool), matched, failure);
				b.select(matched);
				b.branch(b.call(name, [first, get(b, "different", storage)], Bool), failure, rejected);
				b.select(rejected);
				b.branch(b.call(name, [get(b, "nil", storage), get(b, "nil", storage)], Bool), nulls, failure);
				b.select(nulls);
				b.branch(b.call(name, [get(b, "empty", storage), get(b, "empty", storage)], Bool), empty, failure);
				b.select(empty);
				b.branch(b.call(name, [get(b, "nil", storage), get(b, "empty", storage)], Bool), failure, next);
				b.select(next);
			}
			iterations.push({block: b.currentBlock().id, value: b.add(index, b.constInt(1))});
			sums.push({block: b.currentBlock().id, value: b.add(total, b.constInt(42))});
			b.jump(header);
			b.select(done);
			b.returnValue(total);
			b.select(failure);
			b.returnValue(b.constInt(-1));
			program.functions.push(b.finish(dynamicEscape ? "dynamicCensus" : "typedCensus", I32, Ordinary, null, false,
				Expose));
		}
		var main = new IrBuilder();
		main.returnValue(main.constInt(42));
		program.functions.push(main.finish("main", I32, Ordinary));
		program.functions =
			program.functions.concat(compiler.ir.passes.enums.IrInlineEnumEscapes.functions(program.enums, table,
			planner));
		compiler.ir.IrVerifier.verify(program);
		compiler.ir.passes.values.IrValuePhiScalarization.rewrite(program);
		compiler.ir.passes.scalars.IrScalarArguments.rewrite(program, target != HashLink);
		program.functions =
			[for (fn in program.functions) compiler.ir.passes.scalars.IrScalarReplacement.rewriteBody(fn,
			table, scalarScratch, false,
			target == HashLink)];
		compiler.ir.passes.IrInliner.run(program,
			target == HashLink ? compiler.ir.pipeline.TargetProfile.hashLink : compiler.ir.pipeline.TargetProfile.wasm,
			new CompileOptions({inlining: inlineEnabled}));
		compiler.ir.IrVerifier.verify(program);
		run(program, target, inlineEnabled);
	}

	static function run(program:IrProgram, target:IrValueLaneTarget, inlineEnabled:Bool):Void {
		var root = Environment.variable("TMPDIR");
		if (root == null || root == "") root = "/tmp";
		var stem = root + "/inline-enum-equality-" + SystemRandom.next(0x7fffffff),
			module = stem + (target == HashLink ? ".hl" : ".wasm"),
			captures:Array<{path:String, count:Int, dynamicEscape:Bool}> = [];
		if (target == HashLink) {
			var entry = new IrBuilder(), failure = entry.createBlock(), success = entry.createBlock();
			entry.call("prepare", [], Void);
			program.natives = program.natives.concat([
				{name: "major", library: "std", symbol: "gc_major", arguments: [], result: Void},
				{name: "censusStart", library: "std", symbol: "gc_census_start", arguments: [I32], result: Void},
				{name: "censusStop", library: "std", symbol: "gc_census_stop", arguments: [], result: Void},
				{name: "censusReset", library: "std", symbol: "gc_census_reset", arguments: [], result: Void},
				{
					name: "censusDump",
					library: "haxeon_runtime",
					symbol: "__gc_census_dump",
					arguments: [Bytes],
					result: Void
				},
				{name: "exit", library: "std", symbol: "sys_exit", arguments: [I32], result: Void}
			]);
			entry.call("major", [], Void);
			for (_ in 0...256) {
				var garbage = entry.newObject("EqualityOwner");
				entry.fieldSet(garbage, "id", entry.constInt(99));
			}
			entry.call("major", [], Void);
			for (dynamicEscape in [false, true]) for (count in [8, 1024]) {
				var path = stem + "-" + dynamicEscape + "-" + count + ".json";
				captures.push({path: path, count: count, dynamicEscape: dynamicEscape});
				entry.call("censusReset", [], Void);
				entry.call("censusStart", [entry.constInt(0)], Void);
				var result = entry.call(dynamicEscape ? "dynamicCensus" : "typedCensus", [entry.constInt(count)], I32);
				entry.call("censusStop", [], Void);
				entry.call("censusDump", [entry.constString(path)], Void);
				var next = entry.createBlock();
				entry.branch(entry.equal(result, entry.constInt(42 * count)), next, failure);
				entry.select(next);
			}
			entry.jump(success);
			entry.select(success);
			entry.call("exit", [entry.constInt(42)], Void);
			entry.returnValue(entry.constVoid());
			entry.select(failure);
			entry.call("exit", [entry.constInt(1)], Void);
			entry.returnValue(entry.constVoid());
			program.functions.push(entry.finish("entry", Void, Ordinary));
			program.entryPoint = "entry";
		}
		var backendTarget:compiler.backend.BackendTarget = target == HashLink ? HashLink : target == Wasm32
			? Wasm32 : WasmGc,
			bytes = target == HashLink ? new compiler.backend.hl.HlBackend().compile(program, {
				target: backendTarget,
				debugNames: true
			}).bytes
				: new compiler.backend.wasm.WasmBackend().compile(program, {
					target: backendTarget,
					debugNames: true,
					wasmGcAllocationCount: target == WasmGc,
					wasmMemoryStats: target == Wasm32,
					wasmGcStress: target == Wasm32
				}).bytes;
		HostFiles.writeBytes(module, bytes);
		try {
			var js =
				'const e=new WebAssembly.Instance(new WebAssembly.Module(require("fs").readFileSync(process.argv[1]))).exports; e.prepare(); '
				+ 'const c=e.__allocation_count||e["haxeon.memory.allocation_count"]; for(const n of [8,1024]) for(const dynamic of [false,true]) {'
				+ 'const before=c(),result=e[dynamic?"dynamicCensus":"typedCensus"](n),count=c()-before; '
				+ 'if(result!==42*n||count!==(dynamic?2*n:0))throw Error(JSON.stringify({n,dynamic,result,count})); }';
			var process = new TestProcess(target == HashLink ? Environment.variable("HAXEON_SDK") + "/bin/hl" : "node",
				target == HashLink ? [module] : [
					"-e",
					js,
					module
				]),
				error = process.stderr.text(),
				output = process.stdout.text(),
				status = process.exitCode();
			process.close();
			if (status != (target == HashLink ? 42 : 0))
				throw '$target inline=$inlineEnabled equality ABI failed ($status): $error $output';
			for (capture in captures) {
				var census:Dynamic = DynamicJson.parse(HostFiles.readText(capture.path));
				if (census.allocations != (capture.dynamicEscape ? 2 * capture.count : 0))
					throw 'Unexpected $target equality allocations: ${census.allocations}, dynamic=${capture.dynamicEscape}, count=${capture.count}';
			}
			println('PASS: $target inline=$inlineEnabled equality typed=0 boxes, Dynamic=2 boxes/call at 8/1024 calls');
		} catch (error:Dynamic) {
			for (capture in captures) if (HostFiles.exists(capture.path)) HostFiles.deleteFile(capture.path);
			if (HostFiles.exists(module)) HostFiles.deleteFile(module);
			throw error;
		}
		for (capture in captures) HostFiles.deleteFile(capture.path);
		HostFiles.deleteFile(module);
	}
}
