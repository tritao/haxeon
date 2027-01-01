package compiler.core;

import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import std.thread.Mutex;

/**
 * A place source positions are counted from: a member declaration of a file (a method, a field, an enum constructor), named by
 * its path and its name in the file, or the whole file. The IR keeps a position as its anchor and the distance from it
 * (`SourceLocation`), so text moved above a declaration leaves the code of everything in it as it was; what a build writes out
 * finds the anchor's place in that build's text (`SourceAnchors`). See docs/design/WARM_REBUILD_REUSE.md.
 *
 * Interned: one anchor per path and name, numbered in the order the process first sees them. A number may index tables but must
 * never reach what a compile writes or decide its order: a build names an anchor by its `path` and `key`.
 */
@:lifetime(permanent)
@:threadSafe
class SourceAnchor {
	/** By path, then by name in the file: a map per file, so the path is not spelled again in every declaration's key. */
	@:processWide("interned anchors: a path and name always denote the same anchor, and the table only grows")
	static final byPath:Map<String, Map<String, SourceAnchor>> = [];

	@:processWide("guards interning, which the parse threads and the compile thread may both do")
	static final lock = new Mutex();

	static inline final CHUNK_BITS = 12;
	static inline final CHUNK_SIZE = 1 << CHUNK_BITS;

	/** The anchors by id, in chunks that never move once made, so `at` needs no lock (as `IrSymbol` keeps its symbols). */
	@:processWide("interned anchors, by id: the chunks only fill")
	static final chunks:Array<Null<Array<Null<SourceAnchor>>>> =
		{var slots: Array<Null<Array<Null<SourceAnchor>>>> = [];
	slots.resize(1 << 14);
	slots;
	};

	@:processWide("how many anchors are interned, written under the lock")
	static var count = 0;

	public final id:Int;
	public final path:String;

	/** The declaration's name in its file, `Type.member` (with `#n` for the n-th repeat of a name), or "" for the whole file. */
	public final key:String;

	function new(id:Int, path:String, key:String) {
		this.id = id;
		this.path = path;
		this.key = key;
	}

	/** The anchor of declaration `key` of the file at `path`, made the first time it is asked for. */
	public static function of(path:String, key:String):SourceAnchor {
		lock.acquire();
		var inFile = byPath.get(path);
		if (inFile == null) {
			inFile = [];
			byPath.set(path, inFile);
		}
		var anchor = inFile.get(key);
		if (anchor == null) {
			var id = count, chunk = chunks[id >> CHUNK_BITS];
			if (chunk == null) {
				if (id >> CHUNK_BITS >= chunks.length) {
					lock.release();
					throw new InternalError('More than ${chunks.length * CHUNK_SIZE} source anchors');
				}
				chunk = [];
				// A slot is null until `of` gives its id.
				chunk.resize(CHUNK_SIZE);
				chunks[id >> CHUNK_BITS] = chunk;
			}
			anchor = new SourceAnchor(id, path, key);
			chunk[id & (CHUNK_SIZE - 1)] = anchor;
			inFile.set(key, anchor);
			count = id + 1;
		}
		lock.release();
		return anchor;
	}

	/** The ids of the anchors of the file at `path` that `of` has given, in no order. */
	public static function idsIn(path:String):Array<Int> {
		lock.acquire();
		var inFile = byPath.get(path), ids = inFile == null ? [] : [for (anchor in inFile) anchor.id];
		lock.release();
		return ids;
	}

	/** The anchor with id `id`, which must be one `of` has given. */
	public static function at(id:Int):SourceAnchor {
		var chunk = id < 0 ? null : chunks[id >> CHUNK_BITS];
		var anchor = chunk == null ? null : chunk[id & (CHUNK_SIZE - 1)];
		if (anchor == null)
			throw new InternalError('No source anchor $id');
		return anchor;
	}

	/** The anchor of the whole file at `path`, from which positions count as they do in the file. */
	public static inline function file(path:String):Int
		return of(path, "").id;
}

