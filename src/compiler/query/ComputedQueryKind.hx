package compiler.query;

import compiler.core.IntColumn;
import compiler.core.InternalError;
import compiler.query.QueryErrors.QueryCycle;
import compiler.query.QueryErrors.QueryReuseMismatch;
import compiler.query.QueryKind.QueryKindBase;
import compiler.query.QueryKind.QueryRead;
import compiler.query.QueryStoreFormat.QueryStoreFormat;

typedef ComputedValueReader<V> = (compiler.query.QueryStore.QueryStoreReader, Int) -> V;

/**
 * A kind whose values are too large to digest, such as what a stage made of a function, computed per key: on demand by
 * `compute` when the kind has one, or by a stage in its own run (`current`, `begin`, `end`), as a pass rewrites the program's
 * functions in order. A recomputed value `same` as the one kept keeps that one and the revision it changed at (early cutoff by
 * equality): its readers verify without computing, and a reader that compares by identity finds the object it saw before.
 * Values are compared only where a key was computed again, never digested.
 *
 * The memos are columns by slot: a key's place in the kind, given the first time the key is asked for (`slotFor`) and given again
 * once its memo is dropped, so the columns are as long as the kind holds keys, whatever the numbers of the keys. Only the slot of
 * each key is by key. A read of the kind is of a slot (`QueryRead`), so a verification reads the change of a key verified in the
 * revision without a call (`QueryKindBase.changeIfVerified`), and a stage that holds a key looks its slot up once.
 *
 * Verifying a key whose reads did not change reads a few Ints and allocates nothing: no frame, no handler, no element of an array
 * of arrays (which HashLink casts on each read); computing one allocates nothing of the engine's either, as its reads go from the
 * database's frame into one pool of Ints. A computation that throws ends the build: the next build drops the frames it left
 * (`QueryDatabase.newRevision`).
 *
 * Shares one erased class across value types to avoid duplicating the query machinery and DynamicAccess wrappers per reference type.
 */
class ComputedQueryKind<V> extends QueryKindBase {
	final same:(V, V) -> Bool;
	final compute:Null<(QueryDatabase, Int) -> V>;
	final keyName:Null<(Int) -> String>;

	/**
	 * Whether the values describe the state a build is made from (a module's declaration keys, the names every module sees), put by
	 * the stage from that state: a rollback to a commit before a value was put drops it, so the kind holds what the state it returns to
	 * held (`forgetStateAfter`).
	 */
	final ofState:Bool;

	/** By key, its slot plus one; 0 for a key without one. */
	var slots = new NarrowColumn();

	/**
	 * By slot, its key, -1 for a slot given back (`drop`); how many slots were given, and the slots given back, which the next new
	 * keys take. The columns by slot are as long as `reserve` or the slots given asked for: a stage reserves what it runs on.
	 */
	var keys = new NarrowColumn();

	var given = 0;
	var free:Array<Int> = [];

	/** What the store's last segment lacks of the slots' keys (`writeKeys`). */
	final storedKeys = new StoredKeys();

	// The memos, by slot, besides `verifiedAt` and `changes`: the value, the revision it was computed at, and where in `pool` what
	// its computation read starts (0 for nothing).
	var values:Array<Null<V>> = [];
	var computedAt = new NarrowColumn();
	var readsAt = new NarrowColumn();

	/**
	 * The memos' reads (`QueryRead`), each memo's in one run after the count of its reads; the run at 0 is empty, the run of every
	 * memo that read nothing. A run a memo no longer has is garbage until `compact`.
	 */
	var pool = IntColumn.of([0]);

	var garbage = 0;

	/** The entries `values` and `pool` have room for since they were last held between builds (`Arrays.fitted`). */
	var valuesRoom = 0;

	var poolRoom = 0;

	/** How many verifications of this kind are under way: the pool is compacted only when none is, as they index it. */
	var verifying = 0;

	/** The last revision a memo was verified or computed at: a sweep leaves a kind the build did not use alone. */
	var usedAt = 0;

	/** Whether a key gained a memo since the last sweep: a kind that gained none holds no more memos than the sweep left. */
	var grown = false;

	/** Whether this kind has gained a new slot since the last sweep. */
	public inline function hasGrown():Bool
		return grown;

	/** Marks this kind to sweep unused slots at build end (callers must have held every live slot in this revision). */
	public inline function markSweepNeeded():Void
		grown = true;

	/**
	 * How many times a rollback dropped memos of this kind (`forgetComputedAfter`), or a clear all of them: what keeps slots of the
	 * kind past a build holds them while this is what it was then, as a dropped slot is given to the next new key. A sweep drops
	 * only memos the build did not use, which no such holder made in it names.
	 */
	public var rollbackDrops(default, null) = 0;

	/**
	 * Counts the memos dropped, by whatever dropped them, and the columns cleared: what a holder keeps by slot needs clearing
	 * only after one of these (`IrStageQueries.pruneDroppedSlots`).
	 */
	public var drops(default, null) = 0;

	/**
	 * The slots whose value independent segments of a store disagree on: each segment's memos were made over its own, so whichever
	 * value the slot keeps, it changed for the others' (`QueryDatabase.disagreedAt`).
	 */
	final disagreed:Map<Int, Bool> = [];

	/** Whether segments loaded since the last call disagree on a value of this kind. */
	public function takeDisagreement():Bool {
		ensureLoaded();
		var found = !compiler.core.Maps.isEmpty(disagreed);
		disagreed.clear();
		return found;
	}

	/** The last revision at which the value in `slot` changed (without triggering verification). */
	public inline function valueChangedRevision(slot:Int):Int
		return slot >= 0 && slot < changes.length ? changes[slot] : 0;

	/**
	 * A kind whose values `compute` makes, reading other queries only through the database, or, without it, that a stage computes
	 * in its own run. A cycle is an error.
	 */
	public function new(name:String, @:escaping same:(V, V) -> Bool, ?compute:(QueryDatabase, Int) -> V,
			?keyName:(Int) -> String,
			ofState:Bool = false) {
		super(name);
		this.same = same;
		this.compute = compute;
		this.keyName = keyName;
		this.ofState = ofState;
	}

	/** How the values are written to a store; null for a kind that is not persisted (`persistAs`). */
	var codec:Null<compiler.query.QueryStore.QueryValueCodec<V>> = null;

	/** The object table this kind's codec reads from during `loadMemos`, or null if unspecified. */
	var requiredStoreTable:Null<compiler.query.QueryStore.QueryObjectTable> = null;

	override function supportsLazyLoad():Bool
		return true;

