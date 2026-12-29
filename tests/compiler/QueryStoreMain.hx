import compiler.core.InternalError;
import compiler.core.WideDigest;
import compiler.driver.QueryStoreFiles;
import compiler.query.ComputedQueryKind;
import compiler.query.Digest;
import compiler.query.QueryDatabase;
import compiler.query.QueryKind;
import compiler.query.QueryStore.QueryKeyIdentity;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;
import compiler.query.QueryStore.QueryValueCodec;
import compiler.query.QueryStore.StoreUnreadable;

/** A boxed value: identity tells a value kept by early cutoff from an equal one computed again. */
private class Total {
	public final value:Int;

	public function new(value:Int)
		this.value = value;

	public static function same(left:Total, right:Total):Bool
		return left.value == right.value;
}

/**
 * One process's database over the same synthetic queries: total(k) = magnitude(k) + magnitude(k + 1), magnitude(k) =
 * |source(k)|, and hidden(k), a kind no process persists, read by viaHidden(k). A process numbers its keys from `offset`, so
 * the same name is another key in each, and registers its kinds in its own order behind `padding` kinds of its own.
 */
private class Process {
	public final database = new QueryDatabase();
	public final offset:Int;
	public var source:QueryKind<Int>;
	public var magnitude:QueryKind<Int>;
	public var hidden:QueryKind<Int>;
	public var total:ComputedQueryKind<Total>;
	public var viaHidden:ComputedQueryKind<Total>;
	public final calls = new Map<String, Int>();

	public function new(offset:Int, padding:Int, reversed:Bool) {
		this.offset = offset;
		var identity = QueryKeyIdentity.byName(key -> "n" + (key - offset),
			name -> Needed.present(Std.parseInt(name.removePrefix("n")), 'key "$name"') + offset),
			codec = new QueryValueCodec<Total>((value, _, output) -> output.int(value.value),
				(input, _) -> new Total(input.int()));
		for (index in 0...padding)
			database.register(QueryKind.input("padding" + index, digestInt, sameInt));
		function registerSource()
			return database.register(QueryKind.input("source", digestInt, sameInt).persistAs(identity));
		function registerMagnitude()
			return database.register(QueryKind.derived("magnitude", (db, key) -> {
				count("magnitude");
				var value = db.get(source, key);
				return value < 0 ? -value : value;
			}, digestInt, sameInt).persistAs(identity));
		if (reversed) {
			magnitude = registerMagnitude();
			source = registerSource();
		} else {
			source = registerSource();
			magnitude = registerMagnitude();
		}
		hidden = database.register(QueryKind.derived("hidden", (db, key) -> {
			count("hidden");
			return db.get(source, key) * 2;
		}, digestInt, sameInt));
		total = database.register(new ComputedQueryKind<Total>("total", Total.same, (db, key) -> {
			count("total");
			return new Total(db.get(magnitude, key) + db.get(magnitude, key + 1));
		}).persistAs(identity, codec));
		viaHidden = database.register(new ComputedQueryKind<Total>("via-hidden", Total.same, (db, key) -> {
			count("via-hidden");
			return new Total(db.get(hidden, key));
		}).persistAs(identity, codec));
	}

	function count(name:String):Void
		calls.set(name, (calls.get(name) ?? 0) + 1);

	public function callsOf(name:String):Int
		return calls.get(name) ?? 0;

	/** Starts a build and sets the sources, numbered by name. */
	public function build(values:Array<Int>):Void {
		database.newRevision(false);
		for (index in 0...values.length)
			database.set(source, index + offset, values[index]);
	}

	public function totalAt(name:Int):Int
		return total.get(database, name + offset).value;

	static function digestInt(value:Int, digest:Digest):Void
		digest.int(value);

	static function sameInt(left:Int, right:Int):Bool
		return left == right;
}

/** The query store on synthetic queries (ADR 0025): a restart reuses what a live session would, and drops what it cannot verify. */
class QueryStoreMain {
	static inline final IDENTITY = "compiler 1, configuration 1";

