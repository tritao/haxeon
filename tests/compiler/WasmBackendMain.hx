import compiler.Compiler;
import compiler.Frontend;
import compiler.abi.PatchPlanner.PatchDecision;
import compiler.backend.BackendTarget;
import compiler.backend.BackendTargets;
import compiler.backend.hl.HlBackend;
import compiler.backend.hl.HlCode;
import compiler.backend.hl.HlCode.HlTypeDef;
import compiler.backend.hl.lower.HlLower;
import compiler.backend.wasm.WasmBackend;
import compiler.backend.wasm.WasmEncoder;
import compiler.backend.wasm.WasmLayout;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmModuleSupport;
import compiler.backend.wasm.WasmTarget;
import compiler.backend.wasm.WasmTarget.WasmReferenceModel;
import compiler.backend.wasm.WasmTypes.WasmCatchClause;
import compiler.backend.wasm.WasmTypes.WasmCompositeType;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmHeapType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmStorageType;
import compiler.backend.wasm.WasmTypes.WasmSubtype;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.WasmValidator;
import compiler.backend.wasm.gc.WasmGcTypePlan;
import compiler.backend.wasm.incremental.WasmPatch;
import compiler.backend.wasm.linear.WasmGcRoots;
import compiler.backend.wasm.lower.WasmFlattenValueFields;
import compiler.backend.wasm.lower.WasmScalarLocals;
import compiler.backend.wasm.lower.WasmStructurer;
import compiler.backend.wasm.runtime.WasmRuntimeAbi;
import compiler.backend.wasm.runtime.WasmScalarAbi;
import compiler.core.InternalError;
import compiler.core.StdlibNames;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrSymbol;
import compiler.ir.SourceProvenance;
import compiler.ir.analysis.IrReachability;
import compiler.ir.codec.CanonicalIrCodec;
import compiler.ir.inspect.IrInterpreter;
import compiler.ir.pipeline.TargetProfile;
import platform.HostFiles;

class WasmBackendMain {
	static final scalarScratch = new compiler.ir.IrPassScratch();

	/** Closure adapters grow with the signatures cast to, not with the pairs of a signature made and one cast to. */
	static function checkClosureAdapterCount():Void {
		var signatures = 12, source = new std.text.StringBuilder(), body = new std.text.StringBuilder();
		for (index in 0...signatures) {
			source.append('class C$index { public function new() {} } function f$index(value:C$index):C$index return value; ');
			body.append('var erased$index:Dynamic = f$index; var cast$index:C$index->C$index = cast erased$index; ');
			body.append('if (cast$index(new C$index()) == null) return 1; ');
		}
		source.append('function main():Int { ${body.toString()} return 42; }');
		for (target in [Wasm32, WasmGc]) {
			var bytes = new WasmBackend().compile(Frontend.compile(source.toString(),
				target == Wasm32 ? "wasm32" : "wasm-gc"), {
					target: target,
					debugNames: true,
					developmentMetadata: false
				}).bytes;
			var text = bytes.toHex(),
				prefix =
					std.bytes.Bytes.ofString(compiler.backend.wasm.WasmClosureAdapterSupport.ADAPTER_PREFIX).toHex();
			var adapters = text.split(prefix).length - 1;
			// The entry's own closures have a few signatures more.
			if (adapters < signatures || adapters > signatures * 2)
				throw 'Wasm $target made $adapters closure adapters for $signatures signatures';
		}
	}

	/** A cast to an interface that many structs implement grows with their number, not with its square. */
	static function checkInterfaceCastGrowth():Void {
		function size(structs:Int):Int {
			var source = new std.text.StringBuilder(), made = new std.text.StringBuilder();
			source.append("interface Shape { function area():Int; } ");
			for (index in 0...structs) {
				source.append('struct S$index implements Shape { public final a:Int; public final b:String; ');
				source.append('public function new(a:Int) { this.a = a; b = ""; } public function area():Int return a; } ');
				made.append('case $index: new S$index(1); ');
			}
			source.append('function make(index:Int):Dynamic return switch index { ${made.toString()} default: null; }; ');
			source.append("function main():Int { var shape:Shape = cast make(0); return shape.area() + 41; }");
			return new WasmBackend().compile(Frontend.compile(source.toString(), "wasm-gc"), {
				target: WasmGc,
				debugNames: false,
				developmentMetadata: false
			}).bytes.length;
		}
		var small = size(20), middle = size(50), large = size(80);
		if ((large - middle) * 2 > (middle - small) * 3)
			throw 'An interface cast grows faster than its structs: $small, $middle and $large bytes for 20, 50 and 80';
	}

	/** An operation on an array of unknown element type calls a function per element storage, not one with every storage's code. */
	static function checkArrayDispatchFunctions():Void {
		var compiler = new Compiler("stdlib");
		compiler.configure("array-dispatch", "array-dispatch", BackendTargets.defines("wasm-gc"));
		compiler.update("Main.hx", "function add(values:Dynamic, value:Dynamic):Void "
			+ "{ var array:Array<Dynamic> = values; array.push(value); } "
			+ "function main():Int { var a = [1], b = [1.5], c = ['x']; add(a, 2); add(b, 2.5); add(c, 'y'); "
			+ "return a.length + b.length + c.length + 36; }");
		var bytes = new WasmBackend().compile(compiler.compile("Main").ir, {
			target: WasmGc,
			debugNames: true,
			developmentMetadata: false
		}).bytes;
		if (bytes.toHex().split(std.bytes.Bytes.ofString("__haxeon_array_push_").toHex()).length < 4)
			throw "A dynamic array push must call a function for each element storage";
	}

