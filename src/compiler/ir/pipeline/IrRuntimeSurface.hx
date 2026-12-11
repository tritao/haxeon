package compiler.ir.pipeline;

import compiler.core.StdlibNames;

import compiler.core.InternalError;
import compiler.ir.analysis.IrExactTypeFacts;
import compiler.ir.gen.IrGenerator;
import compiler.ir.model.Ir.IrNative;
import compiler.ir.model.Ir.IrProgram;
import compiler.ir.model.Ir.IrType;
import compiler.ir.model.IrArrayNatives;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrBodyBuilder;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrDeclarationEquality;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrInstructionBuilder.IrInstructions;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrTypeTools;
import compiler.ir.passes.arrays.IrArrayFactory;
import compiler.ir.passes.enums.IrEnumRuntimeSpecializations;
import compiler.ir.reuse.IrWalkTables;
import compiler.runtime.RuntimeType;

/**
 * Selects the runtime surface required by an assembled IR program: lowers C native calls,
 * materializes concrete enums, declares required runtime natives (core, array, string, map), and
 * synthesizes the `__entry` function.
 */
class IrRuntimeSurface {
	/**
	 * Whole-program runtime surface summary (flags, string fast paths, map helpers, and C-native-calling functions),
	 * memoized across builds by `IrRuntimeNeeds` so unchanged functions are not decoded from the query store.
	 */
	@:processWide("a step's declaration, only ever read")
	public static final NEEDS_STEP = compiler.ir.reuse.IrStageMemos.IrStepKey.withValues("runtime-surface-needs",
		IrRuntimeNeeds.same, IrProgramAssembler.RUNTIME_NEEDS,
		new compiler.ir.reuse.IrStageMemos.IrResultCodec<IrRuntimeSurfaceSummary>((summary, _, output) -> {
			output.int(summary.flags);
			output.count(summary.fastPaths.length);
			for (name in summary.fastPaths)
				output.text(name);
			output.count(summary.maps.length);
			for (name in summary.maps)
				output.text(name);
			output.count(summary.cNativeFunctions.length);
			for (name in summary.cNativeFunctions)
				output.text(name);
		}, (_, input) -> {
		var flags = input.int(),
			fastPaths = [for (_ in 0...input.count()) input.text()],
			maps = [for (_ in 0...input.count()) input.text()],
			cNativeFunctions = [for (_ in 0...input.count()) input.text()];
		new IrRuntimeSurfaceSummary(flags, fastPaths, maps, cNativeFunctions);
	}));
	/**
	 * The runtime surface of an assembled program: the runtime natives its calls need, the C native calls, the concrete enums, the
	 * entry function that runs the static initializers and main, and the program itself (the `runtime-surface` stage of
	 * `IrPipeline.assembly`).
	 */
	public static function finish(assembly:IrAssembly, context:IrPipelineContext):IrProgram {
		var generator = assembly.generator,
			allFunctions = assembly.functions,
			natives = assembly.natives,
			objects = assembly.objects,
			interfaces = assembly.interfaces,
			enums = assembly.enums,
			staticFields = assembly.staticFields,
			cNatives = assembly.cNatives,
			entryPoint = context.entryPoint,
			staticInitializers = context.staticInitializers,
			removedByPrune = context.pruned,
			reachedNativesAfterPrune = assembly.reachedNatives;
		var hasInit = staticInitializers != null && Lambda.exists(staticInitializers, fn -> fn.name == "__init");
		var stageMemos = context.stageMemos,
			cache = stageMemos != null && !stageMemos.checks && context.unreachedBodies.length == 0
				? stageMemos.runtimeSurfaceCache : null;
		if (cache != null && stageMemos != null
			&& cache.rollbacks == stageMemos.database.rollbacks
			&& cache.entryPoint == entryPoint
			&& cache.hasInit == hasInit
			&& cache.unreachedBodiesEmpty
			&& cache.functionsIn.length == allFunctions.length
			&& IrDeclarationEquality.sameObjects(cache.objectsIn, objects ?? [])
			&& IrDeclarationEquality.sameInterfaces(cache.interfacesIn, interfaces ?? [])
			&& IrDeclarationEquality.sameEnums(cache.enumsIn, enums ?? [])
			&& IrDeclarationEquality.sameStaticFields(cache.staticsIn, staticFields ?? [])
			&& IrDeclarationEquality.sameNatives(cache.nativesIn, natives ?? [])
			&& IrDeclarationEquality.sameCNatives(cache.cNativesIn, cNatives ?? [])) {
			var ok = true, dirty:Null<Array<Int>> = null;
			for (i in 0...allFunctions.length) {
				var fn = allFunctions[i], prev = cache.functionsIn[i];
				if (fn != prev) {
					if (fn.symbol.functionKey() != prev.symbol.functionKey()
						|| (cache.sensitiveEntryNames.exists(fn.name) && !IrWalkTables.sameSignature(fn, prev))
						|| cache.cNativeCallerNames.exists(fn.name)
						|| !IrRuntimeNeeds.same(IrRuntimeNeeds.of(fn, null), IrRuntimeNeeds.of(prev, null))
						|| !IrEnumRuntimeSpecializations.sameFunctionMentions(fn, prev)) {
						ok = false;
						break;
					}
					if (dirty == null)
						dirty = [];
					dirty.push(i);
				}
			}
			if (ok) {
				var outProgram = new IrProgram("__entry");
				outProgram.prunedFunctions = removedByPrune;
				outProgram.stubbedFunctions = context.stubbed;
				outProgram.uninitializedGlobals = context.uninitialized;
				outProgram.reachedNatives = reachedNativesAfterPrune;
				outProgram.createdClasses = assembly.dispatchWalk == null ? null : assembly.dispatchWalk.createdClasses;
				outProgram.objects = objects == null ? [] : objects;
				var classIds = context.classIds;
				if (classIds != null)
					outProgram.classIds = classIds;
				outProgram.cNatives = cNatives == null ? [] : cNatives;
				outProgram.interfaces = interfaces == null ? [] : interfaces;
				outProgram.staticFields = staticFields == null ? [] : staticFields;
				outProgram.enums = cache.enumsOut.copy();
				outProgram.natives = cache.nativesOut.copy();
				// A function that changed passes through as it is. Its cached input and output change together: a later build that
				// finds the new input unchanged takes its output from the cache.
				if (dirty != null)
					for (idx in dirty) {
						cache.functionsIn[idx] = allFunctions[idx];
						cache.functionsOut[idx] = allFunctions[idx];
					}
				outProgram.functions = cache.functionsOut.copy();
				var derivedKind = stageMemos.sharedStage("ir-derived", true).functions,
					db = stageMemos.database;
				if (cache.entryDerivedSlot >= 0)
					derivedKind.hold(db, cache.entryDerivedSlot);
				for (slot in cache.cNativeDerivedSlots)
					derivedKind.hold(db, slot);
				stageMemos.stageFacts.markStageLive(db, "runtime-surface:helpers");
				compiler.ir.model.IrProgramIndex.of(outProgram).adopt(assembly.index);
				return outProgram;
			}
		}
		var functionsInputCopy = stageMemos != null && !stageMemos.checks && context.unreachedBodies.length == 0
			? allFunctions.copy() : null;
		var cNativeCallerNames:Map<String, Bool> = [], cNativeRewritten:Array<IrFunction> = [];
		var program = new IrProgram("__entry");
		var stringFastPathNames:Map<String, Bool> = [],
			mapRuntimeNames:Map<String, Bool> = [];
		program.prunedFunctions = removedByPrune;
		program.stubbedFunctions = context.stubbed;
		program.uninitializedGlobals = context.uninitialized;
		program.reachedNatives = reachedNativesAfterPrune;
		program.createdClasses = assembly.dispatchWalk == null ? null : assembly.dispatchWalk.createdClasses;
		program.objects = objects == null ? [] : objects;
		var classIds = context.classIds;
		if (classIds != null)
			program.classIds = classIds;
		program.cNatives = cNatives == null ? [] : cNatives;
		var cNativeNames:Map<String, Bool> = [for (native in program.cNatives) native.name => true];
		// A call reaches a runtime native by its symbol, whatever it was declared as (a std extern has its own name).
		var runtimeSymbols:Map<String, String> = [
			for (native in program.natives)
				if (native.symbol != native.name)
				native.name => native.symbol
		];
		var builder = context.passScratch.bodyBuilder;
		// What a call of each name needs in this program, worked out once.
		var callNeeds:Map<String, IrRuntimeNeeds> = [];
		function callOf(declared:String):IrRuntimeNeeds {
			var call = callNeeds.get(declared);
			if (call == null) {
				call = IrRuntimeNeeds.ofCall(cNativeNames.exists(declared), runtimeSymbols.get(declared) ?? declared);
				callNeeds.set(declared, call);
			}
			return call;
		}
		// The natives a call is read against, by generation: a function's needs are read again only when they change.
		var bindings = [for (name => symbol in runtimeSymbols) name + "=" + symbol];
		bindings.sort(Reflect.compare);
		var givenNatives = [for (native in program.cNatives) native.name].concat(bindings);
		var nativesGeneration = stageMemos == null ? -1 : stageMemos.runtimeNatives(givenNatives.join("\n"));
		// What a function needs of the runtime surface.
		var needFlags = 0;
		inline function take(needs:IrRuntimeNeeds):Void {
			needFlags |= needs.flags;
			if (needs.fastPaths.length > 0)
				for (name in needs.fastPaths)
					stringFastPathNames.set(name, true);
			if (needs.maps.length > 0)
				for (name in needs.maps)
					mapRuntimeNames.set(name, true);
		}
		var cNativeHelpers:Null<compiler.ir.pipeline.IrDerivedHelpers> = null;
		function rewriteCNativeAt(index:Int):Void {
			var fn = allFunctions[index];
			if (allFunctions == assembly.functions)
				allFunctions = allFunctions.copy();
			cNativeCallerNames.set(fn.name, true);
			if (stageMemos == null)
				allFunctions[index] = cNativeCalls(fn.encodedBody(), cNativeNames, builder);
			else {
				if (cNativeHelpers == null) {
					cNativeHelpers = new compiler.ir.pipeline.IrDerivedHelpers("runtime-surface", stageMemos);
					cNativeHelpers.print = (_, name) -> cNativeNames.exists(name) ? "c-native" : "";
				}
				var calls = IrRuntimeNeeds.of(fn, stageMemos).calls;
				var rewritten = cNativeHelpers.make(fn.name, reader -> {
					for (callee in calls)
						reader.read(0, callee);
					return cNativeCalls(fn.encodedBody(), cNativeNames, builder);
				}, fn.version);
				allFunctions[index] = rewritten;
				cNativeRewritten.push(rewritten);
			}
		}
		if (stageMemos != null && context.unreachedBodies.length == 0) {
			var walk = NEEDS_STEP.of(stageMemos),
				walkProgram = new IrProgram("__entry");
			walkProgram.cNatives = program.cNatives;
			var summary = walk.kept(stageMemos.database, walkProgram, allFunctions, givenNatives, [],
				fn -> IrRuntimeNeeds.of(fn, stageMemos));
			if (summary == null) {
				walk.begin(stageMemos.database);
				var cNativeSet:Array<String> = [];
				for (index in 0...allFunctions.length) {
					var fn = allFunctions[index],
						whole = walk.summary(fn).resolve(nativesGeneration, callOf);
					take(whole);
					if (whole.flags & IrRuntimeNeeds.C_NATIVES != 0 && program.cNatives.length > 0)
						cNativeSet.push(fn.name);
				}
				var fastPaths = [for (name in stringFastPathNames.keys()) name];
				fastPaths.sort(Reflect.compare);
				var maps = [for (name in mapRuntimeNames.keys()) name];
				maps.sort(Reflect.compare);
				summary = new IrRuntimeSurfaceSummary(needFlags, fastPaths, maps, cNativeSet);
				walk.end(stageMemos.database, summary);
			} else {
				needFlags = summary.flags;
				for (name in summary.fastPaths)
					stringFastPathNames.set(name, true);
				for (name in summary.maps)
					mapRuntimeNames.set(name, true);
			}
			if (summary.cNativeFunctions.length > 0 && program.cNatives.length > 0) {
				var cSet:Map<String, Bool> = [for (name in summary.cNativeFunctions) name => true];
				for (index in 0...allFunctions.length)
					if (cSet.exists(allFunctions[index].name))
						rewriteCNativeAt(index);
			}
		} else {
			// What a function needs: its own and its calls', read as this program's natives; the flags of all of them.
			function takeFunction(fn:IrFunction):Int {
				if (stageMemos == null || fn.version == 0) {
					var body = fn.encodedBody(), flags = 0;
					for (block in 0...body.blockCount()) {
						var row = body.firstRow(block);
						while (row >= 0) {
							switch body.opcode(row) {
								case IrOpcode.Call:
									var needs = callOf(body.symbol(row).name);
									flags |= needs.flags;
									take(needs);
								case IrOpcode.IteratorNext if (IrTypeTools.isDynamic(body.valueType(body.output(row)))):
									flags |= IrRuntimeNeeds.ARRAY | IrRuntimeNeeds.ANY_ARRAY;
								case IrOpcode.Unreachable:
									flags |= IrRuntimeNeeds.UNREACHABLE;
								default:
							}
							row = body.nextRow(row);
						}
					}
					needFlags |= flags;
					return flags;
				}
				var whole = IrRuntimeNeeds.of(fn, stageMemos).resolve(nativesGeneration, callOf);
				take(whole);
				return whole.flags;
			}
			for (index in 0...allFunctions.length) {
				var fn = allFunctions[index], flags = takeFunction(fn);
				if (flags & IrRuntimeNeeds.C_NATIVES != 0 && program.cNatives.length > 0)
					rewriteCNativeAt(index);
			}
			// A live layout's natives come before every function slot, so its runtime surface is what the declared program needs: a
			// function a later edit reaches then calls only natives the running module has. What C natives a body calls is its own.
			for (fn in context.unreachedBodies)
				takeFunction(fn);
		}
		program.interfaces = interfaces == null ? [] : interfaces;
		compiler.ir.model.IrProgramIndex.of(program).adopt(assembly.index);
		program.enums = IrEnumRuntimeSpecializations.materialize(enums == null ? [] : enums, allFunctions,
			objects == null ? [] : objects,
			staticFields == null ? [] : staticFields, natives == null ? [] : natives,
			interfaces == null ? [] : interfaces, cNatives == null ? [] : cNatives,
			IrProgramAssembler.RUNTIME_MENTIONS, stageMemos);
		program.staticFields = staticFields == null ? [] : staticFields;
		var needsStringRuntime = needFlags & IrRuntimeNeeds.STRING != 0;
		declareCoreNatives(program, natives, needFlags);
		if (needFlags & IrRuntimeNeeds.ARRAY != 0)
			ensureArrayRuntime(program, needFlags & IrRuntimeNeeds.TYPED_REF_ARRAY != 0,
				needFlags & IrRuntimeNeeds.ARRAY_CAST != 0, needFlags & IrRuntimeNeeds.ANY_ARRAY != 0);
		declareStringFastPaths(program, natives, stringFastPathNames);
		if (needsStringRuntime)
			program.natives.push({
				name: "__string_concat",
				library: "haxeon_runtime",
				symbol: "__string_concat",
				arguments: [Bytes, Bytes],
				result: Bytes
			});
		declareMapNatives(program, generator, mapRuntimeNames);
		if (needsStringRuntime)
			declareStringOperations(program);
		if (natives != null)
			for (native in natives)
				program.natives.push(native);
		for (fn in allFunctions)
			program.functions.push(fn);
		var entryFn = synthesizeEntry(allFunctions, entryPoint, staticInitializers, stageMemos);
		program.functions.push(entryFn);
		if (functionsInputCopy != null && stageMemos != null && !stageMemos.checks
			&& context.unreachedBodies.length == 0) {
			var sensitiveEntryNames:Map<String, Bool> = [
				(entryPoint == null ? "main" : entryPoint) => true,
				"Main.main" => true,
				StdlibNames.RUNTIME_ERROR_INSTALL => true
			];
			var derivedQueries = stageMemos.sharedStage("ir-derived", true),
				derivedKind = derivedQueries.functions,
				cNativeDerivedSlots:Array<Int> = [];
			for (fn in cNativeRewritten) {
				var slot = derivedKind.slotOf(derivedQueries.sharedKey("runtime-surface", fn.symbol.functionKey()));
				if (slot >= 0)
					cNativeDerivedSlots.push(slot);
			}
			var entryDerivedSlot = derivedKind.slotOf(derivedQueries.sharedKey("runtime-surface",
				entryFn.symbol.functionKey()));
			stageMemos.runtimeSurfaceCache = {
				rollbacks: stageMemos.database.rollbacks,
				entryPoint: entryPoint,
				hasInit: hasInit,
				unreachedBodiesEmpty: true,
				objectsIn: (objects ?? []).copy(),
				interfacesIn: (interfaces ?? []).copy(),
				enumsIn: (enums ?? []).copy(),
				staticsIn: (staticFields ?? []).copy(),
				nativesIn: (natives ?? []).copy(),
				cNativesIn: (cNatives ?? []).copy(),
				functionsIn: functionsInputCopy,
				sensitiveEntryNames: sensitiveEntryNames,
				cNativeCallerNames: cNativeCallerNames,
				cNativeDerivedSlots: cNativeDerivedSlots,
				entryDerivedSlot: entryDerivedSlot,
				enumsOut: program.enums.copy(),
				nativesOut: program.natives.copy(),
				functionsOut: program.functions.copy()
			};
		}
		return program;
	}

