import haxeon.ui.Color;
import haxeon.ui.FontCollection;
import haxeon.ui.GridItem;
import haxeon.ui.GridItem.GridPlacement;
import haxeon.ui.GridTemplate;
import haxeon.ui.GridTemplate.GridTrack;
import haxeon.ui.Image;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAnchor;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutContent;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutTransaction;
import haxeon.ui.Rect;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.TextStyle;
import haxeon.ui.Transform2D;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.NodeId;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.StateStore;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import std.test.Expect;

import haxeon.ui.TextLayout;
import haxeon.ui.TextLayout.TextPosition;
import std.bytes.Bytes;

class LayoutSessionSmoke {
	static function rejectsTransaction(node:RenderNode):Bool {
		try {
			LayoutTransaction.check(node);
			return false;
		} catch (_:Exception) {
			return true;
		}
	}

	static function immutableGeometryReuse():Void {
		var precise = new ResolvedLayoutItem(1,
			1,
			0.1,
			0.2,
			0.3,
			0.4,
			new Rect(0.1, 0.2, 0.3, 0.4),
			new Rect(0.5, 0.6, 0.7, 0.8),
			new Transform2D(0.1, 0.2, 0.3, 0.4, 0.5, 0.6),
			0.7);
		if (precise.x != 0.1 || precise.width != 0.3 || precise.clipBounds.x != 0.1
			|| precise.contentBounds.height != 0.8
			|| precise.transform.a != 0.1
			|| precise.baseline != 0.7) {
			throw new Exception("Directly constructed geometry lost precision");
		}
	}

	/**
	 * Layout picks the topmost node under a point: floating nodes by z-index, equal ones by tree order; flow children in
	 * tree order whatever their z-index; nothing outside a clip; a node's own and its children's hit flags; transforms.
	 */
	static function hitTesting(fonts:FontCollection):Void {
		var session = LayoutSession.create();
		session.setFonts(fonts);
		var root = RenderNode.box(30000);
		var rootStyle = root.style;
		rootStyle.width = LayoutAxis.fixed(200);
		rootStyle.height = LayoutAxis.fixed(100);
		rootStyle.direction = LayoutDirection.LeftToRight;
		root.style = rootStyle;
		function absolute(id:Int, z:Int):RenderNode {
			var node = RenderNode.box(id);
			var nodeStyle = node.style;
			nodeStyle.positioning = LayoutPositioning.Absolute;
			nodeStyle.width = LayoutAxis.fixed(50);
			nodeStyle.height = LayoutAxis.fixed(50);
			nodeStyle.zIndex = z;
			node.style = nodeStyle;
			return node;
		}
		// Floating siblings over (0, 0): z 5 above z 1; of two at z 7 the later.
		for (node in [absolute(30001, 1), absolute(30002, 5), absolute(30003, 7), absolute(30004, 7)]) root.add(node);
		// Flow children over (100, 0): z-index does not reorder them.
		var flowFirst = RenderNode.box(30005), flowSecond = RenderNode.box(30006);
		var flowFirstStyle = flowFirst.style;
		flowFirstStyle.width = LayoutAxis.fixed(50);
		flowFirstStyle.height = LayoutAxis.fixed(50);
		flowFirstStyle.zIndex = 100;
		flowFirst.style = flowFirstStyle;
		var flowSecondStyle = flowSecond.style;
		flowSecondStyle.width = LayoutAxis.fixed(50);
		flowSecondStyle.height = LayoutAxis.fixed(50);
		flowSecondStyle.zIndex = -100;
		flowSecond.style = flowSecondStyle;
		var flowStack = RenderNode.box(30007);
		var flowStackStyle = flowStack.style;
		flowStackStyle.positioning = LayoutPositioning.Absolute;
		flowStackStyle.positionX = 100;
		flowStackStyle.width = LayoutAxis.fixed(50);
		flowStackStyle.height = LayoutAxis.fixed(50);
		flowStack.style = flowStackStyle;
		flowStack.add(flowFirst);
		flowStack.add(flowSecond);
		// Moved up over the first, which it follows in the flow.
		var flowSecondStyle = flowSecond.style;
		flowSecondStyle.transform = Transform2D.identity().translated(0, -50);
		flowSecond.style = flowSecondStyle;
		root.add(flowStack);
		var frame = new LayoutFrame(200, 100);
		session.submit(root, frame);
		function top(x:Float, y:Float):Int {
			var path = session.hitTest(x, y);
			return path.length == 0 ? 0 : path[path.length - 1];
		}
		if (top(10, 10) != 30004) throw new Exception("Equal z-index floating nodes did not keep tree order");
		if (top(110, 10) != 30006) throw new Exception("A later sibling did not win the hit");
		if (top(190, 90) != 30000) throw new Exception("The root did not take a point nothing else covers");
		// A clip keeps descendants from taking points outside it.
		var flowStackStyle = flowStack.style;
		flowStackStyle.clipHorizontal = true;
		flowStackStyle.clipVertical = true;
		flowStack.style = flowStackStyle;
		var flowSecondStyle = flowSecond.style;
		flowSecondStyle.transform = Transform2D.identity().translated(40, -50);
		flowSecond.style = flowSecondStyle;
		session.submit(root, frame);
		if (top(145, 10) != 30006
			|| top(155, 10) != 30000) {
			throw new Exception("A clipped child took a point outside its clip");
		}
		// Hit flags: a node that takes no hits itself passes them to its children; one whose children take none keeps them.
		root.hitSelf = false;
		session.submit(root, frame);
		if (session.hitTest(190, 90).length != 0) throw new Exception("A node took a hit with its own hits off");
		root.hitSelf = true;
		root.hitChildren = false;
		session.submit(root, frame);
		var path = session.hitTest(10, 10);
		if (path.length != 1
			|| path[0] != 30000) {
			throw new Exception("Children took a hit with their parent's child hits off");
		}
		root.hitChildren = true;
		// A transform moves where a node takes hits.
		var flowStackStyle = flowStack.style;
		flowStackStyle.clipHorizontal = false;
		flowStackStyle.clipVertical = false;
		flowStack.style = flowStackStyle;
		var moved = absolute(30008, 9);
		var movedStyle = moved.style;
		movedStyle.transform = Transform2D.identity().translated(0, 50);
		moved.style = movedStyle;
		root.add(moved);
		session.submit(root, frame);
		if (top(10, 60) != 30008
			|| top(10, 10) != 30004) {
			throw new Exception("A transformed node took hits where it was not");
		}
		session.dispose();
	}