	override function requiredTable():Null<compiler.query.QueryStore.QueryObjectTable>
		return requiredStoreTable;

	override function needsAllTables():Bool
		return false;

	/** Whether loaded values are decoded on first read (`persistLazyAs`) instead of during `loadMemos`. */
	var lazy = false;

	/** Captures any segment-scoped state needed to decode lazy values after `finishLoad`, once per segment. */
	var lazyCapture:Null<() -> ComputedValueReader<V>> = null;

	/** For values loaded lazily from a query store: the segment reader, byte offset, and decoder until first read. */
	var lazyReaders:Array<Null<compiler.query.QueryStore.QueryStoreReader>> = [];

	var lazyOffsets = new NarrowColumn();
	var lazyDecoders:Array<Null<ComputedValueReader<V>>> = [];

	/**
	 * Writes the kind to a store, its keys named by `identity` and its values written by `codec` (ADR 0025 decision 4, the Value
	 * policy): a stage reads a memo's value as soon as it finds it holds (`current`, `value`), so a memo cannot be loaded without it.
	 * A loaded memo keeps its slot, which is what its readers recorded.
	 */
	public function persistAs(identity:compiler.query.QueryStore.QueryKeyIdentity,
			codec:compiler.query.QueryStore.QueryValueCodec<V>,
			?table:compiler.query.QueryStore.QueryObjectTable):ComputedQueryKind<V> {
		keyIdentity = identity;
		this.codec = codec;
		this.requiredStoreTable = table;
		return this;
	}

	/**
	 * Like `persistAs`, but wraps each saved value in a section so `loadMemos` skips over it and records its offset without
	 * decoding it until `value`, `kept`, `end`/`put` comparison, or full-store compaction (`save` with `since == 0`) reads it.
	 * When decoding needs segment-scoped tables that `finishLoad` clears, `captureSegment` is called once per loaded segment to
	 * snapshot them into a decoder closure.
	 */
	public function persistLazyAs(identity:compiler.query.QueryStore.QueryKeyIdentity,
			codec:compiler.query.QueryStore.QueryValueCodec<V>,
			@:escaping ?captureSegment:() -> ComputedValueReader<V>,
			?table:compiler.query.QueryStore.QueryObjectTable):ComputedQueryKind<V> {
		keyIdentity = identity;
		this.codec = codec;
		this.lazy = true;
		this.lazyCapture = captureSegment;
		this.requiredStoreTable = table;
		if (keys.length > 0) {
			lazyReaders.resize(keys.length);
			lazyOffsets.extend(keys.length);
			lazyDecoders.resize(keys.length);
		}
		return this;
	}

	/** How a value is fingerprinted in a store, for a kind persisted by fingerprint (`persistByFingerprint`); else null. */
	var fingerprint:Null<(V) -> std.bytes.Bytes> = null;

	/**
	 * By slot, the fingerprint a load gave a memo in place of its value, until a build puts a value (`put`): empty but after a load.
	 */
	final loadedFingerprints:Map<Int, std.bytes.Bytes> = [];

	/**
	 * Writes the kind to a store by fingerprint (ADR 0025 decision 4, the Fingerprint policy), for a kind whose values a build puts
	 * (`put`) and a store cannot hold: each memo's value as `fingerprint` encodes it, equal for two values exactly when they are
	 * `same`. A loaded memo has no value until a build puts one; an equal one keeps the revision the memo changed at, so the memos
	 * that read it hold.
	 */
	public function persistByFingerprint(identity:compiler.query.QueryStore.QueryKeyIdentity,
			@:escaping fingerprint:(V) -> std.bytes.Bytes):ComputedQueryKind<V> {
		keyIdentity = identity;
		this.fingerprint = fingerprint;
		return this;
	}

	override function changedSince(since:Int):Bool {
		if (pendingDatabase != null)
			return false;
		for (slot in 0...given)
			if (keys[slot] >= 0 && verifiedAt[slot] != 0 && computedAt[slot] > since)
				return true;
		return false;
	}

	override function keysFollowEarlierSegments():Bool
		return true;

	/**
	 * Writes the key of every slot, as what changed since the last segment when there is one, so that a read of a slot in this
	 * segment or a later one can be found again, and the memos computed after revision `since`, with their values. Dense key tables and uniform revisions/empty reads are packed
	 * into a single tag word per memo.
	 */
	override function save(output:compiler.query.QueryStore.QueryStoreWriter, since:Int):Void
		writeSlots(output, since, null);

	/** Use the sparse key encoding to preserve the slot numbers referenced by other memos. */
	public function snapshotKeys(@:escaping include:(Int) -> Bool):compiler.query.QueryDatabase.QuerySnapshotSection
		return {kind: this, write: output -> writeSlots(output, 0, include)};

	function writeSlots(output:compiler.query.QueryStore.QueryStoreWriter, since:Int,
			include:Null<(Int) -> Bool>):Void {
		ensureLoaded();
		var identity = keyIdentity, codec = this.codec, fingerprint = this.fingerprint;
		if (identity == null || (codec == null && fingerprint == null))
			return;
		writeKeys(output, identity, since != 0, include);
		var written = [];
		for (slot in 0...given) {
			var key = keys[slot];
			if (key >= 0 && verifiedAt[slot] != 0 && computedAt[slot] > since && (include == null || include(key)))
				written.push(slot);
		}
		output.int(written.length);
		if (written.length == 0)
			return;
		var first = written[0],
			commonVerified = verifiedAt[first],
			commonChanged = changes[first],
			commonComputed = computedAt[first];
		output.int(commonVerified);
		output.int(commonChanged);
		output.int(commonComputed);
		var previousSlot = -1;
		var batchPrepare = codec != null ? codec.prepareSave : null;
		var batchFinish = codec != null ? codec.finishSave : null;
		if (codec != null && batchPrepare != null && written.length >= 64) {
			var batchValues:Array<V> = [];
			var batchStart = 0;
			while (batchStart < written.length) {
				var batchEnd = batchStart + 2048;
				if (batchEnd > written.length)
					batchEnd = written.length;
				batchValues.truncate(0);
				for (i in batchStart...batchEnd) {
					var slot = written[i];
					var value = values[slot];
					if (value == null && lazy && lazyReaders[slot] != null)
						value = decodeSlot(slot);
					batchValues.push(cast value);
				}
				batchPrepare(batchValues);
				try {
					for (i in batchStart...batchEnd) {
						var slot = written[i];
						previousSlot = writeMemoHeader(output, slot, previousSlot, commonVerified, commonChanged,
							commonComputed);
						var value = batchValues[i - batchStart];
						if (lazy) {
							var section = output.beginSection();
							codec.write(value, slot, output);
							output.endSection(section);
						} else
							codec.write(value, slot, output);
					}
				} catch (error:Exception) {
					if (batchFinish != null)
						batchFinish();
					throw error;
				}
				if (batchFinish != null)
					batchFinish();
				batchStart = batchEnd;
			}
			return;
		}
		for (slot in written) {
			previousSlot = writeMemoHeader(output, slot, previousSlot, commonVerified, commonChanged, commonComputed);
			if (codec != null) {
				var value = values[slot];
				if (value == null && lazy && lazyReaders[slot] != null)
					value = decodeSlot(slot);
				var resolved:V = cast value;
				if (lazy) {
					var section = output.beginSection();
					codec.write(resolved, slot, output);
					output.endSection(section);
				} else
					codec.write(resolved, slot, output);
			} else if (fingerprint != null) {
				var loaded = loadedFingerprints.get(slot);
				if (loaded != null)
					output.bytes(loaded);
				else {
					var value = values[slot];
					if (value == null)
						throw new InternalError('computed query kind "$kindName" is missing a value to fingerprint');
					output.bytes(fingerprint(value));
				}
			}
		}
	}