	static function main():Void {
		var deadClosure = Frontend.compile("function deadSource(value:String):String return value; "
			+ "function dead():Int { var erased:Dynamic = deadSource; var casted:Bool->Bool = cast erased; return 0; } "
			+ "function main():Int return 42;",
			"wasm32");
		compiler.backend.wasm.linear.WasmLinearClosureAdapters.generate(deadClosure, new SymbolMap<Bool>(),
			deadClosure.entryPoint, []);
		// Only the dead cast's own adapters count (`deadSource` cast to Bool->Bool): a program has others, such as the one for
		// the `RuntimeError.raise` closure HashLink's entry installs.
		for (fn in deadClosure.functions)
			switch fn.kind {
				case ClosureCast(Function([Bool], Bool)), ClosureAdapter(Function([Bytes], Bytes), _),
					ClosureAdapter(_, Function([Bool], Bool)):
					throw 'unreachable closure casts must not generate adapters: ${fn.name}';
				default:
			}
		checkClosureAdapterCount();
		checkInterfaceCastGrowth();
		checkArrayDispatchFunctions();
		for (target in [Wasm32, WasmGc]) {
			var modeProgram = Frontend.compile("function main():Int return 42;",
				target == Wasm32 ? "wasm32" : "wasm-gc");
			var release = new WasmBackend().compile(modeProgram, {
				target: target,
				debugNames: true,
				developmentMetadata: false
			}).bytes;
			var development = new WasmBackend().compile(modeProgram, {target: target, debugNames: true}).bytes;
			for (name in ["haxeon.patch", "haxeon.patch.slots"]) {
				if (containsBytes(release, name) || !containsBytes(development, name))
					throw 'Wasm $target build mode did not select $name correctly';
			}
			if (target == Wasm32
				&& (containsBytes(release, "haxeon.gc.roots") || !containsBytes(development, "haxeon.gc.roots")))
				throw "Wasm32 build mode did not select development root metadata correctly";
		}
		WasmTypeIdPlanMain.run();
		verifyIcfAndWriteS64();
		ValueDynamicEqualityInterpreterMain.run();
		var allocationProgram = Frontend.compile("class Box { public var value:Int; "
			+ "public function new(value:Int) this.value = value; } function main():Int return new Box(42).value;",
			"wasm-gc"),
			allocationDisabled = new WasmBackend().compile(allocationProgram, {
				target: WasmGc,
				debugNames: true
			}),
			allocationEnabled = new WasmBackend().compile(allocationProgram, {
				target: WasmGc,
				debugNames: true,
				wasmGcAllocationCount: true
			});
		if (containsBytes(allocationDisabled.bytes, "__allocation_count"))
			throw "Wasm GC allocation counter must not be emitted by default";
		if (!containsBytes(allocationEnabled.bytes, "__allocation_count"))
			throw "Wasm GC allocation counter option did not emit its diagnostic export";
		var optionalProgram = Frontend.compile("struct V { public var x:Int; public var label:String; "
			+ "public function new(x:Int, label:String) { this.x = x; this.label = label; } } "
			+ "function change(v:Null<V>, callback:Void->Void):Null<V> { "
			+ "try { if (v != null) v.x++; callback(); } catch (_:Dynamic) {} return v; } "
			+ "function main():Int { var value:Null<V> = new V(41, 'managed'); "
			+ "var callback = function() {}; var result = change(value, callback); return result == null ? 0 : result.x; }");
		var optionalAbi = new WasmScalarAbi(optionalProgram),
			optionalAbiProgram = optionalAbi.rewrite(),
			optionalLowered = new WasmFlattenValueFields(optionalAbiProgram,
				name -> {
					var id = compiler.core.Symbol.SymbolTable.known(name);
					var signature = id.isNone() ? null : optionalAbi.signatures.get(id);
					return signature != null && signature.throwsReceiver;
				}).rewrite(),
					optionalPlan = new WasmGcTypePlan(optionalLowered, true, optionalAbi.signatures,
					optionalAbi.scalarClosures, optionalAbi.scalarVirtuals),
					optionalCloneFound = false;
		for (fn in optionalLowered.functions)
			if (fn.name.startsWith('$' + 'wasm:scalar-function:')
				&& fn.name.contains('$' + 'optional-scalar:' + Frontend.functionName('change'))) {
				optionalCloneFound = true;
				var locals = new WasmScalarLocals(fn.encodedBody(), optionalPlan.values.isValue,
					optionalPlan.physicalFields, optionalPlan.valueType,
					_ -> 0);
				for (row in IrRows.of(fn, IrOpcode.ValueInit)) {
					var out = fn.body.value(fn.body.output(row));
					if (compiler.ir.IrTypeTools.valueObjectName(out.type)
						.startsWith(compiler.ir.passes.nullability.IrOptionalScalarFlow.WRAPPER)
						&& locals.get(out) == null)
						throw "optional value place still allocates in the Wasm GC scalar clone";
				}
			}
		if (!optionalCloneFound)
			throw "missing Wasm GC scalar optional call";
		var equalityProgram =
			Frontend.compile("struct V implements Equatable { public var x:Int; public var label:String; "
			+ "public function new(x:Int, label:String) { this.x = x; this.label = label; } } "
			+ "function same(a:Null<V>, b:V):Bool return a == b; "
			+ "function main():Int { var a:Null<V> = new V(42, 'managed'); var b = new V(42, 'managed'); return same(a, b) ? 42 : 0; }");
		var equalityAbi = new WasmScalarAbi(equalityProgram),
			equalityRewritten = equalityAbi.rewrite(),
			equalityLowered = new WasmFlattenValueFields(equalityRewritten,
				name -> {
					var id = compiler.core.Symbol.SymbolTable.known(name);
					var signature = id.isNone() ? null : equalityAbi.signatures.get(id);
					return signature != null && signature.throwsReceiver;
				}).rewrite(),
					equalityPlan = new WasmGcTypePlan(equalityLowered, true, equalityAbi.signatures,
					equalityAbi.scalarClosures, equalityAbi.scalarVirtuals),
					equalityClone = false;
		for (fn in equalityLowered.functions)
			if (fn.name.startsWith('$' + 'wasm:scalar-function:')
				&& fn.name.contains('$' + 'optional-scalar:')
				&& fn.name.contains('$' + 'value' + '$' + 'equality:')) {
				equalityClone = true;
				var locals = new WasmScalarLocals(fn.encodedBody(), equalityPlan.values.isValue,
					equalityPlan.physicalFields, equalityPlan.valueType,
					_ -> 0);
				for (row in IrRows.of(fn, IrOpcode.ValueInit)) {
					var out = fn.body.value(fn.body.output(row)),
						name = compiler.ir.IrTypeTools.valueObjectName(out.type);
					if ((name == "V"
						|| name.startsWith(compiler.ir.passes.nullability.IrOptionalScalarFlow.WRAPPER))
						&& locals.get(out) == null)
						throw "nullable value equality still allocates on Wasm GC";
				}
			}
		if (!equalityClone)
			throw "missing scalar nullable value equality";
		var valueShapeProgram =
			Frontend.compile("@:nullSafety(Off) struct Leaf { public var x:Int; public var y:Int; } "
			+ "@:nullSafety(Off) struct Nested { public var leaf:Leaf; public var tag:Int; } "
			+ "@:nullSafety(Off) struct Standalone { public var value:Int; } "
			+ "@:nullSafety(Off) class Holder { public var value:Nested; public var other:Standalone; } function main():Int return 42;");
		var valueShape = new compiler.backend.wasm.WasmValueLayout(valueShapeProgram),
			leaves = valueShape.leaves(Obj(SymbolTable.intern("Nested")));
		if (leaves.length != 3
			|| leaves[0].path.join(".") != "leaf.x"
			|| leaves[1].path.join(".") != "leaf.y"
			|| leaves[2].path.join(".") != "tag"
			|| valueShape.isValue(Nullable(Obj(SymbolTable.intern("Nested")))))
			throw "Wasm GC value layout must flatten nested fields in order and keep optionals distinct";
		var valuePlan = new compiler.backend.wasm.gc.WasmGcTypePlan(valueShapeProgram),
			signature = valuePlan.scalarFunctionType([I32, Obj(SymbolTable.intern("Nested"))],
				Obj(SymbolTable.intern("Leaf")));
		if (signature.parameters.length != 4 || signature.results.length != 2)
			throw "Wasm GC value signatures must expand nested parameters and return every leaf";
		if (valuePlan.usesBytePayload("Standalone") || !valuePlan.usesBytePayload("Nested")
			|| !valuePlan.usesBytePayload("Leaf"))
			throw "Standalone flat values use GC fields; nested byte views retain their common payload";
		var copyProgram = Frontend.compile("@:nullSafety(Off) struct P { public var x:Int; public var y:Int; } "
			+ "@:nullSafety(Off) class H { public var p:P; } function work(h:H):Int { var q = h.p; q.x += 1; return q.x; } "
			+ "function read(h:H):Int return h.p.x; "
			+ "function main():Int return 42;"),
			copyAbi = new WasmScalarAbi(copyProgram),
			flatCopies = new WasmFlattenValueFields(copyAbi.rewrite()).rewrite();
		if (flatCopies == null)
			throw "A field-only value copy should have a flat Wasm GC layout";
		var copyLayout = new compiler.backend.wasm.WasmValueLayout(flatCopies),
			flatPlan = new WasmGcTypePlan(flatCopies, true),
			copyObjects = compiler.ir.IrObjectTable.of([for (object in flatCopies.objects)
				object.name => compiler.ir.Ir.IrObjectTools.withFields(object,
				copyLayout.fields(object.fields))]);
		if (flatPlan.usesBytePayload("P") || flatPlan.physicalFields("H").length != 2)
			throw "A holder must contain the scalar fields of its struct directly";
		var foundCopyWork = false;
		for (fn in flatCopies.functions)
			if (fn.name == Frontend.functionName("work")) {
				foundCopyWork = true;
				var lowered = compiler.ir.passes.scalars.IrScalarReplacement.rewriteBody(fn, copyObjects, scalarScratch,
					true);
				if (IrRows.has(lowered, IrOpcode.ValueInit))
					throw "Reading and copying an inline value must not allocate a temporary";
			}
		if (!foundCopyWork)
			throw "The inline value-copy fixture has no work function";
		// Large generated functions can have a dominator chain deeper than the host interpreter's call stack.
		var deep = new IrBuilder(), deepValue = deep.valueInit("P");
		deep.fieldSet(deepValue, "x", deep.constInt(42));
		for (_ in 0...1500) {
			var next = deep.createBlock();
			deep.jump(next);
			deep.select(next);
		}
		deep.returnValue(deep.fieldGet(deepValue, "x", I32));
		var deepFunction = deep.finish("deep-value-flow", I32, Ordinary),
			deepResult = compiler.ir.passes.scalars.IrScalarReplacement.rewriteBody(deepFunction, copyObjects,
				scalarScratch, true);
		for (opcode in [IrOpcode.NewObject, IrOpcode.ValueInit, IrOpcode.FieldGet, IrOpcode.FieldSet])
			if (IrRows.has(deepResult, opcode))
				throw "Deep value flow must be scalar-replaced";
		var fieldReads = 0, holderChecks = 0;
		for (fn in flatCopies.functions)
			if (fn.name == Frontend.functionName("read"))
				for (row in IrRows.of(fn, IrOpcode.FieldGet))
					if (fn.body.symbol(row).name == compiler.ir.IrReceiverCheck.CHECK_FIELD)
						holderChecks++;
					else
						fieldReads++;
		if (fieldReads != 1 || holderChecks != 1)
			throw "A nested scalar field read needs one field access and one holder check";
		var scalarPatchProgram = Frontend.compile("struct V { public var x:Int; } "
			+ "function keep(v:V):V return v; function main():Int return keep(new V(42)).x;", "wasm-gc"),
			scalarPatchBackend = new WasmBackend(),
			scalarPatchBase = scalarPatchBackend.compilePatchBase(scalarPatchProgram,
				{
					target: WasmGc,
					debugNames: true
				}),
			scalarPatch = scalarPatchBackend.compilePatch(scalarPatchBase.state, scalarPatchProgram,
				[Frontend.functionName("keep")], {
					target: WasmGc,
					debugNames: true
				}),
			scalarPatchEntries = WasmPatch.readManifest(scalarPatch.manifest);
		if (scalarPatchEntries.length != 1
			|| scalarPatchEntries[0].name != Frontend.functionName("keep")
			|| !scalarPatchEntries[0].signature.contains("Obj(V)"))
			throw "Wasm GC patch manifests must retain source-level value signatures";
		if (WasmTarget.forBackend(Wasm32).referenceModel != Linear32)
			throw "Wasm32 must use the linear32 reference model";
		var hl = new HlBackend().compile(Frontend.compile("function main():Int return 42;"), {
			target: HashLink,
			debugNames: true
		});
		if (hl.bytes.get(0) != 72 || hl.bytes.get(1) != 76 || hl.bytes.get(2) != 66)
			throw "The target-neutral backend seam must preserve the HashLink backend";
		var capabilityCode =
			HlLower.lower(Frontend.compile("interface Reader { function read():Int; } struct Point implements Hashable implements Diffable { public var x:Int; } "
			+ "class Record implements Diffable { public final x:Int; public function new() x = 0; } "
			+ "class ReaderImpl implements Reader { public function new() {} public function read():Int return 42; } "
			+ "function consume(reader:Reader):Int return reader.read(); function main():Int { var p = new Point(0); var r = new Record(); "
			+ "return p.x + r.x + consume(new ReaderImpl()); }"));
		var pointFields = hlObjectFields(capabilityCode, "Point"),
			recordFields = hlObjectFields(capabilityCode, "Record"),
			readerFields = hlObjectFields(capabilityCode, "ReaderImpl");
		// An interface adds no field to a class: a class type lists the interfaces it implements (docs/design/INTERFACE_VALUES.md).
		if (pointFields.length != 1 || recordFields.length != 1 || readerFields.length != 0)
			throw "Interfaces must not add HashLink fields to structs or classes";
		var recordInterfaces = hlObjectInterfaces(capabilityCode, "Record");
		if (recordInterfaces.join(",") != "std.Diffable")
			throw 'Value capabilities must be listed among a HashLink class type\'s interfaces for runtime type tests, not [${recordInterfaces.join(",")}]';
		var readerInterfaces = hlObjectInterfaces(capabilityCode, "ReaderImpl");
		if (readerInterfaces.join(",") != "Reader")
			throw 'An ordinary runtime interface must be listed among its class\'s HashLink type\'s interfaces, not [${readerInterfaces.join(",")}]';
		var layout =
			new WasmLayout(Frontend.compile("class Box { public var value:Int = 0; public function new() {} } function main():Int return 0;"));
		if (layout.object("Box").fields[0].offset != WasmLayout.HEADER_SIZE)
			throw "Wasm object fields must use the centralized layout";
		// What the program reaches from its entry, as a build keeps it: the standard library it loaded beside it is not the
		// program. A program with no check that can fail keeps neither runtime-failure hook (`RuntimeError.raise`, `install`)
		// nor what an exception's construction reaches, the thread natives among them; one with a null access keeps `raise`
		// (ADR 0033).
		var scalarProgram = Frontend.compile("function main():Int { var value = 40; return value + 2; }"),
			reached = compiler.ir.analysis.IrReachability.withGeneratedRuntimeRoots(scalarProgram, "Main.main");
		for (hook in [StdlibNames.RUNTIME_ERROR_RAISE, StdlibNames.RUNTIME_ERROR_INSTALL])
			if (reached.exists(SymbolTable.intern(hook)))
				throw 'A program with no check that can fail must not keep $hook';
		for (native in IrReachability.natives(scalarProgram, reached).keys())
			if (native.toLowerCase().contains("mutex"))
				throw 'A program with no check that can fail must not keep the native $native';
		scalarProgram.functions = [for (fn in scalarProgram.functions) if (reached.exists(fn.symbol.symbolId())) fn];
		var runtimeOps = WasmRuntimeAbi.operations(scalarProgram);
		if (runtimeOps.length != 0)
			throw "Scalar Wasm IR should not require runtime operations: " + runtimeOps;
		for (target in ["hl", "wasm32", "wasm-gc"]) {
			// From the entry the build makes: HashLink's installs the hook, the Wasm backends' leave it out.
			var scalar = Frontend.compile("function main():Int { var value = 40; return value + 2; }", target,
				target == "hl" ? null : TargetProfile.wasm),
				fromEntry = IrReachability.withGeneratedRuntimeRoots(scalar, scalar.entryPoint);
			if (fromEntry.exists(SymbolTable.intern(StdlibNames.RUNTIME_ERROR_INSTALL)) != (target == "hl"))
				throw '$target: only HashLink\'s entry installs ${StdlibNames.RUNTIME_ERROR_INSTALL}';
			var nullAccess = Frontend.compile("class Box { public var value:Int = 1; public function new() {} } "
				+ "function pick(n:Int):Null<Box> return n > 1 ? new Box() : null; "
				+ "function main():Int { final box:Box = cast pick(0); return box.value; }", target);
			if (!IrReachability.withGeneratedRuntimeRoots(nullAccess, "Main.main")
				.exists(SymbolTable.intern(StdlibNames.RUNTIME_ERROR_RAISE)))
				throw '$target: a program with a null access must keep ${StdlibNames.RUNTIME_ERROR_RAISE}';
		}
		var rawPointerBuilder = new IrBuilder();
		rawPointerBuilder.returnValue(rawPointerBuilder.cNativeCall("inspect_raw_pointer",
			[rawPointerBuilder.argument("address", RawPtr)], RawPtr));
		var rawPointerProgram = Frontend.compile("function main():Int return 42;", "wasm-gc");
		rawPointerProgram.entryPoint = "main";
		rawPointerProgram.mainFunction = "main";
		rawPointerProgram.functions = [
			rawPointerBuilder.finish("main", RawPtr, Ordinary)
		];
		rawPointerProgram.cNatives.push({
			name: "inspect_raw_pointer",
			library: "fixture",
			symbol: "inspect_raw_pointer",
			signature: "p>p",
			pointerOwnership: "",
			pointerRelease: null,
			pointerLength: null,
			pointerNullable: false,
			arguments: [RawPtr],
			argumentModes: [Value],
			result: RawPtr,
			blocking: true
		});
		HostFiles.writeBytes(SuiteOutput.path("wasm-gc-raw-pointer.wasm"),
			new WasmBackend().compile(rawPointerProgram, {
				target: WasmGc,
				debugNames: true
			}).bytes);
		var generatedNativeBuilder = new IrBuilder(),
			generatedNativeArgument = generatedNativeBuilder.toDyn(generatedNativeBuilder.constFloat(1.5));
		generatedNativeBuilder.call("__std_string", [generatedNativeArgument], Bytes);
		generatedNativeBuilder.returnValue(generatedNativeBuilder.constInt(0));
		var generatedNativeProgram = Frontend.compile("function main():Int return 42;");
		generatedNativeProgram.functions = [
			generatedNativeBuilder.finish("main", I32, Ordinary),
			floatTextFormat()
		];
		generatedNativeProgram.natives.push({
			name: "__std_string",
			library: "haxeon_runtime",
			symbol: "__std_string",
			arguments: [Dyn],
			result: Bytes,
			generatedFunctionDependencies: ["runtime.FloatText.format"]
		});
		var generatedNativeReachable = IrReachability.withGeneratedRuntimeRoots(generatedNativeProgram, "main");
		if (!generatedNativeReachable.exists(compiler.core.Symbol.SymbolTable.intern("runtime.FloatText.format")))
			throw "Wasm reachability must retain runtime helpers called by generated native wrappers";
		var intOnlyStringBuilder = new IrBuilder(),
			intOnlyArg = intOnlyStringBuilder.toDyn(intOnlyStringBuilder.constInt(1));
		intOnlyStringBuilder.call("__std_string", [intOnlyArg], Bytes);
		intOnlyStringBuilder.returnValue(intOnlyStringBuilder.constInt(0));
		var intOnlyProgram = Frontend.compile("function main():Int return 42;");
		intOnlyProgram.functions = [
			intOnlyStringBuilder.finish("main", I32, Ordinary),
			floatTextFormat()
		];
		intOnlyProgram.natives.push({
			name: "__std_string",
			library: "haxeon_runtime",
			symbol: "__std_string",
			arguments: [Dyn],
			result: Bytes,
			generatedFunctionDependencies: ["runtime.FloatText.format"]
		});
		if (IrReachability.withGeneratedRuntimeRoots(intOnlyProgram,
			"main").exists(compiler.core.Symbol.SymbolTable.intern("runtime.FloatText.format")))
			throw "Wasm reachability must omit runtime.FloatText.format when no Float can reach __std_string";
		var unusedRuntimeProgram = Frontend.compile("function main():Int return 42;");
		unusedRuntimeProgram.functions.push(floatTextFormat());
		if (IrReachability.withGeneratedRuntimeRoots(unusedRuntimeProgram,
			"main").exists(compiler.core.Symbol.SymbolTable.intern("runtime.FloatText.format")))
			throw "Wasm reachability must not root unused generated runtime helpers";
		var intrinsicCompiler = new Compiler("stdlib");
		intrinsicCompiler.update("Main.hx",
			"function main():Int { var text = \"value=\" + 42; return text.byteLength(); }");
		var intrinsicProgram = intrinsicCompiler.compile("Main").ir;
		var intrinsicNative:Null<compiler.ir.Ir.IrNative> = null;
		for (native in intrinsicProgram.natives)
			if (native.name == "__std_string")
				intrinsicNative = native;
		if (intrinsicNative == null
			|| intrinsicNative.generatedFunctionDependencies == null
			|| intrinsicNative.generatedFunctionDependencies.length != 5
			|| intrinsicNative.generatedFunctionDependencies[0] != "runtime.FloatText.format"
			|| intrinsicNative.generatedFunctionDependencies[1] != "runtime.ValueText.ofArray"
			|| intrinsicNative.generatedFunctionDependencies[2] != "runtime.WasmStrings.intToString"
			|| intrinsicNative.generatedFunctionDependencies[3] != "runtime.WasmStrings.int64ToString"
			|| intrinsicNative.generatedFunctionDependencies[4] != "runtime.WasmStrings.uint64ToString")
			throw "Core native metadata must describe functions generated by backend lowering";
		var intrinsicRoundTrip = CanonicalIrCodec.decode(CanonicalIrCodec.encode(intrinsicProgram));
		var roundTripNative:Null<compiler.ir.Ir.IrNative> = null;
		for (native in intrinsicRoundTrip.natives)
			if (native.name == "__std_string")
				roundTripNative = native;
		if (roundTripNative == null
			|| roundTripNative.generatedFunctionDependencies == null
			|| roundTripNative.generatedFunctionDependencies.length != 5
			|| roundTripNative.generatedFunctionDependencies[0] != "runtime.FloatText.format"
			|| roundTripNative.generatedFunctionDependencies[1] != "runtime.ValueText.ofArray"
			|| roundTripNative.generatedFunctionDependencies[2] != "runtime.WasmStrings.intToString"
			|| roundTripNative.generatedFunctionDependencies[3] != "runtime.WasmStrings.int64ToString"
			|| roundTripNative.generatedFunctionDependencies[4] != "runtime.WasmStrings.uint64ToString")
			throw "Canonical IR must preserve generated native lowering dependencies";
		var scalarMain = [
			for (fn in Frontend.compile("function main():Int return 42;").functions)
				if (fn.name == Frontend.functionName("main")) fn
		][0];
		if (WasmGcRoots.analyze(scalarMain).length != 0)
			throw "Scalar functions should not have managed GC roots";
		var boxingProgram =
			Frontend.compile("class Marker { public function new() {} } function main():Int { var marker = new Marker(); var boxed:Dynamic = 1; return boxed == 1 && marker != null ? 42 : 0; }");
		var boxingFunction:Null<IrFunction> = null;
		for (fn in boxingProgram.functions)
			if (fn.name == "Main.main")
				boxingFunction = fn;
		if (boxingFunction == null)
			throw "Primitive boxing fixture is missing its entry function";
		var markerValue:Null<Int> = null, boxingBody = boxingFunction.body;
		for (row in IrRows.of(boxingFunction, IrOpcode.NewObject))
			if (boxingBody.symbol(row).name == "Marker")
				markerValue = boxingBody.output(row);
		var rootsBoxingSafepoint = false;
		for (point in WasmGcRoots.analyze(boxingFunction))
			for (block in 0...boxingBody.blockCount())
				if (boxingBody.blockId(block) == point.block) {
					var rows = IrRows.instructions(boxingFunction, block);
					if (point.instruction < rows.length) {
						var row = rows[point.instruction];
						if (boxingBody.opcode(row) == IrOpcode.ToDyn
							&& boxingBody.valueType(boxingBody.operand(row, 0)) == I32
							&& markerValue != null
							&& point.liveReferences.indexOf(markerValue) >= 0)
							rootsBoxingSafepoint = true;
					}
				}
		if (!rootsBoxingSafepoint)
			throw "Primitive ToDyn allocation must be a safepoint that retains live managed references";
		var callbackRoots = new IrBuilder(),
			callback = callbackRoots.argument("callback", Abstract(SymbolTable.intern("native_callback"))),
			managed = callbackRoots.argument("managed", Obj(SymbolTable.intern("Marker"))),
			optional = callbackRoots.argument("optional", Nullable(I32));
		callbackRoots.newObject("Marker");
		callbackRoots.call("retain", [callback, managed, optional], Void);
		callbackRoots.returnValue(callbackRoots.constInt(42));
		var callbackFunction = callbackRoots.finish("callbackRoots", I32, Ordinary),
			callbackSafepoint = false;
		for (point in WasmGcRoots.analyze(callbackFunction))
			if (point.block == 0 && point.instruction == 0) {
				callbackSafepoint = true;
				if (point.liveReferences.indexOf(callback.id) >= 0
					|| point.liveReferences.indexOf(managed.id) < 0
					|| point.liveReferences.indexOf(optional.id) < 0)
					throw "Wasm GC roots must retain managed and nullable references without tracing native callback indices";
			}
		if (!callbackSafepoint)
			throw "Missing callback root safepoint";
		var nestedProgram =
			Frontend.compile("@:value class RootChild { public final number:Int; public function new() number = 1; } @:value class RootParent { public final child:RootChild; public final tag:Int; public function new() { child = new RootChild(); tag = 2; } } function main():Int return new RootParent().tag;");
		var nestedBuilder = new IrBuilder(),
			nestedSource = nestedBuilder.argument("source", Obj(SymbolTable.intern("RootParent"))),
			nestedCopy = nestedBuilder.valueInit("RootParent"),
			nestedChild = nestedBuilder.fieldGet(nestedSource, "child", Obj(SymbolTable.intern("RootChild")));
		nestedBuilder.fieldGet(nestedSource, "tag", I32);
		nestedBuilder.call("retain", [nestedCopy, nestedChild], Void);
		nestedBuilder.returnValue(nestedBuilder.constInt(42));
		var nestedFunction = nestedBuilder.finish("nestedRoots", I32, Ordinary),
			rootedInlineRead = false;
		for (point in WasmGcRoots.analyze(nestedFunction, nestedProgram)) {
			if (point.instruction == 1)
				rootedInlineRead = point.liveReferences.indexOf(nestedSource.id) >= 0
					&& point.liveReferences.indexOf(nestedCopy.id) >= 0;
			if (point.instruction == 2)
				throw "Scalar field reads must not become allocation safepoints";
		}
		if (!rootedInlineRead)
			throw "Inline-record view allocation must root both source and live destination copy";
		var manyRootsBuilder = new IrBuilder(),
			manyRootArguments:Array<IrValue> = [];
		for (index in 0...40)
			manyRootArguments.push(manyRootsBuilder.argument('root$index', Obj(SymbolTable.intern("Marker"))));
		manyRootsBuilder.call("root_safepoint", manyRootArguments, Void);
		manyRootsBuilder.returnValue(manyRootsBuilder.constInt(0));
		var manyRootsFunction = manyRootsBuilder.finish("manyRoots", I32, Ordinary),
			manyLiveReferences:Array<Int> = [];
		for (point in WasmGcRoots.analyze(manyRootsFunction))
			if (point.block == 0 && point.instruction == 0)
				manyLiveReferences = point.liveReferences;
		if (manyLiveReferences.length != manyRootArguments.length)
			throw "Wasm GC-root bitsets lost references across a word boundary";
		for (index in 0...manyRootArguments.length)
			if (manyLiveReferences[index] != manyRootArguments[index].id)
				throw "Wasm GC-root bitsets did not preserve deterministic reference ordering";
		// Only the handler reads `kept`, so the calls of the blocks after the one the try begins in root it for the handler alone.
		var handledProgram =
			Frontend.compile("class Marker { public function new() {} public function tag():Int return 42; } function risky(n:Int):Int { if (n > 1) throw 'x'; return n; } function main():Int { var kept = new Marker(); try { if (risky(0) == 0) risky(1); return risky(2); } catch (_:Dynamic) return kept.tag(); }",
			"wasm32"),
			handlerCalls = 0;
		for (fn in handledProgram.functions)
			if (fn.name == "Main.main") {
				var body = fn.body, kept = -1;
				for (row in IrRows.of(fn, IrOpcode.NewObject))
					if (body.symbol(row).name == "Marker")
						kept = body.output(row);
				for (point in WasmGcRoots.analyze(fn))
					for (block in 0...body.blockCount())
						if (body.blockId(block) == point.block) {
							var rows = IrRows.instructions(fn, block);
							if (point.instruction < rows.length && body.opcode(rows[point.instruction]) == IrOpcode.Call
								&& body.symbol(rows[point.instruction]).name == "Main.risky") {
								handlerCalls++;
								if (point.liveReferences.indexOf(kept) < 0)
									throw "A call inside a try must root what only its handler reads";
							}
						}
			}
		if (handlerCalls != 3)
			throw 'The handler root fixture has $handlerCalls calls inside its try, expected 3';
		var referenceProgram =
			Frontend.compile("function sum(value:Int):Int { var result = 0; while (value > 0) { result = result + value; value = value - 1; } return result; } function main():Int return sum(3);",
			"wasm32");
		var visitedRootFunctions:Array<String> = [];
		var streamedRoots = WasmGcRoots.encodeAndVisit(referenceProgram,
			(fn, _) -> visitedRootFunctions.push(fn.name));
		if (streamedRoots.compare(WasmGcRoots.encode(referenceProgram)) != 0
			|| visitedRootFunctions.length != referenceProgram.functions.length)
			throw "Streaming Wasm GC-root analysis changed canonical metadata or skipped a function";
		if (new IrInterpreter(referenceProgram).run("Main.main") != 6)
			throw "The SSA reference interpreter disagrees with canonical IR semantics";
		var entryLoopBuilder = new IrBuilder(),
			entryLoopCondition = entryLoopBuilder.argument("continue", Bool),
			entryBlock = entryLoopBuilder.currentBlock(),
			entryLoopBody = entryLoopBuilder.createBlock(),
			entryLoopExit = entryLoopBuilder.createBlock();
		entryLoopBuilder.branch(entryLoopCondition, entryLoopBody, entryLoopExit);
		entryLoopBuilder.select(entryLoopBody);
		entryLoopBuilder.jump(entryBlock);
		entryLoopBuilder.select(entryLoopExit);
		entryLoopBuilder.returnValue(entryLoopBuilder.constInt(0));
		var entryLoop = entryLoopBuilder.finish("entryLoop", I32, Ordinary),
			entryLoopStructurer = new WasmStructurer("entryLoop",
				new IrBodyGraph().reset(entryLoop.encodedBody(), true));
		if (!entryLoopStructurer.isLoopHeader(entryBlock.id))
			throw "An entry-rooted single-header loop must structure as a loop at the entry";
		var diamondBuilder = new IrBuilder(),
			diamondCondition = diamondBuilder.argument("condition", Bool),
			diamondEntry = diamondBuilder.currentBlock().id,
			diamondLeft = diamondBuilder.createBlock(),
			diamondRight = diamondBuilder.createBlock(),
			diamondMerge = diamondBuilder.createBlock();
		diamondBuilder.branch(diamondCondition, diamondLeft, diamondRight);
		diamondBuilder.select(diamondLeft);
		diamondBuilder.jump(diamondMerge);
		diamondBuilder.select(diamondRight);
		diamondBuilder.jump(diamondMerge);
		diamondBuilder.select(diamondMerge);
		diamondBuilder.returnValue(diamondBuilder.constInt(42));
		var diamond = new WasmStructurer("diamond",
			new IrBodyGraph().reset(diamondBuilder.finish("diamond", I32, Ordinary).encodedBody(), true));
		if (!diamond.isMergeNode(diamondMerge.id) || diamond.mergeChildrenOf(diamondEntry).indexOf(diamondMerge.id) < 0
			|| diamond.isMergeNode(diamondLeft.id) || diamond.isMergeNode(diamondRight.id))
			throw "A diamond's join must be the one merge node, laid out after a block its branch opens";
		var crossBuilder = new IrBuilder(),
			crossCondition = crossBuilder.argument("condition", Bool),
			crossLeft = crossBuilder.createBlock(),
			crossRight = crossBuilder.createBlock();
		// Two blocks that jump to each other, each entered from the entry: a cycle with two entries, irreducible.
		crossBuilder.branch(crossCondition, crossLeft, crossRight);
		crossBuilder.select(crossLeft);
		crossBuilder.branch(crossCondition, crossRight, crossLeft);
		crossBuilder.select(crossRight);
		crossBuilder.jump(crossLeft);
		var crossRejected = false;
		try {
			new WasmStructurer("cross",
				new IrBodyGraph().reset(crossBuilder.finish("cross", I32, Ordinary).encodedBody(), true));
		} catch (error:InternalError) {
			crossRejected = error.message.contains("closes a cycle");
		}
		if (!crossRejected)
			throw "Wasm must refuse to structure an irreducible cycle, which the verifier rejects too";
		var canonical = CanonicalIrCodec.decode(CanonicalIrCodec.encode(referenceProgram));
		if (new IrInterpreter(canonical).run("Main.main") != 6)
			throw "Canonical Haxeon IR did not round-trip through its versioned codec";
		if (WasmPatch.manifest(referenceProgram).length == 0 || WasmPatch.plan(referenceProgram, canonical) != Patch)
			throw "Wasm patch metadata must preserve a compatible semantic ABI";
		var patchBackend = new WasmBackend(),
			patchBase = patchBackend.compilePatchBase(referenceProgram, {target: Wasm32, debugNames: true});
		if (!containsBytes(patchBase.bytes, "haxeon.patch.slots") || !containsBytes(patchBase.bytes, "haxeon.gc.roots"))
			throw "Wasm patch bases must retain development metadata";
		var patchArtifact = patchBackend.compilePatch(patchBase.state, canonical, ["Main.main"], {
			target: Wasm32,
			debugNames: true
		});
		if (!containsBytes(patchArtifact.bytes, "haxeon.patch.slots")
			|| !containsBytes(patchArtifact.bytes, "haxeon.gc.roots"))
			throw "Wasm patch replacements must retain development metadata";
		var patchEntries = WasmPatch.readManifest(patchArtifact.manifest);
		if (patchArtifact.bytes.length < 8 || patchEntries.length != 1 || patchEntries[0].name != "Main.main"
			|| patchArtifact.changed.length != 1)
			throw "Wasm patch compilation must produce a validated replacement artifact";
		var stringEquality = Frontend.compile(HostFiles.readText("tests/programs/string-null-equality.hx"));
		if (new IrInterpreter(stringEquality).run("Main.main") != 42)
			throw "The SSA interpreter must distinguish null from empty and literal null strings";
		var objectBytes = objectProgram();
		if (new IrInterpreter(Frontend.compile("class Box { public var value:Int = 0; public function new() {} } function main():Int { var box = new Box(); box.value = 42; return box.value; }"))
			.run("Main.main") != 42)
			throw "The SSA interpreter must execute object field semantics";
		if (new IrInterpreter(Frontend.compile("function main():Int { var values = new Array<Int>(1); values[0] = 42; return values[0]; }"))
			.run("Main.main") != 42)
			throw "The SSA interpreter must execute array semantics";
		var iteratorProgram =
			Frontend.compile("function main():Int { var values = [20, 22]; var first = values.iterator(); var second = values.iterator(); if (first.next() != 20 || second.next() != 20 || first.next() != 22 || second.next() != 22 || first.hasNext() || second.hasNext()) return 0; return 42; }");
		if (new IrInterpreter(iteratorProgram).run("Main.main") != 42)
			throw "The SSA interpreter must preserve typed iterator cursors and array iteration semantics";
		var canonicalIteratorProgram = CanonicalIrCodec.decode(CanonicalIrCodec.encode(iteratorProgram));
		if (new IrInterpreter(canonicalIteratorProgram).run("Main.main") != 42)
			throw "Canonical IR persistence must preserve generic iterator types and cursor semantics";
		if (new IrInterpreter(Frontend.compile("function fail():Void { throw \"boom\"; } function main():Int { var value = 0; try { fail(); } catch (error:Dynamic) { value = 42; } return value; }"))
			.run("Main.main") != 42)
			throw "The SSA interpreter must execute exception edges";
		if (new IrInterpreter(Frontend.compile("class Base { public var value:Int; public function new() { value = 42; } } class Child extends Base { public function new() { super(); } } function main():Int { var child = new Child(); return child.value; }"))
			.run("Main.main") != 42)
			throw "The SSA interpreter must preserve inherited object fields";
		var first = compile("function main():Int return 40 + 2;");
		var neutralProgram = Frontend.compile(HostFiles.readText("tests/programs/wasm-runtime-neutral.hx"), "wasm32"),
			neutralProfile = new WasmBackend().compile(neutralProgram, {
				target: Wasm32,
				debugNames: true,
				wasmGcStress: true,
				wasmRuntimeNeutral: true,
				exports: ["RuntimeNeutralProbe.fuelLoop", "RuntimeNeutralProbe.fuelTrapCatch"]
			}).bytes;
		if (hasSection(neutralProfile, 13)
			|| !containsBytes(neutralProfile, "haxeon.runtime.profile")
			|| !containsBytes(neutralProfile, '"profile":"haxeon.wasm.runtime-neutral"')
			|| !containsBytes(neutralProfile, '"initialization":{"kind":"metered-start-v1"')
			|| !containsBytes(neutralProfile, '"exhaustion":"unreachable"')
			|| !containsBytes(neutralProfile, "haxeon_host")
			|| !containsBytes(neutralProfile, "fuel_charge")
			|| !containsBytes(neutralProfile, "haxeon.gc.roots"))
			throw "Runtime-neutral Wasm omitted its profile identity, fuel ABI or precise-GC roots, or retained exception tags";
		HostFiles.writeBytes(SuiteOutput.path("wasm-runtime-neutral-profile.wasm"), neutralProfile);
		var int64FlagsBuilder = new IrBuilder(),
			highWord = int64FlagsBuilder.constInt(-2147483648),
			zeroWord = int64FlagsBuilder.constInt(0),
			lowWord = int64FlagsBuilder.constInt(1),
			highFlag = int64FlagsBuilder.call(StdlibNames.INT64_MAKE, [highWord, zeroWord], I64),
			lowFlag = int64FlagsBuilder.call(StdlibNames.INT64_MAKE, [zeroWord, lowWord], I64),
			shiftCount = int64FlagsBuilder.constInt(32),
			leftShifted = int64FlagsBuilder.call(StdlibNames.INT64_SHL, [lowFlag, shiftCount], I64),
			arithmeticShifted = int64FlagsBuilder.call(StdlibNames.INT64_SHR, [leftShifted, shiftCount], I64),
			_ = int64FlagsBuilder.call(StdlibNames.INT64_USHR, [arithmeticShifted, shiftCount], I64),
			combinedFlags = int64FlagsBuilder.call(StdlibNames.INT64_OR, [highFlag, lowFlag], I64),
			clearedFlags = int64FlagsBuilder.call(StdlibNames.INT64_XOR, [combinedFlags, lowFlag], I64),
			remainingFlags = int64FlagsBuilder.call(StdlibNames.INT64_AND, [clearedFlags, highFlag], I64),
			flagsEqual = int64FlagsBuilder.call(StdlibNames.INT64_COMPARE, [remainingFlags, highFlag], I32);
		int64FlagsBuilder.returnValue(flagsEqual);
		var int64FlagsProgram = new IrProgram("main");
		int64FlagsProgram.natives = [
			{
				name: StdlibNames.INT64_MAKE,
				library: "haxeon_runtime",
				symbol: "__int64_make",
				arguments: [I32, I32],
				result: I64
			},
			{
				name: StdlibNames.INT64_SHL,
				library: "haxeon_runtime",
				symbol: "__int64_shl",
				arguments: [I64, I32],
				result: I64
			},
			{
				name: StdlibNames.INT64_SHR,
				library: "haxeon_runtime",
				symbol: "__int64_shr",
				arguments: [I64, I32],
				result: I64
			},
			{
				name: StdlibNames.INT64_USHR,
				library: "haxeon_runtime",
				symbol: "__int64_ushr",
				arguments: [I64, I32],
				result: I64
			},
			{
				name: StdlibNames.INT64_OR,
				library: "haxeon_runtime",
				symbol: "__int64_or",
				arguments: [I64, I64],
				result: I64
			},
			{
				name: StdlibNames.INT64_XOR,
				library: "haxeon_runtime",
				symbol: "__int64_xor",
				arguments: [I64, I64],
				result: I64
			},
			{
				name: StdlibNames.INT64_AND,
				library: "haxeon_runtime",
				symbol: "__int64_and",
				arguments: [I64, I64],
				result: I64
			},
			{
				name: StdlibNames.INT64_COMPARE,
				library: "haxeon_runtime",
				symbol: "__int64_compare",
				arguments: [I64, I64],
				result: I32
			}
		];
		int64FlagsProgram.functions.push(int64FlagsBuilder.finish("main", I32, Ordinary));
		var int64FlagsWasm = new WasmBackend().compile(int64FlagsProgram, {target: Wasm32, debugNames: true});
		if (int64FlagsWasm.bytes.length < 8 || int64FlagsWasm.bytes.get(0) != 0 || int64FlagsWasm.bytes.get(1) != 97)
			throw "Wasm Int64 flag operations failed to lower into a module";
		var memoryStats = new WasmBackend()
			.compile(Frontend.compile("function main():Int { var values = [1, 2, 3]; return values.length; }",
			"wasm32"),
			{
				target: Wasm32,
				debugNames: true,
				wasmMemoryStats: true
			});
		for (name in [
			"haxeon.memory.heap_base",
			"haxeon.memory.heap_top",
			"haxeon.memory.metadata_base",
			"haxeon.memory.metadata_top",
			"haxeon.memory.allocation_count",
			"haxeon.memory.allocated_bytes",
			"haxeon.memory.largest_allocation_bytes",
			"haxeon.memory.collection_count"
		])
			if (!containsBytes(memoryStats.bytes, name))
				throw 'Wasm allocator diagnostics omitted export "$name"';
		var branch =
			compile("function main():Int { var value:Int; if (true) value = 40; else value = 2; return value + 2; }");
		var loop =
			compile("function sum(value:Int):Int { var result = 0; while (value > 0) { result = result + value; value = value - 1; } return result; } function main():Int return sum(3);");
		var array =
			compile("function main():Int { var values = new Array<Int>(1); values[0] = 42; return values[0]; }");
		var floatArray =
			compile("function main():Int { var values = new Array<Float>(1); values[0] = 40.5; return values[0] == 40.5 ? 42 : 0; }");
		var arrayOps =
			compile("function main():Int { var first = [40]; var second = [2]; var combined = first.concat(second); return combined[0] + combined[1]; }");
		var arrayMutation =
			compile("function main():Int { var values = [40]; values.push(2); return (values.pop() ?? 0) + values[0]; }");
		var string = compile("function main():Int return \"haxeon\".byteLength();");
		var stringOps =
			compile("function main():Int { var value = \"HaXeOn\"; return value.toLowerCase() == \"haxeon\" && value.toUpperCase() == \"HAXEON\" && value.utf8Bytes().indexOf(\"Xe\") == 2 && value.utf8Bytes().indexOf(\"\") == 0 && value.utf8Bytes().slice(2, 4) == \"Xe\" && value.utf8Bytes().get(2) == 88 && String.fromCharCode(65) == \"A\" ? 42 : 0; }");
		var stdStringProgram =
			Frontend.compile("function main():Int { var context = \"layoutSession.item(\" + 9001 + \")\"; var minimum = \"\" + (-2147483647 - 1); return (\"\" + 42) == \"42\" && minimum == \"-2147483648\" && (\"\" + true) == \"true\" && (\"\" + false) == \"false\" && (\"\" + null) == \"null\" && context == \"layoutSession.item(9001)\" ? 42 : 0; }",
			"wasm32");
		var stdString = new WasmBackend().compile(stdStringProgram, {target: Wasm32, debugNames: true}).bytes;
		var stdStringInt64 = new WasmBackend().compile(int64StringProgram(), {
			target: Wasm32,
			debugNames: true,
			exports: ["stringifyInt64"]
		}).bytes;
		var method =
			compile("class Counter { public var value:Int; public function new() { value = 40; } public function add(delta:Int):Int return value + delta; } function main():Int { var counter = new Counter(); return counter.add(2); }");
		var global =
			compile("class State { public static var value:Int = 40; } function main():Int { State.value = State.value + 2; return State.value; }");
		var floatGlobal =
			compile("class FloatState { public static var value:Float = 40.0; } function main():Int return FloatState.value == 40.0 ? 42 : 0;");
		var enumValue =
			compile("enum Answer { No; Yes(value:Int); } function main():Int { var answer:Answer = Yes(42); return switch (answer) { case Yes(value): value; case No: 0; }; }");
		var floatEnum =
			compile("enum Measurement { Value(prefix:Int, value:Float); } function main():Int { var measurement:Measurement = Value(7, 40.5); return switch (measurement) { case Value(prefix, value): prefix + (value == 40.5 ? 35 : 0); }; }");
		var inheritedField =
			compile("class Base { public var value:Int; public function new() { value = 42; } } class Child extends Base { public function new() { super(); } } function main():Int { var child = new Child(); return child.value; }");
		var largeArray = compile("function main():Int { var values = new Array<Int>(20000); return values.length; }");
		var closure =
			compile("function increment(value:Int):Int return value + 1; function main():Int { var fn = increment; return fn(41); }");
		var instanceClosure =
			compile("class Adder { public function new() {} public function add(value:Int):Int return value + 1; } function main():Int { var adder = new Adder(); var fn = adder.add; return fn(41); }");
		var virtualCall =
			compile("interface Adder { function add(value:Int):Int; } class Concrete implements Adder { public function new() {} public function add(value:Int):Int return value + 1; } function main():Int { var adder:Adder = new Concrete(); return adder.add(41); }");
		HostFiles.writeBytes(SuiteOutput.path("wasm-backend-test.wasm"), first);
		HostFiles.writeBytes(SuiteOutput.path("wasm-backend-branch.wasm"), branch);
		HostFiles.writeBytes(SuiteOutput.path("wasm-backend-loop.wasm"), loop);
		HostFiles.writeBytes(SuiteOutput.path("wasm-backend-object.wasm"), objectBytes);
		HostFiles.writeBytes(SuiteOutput.path("wasm-backend-array.wasm"), array);
		HostFiles.writeBytes(SuiteOutput.path("wasm-backend-float-array.wasm"), floatArray);
		HostFiles.writeBytes(SuiteOutput.path("wasm-backend-array-ops.wasm"), arrayOps);
		HostFiles.writeBytes(SuiteOutput.path("wasm-backend-array-mutation.wasm"), arrayMutation);
		HostFiles.writeBytes(SuiteOutput.path("wasm-backend-string.wasm"), string);
		HostFiles.writeBytes(SuiteOutput.path("wasm-backend-string-ops.wasm"), stringOps);
		HostFiles.writeBytes(SuiteOutput.path("wasm-backend-std-string.wasm"), stdString);
		HostFiles.writeBytes(SuiteOutput.path("wasm-backend-std-string-i64.wasm"), stdStringInt64);
		HostFiles.writeBytes(SuiteOutput.path("wasm-backend-method.wasm"), method);
		HostFiles.writeBytes(SuiteOutput.path("wasm-backend-global.wasm"), global);
		HostFiles.writeBytes(SuiteOutput.path("wasm-backend-float-global.wasm"), floatGlobal);
		HostFiles.writeBytes(SuiteOutput.path("wasm-backend-enum.wasm"), enumValue);
		HostFiles.writeBytes(SuiteOutput.path("wasm-backend-float-enum.wasm"), floatEnum);
		HostFiles.writeBytes(SuiteOutput.path("wasm-backend-inherited-field.wasm"), inheritedField);
		HostFiles.writeBytes(SuiteOutput.path("wasm-backend-large-array.wasm"), largeArray);
		HostFiles.writeBytes(SuiteOutput.path("wasm-backend-closure.wasm"), closure);
		HostFiles.writeBytes(SuiteOutput.path("wasm-backend-instance-closure.wasm"), instanceClosure);
		HostFiles.writeBytes(SuiteOutput.path("wasm-backend-virtual.wasm"), virtualCall);
		validateGcModelRejectsInvalidModules();
		HostFiles.writeBytes(SuiteOutput.path("wasm-gc-model.wasm"), compileGcTypeModel());
		HostFiles.writeBytes(SuiteOutput.path("wasm-eh-try-table.wasm"), compileTryTableProgram());
		HostFiles.writeBytes(SuiteOutput.path("wasm-gc-type-plan.wasm"), compileGcTypePlan());
		HostFiles.writeBytes(SuiteOutput.path("wasm-gc-objects.wasm"), compileGcObjectProgram());
		HostFiles.writeBytes(SuiteOutput.path("wasm-gc-arrays.wasm"), compileGcArrayProgram());
		HostFiles.writeBytes(SuiteOutput.path("wasm-gc-enums.wasm"), compileGcEnumProgram());
		HostFiles.writeBytes(SuiteOutput.path("wasm-gc-closures.wasm"), compileGcClosureProgram());
		HostFiles.writeBytes(SuiteOutput.path("wasm-gc-dynamic.wasm"), compileGcDynamicProgram());
		HostFiles.writeBytes(SuiteOutput.path("wasm-gc-native-pointer-reflect.wasm"),
			compileGcNativePointerReflectProgram());
		HostFiles.writeBytes(SuiteOutput.path("wasm-gc-exceptions.wasm"), compileGcExceptionProgram());
		HostFiles.writeBytes(SuiteOutput.path("wasm-gc-strings.wasm"), compileGcStringProgram());
		println("PASS: Wasm scalar backend");
	}