	/** A solve hands back the same item for a node whose geometry did not change, and a new one for one whose did. */
	static function resolvedItemReuse(fonts:FontCollection):Void {
		var session = LayoutSession.create();
		session.setFonts(fonts);
		var root = RenderNode.box(20000);
		var rootStyle = root.style;
		rootStyle.direction = LayoutDirection.LeftToRight;
		rootStyle.width = LayoutAxis.fixed(200);
		rootStyle.height = LayoutAxis.fixed(100);
		root.style = rootStyle;
		var first = RenderNode.box(20001), second = RenderNode.box(20002);
		var firstStyle = first.style;
		firstStyle.width = LayoutAxis.fixed(40);
		firstStyle.height = LayoutAxis.fixed(20);
		first.style = firstStyle;
		second.style = firstStyle;
		root.add(first);
		root.add(second);
		var frame = new LayoutFrame(200, 100);
		inline function item(items:Array<ResolvedLayoutItem>, id:Int):ResolvedLayoutItem {
			var found:Null<ResolvedLayoutItem> = null;
			for (each in items) {
				if (each.id == id) found = each;
			}
			if (found == null) throw new Exception("A solve lost a node");
			return found;
		}
		var before = session.submit(root, frame).copy();
		var again = session.submit(root, frame);
		for (index in 0...before.length) {
			if (again[index] != before[index])
				throw new Exception("Unchanged geometry was not reused");
		}
		var firstStyle = first.style;
		firstStyle.width = LayoutAxis.fixed(60);
		first.style = firstStyle;
		var after = session.submit(root, frame);
		if (item(after, 20001) == item(before, 20001) || item(after, 20001).width != 60
			|| item(before, 20001).width != 40) {
			throw new Exception("Changed geometry mutated a prior item");
		}
		if (item(after, 20002) == item(before, 20002)) throw new Exception("A moved sibling kept its old item");
		session.dispose();
	}

	static function incremental(fonts:FontCollection):Void {
		var session = LayoutSession.create();
		session.setFonts(fonts);
		session.verifyTransactions = true;
		var root = RenderNode.box(10000);
		var rootStyle = root.style;
		rootStyle.width = LayoutAxis.fixed(240);
		rootStyle.height = LayoutAxis.fixed(160);
		root.style = rootStyle;
		for (index in 0...1100) {
			var child = RenderNode.box(10001 + index);
			var childStyle = child.style;
			childStyle.width = LayoutAxis.fixed(20);
			childStyle.height = LayoutAxis.fixed(1);
			child.style = childStyle;
			root.add(child);
		}
		var frame = new LayoutFrame(240, 160);
		var first = session.submit(root, frame, true)[10];
		var next = session.submit(root, frame, true);
		if (next[10] != first) throw new Exception("An empty patch replaced unchanged geometry");
		var childrenStyle = root.children[900].style;
		childrenStyle.width = LayoutAxis.fixed(30);
		root.children[900].style = childrenStyle;
		next = session.submit(root, frame, true);
		if (next[10] != first
			|| next[901].width != 30) {
			throw new Exception("An input patch did not preserve unchanged items");
		}
		var moved = root.children[0];
		root.remove(moved);
		root.add(moved);
		next = session.submit(root, frame, true);
		if (next[next.length - 1].id != moved.nodeId) throw new Exception("Child reordering did not reach native");
		root.remove(root.children[10]);
		var added = RenderNode.textNode(15000, "new text");
		root.add(added);
		next = session.submit(root, frame, true);
		if (next.length != 1101
			|| next[next.length - 1].id != added.nodeId) {
			throw new Exception("Added or removed identity was lost");
		}
		var beforeFull = next[10];
		var full = session.submit(root, frame);
		if (full[10] != beforeFull) throw new Exception("An unchanged full update replaced geometry");
		session.submit(root, frame, true);
		added.text = "日本語🙂 changed";
		session.submit(root, frame, true);
		var oldFirst = root.children[0];
		root.remove(added);
		root.remove(oldFirst);
		root.add(added);
		root.add(oldFirst);
		session.submit(root, frame, true);
		var addedStyle = added.style;
		addedStyle.background = Color.rgba(0.3, 0.4, 0.5, 1);
		added.style = addedStyle;
		session.submit(root, frame, true);
		var wrapper = RenderNode.box(17000);
		wrapper.add(root);
		next = session.submit(wrapper, frame, true);
		if (next[0].id != wrapper.nodeId
			|| next.length != 1102) {
			throw new Exception("Changing the layout root was lost");
		}
		next = session.submit(root, frame, true);
		if (next[0].id != root.nodeId
			|| next.length != 1101) {
			throw new Exception("Removing the old layout root was lost");
		}
		// A change whose mark is lost must fail verification.
		var childrenStyle = root.children[20].style;
		childrenStyle.background = Color.rgba(0.9, 0.1, 0.1, 1);
		root.children[20].style = childrenStyle;
		root.children[20].clearMarks();
		var caught = false;
		try session.submit(root, frame,
			true) catch (error:Exception) caught = ('$error').contains("layoutSession.verifyIncrementalTree");
		if (!caught) throw new Exception("Verification accepted a native input change whose mark was lost");
		session.dispose();
	}