/**
 * Where a build's sources put each anchor: its file, the offset and line it starts at, and the content hash of the file's text,
 * which names the snapshot a module carries of it. The files are the build's modules: whatever lowers IR made from modules by
 * itself (a test of a compiler's output, the stateless backend) passes the compiler's (`Compiler.sourceAnchors`). An anchor no
 * text places any more is where the session last placed it (`SourceAnchorHistory`): a live module keeps the code of functions an
 * edit removed. An anchor of the whole file of anything else (generated code) starts at offset 0 on line 1 and has no snapshot.
 *
 * A session's build starts from the last build's placements (`new` with `previous`): an anchor is placed alike while its file is
 * the same text, so only the anchors of the files that changed, and those the history placed, are placed again. The two share
 * their tables' chunks until either writes one, which it copies first: a failed build leaves the last one's as they were.
 */
@:threadSafe
class SourceAnchors {
	static inline final CHUNK_BITS = 12;
	static inline final CHUNK_SIZE = 1 << CHUNK_BITS;
	static inline final CHUNK_MASK = CHUNK_SIZE - 1;
	static inline final INITIAL_CHUNKS = 32;

	final files:Map<String, SourceFile>;
	final history:Null<SourceAnchorHistory>;
	final lock = new Mutex();

	/**
	 * By anchor id, in fixed-size chunks that never move once allocated (as `SourceAnchor.chunks`): hot reads of `offset`,
	 * `line` and `hash` need no lock once `offsetChunks` publishes a non-negative offset. Allocated lazily so sourceless or
	 * short-lived instances pay zero table memory.
	 */
	var offsetChunks:Null<Array<Null<Array<Int>>>> = null;

	var lineChunks:Null<Array<Null<Array<Int>>>> = null;
	var hashChunks:Null<Array<Null<Array<Int>>>> = null;

	/**
	 * By chunk, whether this made it and may write it: a chunk another build's placements share (`new` with `previous`) is copied
	 * before a write.
	 */
	var ownedChunks:Array<Bool> = [];

	/** The anchors the history placed, which depend on more than their file's text: a next build places them again. */
	var fromHistory:Array<Int> = [];

	/** Whether this holds no sources at all, as for a program made without a build's: every anchor is at its file's start. */
	final sourceless:Bool;

	/** The placements taken from the last build's that `--check-reuse` compared with the ones made now (`new` with `check`). */
	public var checkedTaken(default, null) = 0;

	/**
	 * The placements of `files`, with what `history` remembers; with `previous`, the last build's with the same history, those of
	 * the anchors whose file is the same text taken from it. With `check` (`--check-reuse`), every placement taken is compared
	 * with the one made now.
	 */
	public function new(files:Map<String, SourceFile>, ?history:SourceAnchorHistory, ?previous:SourceAnchors,
			check = false) {
		this.files = files;
		this.history = history;
		sourceless = history == null && Maps.isEmpty(files);
		if (previous != null && history != null && previous.history == history) {
			follow(previous);
			if (check)
				checkTaken();
		}
	}

	/** Takes `previous`'s placements but those of the anchors whose file changed or that the history placed. */
	function follow(previous:SourceAnchors):Void {
		previous.lock.acquire();
		var offsets = previous.offsetChunks,
			lines = previous.lineChunks,
			hashes = previous.hashChunks,
			again = previous.fromHistory;
		if (offsets != null && lines != null && hashes != null) {
			offsetChunks = offsets.copy();
			lineChunks = lines.copy();
			hashChunks = hashes.copy();
			// Shared from now on: neither writes a chunk without copying it.
			for (index in 0...previous.ownedChunks.length)
				previous.ownedChunks[index] = false;
		}
		previous.lock.release();
		if (offsetChunks == null)
			return;
		for (anchor in again)
			forget(anchor);
		for (path => file in files) {
			var before = previous.files.get(path);
			if (before != file)
				forgetFile(path, before);
		}
		for (path => before in previous.files)
			if (!files.exists(path))
				forgetFile(path, before);
	}

