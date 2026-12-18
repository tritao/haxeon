package haxeon.ui.core;

import haxeon.ui.IntNodeMap;

import haxeon.ui.core.Key.WidgetPath;

import haxeon.ui.core.RenderScope;
import haxeon.ui.core.WidgetId;

/** Haxe-owned per-widget state retained while views are rebuilt. */
class StateStore implements Disposable {
	final handles:IntNodeMap<State<Dynamic>> = new IntNodeMap(64);
	/** A native scope is its own lifetime record, rather than a signal-valued state wrapper. */
	final scopes:IntNodeMap<RenderScope> = new IntNodeMap(64);
	// A cached alternative owns its component instances even when their widget IDs match the visible alternative.
	var nextScopeId:Int = 1;
	final retainedWidgetScratch:IdSet = new IdSet(256);

	/** Resource ownership follows the current body, rather than a cache's initial flattened ID list. */
	final ownedStates:IntNodeMap<Array<ResourceId>> = new IntNodeMap(64);

	internal function setOwnedStates(owner:ResourceId, ids:Null<Array<ResourceId>>):Void {
		if (!frameActive) {
			var previous = ownedStates.get(owner.rawValue);
			if (previous != null && previous != ids) {
				if (ids == null || ids.length == 0) {
					for (id in previous) dropped.push(id);
				} else if (previous.length * ids.length <= 64) {
					for (id in previous) if (!includes(ids, id)) dropped.push(id);
				} else {
					seenScratch.clear();
					for (id in ids) seenScratch.add(id.rawValue);
					for (id in previous) if (!seenScratch.has(id.rawValue)) dropped.push(id);
				}
			}
		}
		if (ids == null) ownedStates.remove(owner.rawValue);
		else ownedStates.set(owner.rawValue, ids);
	}

	/**
	 * States a component let go of: its rerun body no longer used them, or the component itself was released. A frame
	 * sweeps these; a tree built by hand (`beginFrame`) sweeps every state its build did not use.
	 */
	final dropped:Array<ResourceId> = [];

	var sweepingDropped:Bool = false;

	static function includes(ids:Null<Array<ResourceId>>, id:ResourceId):Bool {
		if (ids != null) for (index in 0...ids.length) if (ids[index] == id) return true;
		return false;
	}

	/**
	 * Starts the liveness marks of a frame that only reran components, when one of them let go of a state: the mounted
	 * scopes then mark what they still hold, and `endFrame` releases the dropped states none of them did.
	 */
	internal function beginDroppedSweep():Void {
		if (frameActive || dropped.length == 0) return;
		beginFrame();
		sweepingDropped = true;
	}
	internal function ownedStateIds(owner:ResourceId):Null<Array<ResourceId>> return ownedStates.get(owner.rawValue);
	internal function ownsResource(owner:ResourceId,
			child:ResourceId):Bool return includes(ownedStates.get(owner.rawValue),
		child);

	final disposers:IntNodeMap<Void->Void>;
	final paths:IntNodeMap<WidgetPath>;
	/** The IDs in `paths`, oldest first, so a prune can walk them in place instead of snapshotting the map's keys. */
	final pathIds:Array<Int> = [];
	/** The resources released when a frame no longer uses them, walked by index (`IdSet.at`). */
	final managed:IdSet;
	/** Reuse the normal cleanup worklist; nested cleanup gets its own list. */
	final staleScratch:Array<ResourceId> = [];
	var sweeping:Bool = false;
	final frameUsed:IdSet;
	/** Scratch for usedIdsSince, reused so collecting a subtree's states allocates only the result. */
	final seenScratch:IdSet = new IdSet(256);
	final frameUseOrder:Array<ResourceId>;
	var frameUseCount:Int = 0;
	internal var frameGeneration(default, null):Int = 0;
	internal var frameActive(default, null):Bool;