	/**
	 * Random edits through the nodes' own operations, frame after frame, each frame submitted retained under every
	 * verification: the native tree against the full tree, the retained solve against a full one, and the kept hit-test
	 * bounds against rebuilt ones. A missed mark or removal shows as a difference.
	 */
	static function fuzzMarks(fonts:FontCollection, seed:Int, rounds:Int):Void {
		var session = LayoutSession.create();
		session.setFonts(fonts);
		session.verifyTransactions = true;
		session.verifyLayout = true;
		var state = seed;
		function next(bound:Int):Int {
			state = (state * 1103515245 + 12345) & 0x7fffffff;
			return (state >> 8) % bound;
		}
		var nextId = 40000 + seed * 1000;
		function randomStyle(node:RenderNode):Void {
			var style = node.style;
			switch next(11) {
				case 0: style.width = next(2) == 0 ? LayoutAxis.fixed(next(60)) : LayoutAxis.grow();
				case 1: style.height = next(2) == 0 ? LayoutAxis.fixed(next(40)) : LayoutAxis.fit();
				case 2: style.padding = new Insets(next(6), next(6), next(6), next(6));
				case 3:
					style.positioning = next(3) == 0 ? LayoutPositioning.Absolute : LayoutPositioning.Flow;
					style.positionX = next(80);
					style.positionY = next(80);
				case 4: style.zIndex = next(5) - 2;
				case 5:
					style.transform = next(2) == 0 ? Transform2D.identity() : Transform2D.translation(next(20),
						next(20)).scaled(1 + next(2), 1);
				case 6: style.visible = next(5) != 0;
				case 8:
					// Grids of each track kind, filling ones, and back to flow.
					style.grid = switch next(5) {
						case 0: null;
						case 1: GridTemplate.fill(20 + next(40));
						case 2: GridTemplate.of([GridTrack.fit(), GridTrack.fraction(1 + next(2), next(30))],
							[GridTrack.fraction()]);
						case 3: GridTemplate.of([
							GridTrack.fixed(next(50)),
							GridTrack.fit(next(20), next(2) * 60),
							GridTrack.fraction()
						]);
						default: GridTemplate.of([GridTrack.fraction(), GridTrack.fraction(2)], null,
							GridTrack.fixed(10 + next(20)));
					};
					style.columnGap = next(8);
				case 9:
					style.gridItem = switch next(4) {
						case 0: GridItem();
						case 1: GridItem.spanning(1 + next(3), 1 + next(2));
						case 2: GridItem.at(next(4), next(3), 1 + next(2));
						default: GridItem(GridPlacement.at(next(3)), null);
					};
				case 10:
					var alignments = [
						LayoutSelfAlignment.Inherit,
						LayoutSelfAlignment.Start,
						LayoutSelfAlignment.End,
						LayoutSelfAlignment.Center,
						LayoutSelfAlignment.Baseline
					];
					style.alignSelfX = alignments[next(5)];
					style.alignSelfY = alignments[next(5)];
				default:
					style.clipHorizontal = next(2) == 0;
					style.clipVertical = next(2) == 0;
			}
			node.style = style;
		}
		function fresh(id:Int):RenderNode {
			var node = next(3) == 0 ? RenderNode.textNode(id, "t" + next(1000)) : RenderNode.box(id);
			randomStyle(node);
			return node;
		}
		var root = RenderNode.box(nextId++);
		var rootStyle = root.style;
		rootStyle.width = LayoutAxis.fixed(300);
		rootStyle.height = LayoutAxis.fixed(200);
		root.style = rootStyle;
		for (_ in 0...20) {
			var tree:Array<RenderNode> = [];
			collectTree(root, tree);
			tree[next(tree.length)].add(fresh(nextId++));
		}
		var frame = new LayoutFrame(300, 200);
		session.submit(root, frame);
		var detached:Array<RenderNode> = [];
		for (round in 0...rounds) {
			for (_ in 0...1 + next(5)) {
				var tree:Array<RenderNode> = [];
				collectTree(root, tree);
				var node = tree[next(tree.length)];
				var parent = node.parent;
				switch next(10) {
					case 0:
						if (tree.length < 80) node.insertChild(next(node.children.length + 1), fresh(nextId++));
					case 1:
						if (parent != null) {
							parent.remove(node);
							detached.push(node);
						}
					case 2:
						// Back from among the removed, whole, possibly in the frame it left.
						if (detached.length > 0) {
							var back = detached.splice(next(detached.length), 1)[0];
							node.insertChild(next(node.children.length + 1), back);
						}
					case 3:
						// A move: out of its parent and into a node outside its subtree.
						var target = tree[next(tree.length)];
						if (parent != null && !contains(node, target)) {
							parent.remove(node);
							target.insertChild(next(target.children.length + 1), node);
						}
					case 4:
						// Built again in its place with its ID, keeping its children or with new ones.
						if (parent != null) {
							var replacement = node.visualKind == LayoutVisualKind.Text
								? RenderNode.textNode(node.nodeId,
								next(2) == 0 ? node.text : "r" + next(1000)) : RenderNode.box(node.nodeId);
							replacement.style = next(2) == 0 ? node.style : fresh(nextId++).style;
							if (next(2) == 0) {
								for (child in node.children.copy()) {
									node.remove(child);
									replacement.add(child);
								}
							}
							else {
								replacement.add(fresh(nextId++));
							}
							parent.replaceChild(node, replacement);
						}
					case 5:
						// Back as another object of a removed node's ID, which nothing adopted.
						if (detached.length > 0) {
							var gone = detached.splice(next(detached.length), 1)[0];
							node.add(next(2) == 0 ? RenderNode.box(gone.nodeId) : RenderNode.textNode(gone.nodeId,
								"back"));
						}
					case 6:
						if (node.visualKind == LayoutVisualKind.Text) node.text = "t" + next(1000);
						else randomStyle(node);
					case 7:
						node.hitSelf = !node.hitSelf;
					default:
						randomStyle(node);
				}
			}
			// A frame may lay its tree out more than once before it publishes.
			if (next(4) == 0) session.solve(root, frame, true);
			try session.submit(root, frame,
				true) catch (error:Exception) throw new Exception('Mark fuzz seed $seed round $round: $error');
			// Removed nodes kept across frames may come back later, as the tree no longer holds them.
			if (detached.length > 12) detached.splice(0, detached.length - 12);
		}
		session.dispose();
	}

