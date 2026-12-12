package haxeon.ui.core;

import haxeon.ui.LayoutNode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier.AppliedModifier;
import haxeon.ui.core.View;
import haxeon.ui.style.ComputedStyle;
import std.reactive.ReactiveDependencySet;

import haxeon.ui.core.Key;
import haxeon.ui.core.LiveTextBinding.LiveTextNode;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.WidgetId;
/** A structural computation whose identity is its actual body root. */
internal class RenderScope extends ReactiveDependencySet implements Disposable {
	public var root(default, null):Null<RenderNode> = null;

	var boundary:Null<ScopeRootBoundary> = null;
	@:allow(haxeon.ui.core.BuildContext) var parentScope:Null<RenderScope>;

	/** The instance whose body is mounted: its reads are this scope's subscriptions. */
	public final component:View;

	/** The newest equal description of it, whose callbacks a kept body calls. */
	public var latest(default, null):View;

	public var capturedScope(default, null):KeyScope;
	public var capturedParent(default, null):Null<ComputedStyle>;
	public var capturedText(default, null):Array<ResolvedTextStyle>;

	/** The style revision and viewport the body last ran with: a parent's equal description reuses it only under these. */
	@:allow(haxeon.ui.core.BuildContext) var builtStyleRevision:Int = 0;

	@:allow(haxeon.ui.core.BuildContext) var builtWidth:Float = 0.0;
	@:allow(haxeon.ui.core.BuildContext) var builtHeight:Float = 0.0;

	final context:BuildContext;

	public final resourceId:ScopeResourceId;
	public final identityId:Int;

	@:allow(haxeon.ui.core.BuildContext) var mounted:Bool = true;

	public var disposed(default, null):Bool = false;
	public var pending(default, null):Bool = false;

	/**
	 * What callers add to the root, applied in order after each body run; `applied` takes them off again. The first is
	 * the direct caller's; a plain view that returns this root unchanged, such as a wrapper, adds its caller's after it.
	 */
	final modifiers:Array<RootModifier> = [];

	final applied:Array<AppliedModifier> = [];

	public function new(resourceId:ScopeResourceId,
			identityId:Int,
			context:BuildContext,
			component:View,
			scope:KeyScope,
			parent:Null<ComputedStyle>,
			text:Array<ResolvedTextStyle>) {
		super();
		if (resourceId.rawValue <= 0 || identityId <= 0 || context == null
			|| component == null) throw "A render scope requires an identity, lifetime, context and component";
		this.resourceId = resourceId;
		this.identityId = identityId;
		this.context = context;
		this.component = component;
		latest = component;
		capturedScope = scope;
		capturedParent = parent;
		capturedText = text;
	}

	/** Caller-added overlays belong to the caller, rather than this body's interaction reads. */
	public function owns(node:RenderNode):Bool {
		var currentBoundary = boundary;
		return root != null && currentBoundary != null && currentBoundary.owns(node);
	}

	/** Logical identity belongs to the store and scoped ID, without a separate identity-holder object. */
	public function sameSlot(other:RenderScope):Bool return context.stateStore == other.context.stateStore
		&& identityId == other.identityId;

	/** Old body references resolve through their logical native owners, never a global numeric-ID redirect. */
	public function currentRoot(previous:RenderNode):RenderNode {
		if (context.isBuildingRoot(previous)) return previous;
		var owner:Null<RenderScope> = this;
		while (owner != null) {
			if (owner.root == null) break;
			var current = owner.context.stateStore.scopeOwner(owner.resourceId);
			if (current != null && current == owner && current.root != null
				&& current.root != previous) return current.root;
			if (owner.root != null && owner.root != previous) return owner.root;
			owner = owner.parentScope;
			// Only forwarding scopes share this identity. An unchanged child must not resolve
			// to a physically different ancestor's root.
			if (owner != null && (owner.root == null || !owner.root.id.equals(previous.id))) break;
		}
		return previous;
	}

	/** Checks derived inputs before running; unchanged inputs leave the tree untouched. */
	public function mount(rootId:WidgetId):Void {
		if (root != null || rootId == null) throw "A native scope mounts one initial body";
		refreshBody(rootId);
	}

	public function refresh():Void {
		if (root == null) throw "A native scope must be mounted before refresh";
		refreshBody(root.id);
	}

