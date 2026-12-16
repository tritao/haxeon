package compiler.compilation;

import compiler.compilation.PipelineSnapshot.PipelineInputs;
import compiler.core.InternalError;
import compiler.ir.IrFunction;
import compiler.ir.codec.CanonicalIrCodec;
import compiler.ir.codec.IrFunctionTable;
import compiler.ir.pipeline.TargetProfile;
import compiler.query.QueryStore.QueryKeyIdentity;
import compiler.query.QueryStore.QueryObjectTable;
import compiler.query.QueryStore.QueryStoreLoad;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;

/**
 * Persists the last plain build's `PipelineSnapshot` in the query store (`pipeline-snapshot`) so an unchanged restarted build
 * reuses the final assembled IR directly when every pipeline input matches, skipping the 30+ per-function IR stages without
 * decoding any stored function bodies. Under `--check-reuse`, the pipeline still runs and compares its result against the
 * persisted snapshot.
 */
@:nullSafety(Strict)
class StoredPipelineSnapshot extends compiler.query.QueryKind.QueryKindBase {
	public static inline final KIND = "pipeline-snapshot";

	final table:IrFunctionTable;

	/** The snapshot the next save writes, and the one it last wrote or loaded. */
	var recorded:Null<RecordedSnapshot> = null;

	var written:Null<RecordedSnapshot> = null;

	/** Lazily held header of a stored snapshot, avoiding full IR + map decoding when inputs do not match. */
	var pending:Null<PendingSnapshot> = null;

	public function new(table:IrFunctionTable) {
		super(KIND);
		this.table = table;
		keyIdentity = QueryKeyIdentity.unnamed();
	}

	override function supportsLazyLoad():Bool
		return true;

	override function requiredTable():Null<QueryObjectTable>
		return table;

	/** The persisted pipeline snapshot, loaded lazily on first use, or null when the store held none. */
	public function snapshot():Null<PipelineSnapshot> {
		ensureLoaded();
		if (recorded == null && pending != null)
			materializePending();
		var current = recorded;
		return current == null ? null : current.snapshot;
	}

	/**
	 * Checks whether the stored snapshot matches `inputs` without decoding its final IR or tables on a function/environment/facts
	 * mismatch. Materializes and returns the full `PipelineSnapshot` only when those cheap checks pass.
	 */
	public function match(inputs:PipelineInputs, profile:TargetProfile):{
		snapshot:Null<PipelineSnapshot>,
		mismatch:Null<String>
	} {
		ensureLoaded();
		var current = recorded;
		if (current != null)
			return {snapshot: current.snapshot, mismatch: current.snapshot.mismatch(inputs, profile)};
		var held = pending;
		if (held == null)
			return {snapshot: null, mismatch: "no earlier build"};
		if (held.environment != inputs.environment)
			return {snapshot: null, mismatch: "environment"};
		var reader = held.reader;
		var savedPos = reader.tell();
		var fnMismatch = try {
			table.withSegment(held.segment, () -> {
				reader.seek(held.functionsAt);
				var mismatch = matchFunctionList(reader, table, inputs.functions, "function");
				if (mismatch == null)
					mismatch = matchFunctionList(reader, table, inputs.initializers, "initializer");
				mismatch;
			});
		} catch (error:haxe.Exception) {
			reader.seek(savedPos);
			throw error;
		};
		reader.seek(savedPos);
		if (fnMismatch != null)
			return {snapshot: null, mismatch: fnMismatch};
		var afterFacts = inputs.factsState ?? (inputs.facts != null ? inputs.facts.inputState(profile) : null);
		if (afterFacts == null || held.factsState != afterFacts)
			return {snapshot: null, mismatch: "generator facts"};
		var loaded = materializePending();
		return loaded == null ? {snapshot: null, mismatch: "no earlier build"} : {
			snapshot: loaded.snapshot,
			mismatch: loaded.snapshot.mismatch(inputs, profile)
		};
	}

	static function matchFunctionList(reader:QueryStoreReader, table:IrFunctionTable, next:Array<IrFunction>,
			label:String):Null<String> {
		var count = reader.count();
		if (count != next.length)
			return '$label count $count -> ${next.length}';
		for (index in 0...count) {
			var prev = table.loadedAt(reader.int());
			if (!compiler.ir.codec.IrFunctionStateEquality.same(prev, next[index]))
				return '$label ${next[index].name}';
		}
		return null;
	}