	static function collectTree(node:RenderNode, out:Array<RenderNode>):Void {
		out.push(node);
		for (child in node.children) collectTree(child, out);
	}

	static function contains(ancestor:RenderNode, node:RenderNode):Bool {
		var at:Null<RenderNode> = node;
		while (at != null) {
			if (at == ancestor) return true;
			at = at.parent;
		}
		return false;
	}

	/**
	 * A node built again after its frame was laid out, and published with that layout, takes its box: a later solve that
	 * moves its parent, passing their unchanged subtree over, sends where it went.
	 */
	static function replacedUnderKeptLayout(fonts:FontCollection):Void {
		var session = LayoutSession.create();
		session.setFonts(fonts);
		session.verifyTransactions = true;
		var root = RenderNode.box(18100);
		var rootStyle = root.style;
		rootStyle.direction = LayoutDirection.LeftToRight;
		rootStyle.width = LayoutAxis.fixed(300);
		rootStyle.height = LayoutAxis.fixed(100);
		root.style = rootStyle;
		var spacer = root.add(RenderNode.box(18101));
		var spacerStyle = spacer.style;
		spacerStyle.width = LayoutAxis.fixed(20);
		spacer.style = spacerStyle;
		var parent = root.add(RenderNode.box(18102));
		var child = parent.add(RenderNode.box(18103));
		var childStyle = child.style;
		childStyle.width = LayoutAxis.fixed(30);
		childStyle.height = LayoutAxis.fixed(30);
		child.style = childStyle;
		var frame = new LayoutFrame(300, 100);
		session.submit(root, frame, true);
		session.solve(root, frame, true);
		// Built again alike: nothing layout reads changed, so the frame publishes the layout it has.
		var rebuilt = RenderNode.box(child.nodeId);
		rebuilt.style = child.style;
		parent.replaceChild(child, rebuilt);
		session.publish(root, frame, true);
		spacerStyle.width = LayoutAxis.fixed(60);
		spacer.style = spacerStyle;
		session.submit(root, frame, true);
		session.dispose();
	}

	static function measuredVersion(fonts:FontCollection):Void {
		var measurement:Null<LayoutMeasuredContent> = null;
		var calls = 0;
		measurement = new LayoutMeasuredContent(_ -> {
			calls++;
			var current = measurement;
			current?.invalidate();
			return new LayoutMeasureResult(20, 10);
		});
		var node = RenderNode.custom(18000, measurement);
		var session = LayoutSession.create();
		session.setFonts(fonts);
		session.verifyTransactions = true;
		var frame = new LayoutFrame(240, 160);
		session.submit(node, frame, true);
		var before = calls;
		session.submit(node, frame, true);
		if (calls <= before) throw new Exception("A measurement's new version was not submitted");
		session.verifyTree(node);
		session.dispose();
	}