	static function declareCoreNatives(program:IrProgram, natives:Null<Array<IrNative>>, needFlags:Int):Void {
		program.natives.push({
			name: "__exit",
			library: "std",
			symbol: "sys_exit",
			arguments: [I32],
			result: Void
		});
		// A loop over a map whose entries moved translates its position and end through its walk record (ADR 0029).
		if (needFlags & IrRuntimeNeeds.MAP_WALK != 0 && !hasNative(natives, RuntimeType.WALK_TRANSLATE)) {
			program.natives.push({
				name: RuntimeType.WALK_TRANSLATE,
				library: "haxeon_runtime",
				symbol: RuntimeType.WALK_TRANSLATE,
				arguments: [Abstract(RuntimeType.MAP_WALK), I32],
				result: I32
			});
			program.natives.push({
				name: RuntimeType.WALK_SUCCESSOR,
				library: "haxeon_runtime",
				symbol: RuntimeType.WALK_SUCCESSOR,
				arguments: [Abstract(RuntimeType.MAP_WALK)],
				result: Abstract(RuntimeType.MAP_WALK)
			});
		}
		if (needFlags & IrRuntimeNeeds.UNREACHABLE != 0 && !hasNative(natives, "__unreachable"))
			program.natives.push({
				name: "__unreachable",
				library: "haxeon_runtime",
				symbol: "__unreachable",
				arguments: [],
				result: Void
			});
		// IR passes emit dynamic equality (`IrValueDynamicDispatch`, `IrEnumDynamicDispatch`) where no typed code declared it.
		if (needFlags & IrRuntimeNeeds.DYNAMIC_EQUALITY != 0 && !hasNative(natives, "__dynamic_equal"))
			program.natives.push({
				name: "__dynamic_equal",
				library: "haxeon_runtime",
				symbol: "__dynamic_equal",
				arguments: [Dyn, Dyn],
				result: Bool
			});
		// A sized integer boxes with its width (`IrInstructions.toDynSized`).
		if (needFlags & IrRuntimeNeeds.SIZED_BOX != 0)
			IrInstructions.declareSizedBoxes(program.natives);
		if (needFlags & IrRuntimeNeeds.RUNTIME_FAIL != 0
			&& !hasNative(natives, compiler.ir.names.IrRuntimeFailure.NAME))
			compiler.ir.names.IrRuntimeFailure.declare(program.natives);
		if (needFlags & IrRuntimeNeeds.DYNAMIC_OBJECT_TYPE_ID != 0 && !hasNative(natives, "__dynamic_object_type_id"))
			program.natives.push({
				name: "__dynamic_object_type_id",
				library: "haxeon_runtime",
				symbol: "__dynamic_object_type_id",
				arguments: [Dyn],
				result: I32
			});
		if (needFlags & IrRuntimeNeeds.EXCEPTION != 0)
			program.natives.push({
				name: "__exception_matches",
				library: "haxeon_runtime",
				symbol: "__exception_matches",
				arguments: [Dyn, TypeRef],
				result: Bool
			});
		if (needFlags & IrRuntimeNeeds.TYPE_TEST != 0)
			program.natives.push({
				name: "__std_is_of_type",
				library: "haxeon_runtime",
				symbol: "__std_is_of_type",
				arguments: [Dyn, TypeRef],
				result: Bool
			});
		if (needFlags & IrRuntimeNeeds.CLOSURE_TYPE_TEST != 0)
			program.natives.push({
				name: "__closure_is_of_type",
				library: "haxeon_runtime",
				symbol: "__closure_is_of_type",
				arguments: [Dyn, TypeRef],
				result: Bool
			});
		if (needFlags & IrRuntimeNeeds.EXACT_TYPE_TEST != 0 && !hasNative(natives, "__std_is_exact_type"))
			program.natives.push({
				name: "__std_is_exact_type",
				library: "haxeon_runtime",
				symbol: "__std_is_exact_type",
				arguments: [Dyn, TypeRef],
				result: Bool
			});
		// HashLink lowers the exact object test inline; the Wasm targets, which have no virtuals, call __std_is_exact_type.
		if (needFlags & IrRuntimeNeeds.OBJECT_EXACT_TYPE_TEST != 0 && !hasNative(natives, IrExactTypeFacts.TEST))
			program.natives.push({
				name: IrExactTypeFacts.TEST,
				library: "haxeon_runtime",
				symbol: "__std_is_exact_type",
				arguments: [Dyn, TypeRef],
				result: Bool
			});
	}

