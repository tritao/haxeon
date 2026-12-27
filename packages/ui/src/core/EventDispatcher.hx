package haxeon.ui.core;

import haxeon.ui.IntNodeMap;

import haxeon.ui.core.RenderNode.CursorShape as UiCursorShape;
import haxeon.ui.style.StyleState;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitTypes;
import haxeon.platform.app.PlatformClock;
import haxeon.ui.core.Command;
import haxeon.ui.core.UiEvent;

/** Capture/target/bubble dispatch with per-pointer hover and pointer capture.
 * Focus, blur and focus-lost capture root to target, then dispatch once at the target without bubbling. */
class EventDispatcher {
	var root:Null<RenderNode>;
	var nodesById:Null<IntNodeMap<RenderNode>>;
	final interactionStates:InteractionStateStore;
	var commandRegistry:Null<CommandRegistry>;
	var commandContext:Null<CommandContext>;
	var hoverPaths:Map<Int, Array<RenderNode>>;
	final pointerLocations:Array<PointerLocation>;
	final pressedIds:Map<Int, NodeId>;
	final capturedIds:Map<Int, NodeId>;
	final nativeCapturedIds:Map<Int, Bool>;
	final pressedButtons:Map<Int, Int>;
	final suppressedClicks:Map<Int, Bool>;
	var hitTestProvider:Null<(Float, Float) -> Array<RenderNode>>;
	var pointerCaptureHandler:Null<(Bool) -> Void>;
	var platformPointerCaptured:Bool;

	/** Outcome of the most recent routed command invocation. */
	public private(set) var lastCommandResult:Null<CommandResult>;

	/** Accessibility escape from editor Tab shortcuts; widgets retain first refusal. */
	public var tabMovesFocus:Bool = false;

	/** Optional host hook for command palettes, status bars, and diagnostics. */
	public var onCommandResult:Null<(CommandResult) -> Void>;

	/** Optional elapsed-time probe for pointer release stages. */
	public var pointerUpProbe:Null<(String, Float) -> Void>;

	internal function new(final focus:FocusManager,
			?interactionStates:InteractionStateStore,
			?commandRegistry:CommandRegistry,
			?commandContext:CommandContext) {
		this.interactionStates = interactionStates ?? InteractionStateStore();
		this.commandRegistry = commandRegistry;
		this.commandContext = commandContext;
		root = null;
		hoverPaths = Map();
		pointerLocations = [];
		pressedIds = Map();
		capturedIds = Map();
		nativeCapturedIds = Map();
		pressedButtons = Map();
		suppressedClicks = Map();
		hitTestProvider = null;
		pointerCaptureHandler = null;
		platformPointerCaptured = false;
		keyboardFocusVisible = false;
		lastCommandResult = null;
		onCommandResult = null;
	}

	var keyboardFocusVisible:Bool = false;

	/** Installs the application-level shortcut route used after widget dispatch. */
	public function setCommandRegistry(registry:Null<CommandRegistry>):Void commandRegistry = registry;

	/** Updates the context passed to command shortcuts. */
	public function setCommandContext(context:Null<CommandContext>):Void commandContext = context;

	/** Installs the current resolved-scene geometric picker. */
	public function setHitTestProvider(provider:Null<(Float, Float) -> Array<RenderNode>>):Void hitTestProvider =
		provider;

	/** Returns the active geometric path; useful for diagnostics and parity tests. */
	public function hitTestPath(x:Float, y:Float):Array<RenderNode> return hitPath(x, y);

	/** Installs the host bridge for physical window/surface pointer capture. */
	public function setPointerCaptureHandler(handler:Null<(Bool) -> Void>):Void {
		if (pointerCaptureHandler != null && platformPointerCaptured) pointerCaptureHandler(false);
		pointerCaptureHandler = handler;
		platformPointerCaptured = false;
		syncPlatformPointerCapture();
	}

	/**
	 * Lets go of the render tree without dispatching to it: drops the root, the picker and the hover paths, and clears the
	 * hover state those nodes held. Pointer locations, presses and captures stay by ID, so the next setRoot settles them
	 * against the rebuilt tree.
	 */
	public function releaseTree():Void {
		for (path in hoverPaths) {
			for (node in path) setState(node, StyleState.Hovered, false);
		}
		hoverPaths.clear();
		root = null;
		nodesById = null;
		hitTestProvider = null;
	}

	inline function findNode(id:NodeId):Null<RenderNode>
		return nodesById != null ? nodesById.get(id.value) : (root?.find(id));

