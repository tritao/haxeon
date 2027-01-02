package haxeon.ui.core;

import std.reactive.ReactiveDependencySet;
import std.reactive.ReactiveRuntime;

/**
 * A live value of one node, kept up to date in place (ADR 0002, decision 2; ADR 0027): what it reads are its own
 * dependencies, a change asks for a frame, and the frame's binding phase runs it after structure settles, editing only
 * its node. Text bindings and style bindings share this.
 */
internal class NodeBinding extends ReactiveDependencySet implements Disposable implements BuildCallbacks {
	@:allow(haxeon.ui.core.BuildContext) var disposed = false;
	@:allow(haxeon.ui.core.BuildContext) var pending = false;
	@:allow(haxeon.ui.core.BuildContext) var bindingSlot:Int = -1;
	@:allow(haxeon.ui.core.BuildContext) var pendingQueued:Bool = false;

	function new(final context:BuildContext) {
		super();
	}

	/** Reads what the value depends on and works it out, tracked. */
	function compute():Void throw Exception("A node binding computes its value");

	/** Gives the node the value worked out; `edit` when the node may be in the submitted tree, which must hear of it. */
	function apply(edit:Bool):Void throw Exception("A node binding applies its value");

	/** The node it keeps up to date, if it has one. */
	@:allow(haxeon.ui
		.core.BuildContext) function boundNode():Null<RenderNode> throw Exception("A node binding has a node");

	/** Lets go of its node and the build's functions on a release; the next build binds it again. */
	public function releaseBuild():Void throw Exception("A node binding lets go of its build");

	/** Works the value out again, with what it reads tracked as its dependencies, and applies it. */
	function evaluate(edit:Bool):Void {
		beginDependencies();
		var frame = ReactiveRuntime.enterTracking(this);
		try compute() catch (error:Exception) {
			ReactiveRuntime.leaveTracking(frame);
			failDependencies();
			throw error;
		}
		ReactiveRuntime.leaveTracking(frame);
		finishDependencies();
		apply(edit);
		pending = false;
	}

	/** Whether this binding type can drift without a dependency change and needs reapply checks. */
	@:allow(haxeon.ui.core.BuildContext) function canReapply():Bool return false;

	/** Whether the bound node's current state drifted from the last applied value (e.g. after a child scope refresh). */
	@:allow(haxeon.ui.core.BuildContext) function needsReapply():Bool return false;

	/** Brings its node up to date if what it read changed and the node is in the tree under `root`. */
	public function flush(root:RenderNode):Void {
		if (disposed) return;
		var isDirty = dirty;
		if (!isDirty && !needsReapply()) {
			pending = false;
			return;
		}
		var node = boundNode();
		if (node == null || !context.attachedToRoot(node, root)) return;
		try {
			if (isDirty) evaluate(true);
			else apply(true);
			pending = false;
		} catch (error:Exception) {
			markFailed();
			throw error;
		}
	}

	override public function onMaybeStale():Void {
		if (!disposed) {
			pending = true;
			context.scheduleBinding(this);
		}
	}

	/** Whether a read changed since it last ran and its node is in the tree under `root`, so a flush would apply it. */
	public function isPendingUnder(root:RenderNode):Bool {
		if (!pending || disposed) return false;
		var node = boundNode();
		return node != null && context.attachedToRoot(node, root);
	}

	public function retryAfterFailedFrame():Void {
		// The parent can throw before this phase runs. Keep later source writes able to wake the host.
		if (pending && !disposed) markFailed();
	}

	public function dispose():Void {
		if (disposed) return;
		disposed = true;
		clearDependencies();
		context.unregisterBinding(this);
	}
}

/**
 * Where a style binding writes: the node's style as its body made it, at the start of each run (ADR 0027). A holder, so
 * the style is written in place and not copied for the call.
 */
class BoundStyle {
	/** The style the node gets; its fields are written in place, `style.value.background = ...`. */
	public var value:haxeon.ui.NodeStyle;