	/** An empty store; `UiContext` makes the one its widgets share. */
	public function new() {
		disposers = new IntNodeMap(32);
		paths = new IntNodeMap(64);
		managed = new IdSet(256);
		frameUsed = new IdSet();
		frameUseOrder = [for (_ in 0...256) new ResourceId(0)];
		frameActive = false;
	}

	@:allow(haxeon.ui.core.BuildContext) function handle<T>(id:WidgetId):State<T> {
		var result = handles.get(id.value);
		if (result == null) throw new Exception('Widget state has not been initialized for ${describe(id)}');
		return cast result;
	}

	/**
	 * The ID for `path`, whose hash is `hash`: the hash's own unless another path holds it, then the next free one, so
	 * state belonging to another scoped path is never aliased.
	 */
	public function resolveWidgetId(hash:Int, path:WidgetPath):WidgetId {
		var value = hash & 0x7fffffff;
		if (value == 0) value = 1;
		while (true) {
			var holder = paths.get(value);
			if (holder == null || holder.samePath(path)) break;
			value = value == 0x7fffffff ? 1 : value + 1;
		}
		var id = new WidgetId(value);
		rememberPath(id, path);
		return id;
	}

	/** Whether the path `id` was made for is recorded. */
	public inline function knowsPath(id:WidgetId):Bool return paths.exists(id.value);

	/** Records the key path `id` was made for: its owner when another path hashes alike, and its name in diagnostics. */
	public function rememberPath(id:WidgetId, path:WidgetPath):Void {
		if (id != null && path != null) {
			var known = paths.get(id.value);
			if (known != path) {
				if (known == null) pathIds.push(id.value);
				paths.set(id.value, path);
			}
		}
	}

	/** Keep diagnostic paths only for mounted nodes or retained application state. */
	public function prunePaths(mounted:IntNodeMap<RenderNode>):Void
		prunePathsWithRetained(mounted, retainedWidgetIds(mounted));

	internal function prunePathsWithRetained(mounted:IntNodeMap<RenderNode>, retained:IdSet):Void {
		var read = 0, write = 0;
		while (read < pathIds.length) {
			var id = pathIds[read++];
			if (!paths.exists(id)) continue;
			if (!mounted.exists(id) && !handles.exists(id) && !retained.has(id)) paths.remove(id);
			else pathIds[write++] = id;
		}
		pathIds.resize(write);
	}

	/**
	 * Gives the widget `id` its state `initial` if it has none yet, and keeps its state for this frame. Throws without
	 * an id.
	 */
	public function initialize<T>(id:WidgetId, initial:T):Void {
		if (id == null) throw new Exception("State requires a widget ID");
		if (!handles.exists(id.value)) handles.set(id.value, new State<T>(this, id, initial));
		markUsed(id);
	}

	/** Reserve one native instance lifetime before its body captures descendant resource usage. */
	internal function beginScope():ScopeResourceId {
		var id = new ScopeResourceId(nextScopeId);
		while (scopes.exists(id.rawValue) || frameUsed.has(ResourceId.scope(id).rawValue)) {
			nextScopeId = nextScopeId == 0x7fffffff ? 1 : nextScopeId + 1;
			id = new ScopeResourceId(nextScopeId);
		}
		nextScopeId = nextScopeId == 0x7fffffff ? 1 : nextScopeId + 1;
		markUsedResource(ResourceId.scope(id));
		return id;
	}

	/** Borrowed membership for one key-cache prune, including hidden native bodies. */
	@:allow(haxeon.ui.core.BuildContext) function retainedWidgetIds(mounted:IntNodeMap<RenderNode>):IdSet {
		retainedWidgetScratch.clear();
		for (index in 0...managed.count()) {
			var id = new ResourceId(managed.at(index));
			var owner = id.isScope() ? scopes.get(id.scopeId().rawValue) : null;
			if (owner == null || owner.disposed) continue;
			retainedWidgetScratch.add(owner.identityId);
			var ownerRoot = owner.root;
			if (ownerRoot != null && mounted.get(ownerRoot.id.value) != ownerRoot) retainBodyWidgetIds(ownerRoot,
				mounted);
		}
		return retainedWidgetScratch;
	}