	internal function setRoot(root:Null<RenderNode>, ?nodesById:IntNodeMap<RenderNode>):Void {
		this.root = root;
		this.nodesById = nodesById;
		if (capturedIds.size() > 0) {
			var stale:Array<Int> = [];
			for (pointerId in capturedIds.keys()) {
				var id = capturedIds.get(pointerId);
				if (root == null || id == null || findNode(id) == null) stale.push(pointerId);
			}
			for (pointerId in stale) clearPointerCapture(pointerId);
		}
		if (pressedIds.size() > 0) {
			var stale:Array<Int> = [];
			for (pointerId in pressedIds.keys()) {
				var id = pressedIds.get(pointerId);
				if (root == null || id == null || findNode(id) == null) stale.push(pointerId);
			}
			for (pointerId in stale) {
				pressedIds.remove(pointerId);
				pressedButtons.remove(pointerId);
				suppressedClicks.remove(pointerId);
			}
		}
		if (pointerLocations.length > 0) {
			var pointerIds:Array<Int> = [];
			for (location in pointerLocations) pointerIds.push(location.pointerId);
			for (pointerId in pointerIds) {
				var index = pointerLocationIndex(pointerId);
				if (index < 0) continue;
				var location = pointerLocations[index];
				var x = location.x;
				var y = location.y;
				var path = capturedPath(pointerId);
				if (path.length == 0) path = hitPath(x, y);
				updateHover(pointerId, path, x, y);
			}
		}
	}

	internal function pointerMove(x:Float,
			y:Float,
			modifiers:UiModifier = UiModifier.empty(),
			pointerId:Int = 0,
			data:Null<UiEventData> = null,
			timestamp:Float = -1.0):Void {
		rememberPointer(pointerId, x, y);
		var path = hitPath(x, y);
		var targetPath = capturedPath(pointerId);
		if (targetPath.length == 0) targetPath = path;
		updateHover(pointerId, targetPath, x, y);
		if (targetPath.length > 0 && pathHasHandler(targetPath, targetPath.length - 1, UiEventKind.PointerMove)) {
			var event = UiEvent(UiEventKind.PointerMove,
				targetPath[targetPath.length - 1].id,
				x,
				y,
				0.0,
				0.0,
				0,
				UiKey.Unknown,
				modifiers,
				null,
				data,
				0,
				pointerId,
				timestamp < 0.0 ? PlatformClock.now() : timestamp);
			dispatchPath(targetPath, event);
			// Only motion within a pressed gesture can suppress its click.
			// Consumed hover (for example terminal mouse tracking) has no click.
			if (event.defaultPrevented && pressedIds.exists(pointerId)) suppressedClicks.set(pointerId, true);
			applyPointerCaptureRequest(pointerId, event);
			if (event.pointerReleaseRequested) updateHover(pointerId, path, x, y);
		}
	}

	internal function pointerDown(x:Float,
			y:Float,
			button:Int,
			modifiers:UiModifier = UiModifier.empty(),
			pointerId:Int = 0,
			data:Null<UiEventData> = null,
			timestamp:Float = -1.0):Void {
		if (capturedIds.exists(pointerId)) pointerCancel(pointerId, x, y, modifiers, data);
		// Pointer interaction clears keyboard-visible focus modality so mouse clicks do not leave focus rings.
		if (keyboardFocusVisible) {
			keyboardFocusVisible = false;
			var currentFocused = focus.focusedNode();
			if (currentFocused != null) setState(currentFocused, StyleState.FocusVisible, false);
		}
		// Suppression belongs to one press/release sequence, never a later one.
		suppressedClicks.remove(pointerId);
		rememberPointer(pointerId, x, y);
		var path = hitPath(x, y);
		var now = timestamp < 0.0 ? PlatformClock.now() : timestamp;
		if (root != null) dispatchOutsidePointerDown(path, x, y, button, modifiers, pointerId, data, now);
		if (path.length == 0) return;
		var target = path[path.length - 1];
		pressedIds.set(pointerId, target.id);
		pressedButtons.set(pointerId, button);
		var index = path.length - 1;
		while (index >= 0) {
			if (path[index].focusable && path[index].enabled && changeFocus(path[index].id)) break;
			index--;
		}
		updatePathState(path, StyleState.Pressed, button == 0);
		if (pathHasHandler(path, path.length - 1, UiEventKind.PointerDown)) {
			var event = UiEvent(UiEventKind.PointerDown,
				target.id,
				x,
				y,
				0.0,
				0.0,
				button,
				UiKey.Unknown,
				modifiers,
				null,
				data,
				0,
				pointerId,
				now);
			dispatchPath(path, event);
			if (event.defaultPrevented) suppressedClicks.set(pointerId, true);
			applyPointerCaptureRequest(pointerId, event);
		}
	}