	@:allow(haxeon.ui.core.StyleBinding) function new(value:haxeon.ui.NodeStyle) this.value = value;
}

/** The style of one node, from what `write` reads (BuildContext.bindStyle). */
internal class StyleBinding extends NodeBinding {
	var node:Null<RenderNode> = null;
	var write:Null<(BoundStyle) -> Void> = null;
	/* The style its body gave the node, where each run starts. */
	var base:haxeon.ui.NodeStyle = haxeon.ui.NodeStyle();
	final target:BoundStyle = BoundStyle(haxeon.ui.NodeStyle());

	public function new(context:BuildContext) {
		super(context);
		context.registerBinding(this);
	}

	/** Binds `next`, as its body just made it, to `nextWrite`, and gives it its style now. */
	public function bind(next:RenderNode, escaping nextWrite:(BoundStyle) -> Void):Void {
		node = next;
		write = nextWrite;
		base = next.storedStyle;
		evaluate(false);
	}

	override function compute():Void {
		target.value = base;
		var run = write;
		if (run != null) run(target);
	}

	override function apply(edit:Bool):Void {
		var bound = node;
		if (bound == null) return;
		// A component's root carries its callers' modifiers over what its body gave it: the binding restyles under them.
		var owner = bound.scopeOwner();
		if (target.value == (owner == null ? bound.storedStyle : owner.bodyStyle(bound))) return;
		if (edit) context.recordPrior(bound);
		if (owner == null) bound.style = target.value;
		else owner.restyleBody(bound, target.value);
	}

	override function boundNode():Null<RenderNode> return node;

	override public function releaseBuild():Void {
		node = null;
		write = null;
	}

	override public function dispose():Void {
		node = null;
		write = null;
		super.dispose();
	}
}

/** The accessibility label of one node, from what `read` reads (`BuildContext.bindSemanticsLabel`). */
internal class SemanticsLabelBinding extends NodeBinding {
	var node:Null<RenderNode> = null;
	var scopeOwner:Null<ComponentScope> = null;
	var read:Null<() -> String> = null;
	var computed:String = "";

	public function new(context:BuildContext) {
		super(context);
		context.registerBinding(this);
	}

	public function bind(next:RenderNode, escaping nextRead:() -> String):Void {
		node = next;
		scopeOwner = next.scopeOwner();
		read = nextRead;
		evaluate(false);
	}

	override function compute():Void {
		var run = read;
		var next = run == null ? "" : run();
		computed = next ?? "";
	}

	function liveNode():Null<RenderNode> {
		var owner = scopeOwner;
		if (owner != null) {
			if (owner.disposed) return null;
			var current = owner.root;
			return current ?? node;
		}
		return node;
	}

	override function apply(edit:Bool):Void {
		var bound = liveNode();
		if (bound == null) return;
		// A component's root carries its callers' modifiers over what its body gave it: the label is the body's.
		var owner = bound.scopeOwner();
		var current = owner == null ? bound.semantics : owner.bodySemantics(bound);
		if (current != null && current.label == computed) return;
		if (edit) context.recordPrior(bound);
		var next = current == null
			? haxeon.ui.semantics.Semantics(haxeon.ui.semantics.Semantics.AccessibilityRole.Group, computed)
			: current.with(label: computed);
		if (owner == null) bound.semantics = next;
		else owner.describeBody(bound, next);
		if (edit) context.touch(bound);
	}

	override function canReapply():Bool return true;

	override function needsReapply():Bool {
		var bound = liveNode();
		if (bound == null) return false;
		var current = bound.semantics;
		return current == null || current.label != computed;
	}

	override function boundNode():Null<RenderNode> return liveNode();

	override public function releaseBuild():Void {
		node = null;
		scopeOwner = null;
		read = null;
	}

	override public function dispose():Void {
		node = null;
		scopeOwner = null;
		read = null;
		super.dispose();
	}
}