	static function declareStringFastPaths(program:IrProgram, natives:Null<Array<IrNative>>,
			stringFastPathNames:Map<String, Bool>):Void {
		var fastPathNames = [for (name in stringFastPathNames.keys()) name];
		fastPathNames.sort(Reflect.compare);
		for (name in fastPathNames)
			if (!hasNative(natives, name)) {
				var operands = name == "__string_from_int" ? [I32] : name == "__string_from_f64"
					? [F64] : [
						for (_ in 0...(Std.parseInt(name.substr("__string_concat".length))
							?? throw new InternalError('No arity in $name'))) Bytes
					];
				program.natives.push({
					name: name,
					library: "haxeon_runtime",
					symbol: name,
					arguments: operands,
					result: Bytes
				});
			}
	}

	static function declareMapNatives(program:IrProgram, generator:IrGenerator,
			mapRuntimeNames:Map<String, Bool>):Void {
		var mapNames = [for (name in mapRuntimeNames.keys()) name];
		mapNames.sort(Reflect.compare);
		for (mapName in mapNames) {
			var valueType = RuntimeType.mapValueType(mapName);
			var isReferenceMap = StringTools.endsWith(mapName, "_ref");
			if (valueType == null && !isReferenceMap)
				throw new InternalError('Unknown compiler map ABI "$mapName"');
			var keyType = RuntimeType.mapKeyType(mapName);
			if (keyType == null)
				throw new InternalError('Unknown compiler map key ABI "$mapName"');
			var mapType:IrType = Abstract(mapName);
			var keyIrType = generator.lowerType(keyType);
			var valueIrType:IrType = Dyn;
			if (!isReferenceMap) {
				if (valueType == null)
					throw new InternalError('Unknown compiler map ABI "$mapName"');
				valueIrType = generator.lowerType(valueType);
			}
			program.natives.push({
				name: '__${mapName}_alloc',
				library: "haxeon_runtime",
				symbol: '__${mapName}_alloc',
				arguments: [],
				result: mapType
			});
			program.natives.push({
				name: '__${mapName}_set',
				library: "haxeon_runtime",
				symbol: '__${mapName}_set',
				arguments: [mapType, keyIrType, valueIrType],
				result: Void
			});
			program.natives.push({
				name: '__${mapName}_exists',
				library: "haxeon_runtime",
				symbol: '__${mapName}_exists',
				arguments: [mapType, keyIrType],
				result: Bool
			});
			// The value at an entry's position: one `index` found, or one a walk's `next` gave.
			program.natives.push({
				name: '__${mapName}_value',
				library: "haxeon_runtime",
				symbol: '__${mapName}_value',
				arguments: [mapType, I32],
				result: valueIrType
			});
			if (RuntimeType.hasScalarValues(mapName))
				program.natives.push({
					name: '__${mapName}_index',
					library: "haxeon_runtime",
					symbol: '__${mapName}_index',
					arguments: [mapType, keyIrType],
					result: I32
				});
			else
				program.natives.push({
					name: '__${mapName}_get',
					library: "haxeon_runtime",
					symbol: '__${mapName}_get',
					arguments: [mapType, keyIrType],
					result: Dyn
				});
			program.natives.push({
				name: '__${mapName}_keys',
				library: "haxeon_runtime",
				symbol: '__${mapName}_keys',
				arguments: [mapType],
				result: Array(keyIrType)
			});
			program.natives.push({
				name: '__${mapName}_values',
				library: "haxeon_runtime",
				symbol: '__${mapName}_values',
				arguments: [mapType],
				result: Array(valueIrType)
			});
			program.natives.push({
				name: '__${mapName}_remove',
				library: "haxeon_runtime",
				symbol: '__${mapName}_remove',
				arguments: [mapType, keyIrType],
				result: Bool
			});
			program.natives.push({
				name: '__${mapName}_clear',
				library: "haxeon_runtime",
				symbol: '__${mapName}_clear',
				arguments: [mapType],
				result: Void
			});
			program.natives.push({
				name: '__${mapName}_copy',
				library: "haxeon_runtime",
				symbol: '__${mapName}_copy',
				arguments: [mapType],
				result: mapType
			});
			program.natives.push({
				name: '__${mapName}_size',
				library: "haxeon_runtime",
				symbol: '__${mapName}_size',
				arguments: [mapType],
				result: I32
			});
			// A loop's walk over the entries in place: the walk record and the end once, then each next position and the key
			// there.
			program.natives.push({
				name: '__${mapName}_walk',
				library: "haxeon_runtime",
				symbol: '__${mapName}_walk',
				arguments: [mapType],
				result: Abstract(RuntimeType.MAP_WALK)
			});
			program.natives.push({
				name: '__${mapName}_end',
				library: "haxeon_runtime",
				symbol: '__${mapName}_end',
				arguments: [mapType],
				result: I32
			});
			program.natives.push({
				name: '__${mapName}_next',
				library: "haxeon_runtime",
				symbol: '__${mapName}_next',
				arguments: [mapType, Abstract(RuntimeType.MAP_WALK), I32, I32],
				result: I32
			});
			program.natives.push({
				name: '__${mapName}_key',
				library: "haxeon_runtime",
				symbol: '__${mapName}_key',
				arguments: [mapType, I32],
				result: keyIrType
			});
		}
	}

