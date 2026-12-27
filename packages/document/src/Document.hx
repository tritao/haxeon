package std.document;

import std.document.Parser.ParseFailure;
import std.text.StringBuilder;

internal typedef Patch = {
	final file:SourceFile;
	final start:Int;
	final end:Int;
	final text:String;
}

/**
 * A parsed source snapshot. Keep the old snapshot to undo a successful edit.
 *
 * With imports it holds the blocks of several files as one tree. Each block, field and reference names its file, and an edit
 * changes the file its target is written in: save `files`, not only `source`.
 */
class Document {
	/** The text of the main file. */
	public final source:String;
	/** The main file, then those it imports in the order they were found. */
	public final files:Array<SourceFile>;
	public final roots:Array<Block>;
	/** Every `import` directive of the files. */
	public final imports:Array<Import>;
	/** Every `#id` value of the files, for highlighting, navigation and renaming. Block headers are not in it. */
	public final references:Array<BlockReference>;
	final ids:Map<String, Block>;
	final resolve:Null<ImportResolver>;

	internal function new(files:Array<SourceFile>, roots:Array<Block>, ids:Map<String, Block>, imports:Array<Import>,
			references:Array<BlockReference>, resolve:Null<ImportResolver>) {
		this.files = files;
		source = files[0].text;
		this.roots = roots;
		this.ids = ids;
		this.imports = imports;
		this.references = references;
		this.resolve = resolve;
	}

	/**
	 * Parse one file. Its `import` directives are listed in `imports` but bring nothing in, so a document of only imports has no
	 * roots; `parseWithImports` reads them.
	 */
	public static function parse(source:String):Result<Document, Problem> return load(source, "", null, []);

	/**
	 * Parse a document and the files it imports, as one tree. `resolve` supplies each file's text and may be called again by later
	 * edits that add an import. `path` is the document's own, from which the paths of imports continue.
	 */
	public static function parseWithImports(source:String, resolve:ImportResolver,
			path:String = ""):Result<Document, Problem>
		return load(source, path, resolve, []);

	static function load(source:String, path:String, resolve:Null<ImportResolver>,
			known:Map<String, String>):Result<Document, Problem> {
		try {
			return Ok(new Loader(resolve, known).load(path, source));
		} catch (failure:ParseFailure) {
			return Err(failure.problem);
		}
	}

	public function byId(id:String):Null<Block> return ids.get(id);

	/** The `#id` values naming a block. Quoted IDs are not among them. */
	public function referencesTo(id:String):Array<BlockReference> return references.filter(r -> r.id == id);

	/** The `#id` value covering a byte offset of a file. `byId` with its ID leads to the definition. */
	public function referenceAt(file:SourceFile, offset:Int):Null<BlockReference>
		return references.find(r -> r.file == file && r.start <= offset && offset < r.end);

	/** An import this document lists without its content, because it was parsed with `parse`. */
	public function unresolvedImport():Null<Import>
		return resolve == null && imports.length > 0 ? imports[0] : null;

	/** The same document with a new main text, its imported files as they are in this snapshot. */
	public function withSource(text:String):Result<Document, Problem> return withTexts([files[0] => text]);

	/** Whether both snapshots hold the same files with the same text. */
	public function sameText(other:Document):Bool {
		if (files.length != other.files.length) return false;
		for (i in 0...files.length) {
			if (files[i].path != other.files[i].path || files[i].text != other.files[i].text) return false;
		}
		return true;
	}

	internal function withTexts(texts:Map<SourceFile, String>):Result<Document, Problem> {
		final known:Map<String, String> = [];
		for (i in 1...files.length) known.set(files[i].path, texts.get(files[i]) ?? files[i].text);
		return load(texts.get(files[0]) ?? source, files[0].path, resolve, known);
	}

	/** Whether the block is of this snapshot, not an earlier or later one. */
	internal function owns(block:Block):Bool return files.contains(block.file);

	/** Exchange two sibling subtrees. Contiguous leading and trailing // comments travel with them. */
	public function swapSiblings(first:Block, second:Block):Result<Document, Problem> {
		return reorderSiblings(first.start < second.start ? [second, first] : [first, second]);
	}

	/** Fill the selected siblings' source slots in the given order, leaving other nodes in place. */
	public function reorderSiblings(order:Array<Block>):Result<Document, Problem> {
		if (order.length < 2) return Ok(this);
		final first = order[0];
		function siblings(nodes:Array<Block>):Bool {
			if (nodes.contains(first)) {
				final members = nodes.filter(node -> node.file == first.file);
				return order.all(node -> members.remove(node));
			}
			for (node in nodes) {
				if (siblings(node.children)) return true;
			}
			return false;
		}
		if (!siblings(roots)) {
			return Err(new Problem(first.start,
				"Expected distinct current siblings of one file", file: first.file));
		}
		final file = first.file;
		final bytes = file.bytes;
		function span(node:Block) {
			var start = node.start;
			while (start > 0) {
				var i = start;
				while (i > 0 && (bytes.get(i - 1) == 32 || bytes.get(i - 1) == 9)) i--;
				if (i == 0 || bytes.get(i - 1) != 10) break;
				i--;
				while (i > 0 && bytes.get(i - 1) != 10) i--;
				while (bytes.get(i) == 32 || bytes.get(i) == 9) i++;
				if (bytes.get(i) != 47 || bytes.get(i + 1) != 47) break;
				start = i;
			}
			var end = node.end;
			var i = end;
			while (i < bytes.length && (bytes.get(i) == 32 || bytes.get(i) == 9)) i++;
			final sameLine = i < bytes.length && bytes.get(i) != 10 && bytes.get(i) != 13;
			if (i + 1 < bytes.length && bytes.get(i) == 47 && bytes.get(i + 1) == 47) {
				while (i < bytes.length && bytes.get(i) != 10 && bytes.get(i) != 13) i++;
				end = i;
			}
			return {
				start: start,
				end: end,
				text: bytes.getString(start, end - start),
				comment: end != node.end,
				sameLine: sameLine && end == node.end
			};
		}
		final inputs = [for (node in order) span(node)];
		final slots = inputs.copy();
		slots.sort((a, b) -> std.Comparison.compare(a.start, b.start));
		final changes:Array<Patch> = [];
		for (i in 0...slots.length) {
			final slot = slots[i];
			if (inputs[i].comment && slot.sameLine)
				return Err(new Problem(slot.start, "A line comment would hide adjacent source", file:));
			changes.push({
				file: file,
				start: slot.start,
				end: slot.end,
				text: inputs[i].text
			});
		}
		return splice(changes);
	}