	/** How many segments a read of the store at `directory` gives, holding none of them after. */
	static function segmentsRead(directory:String):Int
		return QueryStoreFiles.read(directory).segments.length;

	/** The tip `QueryStoreFiles.save` returned, which it does unless another process held the store. */
	static function saved(tip:Null<String>):String {
		if (tip == null)
			throw "the store was held";
		return tip;
	}

	/** Writes the segment `segment` gives, made before, as `QueryStoreFiles.save` streams one. */
	static function held(@:escaping segment:Bool->compiler.query.QueryStore.QueryStoreSegment):(Bool,
		compiler.query.QueryStore.QueryStoreOutput) -> Void
		return (whole, output) -> {
			var bytes = segment(whole).bytes();
			output.append(bytes, 0, bytes.length);
		};

	static function expect(value:Bool, message:String):Void
		if (!value)
			throw message;

	/**
	 * `WideDigest.substring` mixes whole blocks of characters in place: it must give the digest of its count and then its
	 * characters two to a word, fed one word at a time, wherever the part starts and whatever was fed before it.
	 */
	static function checkSubstringDigest():Void {
		var text = [for (index in 0...61) String.fromCharCode(32 + index * 37 % 90)].join("") + "\u00e9\u4e2d";
		// `WideDigest.substring` takes UTF-16 units, so the ranges here count them (`String.length`).
		for (lead in 0...5)
			for (start in 0...9)
				for (end in start...text.length + 1) {
					var fast = new WideDigest(), plain = new WideDigest();
					for (word in 0...lead) {
						fast.int(word * 7);
						plain.int(word * 7);
					}
					fast.substring(text, start, end);
					plain.int(end - start);
					var index = start;
					while (index + 1 < end) {
						plain.int(StringTools.fastCodeAt(text,
							index) | (StringTools.fastCodeAt(text, index + 1) << 16));
						index += 2;
					}
					if (index < end)
						plain.int(StringTools.fastCodeAt(text, index));
					fast.finish();
					plain.finish();
					expect(fast.first == plain.first && fast.second == plain.second && fast.third == plain.third
						&& fast.fourth == plain.fourth, 'the digest of characters $start to $end after $lead words');
				}
	}

	/**
	 * `WideDigest.byteRange` mixes whole blocks of bytes in place: it must give the digest of its count and then its bytes four to
	 * a word, the last word the bytes left over, fed one word at a time, wherever the part starts and whatever was fed before it.
	 */
	static function checkByteRangeDigest():Void {
		var bytes = haxe.io.Bytes.alloc(83);
		for (index in 0...bytes.length)
			bytes.set(index, (index * 151 + 7) & 0xFF);
		for (lead in 0...5)
			for (start in 0...9)
				for (end in start...bytes.length + 1) {
					var fast = new WideDigest(), plain = new WideDigest();
					for (word in 0...lead) {
						fast.int(word * 7);
						plain.int(word * 7);
					}
					fast.byteRange(bytes, start, end);
					plain.int(end - start);
					var index = start;
					while (index + 4 <= end) {
						plain.int(bytes.getInt32(index));
						index += 4;
					}
					var rest = 0, shift = 0;
					while (index < end) {
						rest |= bytes.get(index++) << shift;
						shift += 8;
					}
					if (shift > 0)
						plain.int(rest);
					fast.finish();
					plain.finish();
					expect(fast.first == plain.first && fast.second == plain.second && fast.third == plain.third
						&& fast.fourth == plain.fourth, 'the digest of bytes $start to $end after $lead words');
				}
	}

