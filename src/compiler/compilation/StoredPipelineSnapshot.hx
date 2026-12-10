package compiler.compilation;

import compiler.compilation.PipelineSnapshot.PipelineInputs;
import compiler.core.InternalError;
import compiler.ir.codec.CanonicalIrCodec;
import compiler.ir.codec.IrFunctionTable;
import compiler.ir.model.IrFunction;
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
		var current = recorded;
		return current == null ? null : current.snapshot;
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
		recorded = {
			snapshot: snapshot,
			factsState: factsState,
			profile: snapshot.profile
		};
	}

	override function changedSince(since:Int):Bool
		return recorded != written;

	override function save(output:QueryStoreWriter, since:Int):Void {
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
		writeFlagMap(ir.prunedFunctions, output);
		writeFlagMap(ir.stubbedFunctions, output);
		writeFlagMap(ir.uninitializedGlobals, output);
		writeOptionalFlagMap(ir.reachedNatives, output);
		writeOptionalFlagMap(ir.createdClasses, output);
		written = current;
	}

	override function loadKeys(input:QueryStoreReader):Void {}

	override function loadMemos(input:QueryStoreReader, load:QueryStoreLoad):Void {
		if (!input.flag())
			return;
		var environment = input.text(),
			tables = CanonicalIrCodec.decodeTables(input.bytes()),
			factsState = input.text(),
			functions = readFunctions(input),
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
		ir.prunedFunctions = readFlagMap(input);
		ir.stubbedFunctions = readFlagMap(input);
		ir.uninitializedGlobals = readFlagMap(input);
		ir.reachedNatives = readOptionalFlagMap(input);
		ir.createdClasses = readOptionalFlagMap(input);
		var inputs:PipelineInputs = {
			functions: functions,
			initializers: initializers,
			tables: tables,
			facts: null,
			factsState: factsState,
			environment: environment
		};
		var loaded:RecordedSnapshot = {
			snapshot: new PipelineSnapshot(inputs, ir),
			factsState: factsState,
			profile: null
		};
		recorded = loaded;
		written = loaded;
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
}

private typedef RecordedSnapshot = {
	final snapshot:PipelineSnapshot;
	var factsState:Null<String>;
	final profile:Null<TargetProfile>;
}