	function dispatchOutsidePointerDown(path:Array<RenderNode>,
			x:Float,
			y:Float,
			button:Int,
			modifiers:UiModifier,
			pointerId:Int,
			data:Null<UiEventData>,
			timestamp:Float):Void {
		var currentRoot = root;
		if (currentRoot == null) return;
		var target = path.length == 0 ? currentRoot : path[path.length - 1];
		var event:Null<UiEvent> = null;
		currentRoot.walk(node -> {
			if (!node.hasPointerDownOutsideHandlers() || contains(path, node)) return;
			var outside = event;
			if (outside != null && outside.propagationStopped) return;
			if (outside == null) {
				outside = UiEvent(UiEventKind.PointerDown,
					target.id,
					x,
					y,
					0.0,
					0.0,
					button,
					UiKey.Unknown,
					modifiers,
					null,
					data,
					0,
					pointerId,
					timestamp);
				event = outside;
			}
			outside.setCurrentTarget(node);
			node.invokePointerDownOutside(outside);
		});
	}

	static function contains(path:Array<RenderNode>, node:RenderNode):Bool {
		for (entry in path) {
			if (entry == node) return true;
		}
		return false;
	}

	internal function pointerUp(x:Float,
			y:Float,
			button:Int,
			modifiers:UiModifier = UiModifier.empty(),
			pointerId:Int = 0,
			data:Null<UiEventData> = null,
			timestamp:Float = -1.0):Void {
		var probe = pointerUpProbe;
		var stageStarted = probe == null ? 0.0 : PlatformClock.now();
		var at = timestamp < 0.0 ? PlatformClock.now() : timestamp;
		rememberPointer(pointerId, x, y);
		var releasePath = hitPath(x, y);
		if (probe != null) {
			var now = PlatformClock.now();
			probe("hitTestSeconds", now - stageStarted);
			stageStarted = now;
		}
		var path = capturedPath(pointerId);
		var pressedP = pressedPath(pointerId);
		var pressed = pressedIds.get(pointerId);
		var pressedButton = pressedButtons.get(pointerId);
		var clickSuppressed = suppressedClicks.exists(pointerId);
		if (path.length == 0) path = pressedP;
		clearPointerCapture(pointerId);
		pressedIds.remove(pointerId);
		pressedButtons.remove(pointerId);
		suppressedClicks.remove(pointerId);
		if (pressedP.length > 0) updatePathState(pressedP, StyleState.Pressed, false);
		if (path.length > 0) {
			var target = path[path.length - 1];
			if (path != pressedP) updatePathState(path, StyleState.Pressed, false);
			if (pathHasHandler(path, path.length - 1, UiEventKind.PointerUp)) {
				var upEvent = UiEvent(UiEventKind.PointerUp, target.id, x, y, 0.0, 0.0, button, UiKey.Unknown,
					modifiers, null, data, 0, pointerId, at);
				dispatchPath(path, upEvent);
				if (upEvent.defaultPrevented) clickSuppressed = true;
			}
		}
		if (probe != null) {
			var now = PlatformClock.now();
			probe("pointerDispatchSeconds", now - stageStarted);
			stageStarted = now;
		}
		if (!clickSuppressed && pressed != null
			&& pressedButton == button && releasePath.length > 0
			&& releasePath[releasePath.length - 1].id.equals(pressed)
			&& pathHasHandler(releasePath, releasePath.length - 1, UiEventKind.Click)) {
			dispatchPath(releasePath,
				UiEvent(UiEventKind.Click, pressed, x, y, 0.0, 0.0, button, UiKey.Unknown, modifiers, null, data, 0,
				pointerId, at));
		}
		if (probe != null) {
			var now = PlatformClock.now();
			probe("clickDispatchSeconds", now - stageStarted);
			stageStarted = now;
		}
		updateHover(pointerId, releasePath, x, y);
		if (probe != null) probe("hoverSeconds", PlatformClock.now() - stageStarted);
	}

