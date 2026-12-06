package haxeon.ui.core;

import std.reactive.ReactiveDependencySet;
import std.reactive.ReactiveRuntime;

/**
 * A live value of one node, kept up to date in place (ADR 0002, decision 2; ADR 0027): what it reads are its own
 * dependencies, a change asks for a frame, and the frame's binding phase runs it after structure settles, editing only
 * its node. Text bindings and style bindings share this.
 */
internal class NodeBinding extends ReactiveDependencySet implements Disposable implements BuildCallbacks {
	final context:BuildContext;
	var disposed = false;
	var pending = false;

	function new(context:BuildContext) {
		super();
		this.context = context;
	}

	/** Reads what the value depends on and works it out, tracked. */
	function compute():Void throw "A node binding computes its value";

	/** Gives the node the value worked out; `edit` when the node may be in the submitted tree, which must hear of it. */
	function apply(edit:Bool):Void throw "A node binding applies its value";

	/** The node it keeps up to date, if it has one. */
	function boundNode():Null<RenderNode> throw "A node binding has a node";

	/** Lets go of its node and the build's functions on a release; the next build binds it again. */
	public function releaseBuild():Void throw "A node binding lets go of its build";

	/** Works the value out again, with what it reads tracked as its dependencies, and applies it. */
	function evaluate(edit:Bool):Void {
		beginDependencies();
		var frame = ReactiveRuntime.enterTracking(this);
		try compute() catch (error:Dynamic) {
			ReactiveRuntime.leaveTracking(frame);
			failDependencies();
			throw error;
		}
		ReactiveRuntime.leaveTracking(frame);
		finishDependencies();
		apply(edit);
		pending = false;
	}

	/** Brings its node up to date if what it read changed and the node is in the tree under `root`. */
	public function flush(root:RenderNode):Void {
		var node = boundNode();
		if (disposed || node == null || !context.attachedToRoot(node, root)) return;
		try {
			if (dirty) evaluate(true);
			pending = false;
		} catch (error:Dynamic) {
			markFailed();
			throw error;
		}
	}

	override public function onMaybeStale():Void {
		if (!disposed) {
			pending = true;
			context.requestBindingFrame();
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
	var write:Null<BoundStyle->Void> = null;
	/* The style its body gave the node, where each run starts. */
	var base:haxeon.ui.NodeStyle = new haxeon.ui.NodeStyle();
	final target:BoundStyle = new BoundStyle(new haxeon.ui.NodeStyle());

	public function new(context:BuildContext) {
		super(context);
		context.registerBinding(this);
	}

	/** Binds `next`, as its body just made it, to `nextWrite`, and gives it its style now. */
	public function bind(next:RenderNode, @:escaping nextWrite:BoundStyle->Void):Void {
		node = next;
		write = nextWrite;
		base = next.layout.style;
		evaluate(false);
	}

	function compute():Void {
		target.value = base;
		var run = write;
		if (run != null) run(target);
	}

	function apply(edit:Bool):Void {
		var bound = node;
		if (bound == null) return;
		// A component's root carries its callers' modifiers over what its body gave it: the binding restyles under them.
		var owner = bound.scopeOwner();
		if (target.value == (owner == null ? bound.layout.style : owner.bodyStyle(bound))) return;
		if (edit) context.recordPrior(bound);
		if (owner == null) bound.layout.style = target.value;
		else owner.restyleBody(bound, target.value);
	}

	function boundNode():Null<RenderNode> return node;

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
