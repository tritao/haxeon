package compiler.ir.gen;

import compiler.core.Provides.ProviderOperation;
import compiler.core.StdlibNames;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrDeclarationEquality;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrProviders;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIds;
import compiler.ir.IrTypeTools;
import compiler.ir.analysis.IrEdges;
import compiler.ir.analysis.IrEdges.IrEdgeKind;
import compiler.ir.analysis.IrReachability.IrConstructed;
import compiler.ir.analysis.IrTypeAwareWalk;
import compiler.ir.passes.enums.IrEnumDynamicDispatch;
import compiler.ir.passes.objects.IrGenericOwnerErasure;
import compiler.ir.passes.objects.IrObjectReflection;
import compiler.ir.passes.objects.IrTypeDescriptors;
import compiler.ir.pipeline.ProgramFacts;
import compiler.ir.reuse.IrStageMemos;
import compiler.ir.reuse.IrWalkTables;
import compiler.types.TypedAst.TypedFunction;

/** Result of one on-demand IR generation walk (`IrDemandWalk.run`). */
typedef DemandWalkResult = {
	/** Symbol ids of all functions reached by the walk (their full IR bodies exist). */
	final reached:SymbolMap<Bool>;

	/** Declaration stubs emitted for `declarationOnly`, override-base, and (in live layouts) unreached declared methods. */
	final stubs:Array<IrFunction>;

	/** Symbol ids of `stubs`. */
	final stubSet:SymbolMap<Bool>;

	/** Functions whose IR bodies were newly lowered during this walk. */
	final loweredCount:Int;

	/** Functions whose IR bodies were skipped/deferred because the walk did not reach them. */
	final skippedCount:Int;

	/** Symbol ids of candidates skipped by the walk (neither reached nor stubbed), for `IrProgram.prunedFunctions`. */
	final skippedIds:SymbolMap<Bool>;

	/** Created classes, created type ids, dispatch sites, called natives, read globals, and string flag for O(1) warm reuse. */
	final createdClassIds:SymbolMap<Bool>;
	final created:Map<Int, Bool>;
	final seenSites:Map<Int, Bool>;
	final calledNatives:SymbolMap<Bool>;
	final seenGlobals:SymbolMap<Bool>;
	final stringUsed:Bool;

	/** Names of header-only deferred functions reached by this walk that must be retyped before lowering. */
	final missingBodies:Array<String>;

	/** Program index built for this walk (shared with `IrProgramAssembler` via `IrIndexTablesKept` or `adopt`). */
	final index:IrProgramIndex;
}

/**
 * Snapshot of a completed `IrDemandWalk` kept in `SessionScope` for O(changed) warm body-edit reuse: when a warm edit only
 * changes bodies of already-reached functions that drop no edge and add only edges already satisfied by this snapshot, the
 * reached set, stubs, and live unreached runtime needs are reused without re-walking the program or keeping `IrEdgeGivers`.
 */
class DemandIrSnapshot {
	public final entryPoint:Null<String>;
	public final exportedFunctions:Array<String>;
	public final declaredMethods:Bool;
	public final isWasm:Bool;
	public final objects:Array<IrObject>;
	public final interfaces:Array<IrInterface>;
	public final natives:Array<IrNative>;
	public final cNatives:Array<IrCNative>;
	public final staticFields:Array<IrStaticField>;
	public final probeVersions:Map<String, Int>;
	public final reached:SymbolMap<Bool>;
	public final stubs:Array<IrFunction>;
	public final stubSet:SymbolMap<Bool>;
	public final createdClassIds:SymbolMap<Bool>;
	public final created:Map<Int, Bool>;
	public final seenSites:Map<Int, Bool>;
	public final calledNatives:SymbolMap<Bool>;
	public final seenGlobals:SymbolMap<Bool>;
	public final stringUsed:Bool;
	public final unreachedRuntimeFlags:Int;
	public final unreachedFastPaths:Array<String>;
	public final skippedCount:Int;
	public final skippedIds:SymbolMap<Bool>;
	public final sortedNames:Array<String>;
	public final stubsByName:Null<Map<String, IrFunction>>;

	public function new(entryPoint:Null<String>, exportedFunctions:Array<String>, declaredMethods:Bool, isWasm:Bool,
			objects:Array<IrObject>, interfaces:Array<IrInterface>, natives:Array<IrNative>, cNatives:Array<IrCNative>,
			staticFields:Array<IrStaticField>, probeVersions:Map<String, Int>, reached:SymbolMap<Bool>,
			stubs:Array<IrFunction>, stubSet:SymbolMap<Bool>, createdClassIds:SymbolMap<Bool>,
			created:Map<Int, Bool>, seenSites:Map<Int, Bool>, calledNatives:SymbolMap<Bool>,
			seenGlobals:SymbolMap<Bool>, stringUsed:Bool, unreachedRuntimeFlags:Int, unreachedFastPaths:Array<String>,
			skippedCount:Int, skippedIds:SymbolMap<Bool>) {
		this.entryPoint = entryPoint;
		this.exportedFunctions = exportedFunctions;
		this.declaredMethods = declaredMethods;
		this.isWasm = isWasm;
		this.objects = objects;
		this.interfaces = interfaces;
		this.natives = natives;
		this.cNatives = cNatives;
		this.staticFields = staticFields;
		this.probeVersions = probeVersions;
		this.reached = reached;
		this.stubs = stubs;
		this.stubSet = stubSet;
		this.createdClassIds = createdClassIds;
		this.created = created;
		this.seenSites = seenSites;
		this.calledNatives = calledNatives;
		this.seenGlobals = seenGlobals;
		this.stringUsed = stringUsed;
		this.unreachedRuntimeFlags = unreachedRuntimeFlags;
		this.unreachedFastPaths = unreachedFastPaths;
		this.skippedCount = skippedCount;
		this.skippedIds = skippedIds;
		var names:Array<String> = [];
		for (symId in reached.keys())
			names.push(symId.name());
		var byName:Null<Map<String, IrFunction>> = stubs.length == 0 ? null : new Map<String, IrFunction>();
		for (stub in stubs) {
			names.push(stub.name);
			if (byName != null)
				byName.set(stub.name, stub);
		}
		names.sort(Reflect.compare);
		this.sortedNames = names;
		this.stubsByName = byName;
	}