	static function declareStringOperations(program:IrProgram):Void {
		program.natives.push({
			name: "__string_length",
			library: "haxeon_runtime",
			symbol: "__string_length",
			arguments: [Bytes],
			result: I32
		});
		program.natives.push({
			name: "__string_equal",
			library: "haxeon_runtime",
			symbol: "__string_equal",
			arguments: [Bytes, Bytes],
			result: Bool
		});
		program.natives.push({
			name: "__string_hash",
			library: "haxeon_runtime",
			symbol: "__string_hash",
			arguments: [Bytes],
			result: I32
		});
		program.natives.push({
			name: "__string_index_of",
			library: "haxeon_runtime",
			symbol: "__string_index_of",
			arguments: [Bytes, Bytes],
			result: I32
		});
		program.natives.push({
			name: "__string_substring",
			library: "haxeon_runtime",
			symbol: "__string_substring",
			arguments: [Bytes, I32, I32],
			result: Bytes
		});
		program.natives.push({
			name: "__string_from_char_code",
			library: "haxeon_runtime",
			symbol: "__string_from_char_code",
			arguments: [I32],
			result: Bytes
		});
		program.natives.push({
			name: "__string_char_at",
			library: "haxeon_runtime",
			symbol: "__string_char_at",
			arguments: [Bytes, I32],
			result: Bytes
		});
		program.natives.push({
			name: "__string_char_code_at",
			library: "haxeon_runtime",
			symbol: "__string_char_code_at",
			arguments: [Bytes, I32],
			result: I32
		});
	}