	/**
	 * Rewrite every file in the canonical layout: a block of up to three short fields and no comment on one line, any other with one
	 * item a line, two spaces deeper. Comments, the spelling of expressions and single blank lines stay. Formatting again changes
	 * nothing.
	 */
	public function format():Result<Document, Problem> {
		final texts:Map<SourceFile, String> = [];
		var changed = false;
		for (file in files) {
			final text = Formatter.format(file);
			texts.set(file, text);
			if (text != file.text) changed = true;
		}
		return changed ? withTexts(texts) : Ok(this);
	}

	/** Apply coordinated block edits. The path callback is the same one used for evaluation. */
	public function restructure(changes:Array<StructureEdit>, path:(Block) -> String,
			?implicit:(Block) -> Array<String>):Result<Document, Problem> {
		if (changes.length == 0) return Ok(this);
		return new StructureTransaction(this).apply(changes, path, implicit);
	}

	/** Set a field on a current block, optionally replacing a different key.
	    Keep the original spacing and comments between the key and its value. */
	public function setField(block:Block, name:String, text:String, ?replace:String):Result<Document, Problem> {
		if (!owns(block)) {
			return Err(new Problem(block.start, "Stale block: expected one of this snapshot",
				file: block.file));
		}
		if (!Parser.identifier(name)) {
			return Err(new Problem(block.start, 'Invalid field name "$name"',
				file: block.file));
		}
		final field = block.field(replace ?? name);
		if (replace != null
			&& field == null) {
			return Err(new Problem(block.start, "Missing field to replace", file: block.file));
		}
		if (replace != null && replace != name && block.field(name) != null)
			return Err(new Problem(block.start, 'Field "$name" already exists', file: block.file));
		_ = try replacement(text);
		final file = block.file;
		if (field != null) {
			final changes:Array<Patch> = [{
				file: file,
				start: field.start,
				end: field.end,
				text: text
			}];
			if (field.name != name) {
				changes.push({
					file: file,
					start: field.keyStart,
					end: field.keyStart + field.name.byteLength(),
					text: name
				});
			}
			return splice(changes);
		}
		final bytes = file.bytes;
		final close = block.end - 1;
		final start = file.lineStart(close);
		final assignment = name + " = " + text;
		if (start > 0) {
			final indent = file.slice(start, close);
			final newline = start >= 2 && bytes.get(start - 2) == 13 ? "\r\n" : "\n";
			return splice([{
				file: file,
				start: start,
				end: start,
				text: indent + "  " + assignment + newline
			}]);
		}
		// On one line: a space before, unless the last item left one, and one after.
		final spaced = bytes.get(close - 1) == 32;
		return splice([{
			file: file,
			start: close,
			end: close,
			text: (spaced ? "" : " ") + assignment + " "
		}]);

	}

	/** Remove one assignment while retaining surrounding comments and whitespace. */
	public function removeField(field:Field):Result<Document, Problem> {
		_ = try current(field);
		return splice([{
			file: field.file,
			start: field.keyStart,
			end: field.end,
			text: ""
		}]);
	}

	/** Replace fields atomically. Handles from another parse are stale. */
	public function edit(changes:Array<{field:Field, text:String}>):Result<Document, Problem> {
		if (changes.length == 0) return Ok(this);
		final patches:Array<Patch> = [];
		for (change in changes) {
			final field = change.field;
			_ = try current(field);
			_ = try replacement(change.text);
			patches.push({
				file: field.file,
				start: field.start,
				end: field.end,
				text: change.text
			});
		}
		return splice(patches);
	}

	function current(field:Field):Result<Void, Problem>
		return files.contains(field.file) ? Ok() : Err(new Problem(field.start, "Stale field", file: field.file));

	static function replacement(text:String):Result<Void, Problem> {
		try {
			new Parser(new SourceFile("", text)).replacement();
			return Ok();
		} catch (failure:ParseFailure) {
			return Err(failure.problem);
		}
	}

	/** Apply patches, each to its own file, and parse the result. */
	internal function splice(patches:Array<Patch>):Result<Document, Problem> {
		if (patches.length == 0) return Ok(this);
		patches.sort((a, b) -> std.Comparison.compare(a.start, b.start));
		final texts:Map<SourceFile, String> = [];
		for (file in files) {
			final output = new StringBuilder();
			var cursor = 0;
			for (patch in patches) {
				if (patch.file == file) {
					if (patch.start < cursor) return Err(new Problem(patch.start, "Overlapping edits", file:));
					output.append(file.slice(cursor, patch.start));
					output.append(patch.text);
					cursor = patch.end;
				}
			}
			if (cursor == 0 && !patches.exists(patch -> patch.file == file)) continue;
			output.append(file.slice(cursor, file.bytes.length));
			texts.set(file, output.toString());
		}
		return withTexts(texts);
	}
}
