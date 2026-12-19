package haxeon.ui.core;

import haxeon.ui.core.RenderNode;
import haxeon.ui.style.ComputedStyle;

/** Internal dependency owner for LiveText: the text of one live text node. */
internal class LiveTextBinding extends NodeBinding {
	var read:Void->String;
	var node:Null<LiveTextNode>;
	var attached = false;
	var computed:String = "";

	public var value(default, null):String = "";

	public function new(@:escaping read:Void->String, context:BuildContext) {
		super(context);
		this.read = read;
		try evaluate(false) catch (error:Exception) {
			disposed = true;
			clearDependencies();
			throw error;
		}
		context.registerBinding(this);
	}

	function compute():Void {
		var next = read();
		computed = next == null ? "" : next;
	}

	function apply(edit:Bool):Void {
		if (value == computed) return;
		value = computed;
		var target = node;
		if (target != null) {
			target.setText(computed);
			// What it announces is the text: on a component's root, the body's own semantics, under the callers'.
			var owner = target.scopeOwner();
			var described = owner == null ? target.semantics : owner.bodySemantics(target);
			if (described != null) {
				var next = described.with(label: computed);
				if (owner == null) target.semantics = next;
				else owner.describeBody(target, next);
			}
			if (edit) context.touch(target);
		}
	}

	function boundNode():Null<RenderNode> return node;

	public function rebind(@:escaping next:Void->String):Void {
		if (!attached) {
			read = next;
			return;
		}
		var previousNode = node, previousRead = read;
		node = null;
		read = next;
		try evaluate(false) catch (error:Exception) {
			node = previousNode;
			read = previousRead;
			try evaluate(false) catch (_:Exception) {}
			throw error;
		}
	}

	override public function releaseBuild():Void {
		node = null;
		var last = value;
		read = () -> last;
	}

	public function attach(next:LiveTextNode):Void {
		node = next;
		attached = true;
	}

	override public function dispose():Void {
		node = null;
		super.dispose();
	}
}

/** A text leaf owns its previous submitted value without a render-tree snapshot. */
@:access(haxeon.ui.core.RenderNode)
internal class LiveTextNode extends RenderNode {
	var submittedText:String;
	var announcedText:String;

	public function new(id:NodeId, style:haxeon.ui.NodeStyle, value:String) {
		super(id, LayoutVisualKind.Text);
		submittedText = value;
		announcedText = value;
		this.style = style;
	}

	public function setText(value:String):Void {
		announcedText = value;
		text = value;
	}

	override public function submittedFingerprint():Int {
		if (text != announcedText || semantics != null && semantics.label != announcedText) return fingerprint();
		return fingerprintText(submittedText, semantics == null ? null : submittedText);
	}

	override function syncRevisions(previous:Null<RenderNode>, diff:StyleDiff, accumulate:Bool):Void {
		var beforeText = previous == null ? text : (previous is LiveTextNode)
			? (cast previous:LiveTextNode).submittedText : previous.text;
		var beforeContent = previous == null ? contentRevision : previous.contentRevision;
		var beforePaint = previous == null ? paintRevision : previous.paintRevision;
		var beforeGeometry = previous == null ? geometryRevision : previous.geometryRevision;
		super.syncRevisions(previous, diff, accumulate);
		if (beforeText != text) {
			if (contentRevision == beforeContent) contentRevision++;
			if (paintRevision == beforePaint) paintRevision++;
			if (geometryRevision == beforeGeometry) geometryRevision++;
			invalidationFlags |= UiDirtyFlag.NeedsTextLayout | UiDirtyFlag.NeedsLayout | UiDirtyFlag.NeedsPaint
				| UiDirtyFlag.NeedsSemantics;
		}
		submittedText = text;
	}
}