	static function synthesizeEntry(allFunctions:Array<IrFunction>, entryPoint:Null<String>,
			staticInitializers:Null<Array<IrFunction>>,
			stageMemos:Null<compiler.ir.reuse.IrStageMemos>):IrFunction {
		var mainFunction:Null<IrFunction> = null;
		for (fn in allFunctions)
			if (entryPoint == null ? (fn.name == "main" || fn.name == "Main.main") : fn.name == entryPoint)
				mainFunction = fn;
		if (mainFunction == null)
			throw new InternalError('IR program has no executable entry point "${entryPoint == null ? "main" : entryPoint}"');
		var hasInit = staticInitializers != null && Lambda.exists(staticInitializers, fn -> fn.name == "__init");
		var hasRuntimeErrorInstall = Lambda.exists(allFunctions, fn -> fn.name == StdlibNames.RUNTIME_ERROR_INSTALL);
		function makeEntry():IrFunction {
			var entry = new IrBuilder();
			// First, so a failed runtime check anywhere after, initialization included, throws a `RuntimeError` (ADR 0033).
			if (hasRuntimeErrorInstall)
				entry.call(StdlibNames.RUNTIME_ERROR_INSTALL, [], Void);
			// The initializers can be a live build's field migrations alone, with no static initialization to run (`__init`).
			if (hasInit)
				entry.call("__init", [], Void);
			var result = entry.call(mainFunction.name, [], mainFunction.result);
			if ((switch (mainFunction.result) {
				case I32: true;
				default: false;
			}))
				result = entry.call("__exit", [result], Void);
			entry.returnValue(result);
			return entry.finish("__entry", Void, Ordinary);
		}
		if (stageMemos == null)
			return makeEntry();
		var entryHelper = new compiler.ir.pipeline.IrDerivedHelpers("runtime-surface", stageMemos);
		var entrySpec = (hasRuntimeErrorInstall ? "1:" : "0:") + (hasInit ? "1:" : "0:") + mainFunction.name + ":"
			+ compiler.ir.model.IrTypeIdentity.text(mainFunction.result);
		entryHelper.print = (_, _) -> entrySpec;
		return entryHelper.make("__entry", reader -> {
			reader.read(1, "__entry");
			return makeEntry();
		});
	}