	/** Whether this snapshot's program tables and configuration still match the current build. */
	public function tablesMatch(entryPoint:Null<String>, exportedFunctions:Array<String>, declaredMethods:Bool,
			isWasm:Bool, objects:Array<IrObject>, interfaces:Array<IrInterface>, natives:Array<IrNative>,
			cNatives:Array<IrCNative>, staticFields:Array<IrStaticField>, probeVersions:Map<String, Int>):Bool {
		if (this.entryPoint != entryPoint || this.declaredMethods != declaredMethods || this.isWasm != isWasm
			|| !IrObjectTools.sameNames(this.exportedFunctions, exportedFunctions)
			|| !objectsCompatible(objects)
			|| !IrWalkTables.sameInterfaceList(this.interfaces, interfaces)
			|| !IrDeclarationEquality.sameNatives(this.natives, natives)
			|| !IrDeclarationEquality.sameCNatives(this.cNatives, cNatives)
			|| !IrDeclarationEquality.sameStaticFields(this.staticFields, staticFields))
			return false;
		var count = 0;
		for (name => ver in probeVersions) {
			if (this.probeVersions.get(name) != ver)
				return false;
			count++;
		}
		for (_ in this.probeVersions.keys())
			count--;
		return count == 0;
	}

	/**
	 * Whether `now` gives the demand walk the same class tables as `this.objects`: identical shapes, or reference classes that
	 * only gained fields whose types are already created (or do not create any class/enum) without changing methods or
	 * observable state.
	 */
	function objectsCompatible(now:Array<IrObject>):Bool {
		if (IrWalkTables.sameObjectList(this.objects, now))
			return true;
		if (this.objects.length != now.length)
			return false;
		for (index in 0...now.length) {
			var held = this.objects[index], current = now[index];
			if (held == current || IrObjectTools.sameShape(current, held))
				continue;
			var wider = IrWalkTables.widenedBy(held, current);
			if (wider == null || wider.methods.length != 0
				|| hasObservableState(held) != hasObservableState(current))
				return false;
			var id = SymbolTable.known(current.name);
			if (!id.isNone() && createdClassIds.exists(id))
				for (type in wider.gained)
					if (!typeCovered(type))
						return false;
		}
		return true;
	}

	static function hasObservableState(object:IrObject):Bool {
		for (field in object.fields)
			if (field.name == "$haxeonObservableState")
				return true;
		return false;
	}

	function typeCovered(type:IrType):Bool
		return switch IrTypeTools.valueType(type) {
			case Obj(name): createdClassIds.exists(name);
			case Enum(name), EnumTag(name):
				created.exists(IrTypeIds.id(Enum(name))) && created.exists(IrTypeIds.id(EnumTag(name)));
			case Array(element), Nullable(element), Iterator(element):
				typeCovered(element);
			case Function(arguments, result):
				var ok = typeCovered(result);
				if (ok)
					for (argument in arguments)
						if (!typeCovered(argument)) {
							ok = false;
							break;
						}
				ok;
			default:
				true;
		};

	/**
	 * Whether replacing a reached function's edges `before` with `now` preserves the walk's reached set: `now` drops no edge
	 * from `before`, and any edge newly added in `now` is already covered by this snapshot.
	 */
	public function edgesHold(before:IrEdges, now:IrEdges):Bool {
		if (IrEdges.same(before, now))
			return true;
		for (i in 0...before.length)
			if (!now.gives(before.at(i)))
				return false;
		for (i in 0...now.length) {
			var edge = now.at(i);
			if (!before.gives(edge) && !edgeCovered(edge))
				return false;
		}
		return true;
	}

	function edgeCovered(edge:Int):Bool
		return switch IrEdges.kindOf(edge) {
			case IrEdgeKind.Call:
				var sym = IrEdges.symbolOf(edge), symId = sym.symbolId();
				sym.request == None
					&& !sym.hasFlag(IrSymbol.FLAG_ENUM_DYNAMIC_BOX)
					&& !sym.hasFlag(IrSymbol.FLAG_ENUM_DYNAMIC_VIEW)
					&& (reached.exists(symId) || calledNatives.exists(symId));
			case IrEdgeKind.StaticClosure:
				var sym = IrEdges.symbolOf(edge);
				sym.request == None && reached.exists(sym.symbolId());
			case IrEdgeKind.InstanceClosure:
				var sym = IrEdges.symbolOf(edge);
				sym.request == None && reached.exists(sym.symbolId()) && IrMethodReferences.of(sym.name) == null;
			case IrEdgeKind.Construct:
				createdClassIds.exists(SymbolId.fromInt(IrEdges.subject(edge)));
			case IrEdgeKind.Value:
				var tid = IrEdges.subject(edge);
				created.exists(tid) || !IrTypeIds.type(tid).match(Obj(_));
			case IrEdgeKind.Convert:
				var tid = IrEdges.subject(edge);
				tid < IrTypeIds.SIMPLE_COUNT || created.exists(tid);
			case IrEdgeKind.ClassSite | IrEdgeKind.InterfaceSite:
				seenSites.exists(edge);
			case IrEdgeKind.GlobalRead:
				seenGlobals.exists(SymbolId.fromInt(IrEdges.subject(edge)));
			case IrEdgeKind.Thrown:
				stringUsed;
			default:
				true;
		};
}

private typedef DemandSiteDecl = {
	final typeName:String;
	final method:String;
}