	static function compileGcObjectProgram():std.bytes.Bytes {
		var source = HostFiles.readText("tests/programs/wasm-gc-objects.hx"),
			bytes = new WasmBackend().compile(Frontend.compile(source, "wasm-gc"),
				{target: WasmGc, debugNames: true}).bytes;
		for (forbidden in [
			"__haxeon_alloc",
			"__haxeon_gc_mark",
			"__haxeon_gc_trace",
			"__haxeon_gc_collect",
			"haxeon.gc.roots"
		])
			if (containsBytes(bytes, forbidden))
				throw 'Wasm GC object module unexpectedly contains linear collector metadata "$forbidden"';
		return bytes;
	}

	static function compileGcArrayProgram():std.bytes.Bytes {
		var source = HostFiles.readText("tests/programs/wasm-gc-arrays.hx"),
			bytes = new WasmBackend().compile(Frontend.compile(source, "wasm-gc"),
				{target: WasmGc, debugNames: true}).bytes;
		for (forbidden in [
			"__haxeon_alloc",
			"__haxeon_gc_mark",
			"__haxeon_gc_trace",
			"__haxeon_gc_collect",
			"haxeon.gc.roots"
		])
			if (containsBytes(bytes, forbidden))
				throw 'Wasm GC array module unexpectedly contains linear collector metadata "$forbidden"';
		return bytes;
	}