	internal function pointerCancel(pointerId:Int,
			x:Float,
			y:Float,
			modifiers:UiModifier = UiModifier.empty(),
			data:Null<UiEventData> = null):Void {
		var path = capturedPath(pointerId);
		var pressedP = pressedPath(pointerId);
		if (path.length == 0) path = pressedP;
		clearPointerCapture(pointerId);
		pressedIds.remove(pointerId);
		pressedButtons.remove(pointerId);
		suppressedClicks.remove(pointerId);
		if (pressedP.length > 0) updatePathState(pressedP, StyleState.Pressed, false);
		if (path.length > 0) {
			if (path != pressedP) updatePathState(path, StyleState.Pressed, false);
			dispatchPath(path,
				UiEvent(UiEventKind.PointerCancel,
				path[path.length - 1].id,
				x,
				y,
				0.0,
				0.0,
				0,
				UiKey.Unknown,
				modifiers,
				null,
				data,
				0,
				pointerId));
		}
		updateHover(pointerId, NoPath, x, y);
		forgetPointer(pointerId);
	}

	internal function scroll(x:Float, y:Float, deltaX:Float, deltaY:Float,
			modifiers:UiModifier = UiModifier.empty(),
			source:NativeKitTypes.ScrollSource = NativeKitTypes.ScrollSource.Unknown):Void {
		var path = hitPath(x, y);
		if (path.length > 0 && pathHasHandler(path, path.length - 1, UiEventKind.Scroll)) {
			dispatchPath(path,
				UiEvent(UiEventKind.Scroll, path[path.length - 1].id, x, y, deltaX, deltaY, 0, UiKey.Unknown,
				modifiers, null, UiEventData.Scroll(source)));
		}
	}

	internal function key(kind:UiEventKind, key:UiKey, modifiers:UiModifier = UiModifier.empty(),
			scancode:Int = 0):Bool {
		var node = focus.focusedNode();
		if ((kind == UiEventKind.KeyDown || kind == UiEventKind.KeyRepeat) && !isModifierKey(key)) {
			if (!keyboardFocusVisible) {
				keyboardFocusVisible = true;
				if (node != null) setState(node, StyleState.FocusVisible, true);
			}
		}
		if (node == null) {
			if (kind == UiEventKind.KeyDown || kind == UiEventKind.KeyRepeat) {
				var handled = routeCommand(key, modifiers, [], kind == UiEventKind.KeyRepeat);
				if (handled) return true;
				if (key == UiKey.Tab && modifiers.remove(UiModifier.Shift).isEmpty())
					return moveFocus(modifiers.contains(UiModifier.Shift));
			}
			return false;
		}
		var path = HitTest.pathTo(node);
		if (path.length == 0) {
			return (kind == UiEventKind.KeyDown || kind == UiEventKind.KeyRepeat)
				&& routeCommand(key, modifiers, [], kind == UiEventKind.KeyRepeat);
		}
		var event = UiEvent(kind, node.id, 0.0, 0.0, 0.0, 0.0, 0, key, modifiers, null, null, scancode);
		var inModal = false;
		for (entry in path) {
			if (entry.focusTrap) inModal = true;
		}
		var commandTried = false;
		var commandShortcutFilter = node.commandShortcutFilter;
		if (!inModal && (kind == UiEventKind.KeyDown || kind == UiEventKind.KeyRepeat)
			&& commandShortcutFilter != null) {
			commandTried = true;
			if (routeCommand(key, modifiers, path, kind == UiEventKind.KeyRepeat, commandShortcutFilter)) return true;
		}
		dispatchPath(path, event);
		if (event.pointerCancelRequested) cancelCapturedPointerFor(node.id);
		if (event.defaultPrevented) return true;
		if (tabMovesFocus && key == UiKey.Tab && modifiers.remove(UiModifier.Shift).isEmpty()
			&& (kind == UiEventKind.KeyDown || kind == UiEventKind.KeyRepeat)) {
			return moveFocus(modifiers.contains(UiModifier.Shift)) || event.handled || inModal;
		}
		// A modal focus trap owns keyboard input, including keys its focused child
		// does not handle. Do not let those keys invoke commands behind the modal.
		if (!commandTried && !inModal && (kind == UiEventKind.KeyDown || kind == UiEventKind.KeyRepeat)
			&& routeCommand(key,
			modifiers,
			path,
			kind == UiEventKind.KeyRepeat)) {
			event.preventDefault();
			return true;
		}
		if (key == UiKey.Tab && modifiers.remove(UiModifier.Shift).isEmpty() && (kind == UiEventKind.KeyDown
			|| kind == UiEventKind.KeyRepeat)) {
			return moveFocus(modifiers.contains(UiModifier.Shift)) || event.handled || inModal;
		}
		if (kind == UiEventKind.KeyDown && (key == UiKey.Enter || key == UiKey.Space)) {
			if (pathHasHandler(path, path.length - 1, UiEventKind.Activate)) {
				var activation = UiEvent(UiEventKind.Activate, node.id, 0.0, 0.0, 0.0, 0.0, 0, key,
					modifiers, null, null, scancode);
				dispatchPath(path, activation);
				return true;
			}
			return event.handled || inModal;
		}
		return event.handled || inModal;
	}