	/** The actual component root preserves intrinsic and authored size without a structural layout node. */
	/**
	 * A floating node placed against an anchor after the flow solve: on a side with a gap, flipped, aligned and clamped,
	 * with its subtree moving with it, and the references checked.
	 */
	static function anchored(fonts:FontCollection):Void {
		var session = LayoutSession.create();
		session.setFonts(fonts);
		var frame = new LayoutFrame(400.0, 300.0);
		function place(anchor:LayoutAnchor, ?positionX:Float, ?positionY:Float):{popup:Rect, child:Rect} {
			var root = RenderNode.box(300);
			var rootStyle = root.style;
			rootStyle.width = LayoutAxis.fixed(400.0);
			rootStyle.height = LayoutAxis.fixed(300.0);
			rootStyle.padding = new Insets(left: 50.0, top: 40.0, right: 0.0, bottom: 0.0);
			root.style = rootStyle;
			var target = RenderNode.box(301);
			var targetStyle = target.style;
			targetStyle.width = LayoutAxis.fixed(100.0);
			targetStyle.height = LayoutAxis.fixed(30.0);
			target.style = targetStyle;
			root.add(target);
			var popup = RenderNode.box(302);
			var popupStyle = popup.style;
			popupStyle.positioning = haxeon.ui.LayoutStyle.LayoutPositioning.Absolute;
			popupStyle.width = LayoutAxis.fixed(120.0);
			popupStyle.height = LayoutAxis.fixed(80.0);
			popupStyle.padding = new Insets(left: 4.0, top: 6.0, right: 0.0, bottom: 0.0);
			if (positionX != null) popupStyle.positionX = positionX;
			if (positionY != null) popupStyle.positionY = positionY;
			popup.style = popupStyle;
			popup.anchor = anchor;
			var child = RenderNode.box(303);
			var childStyle = child.style;
			childStyle.width = LayoutAxis.fixed(20.0);
			childStyle.height = LayoutAxis.fixed(20.0);
			child.style = childStyle;
			popup.add(child);
			root.add(popup);
			var resolved = session.submit(root, frame);
			var placed:Null<Rect> = null, inner:Null<Rect> = null;
			for (item in resolved) {
				if (item.id == 302) placed = new Rect(item.x, item.y, item.width, item.height);
				if (item.id == 303) inner = new Rect(item.x, item.y, item.width, item.height);
			}
			if (placed == null || inner == null) throw new Exception("An anchored node or its child was not laid out");
			return {popup: placed, child: inner};
		}
		function expect(label:String, anchor:LayoutAnchor, x:Float, y:Float, ?positionX:Float, ?positionY:Float):Void {
			var placed = place(anchor, positionX, positionY);
			if ((placed.popup.x - x).abs() > 0.01 || (placed.popup.y - y).abs() > 0.01)
				throw new Exception('Anchored $label at ${placed.popup.x}, ${placed.popup.y} instead of $x, $y');
			// The subtree moves with its node: the child keeps the popup's padding from it.
			if ((placed.child.x - (x + 4.0)).abs() > 0.01 || (placed.child.y - (y + 6.0)).abs() > 0.01)
				throw new Exception('The child of anchored $label stayed at ${placed.child.x}, ${placed.child.y}');
		}
		var target = AnchorTarget.Node(301);
		expect("below", new LayoutAnchor(target, side: AnchorSide.Below, gap: 4.0), 50.0, 74.0);
		// Above has 36 of room for 80 and below more, so it flips; without flip it stays above, past the viewport's edge.
		expect("above, flipped", new LayoutAnchor(target, side: AnchorSide.Above, gap: 4.0, flip: true), 50.0, 74.0);
		expect("above, on its side", new LayoutAnchor(target, side: AnchorSide.Above, gap: 4.0), 50.0, -44.0);
		// Near the corner: flipped above, and kept 8 inside the right edge.
		expect("at a rectangle", new LayoutAnchor(AnchorTarget.Area(new Rect(350.0, 280.0, 10.0, 10.0)),
			side: AnchorSide.Below, flip: true, margin: 8.0), 272.0, 200.0);
		// Overflowing the right edge, the cross axis aligns the end edges instead.
		expect("flipped across", new LayoutAnchor(AnchorTarget.Area(new Rect(350.0, 100.0, 40.0, 10.0)),
			side: AnchorSide.Below, flipCross: true), 270.0, 110.0);
		// Centred beside the anchor.
		expect("after, centred", new LayoutAnchor(target, side: AnchorSide.After, gap: 8.0, align: 0.5, boxAlign: 0.5),
			158.0, 15.0);
		// Overlapping the anchor, offset by its position.
		expect("overlapping, offset", new LayoutAnchor(target), 60.0, 12.0, 10.0, -28.0);
		// Kept inside a region with a margin.
		expect("within a region", new LayoutAnchor(AnchorTarget.Area(new Rect(190.0, 10.0, 5.0, 5.0)),
			side: AnchorSide.Below, within: AnchorBounds.Area(new Rect(0.0, 0.0, 200.0, 200.0)), margin: 6.0), 74.0,
			15.0);
		// A reference must come before the anchored node, and only a floating node is anchored.
		var rejectedLater = try {
			place(new LayoutAnchor(AnchorTarget.Node(303)));
			false;
		} catch (_:Exception) true;
		if (!rejectedLater) throw new Exception("An anchor naming a later node was accepted");
		var flowNode = RenderNode.box(310);
		flowNode.anchor = new LayoutAnchor(target);
		if (!rejectsTransaction(flowNode)) throw new Exception("An anchor on a node in the flow was accepted");
		session.dispose();
	}

