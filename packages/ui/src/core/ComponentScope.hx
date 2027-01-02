package haxeon.ui.core;

import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.BuildContext.SelectionScope;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier.AppliedModifier;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.ComputedStyle;
import haxeon.ui.style.StyleScope;
import std.reactive.ReactiveDependencySet;

import haxeon.ui.core.Key;
import haxeon.ui.core.LiveTextBinding.LiveTextNode;
import haxeon.ui.core.NodeId;
/** A structural computation whose identity is its actual body root. */
internal class ComponentScope extends ReactiveDependencySet implements Disposable {
	public private(set) var root:Null<RenderNode> = null;
	/** One superseded body root of this exact `(owner, id)` wiped and kept for the next rerun/remount. */
	@:allow(haxeon.ui.core.BuildContext) var spareRoot:Null<ScopeRootNode> = null;

	// Lazily allocated when boundary checking is enabled or a caller modifier is applied.
	var boundary:Null<ScopeRootBoundary> = null;
	@:allow(haxeon.ui.core.BuildContext) var parentScope:Null<ComponentScope>;

	/** The body run that last placed this scope's component: a second placement in that run is a duplicate path. */
	@:allow(haxeon.ui.core.BuildContext) var placedRun = -1;

	/** True while this scope is actively executing its body, preventing re-entrant in-place remounts. */
	@:allow(haxeon.ui.core.BuildContext) var refreshing = false;

	/**
	 * The description whose body is mounted: its reads are this scope's subscriptions. Kept for an equal description, its
	 * handlers take that one's callbacks (`Handler`), so it stays the current one.
	 */
	public private(set) var component:ScopedView;

	public private(set) var capturedSlot:Slot;
	public private(set) var capturedParent:Null<ComputedStyle>;
	/** The scoped sheets the body builds under. */
	public private(set) var capturedSheets:Null<StyleScope>;

	/** The enclosing selection scope the body builds under. */
	public private(set) var capturedSelectionScope:Null<SelectionScope>;

	/** The style revision and viewport the body last ran with: a parent's equal description reuses it only under these. */
	@:allow(haxeon.ui.core.BuildContext) var builtStyleRevision:Int = 0;

	@:allow(haxeon.ui.core.BuildContext) var builtWidth:Float = 0.0;
	@:allow(haxeon.ui.core.BuildContext) var builtHeight:Float = 0.0;

	@:allow(haxeon.ui.core.BuildContext) var mounted:Bool = true;

	public private(set) var disposed:Bool = false;
	public private(set) var pending:Bool = false;
	/** Set by `forceRun`: the next run happens whether or not what the body read changed. */
	var forced:Bool = false;
	@:allow(haxeon.ui.core.BuildContext) var queued:Bool = false;

	/**
	 * What callers add to the root, applied in order after each body run; `applied` takes them off again. The first is
	 * the direct caller's; a plain view that returns this root unchanged, such as a wrapper, adds its caller's after it.
	 */
	static final NoModifiers:Array<RootModifier> = [];
	static final NoApplied:Array<AppliedModifier> = [];
	var modifiers:Array<RootModifier> = NoModifiers;
	var applied:Array<AppliedModifier> = NoApplied;

	public function new(public final resourceId:ScopeResourceId,
			public final identityId:Int,
			final context:BuildContext,
			component:ScopedView,
			slot:Slot,
			parent:Null<ComputedStyle>,
			sheets:Null<StyleScope>,
			selection:Null<SelectionScope>) {
		super();
		if (resourceId.rawValue <= 0 || identityId <= 0 || context == null
			|| component == null) {
			throw Exception("A render scope requires an identity, lifetime, context and component");
		}
		this.component = component;
		capturedSlot = slot;
		capturedParent = parent;
		capturedSheets = sheets;
		capturedSelectionScope = selection;
	}