	/** Cancels a pointer drag when the focused widget explicitly requests it. */
	function cancelCapturedPointerFor(id:NodeId):Bool {
		if (id == null) return false;
		var active:Array<Int> = [];
		for (pointerId in capturedIds.keys()) {
			var captured = capturedIds.get(pointerId);
			if (captured != null && captured.equals(id)) active.push(pointerId);
		}
		if (active.length == 0) return false;
		var pointerId = active[0];
		var index = pointerLocationIndex(pointerId);
		var location = index < 0 ? null : pointerLocations[index];
		pointerCancel(pointerId, location == null ? 0.0 : location.x, location == null ? 0.0 : location.y);
		return true;
	}

	function routeCommand(key:UiKey,
			modifiers:UiModifier,
			path:Array<RenderNode>,
			repeated:Bool = false,
			?shortcutFilter:(String) -> Bool):Bool {
		var registry = commandRegistry;
		if (registry == null) return false;
		var scopes:Array<String> = [];
		for (entry in path) {
			if (entry.commandScope != null) scopes.push(entry.commandScope);
		}
		var invocation = commandContext;
		if (invocation == null) {
			invocation = CommandContext();
			commandContext = invocation;
		}
		final result = registry.dispatchContextInScopes(key,
			modifiers,
			invocation,
			scopes,
			repeated,
			shortcutFilter);
		lastCommandResult = result;
		if (onCommandResult != null) onCommandResult(result);
		return result.succeeded;
	}

	internal function text(kind:UiEventKind, text:Null<String>, data:Null<UiEventData> = null):Void {
		var node = focus.focusedNode();
		if (node == null) return;
		var path = HitTest.pathTo(node);
		if (path.length > 0) {
			dispatchPath(path,
				UiEvent(kind, node.id, 0.0, 0.0, 0.0, 0.0, 0, UiKey.Unknown, haxeon.ui.core.UiEvent.UiModifier.empty(),
				text,
				data));
		}
	}

	/** Dispatches a platform semantic action from its addressed node through capture and bubble. */
	public function targetEvent(kind:UiEventKind,
			id:NodeId,
			text:Null<String> = null,
			deltaX:Float = 0.0,
			deltaY:Float = 0.0,
			data:Null<UiEventData> = null):Bool {
		if (root == null || id == null) return false;
		var path = HitTest.pathTo(root.find(id));
		if (path.length == 0) return false;
		dispatchPath(path,
			UiEvent(kind, id, 0.0, 0.0, deltaX, deltaY, 0, UiKey.Unknown, haxeon.ui.core.UiEvent.UiModifier.empty(),
			text,
			data));
		return true;
	}

	internal function clearPointer(pointerId:Int = 0):Void {
		if (capturedIds.exists(pointerId)) {
			// A window boundary clears hover, not the pressed button or drag owner.
			// Logical captures still receive an outside move to clear drop previews.
			// Native captures keep their last position until a real move arrives.
			if (!nativeCapturedIds.exists(pointerId)) {
				var path = capturedPath(pointerId);
				if (path.length > 0) {
					var target = path[path.length - 1];
					var event = UiEvent(UiEventKind.PointerMove,
						target.id,
						-1.0,
						-1.0,
						0.0,
						0.0,
						0,
						UiKey.Unknown,
						haxeon.ui.core.UiEvent.UiModifier.empty(),
						null,
						null,
						0,
						pointerId,
						PlatformClock.now());
					dispatchPath(path, event);
				}
			}
			updateHover(pointerId, NoPath, -1.0, -1.0);
			return;
		}
		var pressedP = pressedPath(pointerId);
		if (pressedP.length > 0) updatePathState(pressedP, StyleState.Pressed, false);
		updateHover(pointerId, NoPath, 0.0, 0.0);
		clearPointerCapture(pointerId);
		pressedIds.remove(pointerId);
		pressedButtons.remove(pointerId);
		suppressedClicks.remove(pointerId);
		forgetPointer(pointerId);
	}

	internal function cancelPointers():Void {
		var active:Array<Int> = [];
		for (pointerId in capturedIds.keys()) active.push(pointerId);
		for (pointerId in pressedIds.keys()) {
			if (!active.contains(pointerId)) active.push(pointerId);
		}
		for (pointerId in active) pointerCancel(pointerId, 0.0, 0.0);
		var hovering:Array<Int> = [];
		for (pointerId in hoverPaths.keys()) hovering.push(pointerId);
		for (location in pointerLocations) {
			if (!hovering.contains(location.pointerId))
				hovering.push(location.pointerId);
		}
		for (pointerId in hovering) clearPointer(pointerId);
	}

