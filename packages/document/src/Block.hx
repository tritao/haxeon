package std.document;

internal typedef TokenSpan = {
	final start:Int;
	final end:Int;
}
internal typedef PathUse = {
	final parts:Array<String>;
	final spans:Array<TokenSpan>;
}

/** A labeled block. Identity is independent of its labels. */
class Block {
	public final start:Int;
	internal var end:Int = 0;
	internal final labelSpans:Array<TokenSpan>;
	internal final references:Array<PathUse> = [];
	public final kind:String;
	public final labels:Array<String>;
	public final id:Null<String>;
	public final children:Array<Block> = [];
	public final fields:Array<Field> = [];
	internal function new(start:Int, kind:String, labels:Array<String>, id:Null<String>, labelSpans:Array<TokenSpan>) {
		this.start = start;
		this.labelSpans = labelSpans;
		this.kind = kind;
		this.labels = labels;
		this.id = id;
	}
	public function field(name:String):Null<Field> return fields.find(f -> f.name == name);
}