	static function compileGcEnumProgram():std.bytes.Bytes {
		var source = HostFiles.readText("tests/programs/wasm-gc-enums.hx"),
			bytes = new WasmBackend().compile(Frontend.compile(source, "wasm-gc"),
				{target: WasmGc, debugNames: true}).bytes;
		for (forbidden in [
			"__haxeon_alloc",
			"__haxeon_gc_mark",
			"__haxeon_gc_trace",
			"__haxeon_gc_collect",
			"haxeon.gc.roots"
		])
			if (containsBytes(bytes, forbidden))
				throw 'Wasm GC enum module unexpectedly contains linear collector metadata "$forbidden"';
		return bytes;
	}

	static function compileGcClosureProgram():std.bytes.Bytes {
		var source = HostFiles.readText("tests/programs/wasm-gc-closures.hx"),
			bytes = new WasmBackend().compile(Frontend.compile(source, "wasm-gc"),
				{target: WasmGc, debugNames: true}).bytes;
		for (forbidden in [
			"__haxeon_alloc",
			"__haxeon_gc_mark",
			"__haxeon_gc_trace",
			"__haxeon_gc_collect",
			"haxeon.gc.roots"
		])
			if (containsBytes(bytes, forbidden))
				throw 'Wasm GC closure module unexpectedly contains linear collector metadata "$forbidden"';
		return bytes;
	}

