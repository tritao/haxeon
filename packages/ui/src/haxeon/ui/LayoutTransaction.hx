package haxeon.ui;

import NativeKitUI.NkuiLayoutClipFlags;
import haxe.io.Bytes;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
/**
 * Encodes a retained Haxe node tree into the native layout payload: the whole tree, or a patch of what changed since
 * the last commit. A patch costs what changed (ADR 0011): it writes the records of the nodes whose inputs changed and of
 * new subtrees, the child lists that changed, and the nodes that left, found from the changed parents' children as they
 * were submitted.
 */
internal class LayoutTransaction {
	var nodes:Array<LayoutNode> = [];
	var parents:Array<Int> = [];
	var stringBytes:Array<Bytes> = [];
	/** Identifies the current encode; a node stamped with it has already been appended, so it is duplicated or cyclic. */
	static var encodeCounter:Int = 0;
	var encodeStamp:Int = 0;
	var nodeCount:Int = 0;
	static final EmptyText:Bytes = Bytes.alloc(0);
	final removedIds:Array<Int> = [];
	/** The parents whose child lists the payload carries. */
	final changedParents:Array<LayoutNode> = [];
	var treeCount:Int = 0;
	var patch:Bool = false;
	var rootChanged:Bool = false;
	var captureContentVersions:Bool = true;
	var changes:Null<LayoutChanges>;
	/** The solver whose output `encodeInto` is encoding, and whose tree it reads nodes from. */
	var solver:Null<haxeon.ui.layout.LayoutSolver> = null;

	/** The submitted tree, as the last commit left it: each node's children by ID, and the nodes with content. */
	final submittedChildren:Map<Int, Array<Int>> = new Map();
	final submittedContent:Map<Int, Bool> = new Map();
	var submittedRoot:Int = 0;
	var submittedCount:Int = 0;
	/** What the last encode changes in it: everything, or the nodes whose child lists it now has. */
	var encodedFull:Bool = false;
	var encodedRoot:Int = 0;
	final encodedChildren:Array<LayoutNode> = [];
	/** This encode's IDs: those in the tree (full), or met under a changed parent, added, or removed (patch). */
	final treeIndex:IntIndex = new IntIndex();
	final addedIds:IntIndex = new IntIndex();
	final removedSet:IntIndex = new IntIndex();
	final recordedIds:IntIndex = new IntIndex();
	final parentIds:IntIndex = new IntIndex();
	var addedCount:Int = 0;
	final intrinsicNodes:Array<LayoutNode> = [];

	public function updatedCount():Int return nodeCount;
	public function removedCount():Int return removedIds.length;
	public function parentCount():Int return changedParents.length;

	/** Acknowledge only a successful native submit; encoding or a failed submit does not advance the base. */
	public function commit():Void {
		if (encodedFull) {
			submittedChildren.clear();
			submittedContent.clear();
		}
		for (id in removedIds) {
			submittedChildren.remove(id);
			submittedContent.remove(id);
		}
		for (node in encodedChildren) {
			var children = submittedChildren.get(node.id);
			if (children == null) {
				children = [];
				submittedChildren.set(node.id, children);
			}
			children.resize(0);
			for (child in node.children) children.push(child.id);
		}
		for (index in 0...nodeCount) {
			var node = nodes[index];
			if (node.intrinsicContent != null) submittedContent.set(node.id, true);
			else submittedContent.remove(node.id);
		}
		submittedRoot = encodedRoot;
		submittedCount = treeCount;
	}

	var output:Null<Bytes>;
	var outputLength:Int = 0;

	public function new() {}

	/** The nodes of the last encoded tree that carry intrinsic content. */
	public function nodesWithIntrinsicContent():Array<LayoutNode>
		return intrinsicNodes;

	public static function encode(root:LayoutNode):Bytes
		return new LayoutTransaction().encodeInto(root);