	function refreshBody(rootId:WidgetId):Void {
		pending = false;
		if (disposed) return;
		pending = true;
		try {
			if (!dirty) {
				pending = false;
				return;
			}
		} catch (error:Dynamic) {
			pending = false;
			throw error;
		}
		pending = false;
		var previous = root;
		var parent = previous == null ? null : previous.parent;
		var slot = previous == null || parent == null ? -1 : parent.children.indexOf(previous);
		// The body builds a fresh root: take the caller's modifiers off the old one, outermost first, so what moves to
		// the new root is only what earlier callers added by hand.
		if (previous != null) removeSharedModifiers(this, previous);
		beginDependencies();
		var next:Null<RenderNode> = null;
		try {
			if (previous != null) context.beforeRenderScopeChange(previous);
			next = context.buildRenderScope(this, rootId);
			if (next == null || !next.id.equals(rootId) || next.parent != null && !(next == previous
				&& next.parent == parent)) throw "A render scope body must produce its reserved, unparented root";
			var existing = next.scopeOwner();
			if (existing == null || existing.disposed || existing.sameSlot(this)) next.setScopeOwner(this);
			if (previous == null) boundary = new ScopeRootBoundary(next);
			else if (next != previous) {
				var currentBoundary = boundary;
				if (currentBoundary == null) boundary = new ScopeRootBoundary(next);
				else currentBoundary.reset(next);
				if (previous.parent != null) previous.parent.replaceChild(previous, next);
				else if (parent != null) parent.insertChild(slot, next);
			} else {
				var currentBoundary = boundary;
				if (currentBoundary == null) boundary = new ScopeRootBoundary(next);
				else currentBoundary.reset(next);
				if (parent != null && next.parent == null) parent.insertChild(slot, next);
			}
			root = next;
			if (previous != null) {
				for (modifier in modifiers) applied.push(modifier.apply(next));
				// Several scopes can forward the same physical body root: each records the new body as its own body built
				// it, with the modifiers of the scopes inside it applied and before its own.
				var ancestor = parentScope;
				while (ancestor != null && (ancestor.root == previous || ancestor.root == next)) {
					if (ancestor.root != next) {
						var ancestorBoundary = ancestor.boundary;
						if (ancestorBoundary == null) ancestor.boundary = new ScopeRootBoundary(next);
						else ancestorBoundary.reset(next);
						ancestor.root = next;
					}
					for (modifier in ancestor.modifiers) ancestor.applied.push(modifier.apply(next));
					ancestor = ancestor.parentScope;
				}
			}
			finishDependencies();
		} catch (error:Dynamic) {
			if (previous != null && parent != null && previous.parent != parent) {
				previous.detach();
				parent.insertChild(slot, previous);
			}
			if (previous != null && root == previous) applySharedModifiers(previous);
			failDependencies();
			throw error;
		}
		// A rerun builds outside the enclosing view, like a patch: a view wrapper that moves nodes after building
		// (TooltipOverlayHost lifts tooltips) must see what the body made, or the new nodes and the ones it moved
		// before would carry one ID. The initial mount runs inside that view's build, which sees it.
		if (previous != null) context.renderScopeRebuilt(next);
	}

	/** What a caller changed on this root by hand, beside its modifiers; null when nothing. */
	@:allow(haxeon.ui.core.BuildContext) function callerChanges():Null<String> {
		var currentRoot = root, currentBoundary = boundary;
		if (currentRoot == null || currentBoundary == null) return null;
		removeApplied();
		var change = currentBoundary.callerChanges(currentRoot);
		for (modifier in modifiers) applied.push(modifier.apply(currentRoot));
		return change;
	}

	/** The style the body gave `node`: under the callers' modifiers when it is this scope's root. */
	@:allow(haxeon.ui.core.StyleBinding) function bodyStyle(node:RenderNode):haxeon.ui.NodeStyle {
		var currentBoundary = boundary;
		return node == root && currentBoundary != null ? currentBoundary.style : node.layout.style;
	}

	/**
	 * Gives `node` the style `style` as its body's own, as the body's style binding does. On this scope's root, the
	 * callers' modifiers are taken off and applied again on top of it, and each scope forwarding the root records it as
	 * what its body built, so it is no caller's change.
	 */
	@:allow(haxeon.ui.core.StyleBinding) function restyleBody(node:RenderNode, style:haxeon.ui.NodeStyle):Void {
		if (node != root) {
			node.layout.style = style;
			return;
		}
		removeSharedModifiers(this, node);
		node.layout.style = style;
		var scope:Null<RenderScope> = this;
		while (scope != null && scope.root == node) {
			var scopeBoundary = scope.boundary;
			if (scopeBoundary != null) scopeBoundary.style = node.layout.style;
			for (modifier in scope.modifiers) scope.applied.push(modifier.apply(node));
			scope = scope.parentScope;
		}
	}