/**
 * On-demand IR generation driven by the type-aware reachability walk (docs/design/LIVE_PRUNING.md, slice 5).
 *
 * Starting from the build's roots (entry point, exports, `@:keep`/`@:expose`, static initializers, `__init__`, runtime-error
 * hooks, and live migration initializers), lowers each reached `TypedFunction` to IR in waves (using a reused parallel worker
 * pool for large waves), reads its `IrEdges`, and follows all direct, virtual, interface, erased-generic, provider,
 * dynamic-site, reflection, and type-descriptor edges to fixpoint. Unreached functions are never lowered to IR; methods
 * required only for class-table verification, override-bridge signature matching, or live-layout slot preservation receive
 * lightweight signature-only declaration stubs (`IrGenerator.generateDeclarationStub`).
 */
class IrDemandWalk {
	final generator:IrGenerator;
	final facts:ProgramFacts;
	final index:IrProgramIndex;
	final objectTable:IrObjectTable;
	final readyIr:SymbolMap<IrFunction>;
	final deferredTyped:SymbolMap<TypedFunction>;
	final deferredHeaderOnly:Null<SymbolMap<TypedFunction>>;
	final lowerBatch:Array<TypedFunction>->Array<IrFunction>;
	final edgesOf:IrFunction->IrEdges;
	final declaredMethods:Bool;

	final natives:Map<Int, IrNative> = [];
	final cNatives:Map<Int, IrCNative> = [];
	final nativeResults:Map<Int, String>;
	final staticTypes = new SymbolMap<IrType>();
	final dynamicSites:Map<Int, Array<SymbolId>> = [];

	/** `(operation, typeId) -> provider symbols`, indexed from `TypedFunction.role` / `IrFunction.provides` without lowering bodies. */
	final providers = new SymbolMap<Map<Int, Array<IrSymbol>>>();

	/** `baseOperation -> all provider symbols` (for whole-program type descriptor dispatchers like `Type.createInstance`). */
	final providersByBaseOp = new SymbolMap<Array<IrSymbol>>();

	final reached = new SymbolMap<Bool>();
	final queued = new SymbolMap<Bool>();
	final seenCalls = new SymbolMap<Bool>();
	final seenCallTargets = new SymbolMap<Bool>();
	final created:Map<Int, Bool> = [];
	final createdClassIds = new SymbolMap<Bool>();
	final createdEnums = new SymbolMap<Bool>();
	final calledNatives = new SymbolMap<Bool>();
	final dynamicOperations = new SymbolMap<Bool>();
	final seenSites:Map<Int, Bool> = [];
	final seenGlobals = new SymbolMap<Bool>();
	final sitesByType = new SymbolMap<Array<String>>();
	final classSiteDecls:Array<DemandSiteDecl> = [];
	final dependencySymbolsDone = new SymbolMap<Bool>();
	final reflectionDepSymbols:Array<String>;
	final erasedProcessed:Map<String, Bool> = [];

	/** `derivedFrom`'s answers for every owner, made when first asked. */
	var derivedByOrigin:Null<Map<String, Array<IrObject>>> = null;

	/** The declarations `facts.genericOwnerOrigins` names, made when first asked (`hasGenericOwnerSpecializations`). */
	var specializedOrigins:Null<Map<String, Bool>> = null;

	final pendingIr:Array<IrFunction> = [];
	final pendingTyped:Array<TypedFunction> = [];
	final missingBodies:Array<String> = [];

	/** Newly created classes and type ids waiting for incremental expansion (`expand`). */
	final pendingCreatedClasses:Array<SymbolId> = [];
	final pendingCreatedTypes:Array<Int> = [];
	final pendingDynamicOps:Array<SymbolId> = [];

	var stringUsed = false;
	var stringUsedExpanded = false;
	var reflectionCopyDone = false;
	var reflectionWriteDone = false;
	var reflectionToStringDone = false;
	var reflectionAllMethodsDone = false;
	var anyObservableObjectChecked = false;
	var hasAnyObservableObject = false;
	var loweredCount = 0;

	final boxDynamicOpId:SymbolId;
	final viewDynamicOpId:SymbolId;
	final enumParamsOpId:SymbolId;
	final enumCreateOpId:SymbolId;
	final reflectConstructOpId:SymbolId;
	final reflectConstructEmptyOpId:SymbolId;
	final dynamicTestOpId:SymbolId;
	final exceptionId:SymbolId;

