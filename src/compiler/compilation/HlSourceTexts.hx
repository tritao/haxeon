package compiler.compilation;

import compiler.backend.hl.HlCode.HlSourceSnapshot;
import compiler.core.InternalError;
import compiler.core.Source.SourceFile;
import compiler.modules.ModuleState;
import std.bytes.Bytes;

/**
 * The source texts a module names (`HlCode.sourceTexts`): the text of each module file a function's lines are in, each once, in
 * order of its content hash. A session keeps them from one plain build to the next with the file of each module, so a body edit
 * exchanges the texts of the files it changed rather than sorting the program's again. Never written once made.
 */
class HlSourceTexts {
	public final sorted:Array<HlSourceSnapshot>;

	/** By place in the session's modules: its file, and its text among `sorted` when the module is named. */
	final files:Array<SourceFile>;

	final held:Array<Null<HlSourceSnapshot>>;

	function new(sorted:Array<HlSourceSnapshot>, files:Array<SourceFile>, held:Array<Null<HlSourceSnapshot>>) {
		this.sorted = sorted;
		this.files = files;
		this.held = held;
	}

	/** The texts of the modules whose text `referenced` names by hash or `paths` by path. */
	public static function of(modules:Map<String, ModuleState>, referenced:Map<Int, Bool>,
			paths:Map<String, Bool>):HlSourceTexts {
		var byHash:Map<Int, Bytes> = [],
			pathsByHash:Map<Int, Array<String>> = [],
			files:Array<SourceFile> = [],
			named:Array<Int> = [],
			held:Array<Null<HlSourceSnapshot>> = [];
		for (state in modules) {
			var source = state.source, hash = source.contentHash();
			files.push(source);
			held.push(null);
			if (!referenced.exists(hash) && !paths.exists(source.path))
				continue;
			named.push(files.length - 1);
			var content = source.bytes, existing = byHash.get(hash);
			if (existing != null && existing.compare(content) != 0)
				throw new InternalError('Source snapshot hash collision for ${source.path}');
			byHash.set(hash, content);
			var same = pathsByHash.get(hash);
			if (same == null)
				pathsByHash.set(hash, [source.path]);
			else {
				same.push(source.path);
				std.Comparison.sort(same);
			}
		}
		var snapshots:Map<Int, HlSourceSnapshot> = [
			for (hash => content in byHash)
				hash => {sourceHash: hash, paths: pathsByHash.get(hash) ?? [], content: content}
		];
		var sorted = [for (snapshot in snapshots) snapshot];
		sorted.sort((left, right) -> left.sourceHash < right.sourceHash ? -1 : left.sourceHash
			> right.sourceHash ? 1 : 0);
		for (place in named)
			held[place] = snapshots.get(files[place].contentHash());
		return new HlSourceTexts(sorted, files, held);
	}

	/**
	 * These texts with those of the modules whose file, or whether it is named, changed exchanged. Null when only `of` can tell
	 * them: the session has another number of modules, or a text to exchange is that of several files.
	 */
	public function patched(modules:Map<String, ModuleState>, referenced:Map<Int, Bool>,
			paths:Map<String, Bool>):Null<HlSourceTexts> {
		var place = 0,
			changed:Null<Array<Int>> = null,
			now:Array<SourceFile> = [];
		for (state in modules) {
			if (place >= files.length)
				return null;
			var source = state.source,
				named = referenced.exists(source.contentHash()) || paths.exists(source.path);
			if (source != files[place] || named != (held[place] != null)) {
				if (changed == null)
					changed = [];
				changed.push(place);
				now.push(source);
			}
			place++;
		}
		if (place != files.length)
			return null;
		if (changed == null)
			return this;
		var nextSorted = sorted.copy(), nextFiles = files.copy(), nextHeld = held.copy();
		// Every text that goes, before any that comes: two modules may exchange theirs.
		for (place in changed) {
			var old = held[place];
			if (old == null)
				continue;
			var at = position(nextSorted, old.sourceHash);
			if (old.paths.length != 1 || at >= nextSorted.length || nextSorted[at] != old)
				return null;
			nextSorted.splice(at, 1);
			nextHeld[place] = null;
		}
		for (index in 0...changed.length) {
			var place = changed[index], source = now[index], hash = source.contentHash();
			nextFiles[place] = source;
			if (!referenced.exists(hash) && !paths.exists(source.path))
				continue;
			var at = position(nextSorted, hash);
			if (at < nextSorted.length && nextSorted[at].sourceHash == hash)
				return null;
			var snapshot:HlSourceSnapshot = {sourceHash: hash, paths: [source.path], content: source.bytes};
			nextSorted.insert(at, snapshot);
			nextHeld[place] = snapshot;
		}
		return new HlSourceTexts(nextSorted, nextFiles, nextHeld);
	}

	/** Where in `texts` the text of hash `hash` is, or belongs. */
	static function position(texts:Array<HlSourceSnapshot>, hash:Int):Int {
		var low = 0, high = texts.length;
		while (low < high) {
			var middle = (low + high) >> 1;
			if (texts[middle].sourceHash < hash)
				low = middle + 1;
			else
				high = middle;
		}
		return low;
	}

	/** `--check-reuse`: fails unless `of` gives these texts. */
	public function check(modules:Map<String, ModuleState>, referenced:Map<Int, Bool>, paths:Map<String, Bool>):Void {
		var fresh = of(modules, referenced, paths).sorted, same = fresh.length == sorted.length;
		var index = 0;
		while (same && index < fresh.length) {
			var left = sorted[index], right = fresh[index];
			same = left.sourceHash == right.sourceHash && left.paths.length == right.paths.length
				&& left.content.compare(right.content) == 0;
			if (same)
				for (at in 0...left.paths.length)
					if (left.paths[at] != right.paths[at])
						same = false;
			index++;
		}
		if (!same)
			throw new InternalError("--check-reuse: the source texts patched from the last build differ from the modules'");
	}
}