	function retainBodyWidgetIds(node:RenderNode, mounted:IntNodeMap<RenderNode>):Void {
		if (!mounted.exists(node.id.value)) retainedWidgetScratch.add(node.id.value);
		for (child in node.children) retainBodyWidgetIds(child, mounted);
	}

	internal function scopeOwner(id:ScopeResourceId):Null<RenderScope> return scopes.get(id.rawValue);

	/** Install one instance owner; cached instances with the same widget identity remain independent. */
	internal function installScope(owner:RenderScope):Void {
		var id = owner.resourceId;
		var previous = scopes.get(id.rawValue);
		if (previous != null && previous != owner) throw new Exception("Native scope resource already has an owner");
		scopes.set(id.rawValue, owner);
		var resource = ResourceId.scope(id);
		managed.add(resource.rawValue);
	}

	/** Releases a component's record now, outside any sweep. */
	internal function releaseScope(owner:RenderScope):Void {
		var id = owner.resourceId, current = scopes.get(id.rawValue);
		if (current != null && current != owner) return;
		scopes.remove(id.rawValue);
		var resource = ResourceId.scope(id);
		var owned = ownedStates.get(resource.rawValue);
		if (owned != null && (!frameActive || sweepingDropped)) for (child in owned) dropped.push(child);
		ownedStates.remove(resource.rawValue);
		managed.remove(resource.rawValue);
	}

	/** Starts liveness tracking for resource-backed widget state. */
	public function beginFrame():Void {
		frameGeneration++;
		frameUsed.clear();
		frameUseCount = 0;
		frameActive = true;
	}

	/** Returns a marker for state usage captured during the current frame. */
	public function usageMarker():Int return frameUseCount;

	/** Returns state IDs first touched after a usage marker. */
	internal function usedIdsSince(marker:Int, ?previous:Array<ResourceId>):Array<ResourceId> {
		var start = marker < 0 ? 0 : marker > frameUseCount ? frameUseCount : marker;
		var count = 0, same = previous != null;
		seenScratch.clear();
		for (index in start...frameUseCount) {
			var id = frameUseOrder[index];
			if (!seenScratch.add(id.rawValue)) continue;
			if (previous == null || count >= previous.length || previous[count] != id) same = false;
			count++;
		}
		if (previous != null && same && previous.length == count) return previous;
		var result:Array<ResourceId> = [];
		result.resize(count);
		for (index in 0...count) result[index] = new ResourceId(seenScratch.at(index));
		return result;
	}

	/**
	 * The states the scope `id` owns, and those that what it owns owns in turn: what a component's mount holds once its
	 * scope is gone, as a live-edit release drops it.
	 */
	internal function heldStates(id:ScopeResourceId):Array<ResourceId> {
		var held:Array<ResourceId> = [];
		seenScratch.clear();
		collectHeld(ResourceId.scope(id), held);
		return held;
	}

	function collectHeld(owner:ResourceId, held:Array<ResourceId>):Void {
		var children = ownedStates.get(owner.rawValue);
		if (children != null) for (child in children) if (seenScratch.add(child.rawValue)) {
			if (!child.isScope() && handles.exists(child.payload())) held.push(child);
			collectHeld(child, held);
		}
	}

	/** Whether any of the states `ids` names still exists. */
	internal function holdsAny(ids:Array<ResourceId>):Bool {
		for (id in ids) if (!id.isScope() && handles.exists(id.payload())) return true;
		return false;
	}

	/** Finish an independently retained build without copying its state reads into its enclosing cache. */
	var usageCaptures:Int = 0;
	internal function beginUsage():Int {
		usageCaptures++;
		return frameUseCount;
	}
	internal function finishUsage(marker:Int):Void {
		frameUseCount = marker;
		usageCaptures--;
	}