	/** `body`'s function with its calls of C natives (`names`) made C native calls: in place, or on a copy when a cache holds the body. */
	static function cNativeCalls(body:IrBody, names:Map<String, Bool>, builder:IrBodyBuilder):IrFunction {
		var edited = body.forEditing(builder);
		for (block in 0...edited.blockCount()) {
			var row = edited.firstRow(block);
			while (row >= 0) {
				if (edited.opcode(row) == IrOpcode.Call && names.exists(edited.symbol(row).name))
					edited.setOperation(row, IrOpcode.CNativeCall, edited.aux(row));
				row = edited.nextRow(row);
			}
		}
		return IrFunction.ofOwnedBody(edited);
	}

	/** Add the concrete storage operations required by dynamic array views. */
	public static function ensureArrayRuntime(program:IrProgram, needsTypedRefArrayRuntime:Bool,
			needsArrayCastRuntime:Bool, needsAnyArrayRuntime:Bool):Void {
		var existing:Map<String, Bool> = [for (native in program.natives) native.name => true],
			before = program.natives.length;
		for (kind in IrArrayNatives.KINDS) {
			var name = "__array_alloc_" + kind.name;
			program.natives.push({
				name: name,
				library: "haxeon_runtime",
				symbol: name,
				arguments: [I32],
				result: Array(kind.type)
			});
		}
		if (needsTypedRefArrayRuntime)
			program.natives.push({
				name: "__array_alloc_typed_ref",
				library: "haxeon_runtime",
				symbol: "__array_alloc_typed_ref",
				arguments: [I32, TypeRef],
				result: Array(Dyn)
			});
		if (needsArrayCastRuntime)
			program.natives.push({
				name: "__array_check_cast",
				library: "haxeon_runtime",
				symbol: "__array_check_cast",
				arguments: [Array(Dyn), TypeRef],
				result: Array(Dyn)
			});
		var arrayKinds = IrArrayNatives.KINDS.copy();
		// Array<Dynamic> views may alias any storage; emitted for targets with exact array storage.
		if (needsAnyArrayRuntime) {
			arrayKinds.push({name: "any", type: Dyn});
			program.natives.push({
				name: "__array_get_any",
				library: "haxeon_runtime",
				symbol: "__array_get_any",
				arguments: [Array(Dyn), I32],
				result: Dyn
			});
			program.natives.push({
				name: "__array_remove_at_any",
				library: "haxeon_runtime",
				symbol: "__array_remove_at_any",
				arguments: [Array(Dyn), I32],
				result: Void
			});
			program.natives.push({
				name: "__array_set_any",
				library: "haxeon_runtime",
				symbol: "__array_set_any",
				arguments: [Array(Dyn), I32, Dyn],
				result: Void
			});
		}
		for (entry in arrayKinds) {
			// A value passes in its compute type; a sized integer element is stored at its own width.
			var arrayType:IrType = Array(entry.type), value = IrTypeTools.valueType(entry.type);
			program.natives.push({
				name: '__array_copy_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_copy_${entry.name}',
				arguments: [arrayType],
				result: arrayType
			});
			if (entry.name == "bytes")
				program.natives.push({
					name: "__array_join_bytes",
					library: "haxeon_runtime",
					symbol: "__array_join_bytes",
					arguments: [arrayType, Bytes],
					result: Bytes
				});
			program.natives.push({
				name: '__array_concat_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_concat_${entry.name}',
				arguments: [arrayType, arrayType],
				result: arrayType
			});
			program.natives.push({
				name: '__array_slice_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_slice_${entry.name}',
				arguments: [arrayType, I32, I32],
				result: arrayType
			});
			program.natives.push({
				name: '__array_splice_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_splice_${entry.name}',
				arguments: [arrayType, I32, I32],
				result: arrayType
			});
			if (entry.name != "any")
				program.natives.push({
					name: '__array_index_of_${entry.name}',
					library: "haxeon_runtime",
					symbol: '__array_index_of_${entry.name}',
					arguments: [arrayType, value],
					result: I32
				});
			program.natives.push({
				name: '__array_push_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_push_${entry.name}',
				arguments: [arrayType, value],
				result: I32
			});
			program.natives.push({
				name: '__array_unshift_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_unshift_${entry.name}',
				arguments: [arrayType, value],
				result: I32
			});
			program.natives.push({
				name: '__array_insert_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_insert_${entry.name}',
				arguments: [arrayType, I32, value],
				result: Void
			});
			program.natives.push({
				name: '__array_pop_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_pop_${entry.name}',
				arguments: [arrayType],
				result: value
			});
			program.natives.push({
				name: '__array_shift_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_shift_${entry.name}',
				arguments: [arrayType],
				result: value
			});
			program.natives.push({
				name: '__array_resize_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_resize_${entry.name}',
				arguments: [arrayType, I32],
				result: Void
			});
			if (entry.name != "any")
				program.natives.push({
					name: '__array_remove_${entry.name}',
					library: "haxeon_runtime",
					symbol: '__array_remove_${entry.name}',
					arguments: [arrayType, value],
					result: Bool
				});
			program.natives.push({
				name: '__array_reverse_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_reverse_${entry.name}',
				arguments: [arrayType],
				result: Void
			});
		}
		var added = program.natives.splice(before, program.natives.length - before);
		for (native in added)
			if (!existing.exists(native.name)) {
				existing.set(native.name, true);
				program.natives.push(native);
			}
	}