	static function componentRootLayout():Void {
		var session = LayoutSession.create();
		session.verifyTransactions = true;
		for (mode in 0...3) {
			var parentStyle = new LayoutStyle {width = LayoutAxis.fixed(300), height = LayoutAxis.fixed(100)};
			var parent = new RenderNode(new NodeId(20000), LayoutVisualKind.Box, parentStyle);
			var context = new BuildContext(new StateStore());
			context.beginFrame();
			var root = new TrackedScope("geometry", () -> new ScopeLayoutBody(mode)).build(context);
			parent.add(root);
			var items = session.submit(parent, new LayoutFrame(300, 100));
			var expectedWidth = mode == 0 ? 48.0 : mode == 1 ? 300.0 : 90.0;
			var found = 0;
			for (item in items) {
				if (item.id == root.id.value) {
					found++;
					if (item.width != expectedWidth
						|| item.height != 24) {
						throw new Exception("Component element lost its fit/grow/fixed layout: mode="
							+ mode + " width=" + item.width + " height=" + item.height);
					}
				}
			}
			if (found != 1 || items.length != 3)
				throw new Exception("A component must contribute exactly its body root and child");
			session.verifyTree(parent);
			context.dispose();
		}
		session.dispose();
	}

	/**
	 * Order keys stay increasing and stable through random insertions and removals, half of them at one place as a
	 * list sliding under a fixed sibling inserts them: a member keeps its key unless a window around an exhausted gap is
	 * spaced again, and the keys that change per insertion stay few on average, not the whole list.
	 */
	static function orderKeys(seed:Int, steps:Int):Void {
		var state = seed;
		function next(bound:Int):Int {
			state = (state * 1103515245 + 12345) & 0x7fffffff;
			return (state >> 8) % bound;
		}
		// Member 0 stays, as a sibling after a sliding list does; half the insertions go just before it.
		var members:Array<Int> = [0], keys:Array<Int> = [haxeon.ui.OrderKeys.Unordered], nextMember = 1;
		var changed = 0, inserted = 0;
		for (step in 0...steps) {
			var fixed = members.indexOf(0);
			if (members.length > 40 && next(3) == 0) {
				var at = next(members.length);
				if (members[at] == 0) continue;
				members.splice(at, 1);
				keys.splice(at, 1);
			} else {
				var position = next(2) == 0 ? fixed : next(members.length + 1);
				members.insert(position, nextMember++);
				keys.insert(position, haxeon.ui.OrderKeys.Unordered);
				inserted++;
			}
			var before = keys.copy();
			if (!haxeon.ui.OrderKeys.order(keys))
				throw new Exception('Order keys seed $seed step $step: an unbounded list had no room');
			for (index in 0...keys.length) {
				if (index > 0 && keys[index] <= keys[index - 1])
					throw new Exception('Order keys seed $seed step $step: keys do not increase at $index');
				if (keys[index] < 0 || keys[index] >= haxeon.ui.OrderKeys.Limit)
					throw new Exception('Order keys seed $seed step $step: key out of range at $index');
				if (before[index] != haxeon.ui.OrderKeys.Unordered && before[index] != keys[index]) changed++;
			}
		}
		if (changed > inserted * 8)
			throw new Exception('Order keys seed $seed: $changed kept keys changed over $inserted insertions');
	}