	/**
	 * Writes which key each slot holds: all of them, or, for a `delta`, those that changed since the last segment, whose table a load
	 * has when it reads this one. With `include`, the slots of the keys it takes are listed, as a selection holds few of them.
	 */
	function writeKeys(output:compiler.query.QueryStore.QueryStoreWriter,
			identity:compiler.query.QueryStore.QueryKeyIdentity, delta:Bool, include:Null<(Int) -> Bool>):Void {
		if (delta && storedKeys.writeChanges(output, given, slot -> writeKey(output, identity, slot)))
			return;
		if (include != null) {
			var listed = [for (slot in 0...given) if (keys[slot] >= 0 && include(keys[slot])) slot];
			output.int(QueryStoreFormat.KEYS_LISTED);
			output.int(given);
			output.int(listed.length);
			for (slot in listed) {
				output.int(slot);
				identity.write(keys[slot], output);
			}
			return;
		}
		var dense = free.length == 0;
		output.int(dense ? QueryStoreFormat.KEYS_DENSE : QueryStoreFormat.KEYS_SPARSE);
		output.int(given);
		for (slot in 0...given)
			if (dense)
				identity.write(keys[slot], output);
			else
				writeKey(output, identity, slot);
		storedKeys.wrote(given);
	}

	/** Writes the key `slot` holds, or that it holds none. */
	function writeKey(output:compiler.query.QueryStore.QueryStoreWriter,
			identity:compiler.query.QueryStore.QueryKeyIdentity, slot:Int):Void {
		var key = keys[slot];
		if (key < 0)
			output.int(0);
		else {
			output.int(1);
			identity.write(key, output);
		}
	}

	inline function readSlotAt(slot:Int):Int
		return slot < readsAt.length ? readsAt[slot] : 0;

	inline function setReadSlotAt(slot:Int, value:Int):Void {
		if (value == 0) {
			if (slot < readsAt.length)
				readsAt[slot] = 0;
			return;
		}
		if (slot >= readsAt.length)
			readsAt.extend(keys.length > slot ? keys.length : slot + 1);
		readsAt[slot] = value;
	}

	inline function writeMemoHeader(output:compiler.query.QueryStore.QueryStoreWriter, slot:Int, previousSlot:Int,
			commonVerified:Int, commonChanged:Int, commonComputed:Int):Int {
		var nextSlot = slot == previousSlot + 1,
			sameRevs = verifiedAt[slot] == commonVerified && changes[slot] == commonChanged
				&& computedAt[slot] == commonComputed,
			at = readSlotAt(slot),
			unknownReads = at == QueryKindBase.UNKNOWN_READS,
			hasReads = !unknownReads && at != 0 && pool[at] > 0;
		var tag = (nextSlot ? compiler.query.QueryStore.QueryStoreWriter.MEMO_NEXT_SLOT : 0)
			| (sameRevs ? compiler.query.QueryStore.QueryStoreWriter.MEMO_SAME_REVS : 0)
			| (hasReads ? compiler.query.QueryStore.QueryStoreWriter.MEMO_HAS_READS : 0)
			| (unknownReads ? compiler.query.QueryStore.QueryStoreWriter.MEMO_UNKNOWN_READS : 0);
		output.int(tag);
		if (!nextSlot)
			output.int(slot);
		if (!sameRevs) {
			output.int(verifiedAt[slot]);
			output.int(changes[slot]);
			output.int(computedAt[slot]);
		}
		if (hasReads) {
			var count = pool[at];
			output.int(count);
			output.column(pool, at + 1, count);
		}
		return slot;
	}

	/**
	 * By the slot the segment being loaded held, the slot its key has in this process; -1 for none. The first segment's keys take the
	 * slots they had, so the next segment this process writes has few to name; a key of a later one takes a slot of this process. Its
	 * readers recorded the segment's slot, which `loadedRead` turns into it.
	 */
	var loadedSlotOf:Array<Int> = [];

	override function loadKeys(input:compiler.query.QueryStore.QueryStoreReader):Void {
		var identity = keyIdentity;
		if (identity == null)
			throw new compiler.core.InternalError("query kind " + kindName + " is not persisted");
		final resolvedIdentity = identity;
		var form = input.int(), count = input.int();
		if (form < QueryStoreFormat.KEYS_DENSE || form > QueryStoreFormat.KEYS_LISTED || count < 0
			|| count > QueryRead.KEY_MASK + 1)
			throw new compiler.core.InternalError("invalid slot count in query store");
		if (form == QueryStoreFormat.KEYS_CHANGED)
			loadedSlotOf = StoredKeys.readChanges(input, loadedSlotOf, count, () -> {
				var key = resolvedIdentity.read(input);
				key < 0 ? -1 : rawSlotFor(key);
			});
		else if (form == QueryStoreFormat.KEYS_LISTED) {
			var held:Array<Int> = [for (_ in 0...count) -1];
			for (_ in 0...input.count()) {
				var slot = input.int();
				if (slot < 0 || slot >= count)
					throw new compiler.core.InternalError("invalid listed slot in query store");
				var key = resolvedIdentity.read(input);
				held[slot] = key < 0 ? -1 : rawSlotFor(key);
			}
			loadedSlotOf = held;
		} else
			loadAllKeys(input, resolvedIdentity, count, form == QueryStoreFormat.KEYS_DENSE);
		loadedMemosAt = input.tell();
	}