	/** Caller-added overlays belong to the caller, rather than this body's interaction reads. */
	@:allow(ButtonTests)
	public function owns(node:RenderNode):Bool {
		var currentRoot = root;
		if (disposed || currentRoot == null) return false;
		var tracked = boundary;
		if (tracked != null) return tracked.owns(node);
		for (declared in currentRoot.children) {
			if (declared == node) return true;
			var owner = declared.scopeOwner();
			if (owner != null && owner.currentRoot(declared) == node) return true;
		}
		return false;
	}

	function syncBoundary(node:RenderNode):Void {
		var tracked = boundary;
		if (tracked != null) tracked.reset(node);
		else if (context.tracksScopeBoundaries) boundary = ScopeRootBoundary(node);
	}

	function replaceBoundaryChild(previous:RenderNode, next:RenderNode):Void {
		var tracked = boundary;
		tracked?.replaceChild(previous, next);
	}

	/** Logical identity belongs to the store and scoped ID, without a separate identity-holder object. */
	public function sameSlot(other:ComponentScope):Bool return context.stateStore == other.context.stateStore
		&& identityId == other.identityId;

	/** Old body references resolve through their logical native owners, never a global numeric-ID redirect. */
	public function currentRoot(previous:RenderNode):RenderNode {
		if (context.isBuildingRoot(previous)) return previous;
		var owner:Null<ComponentScope> = this;
		while (owner != null) {
			var current = owner.root;
			if (current == null) break;
			if (current != previous) return current;
			owner = owner.parentScope;
			// Only forwarding scopes share this identity. An unchanged child must not resolve
			// to a physically different ancestor's root.
			if (owner != null && (owner.root == null || !owner.root.id.equals(previous.id))) break;
		}
		return previous;
	}

	/** Checks derived inputs before running; unchanged inputs leave the tree untouched. */
	public function mount(rootId:NodeId):Void {
		if (root != null || rootId == null) throw Exception("A native scope mounts one initial body");
		refreshBody(rootId);
	}

	/**
	 * Rebuilds this mounted scope in place for a new parent description or context, reusing its scope object,
	 * dependency edges, boundary, and owned-state storage. Rolls back to the prior body on error.
	 */
	@:allow(haxeon.ui.core.BuildContext)
	function remount(rootId:NodeId, nextComponent:ScopedView, nextSlot:Slot, nextParent:Null<ComputedStyle>,
			nextSheets:Null<StyleScope>, nextSelection:Null<SelectionScope>,
			nextParentScope:Null<ComponentScope>, run:Int, modifier:Null<RootModifier>):RenderNode {
		var oldComponent = component;
		var oldSlot = capturedSlot;
		var oldParent = capturedParent;
		var oldSheets = capturedSheets;
		var oldSelection = capturedSelectionScope;
		var oldParentScope = parentScope;
		var oldPlacedRun = placedRun;
		var oldMounted = mounted;
		var oldPending = pending;
		var oldForced = forced;
		var oldRoot = root;
		component = nextComponent;
		capturedSlot = nextSlot;
		capturedParent = nextParent;
		capturedSheets = nextSheets;
		capturedSelectionScope = nextSelection;
		parentScope = nextParentScope;
		placedRun = run;
		mounted = true;
		pending = false;
		forced = false;
		refreshing = true;
		beginDependencies();
		try {
			var next = context.buildComponentScope(this, rootId, true);
			if (next == null || (!next.id.equals(rootId) && !context.isFrameRoot(this))
				|| (next.parent != null && !(oldRoot != null && next == oldRoot && next.parent == oldRoot.parent))) {
				throw Exception("A render scope body must produce its reserved, unparented root");
			}
			var existing = next.scopeOwner();
			if ((existing == null || existing.disposed || existing.sameSlot(this))
				&& (next.canOwnScope() || !context.isFrameRoot(this))) {
				next.setScopeOwner(this);
			}
			if (oldRoot != null && next == oldRoot) {
				if (hasModifier()) {
					if (context.wasSubmitted(oldRoot)) context.recordPrior(oldRoot);
					removeApplied();
				}
				if (next.parent != null) next.detach();
				if (modifiers.length > 0) modifiers.truncate(0);
			} else {
				// Leave `oldRoot` untouched as the TreeDiff prior; drop our modifier lists for the new root.
				if (modifiers.length > 0) modifiers.truncate(0);
				if (applied.length > 0) applied.truncate(0);
			}
			root = next;
			syncBoundary(next);
			if (modifier != null) addModifier(modifier);
			if (oldRoot != null && oldRoot.id.value != next.id.value) context.forgetMountedScopeRoot(oldRoot);
			finishDependencies();
			refreshing = false;
			return next;
		} catch (error:Exception) {
			refreshing = false;
			component = oldComponent;
			capturedSlot = oldSlot;
			capturedParent = oldParent;
			capturedSheets = oldSheets;
			capturedSelectionScope = oldSelection;
			parentScope = oldParentScope;
			placedRun = oldPlacedRun;
			mounted = oldMounted;
			pending = oldPending;
			forced = oldForced;
			root = oldRoot;
			failDependencies();
			throw error;
		}
	}

