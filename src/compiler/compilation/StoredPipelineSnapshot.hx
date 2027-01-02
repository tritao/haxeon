package compiler.compilation;

import compiler.compilation.PipelineSnapshot.PipelineInputs;
import compiler.core.InternalError;
import compiler.ir.Ir.IrProgram;
import compiler.ir.IrFunction;
import compiler.ir.codec.CanonicalIrCodec;
import compiler.ir.codec.IrFunctionTable;
import compiler.ir.pipeline.TargetProfile;
import compiler.query.QueryStore.QueryKeyIdentity;
import compiler.query.QueryStore.QueryObjectTable;
import compiler.query.QueryStore.QueryStoreLoad;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;
import compiler.query.StoredBytes;
import std.bytes.Bytes;
import std.bytes.BytesReader;
import std.bytes.BytesWriter;

/** The large parts of a snapshot, which an edit changes little of and a segment holds as what changed (`StoredBytes`). */
private enum abstract SnapshotPart(Int) to Int {
	/** The program tables the pipeline was given. */
	var InputTables = 0;

	/** The generator facts it was given (`PipelineInputs.factsState`). */
	var Facts = 1;

	/** The program tables of its result. */
	var ResultTables = 2;

	/** The result's classes: their parents, their id ranges and which are created. */
	var Classes = 3;
}

/**
 * Persists the last plain build's `PipelineSnapshot` in the query store (`pipeline-snapshot`) so an unchanged restarted build
 * reuses the final assembled IR directly when every pipeline input matches, skipping the 30+ per-function IR stages without
 * decoding any stored function bodies. Under `--check-reuse`, the pipeline still runs and compares its result against the
 * persisted snapshot.
 */
class StoredPipelineSnapshot extends compiler.query.QueryKind.QueryKindBase {
	public static inline final KIND = "pipeline-snapshot";

	/** The number of `SnapshotPart`s. */
	static inline final PARTS = 4;

	final table:IrFunctionTable;

	/** The snapshot the next save writes, and the one it last wrote or loaded. */
	var recorded:Null<RecordedSnapshot> = null;

	var written:Null<RecordedSnapshot> = null;

	/** By `SnapshotPart`, what the store holds of it. */
	final parts = [for (_ in 0...PARTS) new StoredBytes()];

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

	/** Whether a persisted pipeline snapshot is loaded or pending lazy materialization. */
	public function hasPending():Bool {
		ensureLoaded();
		return pending != null || recorded != null;
	}

