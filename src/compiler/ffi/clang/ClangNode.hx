package compiler.ffi.clang;

import std.json.JsonValue;

/**
 * A node of Clang's AST: its JSON, and what an import finds out about it. A node has one `ClangNode`, made by its parent's
 * `children`, so what one pass records, the later ones read.
 */
class ClangNode {
	public final json:JsonValue;

	/** The file the node is in, which Clang writes only where it changes, or null before a pass has followed it here. */
	public var file:Null<String> = null;

	/** The integer typedef an annotated enum or flags declaration names. */
	public var enumName:Null<String> = null;

	/** Whether the enum is annotated as flags. */
	public var isFlags = false;

	/** The HXI type of the typedef an annotated enum names. */
	public var enumRepresentation:Null<String> = null;

	/** The node whose comment documents this one, when that is not the node itself. */
	public var documentationNode:Null<ClangNode> = null;

	/** Whether this typedef names an annotated enum, which is imported in its place. */
	public var isEnumAlias = false;

	var childNodes:Null<Array<ClangNode>> = null;

	public function new(json:JsonValue)
		this.json = json;

	/** The child nodes (`inner`), empty when the node has none. */
	public function children():Array<ClangNode> {
		var known = childNodes;
		if (known != null)
			return known;
		var inner = ClangAstTools.arrayField(json, "inner"),
			nodes:Array<ClangNode> = inner == null ? [] : [for (child in inner) new ClangNode(child)];
		childNodes = nodes;
		return nodes;
	}

	public inline function field(name:String):Null<JsonValue>
		return ClangAstTools.field(json, name);

	public inline function stringField(name:String):Null<String>
		return ClangAstTools.stringField(json, name);

	public inline function arrayField(name:String):Null<Array<JsonValue>>
		return ClangAstTools.arrayField(json, name);

	public inline function boolField(name:String):Bool
		return ClangAstTools.boolField(json, name);
}