	function loadAllKeys(input:compiler.query.QueryStore.QueryStoreReader,
			identity:compiler.query.QueryStore.QueryKeyIdentity, count:Int, dense:Bool):Void {
		var names = identity.names, first = given == 0 && free.length == 0, loadedSlotOf:Array<Int> = [];
		loadedSlotOf.resize(count);
		this.loadedSlotOf = loadedSlotOf;
		if (count == 0)
			return;
		if (count > keys.length)
			growWithHeadroom(count, 32);
		var hintFn = names != null ? names.maxKeyHint : null, hint = hintFn != null ? hintFn() : count;
		var targetSlots = hint > count ? hint : count;
		if (slots.length < targetSlots) {
			slots.reserve(targetSlots + 64);
			slots.extend(targetSlots);
		}
		// The keys are read into the list first, then replaced by their slots.
		if (dense && names != null)
			input.readNamedBatch(names, count, loadedSlotOf);
		else
			for (i in 0...count)
				loadedSlotOf[i] = dense || input.int() != 0 ? identity.read(input) : -1;
		if (!first) {
			for (i in 0...count) {
				var key = loadedSlotOf[i];
				loadedSlotOf[i] = key < 0 ? -1 : rawSlotFor(key);
			}
			return;
		}
		given = count;
		for (i in 0...count) {
			var key = loadedSlotOf[i];
			if (key >= slots.length)
				slots.extend(key + 1 + (key >> 1));
			if (key >= 0 && slots[key] == 0) {
				keys[i] = key;
				slots[key] = i + 1;
				loadedSlotOf[i] = i;
			} else {
				loadedSlotOf[i] = key < 0 ? -1 : slots[key] - 1;
				keys[i] = -1;
				free.push(i);
			}
		}
	}

	override function captureKeyState():compiler.query.QueryKind.QueryKeyState
		return new compiler.query.QueryKind.QueryKeyState(loadedSlotOf, loadedMemosAt, [], 0);

	override function restoreKeyState(state:compiler.query.QueryKind.QueryKeyState):Void {
		loadedSlotOf = state.keys;
		loadedMemosAt = state.memosAt;
	}

	override function loadedRead(saved:Int):Int
		return saved < loadedSlotOf.length ? loadedSlotOf[saved] : -1;

	/** Takes the segment's memos, in place of what an earlier segment held for the same keys. */
	override function loadMemos(input:compiler.query.QueryStore.QueryStoreReader,
			load:compiler.query.QueryStore.QueryStoreLoad):Void {
		var codec = this.codec, lazy = this.lazy;
		if (codec == null && fingerprint == null)
			throw new compiler.core.InternalError("query kind " + kindName + " is not persisted");
		input.seek(loadedMemosAt);
		var count = input.int();
		if (count == 0)
			return;
		var decoder = lazy && codec != null ? (lazyCapture != null ? lazyCapture() : codec.read) : null;
		var commonVerified = input.int(),
			commonChanged = input.int(),
			commonComputed = input.int(),
			previousSlot = -1;
		var disagreedAt = lazy || codec == null ? 0 : load.disagreedAt();
		var loadedSlotOf = this.loadedSlotOf,
			loadedSlotLen = loadedSlotOf.length,
			verifiedAt = this.verifiedAt,
			changes = this.changes,
			computedAt = this.computedAt,
			values = this.values,
			fingerprint = this.fingerprint;
		for (_ in 0...count) {
			var tag = input.int(),
				savedSlot = (tag & compiler.query.QueryStore.QueryStoreWriter.MEMO_NEXT_SLOT) != 0 ? previousSlot
					+ 1 : input.int(),
				slot = savedSlot < loadedSlotLen ? loadedSlotOf[savedSlot] : -1,
				verified = (tag & compiler.query.QueryStore.QueryStoreWriter.MEMO_SAME_REVS) != 0
					? commonVerified : input.int(),
				changed = (tag & compiler.query.QueryStore.QueryStoreWriter.MEMO_SAME_REVS) != 0
					? commonChanged : input.int(),
				computed = (tag & compiler.query.QueryStore.QueryStoreWriter.MEMO_SAME_REVS) != 0
					? commonComputed : input.int(),
				unknownReads = (tag & compiler.query.QueryStore.QueryStoreWriter.MEMO_UNKNOWN_READS) != 0,
				hasReads = (tag & compiler.query.QueryStore.QueryStoreWriter.MEMO_HAS_READS) != 0;
			var readsPoolAt = 0, readsComplete = true;
			if (!unknownReads && hasReads) {
				var readCount = input.int();
				if (readCount > 0) {
					readsPoolAt = pool.length;
					pool.resize(readsPoolAt + 1 + readCount);
					pool[readsPoolAt] = readCount;
					for (r in 0...readCount) {
						var read = load.read(input.int());
						if (read < 0)
							readsComplete = false;
						pool[readsPoolAt + 1 + r] = read;
					}
					if (!readsComplete) {
						pool.resize(readsPoolAt);
						readsPoolAt = 0;
					}
				}
			}
			var lazyAt = lazy && codec != null ? input.skipSection() : 0,
				value = !lazy && codec != null ? codec.read(input, slot) : null,
				printed = codec != null ? null : input.bytes();
			previousSlot = savedSlot;
			if (slot < 0) {
				if (readsPoolAt > 0)
					pool.resize(readsPoolAt);
				continue;
			}
			forgetReads(slot);
			if (fingerprint != null)
				loadedFingerprints.remove(slot);
			if (disagreedAt > 0 && verifiedAt[slot] != 0) {
				var known = values[slot];
				if (known != null && value != null && known != value && !same(known, value))
					disagreed.set(slot, true);
			}
			verifiedAt[slot] = verified;
			changes[slot] = disagreedAt > 0 && disagreed.exists(slot) ? disagreedAt : changed;
			computedAt[slot] = computed;
			values[slot] = value;
			if (lazy) {
				lazyReaders[slot] = input;
				lazyOffsets[slot] = lazyAt;
				lazyDecoders[slot] = decoder;
			}
			if (printed != null)
				loadedFingerprints.set(slot, printed);
			if (unknownReads || (hasReads && !readsComplete))
				setReadSlotAt(slot, QueryKindBase.UNKNOWN_READS);
			else if (readsPoolAt > 0)
				setReadSlotAt(slot, readsPoolAt);
		}
	}

	override function endSegment():Void
		loadedSlotOf = [];

