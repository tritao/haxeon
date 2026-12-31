package std.document;

import std.bytes.Bytes;
import std.document.Block.Item;
import std.document.Block.PathUse;
import std.document.SourceRange.SourcePosition;

/**
 * One file of a document snapshot. `path` is what the import resolver was given, relative to the main document, and empty for
 * a main document parsed without one. Every snapshot has files of its own, so a block's file also tells which snapshot it is from.
 */
class SourceFile {
	public final path:String;
	public final text:String;
	internal final bytes:Bytes;
	/** What the file holds outside any block, in source order. */
	internal final items:Array<Item> = [];
	internal final defaults:Array<Block> = [];
	/** The top-level `let` bindings, null until the file has one. */
	internal var bindings:Null<Array<LetBinding>> = null;
	internal var locals(get, never):Array<LetBinding>;
	internal final localReferences:Array<PathUse> = [];
	internal final localBlockReferences:Array<BlockReference> = [];
	internal var localScope:Null<LocalScope> = null;

	internal function new(path:String, text:String) {
		this.path = path;
		this.text = text;
		bytes = Bytes.ofString(text);
	}

	/** The `defaults KIND { ... }` blocks at the top level of the file. */
	public function defaultBlocks():Array<Block> return defaults;

	/** The `let name = expr` bindings at the top level of the file. */
	public function localBindings():Array<LetBinding> return locals;

	/** All `let` bindings visible at the top level of this file (including any inherited from importers). */
	public function resolvedLocals():Map<String, LetBinding> return localScope?.collect() ?? [];

	function get_locals():Array<LetBinding> return bindings ?? [];

	/** The place of a byte offset. A `\r\n` is one line break. */
	public function position(offset:Int):SourcePosition {
		var line = 1;
		var column = 1;
		for (i in 0...offset.min(bytes.length)) {
			final c = bytes.get(i);
			if (c == 13 || c == 10) {
				if (c == 13 || i == 0 || bytes.get(i - 1) != 13) line++;
				column = 1;
			} else if ((c & 192) != 128) column++;
		}
		return new SourcePosition(line, column);
	}

	internal function slice(start:Int, end:Int):String return bytes.getString(start, end - start);

	/** The start of the line `at` is on when only spaces and tabs lie between, otherwise -1. */
	internal function lineStart(at:Int):Int {
		var i = at;
		while (i > 0 && (bytes.get(i - 1) == 32 || bytes.get(i - 1) == 9)) i--;
		return i == 0 || bytes.get(i - 1) == 10 || bytes.get(i - 1) == 13 ? i : -1;
	}
}