	/** Keeps the resources `ids` names, and what they own, for the current frame. */
	internal function retain(ids:Array<ResourceId>, recordUsage:Bool = true):Void {
		if (ids == null) return;
		for (id in ids) retainResource(id, recordUsage);
	}

	/**
	 * Keeps the resource `id`, and what it owns, for the current frame; with `recordUsage`, also as a resource of the
	 * body building now.
	 */
	internal function retainResource(id:ResourceId, recordUsage:Bool = true):Void {
		if (!(id.isScope() ? scopes.exists(id.scopeId().rawValue) : handles.exists(id.payload()))) return;
		if (frameActive) frameUsed.add(id.rawValue);
		if (recordUsage && (frameActive || usageCaptures > 0)) appendUsage(id);
		var children = ownedStates.get(id.rawValue);
		if (children != null) retain(children, false);
	}

	/** Marks an initialized state as used by the current render tree. */
	public function touch(id:WidgetId):Void {
		if (id == null || !contains(id)) throw new Exception("Widget state has not been initialized");
		markUsed(id);
		var children = ownedStates.get(ResourceId.widget(id).rawValue);
		if (children != null) retain(children, false);
	}

	internal function touchScope(id:ScopeResourceId):Void {
		if (!scopes.exists(id.rawValue)) throw new Exception("Native scope has not been initialized");
		var resource = ResourceId.scope(id);
		markUsedResource(resource);
		var children = ownedStates.get(resource.rawValue);
		if (children != null) retain(children, false);
	}

	@:allow(haxeon.ui.core.State) function check(id:WidgetId):Void {
		if (id == null || !handles.exists(id.value))
			throw new Exception('Widget state has not been initialized for ${describe(id)}');
	}

	/** Releases resource-backed state that was absent from the completed tree. */
	public function endFrame():Void {
		if (!frameActive) return;
		var nested = sweeping;
		var stale:Array<ResourceId> = nested ? [] : staleScratch;
		stale.truncate(0);
		sweeping = true;
		var failure:Null<Exception> = null;
		if (sweepingDropped) {
			// Releasing a dropped scope drops what it owned in turn.
			while (dropped.length > 0) {
				stale.truncate(0);
				for (id in dropped) {
					var raw = id.rawValue;
					if (managed.has(raw) && !frameUsed.has(raw)) {
						frameUsed.add(raw);
						stale.push(id);
					}
				}
				dropped.truncate(0);
				var error = release(stale);
				if (failure == null) failure = error;
			}
			sweepingDropped = false;
		} else {
			for (index in 0...managed.count()) {
				var id = managed.at(index);
				if (!frameUsed.has(id)) stale.push(new ResourceId(id));
			}
			failure = release(stale);
			dropped.truncate(0);
		}
		stale.truncate(0);
		sweeping = nested;
		frameUsed.clear();
		frameUseCount = 0;
		frameActive = false;
		if (failure != null) throw failure;
	}

	/** Disposes the states and scopes `stale` names, and forgets them; the first failure, after releasing them all. */
	function release(stale:Array<ResourceId>):Null<Exception> {
		var failure:Null<Exception> = null;
		for (id in stale) {
			try {
				if (id.isScope()) {
					var owner = scopes.get(id.scopeId().rawValue);
					if (owner != null) owner.dispose();
				} else {
					var disposer = disposers.get(id.payload());
					if (disposer != null) disposer();
				}
			} catch (error:Exception) {
				if (failure == null) failure = error;
			}
			managed.remove(id.rawValue);
			if (id.isScope()) scopes.remove(id.scopeId().rawValue);
			else {
				disposers.remove(id.payload());
				handles.remove(id.payload());
			}
			ownedStates.remove(id.rawValue);
		}
		return failure;
	}