	/**
	 * Per-block integrity checksums (ADR 0025 Slice I2): `open` verifies only the trailer and footer, while each body block is
	 * verified on first read (including `bytesInPlace` views), throwing `StoreUnreadable` on mismatch.
	 */
	static function checkPerBlockIntegrity():Void {
		// Build a multi-block segment with three 256 KiB sections so block 0, block 1, and block 2+ are distinct.
		var blockSize = QueryStoreWriter.BLOCK_SIZE;
		var payload = haxe.io.Bytes.alloc(blockSize);
		for (i in 0...blockSize)
			payload.set(i, (i * 131 + 17) & 0xFF);

		var writer = @:privateAccess new QueryStoreWriter();
		var s0 = writer.beginSection();
		writer.bytes(payload);
		writer.endSection(s0);
		var s1 = writer.beginSection();
		writer.bytes(payload);
		writer.endSection(s1);
		var s2 = writer.beginSection();
		writer.bytes(payload);
		writer.endSection(s2);
		var segment = @:privateAccess writer.finish([1, 1]).bytes();

		// A valid multi-block segment opens and reads cleanly.
		var reader = @:privateAccess QueryStoreReader.open(segment);
		if (reader == null)
			throw "multi-block segment opens";
		reader.sectionLength();
		expect(reader.bytes().compare(payload) == 0, "section 0 reads cleanly");
		reader.sectionLength();
		expect(reader.bytesInPlace().compare(payload) == 0, "section 1 reads cleanly in place");
		reader.sectionLength();
		expect(reader.bytes().compare(payload) == 0, "section 2 reads cleanly");

		// Flipping a byte in block 2 does not fail `open` or reading block 0, but fails when block 2 is read.
		var badBlock2 = segment.sub(0, segment.length);
		var flipPos = QueryStoreWriter.PROLOGUE + blockSize * 2 + 128;
		badBlock2.set(flipPos, badBlock2.get(flipPos) ^ 0x40);
		var r2 = @:privateAccess QueryStoreReader.open(badBlock2);
		if (r2 == null)
			throw "open does not verify untouched body blocks";
		r2.sectionLength();
		expect(r2.bytes().compare(payload) == 0, "reading an intact earlier block succeeds");
		r2.skipSection();
		var caughtBlock2 = false;
		try {
			r2.sectionLength();
			r2.bytes();
		} catch (_:StoreUnreadable)
			caughtBlock2 = true;
		expect(caughtBlock2, "reading a corrupted body block throws StoreUnreadable");

		// `bytesInPlace` also verifies every block overlapping the returned view: section 1 starts in intact block 1 and
		// straddles into block 2, so flipping a byte in block 2 makes `bytesInPlace` on section 1 throw `StoreUnreadable`.
		var r2InPlace = @:privateAccess QueryStoreReader.open(badBlock2);
		if (r2InPlace == null)
			throw "open succeeds before bytesInPlace";
		r2InPlace.skipSection();
		r2InPlace.sectionLength();
		var caughtInPlace = false;
		try
			r2InPlace.bytesInPlace()
		catch (_:StoreUnreadable)
			caughtInPlace = true;
		expect(caughtInPlace, "bytesInPlace over a corrupted block throws StoreUnreadable");

		// Streaming a multi-block segment matches the in-memory segment byte for byte.
		var streamTemp = Sys.getEnv("TMPDIR");
		if (streamTemp == null)
			streamTemp = "out";
		var streamDir = streamTemp + "/query-store-blocks-" + Std.random(0x7fffffff);
		QueryStoreFiles.save(streamDir, QueryStoreFiles.NO_TIP, 16, (_, output) -> {
			var streamed = @:privateAccess QueryStoreWriter.streaming(output);
			var a = streamed.beginSection();
			streamed.bytes(payload);
			streamed.endSection(a);
			var b = streamed.beginSection();
			streamed.bytes(payload);
			streamed.endSection(b);
			var c = streamed.beginSection();
			streamed.bytes(payload);
			streamed.endSection(c);
			@:privateAccess streamed.finishStream([1, 1]);
		});
		var streamedFiles = QueryStoreFiles.newestFirst(streamDir);
		expect(streamedFiles.length == 1 && sys.io.File.getBytes(streamedFiles[0]).compare(segment) == 0,
			"a streamed multi-block segment matches the in-memory segment byte for byte");
		for (name in sys.FileSystem.readDirectory(streamDir))
			sys.FileSystem.deleteFile(streamDir + "/" + name);
		sys.FileSystem.deleteDirectory(streamDir);

		// Flipping a byte in the trailer or prologue checksum fails immediately at `open`.
		var badTrailer = segment.sub(0, segment.length);
		badTrailer.set(badTrailer.length - 8, badTrailer.get(badTrailer.length - 8) ^ 0x40);
		var caughtTrailer = false;
		try {
			@:privateAccess QueryStoreReader.open(badTrailer);
		} catch (_:StoreUnreadable)
			caughtTrailer = true;
		expect(caughtTrailer, "corrupted trailer fails at open");

		var badPrologue = segment.sub(0, segment.length);
		badPrologue.set(10, badPrologue.get(10) ^ 0x40);
		var caughtPrologue = false;
		try {
			@:privateAccess QueryStoreReader.open(badPrologue);
		} catch (_:StoreUnreadable)
			caughtPrologue = true;
		expect(caughtPrologue, "corrupted prologue checksum fails at open");

		// Edge cases: empty body (0 blocks) and exact single-block body (`BLOCK_SIZE` bytes).
		var emptyWriter = @:privateAccess new QueryStoreWriter();
		var emptyBytes = @:privateAccess emptyWriter.finish([1, 1]).bytes();
		expect(@:privateAccess QueryStoreReader.open(emptyBytes) != null, "empty body segment opens");

		var exactWriter = @:privateAccess new QueryStoreWriter();
		exactWriter.laidOut(blockSize - 4, (buf, at) -> buf.fill(at, blockSize - 4, 0x5A));
		var exactBytes = @:privateAccess exactWriter.finish([1, 1]).bytes();
		var exactReader = @:privateAccess QueryStoreReader.open(exactBytes);
		if (exactReader == null)
			throw "exact block-boundary body segment opens";
		expect(exactReader.bytes().length == blockSize - 4, "exact block-boundary body reads cleanly");
	}