	static function compileGcDynamicProgram():std.bytes.Bytes {
		var source = HostFiles.readText("tests/programs/wasm-gc-dynamic.hx"),
			program = Frontend.compile(source, "wasm-gc");
		var bytes = new WasmBackend().compile(program, {target: WasmGc, debugNames: true}).bytes;
		for (forbidden in [
			"__haxeon_alloc",
			"__haxeon_gc_mark",
			"__haxeon_gc_trace",
			"__haxeon_gc_collect",
			"haxeon.gc.roots"
		])
			if (containsBytes(bytes, forbidden))
				throw 'Wasm GC Dynamic module unexpectedly contains linear collector metadata "$forbidden"';
		return bytes;
	}

	static function compileGcNativePointerReflectProgram():std.bytes.Bytes {
		var source = HostFiles.readText("tests/programs/wasm-gc-native-pointer-reflect.hx"),
			bytes = new WasmBackend().compile(Frontend.compile(source, "wasm-gc"),
				{target: WasmGc, debugNames: true}).bytes;
		for (forbidden in [
			"__haxeon_alloc",
			"__haxeon_gc_mark",
			"__haxeon_gc_trace",
			"__haxeon_gc_collect",
			"haxeon.gc.roots"
		])
			if (containsBytes(bytes, forbidden))
				throw 'Wasm GC native-pointer reflection module unexpectedly contains linear collector metadata "$forbidden"';
		return bytes;
	}

