package std.document;

import std.json.Json;

internal typedef TokenSpan = {
	final start:Int;
	final end:Int;
}
internal typedef PathUse = {
	final parts:Array<String>;
	final spans:Array<TokenSpan>;
}

/** What a file or a block's braces hold, in source order. */
internal enum Item {
	Assign(field:Field);
	Let(binding:LetBinding);
	Nested(block:Block);
	Defaults(block:Block);
	Include(directive:Import);
}

/** A labeled block. Identity is independent of its labels. */
class Block {
	/** The file the block is written in, which edits to it change. */
	public final file:SourceFile;
	public final start:Int;
	public final kind:String;
	public final labels:Array<String>;
	/** The ID after `#`. A block nothing refers to needs none. */
	public final id:Null<String>;
	/** Nested blocks, those of imported files at the place of their `import`. */
	public final children:Array<Block> = [];
	public final fields:Array<Field> = [];
	/** The `let name = expr` bindings directly inside this block. */
	public var locals(get, never):Array<LetBinding>;
	/** The `defaults KIND { ... }` blocks directly inside, each with the kind it applies to as its `kind`. */
	public final defaults:Array<Block> = [];

	internal final labelSpans:Array<TokenSpan>;
	internal final idSpan:Null<TokenSpan>;
	/** The end of the last header token, the `{`, and past the `}`. */
	internal var headerEnd:Int = 0;
	internal var open:Int = 0;
	internal var end:Int = 0;
	/** Whether the header has no comment inside. */
	internal var plain:Bool = true;
	internal final body:Array<Item> = [];
	internal final references:Array<PathUse> = [];
	internal final blockReferences:Array<BlockReference> = [];
	/** `locals`, null until the block has a binding: most have none, and a document is mostly blocks. */
	internal var bindings:Null<Array<LetBinding>> = null;
	internal var scope:Null<DefaultScope> = null;
	internal var localScope:Null<LocalScope> = null;

	internal function new(file:SourceFile, start:Int, kind:String, labels:Array<String>, id:Null<String>,
			labelSpans:Array<TokenSpan>, idSpan:Null<TokenSpan>) {
		this.file = file;
		this.start = start;
		this.labelSpans = labelSpans;
		this.idSpan = idSpan;
		this.kind = kind;
		this.labels = labels;
		this.id = id;
	}

	function get_locals():Array<LetBinding> return bindings ?? [];

	/** The field written in this block. */
	public function field(name:String):Null<Field> return fields.find(f -> f.name == name);

	/** The `let` binding written directly in this block. */
	public function local(name:String):Null<LetBinding> return locals.find(b -> b.name == name);

	/** The innermost `let` binding with `name` in scope for this block (its own, an enclosing block's, or the file's). */
	public function resolvedLocal(name:String):Null<LetBinding> return localScope?.find(name);

	/** All `let` bindings visible inside this block, innermost overriding outer bindings of the same name. */
	public function resolvedLocals():Map<String, LetBinding> return localScope?.collect() ?? [];

	/** The field the nearest `defaults` block around this one gives its kind, whether or not the block has its own. */
	public function inherited(name:String):Null<Field> return inheritedFrom(name)?.field(name);

	/** The `defaults` block `inherited` takes the field from. */
	public function inheritedFrom(name:String):Null<Block> return scope?.find(kind, name);

	/** The whole block, from its kind to its closing brace. */
	public function range():SourceRange return new SourceRange(file, start, end);

	/** The `#id` of the header, `#` included. */
	public function idRange():Null<SourceRange>
		return idSpan == null ? null : new SourceRange(file, idSpan.start, idSpan.end);

	/** The bytes between the braces, where fields and nested blocks go. */
	public function interior():SourceRange return new SourceRange(file, open + 1, end - 1);

	/** How messages name the block: its kind with its first label, or else its ID. */
	internal function title():String {
		if (labels.length > 0) return kind + " " + Json.print(Text(labels[0]));
		return id == null ? kind : '$kind #$id';
	}
}