	function new(generator:IrGenerator, objects:Array<IrObject>, interfaces:Array<IrInterface>,
			nativesList:Array<IrNative>, cNativesList:Array<IrCNative>, staticFields:Array<IrStaticField>,
			readyIr:SymbolMap<IrFunction>, deferredTyped:SymbolMap<TypedFunction>,
			deferredHeaderOnly:Null<SymbolMap<TypedFunction>>, declaredMethods:Bool,
			stageMemos:Null<IrStageMemos>,
			@:escaping lowerBatch:Array<TypedFunction>->Array<IrFunction>,
			@:escaping edgesOf:IrFunction->IrEdges) {
		this.generator = generator;
		this.facts = generator.facts;
		this.readyIr = readyIr;
		this.deferredTyped = deferredTyped;
		this.deferredHeaderOnly = deferredHeaderOnly;
		this.declaredMethods = declaredMethods;
		this.lowerBatch = lowerBatch;
		this.edgesOf = edgesOf;

		var dummyProgram = new IrProgram("");
		dummyProgram.objects = objects;
		dummyProgram.interfaces = interfaces;
		dummyProgram.natives = nativesList;
		dummyProgram.cNatives = cNativesList;
		dummyProgram.staticFields = staticFields;
		index = IrProgramIndex.of(dummyProgram);
		if (stageMemos != null)
			index.keptIn(stageMemos.indexTables);
		objectTable = IrObjectTable.ofIndex(index);
		nativeResults = IrConstructed.nativeResults(dummyProgram);

		for (native in nativesList)
			natives.set(IrSymbol.of(native.name).id, native);
		for (native in cNativesList)
			cNatives.set(IrSymbol.of(native.name).id, native);
		for (field in staticFields)
			staticTypes.set(SymbolTable.intern(field.name), IrTypeTools.valueType(field.type));

		for (name => ops in IrTypeAwareWalk.defaultDynamicSites())
			dynamicSites.set(IrSymbol.of(name).id, [for (op in ops) SymbolTable.intern(op)]);

		reflectionDepSymbols = IrObjectReflection.helperSymbols().concat([
			"__std_string",
			IrTypeDescriptors.CLASS_CREATE,
			IrTypeDescriptors.CLASS_CREATE_EMPTY
		]);

		boxDynamicOpId = SymbolTable.intern(ProviderOperation.BoxDynamic);
		viewDynamicOpId = SymbolTable.intern(ProviderOperation.ViewDynamic);
		enumParamsOpId = SymbolTable.intern(ProviderOperation.ReflectParameters);
		enumCreateOpId = SymbolTable.intern(ProviderOperation.ReflectCreate);
		reflectConstructOpId = SymbolTable.intern(ProviderOperation.ReflectConstruct);
		reflectConstructEmptyOpId = SymbolTable.intern(ProviderOperation.ReflectConstructEmpty);
		dynamicTestOpId = SymbolTable.intern(ProviderOperation.DynamicTest);
		exceptionId = SymbolTable.intern(StdlibNames.EXCEPTION);

		// Index provider rows from metadata/roles alone — no function body is lowered here.
		for (_ => ir in readyIr)
			switch ir.provides {
				case Serves(type, operation):
					addProvider(operation, IrTypeIds.id(type), ir.symbol);
				case None:
			}
		for (symId => fn in deferredTyped) {
			var row = generator.providerRowOf(fn);
			if (row != null)
				addProvider(row.operation, IrTypeIds.id(row.subject), IrSymbol.ofSymbol(symId));
		}
		if (deferredHeaderOnly != null)
			for (symId => fn in deferredHeaderOnly) {
				var row = generator.providerRowOf(fn);
				if (row != null)
					addProvider(row.operation, IrTypeIds.id(row.subject), IrSymbol.ofSymbol(symId));
			}
	}

	inline function hasCandidateId(symId:SymbolId):Bool
		return readyIr.exists(symId) || deferredTyped.exists(symId)
			|| (deferredHeaderOnly != null && deferredHeaderOnly.exists(symId));

	function addProvider(operation:String, typeId:Int, sym:IrSymbol):Void {
		var opId = SymbolTable.intern(operation);
		addProviderOp(opId, typeId, sym);
		var baseOp = IrProviders.base(operation);
		var baseId = baseOp == operation ? opId : SymbolTable.intern(baseOp);
		if (baseOp != operation)
			addProviderOp(baseId, typeId, sym);
		var list = providersByBaseOp.get(baseId);
		if (list == null) {
			list = [];
			providersByBaseOp.set(baseId, list);
		}
		list.push(sym);
	}

	function addProviderOp(opId:SymbolId, typeId:Int, sym:IrSymbol):Void {
		var byType = providers.get(opId);
		if (byType == null) {
			byType = [];
			providers.set(opId, byType);
		}
		var served = byType.get(typeId);
		if (served == null) {
			served = [];
			byType.set(typeId, served);
		}
		served.push(sym);
	}

	function providersOf(opId:SymbolId, typeId:Int):Null<Array<IrSymbol>> {
		var byType = providers.get(opId);
		return byType == null ? null : byType.get(typeId);
	}

	/**
	 * Runs the wave-parallel on-demand reachability walk from `roots` and `rootIrFunctions` (static initializer probes and live
	 * migration initializers), lowering only reached functions and synthesizing signature-only stubs for declaration-only /
	 * override-base / live declared methods.
	 */
	public static function run(generator:IrGenerator, objects:Array<IrObject>, interfaces:Array<IrInterface>,
			nativesList:Array<IrNative>, cNativesList:Array<IrCNative>, staticFields:Array<IrStaticField>,
			readyIr:SymbolMap<IrFunction>, deferredTyped:SymbolMap<TypedFunction>,
			deferredHeaderOnly:Null<SymbolMap<TypedFunction>>, roots:Array<String>, rootIrFunctions:Array<IrFunction>,
			declaredMethods:Bool, stageMemos:Null<IrStageMemos>,
			@:escaping lowerBatch:Array<TypedFunction>->Array<IrFunction>,
			@:escaping edgesOf:IrFunction->IrEdges):DemandWalkResult {
		var walk = new IrDemandWalk(generator, objects, interfaces, nativesList, cNativesList, staticFields,
			readyIr, deferredTyped, deferredHeaderOnly, declaredMethods, stageMemos, lowerBatch, edgesOf);
		return walk.execute(roots, rootIrFunctions);
	}