	static function hasNative(natives:Null<Array<IrNative>>, name:String):Bool {
		if (natives == null)
			return false;
		for (native in natives)
			if (native.name == name)
				return true;
		return false;
	}
}

/**
 * What one function needs of the runtime surface (`IrRuntimeSurface.finish`): what its instructions need, and the functions it
 * calls by the names they were declared as, which `finish` reads as the program's natives (`ofCall`). It depends on the function's
 * body alone, so a session keeps it by the function, with the store (`RUNTIME_NEEDS`).
 */
class IrRuntimeNeeds {
	public static inline final EXCEPTION = 2;
	public static inline final TYPE_TEST = 4;
	public static inline final CLOSURE_TYPE_TEST = 8;
	public static inline final DYNAMIC_EQUALITY = 16;
	public static inline final DYNAMIC_OBJECT_TYPE_ID = 32;
	public static inline final EXACT_TYPE_TEST = 64;
	public static inline final OBJECT_EXACT_TYPE_TEST = 128;
	public static inline final ARRAY = 512;
	public static inline final TYPED_REF_ARRAY = 1024;
	public static inline final ARRAY_CAST = 2048;
	public static inline final ANY_ARRAY = 4096;
	public static inline final STRING = 8192;
	public static inline final UNREACHABLE = 16384;
	public static inline final C_NATIVES = 32768;
	public static inline final SIZED_BOX = 65536;
	public static inline final MAP_WALK = 131072;
	public static inline final RUNTIME_FAIL = 262144;

	public var flags(default, null) = 0;
	public final fastPaths:Array<String> = [];
	public final maps:Array<String> = [];

	/** The functions it calls, each once, by the names they were declared as. */
	public final calls:Array<String> = [];

	/** Its needs with its calls' (`resolve`), and the generation of the natives they were read against; -1 for none. */
	var resolved:Null<IrRuntimeNeeds> = null;

	var resolvedFor = -1;

	function new() {}

	/**
	 * Its needs with those of its calls, each read as the program's natives by `call` (`ofCall`). Worked out again only when the
	 * program's natives are another generation than they were last (`IrStageMemos.runtimeNatives`; -1, outside a session, every
	 * time), so a build reads the calls of the functions it changed, not the program's.
	 */
	public function resolve(natives:Int, call:String->IrRuntimeNeeds):IrRuntimeNeeds {
		var known = resolved;
		if (known != null && natives >= 0 && resolvedFor == natives)
			return known;
		var wholeFlags = flags;
		var extraFastPaths:Null<Array<String>> = null;
		var extraMaps:Null<Array<String>> = null;
		for (declared in calls) {
			var needs = call(declared);
			wholeFlags |= needs.flags;
			for (name in needs.fastPaths)
				if (!fastPaths.contains(name)) {
					if (extraFastPaths == null)
						extraFastPaths = fastPaths.copy();
					once(extraFastPaths, name);
				}
			for (name in needs.maps)
				if (!maps.contains(name)) {
					if (extraMaps == null)
						extraMaps = maps.copy();
					once(extraMaps, name);
				}
		}
		if (wholeFlags == flags && extraFastPaths == null && extraMaps == null) {
			resolved = this;
			resolvedFor = natives;
			return this;
		}
		var whole = new IrRuntimeNeeds();
		whole.flags = wholeFlags;
		for (name in (extraFastPaths ?? fastPaths))
			once(whole.fastPaths, name);
		for (name in (extraMaps ?? maps))
			once(whole.maps, name);
		resolved = whole;
		resolvedFor = natives;
		return whole;
	}