	/**
	 * Encodes `root`'s tree into reusable storage and returns the backing bytes: as a patch of the nodes in `changes`
	 * since the last commit, given `layout` (the solver that laid the tree out, which also finds its nodes by ID), or
	 * whole when either is missing or nothing was committed. Positions come from `layout` (zero without one).
	 */
	public function encodeInto(root:LayoutNode, ?changes:LayoutChanges, captureContentVersions:Bool = true,
			?layout:haxeon.ui.layout.LayoutSolver):Bytes {
		if (root == null)
			throw "Layout transaction requires a root node";

		nodeCount = 0;
		treeCount = 0;
		treeIndex.clear();
		removedIds.resize(0);
		changedParents.resize(0);
		encodedChildren.resize(0);
		intrinsicNodes.resize(0);
		this.changes = changes;
		this.captureContentVersions = captureContentVersions;
		patch = changes != null && layout != null && submittedRoot != 0;
		rootChanged = patch && submittedRoot != root.id;
		encodeStamp = ++encodeCounter;
		encodedRoot = root.id;
		encodedFull = !patch;
		solver = layout;
		if (patch && changes != null && layout != null) encodePatch(root, changes, layout);
		else appendNode(root, -1);
		solver = null;
		nodes.resize(nodeCount);
		parents.resize(nodeCount);
		var childWords = rootChanged ? 3 : 0;
		for (parent in changedParents) childWords += 2 + parent.children.length;

		var stringByteCount = 0;
		for (index in 0...nodeCount)
			stringByteCount += this.stringBytes[index].length;
		var headerBytes:Int = patch ? NativeKitUIConstants.NKUI_LAYOUT_PATCH_HEADER_BYTES
			: NativeKitUIConstants.NKUI_LAYOUT_TRANSACTION_HEADER_BYTES;
		var recordBytes:Int = NativeKitUIConstants.NKUI_LAYOUT_NODE_RECORD_BYTES;
		var stringOffset = headerBytes + nodeCount * recordBytes + (patch ? (removedIds.length + childWords) * 4 : 0);
		ensureOutput(stringOffset + stringByteCount);
		var output = this.output;
		if (output == null)
			throw "Layout transaction storage was not allocated";
		outputLength = stringOffset + stringByteCount;
		output.setInt32(0, patch
			? NativeKitUIConstants.NKUI_LAYOUT_PATCH_VERSION : NativeKitUIConstants.NKUI_LAYOUT_TRANSACTION_VERSION);
		output.setInt32(4, nodeCount);
		output.setInt32(8, recordBytes);
		output.setInt32(12, stringOffset);
		if (patch) {
			output.setInt32(16, removedIds.length);
			output.setInt32(20, childWords);
			output.setInt32(24, treeCount);
			output.setInt32(28, 0);
			var cursor = headerBytes + nodeCount * recordBytes;
			for (id in removedIds) {
				output.setInt32(cursor, id);
				cursor += 4;
			}
			if (rootChanged) {
				output.setInt32(cursor, 0);
				output.setInt32(cursor + 4, 1);
				output.setInt32(cursor + 8, root.id);
				cursor += 12;
			}
			for (parent in changedParents) {
				output.setInt32(cursor, parent.id);
				output.setInt32(cursor + 4, parent.children.length);
				cursor += 8;
				for (child in parent.children) {
					output.setInt32(cursor, child.id);
					cursor += 4;
				}
			}
		}

		var textOffset = stringOffset;
		for (index in 0...nodeCount) {
			var node = nodes[index];
			var style = node.style;
			var nodeTextStyle = node.peekTextStyle(), nodeParagraphStyle = node.peekParagraphStyle();
			var record = headerBytes + index * recordBytes;
			var measureVersion = node.measureVersion;
			var lineHeight:Float = nodeParagraphStyle.lineHeight == null ? 0.0 : nodeParagraphStyle.lineHeight;
			if (node.id <= 0 || node.id == 0x80000000)
				throw "Layout node ID is out of range";
			if (measureVersion < 0 || node.contentRevision < 0 || node.geometryRevision < 0
				|| node.compositeRevision < 0)
				throw "Layout revisions must be non-negative";
			if (!finitePositive(nodeTextStyle.fontSize) || !finite(nodeTextStyle.letterSpacing) || !finite(lineHeight)
				|| lineHeight < 0.0)
				throw "Layout text style values are invalid";
			if (!finite(style.transformOriginX) || style.transformOriginX < 0.0 || style.transformOriginX > 1.0
				|| !finite(style.transformOriginY) || style.transformOriginY < 0.0 || style.transformOriginY > 1.0)
				throw "Layout transform origin must be normalized";
			if (!validAxis(style.width) || !validAxis(style.height) || !finite(style.aspectRatio)
				|| style.aspectRatio < 0.0)
				throw "Layout sizing values are invalid: node=" + node.id + ", width=" + axisDescription(style.width)
					+ ", height=" + axisDescription(style.height) + ", aspect=" + style.aspectRatio;
			var determinant = style.transform.a * style.transform.d - style.transform.b * style.transform.c;
			var positioning = style.positioning;
			if (!validSpacing(style.padding.left) || !validSpacing(style.padding.right)
				|| !validSpacing(style.padding.top) || !validSpacing(style.padding.bottom)
				|| !validSpacing(style.childGap) || !validSpacing(style.rowGap) || !validSpacing(style.columnGap)
				|| !finite(style.positionX) || !finite(style.positionY) || style.zIndex < -32768
				|| style.zIndex > 32767)
				throw "Layout alignment or positioning is invalid";
			if (node.anchor != null && positioning != LayoutPositioning.Absolute)
				throw "A layout anchor requires absolute positioning";
			writeInt(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_ID_OFFSET, node.id);
			writeInt(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_PARENT_OFFSET, parents[index]);
			writeInt(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_VISUAL_KIND_OFFSET,
				node.visualKind.rawValue);
			var hidden = layout != null && layout.writePlacement(node.id, output, record);
			writeColor(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_BACKGROUND_OFFSET, style.background);
			writeFloat(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_RADIUS_TOP_LEFT_OFFSET,
				style.radiusTopLeft);
			writeFloat(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_RADIUS_TOP_RIGHT_OFFSET,
				style.radiusTopRight);
			writeFloat(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_RADIUS_BOTTOM_LEFT_OFFSET,
				style.radiusBottomLeft);
			writeFloat(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_RADIUS_BOTTOM_RIGHT_OFFSET,
				style.radiusBottomRight);
			var clip = (style.clipHorizontal ? NkuiLayoutClipFlags.Horizontal : NkuiLayoutClipFlags.empty())
				| (style.clipVertical ? NkuiLayoutClipFlags.Vertical : NkuiLayoutClipFlags.empty());
			writeInt(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_CLIP_FLAGS_OFFSET, clip.rawValue);
			writeInt(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_TEXT_OFFSET_OFFSET, textOffset);
			writeInt(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_TEXT_LENGTH_OFFSET,
				this.stringBytes[index].length);
			writeColor(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_TEXT_COLOR_OFFSET, node.textColor);
			writeInt(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_FONT_FAMILY_OFFSET,
				nodeTextStyle.font.rawValue);
			writeFloat(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_FONT_SIZE_OFFSET, nodeTextStyle.fontSize);
			writeFloat(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_LETTER_SPACING_OFFSET,
				nodeTextStyle.letterSpacing);
			writeFloat(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_LINE_HEIGHT_OFFSET, lineHeight);
			writeInt(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_TEXT_WRAP_OFFSET,
				nodeParagraphStyle.wrap.rawValue);
			writeInt(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_TEXT_ALIGNMENT_OFFSET,
				nodeParagraphStyle.alignment.rawValue);
			writeInt(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_TEXT_DIRECTION_OFFSET,
				nodeParagraphStyle.direction.rawValue);
			if (nodeParagraphStyle.tabWidth < 0) throw "Tab width cannot be negative";
			writeInt(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_TAB_WIDTH_OFFSET,
				nodeParagraphStyle.tabWidth);
			var transform = style.transform;
			if (!finite(transform.a) || !finite(transform.b) || !finite(transform.c) || !finite(transform.d)
				|| !finite(transform.tx) || !finite(transform.ty)
				|| (determinant > -0.000001 && determinant < 0.000001))
				throw "Layout transform must be finite and invertible";
			writeFloat(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_TRANSFORM_A_OFFSET, transform.a);
			writeFloat(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_TRANSFORM_B_OFFSET, transform.b);
			writeFloat(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_TRANSFORM_C_OFFSET, transform.c);
			writeFloat(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_TRANSFORM_D_OFFSET, transform.d);
			writeFloat(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_TRANSFORM_TX_OFFSET, transform.tx);
			writeFloat(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_TRANSFORM_TY_OFFSET, transform.ty);
			if (style.overlay && positioning != LayoutPositioning.Absolute)
				throw "Layout overlays require absolute positioning";
			var nodeFlags = style.visible ? 1 : 0;
			if (style.overlay) nodeFlags |= 1 << 3;
			if (hidden) nodeFlags |= 1 << 4;
			if (positioning == LayoutPositioning.Absolute) {
				nodeFlags |= 1 << 1;
				if (style.clipToParent) nodeFlags |= 1 << 2;
			}
			writeInt(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_FLAGS_OFFSET, nodeFlags);
			writeFloat(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_TRANSFORM_ORIGIN_X_OFFSET,
				style.transformOriginX);
			writeFloat(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_TRANSFORM_ORIGIN_Y_OFFSET,
				style.transformOriginY);
			writeInt(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_CONTENT_REVISION_OFFSET,
				node.contentRevision);
			writeInt(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_GEOMETRY_REVISION_OFFSET,
				node.geometryRevision);
			writeInt(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_COMPOSITE_REVISION_OFFSET,
				node.compositeRevision);
			writeInt(output, record, NativeKitUIConstants.NKUI_LAYOUT_NODE_Z_INDEX_OFFSET, style.zIndex);
			if (textOffset < 0 || textOffset + this.stringBytes[index].length > output.length)
				throw 'Layout string table write is out of range: ${textOffset} + ${this.stringBytes[index].length} > ${output.length}';
			for (byteIndex in 0...this.stringBytes[index].length)
				output.set(textOffset + byteIndex, this.stringBytes[index].get(byteIndex));
			textOffset += this.stringBytes[index].length;
		}
		return output;
	}