	function execute(roots:Array<String>, rootIrFunctions:Array<IrFunction>):DemandWalkResult {
		// Seed explicit roots.
		for (name in roots)
			reachNamed(name, true);
		// Seed `@:keep` and `@:expose` functions without lowering any other candidate.
		for (_ => ir in readyIr)
			if (ir.retention != Reachable)
				reach(ir.symbol, true);
		for (symId => fn in deferredTyped)
			if (fn.isKept == true || fn.isExposed == true)
				reach(IrSymbol.ofSymbol(symId), true);
		if (deferredHeaderOnly != null)
			for (symId => fn in deferredHeaderOnly)
				if (fn.isKept == true || fn.isExposed == true)
					reach(IrSymbol.ofSymbol(symId), true);
		// Seed static initializer probes and live migration initializers.
		for (ir in rootIrFunctions)
			followIr(ir);

		// Fixpoint wave loop.
		while (true) {
			while (pendingIr.length > 0 || pendingTyped.length > 0) {
				drainIr();
				if (pendingTyped.length > 0) {
					var wave = pendingTyped.copy();
					pendingTyped.truncate(0);
					var lowered = lowerBatch(wave);
					loweredCount += lowered.length;
					for (ir in lowered) {
						var symId = ir.symbol.symbolId();
						readyIr.set(symId, ir);
						deferredTyped.remove(symId);
						pendingIr.push(ir);
					}
				}
			}
			expand();
			if (pendingIr.length == 0 && pendingTyped.length == 0)
				break;
		}

		// Collect declaration-only, override-base, and (in live layouts) declared-method stubs.
		var stubIds = new SymbolMap<Bool>();
		for (site in classSiteDecls) {
			var declared = index.findMethodSymbol(site.typeName, site.method);
			if (declared != null && !reached.exists(declared.symbolId()))
				stubIds.set(declared.symbolId(), true);
		}
		// Keep topmost base declarations for reached/stubbed methods so `IrOverrideBridges` sees the exact slot signature.
		var objects = index.objects();
		for (object in objects) {
			if (object.base == null)
				continue;
			for (method in object.methods) {
				var fnId = method.functionName.symbolId();
				if (!reached.exists(fnId) && !stubIds.exists(fnId))
					continue;
				var baseName:Null<String> = object.base;
				while (baseName != null) {
					var baseObj = objectTable.get(baseName);
					if (baseObj == null)
						break;
					for (baseMethod in baseObj.methods)
						if (baseMethod.name == method.name) {
							var baseFnId = baseMethod.functionName.symbolId();
							if (!reached.exists(baseFnId))
								stubIds.set(baseFnId, true);
						}
					baseName = baseObj.base;
				}
			}
		}
		if (declaredMethods)
			for (object in objects)
				for (method in object.methods) {
					var fnId = method.functionName.symbolId();
					if (!reached.exists(fnId))
						stubIds.set(fnId, true);
				}

		var stubs:Array<IrFunction> = [], stubSet = new SymbolMap<Bool>();
		for (symId in stubIds.keys()) {
			var ir = readyIr.get(symId);
			var stub:Null<IrFunction> = null;
			if (ir != null)
				stub = stubFromIr(ir);
			else {
				var fn = deferredTyped.get(symId);
				if (fn == null && deferredHeaderOnly != null)
					fn = deferredHeaderOnly.get(symId);
				if (fn != null)
					stub = generator.generateDeclarationStub(fn);
			}
			if (stub != null) {
				stubs.push(stub);
				stubSet.set(symId, true);
			}
		}

		var skippedCount = 0, skippedIds = new SymbolMap<Bool>();
		inline function noteSkipped(symId:SymbolId):Void {
			if (!reached.exists(symId)) {
				skippedCount++;
				if (!stubSet.exists(symId))
					skippedIds.set(symId, true);
			}
		}
		for (symId in readyIr.keys())
			noteSkipped(symId);
		for (symId in deferredTyped.keys())
			noteSkipped(symId);
		if (deferredHeaderOnly != null)
			for (symId in deferredHeaderOnly.keys())
				noteSkipped(symId);

		return {
			reached: reached,
			stubs: stubs,
			stubSet: stubSet,
			loweredCount: loweredCount,
			skippedCount: skippedCount,
			skippedIds: skippedIds,
			createdClassIds: createdClassIds,
			created: created,
			seenSites: seenSites,
			calledNatives: calledNatives,
			seenGlobals: seenGlobals,
			stringUsed: stringUsed,
			missingBodies: missingBodies,
			index: index
		};
	}

	static function stubFromIr(fn:IrFunction):IrFunction {
		var builder = new IrBuilder();
		for (argument in fn.arguments)
			builder.argument(argument.name, argument.type);
		builder.unreachable();
		return builder.finish(fn.name, fn.result, fn.kind, null, false, fn.retention, fn.nonNullMask);
	}

	function reachNamed(name:String, root:Bool):Void {
		var symId = SymbolTable.known(name);
		if (!symId.isNone() && hasCandidateId(symId))
			reach(IrSymbol.ofSymbol(symId), root);
	}

	function reach(symbol:IrSymbol, root:Bool):Void {
		var symId = symbol.symbolId();
		if (reached.exists(symId) || queued.exists(symId))
			return;
		var ir = readyIr.get(symId);
		if (ir != null) {
			queued.set(symId, true);
			pendingIr.push(ir);
			if (root) {
				create(ir.result);
				for (argument in ir.arguments)
					create(argument.type);
			}
			return;
		}
		var fn = deferredTyped.get(symId);
		if (fn != null) {
			queued.set(symId, true);
			pendingTyped.push(fn);
			if (root)
				createTypedSignature(fn);
			return;
		}
		if (deferredHeaderOnly != null) {
			var header = deferredHeaderOnly.get(symId);
			if (header != null) {
				queued.set(symId, true);
				missingBodies.push(header.name);
				if (root)
					createTypedSignature(header);
				return;
			}
		}
		if (StringTools.endsWith(symbol.name, "." + IrValueAndArrayLowering.ObservableReadMethod)) {
			reachNamed(StdlibNames.CREATE_OBSERVABLE_SOURCE, false);
			reachNamed(StdlibNames.RECORD_OBSERVABLE_READ, false);
		}
	}

	function createTypedSignature(fn:TypedFunction):Void {
		var owner = fn.physicalOwner == null ? fn.owner : fn.physicalOwner;
		if (fn.owner != null && (!fn.isStatic || fn.isConstructor) && owner != null)
			createClass(owner);
		for (argument in fn.arguments)
			create(generator.lowerType(argument.type));
		create(generator.lowerResult(fn.result));
	}

	function drainIr():Void {
		while (pendingIr.length > 0) {
			var ir = pendingIr.pop();
			if (ir == null)
				break;
			var symId = ir.symbol.symbolId();
			if (reached.exists(symId))
				continue;
			reached.set(symId, true);
			followIr(ir);
		}
	}

	function followIr(ir:IrFunction):Void {
		var edges = edgesOf(ir);
		for (i in 0...edges.length)
			follow(edges.at(i));
	}