	static function compileGcExceptionProgram():std.bytes.Bytes {
		var source = HostFiles.readText("tests/programs/wasm-gc-exceptions.hx"),
			bytes = new WasmBackend().compile(Frontend.compile(source, "wasm-gc"),
				{target: WasmGc, debugNames: true}).bytes;
		for (forbidden in [
			"__haxeon_alloc",
			"__haxeon_gc_mark",
			"__haxeon_gc_trace",
			"__haxeon_gc_collect",
			"haxeon.gc.roots"
		])
			if (containsBytes(bytes, forbidden))
				throw 'Wasm GC exception module unexpectedly contains linear collector metadata "$forbidden"';
		return bytes;
	}

	static function compileGcStringProgram():std.bytes.Bytes {
		var source = HostFiles.readText("tests/programs/wasm-gc-strings.hx"),
			program = Frontend.compile(source, "wasm-gc");
		var bytes = new WasmBackend().compile(program, {target: WasmGc, debugNames: true}).bytes;
		for (forbidden in [
			"__haxeon_alloc",
			"__haxeon_gc_mark",
			"__haxeon_gc_trace",
			"__haxeon_gc_collect",
			"haxeon.gc.roots"
		])
			if (containsBytes(bytes, forbidden))
				throw 'Wasm GC string module unexpectedly contains linear collector metadata "$forbidden"';
		return bytes;
	}

	static function compileGcTypePlan():std.bytes.Bytes {
		var program = new IrProgram("main");
		program.interfaces.push({
			name: "Readable",
			bases: [],
			methods: [{name: "read", arguments: [], result: I32}]
		});
		program.objects.push({
			name: "Base",
			isValue: false,
			base: null,
			interfaces: [],
			fields: [{name: "id", type: I32}],
			methods: []
		});
		program.objects.push({
			name: "Node",
			isValue: false,
			base: "Base",
			interfaces: ["Readable"],
			fields: [
				{name: "parent", type: Obj(SymbolTable.intern("Node"))},
				{name: "children", type: Array(Obj(SymbolTable.intern("Node")))}
			],
			methods: []
		});
		program.enums.push({
			name: "Choice",
			cases: [
				{name: "None", params: []},
				{name: "Some", params: [I32]},
				{name: "Node", params: [Obj(SymbolTable.intern("Node"))]}
			]
		});
		program.staticFields = [
			{name: "nodes", type: Array(Obj(SymbolTable.intern("Node")))},
			{name: "iterator", type: Iterator(Obj(SymbolTable.intern("Node")))},
			{name: "callback", type: Function([Obj(SymbolTable.intern("Node"))], Enum(SymbolTable.intern("Choice")))},
			{name: "dynamic", type: Dyn},
			{name: "type", type: TypeRef},
			{name: "bytes", type: Bytes},
			{name: "managedBytes", type: ManagedBytes},
			{name: "abstract", type: Abstract(SymbolTable.intern("Handle"))},
			{name: "virtual", type: Virtual(SymbolTable.intern("Readable"))}
		];
		var mainBuilder = new IrBuilder();
		mainBuilder.returnValue(mainBuilder.constInt(42));
		program.functions.push(mainBuilder.finish("main", I32, Ordinary));

		var plan = new WasmGcTypePlan(program),
			baseIndex = plan.objectType("Base"),
			nodeIndex = plan.objectType("Node");
		var repeatedPlan = new WasmGcTypePlan(program);
		if (repeatedPlan.objectType("Node") != nodeIndex
			|| repeatedPlan.enumConstructorType("Choice", 2) != plan.enumConstructorType("Choice", 2)
			|| repeatedPlan.arrayStorageType(Obj(SymbolTable.intern("Node")))
			!= plan.arrayStorageType(Obj(SymbolTable.intern("Node"))))
			throw "Wasm GC type indices must be stable for identical IR programs";
		if (baseIndex >= nodeIndex
			|| plan.objectFieldIndex("Node", "id") != WasmGcTypePlan.OBJECT_HEADER_FIELDS
			|| plan.objectFieldIndex("Node", "parent") != WasmGcTypePlan.OBJECT_HEADER_FIELDS + 1
			|| plan.objectFieldIndex("Node", "children") != WasmGcTypePlan.OBJECT_HEADER_FIELDS + 2)
			throw "Wasm GC object types must reserve the class id header, then parent-first field indices";
		var enumIndex = plan.enumType("Choice"),
			nodeConstructorIndex = plan.enumConstructorType("Choice", 2);
		if (plan.enumFieldIndex("Choice", 2, 0) != WasmGcTypePlan.ENUM_HEADER_FIELDS)
			throw "Wasm GC enum payload fields must follow the shared header";
		var nodesArrayIndex = plan.arrayType(Obj(SymbolTable.intern("Node"))),
			nodeStorageIndex = plan.arrayStorageType(Obj(SymbolTable.intern("Node"))),
			iteratorIndex = plan.iteratorType(Obj(SymbolTable.intern("Node")));
		var dynamicIsAnyRef = switch plan.valueType(Dyn) {
			case Ref(ref): ref.nullable && isAnyHeapType(ref.heap);
			default: false;
		};
		var managedBytesIsWrapper = switch plan.valueType(ManagedBytes) {
			case Ref(ref): ref.nullable && isTypeHeap(ref.heap, plan.managedBytesTypeIndex);
			default: false;
		};
		if (!dynamicIsAnyRef
			|| plan.valueType(TypeRef) != I32
			|| !managedBytesIsWrapper
			|| plan.managedBytesTypeIndex == plan.byteArrayTypeIndex
			|| plan.boxedPrimitiveType(Bool) == plan.boxedPrimitiveType(I32))
			throw "Wasm GC value and box types must preserve the planned representations";

		var module = new WasmModule("WasmGcTypePlanMain");
		plan.addTo(module);
		var nodeFields = switch module.typeAt(nodeIndex).composite {
			case Struct(fields): fields;
			default: throw "A Haxe object must plan as a GC struct";
		};
		var headerIsClassId = switch nodeFields[0].type {
			case Value(I32): true;
			default: false;
		};
		var rootIsSupertype = module.typeAt(baseIndex).supertypes.length == 1
			&& module.typeAt(baseIndex).supertypes[0] == plan.objectRootTypeIndex;
		var recursiveParent = switch nodeFields[WasmGcTypePlan.OBJECT_HEADER_FIELDS + 1].type {
			case Value(Ref(ref)): isTypeHeap(ref.heap, nodeIndex);
			default: false;
		};
		var objectSubtype = module.typeAt(nodeIndex).supertypes.length == 1
			&& module.typeAt(nodeIndex).supertypes[0] == baseIndex;
		var nodeArrayType = switch module.typeAt(nodesArrayIndex).composite {
			case Struct(fields): fields;
			default: throw "A Haxe array must plan as a wrapper struct";
		};
		var storageType = switch module.typeAt(nodeStorageIndex).composite {
			case Array(field): field;
			default: throw "A Haxe array must have a separate GC storage array";
		};
		var iteratorFields = switch module.typeAt(iteratorIndex).composite {
			case Struct(fields): fields;
			default: throw "A Haxe iterator must plan as a GC struct";
		};
		var enumSubtype = module.typeAt(nodeConstructorIndex),
			// Reference arrays share universal `(array (mut anyref))` backing storage; concrete reads narrow on load.
			nodeElementType = switch storageType.type {
				case Value(Ref(ref)): ref.nullable && ref.heap == WasmHeapType.Any;
				default: false;
			}, // Concrete typed array wrappers subtype `$ArrayBase` (`len`, `elem_type`) and hold typed backing storage.
				arrayDataType = module.typeAt(nodesArrayIndex).supertypes.length == 1
				&& module.typeAt(nodesArrayIndex).supertypes[0] == plan.arrayWrapperTypeIndex
				&& (switch nodeArrayType[1].type {
			case Value(I32): true;
			default: false;
		})
			&& (switch nodeArrayType[2].type {
			case Value(Ref(ref)): !ref.nullable && isTypeHeap(ref.heap, nodeStorageIndex);
			default: false;
		}),
			iteratorArrayType = switch iteratorFields[0].type {
			case Value(Ref(ref)): ref.nullable && isTypeHeap(ref.heap, nodesArrayIndex);
			default: false;
		};
		var callbackUsesClosure = switch plan.valueType(Function([Obj(SymbolTable.intern("Node"))],
			Enum(SymbolTable.intern("Choice")))) {
				case Ref(ref): ref.nullable && isTypeHeap(ref.heap, plan.closureTypeIndex);
				default: false;
			};
		if (!headerIsClassId || !rootIsSupertype || !recursiveParent || !objectSubtype || !nodeElementType
			|| !arrayDataType || !iteratorArrayType
			|| !callbackUsesClosure || enumSubtype.supertypes[0] != enumIndex)
			throw "Wasm GC type plan lost a recursive reference, wrapper, iterator, or enum subtype";

		// Function types are interned on demand outside the recursive data types.
		var repeatedModule = new WasmModule("RepeatedPlan");
		repeatedPlan.addTo(repeatedModule);
		var first = module.typeCount(),
			signature = plan.wasmFunctionType([], I32),
			callback = plan.wasmFunctionType([Obj(SymbolTable.intern("Node"))], Enum(SymbolTable.intern("Choice")));
		if (module.typeIndex(signature) != first || module.typeIndex(callback) != first + 1
			|| module.typeIndex(plan.wasmFunctionType([], I32)) != first
			|| module.typeIndex(plan.wasmFunctionType([Obj(SymbolTable.intern("Node"))],
			Enum(SymbolTable.intern("Choice")))) != first + 1
			|| module.typeCount() != first + 2)
			throw "Wasm GC function signatures must be interned once on first use";
		if (repeatedModule.typeIndex(repeatedPlan.wasmFunctionType([], I32)) != first
			|| repeatedModule.typeIndex(repeatedPlan.wasmFunctionType([Obj(SymbolTable.intern("Node"))],
			Enum(SymbolTable.intern("Choice")))) != first + 1)
			throw "Wasm GC function type indices must be stable for identical IR programs";
		module.addFunction(new WasmFunction("main", signature, [], [I32Const(42), Return]));
		module.exports.push({name: "main", functionIndex: 0});
		validateGcTypePlanRejectsInvalidPrograms();
		return WasmEncoder.encode(module);
	}

