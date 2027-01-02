package compiler.backend.wasm;

import compiler.backend.wasm.WasmFunctionMemo;
import compiler.backend.wasm.WasmTarget.WasmReferenceModel;
import compiler.backend.wasm.runtime.WasmScalarAbi;
import compiler.core.InternalError;
import compiler.core.WideDigest;
import compiler.ir.Ir;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrTypeIds;
import compiler.ir.IrVerifier;
import compiler.ir.analysis.IrNonNullFields;
import compiler.ir.analysis.IrNonNullFields.IrFieldKeys;
import compiler.ir.analysis.IrNonNullFields.IrFieldStores;
import compiler.ir.codec.IrFunctionStateEquality;
import compiler.ir.reuse.IrFunctionValues;
import compiler.query.StoredBackendUnits;
import runtime.ValueText;
import std.text.StringBuilder;

typedef WasmErasedDeclarations = {
	final natives:Array<IrNative>;
	final cNatives:Array<IrCNative>;
	final objects:Array<IrObject>;
	final interfaces:Array<IrInterface>;
	final enums:Array<IrEnum>;
	final staticFields:Array<IrStaticField>;
}

/** Per-function summary cached across warm builds for `WasmDynamicCalls`. */
typedef WasmDynamicCallSite = {
	final signature:IrType;
	final dynamicCall:Bool;
	final helperName:String;
}

typedef WasmDynamicCallSummary = {
	final input:IrFunction;
	final output:IrFunction;
	final safeCastTargets:Array<IrType>;
	final callSites:Array<WasmDynamicCallSite>;
	final usesVarargs:Bool;
	final needsFunctionTest:Bool;
}

/** Caches `WasmDynamicCalls` per-function summaries and generated helper identities across warm builds. */
class WasmDynamicCallsMemo {
	var previous:Map<String, WasmDynamicCallSummary> = [];
	var current:Map<String, WasmDynamicCallSummary> = [];
	var previousHelpers:Map<String, IrFunction> = [];
	var currentHelpers:Map<String, IrFunction> = [];
	var key = "";
	var checking = false;

	public function new() {}

	public function begin(key:String, checking:Bool):Void {
		if (this.key == key) {
			previous = current;
			previousHelpers = currentHelpers;
		} else {
			previous = [];
			previousHelpers = [];
		}
		current = [];
		currentHelpers = [];
		this.key = key;
		this.checking = checking;
	}

	public function find(input:IrFunction):Null<WasmDynamicCallSummary> {
		if (checking)
			return null;
		var entry = previous.get(input.name);
		if (entry == null || entry.input != input)
			return null;
		return entry;
	}

	public function keep(summary:WasmDynamicCallSummary):IrFunction {
		if (checking) {
			var entry = previous.get(summary.input.name);
			if (entry != null && entry.input == summary.input
				&& !IrFunctionStateEquality.same(entry.output, summary.output))
				throw new InternalError('--check-reuse: cached Wasm dynamic-calls IR of "${summary.input.name}" differs from a fresh rewrite');
		}
		if (summary.output != summary.input)
			summary.output.body.freeze(false);
		current.set(summary.input.name, summary);
		return summary.output;
	}

	/** Reuses a previously generated helper object when its name and semantic key match (`--check-reuse` verifies equality). */
	public function reuseHelper(cacheKey:String, build:() -> IrFunction):IrFunction {
		var prev = previousHelpers.get(cacheKey);
		if (!checking && prev != null) {
			currentHelpers.set(cacheKey, prev);
			return prev;
		}
		var made = build();
		made.body.freeze(false);
		if (checking && prev != null && !IrFunctionStateEquality.same(prev, made))
			throw new InternalError('--check-reuse: cached Wasm dynamic-calls helper "${made.name}" differs from a fresh build');
		currentHelpers.set(cacheKey, made);
		return made;
	}
}

private typedef BodyDigestEntry = {
	final input:IrFunction;
	final digest:BackendUnitFingerprint;
}

/** Caches 128-bit streaming IR body digests keyed by frozen `IrFunction` identity across warm builds. */
class WasmBodyDigestMemo {
	var previous:Map<String, BodyDigestEntry> = [];
	var current:Map<String, BodyDigestEntry> = [];
	var checking = false;

	public function new() {}

	public function begin(checking:Bool):Void {
		previous = current;
		current = [];
		this.checking = checking;
	}