	/**
	 * Forgets the placements of the anchors of the file at `path`, whose text `before` was: the history keeps the place `before`
	 * gave each, so an anchor the new text lacks is where the last build put it, not where a failed build since put it.
	 */
	function forgetFile(path:String, before:Null<SourceFile>):Void {
		var known = history;
		for (anchor in SourceAnchor.idsIn(path)) {
			if (before != null && known != null && placed(anchor)) {
				var index = before.anchorIndex(anchor);
				if (index != SourceFile.NO_ANCHOR)
					known.record(anchor, before.anchorOffset(index), before.anchorLine(index), before.contentHash());
			}
			forget(anchor);
		}
	}

	/** Whether this holds a placement of `anchor`. */
	inline function placed(anchor:Int):Bool {
		var chunks = offsetChunks, ci = anchor >> CHUNK_BITS;
		var chunk = chunks != null && ci < chunks.length ? chunks[ci] : null;
		return chunk != null && chunk[anchor & CHUNK_MASK] >= 0;
	}

	/** Drops the placement of `anchor`, so `find` places it again; before this is read by any other thread. */
	function forget(anchor:Int):Void {
		if (!placed(anchor))
			return;
		var ci = anchor >> CHUNK_BITS;
		own(ci);
		var chunks = offsetChunks, chunk = chunks == null ? null : chunks[ci];
		if (chunk != null)
			chunk[anchor & CHUNK_MASK] = -1;
	}

	/** `--check-reuse`: every placement taken from the last build's is the one the build's sources give now. */
	function checkTaken():Void {
		var offsets = offsetChunks, lines = lineChunks, hashes = hashChunks;
		if (offsets == null || lines == null || hashes == null)
			return;
		for (ci in 0...offsets.length) {
			var o = offsets[ci], l = lines[ci], h = hashes[ci];
			if (o == null || l == null || h == null)
				continue;
			for (slot in 0...CHUNK_SIZE)
				if (o[slot] >= 0) {
					var anchor = (ci << CHUNK_BITS) | slot,
						entry = SourceAnchor.at(anchor),
						file = files.get(entry.path);
					var index = file == null ? SourceFile.NO_ANCHOR : file.anchorIndex(anchor);
					var fresh = (file != null
						&& index != SourceFile.NO_ANCHOR) ? [
							file.anchorOffset(index),
							file.anchorLine(index),
							file.contentHash()
						] : (file
						== null && entry.key == "") ? [
							0,
							1,
							0
						] : null;
					checkedTaken++;
					if (fresh == null || fresh[0] != o[slot] || fresh[1] != l[slot] || fresh[2] != h[slot])
						throw new InternalError('Source anchor "${entry.key}" of ${entry.path} was taken from the last build at '
							+ '${o[slot]} line ${l[slot]}, but the build\'s sources place it at ${fresh == null ? "nothing" : fresh.join(" line ")}');
				}
		}
	}

	/** Whether `anchor` has a place: in the build's sources, or where the session last placed it. */
	public function places(anchor:Int):Bool {
		var entry = SourceAnchor.at(anchor), file = files.get(entry.path), known = history;
		return (file == null ? entry.key == "" : file.anchorIndex(anchor) != SourceFile.NO_ANCHOR)
			|| (known != null && known.knows(anchor));
	}

	/** An anchor's file. */
	public inline function path(anchor:Int):String
		return SourceAnchor.at(anchor).path;

	/** The bytes `start` to `end` from an anchor, as a span of the build's text of its file; null when the build has none. */
	public function span(anchor:Int, start:Int, end:Int):Null<SourceSpan> {
		var file = files.get(path(anchor));
		if (file == null || !inCurrentText(anchor))
			return null;
		var from = offset(anchor);
		return file.span(from + start, from + end);
	}