	public function byteLength():Int
		return outputLength;

	function ensureOutput(required:Int):Void {
		if (required < 0)
			throw "Layout transaction size overflow";
		if (output != null && output.length >= required)
			return;
		var capacity = output == null || output.length == 0 ? required : output.length * 2;
		if (capacity < required)
			capacity = required;
		output = Bytes.alloc(capacity);
	}

	/** Appends `node`'s whole subtree, in tree order, as a full transaction carries it. */
	function appendNode(node:LayoutNode, parent:Int):Void {
		if (node == null)
			throw "Layout tree contains a duplicate or cyclic node";
		if (node.encodeStamp == encodeStamp)
			throw "Layout tree contains a duplicate or cyclic node";
		if (treeIndex.get(node.id) >= 0) throw "Layout node IDs must be unique";
		node.encodeStamp = encodeStamp;
		var position = treeCount++;
		treeIndex.set(node.id, position);
		captureContent(node);
		appendRecord(node, parent);
		encodedChildren.push(node);
		for (child in node.children) appendNode(child, position);
	}

	/**
	 * Collects a patch: new subtrees under the parents whose children changed (and a new root), with those parents'
	 * child lists; the records of the nodes whose inputs or content changed; and the nodes the changed parents no
	 * longer hold, with their subtrees, unless met again under another.
	 */
	function encodePatch(root:LayoutNode, changes:LayoutChanges, layout:haxeon.ui.layout.LayoutSolver):Void {
		addedIds.clear();
		removedSet.clear();
		recordedIds.clear();
		parentIds.clear();
		addedCount = 0;
		if (rootChanged) admit(root);
		var changedFrom = encodedChildren.length;
		for (id in changes.childIds) {
			// A new node's children came with it.
			if (!submittedChildren.exists(id) || addedIds.get(id) >= 0) continue;
			var parent = layout.laidOutNode(id);
			if (parent == null || parentIds.get(id) >= 0) continue;
			parentIds.set(id, 0);
			changedParents.push(parent);
			encodedChildren.push(parent);
			for (child in parent.children) admit(child);
		}
		var changedTo = encodedChildren.length;
		for (id in changes.inputIds) {
			var node = layout.laidOutNode(id);
			if (node == null || addedIds.get(id) >= 0) continue;
			appendChanged(node);
			// A node that took up content since it was submitted joins the content nodes.
			if (node.intrinsicContent != null && !submittedContent.exists(id)) intrinsicNodes.push(node);
		}
		for (id => _ in submittedContent) {
			var node = layout.laidOutNode(id);
			if (node == null) continue;
			if (captureContent(node) && addedIds.get(id) < 0) appendChanged(node);
			if (node.intrinsicContent != null) intrinsicNodes.push(node);
		}
		for (index in changedFrom...changedTo) {
			var parent = encodedChildren[index];
			if (addedIds.get(parent.id) >= 0) continue;
			var before = submittedChildren.get(parent.id);
			if (before != null) for (child in before) if (treeIndex.get(child) < 0) remove(child);
		}
		if (rootChanged && treeIndex.get(submittedRoot) < 0) remove(submittedRoot);
		treeCount = submittedCount + addedCount - removedIds.length;
	}