	/** Whether the widget `id` has state. */
	public function contains(id:WidgetId):Bool return id != null && handles.exists(id.value);

	/** Whether the widget whose ID is `value` has state. */
	public inline function containsValue(value:Int):Bool return handles.exists(value);

	/** Lets each state value that keeps a build's callbacks go of them (`BuildCallbacks`), for a release. */
	internal function releaseBuildCallbacks():Void {
		handles.forEachValue(state -> {
			var value:Dynamic = state.value;
			if (value is BuildCallbacks)(cast value:BuildCallbacks).releaseBuild();
		});
	}

	/** Bounded-run diagnostics for detecting retained widget state growth. */
	public function diagnosticCounts():{values:Int, paths:Int, resources:Int} return {
		values: handles.size() + scopes.size(),
		paths: paths.size(),
		resources: managed.count()
	};

	/** The widget `id` and the key path that names it, for diagnostics. */
	public function describe(id:WidgetId):String {
		if (id == null) return "null";
		var path = paths.get(id.value);
		return path == null ? '${id.value}' : id.value + " (" + path.toString() + ")";
	}

	/** Registers one native-resource cleanup callback for persistent widget state. */
	public function onDispose(id:WidgetId, @:escaping disposer:Void->Void):Void {
		if (id == null || disposer == null || !handles.exists(id.value)
			|| disposers.exists(id.value))
			throw new Exception("State disposal requires initialized state and one callback per widget ID");
		disposers.set(id.value, disposer);
	}

	/** Enables per-frame liveness cleanup for widget state without registering a disposer callback. */
	public function trackUnmount(id:WidgetId):Void {
		if (id == null || !handles.exists(id.value)) throw new Exception("State tracking requires initialized state");
		managed.add(ResourceId.widget(id).rawValue);
	}

	/** Registers a resource cleanup callback and enables per-frame liveness cleanup. */
	public function onUnmount(id:WidgetId, @:escaping disposer:Void->Void):Void {
		onDispose(id, disposer);
		managed.add(ResourceId.widget(id).rawValue);
	}

	/** Releases registered widget resources and clears the store. */
	public function dispose():Void {
		var nested = sweeping;
		sweeping = true;
		var failure:Null<Exception> = null;
		// Disposing a scope takes it out of `managed`, so the walk is over a copy.
		var ids:Array<Int> = [];
		managed.copyTo(ids);
		for (raw in ids) {
			var id = new ResourceId(raw);
			var owner = id.isScope() ? scopes.get(id.scopeId().rawValue) : null;
			try {
				if (owner != null) owner.dispose();
			} catch (error:Exception) {
				if (failure == null) failure = error;
			}
		}
		disposers.forEachValue(disposer -> {
			try {
				disposer();
			} catch (error:Exception) {
				if (failure == null) failure = error;
			}
		});
		disposers.clear();
		managed.clear();
		frameUsed.clear();
		frameUseCount = 0;
		usageCaptures = 0;
		frameActive = false;
		dropped.truncate(0);
		sweepingDropped = false;
		retainedWidgetScratch.clear();
		seenScratch.clear();
		handles.clear();
		scopes.clear();
		ownedStates.clear();
		paths.clear();
		pathIds.truncate(0);
		sweeping = nested;
		if (failure != null) throw failure;
	}

	/** Logical length is independent of capacity, including nested usage captures. */
	function appendUsage(id:ResourceId):Void {
		if (frameUseCount == frameUseOrder.length) frameUseOrder.resize(frameUseOrder.length * 2);
		frameUseOrder[frameUseCount++] = id;
	}

	function markUsed(id:WidgetId):Void markUsedResource(ResourceId.widget(id));

	function markUsedResource(id:ResourceId):Void {
		if (frameActive) frameUsed.add(id.rawValue);
		if (frameActive || usageCaptures > 0) appendUsage(id);
	}
}