	static function validateGcTypePlanRejectsInvalidPrograms():Void {
		var cycle = new IrProgram("main");
		cycle.objects = [
			{
				name: "First",
				isValue: false,
				base: "Second",
				interfaces: [],
				fields: [],
				methods: []
			},
			{
				name: "Second",
				isValue: false,
				base: "First",
				interfaces: [],
				fields: [],
				methods: []
			}
		];
		assertGcTypePlanRejected(cycle, "The Wasm GC type planner accepted cyclic class inheritance");

		var missing = new IrProgram("main");
		missing.staticFields.push({name: "missing", type: Obj(SymbolTable.intern("Missing"))});
		assertGcTypePlanRejected(missing, "The Wasm GC type planner accepted an undeclared object reference");
	}

	static function assertGcTypePlanRejected(program:IrProgram, message:String):Void {
		var rejected = false;
		try {
			new WasmGcTypePlan(program);
		} catch (_:Dynamic) {
			rejected = true;
		}
		if (!rejected)
			throw message;
	}

	static function isAnyHeapType(heap:WasmHeapType):Bool
		return switch heap {
			case Any: true;
			default: false;
		};

	static function isTypeHeap(heap:WasmHeapType, index:Int):Bool
		return switch heap {
			case Type(actual): actual == index;
			default: false;
		};

	static function compileGcTypeModel():std.bytes.Bytes {
		var module = new WasmModule("WasmGcModelMain"),
			nodeType:WasmSubtype = {
				finalType: false,
				supertypes: [],
				composite: Struct([
					{type: Value(I32), mutable: true},
					{type: Value(Ref({nullable: true, heap: Type(0)})), mutable: true},
					{type: I8, mutable: true},
					{type: I16, mutable: true}
				])
			};
		var childType:WasmSubtype = {
			finalType: true,
			supertypes: [0],
			composite: Struct([
				{type: Value(I32), mutable: true},
				{type: Value(Ref({nullable: true, heap: Type(0)})), mutable: true},
				{type: I8, mutable: true},
				{type: I16, mutable: true},
				{type: Value(I32), mutable: true}
			])
		};
		if (module.addRecGroup([nodeType, childType]) != 0)
			throw "The first recursive Wasm GC type must receive index zero";
		var intArrayType = module.addType({
			finalType: true,
			supertypes: [],
			composite: Array({type: Value(I32), mutable: true})
		});
		if (intArrayType != 2)
			throw "Type indices after a recursive group must count its contained types";
		var byteArrayType = module.addType({
			finalType: true,
			supertypes: [],
			composite: Array({type: I8, mutable: true})
		});
		var signature:WasmFunctionType = {parameters: [], results: [I32]},
			body:Array<WasmInstruction> = [
				StructNewDefault(0),
				LocalSet(0),
				I32Const(0),
				RefNull(Type(0)),
				I32Const(0),
				I32Const(0),
				I32Const(0),
				StructNew(1),
				LocalSet(1),
				LocalGet(0),
				I32Const(39),
				StructSet(0, 0),
				LocalGet(0),
				LocalGet(1),
				StructSet(0, 1),
				LocalGet(0),
				I32Const(255),
				StructSet(0, 2),
				LocalGet(0),
				I32Const(65535),
				StructSet(0, 3),
				LocalGet(0),
				StructGetSigned(0, 2),
				Drop,
				LocalGet(0),
				StructGetUnsigned(0, 3),
				Drop,
				LocalGet(0),
				StructGet(0, 1),
				RefTest({
					nullable: true,
					heap: Type(0)
				}),
				LocalGet(0),
				StructGet(0, 1),
				RefCast({nullable: false, heap: Type(0)}),
				Drop,
				LocalGet(0),
				StructGet(0, 1),
				LocalGet(1),
				RefEq,
				LocalGet(1),
				StructGet(0, 1),
				RefIsNull,
				LocalGet(0),
				StructGet(0, 0),
				I32Add,
				I32Add,
				I32Add,
				I32Const(42),
				I32Eq,
				I32Const(7),
				I32Const(2),
				ArrayNew(intArrayType),
				LocalSet(2),
				LocalGet(2),
				ArrayLen,
				I32Const(2),
				I32Eq,
				I32And,
				I32Const(2),
				ArrayNewDefault(intArrayType),
				LocalSet(3),
				LocalGet(2),
				I32Const(1),
				I32Const(42),
				ArraySet(intArrayType),
				LocalGet(3),
				I32Const(0),
				LocalGet(2),
				I32Const(1),
				I32Const(1),
				ArrayCopy(intArrayType, intArrayType),
				LocalGet(3),
				I32Const(0),
				ArrayGet(intArrayType),
				I32Const(42),
				I32Eq,
				I32And,
				LocalGet(3),
				I32Const(1),
				I32Const(9),
				I32Const(1),
				ArrayFill(intArrayType),
				LocalGet(3),
				I32Const(0),
				ArrayGet(intArrayType),
				I32Const(42),
				I32Eq,
				I32And,
				LocalGet(3),
				I32Const(1),
				ArrayGet(intArrayType),
				I32Const(9),
				I32Eq,
				I32And,
				I32Const(255),
				I32Const(1),
				ArrayNew(byteArrayType),
				LocalSet(4),
				LocalGet(4),
				I32Const(0),
				I32Const(255),
				ArraySet(byteArrayType),
				LocalGet(4),
				I32Const(0),
				ArrayGetSigned(byteArrayType),
				Drop,
				LocalGet(4),
				I32Const(0),
				ArrayGetUnsigned(byteArrayType),
				Drop,
				If(I32),
				I32Const(42),
				Else,
				I32Const(0),
				End
			];
		module.addFunction(new WasmFunction("main", signature, [
			{type: Ref({nullable: false, heap: Type(0)})},
			{type: Ref({nullable: false, heap: Type(1)})},
			{type: Ref({nullable: false, heap: Type(intArrayType)})},
			{type: Ref({nullable: false, heap: Type(intArrayType)})},
			{type: Ref({nullable: false, heap: Type(byteArrayType)})}
		], body));
		module.exports.push({name: "main", functionIndex: 0});
		return WasmEncoder.encode(module);
	}

	static function compileTryTableProgram():std.bytes.Bytes {
		var module = new WasmModule("WasmTryTableMain"),
			tagType = module.typeIndex({parameters: [I32], results: []}),
			signature:WasmFunctionType = {parameters: [], results: [I32]},
			body:Array<WasmInstruction> = [
				Block(I32),
				TryTable(I32, [Tag(0, 0)]),
				I32Const(1),
				If(I32),
				I32Const(39),
				Throw(0),
				Else,
				I32Const(1),
				End,
				End,
				End,
				LocalSet(0),
				LocalGet(0),
				I32Const(39),
				I32Eq,
				If(null),
				I32Const(42),
				Return,
				End,
				I32Const(0),
				Return
			];
		module.exceptionTagType = tagType;
		module.addFunction(new WasmFunction("main", signature, [{type: I32}], body));
		module.exports.push({name: "main", functionIndex: 0});
		return WasmEncoder.encode(module);
	}

