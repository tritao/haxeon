package std.schema;

import std.bytes.Bytes;
import std.document.Block;
import std.document.Document;
import std.document.ImportResolver;
import std.document.SourceFile;
import std.schema.HxonAssist.HxonCodeBlock;

/** Where a block is written: in the main file of a document or in one it imports. */
struct HxonSourceLocation implements Equatable {
	/** The block's ID, without `#`. */
	public final blockId:String;
	public final kind:String;
	/** Its first label, or `""`. */
	public final label:String;
	/** The path of the file it is in, `""` when the main file has none. */
	public final file:String;
	/** Whether that is an imported file. */
	public final imported:Bool;
	/** The 1-based line and column its header starts at. */
	public final line:Int;
	public final column:Int;
	/** The 1-based line and column past its closing brace. */
	public final endLine:Int;
	public final endColumn:Int;
	/** The UTF-8 bytes of the file from its header to past its closing brace. */
	public final startByte:Int;
	public final endByte:Int;

	/** The last segment of `file`. */
	public function fileName():String return HxonSourceLinks.fileName(file);

	/** Its ID and place, such as `#a1 (house.hxon:4:3)`. */
	public function describe():String {
		final name = fileName();
		return '#$blockId (${name == "" ? "" : name + ":"}$line:$column)';
	}
}

/**
 * Finds the source of a block from its `#id`, and the block a source line belongs to. The functions on a `Document` use its
 * own blocks; those on text go through `HxonAssist.blocks`, so they also answer for a draft that does not parse.
 */
class HxonSourceLinks {
	/** An ID as written or typed, without the spaces around it and its `#`. */
	public static function normalizeId(rawId:String):String return rawId.trim().removePrefix("#");

	/** The last segment of `path`, whichever slashes it uses. */
	public static function fileName(path:String):String {
		final normalized = path.replace("\\", "/");
		return normalized.splitOnceLast("/")?.after ?? normalized;
	}

	/**
	 * Where `block` of `document` is. `fallbackPath` is the path of a main file parsed without one, and `fallbackId` the ID
	 * given for a block without one.
	 */
	public static function locationOfBlock(document:Document, block:Block, ?fallbackPath:String,
			fallbackId:String = ""):HxonSourceLocation {
		final range = block.range();
		final from = range.from();
		final to = range.to();
		final imported = document.files.length > 0 && block.file != document.files[0];
		final path = block.file.path;
		return new HxonSourceLocation(block.id ?? fallbackId, block.kind, firstLabel(block.labels),
			path == "" && !imported ? fallbackPath ?? "" : path, imported, from.line, from.column, to.line, to.column,
			range.start, range.end);
	}

	/** Where the block `id` of `document` is, in its main file or an imported one, or null when it has none. */
	public static function sourceLocation(document:Document, id:String,
			?fallbackPath:String):Null<HxonSourceLocation> {
		final clean = normalizeId(id);
		final block = clean == "" ? null : document.byId(clean);
		return block == null ? null : locationOfBlock(document, block, fallbackPath, clean);
	}

	/**
	 * Where the block `id` is in the text `source` of the file `filePath`, or null when it has none. `resolveImport` also looks
	 * in the files it imports, as long as `source` parses.
	 */
	public static function sourceLocationInText(source:String, id:String, ?filePath:String,
			?resolveImport:ImportResolver):Null<HxonSourceLocation> {
		final clean = normalizeId(id);
		if (clean == "") return null;
		final mainPath = filePath ?? "";
		final block = HxonAssist.blocks(source, resolveImport, mainPath, resolveImport != null)
			.find(candidate -> candidate.id == clean);
		if (block == null) return null;
		final elsewhere = block.file != "" && block.file != mainPath;
		return new HxonSourceLocation(clean, block.kind, firstLabel(block.labels), elsewhere ? block.file : mainPath,
			resolveImport != null && elsewhere, block.line, block.column, block.endLine, block.endColumn, block.start,
			block.end);
	}

	/**
	 * The ID, without `#`, of the innermost block with one that the 1-based `line` of `document`'s main file is in, or null.
	 */
	public static function blockIdAtLine(document:Document, line:Int):Null<String> {
		if (document.files.length == 0) return null;
		final mainFile = document.files[0];
		final at = firstNonSpaceByteAtLine(mainFile.text, line);
		if (at == null) return null;
		return innermostIdAt(document.roots, mainFile, at);
	}

	static function innermostIdAt(blocks:Array<Block>, mainFile:SourceFile, at:Int):Null<String> {
		for (block in blocks) {
			if (block.file != mainFile) {
				final inside = innermostIdAt(block.children, mainFile, at);
				if (inside != null) return inside;
				continue;
			}
			final range = block.range();
			if (range.start <= at && at < range.end)
				return innermostIdAt(block.children, mainFile, at) ?? (block.id == "" ? null : block.id);
		}
		return null;
	}

	/** `blockIdAtLine` for the text `source`, which need not parse. */
	public static function blockIdAtLineInText(source:String, line:Int):Null<String> {
		var best:Null<HxonCodeBlock> = null;
		for (block in HxonAssist.blocks(source)) {
			if (block.line <= line && line <= block.endLine && block.id != null && block.id != ""
				&& (best == null || block.depth >= best.depth)) {
				best = block;
			}
		}
		return best?.id;
	}

	/** The IDs, without `#`, of the blocks of `document` in source order, those of imported files included unless told not to. */
	public static function allBlockIds(document:Document, includeImported:Bool = true):Array<String> {
		final mainFile = document.files.length > 0 ? document.files[0] : null;
		final seen:Map<String, Bool> = [];
		function walk(blocks:Array<Block>):Void {
			for (block in blocks) {
				final id = block.id;
				if (id != null && id != "" && (includeImported || mainFile == null || block.file == mainFile))
					seen.set(id, true);
				walk(block.children);
			}
		}
		walk(document.roots);
		return seen.keyArray();
	}

	static function firstLabel(labels:Array<String>):String
		return labels.length > 0 ? labels[0] : "";

	/** The byte of the first character of the 1-based `line` that is not a space or tab, or null past the last line. */
	static function firstNonSpaceByteAtLine(text:String, line:Int):Null<Int> {
		if (line < 1) return null;
		final bytes = Bytes.ofString(text);
		var current = 1;
		var at = 0;
		while (current < line) {
			if (at >= bytes.length) return null;
			final code = bytes.get(at++);
			if (code == "\r".code && at < bytes.length && bytes.get(at) == "\n".code) at++;
			if (code == "\r".code || code == "\n".code) current++;
		}
		while (at < bytes.length && (bytes.get(at) == " ".code || bytes.get(at) == "\t".code)) at++;
		return at;
	}
}