	public function find(input:IrFunction):Null<BackendUnitFingerprint> {
		if (checking)
			return null;
		var entry = previous.get(input.name);
		if (entry == null || entry.input != input)
			return null;
		current.set(input.name, entry);
		return entry.digest;
	}

	public function keep(input:IrFunction, digest:BackendUnitFingerprint):BackendUnitFingerprint {
		if (checking) {
			var entry = previous.get(input.name);
			if (entry != null && entry.input == input && !StoredBackendUnits.sameFingerprint(entry.digest, digest))
				throw new InternalError('--check-reuse: cached Wasm IR body digest of "${input.name}" differs from fresh digest');
		}
		current.set(input.name, {input: input, digest: digest});
		return digest;
	}
}

/**
 * What a session's last Wasm build (Linear32 or WasmGC) made of each function, for the next warm build: the renumbered
 * function, dynamic erasure, dynamic calls, scalar closure escapes, scalar ABI rewrites, flattened and scalar-replaced forms,
 * incremental IR verification/validation, and streaming IR body digests. Unchanged functions reach the backend as the same
 * objects, so each is rewritten and verified once (`WasmFunctionMemo`).
 */
class WasmTargetCache {
	/** The cache of the session whose unit cache is `owner`: one session's is held at a time. */
	@:processWide("caches one session's per-function rewrites keyed by its StoredBackendUnits owner")
	static var held:Null<WasmTargetCache> = null;

	final owner:StoredBackendUnits;
	final model:WasmReferenceModel;
	final renumbered = new WasmFunctionMemo();

	public final erased = new WasmFunctionMemo();
	public final dynamicCalls = new WasmDynamicCallsMemo();
	public final closureEscapes = new WasmFunctionMemo();
	public final escapedEnumTags = new WasmFunctionMemo();
	public final abiBodies = new WasmFunctionMemo();
	public final abiDirectClones = new WasmFunctionMemo();
	public final abiMethodClones = new WasmFunctionMemo();
	public final replaced = new WasmFunctionMemo();
	public final flattened = new WasmFunctionMemo();
	public final checkedReplaced = new WasmFunctionMemo();
	public final checkedFlattened = new WasmFunctionMemo();
	public final scalarReplaced = new WasmFunctionMemo();
	public final verifiedEscapes = new WasmFunctionMemo();
	public final verifiedAdapters = new WasmFunctionMemo();
	public final verifiedFlattened = new WasmFunctionMemo();
	public final validatedAbi = new WasmFunctionMemo();
	public final validatedSubset = new WasmFunctionMemo();
	public final bodyDigests = new WasmBodyDigestMemo();

	/** Incremental per-function stores and keys for `IrNonNullFields.of` across warm builds. */
	final fieldStoresDb = new compiler.query.QueryDatabase();

	final fieldStores:IrFunctionValues<IrFieldStores>;
	final fieldKeys = new IrFieldKeys();
	var lastNonNullFields:Null<IrNonNullFields> = null;

	/** Cached physical-layout `IrObjectTable` for `IrScalarReplacement` in `WasmGcTargetIr`. */
	var cachedScalarObjectsKey = "";

	var cachedScalarObjects:Null<IrObjectTable> = null;

	/** Cached `haxeon.patch` manifest bytes for unchanged program signatures across warm dev builds. */
	var cachedPatchManifestKey = "";

	var cachedPatchManifest:Null<std.bytes.Bytes> = null;

	/** Returns the `haxeon.patch` manifest bytes for `program`, reusing cached bytes when declarations match. */
	public function patchManifest(program:IrProgram, checking:Bool):std.bytes.Bytes {
		var key = declarations(program), held = cachedPatchManifest;
		if (!checking && held != null && cachedPatchManifestKey == key)
			return held;
		var built = compiler.backend.wasm.incremental.WasmPatch.manifest(program, null);
		if (checking && held != null && cachedPatchManifestKey == key && held.compare(built) != 0)
			throw new InternalError("--check-reuse: cached Wasm patch manifest differs from fresh build");
		cachedPatchManifestKey = key;
		cachedPatchManifest = built;
		return built;
	}

	/** Cached erased declaration tables for `IrDynamicErasure`. */
	var cachedErasedDeclsKey = "";

	var cachedErasedDecls:Null<WasmErasedDeclarations> = null;

	/** Digests only the declaration tables (`objects`, `interfaces`, `enums`, `natives`, `cNatives`, `staticFields`). */
	public static function declarationTablesDigest(program:IrProgram):String {
		var d = new WideDigest();
		digestDeclarationTables(program, d);
		d.finish();
		return digestKey(d);
	}