	static function checkOwnedBytes():Void {
		var block = QueryStoreWriter.BLOCK_SIZE;
		for (count in [0, 5, block - 1, block, block + 1]) {
			var packed = haxe.io.Bytes.alloc((count + 11) & ~3);
			packed.fill(0, packed.length, 0xA5);
			var copied = @:privateAccess new QueryStoreWriter();
			var owned = @:privateAccess new QueryStoreWriter();
			var a = copied.beginSection(), b = owned.beginSection();
			copied.bytesSlice(packed, 0, count);
			owned.ownedBytes(packed, count);
			copied.int(42);
			owned.int(42);
			copied.endSection(a);
			owned.endSection(b);
			var reference = @:privateAccess copied.finish([1, 1]).bytes();
			var result = @:privateAccess owned.finish([1, 1]);
			expect(result.bytes().compare(reference) == 0, "owned buffer padding and checksums for " + count);
			if (count >= block)
				expect([for (index in 0...result.segments.segmentCount) result.segments.segmentBytes(index)]
					.contains(packed),
					"the segment keeps the transferred buffer");
		}
	}

	static function checkStringIds():Void {
		var table = new compiler.core.StringInterner();
		var names = ["", "café", "🐝", "終", "cafe\u0301"];
		for (i in 0...4096)
			names.push('common.prefix.$i');
		for (i in 0...names.length) {
			expect(table.find(names[i]) == -1, "lookup must not insert a new name");
			expect(table.intern(names[i]) == i, "ids follow first occurrence");
		}
		for (i in 0...names.length) {
			var index = names.length - 1 - i;
			expect(table.find(names[index]) == index && table.intern(names[index]) == index
				&& table.names[index] == names[index], "name ids survive collisions and table growth");
		}
		expect(table.names.length == names.length, "duplicate names do not extend the table");
	}