	function follow(edge:Int):Void
		switch IrEdges.kindOf(edge) {
			case IrEdgeKind.Value:
				var tid = IrEdges.subject(edge);
				if (!created.exists(tid) && tid >= IrTypeIds.SIMPLE_COUNT)
					switch IrTypeIds.type(tid) {
						case Obj(name):
							var nameStr = name.name(), object = index.objectById(name);
							if (object != null && IrConstructed.withoutConstruction(nameStr, object))
								createClass(nameStr);
						default:
					}
			case IrEdgeKind.Construct:
				var id = SymbolId.fromInt(IrEdges.subject(edge));
				if (!createdClassIds.exists(id))
					createClass(id.name());
			case IrEdgeKind.Call:
				var symbol = IrEdges.symbolOf(edge), symId = symbol.symbolId();
				if (seenCalls.exists(symId))
					return;
				seenCalls.set(symId, true);
				var made = nativeResults.get(symbol.id);
				if (made != null)
					createClass(made);
				callTarget(symbol);
				dispatcherSite(symbol);
				enumHelper(symbol);
			case IrEdgeKind.StaticClosure:
				callTarget(IrEdges.symbolOf(edge));
			case IrEdgeKind.InstanceClosure:
				var symbol = IrEdges.symbolOf(edge);
				reach(symbol, false);
				dispatcherSite(symbol);
				methodReferenceSite(symbol);
			case IrEdgeKind.Convert:
				createId(IrEdges.subject(edge));
			case IrEdgeKind.GlobalRead:
				var id = SymbolId.fromInt(IrEdges.subject(edge));
				if (!seenGlobals.exists(id)) {
					seenGlobals.set(id, true);
					var type = staticTypes.get(id);
					if (type != null)
						create(type);
				}
			case IrEdgeKind.ClassSite:
				if (!seenSites.exists(edge)) {
					seenSites.set(edge, true);
					addSite(edge, false);
				}
			case IrEdgeKind.InterfaceSite:
				if (!seenSites.exists(edge)) {
					seenSites.set(edge, true);
					addSite(edge, true);
				}
			case IrEdgeKind.Thrown:
				stringUsed = true;
			default:
		}

	function callTarget(target:IrSymbol):Void {
		var id = target.id, symId = target.symbolId();
		if (seenCallTargets.exists(symId))
			return;
		seenCallTargets.set(symId, true);
		if (hasCandidateId(symId)) {
			reach(target, false);
			return;
		}
		switch target.request {
			case OptionalFieldMethod(_, _, method, _) | OptionalPlace(Call(_, method, _)):
				reachNamed(method, false);
			case GenericErased(owner, op, member):
				followErasedGeneric(owner, op, member);
			default:
		}
		var name = target.name;
		if (StringTools.endsWith(name, "." + IrValueAndArrayLowering.ObservableReadMethod)) {
			reachNamed(StdlibNames.CREATE_OBSERVABLE_SOURCE, false);
			reachNamed(StdlibNames.RECORD_OBSERVABLE_READ, false);
		}
		var cNative = cNatives.get(id), native = natives.get(id);
		if (native != null || cNative != null)
			calledNatives.set(symId, true);
		if (cNative != null)
			create(cNative.result);
		if (native != null) {
			create(native.result);
			if (native.generatedFunctionDependencies != null)
				for (dependency in native.generatedFunctionDependencies)
					reachNamed(dependency, false);
			var symbolName = native.symbol;
			if (symbolName == "__std_string")
				stringUsed = true;
			followTypeDescriptorNative(symbolName);
		} else if (isArrayIndexStringNative(name))
			reachNamed(StdlibNames.WASM_STRINGS_INT_TO_STRING, false);
		var operations = dynamicSites.get(id);
		if (operations != null)
			for (operation in operations)
				addDynamicOp(operation);
	}

	function addDynamicOp(operation:SymbolId):Void {
		if (dynamicOperations.exists(operation))
			return;
		dynamicOperations.set(operation, true);
		pendingDynamicOps.push(operation);
	}

	function followTypeDescriptorNative(symbolName:String):Void {
		switch symbolName {
			case IrTypeDescriptors.ENUM_PARAMETERS:
				reachAllProviders(enumParamsOpId);
			case IrTypeDescriptors.ENUM_CREATE:
				reachAllProviders(enumCreateOpId);
			case IrTypeDescriptors.CLASS_CREATE:
				reachAllProviders(reflectConstructOpId);
			case IrTypeDescriptors.CLASS_CREATE_EMPTY:
				reachAllProviders(reflectConstructEmptyOpId);
			case IrTypeDescriptors.IS_INSTANCE:
				addDynamicOp(dynamicTestOpId);
			default:
		}
	}

	function reachAllProviders(baseOpId:SymbolId):Void {
		var list = providersByBaseOp.get(baseOpId);
		if (list != null)
			for (sym in list)
				reach(sym, false);
	}

	function followErasedGeneric(owner:String, op:String, member:String):Void {
		var key = owner + "\u0001" + op + "\u0001" + member;
		if (erasedProcessed.exists(key))
			return;
		erasedProcessed.set(key, true);
		for (object in derivedFrom(owner)) {
			if (op == "call") {
				if (index.findMethodSymbol(object.name, member) != null) {
					createClass(object.name);
					var siteEdge = IrEdges.site(object.name, member, false);
					if (!seenSites.exists(siteEdge)) {
						seenSites.set(siteEdge, true);
						addSite(siteEdge, false);
					}
				}
			} else if (IrGenericOwnerErasure.findField(object, member, objectTable) != null)
				createClass(object.name);
		}
	}

	/**
	 * The program's reference classes that are, or extend, `owner` or a specialization of it (`IrGenericOwnerErasure.derivesFrom`),
	 * in program order. One pass over the classes answers for every owner: each erased member asks.
	 */
	function derivedFrom(owner:String):Array<IrObject> {
		var known = derivedByOrigin;
		if (known == null) {
			known = [];
			for (object in index.objects()) {
				if (object.isValue)
					continue;
				var current:Null<IrObject> = object;
				while (current != null) {
					var origin = facts.genericOwnerOrigin(current.name), derived = known.get(origin);
					if (derived == null) {
						derived = [];
						known.set(origin, derived);
					}
					// A class can meet one origin twice, as a specialization that extends another of the same declaration.
					if (derived.length == 0 || derived[derived.length - 1] != object)
						derived.push(object);
					current = current.base == null ? null : objectTable.get(current.base);
				}
			}
			derivedByOrigin = known;
		}
		return known.get(owner) ?? [];
	}

