package std.schema;

/** Authored identity and labels. Child array positions are never object IDs. */
struct BlockHeader {
	public final kind:String;
	public final labels:Array<String>;
	public final id:Null<String>;
}