	/** `DigestNumbers` finds each number by what it stands for, after its table grew, after some were dropped and from a store. */
	static function checkDigestNumbers():Void {
		var count = 1000, digest = new WideDigest(), numbers = new compiler.query.DigestNumbers();
		function of(index:Int):WideDigest {
			digest.reset();
			digest.string("text " + index);
			digest.finish();
			return digest;
		}
		function holds(table:compiler.query.DigestNumbers, what:String, expected:Int->Int):Void
			for (index in 0...count)
				expect(table.get(of(index)) == expected(index), '$what: number of text $index');
		holds(numbers, "an empty table", _ -> 0);
		for (index in 0...count)
			numbers.set(of(index), index + 1);
		holds(numbers, "a grown table", index -> index + 1);
		numbers.set(of(7), count + 1);
		numbers.retain(number -> number % 2 == 1);
		holds(numbers, "a table with half dropped", index -> index == 7 ? count + 1 : index % 2 == 0 ? index + 1 : 0);
		var writer = @:privateAccess new QueryStoreWriter();
		numbers.write(writer, count >> 1);
		var reader = @:privateAccess QueryStoreReader.open(writer.finish([1, 1]).bytes()),
			loaded = new compiler.query.DigestNumbers();
		if (reader == null)
			throw "a segment of numbers opens";
		loaded.set(of(7), 3);
		loaded.set(of(1), 2);
		loaded.read(reader);
		holds(loaded, "a table read from a store", index -> index == 7 ? count + 1 : index == 1 ? 2
			: index % 2 == 0 && index + 1 > count >> 1 ? index + 1 : 0);
	}

