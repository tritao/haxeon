package haxeon.ui.core;

import haxeon.ui.StyledText;
import haxeon.ui.TextRuns;
import haxeon.ui.core.RenderNode;
import haxeon.ui.style.ComputedStyle;

/** Resolves styled text spans into shaping and paint runs without coupling `core` to `widgets`. */
internal interface TextSpanResolver {
	/** Resolves the runs of `value`, or null when no span shapes or paints apart from the paragraph. */
	function resolveRuns(value:StyledText):Null<TextRuns>;
}

/** Internal dependency owner for LiveText: the text of one live text node. */
internal class LiveTextBinding extends NodeBinding {
	var read:() -> StyledText;
	var node:Null<LiveTextNode>;
	var attached = false;
	var computed:StyledText = "";

	public private(set) var value:StyledText = "";

	public function new(escaping read:() -> StyledText, context:BuildContext) {
		super(context);
		this.read = read;
		try evaluate(false) catch (error:Exception) {
			disposed = true;
			clearDependencies();
			throw error;
		}
		context.registerBinding(this);
	}

	override function compute():Void {
		computed = read();
	}

	override function apply(edit:Bool):Void {
		if (value.equals(computed)) return;
		value = computed;
		var target = node;
		if (target != null) {
			target.setText(computed);
			// What it announces is the text: on a component's root, the body's own semantics, under the callers'.
			var owner = target.scopeOwner();
			var described = owner == null ? target.semantics : owner.bodySemantics(target);
			if (described != null) {
				var next = described.with(label: computed.text);
				if (owner == null) target.semantics = next;
				else owner.describeBody(target, next);
			}
			if (edit) context.touch(target);
		}
	}

	override function boundNode():Null<RenderNode> return node;

	public function rebind(escaping next:() -> StyledText):Void {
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
			try evaluate(false) catch (_:Exception) {
				// Preserve the original evaluation error after restoring previous binding state.
			}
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
internal class LiveTextNode extends RenderNode {
	var submittedText:String;
	var announcedText:String;
	/* What styles its spans, from its last build; null before it is built. */
	var spanRuns:Null<TextSpanResolver> = null;

	public function new(id:NodeId, style:haxeon.ui.core.RenderNode.NodeStyleBox, value:String) {
		super(id, LayoutVisualKind.Text);
		submittedText = value;
		announcedText = value;
		setInitialStyleBox(style);
	}

	override function reuseKind():Int return 0;

	/** Takes `value`, its runs derived by `runs`, which its build made, so later values style their spans alike. */
	internal function styleSpans(runs:TextSpanResolver, value:StyledText):Void {
		refuseNodes(value);
		spanRuns = runs;
		textRuns = value.isPlain() ? null : runs.resolveRuns(value);
	}

	public function setText(value:StyledText):Void {
		refuseNodes(value);
		var shown = value.text;
		announcedText = shown;
		text = shown;
		var runs = spanRuns;
		textRuns = value.isPlain() || runs == null ? null : runs.resolveRuns(value);
	}

	/**
	 * Throws for text with links or inline icons: each is a node, which only a build makes, and live text is written
	 * without one.
	 */
	static function refuseNodes(value:StyledText):Void {
		if (value.hasLinks() || value.hasIcons())
			throw Exception("Live text cannot hold links or icons; show such text in a Text");
	}

	override public function submittedFingerprint():Int {
		if (text != announcedText || (semantics != null && semantics.label != announcedText)) return fingerprint();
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