	/** Notes `node` as in the tree under a changed parent, appending its subtree when it is new. */
	function admit(node:LayoutNode):Void {
		treeIndex.set(node.id, 0);
		if (submittedChildren.exists(node.id) || addedIds.get(node.id) >= 0) return;
		addedIds.set(node.id, 0);
		addedCount++;
		captureContent(node);
		appendChanged(node);
		encodedChildren.push(node);
		if (node.intrinsicContent != null) intrinsicNodes.push(node);
		if (node.children.length > 0) changedParents.push(node);
		for (child in node.children) admit(child);
	}

	function remove(id:Int):Void {
		if (treeIndex.get(id) >= 0 || removedSet.get(id) >= 0) return;
		removedSet.set(id, 0);
		removedIds.push(id);
		var children = submittedChildren.get(id);
		if (children != null) for (child in children) remove(child);
	}

	/** Takes up a content version that moved since the node was compared; returns whether it did. */
	function captureContent(node:LayoutNode):Bool {
		var content = node.intrinsicContent;
		if (content == null) return false;
		if (!patch) intrinsicNodes.push(node);
		if (!captureContentVersions) return false;
		var version = content.getVersion();
		if (version == node.measureVersion) return false;
		node.measureVersion = version;
		var changed = changes;
		if (changed != null) changed.markInputs(node.id);
		return true;
	}