	internal function focusEvent(id:NodeId, kind:UiEventKind):Void {
		var node = focus.eligibleNode(id);
		if (node == null) node = findNode(id);
		if (node == null) return;
		updateDirectState(node, kind);
		dispatchPreparedDirect(node, UiEvent(kind, id));
	}

	/** Returns the deepest node currently under a pointer, if any. */
	public function hoveredId(pointerId:Int = 0):Null<NodeId> {
		var path = hoverPaths.get(pointerId);
		return path == null || path.length == 0 ? null : path[path.length - 1].id;
	}

	/** Returns the deepest node pressed by a pointer, if any. */
	public function pressedId(pointerId:Int = 0):Null<NodeId> return pressedIds.get(pointerId);

	/**
	 * Whether the widget `id` has captured the pointer `pointerId`: it gets the pointer's events wherever the pointer
	 * goes, until it releases it.
	 */
	public function hasPointerCapture(id:NodeId, pointerId:Int = 0):Bool {
		var captured = capturedIds.get(pointerId);
		return captured != null && id != null && captured.equals(id);
	}

	/** Whether a pointer currently has a logical drag owner. */
	public function hasCapturedPointer(pointerId:Int = 0):Bool return capturedIds.exists(pointerId);

	/** Button that started this pointer's drag, if it is still held. */
	public function capturedPointerButton(pointerId:Int = 0):Null<Int> return capturedIds.exists(pointerId)
		? pressedButtons.get(pointerId) : null;

	/** Returns the deepest cursor intent for the hovered or captured pointer path. */
	public function cursorShape(pointerId:Int = 0):UiCursorShape {
		var capturedId = capturedIds.get(pointerId);
		if (capturedId != null) {
			var node = findNode(capturedId);
			while (node != null) {
				if (node.cursor != null) return cast node.cursor;
				node = node.parent;
			}
			return UiCursorShape.Arrow;
		}
		var path = hoverPaths.get(pointerId);
		if (path == null) return UiCursorShape.Arrow;
		var index = path.length - 1;
		while (index >= 0) {
			if (path[index].cursor != null) return cast path[index].cursor;
			index--;
		}
		return UiCursorShape.Arrow;
	}

	function updateHover(pointerId:Int, path:Array<RenderNode>, x:Float, y:Float):Void {
		var previous = hoverPaths.get(pointerId);
		if (previous == null) previous = NoPath;
		if (previous.length == 0 && path.length == 0) return;
		if (path.length == 0) hoverPaths.remove(pointerId);
		else hoverPaths.set(pointerId, path);
		var common = 0;
		while (common < previous.length && common < path.length
			&& previous[common].id.equals(path[common].id)) {
			common++;
		}
		var leaving = previous.length - 1;
		while (leaving >= common) {
			setState(previous[leaving], StyleState.Hovered, false);
			if (pathHasHandler(previous, leaving, UiEventKind.HoverLeave)) {
				dispatchPath(previous,
					UiEvent(UiEventKind.HoverLeave,
					previous[leaving].id,
					x,
					y,
					0.0,
					0.0,
					0,
					UiKey.Unknown,
					UiModifier.empty(),
					null,
					null,
					0,
					pointerId),
					leaving);
			}
			leaving--;
		}
		for (index in common...path.length) {
			setState(path[index], StyleState.Hovered, true);
			if (pathHasHandler(path, index, UiEventKind.HoverEnter)) {
				dispatchPath(path,
					UiEvent(UiEventKind.HoverEnter,
					path[index].id,
					x,
					y,
					0.0,
					0.0,
					0,
					UiKey.Unknown,
					UiModifier.empty(),
					null,
					null,
					0,
					pointerId),
					index);
			}
		}
	}

	/** Skip constructing a routed event and path snapshot only when no node can observe it. */
	static function pathHasHandler(path:Array<RenderNode>, last:Int, kind:UiEventKind):Bool {
		for (index in 0...(last + 1)) {
			if (path[index].hasEventHandler(kind, index == last)) return true;
		}
		return false;
	}

	// Empty paths are read only inside the dispatcher and need no per-event array.
	static final NoPath:Array<RenderNode> = [];

	function capturedPath(pointerId:Int):Array<RenderNode> {
		var id = capturedIds.get(pointerId);
		if (id == null || root == null) return NoPath;
		return HitTest.pathTo(findNode(id));
	}