	public function refresh():Void {
		if (root == null) throw Exception("A native scope must be mounted before refresh");
		refreshBody(root.id);
	}

	function refreshBody(rootId:NodeId):Void {
		pending = false;
		if (disposed) return;
		pending = true;
		try {
			if (!dirty && !forced) {
				pending = false;
				return;
			}
		} catch (error:Exception) {
			pending = false;
			throw error;
		}
		pending = false;
		forced = false;
		var previous = root;
		var parent = previous?.parent;
		var slot = previous == null || parent == null ? -1 : parent.children.indexOf(previous);
		// The body builds a fresh root: take the caller's modifiers off the old one, outermost first, so what moves to
		// the new root is only what earlier callers added by hand.
		if (previous != null) removeSharedModifiers(this, previous);
		refreshing = true;
		beginDependencies();
		try {
			if (previous != null) context.beforeComponentScopeChange(this, previous);
			var next = context.buildComponentScope(this, rootId, previous == null);
			// The frame's root may be any view, whose root takes whatever ID it builds.
			if (next == null || (!next.id.equals(rootId) && !context.isFrameRoot(this)) || (next.parent != null
				&& !(next == previous && next.parent == parent))) {
				throw Exception("A render scope body must produce its reserved, unparented root");
			}
			var existing = next.scopeOwner();
			// The frame's root may be built by a plain view, as an ordinary node; nothing resolves the top through an owner.
			if ((existing == null || existing.disposed || existing.sameSlot(this))
				&& (next.canOwnScope() || !context.isFrameRoot(this))) {
				next.setScopeOwner(this);
			}
			syncBoundary(next);
			if (previous != null) {
				if (next != previous) {
					if (previous.parent != null) previous.parent.replaceChild(previous, next);
					else parent?.insertChild(slot, next);
					if (parent != null) {
						var parentOwner = parent.scopeOwner();
						while (parentOwner != null && parentOwner.root == parent) {
							parentOwner.replaceBoundaryChild(previous, next);
							parentOwner = parentOwner.parentScope;
						}
					}
				} else if (parent != null && next.parent == null) {
					parent.insertChild(slot, next);
				}
			}
			root = next;
			if (previous != null) {
				for (modifier in modifiers) applied.push(modifier.apply(next));
				// Several scopes can forward the same physical body root: each records the new body as its own body built
				// it, with the modifiers of the scopes inside it applied and before its own.
				var ancestor = parentScope;
				while (ancestor != null && (ancestor.root == previous || ancestor.root == next)) {
					if (ancestor.root != next) {
						ancestor.syncBoundary(next);
						ancestor.root = next;
					}
					for (modifier in ancestor.modifiers) ancestor.applied.push(modifier.apply(next));
					ancestor = ancestor.parentScope;
				}
			}
			finishDependencies();
			refreshing = false;
		} catch (error:Exception) {
			refreshing = false;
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
		var rebuilt = root;
		if (previous != null && rebuilt != null) context.componentScopeRebuilt(rebuilt);
	}

	/**
	 * What a caller changed on this root by hand, beside its modifiers and those of the scopes forwarding it, whose callers
	 * are this body's callers too; null when nothing.
	 */
	@:allow(haxeon.ui.core.BuildContext) function callerChanges():Null<String> {
		var currentRoot = root;
		var tracked = boundary;
		if (currentRoot == null || tracked == null) return null;
		removeSharedModifiers(this, currentRoot);
		var change = tracked.callerChanges(currentRoot);
		applySharedModifiers(currentRoot);
		return change;
	}

	/** The style the body gave `node`: under the callers' modifiers when it is this scope's root. */
	@:allow(haxeon.ui.core.StyleBinding) function bodyStyle(node:RenderNode):haxeon.ui.NodeStyle {
		var tracked = boundary;
		return node == root && tracked != null ? tracked.style : node.storedStyle;
	}

	/**
	 * Gives `node` the style `style` as its body's own, as the body's style binding does. On this scope's root, the
	 * callers' modifiers are taken off and applied again on top of it, and each scope forwarding the root records it as
	 * what its body built, so it is no caller's change.
	 */
	@:allow(haxeon.ui.core.StyleBinding) function restyleBody(node:RenderNode, style:haxeon.ui.NodeStyle):Void {
		if (node != root) {
			node.style = style;
			return;
		}
		removeSharedModifiers(this, node);
		node.style = style;
		var scope:Null<ComponentScope> = this;
		while (scope != null && scope.root == node) {
			var tracked = scope.boundary;
			if (tracked != null) tracked.style = node.storedStyle;
			for (modifier in scope.modifiers) scope.applied.push(modifier.apply(node));
			scope = scope.parentScope;
		}
	}

	/** The semantics `node` has from its body: on this scope's root, without what the callers' modifiers give it. */
	@:allow(haxeon.ui.core.LiveTextBinding) @:allow(haxeon.ui.core.SemanticsLabelBinding)
	function bodySemantics(node:RenderNode):Null<Semantics> {
		var tracked = boundary;
		return node == root && tracked != null ? tracked.semantics : node.semantics;
	}

	/**
	 * Gives `node` the semantics `semantics` as its body's own, as the body's label bindings do. On this scope's root, as
	 * in `restyleBody`, the callers' modifiers are taken off and applied again on top of them, and each scope forwarding
	 * the root records them as what its body built, so they are no caller's change.
	 */
	@:allow(haxeon.ui.core.LiveTextBinding) @:allow(haxeon.ui.core.SemanticsLabelBinding)
	function describeBody(node:RenderNode, semantics:Semantics):Void {
		if (node != root) {
			node.semantics = semantics;
			return;
		}
		removeSharedModifiers(this, node);
		node.semantics = semantics;
		var scope:Null<ComponentScope> = this;
		while (scope != null && scope.root == node) {
			var tracked = scope.boundary;
			if (tracked != null) tracked.semantics = node.semantics;
			for (modifier in scope.modifiers) scope.applied.push(modifier.apply(node));
			scope = scope.parentScope;
		}
	}

	@:allow(haxeon.ui.core.BuildContext) function hasModifier():Bool return modifiers.length > 0;

	/** Replaces the callers' modifiers with the direct caller's `next`, keeping the body. */
	@:allow(haxeon.ui.core.BuildContext) function setModifier(next:Null<RootModifier>):Void {
		removeApplied();
		if (modifiers.length > 0) modifiers.truncate(0);
		if (next != null) addModifier(next);
	}

	/** Adds the modifier of a caller further out, applied after the ones before it. */
	@:allow(haxeon.ui.core.BuildContext) function addModifier(next:RootModifier):Void {
		if (boundary == null && root != null) boundary = ScopeRootBoundary(root);
		if (modifiers == NoModifiers) {
			modifiers = [];
			applied = [];
		}
		modifiers.push(next);
		if (root != null) applied.push(next.apply(root));
	}

	/** Takes the applied modifiers off, the last applied first. */
	function removeApplied():Void {
		var index = applied.length;
		if (index == 0) return;
		while (index > 0) applied[--index].remove();
		applied.truncate(0);
	}

	static function removeSharedModifiers(scope:ComponentScope, shared:RenderNode):Void {
		var outer = scope.parentScope;
		if (outer != null && outer.root == shared) removeSharedModifiers(outer, shared);
		scope.removeApplied();
	}

	/** This scope's modifiers, then each forwarding ancestor's, as their builds applied them. */
	function applySharedModifiers(node:RenderNode):Void {
		var scope:Null<ComponentScope> = this;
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

	/** Runs the body again at this frame's flush whether or not what it read changed. */
	@:allow(haxeon.ui.core.BuildContext) function forceRun():Void {
		if (disposed) return;
		forced = true;
		pending = true;
		context.queueScope(this);
	}

	function requestRun():Void {
		if (disposed || pending) return;
		pending = true;
		context.scheduleScope(this);
	}

	/** Keeps the body for a parent run that described this component with equal inputs, under its context. */
	@:allow(haxeon.ui.core.BuildContext) function keep(slot:Slot, parent:Null<ComputedStyle>,
			sheets:Null<StyleScope>, selection:Null<SelectionScope>):Void {
		capturedSlot = slot;
		capturedParent = parent;
		capturedSheets = sheets;
		capturedSelectionScope = selection;
	}

	public function dispose():Void {
		if (disposed) return;
		disposed = true;
		pending = false;
		spareRoot = null;
		context.forgetScope(this);
		context.stateStore.releaseScope(this);
		clearDependencies();
	}

	/** Cached alternatives remain resources of their parent while temporarily absent from its visible root. */
	public function retainedByParent():Bool {
		var ancestor = parentScope;
		while (ancestor != null) {
			if (!ancestor.disposed && context.stateStore.ownsResource(ResourceId.scope(ancestor.resourceId),
				ResourceId.scope(resourceId))) {
				return true;
			}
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
	var owner:Null<ComponentScope>;

	public function new(id:NodeId, kind:LayoutVisualKind, style:Null<LayoutStyle>, owner:ComponentScope,
			?resolved:haxeon.ui.NodeStyle) {
		super(id, kind, style, resolved);
		this.owner = owner;
		mayContainScope = true;
	}

	override public function scopeOwner():Null<ComponentScope> return owner;
	override public function setScopeOwner(owner:ComponentScope):Void this.owner = owner;
	override function canOwnScope():Bool return true;
	override function reuseKind():Int return 2;

	@:allow(haxeon.ui.core)
	override function resetForPool(context:BuildContext):Void {
		// ScopeRootNode is pooled exclusively on its own ComponentScope (`spareRoot`), so `owner`, `id`, and
		// `nodeId` stay intact for any `currentRoot(root)` or identity checks while all child/handler/style refs
		// are wiped cleanly.
		super.resetForPool(context);
		mayContainScope = true;
	}

	@:allow(haxeon.ui.core)
	function reuseAsScopeRoot(id:NodeId, kind:LayoutVisualKind, box:haxeon.ui.NodeStyle.NodeStyleBox,
			owner:ComponentScope):Void {
		reuse(id, kind, box);
		this.owner = owner;
		mayContainScope = true;
	}
}

/** Live text keeps its submitted-value bookkeeping when it is also a component's body root. */
internal class ScopeTextRootNode extends LiveTextNode {

	public function new(id:NodeId, style:haxeon.ui.core.RenderNode.NodeStyleBox, value:String,
			var owner:ComponentScope) {
		super(id, style, value);
		mayContainScope = true;
	}

	override public function scopeOwner():Null<ComponentScope> return owner;
	override public function setScopeOwner(owner:ComponentScope):Void this.owner = owner;
	override function canOwnScope():Bool return true;
}

/** A component instance lifetime, independent of its widget identity. */
internal abstract ScopeResourceId(Int) {
	@:allow(haxeon.ui.core.StateStore) @:allow(haxeon.ui.core.ResourceId) inline function new(value:Int) this = value;

	public var rawValue:Int {
		inline get return this;
	}

}