	/**
	 * Gives back the slots that hold no memo once every segment is loaded: a key whose memo read what is not in this process, or
	 * whose segment held only its key. Not before: a slot given back is given to the next new key, and a reader loaded from an
	 * earlier segment would read that key's change as its own.
	 */
	override function finishLoad():Void {
		for (slot in 0...given)
			if (keys[slot] >= 0 && verifiedAt[slot] == 0)
				drop(slot);
		storedKeys.follow(loadedSlotOf, given, slot -> keys[slot] >= 0);
		if (garbage > pool.length >> 1)
			compact();
	}

	inline function rawSlotOf(key:Int):Int
		return key < slots.length ? slots[key] - 1 : -1;

	inline function rawSlotFor(key:Int):Int {
		var slot = rawSlotOf(key);
		return slot >= 0 ? slot : giveSlot(key);
	}

	/** The slot of `key`, or -1 when it has none. */
	public inline function slotOf(key:Int):Int {
		ensureLoaded();
		return rawSlotOf(key);
	}

	/** The slot of `key`, given now when it has none. */
	public inline function slotFor(key:Int):Int {
		var slot = slotOf(key);
		return slot >= 0 ? slot : giveSlot(key);
	}

	/** How long the columns by slot are: every slot given is below it. */
	public inline function capacity():Int {
		ensureLoaded();
		return keys.length;
	}

	override public function readOf(key:Int):Int
		return slotOf(key);

	/**
	 * Makes room for `count` slots and for keys below `keyCount`, as a stage that runs on that many functions knows before it asks
	 * for their slots: the columns are then as long as that, where growing as slots are given would leave up to half of them empty.
	 */
	public function reserve(count:Int, keyCount:Int):Void {
		ensureLoaded();
		if (keyCount > slots.length)
			slots.extend(keyCount);
		if (count > keys.length)
			grow(count);
	}

	function giveSlot(key:Int):Int {
		if (key >= slots.length)
			slots.extend(key + 1 + (key >> 2));
		var slot;
		if (free.length > 0) {
			slot = free[free.length - 1];
			free.resize(free.length - 1);
			storedKeys.note(slot);
		} else {
			slot = given++;
			if (slot >= keys.length)
				grow(slot + 1 + (slot >> 2));
		}
		keys[slot] = key;
		slots[key] = slot + 1;
		return slot;
	}

	function growWithHeadroom(length:Int, headroom:Int):Void {
		var cap = length + headroom;
		values.reserve(cap);
		keys.reserve(cap);
		verifiedAt.reserve(cap);
		changes.reserve(cap);
		computedAt.reserve(cap);
		if (readsAt.length > 0)
			readsAt.reserve(cap);
		if (lazy) {
			lazyReaders.reserve(cap);
			lazyOffsets.reserve(cap);
			lazyDecoders.reserve(cap);
		}
		grow(length);
	}

	function grow(length:Int):Void {
		values.resize(length);
		keys.extend(length);
		verifiedAt.extend(length);
		changes.extend(length);
		computedAt.extend(length);
		if (readsAt.length > 0)
			readsAt.extend(length);
		if (lazy) {
			lazyReaders.resize(length);
			lazyOffsets.extend(length);
			lazyDecoders.resize(length);
		}
	}

	inline function clearLazy(slot:Int):Void {
		if (lazy) {
			lazyReaders[slot] = null;
			lazyOffsets[slot] = 0;
			lazyDecoders[slot] = null;
		}
	}

	/** Decodes a lazily loaded slot from its mapped segment on first read and caches it in `values`. */
	function decodeSlot(slot:Int):V {
		var reader = lazyReaders[slot], at = lazyOffsets[slot], decode = lazyDecoders[slot];
		if (reader == null || decode == null)
			throw missing(slot);
		lazyReaders[slot] = null;
		lazyOffsets[slot] = 0;
		lazyDecoders[slot] = null;
		var saved = reader.tell();
		reader.seek(at);
		var value = try {
			decode(reader, slot);
		} catch (error:Exception) {
			reader.seek(saved);
			throw error;
		};
		reader.seek(saved);
		values[slot] = value;
		return value;
	}

	/**
	 * The value of `key`, recorded as a read of the query being computed, if any: computed when its memo does not hold. A kind a
	 * stage computes must have computed or verified it in this revision.
	 */
	public function get(database:QueryDatabase, key:Int):V {
		var slot = slotFor(key);
		database.record(this, slot);
		if (database.onStack(index, slot))
			throw new QueryCycle(database.activePath(index, slot));
		var revision = database.revision, verified = verifiedAt[slot], computeValue = compute;
		if (current(database, slot)) {
			if (database.checkReuse && computeValue != null && verified != revision) {
				begin(database, slot);
				check(database, slot, computeValue(database, key));
			}
			return value(slot);
		}
		if (computeValue == null)
			throw new InternalError("query " + describe(slot) + " is read before its stage computed it");
		begin(database, slot);
		return end(database, slot, computeValue(database, key));
	}

	/**
	 * Whether the memo in `slot` (-1 for none) holds at the database's revision: there is one, and nothing its computation read
	 * changed after it was last verified. Brings what it read up to date; records no read. A stage that finds it holds takes
	 * `value`.
	 */
	public function current(database:QueryDatabase, slot:Int):Bool {
		ensureLoaded();
		if (slot < 0)
			return false;
		var verifiedAt = this.verifiedAt, revision = database.revision, verified = verifiedAt[slot];
		if (verified == revision)
			return true;
		var at = readSlotAt(slot);
		if (verified == 0 || at == QueryKindBase.UNKNOWN_READS || database.onStack(index, slot))
			return false;
		if (at == 0) {
			verifiedAt[slot] = revision;
			usedAt = revision;
			return true;
		}
		var kinds = database.kinds,
			pool = this.pool,
			position = at + 1,
			last = position + pool[at];
		// A read answered inline reaches nothing: the memo goes on the stack only once a read needs a call (`currentFrom`), which
		// keeps this path free of the exception handler and of what it captures.
		while (position < last) {
			var read = pool[position],
				change = kinds[QueryRead.kind(read)].changeIfVerified(QueryRead.key(read), revision);
			if (change < 0)
				return currentFrom(database, slot, revision, position, last);
			if (change > verified)
				return false;
			position++;
		}
		verifiedAt[slot] = revision;
		usedAt = revision;
		return true;
	}