	@:allow(haxeon.ui.core.BuildContext) function hasModifier():Bool return modifiers.length > 0;

	/** Replaces the callers' modifiers with the direct caller's `next`, keeping the body. */
	@:allow(haxeon.ui.core.BuildContext) function setModifier(next:Null<RootModifier>):Void {
		removeApplied();
		modifiers.truncate(0);
		if (next != null) addModifier(next);
	}

	/** Adds the modifier of a caller further out, applied after the ones before it. */
	@:allow(haxeon.ui.core.BuildContext) function addModifier(next:RootModifier):Void {
		modifiers.push(next);
		if (root != null) applied.push(next.apply(root));
	}

	/** Takes the applied modifiers off, the last applied first. */
	function removeApplied():Void {
		var index = applied.length;
		while (index > 0) applied[--index].remove();
		applied.truncate(0);
	}

	static function removeSharedModifiers(scope:RenderScope, shared:RenderNode):Void {
		var outer = scope.parentScope;
		if (outer != null && outer.root == shared) removeSharedModifiers(outer, shared);
		scope.removeApplied();
	}

	/** This scope's modifiers, then each forwarding ancestor's, as their builds applied them. */
	function applySharedModifiers(node:RenderNode):Void {
		var scope:Null<RenderScope> = this;
		while (scope != null && scope.root == node) {
			for (modifier in scope.modifiers) scope.applied.push(modifier.apply(node));
			scope = scope.parentScope;
		}
	}

	override public function onMaybeStale():Void {
		requestRun();
	}

	override public function onInvalidated():Void {
		requestRun();
	}

	function requestRun():Void {
		if (disposed || pending) return;
		pending = true;
		context.requestBindingFrame();
	}

	/** Keeps the body for a parent run that described this component with equal inputs, under its context. */
	@:allow(haxeon.ui.core.BuildContext) function keep(description:View, scope:KeyScope,
			parent:Null<ComputedStyle>, text:Array<ResolvedTextStyle>):Void {
		latest = description;
		capturedScope = scope;
		capturedParent = parent;
		capturedText = text;
	}

	public function dispose():Void {
		if (disposed) return;
		disposed = true;
		pending = false;
		context.forgetScope(this);
		context.stateStore.releaseScope(this);
		clearDependencies();
	}

	/** Cached alternatives remain resources of their parent while temporarily absent from its visible root. */
	public function retainedByParent():Bool {
		var ancestor = parentScope;
		while (ancestor != null) {
			if (!ancestor.disposed && context.stateStore.ownsResource(ResourceId.scope(ancestor.resourceId),
				ResourceId.scope(resourceId))) return true;
			ancestor = ancestor.parentScope;
		}
		return false;
	}

	/** A parent rerun may remove this body before its pending work is visited. */
	public function attached(submittedRoot:Null<RenderNode>):Bool {
		var currentRoot = root;
		return !disposed && currentRoot != null && context.attachedToRoot(currentRoot, submittedRoot);
	}
}

/** A component's actual body root carries its native owner; ordinary descendants carry no owner field. */
internal class ScopeRootNode extends RenderNode {
	var owner:RenderScope;

	public function new(id:WidgetId, kind:LayoutVisualKind, style:Null<LayoutStyle>, owner:RenderScope) {
		super(id, kind, style);
		this.owner = owner;
	}

	override public function scopeOwner():Null<RenderScope> return owner;
	override public function setScopeOwner(owner:RenderScope):Void this.owner = owner;
}

/** Live text keeps its submitted-value bookkeeping when it is also a component's body root. */
internal class ScopeTextRootNode extends LiveTextNode {
	var owner:RenderScope;

	public function new(id:WidgetId, style:haxeon.ui.NodeStyle, value:String, owner:RenderScope) {
		super(id, style, value);
		this.owner = owner;
	}

	override public function scopeOwner():Null<RenderScope> return owner;
	override public function setScopeOwner(owner:RenderScope):Void this.owner = owner;
}

/** A component instance lifetime, independent of its widget identity. */
internal abstract ScopeResourceId(Int) {
	@:allow(haxeon.ui.core.StateStore) @:allow(haxeon.ui.core.ResourceId) inline function new(value:Int) this = value;

	public var rawValue(get, never):Int;

	inline function get_rawValue():Int
		return this;
}