	/** The byte offset in its file that an anchor's positions count from. */
	public inline function offset(anchor:Int):Int {
		var chunks = offsetChunks;
		if (chunks == null)
			return find(anchor);
		var ci = anchor >> CHUNK_BITS,
			chunk = ci < chunks.length ? chunks[ci] : null,
			known = chunk == null ? -1 : chunk[anchor & CHUNK_MASK];
		return known >= 0 ? known : find(anchor);
	}

	/** The line an anchor's lines count from. */
	public inline function line(anchor:Int):Int {
		var ci = anchor >> CHUNK_BITS, slot = anchor & CHUNK_MASK, chunks = offsetChunks;
		var oChunk = chunks != null && ci < chunks.length ? chunks[ci] : null;
		if (oChunk == null || oChunk[slot] < 0)
			find(anchor);
		var lChunks = lineChunks, lChunk = lChunks != null && ci < lChunks.length ? lChunks[ci] : null;
		return lChunk == null ? 1 : lChunk[slot];
	}

	/** The content hash of an anchor's file, or 0 when the build has no snapshot of it. */
	public inline function hash(anchor:Int):Int {
		var ci = anchor >> CHUNK_BITS, slot = anchor & CHUNK_MASK, chunks = offsetChunks;
		var oChunk = chunks != null && ci < chunks.length ? chunks[ci] : null;
		if (oChunk == null || oChunk[slot] < 0)
			find(anchor);
		var hChunks = hashChunks, hChunk = hChunks != null && ci < hChunks.length ? hChunks[ci] : null;
		return hChunk == null ? 0 : hChunk[slot];
	}

	/** The content hash of the build's text of the file at `path`; 0 when the build has none. */
	public function textHash(path:String):Int {
		var file = files.get(path);
		return file == null ? 0 : file.contentHash();
	}

	/** The content hash of the build's text of an anchor's file, wherever the anchor is placed; 0 when the build has none. */
	public function fileHash(anchor:Int):Int {
		var file = files.get(SourceAnchor.at(anchor).path);
		return file == null ? 0 : file.contentHash();
	}

	/** The declarations of the build's text of the file at `path`, in order of start: what the anchors in it count from. */
	public function declarations(path:String):Array<{key:String, offset:Int, line:Int}> {
		var file = files.get(path);
		return file == null ? [] : [for (index in 0...file.anchorCount()) {
			key: SourceAnchor.at(file.anchorId(index)).key,
			offset: file.anchorOffset(index),
			line: file.anchorLine(index)
		}];
	}

	/**
	 * Whether an anchor is placed in the build's text of its file: false for one placed in an older text (`SourceAnchorHistory`),
	 * and for one whose file has no text.
	 */
	public function inCurrentText(anchor:Int):Bool {
		var placed = hash(anchor);
		return placed != 0 && placed == fileHash(anchor);
	}

	static function growChunks(existing:Null<Array<Null<Array<Int>>>>, needed:Int):Array<Null<Array<Int>>> {
		var size = existing == null ? INITIAL_CHUNKS : existing.length;
		while (size <= needed)
			size <<= 1;
		var grown:Array<Null<Array<Int>>> = [];
		grown.resize(size);
		if (existing != null)
			for (i in 0...existing.length)
				grown[i] = existing[i];
		return grown;
	}

