package std.document;

import std.bytes.Bytes;
import std.document.Parser.ParseFailure;
import std.text.StringBuilder;

internal typedef Patch = {
	final start:Int;
	final end:Int;
	final text:String;
}

/** A parsed source snapshot. Keep the old snapshot to undo a successful edit. */
class Document {
	public final source:String;
	public final roots:Array<Block>;
	final ids:Map<String, Block>;
	final fields:Map<Int, Field>;
	internal function new(source:String, roots:Array<Block>, ids:Map<String, Block>, fields:Map<Int, Field>) {
		this.source = source;
		this.roots = roots;
		this.ids = ids;
		this.fields = fields;
	}
	public static function parse(source:String):Result<Document, Problem> {
		try {
			return Ok(new Parser(source).document());
		} catch (failure:ParseFailure) {
			return Err(failure.problem);
		}
	}
	public function byId(id:String):Null<Block> return ids.get(id);

	/** Normalize indentation of blocks and fields without rewriting expressions or comments. */
	public function format():Result<Document, Problem> {
		final bytes = Bytes.ofString(source);
		final patches:Array<Patch> = [];
		for (root in roots) indent(bytes, patches, root, "");
		return splice(patches);
	}

	static function indent(bytes:Bytes, patches:Array<Patch>, node:Block, prefix:String):Void {
		align(bytes, patches, node.start, prefix);
		final nested = prefix + "  ";
		for (field in node.fields) align(bytes, patches, field.keyStart, nested);
		for (child in node.children) indent(bytes, patches, child, nested);
		align(bytes, patches, node.end - 1, prefix);
	}

	static function align(bytes:Bytes, patches:Array<Patch>, at:Int, prefix:String):Void {
		var start = at;
		while (start > 0 && (bytes.get(start - 1) == 32 || bytes.get(start - 1) == 9)) start--;
		if (start > 0 && bytes.get(start - 1) != 10 && bytes.get(start - 1) != 13) return;
		if (bytes.getString(start, at - start) != prefix)
			patches.push({start: start, end: at, text: prefix});
	}

	/** Apply coordinated block edits. The path callback is the same one used for evaluation. */
	public function restructure(changes:Array<StructureEdit>, path:Block->String,
			?implicit:Block->Array<String>):Result<Document, Problem> {
		if (changes.length == 0) return Ok(this);
		return new StructureTransaction(this).apply(changes, path, implicit);
	}

	/** Replace fields atomically. Handles from another parse are stale. */
	public function edit(changes:Array<{field:Field, text:String}>):Result<Document, Problem> {
		if (changes.length == 0) return Ok(this);
		final patches:Array<Patch> = [];
		for (change in changes) {
			final field = change.field;
			if (fields.get(field.start) != field) return Err(new Problem(field.start, "Stale field"));
			try {
				new Parser(change.text).replacement();
			} catch (failure:ParseFailure) {
				return Err(failure.problem);
			}
			patches.push({start: field.start, end: field.end, text: change.text});
		}
		return splice(patches);
	}

	internal function splice(patches:Array<Patch>):Result<Document, Problem> {
		if (patches.length == 0) return Ok(this);
		final input = Bytes.ofString(source);
		final output = new StringBuilder();
		patches.sort((a, b) -> a.start - b.start);
		var cursor = 0;
		for (patch in patches) {
			if (patch.start < cursor) return Err(new Problem(patch.start, "Overlapping edits"));
			output.append(input.getString(cursor, patch.start - cursor));
			output.append(patch.text);
			cursor = patch.end;
		}
		output.append(input.getString(cursor, input.length - cursor));
		return parse(output.toString());
	}
}