	/**
	 * `current` from the read at `position` of the memo's reads (up to `last`), the first that may verify or compute other keys:
	 * the memo goes on the stack (a read that comes back to it is a cycle) and the pool is kept in place.
	 */
	function currentFrom(database:QueryDatabase, slot:Int, revision:Int, position:Int, last:Int):Bool {
		database.enter(index, slot, false);
		verifying++;
		var held = false;
		try {
			held = readsHold(database, revision, position, last, verifiedAt[slot]);
		} catch (error:Exception) {
			verifying--;
			database.leave();
			throw error;
		}
		verifying--;
		database.leave();
		if (held) {
			verifiedAt[slot] = revision;
			usedAt = revision;
		}
		return held;
	}

	/** Whether nothing the reads from `position` to `last` name changed after revision `verified`, bringing each up to date. */
	function readsHold(database:QueryDatabase, revision:Int, position:Int, last:Int, verified:Int):Bool {
		var kinds = database.kinds, pool = this.pool;
		while (position < last) {
			var read = pool[position++], kind = kinds[QueryRead.kind(read)], target = QueryRead.key(read);
			var change = kind.changeIfVerified(target, revision);
			if (change < 0)
				change = kind.changedAt(database, target);
			if (change > verified)
				return false;
		}
		return true;
	}

	/** The revision the memo in `slot` was last verified or computed at, 0 for none. */
	public inline function verifiedIn(slot:Int):Int {
		ensureLoaded();
		return verifiedAt[slot];
	}

	/** The revision the memo in `slot` was last computed at (`end`, `put`), whether or not its value changed. */
	public inline function computedIn(slot:Int):Int {
		ensureLoaded();
		return computedAt[slot];
	}

	/** The key whose memo is in `slot`, -1 for a slot given back. */
	public inline function keyOf(slot:Int):Int {
		ensureLoaded();
		return keys[slot];
	}

	/**
	 * Takes the memo in `slot` as verified at the database's revision without reading what it read: for a stage that knows none of
	 * its reads changed since the memo was last verified (`IrFunctionStages.run`, which visits only the keys whose reads changed).
	 */
	public inline function hold(database:QueryDatabase, slot:Int):Void {
		ensureLoaded();
		var revision = database.revision;
		verifiedAt[slot] = revision;
		usedAt = revision;
	}

	override function eachRead(visit:(Int) -> Void):Void {
		ensureLoaded();
		for (slot in 0...given)
			if (keys[slot] >= 0 && verifiedAt[slot] != 0)
				for (position in 0...readsMade(slot))
					visit(readMade(slot, position));
	}

	/** Gives `visit` every value the kind holds decoded, for work between builds that leaves each the same to its readers. */
	public function eachValue(visit:(V) -> Void):Void
		for (value in values)
			if (value != null)
				visit(value);

	/** What the memos of the keys `include` takes read. */
	public function readsOfKeys(include:(Int) -> Bool):Map<Int, Bool> {
		ensureLoaded();
		var found:Map<Int, Bool> = [];
		for (slot in 0...given)
			if (keys[slot] >= 0 && verifiedAt[slot] != 0 && include(keys[slot]))
				for (position in 0...readsMade(slot))
					found.set(readMade(slot, position), true);
		return found;
	}

	/**
	 * How many reads the memo in `slot` has, and its read at `position`, in the order they were made (`QueryRead`): none for a loaded
	 * memo whose reads are not in this process, which never holds (`current`).
	 */
	public inline function readsMade(slot:Int):Int {
		ensureLoaded();
		var at = readSlotAt(slot);
		return at < 0 ? 0 : pool[at];
	}

	public inline function readMade(slot:Int, position:Int):Int {
		ensureLoaded();
		return pool[readSlotAt(slot) + 1 + position];
	}

	/**
	 * Gives `visit` every read of a key of the kind at `kind` (`QueryRead`) that a memo made, as the memo's key and the key read:
	 * the memos in the order of their slots, each read in the order it was made. It reads the columns once, where `readsMade` and
	 * `readMade` find a memo's reads again for each.
	 */
	public function eachReadOf(kind:Int, visit:(Int, Int) -> Void):Void {
		ensureLoaded();
		var pool = this.pool;
		for (slot in 0...given) {
			var at = readSlotAt(slot);
			if (at <= 0)
				continue;
			var key = keys[slot];
			if (key < 0)
				continue;
			for (position in at + 1...at + 1 + pool[at]) {
				var read = pool[position];
				if (QueryRead.kind(read) == kind)
					visit(key, QueryRead.key(read));
			}
		}
	}

	/** The value of the memo in `slot`, as `current` or `end` left it: a slot with no value is a bug in the caller. */
	public function value(slot:Int):V {
		ensureLoaded();
		var value = values[slot];
		if (value == null) {
			if (lazy && lazyReaders[slot] != null)
				return decodeSlot(slot);
			throw missing(slot);
		}
		return value;
	}

	function missing(slot:Int):InternalError
		return new InternalError("query " + describe(slot) + " has no value");

	/**
	 * Keeps `value` in the memo in `slot` in place of its value, which it equals for every reader (a lowering kept for an equal
	 * function made again, `HlFunctionQueries.lowered`): what the memo read and the revisions it was verified and changed at stay.
	 */
	public inline function replace(slot:Int, value:V):Void {
		ensureLoaded();
		values[slot] = value;
		clearLazy(slot);
	}

	/** The value of `key`'s memo whether or not it holds, or null when it has none; brings nothing up to date. */
	public function kept(key:Int):Null<V> {
		var slot = slotOf(key);
		if (slot < 0 || verifiedAt[slot] == 0)
			return null;
		var value = values[slot];
		if (value == null && lazy && lazyReaders[slot] != null)
			return decodeSlot(slot);
		return value;
	}

	/** Starts computing the key in `slot` in a stage's run: what is read until `end` (or `check`) is what its computation read. */
	public function begin(database:QueryDatabase, slot:Int):Void {
		ensureLoaded();
		if (database.onStack(index, slot))
			throw new QueryCycle(database.activePath(index, slot));
		database.enter(index, slot, true);
	}

	/**
	 * Ends computing the key in `slot` (`begin`) with `value`, and returns the value kept: the memo's, when it is `same` as `value`
	 * (early cutoff), which keeps the revision it changed at; else `value`, changed now.
	 */
	public inline function end(database:QueryDatabase, slot:Int, value:V):V
		return ended(database, slot, value, true);

	/**
	 * Ends computing the key in `slot` (`begin`) with `value`, changed now without comparing it with the memo's: a stage whose input
	 * for the key is another function than its memo was made from, whose value is then all but never the same, keeps the
	 * comparison's cost.
	 */
	public inline function endChanged(database:QueryDatabase, slot:Int, value:V):V
		return ended(database, slot, value, false);