	public function erasedDeclarations(program:IrProgram, checking:Bool,
			build:() -> WasmErasedDeclarations):WasmErasedDeclarations {
		var key = declarationTablesDigest(program), held = cachedErasedDecls;
		if (!checking && held != null && cachedErasedDeclsKey == key)
			return held;
		var built = build();
		cachedErasedDeclsKey = key;
		cachedErasedDecls = built;
		return built;
	}

	/** Computes or incrementally updates `IrNonNullFields` for `program`, reusing unchanged functions' stores. */
	public function nonNullFields(program:IrProgram, checking:Bool):IrNonNullFields {
		var result = IrNonNullFields.of(program, fieldStores, fieldKeys, checking, lastNonNullFields);
		lastNonNullFields = result;
		return result;
	}

	/** Cached logical `WasmValueLayout` keyed by declaration tables digest. */
	var cachedValueLayoutKey = "";

	var cachedValueLayout:Null<WasmValueLayout> = null;

	/** Cached immutable `WasmTypeIdPlan` keyed by declaration tables + classIds + union of per-function `IrTypeId`s. */
	var cachedTypeIdPlanKey = "";

	var cachedTypeIdPlan:Null<WasmTypeIdPlan> = null;
	var prevFnTypeIds:Map<String, {final input:IrFunction;
	final typeIds:Array<Int>;
	}> = [];
	var currFnTypeIds:Map<String, {final input:IrFunction;
	final typeIds:Array<Int>;
	}> = [];

	/** Returns a cached `WasmValueLayout` for `program` when its object declarations are unchanged. */
	public function valueLayout(program:IrProgram, checking:Bool):WasmValueLayout {
		var key = declarationTablesDigest(program), held = cachedValueLayout;
		if (!checking && held != null && cachedValueLayoutKey == key)
			return held;
		var built = new WasmValueLayout(program);
		cachedValueLayoutKey = key;
		cachedValueLayout = built;
		return built;
	}

	/** Returns a cached immutable `WasmTypeIdPlan` for `program` when declarations, classIds and referenced `IrTypeId`s match. */
	public function typeIdPlan(program:IrProgram, checking:Bool):WasmTypeIdPlan {
		prevFnTypeIds = currFnTypeIds;
		currFnTypeIds = [];
		var seen:Map<Int, Bool> = [], unionIds:Array<Int> = [];
		for (fn in program.functions) {
			var prev = checking ? null : prevFnTypeIds.get(fn.name), ids:Array<Int>;
			if (prev != null && prev.input == fn) {
				ids = prev.typeIds;
				currFnTypeIds.set(fn.name, prev);
			} else {
				ids = collectFunctionTypeIds(fn);
				currFnTypeIds.set(fn.name, {input: fn, typeIds: ids});
			}
			for (id in ids)
				if (!seen.exists(id)) {
					seen.set(id, true);
					unionIds.push(id);
				}
		}
		unionIds.sort((a, b) -> a - b);
		var d = new WideDigest();
		digestDeclarationTables(program, d);
		var classNames = [for (name in program.classIds.ids.keys()) name];
		std.Comparison.sort(classNames);
		d.int(classNames.length);
		for (name in classNames) {
			d.string(name);
			d.int(program.classIds.ids.get(name) ?? 0);
		}
		d.int(unionIds.length);
		for (id in unionIds)
			d.int(id);
		d.finish();
		var key = digestKey(d), held = cachedTypeIdPlan;
		if (!checking && held != null && cachedTypeIdPlanKey == key)
			return held;
		var built = WasmTypeIdPlan.forProgramWithTypeIds(program, unionIds);
		if (checking && held != null && cachedTypeIdPlanKey == key && !built.sameAs(held))
			throw new InternalError("--check-reuse: cached WasmTypeIdPlan differs from fresh plan");
		cachedTypeIdPlanKey = key;
		cachedTypeIdPlan = built;
		return built;
	}

