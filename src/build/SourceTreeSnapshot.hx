package build;

import build.execution.ContentDigestCache;
import compiler.core.TextDigest;
import build.execution.AtomicFile;
import platform.HostFiles;
import std.bytes.Bytes;

/**
 * The listing of some directory trees, kept between processes with the value worked out from their files, so that unchanged
 * trees are checked without being listed: a `stat()` of each directory and file the listing names. A file added, removed or
 * renamed moves the times of its directory, and a file written moves its own, which no writer can put back (its status change
 * time). The value is kept only when every path had settled before the trees were listed, the rule of every persistent digest
 * (`ContentDigestCache`).
 */
class SourceTreeSnapshot {
	final digests:ContentDigestCache;
	final key:String;

	/** What the listing begins with: everything it depends on but the trees' contents. */
	final header:String;

	final file:String;

	/** The listing as read, to leave an unchanged one alone. */
	var listing = "";

	public function new(digests:ContentDigestCache, key:String, header:String) {
		this.digests = digests;
		this.key = key;
		this.header = header + "\n\n";
		file = digests.besideStore("tree-" + TextDigest.sha256(key));
	}

	/** The value kept for the trees as they are now, else null. */
	public function recall():Null<String> {
		try {
			if (!HostFiles.exists(file))
				return null;
			listing = HostFiles.readText(file);
			return listing.startsWith(header) ? digests.recall(key, TextDigest.sha256(listing),
				listing.removePrefix(header).split("\n")) : null;
		} catch (_:Exception) {
			return null;
		}
	}

	/** Keeps `value`, worked out from the trees' `paths` (every directory and file), listed from `listedAt` on. */
	public function keep(paths:Array<String>, value:String, listedAt:Float):Void {
		var current = header + paths.join("\n");
		try {
			if (current != listing)
				AtomicFile.writeBytes(file, Bytes.ofString(current));
		} catch (_:Exception) {
			return;
		}
		digests.keep(key, TextDigest.sha256(current), paths, value, listedAt);
	}
}