	/** What `fn` needs of the runtime: in a session kept by the function (`RUNTIME_NEEDS`), else read from its body now. */
	public static function of(fn:IrFunction, stageMemos:Null<compiler.ir.reuse.IrStageMemos>):IrRuntimeNeeds
		return stageMemos == null
			|| fn.version == 0 ? read(fn) : IrProgramAssembler.RUNTIME_NEEDS.of(stageMemos).made(fn, read);

	/**
		What a call needs that reaches the runtime native `name`, of a function that is a C native when `cNative`.
	**/
	public static function ofCall(cNative:Bool, name:String):IrRuntimeNeeds {
		var needs = new IrRuntimeNeeds(), flags = 0;
		if (cNative)
			flags |= C_NATIVES;
		if (name == "__exception_matches")
			flags |= EXCEPTION;
		if (name == "__std_is_of_type")
			flags |= TYPE_TEST;
		if (name == "__closure_is_of_type")
			flags |= CLOSURE_TYPE_TEST;
		if (name == "__dynamic_equal")
			flags |= DYNAMIC_EQUALITY;
		if (name == RuntimeType.WALK_TRANSLATE || name == RuntimeType.WALK_SUCCESSOR)
			flags |= MAP_WALK;
		if (name == "__dynamic_object_type_id")
			flags |= DYNAMIC_OBJECT_TYPE_ID;
		if (name == compiler.ir.names.IrRuntimeFailure.NAME)
			flags |= RUNTIME_FAIL;
		if (name == "__std_is_exact_type")
			flags |= EXACT_TYPE_TEST;
		if (StringTools.startsWith(name, IrInstructions.SIZED_BOX_PREFIX))
			flags |= SIZED_BOX;
		if (name == IrExactTypeFacts.TEST)
			flags |= OBJECT_EXACT_TYPE_TEST;
		if (name == IrArrayFactory.NAME || StringTools.startsWith(name, "__array_"))
			flags |= ARRAY;
		if (name == "__array_alloc_typed_ref")
			flags |= TYPED_REF_ARRAY;
		if (name == "__array_check_cast")
			flags |= ARRAY_CAST;
		if (StringTools.startsWith(name, "__array_") && StringTools.endsWith(name, "_any"))
			flags |= ANY_ARRAY;
		if (name == "__string_concat" || name == "__string_length" || name == "__string_equal"
			|| name == "__string_hash"
			|| name == "__string_index_of" || name == "__string_char_at"
			|| name == "__string_char_code_at"
			|| name == "__string_from_char_code" || name == "__string_substring"
			|| name == "__string_to_lower_case" || name == "__string_to_upper_case")
			flags |= STRING;
		if (name == "__string_from_int" || name == "__string_from_f64"
			|| StringTools.startsWith(name, "__string_concat") && name != "__string_concat")
			once(needs.fastPaths, name);
		if (StringTools.startsWith(name, "__map_")) {
			var operationStart = IrProgramDeclarations.lastUnderscore(name);
			if (operationStart > 0)
				once(needs.maps, name.substring(2, operationStart));
		}
		needs.flags = flags;
		return needs;
	}

	public static function same(left:IrRuntimeNeeds, right:IrRuntimeNeeds):Bool
		return left.flags == right.flags && left.calls.join(",") == right.calls.join(",");

	public static function write(needs:IrRuntimeNeeds, _:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.int(needs.flags);
		output.count(needs.calls.length);
		for (name in needs.calls)
			output.text(name);
	}

	public static function readStored(_:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):IrRuntimeNeeds {
		var needs = new IrRuntimeNeeds();
		needs.flags = input.int();
		for (_ in 0...input.count())
			needs.calls.push(input.text());
		return needs;
	}

	static function once(list:Array<String>, name:String):Void
		if (list.indexOf(name) < 0)
			list.push(name);

	static function read(fn:IrFunction):IrRuntimeNeeds {
		var body = fn.encodedBody(), needs = new IrRuntimeNeeds(), flags = 0;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					// A structure access tests its object's class wherever it is expanded (`IrStructureDemotion`).
					case IrOpcode.StructureGet, IrOpcode.StructureSet:
						flags |= OBJECT_EXACT_TYPE_TEST;
					case IrOpcode.Call:
						once(needs.calls, body.symbol(row).name);
					// Dynamic iterators read through the storage element type, like Array<Dynamic> reads.
					case IrOpcode.IteratorNext if (IrTypeTools.isDynamic(body.valueType(body.output(row)))):
						flags |= ARRAY | ANY_ARRAY;
					case IrOpcode.Unreachable:
						flags |= UNREACHABLE;
					default:
				}
				row = body.nextRow(row);
			}
		}
		needs.flags = flags;
		return needs;
	}
}

/** Memoized whole-program runtime surface summary (`IrRuntimeSurface.NEEDS_STEP`). */
class IrRuntimeSurfaceSummary {
	public final flags:Int;
	public final fastPaths:Array<String>;
	public final maps:Array<String>;
	public final cNativeFunctions:Array<String>;

	public function new(flags:Int, fastPaths:Array<String>, maps:Array<String>, cNativeFunctions:Array<String>) {
		this.flags = flags;
		this.fastPaths = fastPaths;
		this.maps = maps;
		this.cNativeFunctions = cNativeFunctions;
	}
}