	/** Appends a patch record for `node`, once. */
	function appendChanged(node:LayoutNode):Void {
		if (recordedIds.get(node.id) >= 0) return;
		recordedIds.set(node.id, 0);
		appendRecord(node, -1);
	}

	function appendRecord(node:LayoutNode, parent:Int):Void {
		var layout = solver;
		var shown = layout == null ? null : layout.shownText(node.id);
		var value = shown != null ? shown : node.text == null ? "" : node.text;
		var text = value.length == 0 ? EmptyText : Bytes.ofString(value);
		var index = nodeCount++;
		if (index == nodes.length) {
			nodes.push(node);
			parents.push(parent);
		} else {
			nodes[index] = node;
			parents[index] = parent;
		}
		if (index == stringBytes.length) stringBytes.push(text);
		else stringBytes[index] = text;
	}

	static function finite(value:Float):Bool {
		return value == value && value - value == 0.0;
	}

	static function validSpacing(value:Float):Bool {
		return finite(value) && value >= 0.0;
	}

	static function finitePositive(value:Float):Bool
		return finite(value) && value > 0.0;

	static function axisDescription(axis:LayoutAxis):String {
		return "[" + Std.string(axis.sizing) + "," + axis.value + "," + axis.min + "," + axis.max + ","
			+ axis.growWeight
			+ "]";
	}

	static function validAxis(axis:LayoutAxis):Bool {
		if (!finite(axis.value) || axis.value < 0.0 || !finite(axis.min) || axis.min < 0.0 || !finite(axis.max)
			|| axis.max < 0.0 || !finite(axis.growWeight) || axis.growWeight <= 0.0)
			return false;
		if (axis.sizing == LayoutSizing.Percent)
			return axis.value <= 1.0 && axis.min == 0.0 && axis.max == 0.0 && axis.growWeight == 1.0;
		if (axis.sizing == LayoutSizing.Fixed)
			return axis.min == 0.0 && axis.max == 0.0 && axis.growWeight == 1.0;
		if (axis.sizing != LayoutSizing.Grow && axis.growWeight != 1.0)
			return false;
		return axis.max == 0.0 || axis.max >= axis.min;
	}

	static function writeColor(output:Bytes, record:Int, offset:Int, color:Color):Void {
		writeFloat(output, record, offset, color.red);
		writeFloat(output, record, offset + 4, color.green);
		writeFloat(output, record, offset + 8, color.blue);
		writeFloat(output, record, offset + 12, color.alpha);
	}

	static function writeInt(output:Bytes, record:Int, offset:Int, value:Int):Void {
		if (record + offset < 0 || record + offset + 4 > output.length)
			throw 'Layout integer write is out of range: ${record + offset} > ${output.length}';
		else
			output.setInt32(record + offset, value);
	}

	static function writeFloat(output:Bytes, record:Int, offset:Int, value:Float):Void {
		if (record + offset < 0 || record + offset + 4 > output.length)
			throw 'Layout float write is out of range: ${record + offset} > ${output.length}';
		else
			output.setFloat(record + offset, value);
	}
}