	function hitPath(x:Float, y:Float):Array<RenderNode> {
		if (root == null) return NoPath;
		var provider = hitTestProvider;
		return provider == null ? NoPath : provider(x, y);
	}

	function pressedPath(pointerId:Int):Array<RenderNode> {
		var id = pressedIds.get(pointerId);
		if (id == null || root == null) return NoPath;
		return HitTest.pathTo(findNode(id));
	}

	function applyPointerCaptureRequest(pointerId:Int, event:UiEvent):Void {
		if (event.pointerReleaseRequested) clearPointerCapture(pointerId);
		else if (event.pointerCaptureTarget != null) {
			setPointerCapture(pointerId,
				event.pointerCaptureTarget,
				event.pointerNativeCaptureRequested);
		}
	}

	function setPointerCapture(pointerId:Int, id:NodeId, requestNativeCapture:Bool):Void {
		var previous = capturedIds.get(pointerId);
		capturedIds.set(pointerId, id);
		if (requestNativeCapture) nativeCapturedIds.set(pointerId, true);
		else nativeCapturedIds.remove(pointerId);
		syncPlatformPointerCapture();
		if (previous != null && !previous.equals(id))
			notifyCaptureDisplaced(pointerId, previous);
	}

	function notifyCaptureDisplaced(pointerId:Int, previous:NodeId):Void {
		if (root == null) return;
		var node = root.find(previous);
		if (node == null) return;
		var index = pointerLocationIndex(pointerId);
		var x = index < 0 ? 0.0 : pointerLocations[index].x;
		var y = index < 0 ? 0.0 : pointerLocations[index].y;
		var event = UiEvent(UiEventKind.PointerCancel,
			previous,
			x,
			y,
			0.0,
			0.0,
			0,
			UiKey.Unknown,
			UiModifier.empty(),
			null,
			null,
			0,
			pointerId);
		event.phase = UiEventPhase.Target;
		event.setCurrentTarget(node);
		node.invoke(event);
	}

	function clearPointerCapture(pointerId:Int):Void {
		if (!capturedIds.exists(pointerId)) return;
		capturedIds.remove(pointerId);
		nativeCapturedIds.remove(pointerId);
		syncPlatformPointerCapture();
	}

	function syncPlatformPointerCapture():Void {
		if (pointerCaptureHandler == null) {
			platformPointerCaptured = false;
			return;
		}
		var requested = false;
		for (_ in nativeCapturedIds.keys()) {
			requested = true;
			break;
		}
		if (requested == platformPointerCaptured) return;
		platformPointerCaptured = requested;
		pointerCaptureHandler(requested);
	}

	function pointerLocationIndex(pointerId:Int):Int {
		for (index in 0...pointerLocations.length) {
			if (pointerLocations[index].pointerId == pointerId) return index;
		}
		return -1;
	}

	function rememberPointer(pointerId:Int, x:Float, y:Float):Void {
		var index = pointerLocationIndex(pointerId);
		var location = PointerLocation(pointerId, x, y);
		if (index < 0) pointerLocations.push(location);
		else pointerLocations[index] = location;
	}

	function forgetPointer(pointerId:Int):Void {
		var index = pointerLocationIndex(pointerId);
		if (index < 0) return;
		var last = pointerLocations.length - 1;
		if (index != last) pointerLocations[index] = pointerLocations[last];
		pointerLocations.pop();
	}

	function changeFocus(id:NodeId):Bool {
		var previous = focus.focusedId;
		if (previous != null && previous.equals(id)) return true;
		if (!focus.focus(id)) return false;
		notifyFocusChange(previous, focus.focusedId);
		return true;
	}

	function moveFocus(reverse:Bool):Bool {
		var previous = focus.focusedId;
		var next = reverse ? focus.focusPrevious() : focus.focusNext();
		notifyFocusChange(previous, next);
		return next != null;
	}

	function notifyFocusChange(previous:Null<NodeId>, next:Null<NodeId>):Void {
		if (previous != null && (next == null || !previous.equals(next))) focusEvent(previous, UiEventKind.Blur);
		if (next != null && (previous == null || !previous.equals(next))) focusEvent(next, UiEventKind.Focus);
	}

	/** Dispatch an existing non-bubbling event without allocating traversal storage. */
	function dispatchPreparedDirect(node:RenderNode, event:UiEvent):Void {
		captureDirect(node, event);
		if (event.propagationStopped) return;
		if (!node.hasEventHandler(event.kind, true)) return;
		event.phase = UiEventPhase.Target;
		event.setCurrentTarget(node);
		node.invoke(event);
	}