	function methodReferenceSite(symbol:IrSymbol):Void {
		var ref = IrMethodReferences.of(symbol.name);
		if (ref == null)
			return;
		var owner = ref.owner, member = ref.member;
		if (index.object(owner) != null) {
			var edge = IrEdges.site(owner, member, false);
			if (!seenSites.exists(edge)) {
				seenSites.set(edge, true);
				addSite(edge, false);
			}
		} else if (index.interfaceOf(owner) != null) {
			var edge = IrEdges.site(owner, member, true);
			if (!seenSites.exists(edge)) {
				seenSites.set(edge, true);
				addSite(edge, true);
			}
		}
		if (hasGenericOwnerSpecializations(owner))
			followErasedGeneric(owner, "call", member);
	}

	function hasGenericOwnerSpecializations(owner:String):Bool {
		var known = specializedOrigins;
		if (known == null) {
			known = [for (origin in facts.genericOwnerOrigins) origin => true];
			specializedOrigins = known;
		}
		return known.exists(owner);
	}

	inline function dispatcherSite(symbol:IrSymbol):Void
		switch symbol.request {
			case TypedDispatch(contract, method):
				var edge = IrEdges.site(contract, method, true);
				if (!seenSites.exists(edge)) {
					seenSites.set(edge, true);
					addSite(edge, true);
				}
			default:
		}

	function enumHelper(symbol:IrSymbol):Void {
		var requested = IrEnumDynamicDispatch.helperType(symbol);
		if (requested == null || hasCandidateId(symbol.symbolId()))
			return;
		var isBox = symbol.hasFlag(IrSymbol.FLAG_ENUM_DYNAMIC_BOX),
			operationId = isBox ? boxDynamicOpId : viewDynamicOpId,
			type = IrTypeIds.id(requested);
		createId(type);
		var served = providersOf(operationId, type);
		if (served != null)
			for (provider in served)
				reach(provider, false);
	}

	function addSite(edge:Int, isInterface:Bool):Void {
		var typeName = IrEdges.siteType(edge),
			method = IrEdges.siteMethod(edge),
			typeId = SymbolTable.intern(typeName);
		if (!isInterface)
			classSiteDecls.push({typeName: typeName, method: method});
		var methods = sitesByType.get(typeId);
		if (methods == null) {
			methods = [method];
			sitesByType.set(typeId, methods);
		} else if (methods.indexOf(method) < 0)
			methods.push(method);
		// Match against classes that are already created (zero allocation: reads cached `index` lists directly).
		var list:haxe.ds.ReadOnlyArray<IrObject> = isInterface ? index.implementorsOfById(typeId)
			: index.subtypesOfById(typeId);
		for (candidate in list) {
			var candId = SymbolTable.known(candidate.name);
			if (!candId.isNone() && createdClassIds.exists(candId)) {
				var found = index.findMethodSymbol(candidate.name, method);
				if (found != null)
					reach(found, false);
			}
		}
	}

	function createClass(name:String):Void {
		var current = SymbolTable.intern(name),
			bases = index.objectBaseIds();
		while (!current.isNone() && !createdClassIds.exists(current)) {
			createdClassIds.set(current, true);
			pendingCreatedClasses.push(current);
			var tid = IrTypeIds.id(Obj(current));
			if (!created.exists(tid)) {
				created.set(tid, true);
				pendingCreatedTypes.push(tid);
			}
			var object = index.objectById(current);
			if (object == null)
				break;
			for (field in object.fields)
				create(IrTypeTools.valueType(field.type));
			var base = bases.get(current);
			current = base != null ? base : SymbolId.NONE;
		}
	}

	inline function createId(id:Int):Void
		if (id >= IrTypeIds.SIMPLE_COUNT && !created.exists(id))
			create(IrTypeIds.type(id));

	function create(type:IrType):Void
		switch type {
			case Obj(name):
				if (!createdClassIds.exists(name))
					createClass(name.name());
			case Enum(name), EnumTag(name):
				if (!createdEnums.exists(name)) {
					createdEnums.set(name, true);
					var enumTid = IrTypeIds.id(Enum(name));
					if (!created.exists(enumTid)) {
						created.set(enumTid, true);
						pendingCreatedTypes.push(enumTid);
					}
					var tagTid = IrTypeIds.id(EnumTag(name));
					if (!created.exists(tagTid)) {
						created.set(tagTid, true);
						pendingCreatedTypes.push(tagTid);
					}
				}
			case Array(element), Nullable(element), Iterator(element):
				create(element);
			case Function(arguments, result):
				for (argument in arguments)
					create(argument);
				create(result);
			default:
		}

	static function isArrayIndexStringNative(name:String):Bool
		return name == "__array_check_cast" || name == "__array_set_any" || name == "__array_push_any"
			|| name == "__array_unshift_any" || name == "__array_insert_any" || name == "__array_concat_any";

	static function reflectsMethods(symbol:String):Bool
		return switch symbol {
			case "__reflect_field", "__reflect_object_field", "__reflect_has_field", "__reflect_field_name",
				"__reflect_object_field_name", "__reflect_field_count", "__reflect_object_field_count",
				"__type_class_create", "__type_class_create_empty": true;
			default: false;
		};

	static function writesReflectedFields(symbol:String):Bool
		return symbol == "__reflect_set_field" || symbol == "__reflect_delete_field"
			|| symbol == "__reflect_object_set_field" || symbol == "__reflect_object_delete_field";

	function anyObservableObject():Bool {
		if (!anyObservableObjectChecked) {
			anyObservableObjectChecked = true;
			for (object in index.objects()) {
				for (field in object.fields)
					if (field.name == "$haxeonObservableState") {
						hasAnyObservableObject = true;
						break;
					}
				if (hasAnyObservableObject)
					break;
			}
		}
		return hasAnyObservableObject;
	}