	/**
	 * Records `snapshot` for the next query store save. A snapshot whose final IR is the same object already held (reused from
	 * the store unchanged) leaves the kind clean so an unchanged restart writes no delta.
	 */
	public function record(snapshot:PipelineSnapshot):Void {
		ensureLoaded();
		var current = recorded;
		if (current != null && current.snapshot.ir == snapshot.ir)
			return;
		var factsState = snapshot.inputs.factsState;
		if (factsState == null && (snapshot.inputs.facts == null || snapshot.profile == null))
			return;
		pending = null;
		recorded = {
			snapshot: snapshot,
			factsState: factsState,
			profile: snapshot.profile
		};
	}

	override function changedSince(since:Int):Bool
		return recorded != written;

	override function save(output:QueryStoreWriter, since:Int):Void {
		if (recorded == null && pending != null && since == 0)
			materializePending();
		var current = recorded;
		var shouldWrite = current != null && (since == 0 || current != written);
		output.flag(shouldWrite);
		if (!shouldWrite || current == null)
			return;
		var inputs = current.snapshot.inputs, ir = current.snapshot.ir;
		var factsState = current.factsState;
		if (factsState == null) {
			var facts = inputs.facts, profile = current.profile;
			if (facts == null || profile == null)
				throw new InternalError("StoredPipelineSnapshot cannot serialize inputs without ProgramFacts and TargetProfile");
			factsState = facts.inputState(profile);
			current.factsState = factsState;
		}
		output.text(inputs.environment);
		output.bytes(CanonicalIrCodec.encodeTables(inputs.tables));
		output.text(factsState);
		writeFunctions(inputs.functions, output);
		writeFunctions(inputs.initializers, output);
		output.bytes(CanonicalIrCodec.encodeTables(ir));
		writeOptionalStringMap(ir.classIds.parents, output);
		writeOptionalSubtrees(ir.classIds.subtrees, output);
		writeFunctions(ir.functions, output);
		writeStringMap(ir.positionalFingerprints, output);
		writeSymbolSet(ir.prunedFunctions, output);
		writeSymbolSet(ir.stubbedFunctions, output);
		writeFlagMap(ir.uninitializedGlobals, output);
		writeOptionalSymbolSet(ir.reachedNatives, output);
		writeOptionalFlagMap(ir.createdClasses, output);
		var mainFunction = ir.mainFunction;
		output.flag(mainFunction != null);
		if (mainFunction != null)
			output.text(mainFunction);
		written = current;
	}

	override function loadKeys(input:QueryStoreReader):Void {}

	override function loadMemos(input:QueryStoreReader, load:QueryStoreLoad):Void {
		if (!input.flag())
			return;
		var environment = input.text(), tablesAt = input.tell();
		input.skipBytes();
		var factsState = input.text(), functionsAt = input.tell();
		recorded = null;
		written = null;
		pending = {
			reader: input,
			segment: table.currentSegment(),
			environment: environment,
			tablesAt: tablesAt,
			factsState: factsState,
			functionsAt: functionsAt
		};
	}

	function materializePending():Null<RecordedSnapshot> {
		var held = pending;
		if (held == null)
			return recorded;
		pending = null;
		var input = held.reader, savedPos = input.tell();
		var loaded = try {
			table.withSegment(held.segment, () -> {
				input.seek(held.tablesAt);
				var tables = CanonicalIrCodec.decodeTables(input.bytes());
				input.seek(held.functionsAt);
				var functions = readFunctions(input),
					initializers = readFunctions(input),
					ir = CanonicalIrCodec.decodeTables(input.bytes()),
					parents = readOptionalStringMap(input),
					subtrees = readOptionalSubtrees(input);
				ir.classIds = {
					ids: ir.classIds.ids,
					next: ir.classIds.next,
					ofProgram: ir.classIds.ofProgram,
					parents: parents,
					subtrees: subtrees
				};
				ir.functions = readFunctions(input);
				ir.positionalFingerprints = readStringMap(input);
				ir.prunedFunctions = readSymbolSet(input);
				ir.stubbedFunctions = readSymbolSet(input);
				ir.uninitializedGlobals = readFlagMap(input);
				ir.reachedNatives = readOptionalSymbolSet(input);
				ir.createdClasses = readOptionalFlagMap(input);
				ir.mainFunction = input.flag() ? input.text() : null;
				var inputs:PipelineInputs = {
					functions: functions,
					initializers: initializers,
					tables: tables,
					facts: null,
					factsState: held.factsState,
					environment: held.environment
				};
				({
					snapshot: new PipelineSnapshot(inputs, ir),
					factsState: held.factsState,
					profile: null
				}:RecordedSnapshot);
			});
		} catch (error:haxe.Exception) {
			input.seek(savedPos);
			throw error;
		};
		input.seek(savedPos);
		recorded = loaded;
		written = loaded;
		return loaded;
	}

