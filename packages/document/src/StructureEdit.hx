package std.document;

/** All handles belong to the same snapshot. Inserted source uses the final reference names. */
enum StructureEdit {
	Insert(parent:Block, source:String);
	/** Append a named subtree, retaining its ID and internal source. */
	Move(block:Block, parent:Block);
	Delete(block:Block);
	Rename(block:Block, labelIndex:Int, label:String);
}