	public static function checkLayoutSession():Void {
		immutableGeometryReuse();
		componentRootLayout();
		var rect = new Rect(1, 2, 3, 4);
		var padding = new Insets(1, 2, 3, 4);
		if (rect != new Rect(1,
			2, 3, 4) || rect == new Rect(1, 2, 3, 5) || padding != new Insets(1, 2, 3, 4) || padding == new Insets(1,
			2,
			3,
			5)) {
			throw new Exception("Geometry values must compare by field");
		}
		var optional:Null<Rect> = rect;
		if (optional == null || optional != rect) throw new Exception("Present rectangle was lost");
		optional = null;
		if (optional != null) throw new Exception("Absent rectangle was lost");
		var optionalPadding:Null<Insets> = padding;
		if (optionalPadding == null || optionalPadding != padding) throw new Exception("Present insets were lost");
		optionalPadding = null;
		if (optionalPadding != null) throw new Exception("Absent insets were lost");
		var color = Color.rgba(0.25, 0.5, 0.75, 1);
		var axis = LayoutAxis.fixed(12);
		var transform = Transform2D.translation(3, 4);
		if (color != Color.rgba(0.25, 0.5, 0.75, 1) || color == Color.rgba(0.25, 0.5,
			0.5, 1) || axis != LayoutAxis.fixed(12) || axis == LayoutAxis.fixed(13)
			|| transform != Transform2D.translation(3,
			4) || transform == Transform2D.translation(4,
			3)) {
			throw new Exception("Style values must compare by field");
		}
		var optionalColor:Null<Color> = color;
		var optionalAxis:Null<LayoutAxis> = axis;
		var optionalTransform:Null<Transform2D> = transform;
		if (optionalColor != color
			|| optionalAxis != axis
			|| optionalTransform != transform) {
			throw new Exception("Present style values were lost");
		}
		optionalColor = null;
		optionalAxis = null;
		optionalTransform = null;
		if (optionalColor != null
			|| optionalAxis != null || optionalTransform != null) {
			throw new Exception("Absent style values were lost");
		}

		var fonts = FontCollection.create();
		fonts.add(TestFiles.TEXT_FONT);
		incremental(fonts);
		for (seed in 1...9) orderKeys(seed, 5000);
		for (seed in 1...9) fuzzMarks(fonts, seed, 150);
		measuredVersion(fonts);
		replacedUnderKeptLayout(fonts);
		anchored(fonts);
		resolvedItemReuse(fonts);
		hitTesting(fonts);
		var duplicateRoot = RenderNode.box(80);
		var sharedChild = RenderNode.box(81);
		duplicateRoot.add(sharedChild);
		// A node has one place in the tree: adding it again is refused before any transaction sees it.
		var secondPlaceRefused = false;
		try duplicateRoot.add(sharedChild) catch (_:Exception) secondPlaceRefused = true;
		if (!secondPlaceRefused) return Expect.fail("check 47");
		var repeatedIdRoot = RenderNode.box(82);
		repeatedIdRoot.add(RenderNode.box(83));
		repeatedIdRoot.add(RenderNode.box(83));
		if (!rejectsTransaction(repeatedIdRoot)) return Expect.fail("check 48");
		var infinity = (2.0).pow(1024.0);
		var infiniteFontSize = RenderNode.textNode(90, "font size");
		infiniteFontSize.textStyle = new TextStyle(infinity);
		var infiniteLetterSpacing = RenderNode.textNode(91, "letter spacing");
		infiniteLetterSpacing.textStyle = infiniteLetterSpacing.textStyle.withLetterSpacing(-infinity);
		var infiniteLineHeight = RenderNode.textNode(92, "line height");
		infiniteLineHeight.paragraphStyle =
			new haxeon.ui.TextStyle.ParagraphStyle(haxeon.ui.TextStyle.TextWrap.WordCharacter,
			haxeon.ui.TextStyle.TextAlignment.Start,
			infinity);
		if (!rejectsTransaction(infiniteFontSize)
			|| !rejectsTransaction(infiniteLetterSpacing)
			|| !rejectsTransaction(infiniteLineHeight)) {
			return Expect.fail("check 5");
		}
		var session = LayoutSession.create();
		session.setFonts(fonts);
		var textLayout = TextLayout.create(fonts,
			"NativeKit selection",
			220.0,
			new TextStyle(18.0),
			new ParagraphStyle());
		var selection = textLayout.selectionRects(new TextPosition(0, 0), new TextPosition(9, 0));
		var collapsedSelection = textLayout.selectionRects(new TextPosition(4, 0), new TextPosition(4, 0));
		if (selection.length == 0
			|| selection[0].width <= 0.0 || collapsedSelection.length != 0 || textLayout.nextGrapheme(1) != 2
			|| textLayout.previousGrapheme(2) != 1 || textLayout.alignGrapheme(2) != 2) {
			return Expect.fail("check 6");
		}
		textLayout.dispose();

		var root = RenderNode.box(100);
		var rootStyle = root.style;
		rootStyle.width = LayoutAxis.fixed(256.0);
		rootStyle.height = LayoutAxis.fixed(192.0);
		rootStyle.clipHorizontal = true;
		rootStyle.clipVertical = true;
		root.style = rootStyle;
		var panel = RenderNode.box(101);
		var panelStyle = panel.style;
		panelStyle.width = LayoutAxis.fixed(160.0);
		panelStyle.height = LayoutAxis.fixed(64.0);
		panelStyle.childAlignX = LayoutAlignmentX.Center;
		panelStyle.childAlignY = LayoutAlignmentY.Center;
		panelStyle.childDistribution = LayoutDistribution.Center;
		panelStyle.wrapMode = LayoutWrapMode.Wrap;
		panelStyle.lineDistribution = LayoutDistribution.Center;
		panelStyle.rowGap = 6.5;
		panelStyle.columnGap = 4.25;
		panelStyle.transform = Transform2D.identity().translated(100.0, 20.0);
		panel.style = panelStyle;
		panel.add(RenderNode.textNode(102, "Press"));
		root.add(panel);
		var frame = new LayoutFrame(256.0, 192.0);

		var resolved = session.submit(root, frame);
		if (resolved.length != 3 || resolved[1].id != 101 || resolved[1].width != 160.0 || !resolved[1].visible
			|| resolved[1].transform.tx != 100.0 || resolved[1].transform.ty != 20.0 || !resolved[1].hitTest(120.0,
			30.0) || resolved[1].hitTest(258.0,
			30.0) || resolved[0].contentBounds.width != 160.0
			|| resolved[0].contentBounds.height != 64.0) {
			return Expect.fail("check 3");
		}
		frame.deltaSeconds = 1.0 / 60.0;
		resolved = session.submit(root, frame);
		if (resolved.length != 3 || resolved[2].id != 102
			|| resolved[2].width <= 0.0 || resolved[2].transform.tx != 100.0 || resolved[2].clipBounds.width != 256.0
			|| !resolved[2].hasBaseline
			|| resolved[2].x < resolved[1].x + (resolved[1].width - resolved[2].width) * 0.5 - 0.1
			|| resolved[2].x > resolved[1].x + (resolved[1].width - resolved[2].width) * 0.5 + 0.1
			|| resolved[2].y < resolved[1].y + (resolved[1].height - resolved[2].height) * 0.5 - 0.1
			|| resolved[2].y > resolved[1].y + (resolved[1].height - resolved[2].height) * 0.5 + 0.1) {
			return Expect.fail("check 4");
		}
		var floatingText = panel.children[0];
		var floatingTextStyle = floatingText.style;
		floatingTextStyle.positioning = LayoutPositioning.Absolute;
		floatingTextStyle.positionX = 20.0;
		floatingTextStyle.positionY = 10.0;
		floatingTextStyle.zIndex = 9;
		floatingText.style = floatingTextStyle;
		resolved = session.submit(root, frame);
		if (resolved[2].x != resolved[1].x + 20.0
			|| resolved[2].y != resolved[1].y + 10.0) {
			return Expect.fail("check 7");
		}

		var measureCalls = 0;
		var measureContent = new LayoutMeasuredContent((constraints:LayoutMeasureConstraints) -> {
			measureCalls++;
			if (constraints.maxWidth < constraints.minWidth
				|| constraints.maxHeight < constraints.minHeight) {
				throw new Exception("Invalid intrinsic measurement constraints");
			}
			return new LayoutMeasureResult(48.0, 20.0, 15.0, true);
		});
		var measuredNode = RenderNode.custom(103, measureContent);
		panel.add(measuredNode);
		resolved = session.submit(root, frame);
		var measuredItem:Null<ResolvedLayoutItem> = null;
		for (item in resolved) {
			if (item.id == 103) measuredItem = item;
		}
		var callsAfterFirst = measureCalls;
		if (callsAfterFirst == 0 || measuredItem == null
			|| measuredItem.width != 48.0 || measuredItem.height != 20.0
			|| !measuredItem.hasBaseline) {
			return Expect.fail("check 41");
		}
		resolved = session.submit(root, frame);
		if (measureCalls != callsAfterFirst) return Expect.fail("check 42");
		measureContent.invalidate();
		resolved = session.submit(root, frame);
		if (measureCalls <= callsAfterFirst) return Expect.fail("check 43");
		var stats = session.measureStats();
		if (stats.requests < 2 || stats.cacheHits == 0
			|| stats.callbackCalls != measureCalls) {
			return Expect.fail("check 46");
		}

		var paintCalls = 0;
		var renderable = new LayoutRenderableContent(measureContent, (canvas, geometry) -> {
			paintCalls++;
			canvas.fillRect(new Rect(0.0, 0.0, geometry.width, geometry.height), Color.rgba(0.2, 0.4, 0.8, 1.0));
		});
		if (measureContent.asRenderable() != null
			|| renderable.asRenderable() != renderable) {
			return Expect.fail("check 53");
		}
		measuredNode.intrinsicContent = renderable;
		resolved = session.submit(root, frame);
		measuredItem = null;
		for (item in resolved) {
			if (item.id == 103) measuredItem = item;
		}
		if (measuredItem == null) return Expect.fail("check 47");
		var paintedList = renderable.paint(measuredItem);
		if (paintCalls != 1 || paintedList.info().commandCount == 0) return Expect.fail("check 48");
		renderable.paint(measuredItem);
		if (paintCalls != 1) return Expect.fail("check 49");
		var measuredNodeStyle = measuredNode.style;
		measuredNodeStyle.transform = Transform2D.identity().translated(12.0, 6.0);
		measuredNode.style = measuredNodeStyle;
		resolved = session.submit(root, frame);
		if (paintCalls != 1) return Expect.fail("check 50");
		var measuredNodeStyle = measuredNode.style;
		measuredNodeStyle.transform = Transform2D.identity();
		measuredNode.style = measuredNodeStyle;
		resolved = session.submit(root, frame);
		if (paintCalls != 1) return Expect.fail("check 51");
		measureContent.invalidate();
		renderable.paint(measuredItem);
		if (paintCalls != 2) return Expect.fail("check 52");
		renderable.dispose();

		var image = Image.create(8, 6, ImageFormat.Rgba8, Bytes.alloc(8 * 6 * 4));
		panel.add(RenderNode.custom(104, new LayoutImageContent(image)));
		resolved = session.submit(root, frame);
		var imageItem:Null<ResolvedLayoutItem> = null;
		for (item in resolved) {
			if (item.id == 104) imageItem = item;
		}
		if (imageItem == null || imageItem.width != 8.0 || imageItem.height != 6.0) return Expect.fail("check 44");
		image.dispose();

		measuredNode.intrinsicContent = null;
		measuredNode.measureVersion = 2;
		var fallbackCalls = 0;
		session.setMeasureCallback((nodeId:Int, constraints:LayoutMeasureConstraints) -> {
			fallbackCalls++;
			if (nodeId != 103) throw new Exception("Unexpected fallback measurement request");
			return new LayoutMeasureResult(32.0, 12.0);
		});
		resolved = session.submit(root, frame);
		measuredItem = null;
		for (item in resolved) {
			if (item.id == 103) measuredItem = item;
		}
		if (fallbackCalls == 0
			|| measuredItem == null || measuredItem.width != 32.0
			|| measuredItem.height != 12.0) {
			return Expect.fail("check 45");
		}
		session.setMeasureCallback(null);

		session.dispose();
		fonts.dispose();
	}
}

// Lays out through NativeKit UI's layout session; a Wasm test run has no native libraries.
#if !wasm
@:test function layoutSession():Void
	LayoutSessionSmoke.checkLayoutSession();
#end
private class ScopeLayoutBody implements View {
	final mode:Int;
	public function new(mode:Int) this.mode = mode;
	public function build(context:BuildContext):ViewRoot {
		var style = new LayoutStyle {
			width = mode == 0 ? LayoutAxis.fit() : mode == 1 ? LayoutAxis.grow() : LayoutAxis.fixed(90),
			height = LayoutAxis.fit(),
			padding = new Insets(4, 4, 4, 4)
		};
		var root = context.createNode(context.rootId("body"), LayoutVisualKind.Box, style);
		var childStyle = new LayoutStyle {width = LayoutAxis.fixed(40), height = LayoutAxis.fixed(16)};
		root.add(context.createNode(context.id("child"), LayoutVisualKind.Box, childStyle));
		return root;
	}
}