	static function collectFunctionTypeIds(fn:IrFunction):Array<Int> {
		var body = fn.encodedBody(), seen:Map<Int, Bool> = [], ids:Array<Int> = [];
		inline function add(id:Int):Void {
			if (!seen.exists(id)) {
				seen.set(id, true);
				ids.push(id);
			}
		}
		for (index in 0...body.argumentCount())
			add(body.valueTypeId(body.argument(index)));
		add(body.result);
		for (row in body.rows()) {
			var output = body.output(row);
			if (output.exists())
				add(body.valueTypeId(output));
			for (index in 0...body.operandCount(row))
				add(body.valueTypeId(body.operand(row, index)));
			if (body.opcode(row) == compiler.ir.IrOpcode.TypeValue)
				add(body.aux(row));
		}
		return ids;
	}

	/** Returns the flattened `IrObjectTable` for `program` under `key`, reusing it across warm edits when declarations match. */
	public function scalarObjects(program:IrProgram, key:String, checking:Bool):IrObjectTable {
		var held = cachedScalarObjects;
		if (!checking && held != null && cachedScalarObjectsKey == key)
			return held;
		var layout = valueLayout(program, checking);
		var built = IrObjectTable.of([for (object in program.objects)
			object.name => compiler.ir.Ir.IrObjectTools.withFields(object, layout.fields(object.fields))]);
		cachedScalarObjectsKey = key;
		cachedScalarObjects = built;
		return built;
	}

	function new(owner:StoredBackendUnits, model:WasmReferenceModel) {
		this.owner = owner;
		this.model = model;
		fieldStores = new IrFunctionValues<IrFieldStores>(fieldStoresDb, "wasm-field-stores",
			(left, right) -> left.same(right), Decides).keepingLatest();
	}

	/** The cache for a build of the session that owns `units` on `model`; null for a build of no session, which keeps nothing. */
	public static function of(units:Null<StoredBackendUnits>, model:WasmReferenceModel):Null<WasmTargetCache> {
		if (units == null)
			return null;
		var cache = held;
		if (cache == null || cache.owner != units || cache.model != model)
			held = cache = new WasmTargetCache(units, model);
		return cache;
	}

	/**
	 * Every function with a body renumbered in the order its values first appear (`IrBodyBuilder.renumbered`): the Wasm passes
	 * order locals, root slots and the values they add by id, so their output then follows the code alone. With `cache`, an
	 * unchanged function stays the object the last build made, which the later caches go by.
	 */
	public static function canonicalValues(program:IrProgram, cache:Null<WasmTargetCache>,
			checking:Bool):IrProgram {
		var result = program.copy(), builder:Null<IrBodyBuilder> = null;
		// Renumbering reads the function alone.
		if (cache != null)
			cache.renumbered.begin("values", checking);
		for (index in 0...result.functions.length) {
			var fn = result.functions[index], known = cache == null ? null : cache.renumbered.find(fn);
			if (known == null) {
				var body = fn.body;
				if (body == null)
					continue;
				if (builder == null)
					builder = new IrBodyBuilder();
				known = IrFunction.ofBody(IrBodyBuilder.renumbered(body, builder).freeze(false));
				if (cache != null)
					cache.renumbered.keep(fn, known);
			}
			result.functions[index] = known;
		}
		return result;
	}

	/**
	 * Runs `IrVerifier.verifyFunctions` on `program`, reading only the bodies of functions that the last build did not
	 * verify under the same `key` (`declarations`). When `checking` (`--check-reuse`) is true, verifies every function.
	 */
	public function verify(program:IrProgram, key:String, checking:Bool, memo:WasmFunctionMemo):Void {
		memo.begin(key, checking);
		var changed:Map<String, Bool> = [], anyChanged = false;
		for (fn in program.functions)
			if (memo.find(fn) == null) {
				changed.set(fn.name, true);
				anyChanged = true;
			}
		if (!anyChanged && !checking)
			return;
		IrVerifier.verifyFunctions(program, changed);
		for (fn in program.functions)
			if (changed.exists(fn.name))
				memo.keep(fn, fn);
	}

	/**
	 * 128-bit digest of everything `program` declares and every function's signature: what a rewrite of one function reads
	 * of the others. Types are written by their process-wide ids, so the digest holds within one session without allocating
	 * large intermediate strings.
	 */
	public static function declarations(program:IrProgram):String {
		var d = new WideDigest();
		digestDeclarationTables(program, d);
		d.int(program.functions.length);
		for (fn in program.functions) {
			d.string(fn.name);
			switch fn.kind {
				case Ordinary:
					d.int(0);
				case SourceLambda:
					d.int(1);
				default:
					d.int(2);
					d.string(ValueText.of(fn.kind));
			}
			d.int((fn.retention:Int));
			d.int(fn.arguments.length);
			for (argument in fn.arguments) {
				d.string(argument.name);
				d.int(IrTypeIds.id(argument.type));
			}
			d.int(IrTypeIds.id(fn.result));
		}
		d.finish();
		return digestKey(d);
	}

