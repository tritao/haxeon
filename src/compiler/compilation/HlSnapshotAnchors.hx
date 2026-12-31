package compiler.compilation;

import compiler.backend.hl.HlFunction;
import compiler.core.InternalError;
import compiler.core.SourceAnchor.SourceAnchors;

/**
 * The anchors the functions of a module name, by the file each is in, which a session keeps from one plain build to the next:
 * which texts a module names follows from its files, so a body edit places again only the anchors of the files whose text or
 * anchors it changed, not every anchor of the program.
 *
 * A build takes the last one's with `copy` and writes only that: the files it changes are copied before the first write, so a
 * build that fails leaves the last one's counts as they were.
 */
class HlSnapshotAnchors {
	/** By path. A file is here while some function names an anchor in it. */
	final files:Map<String, HlSnapshotFile>;

	/** The paths whose entries are this object's to write (`copy`). */
	final owned:Map<String, Bool> = [];

	public function new(?files:Map<String, HlSnapshotFile>)
		this.files = files == null ? [] : files;

	public function copy():HlSnapshotAnchors
		return new HlSnapshotAnchors(files.copy());

	/** The paths of the files some function names an anchor in. */
	public function paths():Iterator<String>
		return files.keys();

	public function add(fn:HlFunction, sources:SourceAnchors):Void
		for (anchor in fn.anchors()) {
			var file = writable(sources.path(anchor)), known = file.anchors.get(anchor);
			if (known == null)
				file.hashes = null;
			file.anchors.set(anchor, (known ?? 0) + 1);
		}

	public function remove(fn:HlFunction, sources:SourceAnchors):Void
		for (anchor in fn.anchors()) {
			var path = sources.path(anchor), file = writable(path), next = (file.anchors.get(anchor) ?? 0) - 1;
			if (next > 0) {
				file.anchors.set(anchor, next);
				continue;
			}
			file.anchors.remove(anchor);
			file.hashes = null;
			if (file.anchors.size() == 0) {
				files.remove(path);
				owned.remove(path);
			}
		}

	/**
	 * Adds to `referenced` the content hash of every text an anchor is placed in (`SourceAnchors.hash`): a file's are kept while
	 * its text and its anchors are the same. With `check` (`--check-reuse`), a kept answer is compared with the anchors'.
	 */
	public function reference(sources:SourceAnchors, referenced:Map<Int, Bool>, check:Bool):Void
		for (path => file in files) {
			var textHash = sources.textHash(path), hashes = file.hashes;
			if (hashes == null || file.textHash != textHash) {
				hashes = placedHashes(file, sources);
				file.hashes = hashes;
				file.textHash = textHash;
			} else if (check) {
				var fresh = placedHashes(file, sources);
				if (fresh.length != hashes.length)
					throw new InternalError('--check-reuse: the source texts $path\'s anchors are in changed');
				for (hash in fresh)
					if (hashes.indexOf(hash) < 0)
						throw new InternalError('--check-reuse: the source texts $path\'s anchors are in changed');
			}
			for (hash in hashes)
				referenced.set(hash, true);
		}

	static function placedHashes(file:HlSnapshotFile, sources:SourceAnchors):Array<Int> {
		var hashes:Array<Int> = [];
		for (anchor in file.anchors.keys()) {
			var hash = sources.hash(anchor);
			if (hash != 0 && hashes.indexOf(hash) < 0)
				hashes.push(hash);
		}
		return hashes;
	}

	function writable(path:String):HlSnapshotFile {
		var file = files.get(path);
		if (file != null && owned.exists(path))
			return file;
		var made = new HlSnapshotFile(file == null ? [] : file.anchors.copy());
		if (file != null) {
			made.hashes = file.hashes;
			made.textHash = file.textHash;
		}
		files.set(path, made);
		owned.set(path, true);
		return made;
	}
}

/** The anchors in one file, each with the number of times functions name it. */
class HlSnapshotFile {
	public final anchors:Map<Int, Int>;

	/** The hashes of the texts the anchors are placed in; null when they are to be asked again. */
	public var hashes:Null<Array<Int>> = null;

	/** The hash of the file's text when `hashes` were asked. */
	public var textHash = 0;

	public function new(anchors:Map<Int, Int>)
		this.anchors = anchors;
}