	static function validateGcModelRejectsInvalidModules():Void {
		var invalidReference = new WasmModule();
		invalidReference.addType({
			finalType: true,
			supertypes: [],
			composite: Array({type: Value(Ref({nullable: true, heap: Type(1)})), mutable: true})
		});
		assertGcModuleRejected(invalidReference,
			"The Wasm validator accepted a forward reference outside its recursive group");

		var immutableField = new WasmModule(),
			voidSignature:WasmFunctionType = {parameters: [], results: []};
		immutableField.addType({
			finalType: true,
			supertypes: [],
			composite: Struct([{type: Value(I32), mutable: false}])
		});
		immutableField.addFunction(new WasmFunction("writeImmutable", voidSignature, [], [
			StructNewDefault(0),
			I32Const(7),
			StructSet(0, 0)
		]));
		assertGcModuleRejected(immutableField, "The Wasm validator accepted a write to an immutable GC field");
		var immutableArray = new WasmModule();
		immutableArray.addType({finalType: true, supertypes: [], composite: Array({type: Value(I32), mutable: false})});
		immutableArray.addFunction(new WasmFunction("fillImmutable", voidSignature, [], [
			I32Const(2),
			ArrayNewDefault(0),
			I32Const(0),
			I32Const(7),
			I32Const(2),
			ArrayFill(0)
		]));
		assertGcModuleRejected(immutableArray, "The Wasm validator accepted array.fill on immutable storage");
		var wrongFillValue = new WasmModule();
		wrongFillValue.addType({finalType: true, supertypes: [], composite: Array({type: Value(I32), mutable: true})});
		wrongFillValue.addFunction(new WasmFunction("fillWrongType", voidSignature, [], [
			I32Const(2),
			ArrayNewDefault(0),
			I32Const(0),
			F64Const(7),
			I32Const(2),
			ArrayFill(0)
		]));
		assertGcModuleRejected(wrongFillValue, "The Wasm validator accepted a value with the wrong array.fill type");
		validateBranchValues();
	}

	/** A branch carries what its target label takes: a block's result, nothing to a loop; so does a catch clause. */
	static function validateBranchValues():Void {
		var voidSignature:WasmFunctionType = {parameters: [], results: []};
		function withBody(body:Array<WasmInstruction>, ?tagged:Bool):WasmModule {
			var module = new WasmModule();
			if (tagged == true)
				module.exceptionTagType = module.typeIndex({parameters: [I32], results: []});
			module.addFunction(new WasmFunction("branches", voidSignature, [], body));
			return module;
		}
		// A block whose body ends unreachable still leaves its result after `end`: only the branch supplies it.
		WasmValidator.validate(withBody([Block(I32), I32Const(1), Br(0), Unreachable, End, Drop]));
		WasmValidator.validate(withBody([Loop(null), I32Const(0), BrIf(0), End]));
		WasmValidator.validate(withBody([Block(I32), TryTable(null, [Tag(0, 0)]), End, I32Const(2), End, Drop], true));
		assertGcModuleRejected(withBody([Block(I32), Br(0), End, Drop]),
			"The Wasm validator accepted a branch without its label's value");
		assertGcModuleRejected(withBody([Block(I32), F64Const(1), Br(0), End, Drop]),
			"The Wasm validator accepted a branch with a value of the wrong type");
		assertGcModuleRejected(withBody([Block(I32), I32Const(1), I32Const(0), BrTable([0], 1), End, Drop]),
			"The Wasm validator accepted a branch-table target without its label's value");
		assertGcModuleRejected(withBody([Block(null), TryTable(null, [Tag(0, 0)]), End, End], true),
			"The Wasm validator accepted a catch whose label does not take the tag's value");
		assertGcModuleRejected(withBody([Block(I32), TryTable(null, [CatchAll(0)]), End, I32Const(2), End, Drop], true),
			"The Wasm validator accepted a catch-all whose label takes a value");
	}

	static function assertGcModuleRejected(module:WasmModule, message:String):Void {
		var rejected = false;
		try {
			WasmValidator.validate(module);
		} catch (_:Dynamic) {
			rejected = true;
		}
		if (!rejected)
			throw message;
	}

	static function objectProgram():std.bytes.Bytes {
		var builder = new IrBuilder(),
			object = builder.newObject("Box"),
			value = builder.constInt(42);
		builder.fieldSet(object, "value", value);
		builder.returnValue(builder.fieldGet(object, "value", I32));
		var program = new IrProgram("main");
		program.objects.push({
			name: "Box",
			isValue: false,
			base: null,
			interfaces: [],
			fields: [{name: "value", type: I32}],
			methods: []
		});
		program.functions.push(builder.finish("main", I32, Ordinary));
		return new WasmBackend().compile(program, {target: Wasm32, debugNames: true}).bytes;
	}

	/** A stand-in for the runtime helper a generated native wrapper calls. */
	static function floatTextFormat():IrFunction {
		var builder = new IrBuilder();
		builder.returnValue(builder.constString(""));
		return builder.finish("runtime.FloatText.format", Bytes, Ordinary);
	}

	static function int64StringProgram():IrProgram {
		var program = Frontend.compile("function main():Int return 42;", "wasm32"), builder = new IrBuilder();
		var high = builder.argument("high", I32), low = builder.argument("low", I32);
		var wide = builder.call(StdlibNames.INT64_MAKE, [high, low], I64);
		builder.returnValue(builder.call("__std_string", [builder.toDyn(wide)], Bytes));
		program.functions.push(builder.finish("stringifyInt64", Bytes, Ordinary));
		return program;
	}

	static function compile(source:String):std.bytes.Bytes {
		var result = new WasmBackend().compile(Frontend.compile(source, "wasm32"), {target: Wasm32, debugNames: true});
		if (result.bytes.length < 8 || result.bytes.get(0) != 0 || result.bytes.get(1) != 97
			|| result.bytes.get(2) != 115 || result.bytes.get(3) != 109)
			throw "Wasm module is missing its binary header";
		return result.bytes;
	}

	static function hlObjectFields(code:HlCode, name:String):Array<String> {
		for (type in code.types)
			switch type {
				case Object(typeName, _, _, fields, _, _, _, _) if (code.strings[typeName] == name):
					return [for (field in fields) code.strings[field.name]];
				case Structure(typeName, _, fields, _, _, _) if (code.strings[typeName] == name):
					return [for (field in fields) code.strings[field.name]];
				case _:
			}
		throw 'Missing HashLink type "$name"';
	}

	/** The names of the interfaces the HashLink type of class `name` lists, without their nominal identities. */
	static function hlObjectInterfaces(code:HlCode, name:String):Array<String> {
		for (type in code.types)
			switch type {
				case Object(typeName, _, _, _, _, _, _, interfaces) if (code.strings[typeName] == name):
					return [for (index in interfaces)
						switch code.types[index] {
							// A virtual's name carries its nominal identity after `#`.
							case Virtual(virtualName, _): code.strings[virtualName].split("#")[0];
							case _: "?";
						}];
				case _:
			}
		throw 'Missing HashLink class type "$name"';
	}

	static function verifyIcfAndWriteS64():Void {
		// 1. WasmEncoder.writeS64 must handle values outside signed 32-bit Int range without Int64.toInt overflow.
		var voidType:WasmFunctionType = {parameters: [], results: [I64]};
		var s64Cases:Array<{value:Int64, expected:String}> = [
			{value: std.Int64.make(1, 0), expected: "004280808080100b"},
			{value: std.Int64.make(-1, 0), expected: "004280808080700b"},
			{value: std.Int64.make(0x7fffffff, 0xffffffff), expected: "0042ffffffffffffffffff000b"},
			{value: std.Int64.make(0x80000000, 0), expected: "00428080808080808080807f0b"}
		];
		for (entry in s64Cases) {
			var actual = WasmEncoder.encodeFunctionBody(new WasmFunction("s64", voidType, [],
				[I64Const(entry.value)])).toHex();
			if (actual != entry.expected)
				throw 'WasmEncoder.writeS64 encoded ${entry.value} as $actual, expected ${entry.expected}';
		}

		// 2. WasmOptimizer.foldIdenticalFunctions must converge across call chains, merge identical
		// self-recursive functions, and accurately remap Call / export / start / tableElements indices.
		var module = new WasmModule();
		var t:WasmFunctionType = {parameters: [I32], results: []};
		var f0 = module.addFunction(new WasmFunction("leafA", t, [], []));
		var f1 = module.addFunction(new WasmFunction("leafB", t, [], []));
		var f2 = module.addFunction(new WasmFunction("callerA", t, [], [LocalGet(0), Call(f0)]));
		var f3 = module.addFunction(new WasmFunction("callerB", t, [], [LocalGet(0), Call(f1)]));
		var f4 = module.addFunction(new WasmFunction("recA", t, [], [LocalGet(0), Call(4)]));
		var f5 = module.addFunction(new WasmFunction("recB", t, [], [LocalGet(0), Call(5)]));
		var startType:WasmFunctionType = {parameters: [], results: []};
		var f6 = module.addFunction(new WasmFunction("start", startType, [], [I32Const(1), Call(f3)]));
		module.exports.push({name: "callerB", functionIndex: f3});
		module.exports.push({name: "recB", functionIndex: f5});
		module.start = f6;
		module.tableMin = 3;
		module.tableElements.push(f1);
		module.tableElements.push(f3);
		module.tableElements.push(f5);
		var removed = compiler.backend.wasm.lower.WasmOptimizer.foldIdenticalFunctions(module,
			new std.bytes.BytesBuffer());
		if (removed != 3 || module.functions.length != 4)
			throw 'Wasm ICF expected removed=3 remaining=4, got removed=$removed remaining=${module.functions.length}';
		if (module.tableElements.length != 3
			|| module.tableElements[0] != 0
			|| module.tableElements[1] != 1
			|| module.tableElements[2] != 2)
			throw 'Wasm ICF tableElements remap mismatch: ${module.tableElements}';
		if (module.exports[0].functionIndex != 1 || module.exports[1].functionIndex != 2)
			throw 'Wasm ICF export remap mismatch: ${module.exports}';
		if (module.start != 3)
			throw 'Wasm ICF start remap mismatch: ${module.start}';
		switch module.functions[2].body[1] {
			case Call(2):
			case other: throw 'Wasm ICF self-call remap mismatch: $other';
		}
		switch module.functions[3].body[1] {
			case Call(1):
			case other: throw 'Wasm ICF start-call remap mismatch: $other';
		}
		WasmEncoder.encode(module);
		// Ensure f2/f4 remained callable valid targets after remapping.
		if (f2 == f3 || f4 == f5)
			throw "Wasm ICF test setup error";
	}

	static function containsBytes(bytes:std.bytes.Bytes, value:String):Bool {
		var wanted = std.bytes.Bytes.ofString(value);
		for (start in 0...bytes.length - wanted.length + 1) {
			var found = true;
			for (offset in 0...wanted.length)
				if (bytes.get(start + offset) != wanted.get(offset)) {
					found = false;
					break;
				}
			if (found)
				return true;
		}
		return false;
	}

	static function hasSection(bytes:std.bytes.Bytes, wanted:Int):Bool {
		var offset = 8;
		while (offset < bytes.length) {
			var id = bytes.get(offset++), size = 0, shift = 0, byte:Int;
			do {
				byte = bytes.get(offset++);
				size |= (byte & 0x7f) << shift;
				shift += 7;
			} while (byte & 0x80 != 0);
			if (id == wanted)
				return true;
			offset += size;
		}
		return false;
	}
}