	/**
	 * Checks whether the stored snapshot matches `inputs` without decoding its final IR or tables on a function/environment/facts
	 * mismatch. On a full hit (including byte-identical `InputTables`), skips decoding `InputTables` and materializes only the
	 * final result IR.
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
		var resultAt = -1;
		var fnMismatch = try {
			table.withSegment(held.segment, () -> {
				reader.seek(held.functionsAt);
				var mismatch = matchFunctionList(reader, table, inputs.functions, "function");
				if (mismatch == null)
					mismatch = matchFunctionList(reader, table, inputs.initializers, "initializer");
				if (mismatch == null)
					resultAt = reader.tell();
				mismatch;
			});
		} catch (error:Exception) {
			reader.seek(savedPos);
			throw error;
		};
		reader.seek(savedPos);
		if (fnMismatch != null)
			return {snapshot: null, mismatch: fnMismatch};
		var afterFacts = inputs.factsState ?? (inputs.facts != null ? inputs.facts.inputState(profile) : null);
		if (afterFacts == null || parts[SnapshotPart.Facts].bytes().toString() != afterFacts)
			return {snapshot: null, mismatch: "generator facts"};
		var tablesDigest = CanonicalIrCodec.digestTables(inputs.tables);
		if (resultAt >= 0 && tablesDigest.first == held.tablesDigest0 && tablesDigest.second == held.tablesDigest1
			&& tablesDigest.third == held.tablesDigest2 && tablesDigest.fourth == held.tablesDigest3) {
			var loaded = materializeResultOnly(held, resultAt, inputs, afterFacts, profile);
			return {snapshot: loaded.snapshot, mismatch: null};
		}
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

	override public function dropValues():Void {
		recorded = null;
		written = null;
		pending = null;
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
			current.factsState = facts.inputState(profile);
		}
		output.text(inputs.environment);
		var tablesDigest = CanonicalIrCodec.digestTables(inputs.tables);
		output.int(tablesDigest.first);
		output.int(tablesDigest.second);
		output.int(tablesDigest.third);
		output.int(tablesDigest.fourth);
		final last = written;
		for (part in 0...PARTS)
			parts[part].write(output, encodePart(cast part, current), since != 0,
				() -> last == null ? null : encodePart(cast part, last));
		writeFunctions(inputs.functions, output);
		writeFunctions(inputs.initializers, output);
		writeFunctions(ir.functions, output);
		writeStringMap(ir.positionalFingerprints, output);
		writeSymbolSet(ir.prunedFunctions, output);
		writeSymbolSet(ir.stubbedFunctions, output);
		writeFlagMap(ir.uninitializedGlobals, output);
		writeOptionalSymbolSet(ir.reachedNatives, output);
		var mainFunction = ir.mainFunction;
		output.flag(mainFunction != null);
		if (mainFunction != null)
			output.text(mainFunction);
		written = current;
	}

	static function encodePart(part:SnapshotPart, recorded:RecordedSnapshot):Bytes {
		var ir = recorded.snapshot.ir;
		return switch part {
			case InputTables: CanonicalIrCodec.encodeTables(recorded.snapshot.inputs.tables);
			case Facts: Bytes.ofString(recorded.factsState ?? "");
			case ResultTables: CanonicalIrCodec.encodeTables(ir);
			default: encodeClasses(ir);
		};
	}

	override function loadKeys(input:QueryStoreReader):Void {}

	override function loadMemos(input:QueryStoreReader, load:QueryStoreLoad):Void {
		if (!input.flag())
			return;
		var environment = input.text();
		var d0 = input.int(), d1 = input.int(), d2 = input.int(), d3 = input.int();
		for (part in parts)
			part.load(input);
		var functionsAt = input.tell();
		recorded = null;
		written = null;
		pending = {
			reader: input,
			segment: table.currentSegment(),
			environment: environment,
			tablesDigest0: d0,
			tablesDigest1: d1,
			tablesDigest2: d2,
			tablesDigest3: d3,
			functionsAt: functionsAt
		};
	}

	function materializeResultOnly(held:PendingSnapshot, resultAt:Int, inputs:PipelineInputs, factsState:String,
			profile:TargetProfile):RecordedSnapshot {
		pending = null;
		var input = held.reader, savedPos = input.tell();
		var loaded = try {
			table.withSegment(held.segment, () -> {
				input.seek(resultAt);
				var ir = CanonicalIrCodec.decodeTables(parts[SnapshotPart.ResultTables].bytes());
				decodeClasses(parts[SnapshotPart.Classes].bytes(), ir);
				ir.functions = readFunctions(input);
				ir.positionalFingerprints = readStringMap(input);
				ir.prunedFunctions = readSymbolSet(input);
				ir.stubbedFunctions = readSymbolSet(input);
				ir.uninitializedGlobals = readFlagMap(input);
				ir.reachedNatives = readOptionalSymbolSet(input);
				ir.mainFunction = input.flag() ? input.text() : null;
				({
					snapshot: new PipelineSnapshot(inputs, ir, profile),
					factsState: factsState,
					profile: profile
				}:RecordedSnapshot);
			});
		} catch (error:Exception) {
			input.seek(savedPos);
			throw error;
		};
		input.seek(savedPos);
		recorded = loaded;
		written = loaded;
		return loaded;
	}

	function materializePending():Null<RecordedSnapshot> {
		var held = pending;
		if (held == null)
			return recorded;
		pending = null;
		var input = held.reader, savedPos = input.tell();
		var loaded = try {
			table.withSegment(held.segment, () -> {
				var tables = CanonicalIrCodec.decodeTables(parts[SnapshotPart.InputTables].bytes()),
					factsState = parts[SnapshotPart.Facts].bytes().toString();
				input.seek(held.functionsAt);
				var functions = readFunctions(input),
					initializers = readFunctions(input),
					ir = CanonicalIrCodec.decodeTables(parts[SnapshotPart.ResultTables].bytes());
				decodeClasses(parts[SnapshotPart.Classes].bytes(), ir);
				ir.functions = readFunctions(input);
				ir.positionalFingerprints = readStringMap(input);
				ir.prunedFunctions = readSymbolSet(input);
				ir.stubbedFunctions = readSymbolSet(input);
				ir.uninitializedGlobals = readFlagMap(input);
				ir.reachedNatives = readOptionalSymbolSet(input);
				ir.mainFunction = input.flag() ? input.text() : null;
				var inputs:PipelineInputs = {
					functions: functions,
					initializers: initializers,
					tables: tables,
					facts: null,
					factsState: factsState,
					environment: held.environment
				};
				({
					snapshot: new PipelineSnapshot(inputs, ir),
					factsState: factsState,
					profile: null
				}:RecordedSnapshot);
			});
		} catch (error:Exception) {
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

	static function encodeClasses(ir:IrProgram):Bytes {
		var output = new BytesWriter();
		writeRows(output, ir.classIds.parents, parent -> writeName(output, parent));
		writeRows(output, ir.classIds.subtrees, range -> {
			output.writeInt32(range.first);
			output.writeInt32(range.end);
		});
		writeRows(output, ir.createdClasses, created -> output.writeUInt8(created ? 1 : 0));
		return output.toBytes();
	}

	/** Sets what `encodeClasses` wrote in `ir`. */
	static function decodeClasses(bytes:Bytes, ir:IrProgram):Void {
		var input = new BytesReader(bytes);
		var parents:Map<String, String> = [],
			subtrees:Map<String, {final first:Int;
		final end:Int;
		}> = [],
			created:Map<String, Bool> = [];
		var hasParents = readRows(input, name -> parents.set(name, readName(input))),
			hasSubtrees = readRows(input, name -> {
				var first = input.readInt32(), end = input.readInt32();
				subtrees.set(name, {first: first, end: end});
			}),
				hasCreated = readRows(input, name -> created.set(name, input.readUInt8() != 0));
		ir.classIds = {
			ids: ir.classIds.ids,
			next: ir.classIds.next,
			ofProgram: ir.classIds.ofProgram,
			parents: hasParents ? parents : null,
			subtrees: hasSubtrees ? subtrees : null
		};
		ir.createdClasses = hasCreated ? created : null;
	}