	/** Focus does not bubble, but stable component ancestors can observe its capture phase.
	 * Recursion fixes the ancestor path before handlers run without allocating a path array. */
	function captureDirect(node:RenderNode, event:UiEvent):Void {
		var parent = node.parent;
		if (parent != null) captureDirect(parent, event);
		if (event.propagationStopped || !node.hasEventHandler(event.kind, false)) return;
		event.phase = UiEventPhase.Capture;
		event.setCurrentTarget(node);
		node.invoke(event);
	}

	static function isModifierKey(key:UiKey):Bool {
		return key == UiKey.LeftShift || key == UiKey.RightShift || key == UiKey.LeftControl
			|| key == UiKey.RightControl || key == UiKey.LeftAlt || key == UiKey.RightAlt
			|| key == UiKey.LeftSuper || key == UiKey.RightSuper || key == UiKey.Unknown;
	}

	function updateDirectState(node:RenderNode, kind:UiEventKind):Void {
		if (kind == UiEventKind.Focus) {
			setState(node, StyleState.Focused, true);
			setState(node, StyleState.FocusVisible, keyboardFocusVisible);
		} else if (kind == UiEventKind.Blur || kind == UiEventKind.FocusLost)
			setState(node, StyleState.Focused | StyleState.FocusVisible, false);
	}

	function updatePathState(path:Array<RenderNode>, state:StyleState, enabled:Bool):Void {
		var node = interactionOwner(path);
		if (node != null && (node.enabled || !enabled)) setState(node, state, enabled);
	}

	function setState(node:RenderNode, state:StyleState, enabled:Bool):Void {
		var input = interactionStates.get(node.id) & InteractionStateStore.Routed;
		var routed = state & InteractionStateStore.Routed;
		input = enabled ? input.insert(routed) : input.remove(routed);
		var current = nodesById != null ? nodesById.get(node.id.value) : root?.find(node.id);
		if (current != null && current != node) {
			// Old paths can refer to a replaced body. Its authored flags stay local;
			// input flags belong to the logical identity shared by both physical instances.
			var oldFlags = node.states.remove(InteractionStateStore.Routed) | input;
			if (oldFlags != node.states) node.states = oldFlags;
			node = current;
		}
		var next = node.states.remove(InteractionStateStore.Routed) | input;
		if (next != node.states) node.states = next;
		// A cached body may already carry this flag even though the input store does not.
		interactionStates.set(node.id, input);
	}

	static function interactionOwner(path:Array<RenderNode>):Null<RenderNode> {
		var index = path.length - 1;
		while (index >= 0) {
			if (path[index].focusable || path[index].semantics != null) return path[index];
			index--;
		}
		return path.length == 0 ? null : path[path.length - 1];
	}

	function dispatchPath(path:Array<RenderNode>, event:UiEvent, lastInclusive:Int = -1):Void {
		var length = lastInclusive < 0 ? path.length : lastInclusive + 1;
		if (length == 0) return;
		var clickProbe = event.kind == UiEventKind.Click ? pointerUpProbe : null;
		var clickStarted = clickProbe == null ? 0.0 : PlatformClock.now();
		event.phase = UiEventPhase.Capture;
		for (index in 0...(length - 1)) {
			var node = path[index];
			if (!node.hasEventHandler(event.kind, false)) continue;
			event.setCurrentTarget(node);
			node.invoke(event);
			if (event.propagationStopped) return;
		}
		if (clickProbe != null) {
			var now = PlatformClock.now();
			clickProbe("clickCaptureSeconds", now - clickStarted);
			clickStarted = now;
		}
		var targetIndex = length - 1;
		var targetNode = path[targetIndex];
		if (targetNode.hasEventHandler(event.kind, true)) {
			event.phase = UiEventPhase.Target;
			event.setCurrentTarget(targetNode);
			targetNode.invoke(event);
		}
		if (clickProbe != null) {
			var now = PlatformClock.now();
			clickProbe("clickTargetSeconds", now - clickStarted);
			clickStarted = now;
		}
		if (event.propagationStopped) return;
		event.phase = UiEventPhase.Bubble;
		var index = targetIndex - 1;
		while (index >= 0) {
			var node = path[index];
			if (node.hasEventHandler(event.kind, false)) {
				event.setCurrentTarget(node);
				node.invoke(event);
				if (event.propagationStopped) return;
			}
			index--;
		}
		if (clickProbe != null) clickProbe("clickBubbleSeconds", PlatformClock.now() - clickStarted);
	}
}

private struct PointerLocation {
	internal function new(public final pointerId:Int, public final x:Float, public final y:Float) {}
}