	function ended(database:QueryDatabase, slot:Int, value:V, compare:Bool):V {
		var revision = database.revision, verified = verifiedAt[slot];
		finish(database, slot, true);
		database.countComputation();
		usedAt = revision;
		verifiedAt[slot] = revision;
		computedAt[slot] = revision;
		if (verified != 0 && keeps(slot, value, compare))
			return keptValue(slot, value);
		if (verified == 0)
			grown = true;
		values[slot] = value;
		clearLazy(slot);
		changes[slot] = revision;
		return value;
	}

	/**
	 * Whether the memo in `slot` keeps its value for `value`, made again: the same object, or `same` when `compare`; or, for a memo
	 * loaded by fingerprint (`persistByFingerprint`), which has no value, a value with its fingerprint.
	 */
	function keeps(slot:Int, value:V, compare:Bool):Bool {
		var known = values[slot];
		if (known == null && lazy && lazyReaders[slot] != null) {
			if (!compare)
				return false;
			known = decodeSlot(slot);
		}
		// `==` on the erased `V` is Dynamic equality, which tests the value against every enum of the program in turn: ask `same`,
		// which is typed and, being reflexive, keeps the same object too.
		if (known != null)
			return compare ? same(known, value) : known == value;
		var printed = loadedFingerprints.get(slot), fingerprint = this.fingerprint;
		return printed != null && fingerprint != null && fingerprint(value).compare(printed) == 0;
	}

	/** The value the memo in `slot` keeps for `value`, which `keeps` found equal: `value` for a memo loaded by fingerprint. */
	function keptValue(slot:Int, value:V):V {
		var known = values[slot];
		if (known != null)
			return known;
		loadedFingerprints.remove(slot);
		values[slot] = value;
		return value;
	}

	/**
	 * Gives `key` the value its stage made of what the stage was given, reading nothing through the database (the IR the generator
	 * made of a typed function, an object of the typed program), and returns the value kept: the memo's when it is `same` (early
	 * cutoff), else `value`, changed now. Such a key holds until its stage puts it again, which it does in every build before
	 * anything reads it. A key read in this revision changes in a revision of its own, so what read the old value does not hold over
	 * the new one. A stage puts the same object again most of the time, which is found without calling `same`.
	 *
	 * Given `reads` (`QueryRead`s), the value was made again from those as well as from what the stage was given, which become the
	 * memo's reads, so it does not hold once one of them changes (`current`): what the IR generator read of the program's facts
	 * (`compiler.compilation.LoweringFacts`). Without, a memo put again the same keeps the reads it had. A memo put again the
	 * same with the reads it had, none of which changed after it was last verified, was made of nothing new: it keeps the revision
	 * it was computed at, so a store holds it as it was (a settled restart writes no segment).
	 */
	public function put(database:QueryDatabase, key:Int, value:V, ?reads:Array<Int>):V {
		var slot = slotFor(key), revision = database.revision, verified = verifiedAt[slot];
		usedAt = revision;
		if (verified != 0 && keeps(slot, value, true)) {
			verifiedAt[slot] = revision;
			if (reads != null && !heldReads(database, slot, reads, verified)) {
				computedAt[slot] = revision;
				keepReads(slot, reads, 0);
			}
			return keptValue(slot, value);
		}
		if (verified == revision)
			revision = database.advance();
		else if (verified == 0)
			grown = true;
		forgetReads(slot);
		if (reads != null)
			keepReads(slot, reads, 0);
		values[slot] = value;
		clearLazy(slot);
		verifiedAt[slot] = revision;
		computedAt[slot] = revision;
		changes[slot] = revision;
		usedAt = revision;
		return value;
	}

	/** Verifies every memo at `database`'s revision, as `put` does with the value a memo holds. */
	public function verifyKept(database:QueryDatabase):Void {
		var revision = database.revision;
		for (slot in 0...given)
			if (verifiedAt[slot] != 0) {
				verifiedAt[slot] = revision;
				usedAt = revision;
			}
	}

	override public function dropValues():Void
		clear();

	override function releaseScratch():Void {
		super.releaseScratch();
		slots.narrow();
		keys.narrow();
		computedAt.narrow();
		readsAt.narrow();
		lazyOffsets.narrow();
		if (values.length > valuesRoom) {
			valuesRoom = compiler.core.Arrays.roomFor(values.length);
			values = compiler.core.Arrays.fitted(values);
		}
		if (pool.length > poolRoom) {
			poolRoom = compiler.core.Arrays.roomFor(pool.length);
			var fitted = new IntColumn();
			fitted.reserve(poolRoom);
			fitted.appendFrom(pool);
			pool = fitted;
		}
		pool.keepCold();
	}

	/** Drops every memo and the columns, for a compile that keeps no session: their values would stay alive. */
	public function clear():Void {
		cancelPendingLoad();
		rollbackDrops++;
		drops++;
		slots = new NarrowColumn();
		keys = new NarrowColumn();
		given = 0;
		free = [];
		storedKeys.forget();
		values = [];
		lazyReaders = [];
		lazyOffsets = new NarrowColumn();
		lazyDecoders = [];
		verifiedAt = new NarrowColumn();
		changes = new NarrowColumn();
		computedAt = new NarrowColumn();
		readsAt = new NarrowColumn();
		pool = IntColumn.of([0]);
		valuesRoom = 0;
		poolRoom = 0;
		garbage = 0;
		grown = false;
		loadedFingerprints.clear();
		clearRecorded();
	}

	/**
	 * `--check-reuse`: ends computing the key in `slot` again (`begin`) with `fresh`, which must be `same` as the value of its memo,
	 * found to hold. The memo is left as it was.
	 */
	public function check(database:QueryDatabase, slot:Int, fresh:V):Void {
		finish(database, slot, false);
		if (!same(value(slot), fresh))
			throw new QueryReuseMismatch(describe(slot));
	}

	/** Ends computing the key in `slot` again (`begin`) without keeping anything: a check that compares the value itself. */
	public function cancel(database:QueryDatabase, slot:Int):Void
		finish(database, slot, false);

	/** Ends the frame `begin` started for `slot`, keeping what it read as the memo's reads when `keep`. */
	function finish(database:QueryDatabase, slot:Int, keep:Bool):Void {
		if (!database.computing(index, slot))
			throw new InternalError("query " + describe(slot) + " ends a computation it did not begin");
		if (keep)
			keepReads(slot, database.reads, database.topReads());
		database.leave();
	}