	/** Writes each name of `rows`, in order, followed by what `row` writes of its value, or that there is no table. */
	static function writeRows<V>(output:BytesWriter, rows:Null<Map<String, V>>, row:(V) -> Void):Void {
		if (rows == null) {
			output.writeInt32(-1);
			return;
		}
		var entries = [for (name => value in rows) {name: name, value: value}];
		entries.sort((left, right) -> std.Comparison.compare(left.name, right.name));
		output.writeInt32(entries.length);
		for (entry in entries) {
			writeName(output, entry.name);
			row(entry.value);
		}
	}

	static function readRows(input:BytesReader, row:(String) -> Void):Bool {
		var count = input.readInt32();
		for (_ in 0...count)
			row(readName(input));
		return count >= 0;
	}

	static function writeName(output:BytesWriter, name:String):Void {
		var bytes = Bytes.ofString(name);
		output.writeInt32(bytes.length);
		output.writeBytes(bytes);
	}

	static function readName(input:BytesReader):String
		return input.readString(input.readInt32());

	static function writeStringMap(values:Map<String, String>, output:QueryStoreWriter):Void {
		var keys = [for (key in values.keys()) key];
		std.Comparison.sort(keys);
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
		std.Comparison.sort(keys);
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

	static function writeSymbolSet(values:compiler.core.Symbol.SymbolMap<Bool>, output:QueryStoreWriter):Void {
		var keys = [for (key in values.keys()) if (values.get(key) == true) key.name()];
		std.Comparison.sort(keys);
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
	final tablesDigest0:Int;
	final tablesDigest1:Int;
	final tablesDigest2:Int;
	final tablesDigest3:Int;
	final functionsAt:Int;
}