	static function main():Void {
		checkDigestNumbers();
		checkStringIds();
		checkOwnedBytes();
		var names = ["", "café", "🐝", "ascii", "café", "終"];
		var writer = @:privateAccess new QueryStoreWriter();
		for (name in names)
			writer.text(name);
		var segment = @:privateAccess writer.finish([1, 1]).bytes();
		var reader = @:privateAccess QueryStoreReader.open(segment);
		if (reader == null)
			throw "UTF-8 name table opens";
		for (name in names)
			expect(reader.text() == name, "UTF-8 name round trip " + name);

		checkSubstringDigest();
		checkByteRangeDigest();
		checkPerBlockIntegrity();
		var first = new Process(0, 0, false);
		first.build([2, 3, 4]);
		expect(first.totalAt(0) == 5 && first.totalAt(1) == 7, "first totals");
		expect(first.viaHidden.get(first.database, 0).value == 4, "first via hidden");
		var store = first.database.save(IDENTITY, true).bytes();

		// A restart with nothing changed computes nothing: the totals' values come from the store, their reads verify against the
		// magnitudes' and sources' digests, and no magnitude is computed, as no reader needs its value.
		var restarted = new Process(100, 3, true);
		expect(restarted.database.load(IDENTITY, [store]), "the store loads");
		restarted.build([2, 3, 4]);
		var computed = restarted.database.computations;
		expect(restarted.totalAt(0) == 5 && restarted.totalAt(1) == 7, "restarted totals");
		expect(restarted.database.computations == computed, "a restart with nothing changed computes nothing: "
			+ [for (name => n in restarted.calls) name + "=" + n].join(","));

		// A memo that read a kind no process persists is dropped: nothing says whether what it read changed.
		expect(restarted.viaHidden.get(restarted.database, 100).value == 4, "via hidden after a restart");
		expect(restarted.callsOf("via-hidden") == 1 && restarted.callsOf("hidden") == 1,
			"what read an unpersisted kind is computed");

		// An edit after a restart computes what the same edit computes in the live session: the magnitude of the changed source,
		// which comes out the same, so the totals over it are not computed (early cutoff by its digest).
		first.build([-2, 3, 4]);
		var liveBefore = first.database.computations;
		expect(first.totalAt(0) == 5, "live total after the edit");
		var live = first.database.computations - liveBefore;

		var edited = new Process(50, 1, false);
		expect(edited.database.load(IDENTITY, [store]), "the store loads again");
		edited.build([-2, 3, 4]);
		var before = edited.database.computations;
		expect(edited.totalAt(0) == 5, "restarted total after the edit");
		expect(edited.database.computations - before == live,
			"an edit after a restart computes as much as in the live session ("
			+ (edited.database.computations - before) + " against " + live + ")");
		expect(edited.callsOf("magnitude") == 1 && edited.callsOf("total") == 0, "only the edited magnitude");

		// A changed magnitude recomputes the totals that read it, and only those.
		edited.database.newRevision(false);
		edited.database.set(edited.source, 52, 9);
		expect(edited.totalAt(1) == 12 && edited.totalAt(0) == 5, "a changed source recomputes its total");
		expect(edited.callsOf("total") == 1, "only the total that read it");

		// A loaded input is read only once this process set it: the store holds its digest, not its value.
		var unset = new Process(0, 0, false);
		expect(unset.database.load(IDENTITY, [store]), "the store loads a third time");
		unset.database.newRevision(false);
		var refused = false;
		try
			unset.database.get(unset.source, 0)
		catch (_:InternalError)
			refused = true;
		expect(refused, "an input loaded but not set is not read");

		// Another store, or none, loads nothing.
		var other = new Process(0, 0, false);
		expect(!other.database.load(IDENTITY, [haxe.io.Bytes.ofString("not a query store")]),
			"bytes that are not a store load nothing");

		// A store written after a restart reads the same: what was loaded is written again.
		var again = edited.database.save(IDENTITY, true).bytes();
		var third = new Process(7, 2, true);
		expect(third.database.load(IDENTITY, [again]), "a store written after a restart loads");
		third.build([-2, 3, 9]);
		var thirdBefore = third.database.computations;
		expect(third.totalAt(0) == 5 && third.totalAt(1) == 12, "totals after a second restart");
		expect(third.database.computations == thirdBefore, "a second restart with nothing changed computes nothing");

		// A store of segments: each written after a build holds what changed since the last, and loading them in order gives what
		// the last build left. A later segment's memo replaces an earlier one's for the same key.
		var a = new Process(0, 0, false);
		a.build([1, 2, 3]);
		a.totalAt(0);
		a.totalAt(1);
		var baseSegment = a.database.save(IDENTITY, true), base = baseSegment.bytes();
		var b = new Process(20, 1, true);
		expect(b.database.load(IDENTITY, [base]), "the base segment loads");
		b.build([1, 5, 3]);
		expect(b.totalAt(0) == 6 && b.totalAt(1) == 8, "totals after the second build");
		var deltaSegment = b.database.save(IDENTITY, false), delta = deltaSegment.bytes();
		expect(delta.length < base.length, "a segment written after a build holds less than a whole store ("
			+ delta.length + " against " + base.length + ")");
		var c = new Process(40, 2, false);
		expect(c.database.load(IDENTITY, [base, delta]), "both segments load");
		c.build([1, 5, 3]);
		var cBefore = c.database.computations;
		expect(c.totalAt(0) == 6 && c.totalAt(1) == 8, "totals from two segments");
		expect(c.database.computations == cBefore, "two segments with nothing changed compute nothing");
		expect(c.total.capacity() == b.total.capacity(), "a repeated slot table must not double the memo columns");

		// A later segment can reuse a slot for a different key. Loading the union needs
		// room for both even though each segment lists only one slot.
		var reuse = new Process(0, 0, false);
		reuse.build([1, 2, 3]);
		reuse.totalAt(1);
		var original = reuse.database.save(IDENTITY, true).bytes();
		reuse.build([1, 2, 3]);
		@:privateAccess reuse.total.drop(reuse.total.slotOf(1));
		reuse.totalAt(0);
		var replacement = reuse.database.save(IDENTITY, false).bytes();
		var union = new Process(0, 0, false);
		expect(union.database.load(IDENTITY, [original, replacement]), "reused slot segments load");
		union.build([1, 2, 3]);
		expect(union.totalAt(0) == 3 && union.totalAt(1) == 5 && union.callsOf("total") == 0,
			"a reused slot keeps both loaded keys distinct");

		// A process that loaded segments whose slots differ from its own writes the next over their table: a key dropped, one
		// given its slot, and new ones, all found by a process that loads the three.
		@:privateAccess union.total.drop(union.total.slotOf(0));
		union.database.newRevision(false);
		for (key in 3...8)
			union.database.set(union.source, key, key + 1);
		for (key in [4, 5, 6])
			union.totalAt(key);
		var chained = union.database.save(IDENTITY, false).bytes();
		var last = new Process(30, 2, true);
		expect(last.database.load(IDENTITY, [original, replacement, chained]), "a chain of slot tables loads");
		last.build([1, 2, 3, 4, 5, 6, 7, 8]);
		expect([for (key in [1, 4, 5, 6]) last.totalAt(key)].join(",") == "5,11,13,15" && last.callsOf("total") == 0,
			"every key of a chain is found where it was moved");
		last.build([1, 2, 3, 4, 5, 6, 7, 9]);
		expect(last.totalAt(6) == 16 && last.totalAt(5) == 13 && last.callsOf("total") == 1,
			"a chain's memos still name what they read");

		// A segment names the keys that changed place since the last, not every key.
		var many = new Process(0, 0, false);
		many.build([for (index in 0...300) index]);
		for (key in 0...299)
			many.totalAt(key);
		many.database.save(IDENTITY, true);
		var wrote = many.database.savedAt;
		many.build([for (index in 0...300) index == 7 ? 70 : index]);
		for (key in 0...299)
			many.totalAt(key);
		var section = @:privateAccess new compiler.query.QueryStore.QueryStoreWriter();
		@:privateAccess many.total.save(section, wrote);
		expect((@:privateAccess section.finish([])).bytes().length < 300,
			"a segment repeats no key that kept its slot");
		var d = new Process(0, 0, false);
		expect(!d.database.load(IDENTITY, [delta, base]), "segments out of order load nothing");
		expect(!d.database.load("compiler 2, configuration 1", [base]), "a store of another compiler loads nothing");

		// On disk: segments in a directory, appended and replaced by a whole one, never written in place.
		var temp = Sys.getEnv("TMPDIR");
		if (temp == null)
			temp = "out";
		var directory = temp + "/query-store-" + Std.random(0x7fffffff);
		var first = saved(QueryStoreFiles.save(directory, QueryStoreFiles.NO_TIP, 16, held(_ -> baseSegment)));
		var second = saved(QueryStoreFiles.save(directory, first, 16,
			held(whole -> whole ? baseSegment : deltaSegment)));
		expect(QueryStoreFiles.count(directory) == 2, "two segments on disk");
		var third = saved(QueryStoreFiles.save(directory, first, 16,
			held(whole -> whole ? baseSegment : deltaSegment)));
		expect(third != first && third != second && QueryStoreFiles.count(directory) == 1,
			"a segment made after one that is not the last is written whole");
		QueryStoreFiles.save(directory, third, 16, held(whole -> whole ? baseSegment : deltaSegment));
		var e = new Process(60, 0, true);
		expect(e.database.load(IDENTITY, QueryStoreFiles.read(directory).segments), "the segments on disk load");
		e.build([1, 5, 3]);
		var eBefore = e.database.computations;
		expect(e.totalAt(1) == 8 && e.database.computations == eBefore, "the store on disk holds the last build");
		var laidOut = e.database.save(IDENTITY, true).bytes();
		QueryStoreFiles.save(directory, QueryStoreFiles.NO_TIP, 16,
			(_, output) -> e.database.stream(IDENTITY, true, output));
		expect(QueryStoreFiles.count(directory) == 1, "a compaction leaves one segment");
		// A segment streamed to its file, its section lengths written back and its checksum taken over the file, is the one laid
		// out in memory.
		var newest = QueryStoreFiles.newestFirst(directory);
		expect(newest.length >= 1 && sys.io.File.getBytes(newest[0]).compare(laidOut) == 0,
			"a streamed segment is the segment laid out in memory, byte for byte");
		// A segment the compaction replaced but could not remove (one a process maps, on Windows) is not the store's, and goes when
		// a process holding the lock can remove it.
		var replaced = directory + "/00000001.segment";
		sys.io.File.saveBytes(replaced, haxe.io.Bytes.ofString("replaced"));
		expect(QueryStoreFiles.count(directory) == 1, "a segment before the newest whole one is not the store's");
		var f = new Process(80, 0, false);
		expect(f.database.load(IDENTITY, QueryStoreFiles.read(directory).segments), "the compacted store loads");
		expect(!sys.FileSystem.exists(replaced), "reading the store removes a segment it replaced");
		f.build([1, 5, 3]);
		var fBefore = f.database.computations;
		expect(f.totalAt(0) == 6 && f.database.computations == fBefore, "the compacted store holds the last build");
		#if hl
		// A segment is unmapped once nothing read from it in place is left: a server does not keep the segments it replaced.
		// Read on a worker thread so no stale pointer on this thread's conservative stack keeps the mapped segment alive.
		var mappedBefore = QueryStoreFiles.mappedBytes();
		var readCount = 0;
		var mappedDuring = 0.0;
		var done = new sys.thread.Lock();
		sys.thread.Thread.create(() -> {
			readCount = segmentsRead(directory);
			mappedDuring = QueryStoreFiles.mappedBytes();
			done.release();
		});
		done.wait();
		expect(readCount > 0 && mappedDuring > mappedBefore, "a segment read is mapped");
		hl.Gc.major();
		hl.Gc.major();
		expect(QueryStoreFiles.mappedBytes() <= mappedBefore, "a segment nothing holds is unmapped");
		#end
		e.database.close();
		f.database.close();
		for (name in sys.FileSystem.readDirectory(directory))
			sys.FileSystem.deleteFile(directory + "/" + name);
		sys.FileSystem.deleteDirectory(directory);

		// Stores of other identities go past their age, then while the stores are over their size; the current one stays.
		var root = temp + "/query-stores-" + Std.random(0x7fffffff);
		for (name in ["a", "b", "c"])
			QueryStoreFiles.save(root + "/" + name, QueryStoreFiles.NO_TIP, 16, held(_ -> baseSegment));
		QueryStoreFiles.evict(root, root + "/b", 1e9, base.length * 3);
		expect(QueryStoreFiles.stores(root).length == 3, "stores within their age and size are kept");
		QueryStoreFiles.evict(root, root + "/b", 1e9, base.length * 2);
		expect(QueryStoreFiles.stores(root).length == 2, "the stores over their size lose one");
		QueryStoreFiles.evict(root, root + "/b", -1, base.length * 3);
		expect(QueryStoreFiles.stores(root).join(",") == root + "/b",
			"the stores past their age go, the current one stays");
		for (name in sys.FileSystem.readDirectory(root + "/b"))
			sys.FileSystem.deleteFile(root + "/b/" + name);
		sys.FileSystem.deleteDirectory(root + "/b");
		sys.FileSystem.deleteDirectory(root);

		// A segment that is gone takes those after it with it, and the next is written whole.
		var gap = temp + "/query-store-gap-" + Std.random(0x7fffffff), gapTip = QueryStoreFiles.NO_TIP;
		for (_ in 0...3)
			gapTip = saved(QueryStoreFiles.save(gap, gapTip, 16, held(whole -> whole ? baseSegment : deltaSegment)));
		sys.FileSystem.deleteFile(QueryStoreFiles.newestFirst(gap)[1]);
		var readable = QueryStoreFiles.read(gap).segments;
		expect(QueryStoreFiles.count(gap) == 1 && readable.length == 1,
			"a segment whose predecessor is gone is not read");
		// Windows does not delete a file that is mapped, and the collector unmaps one only when it finds it.
		for (segment in readable)
			runtime.StoreNatives.unmap(segment);
		QueryStoreFiles.save(gap, gapTip, 16, held(whole -> {
			expect(whole, "a store with a segment missing is written whole");
			baseSegment;
		}));
		for (name in sys.FileSystem.readDirectory(gap))
			sys.FileSystem.deleteFile(gap + "/" + name);
		sys.FileSystem.deleteDirectory(gap);

		// A database where a stage recorded only part of what it read is not written: a later build would trust those reads.
		var partial = new Process(0, 0, false);
		partial.build([1, 2]);
		partial.totalAt(0);
		partial.database.recordsPartialReads();
		var refusedPartial = false;
		try
			partial.database.save(IDENTITY, true)
		catch (_:InternalError)
			refusedPartial = true;
		expect(refusedPartial, "a database with partial reads writes no store");

		Sys.println("query store: ok");
	}
}