	/**
	 * The revision at which the value in `slot` last changed, bringing it up to date first. A key being computed or verified is a
	 * cycle its reader's computation meets, and one its stage has not brought up to date (it may be gone) counts as changed: both
	 * are changed now.
	 */
	override public function changedAt(database:QueryDatabase, slot:Int):Int {
		ensureLoaded();
		var revision = database.revision;
		if (slot >= given || keys[slot] < 0)
			return revision;
		// Most reads are of a key its stage brought up to date in this revision.
		if (verifiedAt[slot] == revision)
			return changes[slot];
		if (database.onStack(index, slot))
			return revision;
		if (current(database, slot))
			return changes[slot];
		var computeValue = compute;
		if (computeValue == null)
			return revision;
		begin(database, slot);
		end(database, slot, computeValue(database, keys[slot]));
		return changes[slot];
	}

	/**
	 * Keys whose memo a sweep leaves though the build did not use it: the holder of the value is outside the database. A retained
	 * memo keeps the revision it was last verified at, so it still does not hold once something it read changes.
	 */
	public var retains:Null<(Int) -> Bool> = null;

	override public function sweep(since:Int):Int {
		if (pendingDatabase != null || usedAt < since || !grown)
			return 0;
		grown = false;
		var dropped = 0, retains = this.retains;
		for (slot in 0...given) {
			var verified = verifiedAt[slot];
			if (verified != 0 && verified < since && (retains == null || !retains(keys[slot]))) {
				drop(slot);
				dropped++;
			}
		}
		if (garbage > pool.length >> 1)
			compact();
		return dropped;
	}

	override function forgetComputedAfter(since:Int):Bool {
		if (pendingDatabase != null)
			return false;
		var dropped = false;
		for (slot in 0...given)
			if (verifiedAt[slot] != 0 && computedAt[slot] > since) {
				drop(slot);
				dropped = true;
			}
		if (dropped) {
			rollbackDrops++;
			if (garbage > pool.length >> 1)
				compact();
		}
		return dropped;
	}

	override function forgetStateAfter(since:Int):Bool
		return ofState ? forgetComputedAfter(since) : false;

	override public function describe(slot:Int):String {
		ensureLoaded();
		if (slot >= given || keys[slot] < 0)
			return kindName + "(a dropped key)";
		var key = keys[slot];
		return kindName + "(" + (keyName == null ? '$key' : keyName(key)) + ")";
	}

	/** Drops `key`'s memo, if it has one, for a key whose subject left the session: no build asks for it again under that identity. */
	public function forget(key:Int):Void {
		var slot = slotOf(key);
		if (slot >= 0)
			drop(slot);
	}

	/**
	 * Drops the memo in `slot` and gives the slot back. A memo that read it reads the change of the key the slot is given to next,
	 * made after it was verified: it does not hold.
	 */
	function drop(slot:Int):Void {
		drops++;
		verifiedAt[slot] = 0;
		values[slot] = null;
		clearLazy(slot);
		loadedFingerprints.remove(slot);
		forgetReads(slot);
		slots[keys[slot]] = 0;
		keys[slot] = -1;
		free.push(slot);
		storedKeys.note(slot);
	}

	inline function forgetReads(slot:Int):Void {
		var at = readSlotAt(slot);
		if (at != 0) {
			if (at > 0)
				garbage += pool[at] + 1;
			readsAt[slot] = 0;
		}
	}

	/**
	 * Whether `reads` are the reads of the memo in `slot`, in any order (a restart loads them by other slots), and none changed after
	 * `verified`.
	 */
	function heldReads(database:QueryDatabase, slot:Int, reads:Array<Int>, verified:Int):Bool {
		var at = readSlotAt(slot);
		if (at == QueryKindBase.UNKNOWN_READS || (at == 0 ? 0 : pool[at]) != reads.length)
			return false;
		if (reads.length == 0)
			return true;
		var pool = this.pool, inOrder = true;
		for (index in 0...reads.length)
			if (pool[at + 1 + index] != reads[index]) {
				inOrder = false;
				break;
			}
		if (!inOrder) {
			var held = [for (index in 0...reads.length) pool[at + 1 + index]], given = reads.copy();
			held.sort((left, right) -> left < right ? -1 : left > right ? 1 : 0);
			given.sort((left, right) -> left < right ? -1 : left > right ? 1 : 0);
			for (index in 0...given.length)
				if (held[index] != given[index])
					return false;
		}
		var kinds = database.kinds;
		for (read in reads)
			if (kinds[QueryRead.kind(read)].changedAt(database, QueryRead.key(read)) > verified)
				return false;
		return true;
	}

	/** Puts `reads` from `from` on in the pool as the reads of the memo in `slot`: in place of its old ones when they fit. */
	function keepReads(slot:Int, reads:Array<Int>, from:Int):Void {
		var count = reads.length - from, at = readSlotAt(slot), pool = this.pool;
		if (count == 0) {
			forgetReads(slot);
			return;
		}
		if (at > 0 && count <= pool[at])
			garbage += pool[at] - count;
		else {
			forgetReads(slot);
			if (verifying == 0 && garbage > (pool.length >> 1) + 4096)
				compact();
			pool = this.pool;
			at = pool.length;
			pool.resize(at + 1 + count);
		}
		pool[at] = count;
		for (index in 0...count)
			pool[at + 1 + index] = reads[from + index];
		setReadSlotAt(slot, at);
	}

	/** Copies the memos' reads into a pool of their own, without the garbage. */
	function compact():Void {
		if (readsAt.length == 0) {
			garbage = 0;
			return;
		}
		var kept = IntColumn.of([0]);
		for (slot in 0...given) {
			var at = readSlotAt(slot);
			if (at > 0) {
				readsAt[slot] = kept.length;
				for (index in at...at + 1 + pool[at])
					kept.push(pool[index]);
			}
		}
		pool = kept;
		poolRoom = 0;
		garbage = 0;
	}

	override public function memoryUsage():compiler.query.QueryMemoryClass.QueryKindMemory {
		var live = 0;
		for (slot in 0...given)
			if (keys[slot] >= 0 && verifiedAt[slot] != 0)
				live++;
		var bytes = slots.bytes() + keys.bytes() + verifiedAt.bytes() + changes.bytes() + computedAt.bytes()
			+ readsAt.bytes()
			+ lazyOffsets.bytes() + (free.length + pool.length) * 4 + (values.length + lazyReaders.length
			+ lazyDecoders.length) * 8;
		return {
			name: kindName,
			memoryClass: memoryClass,
			declared: memoryClassDeclared,
			persists: persists(),
			entries: given,
			liveEntries: live,
			estimatedBytes: bytes,
			historyBytes: 0,
			scratchBytes: recordedScratchBytes()
		};
	}
}