	/**
	 * Makes chunk `ci` of the three tables this one's to write: made when missing, copied when shared with another build's
	 * placements (`ownedChunks`). A copy is published offsets last, so a reader that finds an offset in it finds the rest.
	 */
	function own(ci:Int):Void {
		var oChunks = offsetChunks, lChunks = lineChunks, hChunks = hashChunks;
		var oTable:Array<Null<Array<Int>>>, lTable:Array<Null<Array<Int>>>, hTable:Array<Null<Array<Int>>>;
		if (oChunks == null || lChunks == null || hChunks == null || ci >= oChunks.length) {
			lTable = growChunks(lChunks, ci);
			hTable = growChunks(hChunks, ci);
			oTable = growChunks(oChunks, ci);
			lineChunks = lTable;
			hashChunks = hTable;
			offsetChunks = oTable;
		} else {
			oTable = oChunks;
			lTable = lChunks;
			hTable = hChunks;
		}
		var oChunk = oTable[ci], lChunk = lTable[ci], hChunk = hTable[ci];
		if (oChunk == null || lChunk == null || hChunk == null) {
			lTable[ci] = [for (_ in 0...CHUNK_SIZE) 0];
			hTable[ci] = [for (_ in 0...CHUNK_SIZE) 0];
			oTable[ci] = [for (_ in 0...CHUNK_SIZE) -1];
		} else if (ci >= ownedChunks.length || !ownedChunks[ci]) {
			lTable[ci] = lChunk.copy();
			hTable[ci] = hChunk.copy();
			oTable[ci] = oChunk.copy();
		} else
			return;
		while (ownedChunks.length <= ci)
			ownedChunks.push(false);
		ownedChunks[ci] = true;
	}

	function find(anchor:Int):Int {
		var ci = anchor >> CHUNK_BITS, slot = anchor & CHUNK_MASK;
		lock.acquire();
		try {
			var oChunks = offsetChunks, oChunk = oChunks != null && ci < oChunks.length ? oChunks[ci] : null;
			if (oChunk != null && oChunk[slot] >= 0) {
				var cached = oChunk[slot];
				lock.release();
				return cached;
			}
			var entry = SourceAnchor.at(anchor), file = files.get(entry.path), offset = 0, line = 1, hash = 0;
			var index = file == null ? SourceFile.NO_ANCHOR : file.anchorIndex(anchor), known = history;
			if (file != null && index != SourceFile.NO_ANCHOR) {
				offset = file.anchorOffset(index);
				line = file.anchorLine(index);
				hash = file.contentHash();
				if (known != null)
					known.record(anchor, offset, line, hash);
			} else if (known != null && known.knows(anchor)) {
				offset = known.offset(anchor);
				line = known.line(anchor);
				hash = known.hash(anchor);
				fromHistory.push(anchor);
			} else if (!sourceless && (file != null || entry.key != "")) {
				throw new InternalError('Source anchor "${entry.key}" is not a declaration of ${entry.path}');
			}
			own(ci);
			var lTable = lineChunks, hTable = hashChunks, oTable = offsetChunks;
			var l = lTable == null ? null : lTable[ci],
				h = hTable == null ? null : hTable[ci],
				o = oTable == null ? null : oTable[ci];
			if (l == null || h == null || o == null) {
				throw new InternalError('No table chunk for source anchor $anchor');
			}
			l[slot] = line;
			h[slot] = hash;
			o[slot] = offset;
			lock.release();
			return offset;
		} catch (error:Exception) {
			lock.release();
			throw error;
		}
	}
}

/**
 * Where a session's builds last placed each anchor (`SourceAnchors`), by anchor id: the place of the code a live module keeps
 * after an edit removed its declaration, as the last text that had it put it.
 */
class SourceAnchorHistory {
	final offsets:Array<Int> = [];
	final lines:Array<Int> = [];
	final hashes:Array<Int> = [];

	public function new() {}

	public function record(anchor:Int, offset:Int, line:Int, hash:Int):Void {
		while (offsets.length <= anchor) {
			offsets.push(-1);
			lines.push(0);
			hashes.push(0);
		}
		offsets[anchor] = offset;
		lines[anchor] = line;
		hashes[anchor] = hash;
	}

	public inline function knows(anchor:Int):Bool
		return anchor < offsets.length && offsets[anchor] >= 0;

	public inline function offset(anchor:Int):Int
		return offsets[anchor];

	public inline function line(anchor:Int):Int
		return lines[anchor];

	public inline function hash(anchor:Int):Int
		return hashes[anchor];
}