	static function digestDeclarationTables(program:IrProgram, d:WideDigest):Void {
		d.int(program.objects.length);
		for (object in program.objects) {
			d.string(object.name);
			d.string(object.base ?? "");
			d.string(object.boxedValue ?? "");
			d.string(object.inlineEnum ?? "");
			d.string(object.optionalComponents ?? "");
			d.bool(object.isValue);
			d.int(object.interfaces.length);
			for (name in object.interfaces)
				d.string(name);
			var nr = object.nullableResult;
			d.bool(nr != null);
			if (nr != null)
				d.int(IrTypeIds.id(nr));
			var nl = object.nativeLayout;
			d.bool(nl != null);
			if (nl != null) {
				d.string(nl.target);
				d.int(nl.size);
				d.int(nl.alignment);
			}
			d.int(object.fields.length);
			for (field in object.fields) {
				d.string(field.name);
				d.bool(field.nonNull == true);
				d.int(IrTypeIds.id(field.type));
				var fl = field.nativeLayout;
				d.bool(fl != null);
				if (fl != null) {
					d.int(fl.offset);
					d.int(fl.size);
					d.int(fl.alignment);
					d.bool(fl.signed);
					d.bool(fl.inlineRecord);
				}
			}
			d.int(object.methods.length);
			for (method in object.methods) {
				d.string(method.name);
				d.string(method.functionName.name);
			}
		}
		d.int(program.interfaces.length);
		for (entry in program.interfaces) {
			d.string(entry.name);
			d.int(entry.bases.length);
			for (name in entry.bases)
				d.string(name);
			d.int(entry.methods.length);
			for (method in entry.methods) {
				d.string(method.name);
				d.int(method.arguments.length);
				for (type in method.arguments)
					d.int(IrTypeIds.id(type));
				d.int(IrTypeIds.id(method.result));
			}
		}
		d.int(program.enums.length);
		for (entry in program.enums) {
			d.string(entry.name);
			d.string(entry.inlineStorage ?? "");
			d.string(entry.declaration ?? "");
			d.bool(entry.isRecursive == true);
			d.int(entry.cases.length);
			for (enumCase in entry.cases) {
				d.string(enumCase.name);
				d.int(enumCase.params.length);
				for (type in enumCase.params)
					d.int(IrTypeIds.id(type));
			}
		}
		d.int(program.natives.length);
		for (native in program.natives) {
			d.string(native.name);
			d.string(native.library);
			d.string(native.symbol);
			d.int(native.arguments.length);
			for (type in native.arguments)
				d.int(IrTypeIds.id(type));
			d.int(IrTypeIds.id(native.result));
		}
		d.int(program.cNatives.length);
		for (native in program.cNatives)
			d.string(ValueText.of(native));
		d.int(program.staticFields.length);
		for (field in program.staticFields) {
			d.string(field.name);
			d.int(IrTypeIds.id(field.type));
		}
	}

	/** 128-bit digest of what `WasmScalarAbi` planned of the whole program, which decides how each function's calls and signature are rewritten. */
	public static function plan(abi:WasmScalarAbi):String {
		var d = new WideDigest();
		for (id => signature in abi.signatures) {
			d.int(1);
			d.string(id.name());
			d.bool(signature.mutatesReceiver);
			d.bool(signature.throwsReceiver);
			d.int(signature.receiverId);
			d.int(signature.arguments.length);
			for (type in signature.arguments)
				d.int(IrTypeIds.id(type));
			d.int(IrTypeIds.id(signature.result));
		}
		d.int(2);
		for (id in abi.scalarClosures.keys())
			d.string(id.name());
		d.int(3);
		for (id => virtual in abi.scalarVirtuals) {
			d.string(id.name());
			d.int(virtual.targets.length);
			for (target in virtual.targets) {
				d.string(target.typeName);
				d.string(target.clone);
			}
		}
		d.int(4);
		var out = new StringBuilder();
		abi.writeMethodPlan(out);
		d.string(out.toString());
		d.finish();
		return digestKey(d);
	}

	public static inline function digestKey(d:WideDigest):String
		return '${d.first}:${d.second}:${d.third}:${d.fourth}';
}