	function expand():Void {
		// 1. Match newly created classes against all registered class/interface dispatch sites, `__string`, and observable hooks.
		if (pendingCreatedClasses.length > 0) {
			var bases = index.objectBaseIds();
			var batch = pendingCreatedClasses.copy();
			pendingCreatedClasses.truncate(0);
			for (id in batch) {
				var name = id.name(),
					obj = index.objectById(id),
					cur = id,
					isExc = false;
				while (!cur.isNone()) {
					if (cur == exceptionId)
						isExc = true;
					var calledMethods = sitesByType.get(cur);
					if (calledMethods != null)
						for (method in calledMethods) {
							var found = index.findMethodSymbol(name, method);
							if (found != null)
								reach(found, false);
						}
					var curObj = index.objectById(cur);
					if (curObj != null && curObj.interfaces.length > 0) {
						var seenIfaces:Null<SymbolMap<Bool>> = null;
						var ifaceStack:Array<SymbolId> = [];
						for (iface in curObj.interfaces) {
							var ifaceId = SymbolTable.known(iface);
							if (!ifaceId.isNone())
								ifaceStack.push(ifaceId);
						}
						while (ifaceStack.length > 0) {
							var ifaceId = ifaceStack.pop();
							if (ifaceId == null)
								break;
							if (seenIfaces != null && seenIfaces.exists(ifaceId))
								continue;
							if (seenIfaces == null)
								seenIfaces = new SymbolMap<Bool>();
							seenIfaces.set(ifaceId, true);
							var ifaceMethods = sitesByType.get(ifaceId);
							if (ifaceMethods != null)
								for (method in ifaceMethods) {
									var found = index.findMethodSymbol(name, method);
									if (found != null)
										reach(found, false);
								}
							var ifaceDecl = index.interfaceById(ifaceId);
							if (ifaceDecl != null)
								for (baseIface in ifaceDecl.bases) {
									var baseId = SymbolTable.known(baseIface);
									if (!baseId.isNone() && !seenIfaces.exists(baseId))
										ifaceStack.push(baseId);
								}
						}
					}
					var base = bases.get(cur);
					cur = base != null ? base : SymbolId.NONE;
				}
				if (stringUsed || isExc) {
					var strMethod = index.findMethodSymbol(name, "__string");
					if (strMethod != null)
						reach(strMethod, false);
				}
				if (obj != null && facts.observableClassFieldCount(name) != null) {
					reachNamed(StdlibNames.CREATE_OBSERVABLE_SOURCE, false);
					reachNamed(StdlibNames.RECORD_OBSERVABLE_READ, false);
				}
			}
		}
		// 2. If `stringUsed` just became true, reach `__string` for all previously created classes once.
		if (stringUsed && !stringUsedExpanded) {
			stringUsedExpanded = true;
			for (id in createdClassIds.keys()) {
				var strMethod = index.findMethodSymbol(id.name(), "__string");
				if (strMethod != null)
					reach(strMethod, false);
			}
		}
		// 3. Match newly added dynamic operations against all created types, and newly created types against all dynamic ops.
		if (pendingDynamicOps.length > 0) {
			var ops = pendingDynamicOps.copy();
			pendingDynamicOps.truncate(0);
			for (operation in ops) {
				var byType = providers.get(operation);
				if (byType != null)
					for (type in created.keys()) {
						var served = byType.get(type);
						if (served != null)
							for (provider in served)
								reach(provider, false);
					}
			}
		}
		if (pendingCreatedTypes.length > 0) {
			var types = pendingCreatedTypes.copy();
			pendingCreatedTypes.truncate(0);
			for (operation in dynamicOperations.keys()) {
				var byType = providers.get(operation);
				if (byType != null)
					for (type in types) {
						var served = byType.get(type);
						if (served != null)
							for (provider in served)
								reach(provider, false);
					}
			}
		}
		// 4. Reflection / `__std_string` dependencies (zero-allocation observable check; runs at most once per trigger).
		var hasCopy = false, hasWrite = false, hasToString = false, allMethods = false;
		for (id in calledNatives.keys()) {
			var native = natives.get(id.toInt());
			if (native == null || native.name == compiler.ir.passes.IrTargetLowering.DYNAMIC_OBJECT_SET_FIELD)
				continue;
			var sym = SymbolTable.intern(native.symbol);
			if (dependencySymbolsDone.exists(sym) || reflectionDepSymbols.indexOf(native.symbol) < 0)
				continue;
			dependencySymbolsDone.set(sym, true);
			var s = native.symbol;
			if (s == "__reflect_copy" || s == "__reflect_object_copy")
				hasCopy = true;
			if (writesReflectedFields(s))
				hasWrite = true;
			if (s == "__std_string")
				hasToString = true;
			if (reflectsMethods(s))
				allMethods = true;
		}
		if (hasCopy && !reflectionCopyDone) {
			reflectionCopyDone = true;
			if (anyObservableObject())
				reachNamed(StdlibNames.RECORD_OBSERVABLE_CREATION, false);
		}
		if (hasWrite && !reflectionWriteDone) {
			reflectionWriteDone = true;
			if (!facts.observableFieldBitsById.isEmpty() && anyObservableObject())
				reachNamed(StdlibNames.OBSERVABLE_WRITE_STATUS, false);
		}
		if ((hasToString && !reflectionToStringDone) || (allMethods && !reflectionAllMethodsDone)) {
			var doToString = hasToString && !reflectionToStringDone;
			var doAllMethods = allMethods && !reflectionAllMethodsDone;
			if (doToString)
				reflectionToStringDone = true;
			if (doAllMethods)
				reflectionAllMethodsDone = true;
			for (object in index.objects()) {
				if (doToString) {
					var method = index.findMethodSymbol(object.name, "toString");
					if (method != null)
						reach(method, false);
				}
				if (doAllMethods)
					for (method in object.methods)
						reach(method.functionName, false);
			}
		}
	}
}