	function writeFunctions(functions:Array<IrFunction>, output:QueryStoreWriter):Void {
		output.count(functions.length);
		for (fn in functions)
			output.int(table.numberOf(fn));
	}

	function readFunctions(input:QueryStoreReader):Array<IrFunction>
		return [for (_ in 0...input.count()) table.loadedAt(input.int())];

	static function writeOptionalStringMap(values:Null<Map<String, String>>, output:QueryStoreWriter):Void {
		output.flag(values != null);
		if (values != null)
			writeStringMap(values, output);
	}

	static function readOptionalStringMap(input:QueryStoreReader):Null<Map<String, String>>
		return input.flag() ? readStringMap(input) : null;

	static function writeOptionalSubtrees(values:Null<Map<String, {final first:Int;
	final end:Int;
	}>>,
		output:QueryStoreWriter):Void {
		output.flag(values != null);
		if (values == null)
			return;
		var keys = [for (key in values.keys()) key];
		keys.sort(Reflect.compare);
		output.count(keys.length);
		for (key in keys) {
			var range = values.get(key);
			output.text(key);
			output.scalar(range == null ? 0 : range.first);
			output.scalar(range == null ? 0 : range.end);
		}
	}

	static function readOptionalSubtrees(input:QueryStoreReader):Null<Map<String, {final first:Int;
	final end:Int;
	}>> {
		if (!input.flag())
			return null;
		var result:Map<String, {final first:Int;
		final end:Int;
		}> = [];
		for (_ in 0...input.count()) {
			var key = input.text(), first = input.scalar(), end = input.scalar();
			result.set(key, {first: first, end: end});
		}
		return result;
	}

	static function writeStringMap(values:Map<String, String>, output:QueryStoreWriter):Void {
		var keys = [for (key in values.keys()) key];
		keys.sort(Reflect.compare);
		output.count(keys.length);
		for (key in keys) {
			output.text(key);
			output.text(values.get(key) ?? "");
		}
	}

	static function readStringMap(input:QueryStoreReader):Map<String, String> {
		var result:Map<String, String> = [];
		for (_ in 0...input.count()) {
			var key = input.text();
			result.set(key, input.text());
		}
		return result;
	}

	static function writeFlagMap(values:Map<String, Bool>, output:QueryStoreWriter):Void {
		var keys = [for (key in values.keys()) if (values.get(key) == true) key];
		keys.sort(Reflect.compare);
		output.count(keys.length);
		for (key in keys)
			output.text(key);
	}

	static function readFlagMap(input:QueryStoreReader):Map<String, Bool> {
		var result:Map<String, Bool> = [];
		for (_ in 0...input.count())
			result.set(input.text(), true);
		return result;
	}

	static function writeOptionalFlagMap(values:Null<Map<String, Bool>>, output:QueryStoreWriter):Void {
		output.flag(values != null);
		if (values != null)
			writeFlagMap(values, output);
	}

	static function readOptionalFlagMap(input:QueryStoreReader):Null<Map<String, Bool>>
		return input.flag() ? readFlagMap(input) : null;

	static function writeSymbolSet(values:compiler.core.Symbol.SymbolMap<Bool>, output:QueryStoreWriter):Void {
		var keys = [for (key in values.keys()) if (values.get(key) == true) key.name()];
		keys.sort(Reflect.compare);
		output.count(keys.length);
		for (key in keys)
			output.text(key);
	}

	static function readSymbolSet(input:QueryStoreReader):compiler.core.Symbol.SymbolMap<Bool> {
		var result = new compiler.core.Symbol.SymbolMap<Bool>();
		for (_ in 0...input.count())
			result.set(compiler.core.Symbol.SymbolTable.intern(input.text()), true);
		return result;
	}

	static function writeOptionalSymbolSet(values:Null<compiler.core.Symbol.SymbolMap<Bool>>,
			output:QueryStoreWriter):Void {
		output.flag(values != null);
		if (values != null)
			writeSymbolSet(values, output);
	}

	static function readOptionalSymbolSet(input:QueryStoreReader):Null<compiler.core.Symbol.SymbolMap<Bool>>
		return input.flag() ? readSymbolSet(input) : null;
}

private typedef RecordedSnapshot = {
	final snapshot:PipelineSnapshot;
	var factsState:Null<String>;
	final profile:Null<TargetProfile>;
}

private typedef PendingSnapshot = {
	final reader:QueryStoreReader;
	final segment:compiler.ir.codec.IrFunctionTable.IrFunctionSegment;
	final environment:String;
	final tablesAt:Int;
	final factsState:String;
	final functionsAt:Int;
}
