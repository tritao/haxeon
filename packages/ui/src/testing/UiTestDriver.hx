package haxeon.ui.testing;

import haxeon.platform.app.PlatformClock;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutFrame;
import haxeon.ui.Rect;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RenderNode.UiDirtyFlag;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiEvent.UiModifier;
import haxeon.ui.core.UiKey;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.semantics.Semantics.AccessibilityState;
import haxeon.ui.testing.UiLayoutAudit.UiAuditReport;

/** Optional observer notified as `UiTestDriver` performs pointer, keyboard, and window actions. */
interface UiDriverObserver {
	/** Called before moving the pointer to `(targetX, targetY)` for a click, double-click, right-click, or hover. */
	function onPointerGlide(targetX:Float, targetY:Float):Void;

	/** Called after a click settles (`clickStyle`: 0 left, 1 right, 2 double). */
	function onClickComplete(x:Float, y:Float, actionLabel:String, clickStyle:Int):Void;

	/** Called after a keyboard press and release settles. */
	function onKeyPress(key:UiKey, modifiers:UiModifier, actionLabel:String):Void;

	/** Called after text input, hover, resize, or another action settles. */
	function onActionComplete(actionLabel:String, kind:String):Void;
}

/**
 * Headless UI test driver that inspects the submitted `RenderNode` tree, locates controls by accessible name and role,
 * and sends pointer, wheel, and keyboard input through `UiContext` while failing clearly when a control is missing,
 * disabled, hidden, or covered.
 */
class UiTestDriver {
	/** Simulated seconds per frame submitted by the driver. */
	public static inline final FRAME_SECONDS = 1.0 / 60.0;

	/** Clicks are spaced this far apart so separate clicks are never read as a double click. */
	public static inline final CLICK_SPACING = 1.0;

	/** Maximum frames submitted by `settle` before stopping. */
	public static inline final MAX_SETTLE_FRAMES = 60;

	/** Distance scrolled per synthetic wheel notch when revealing off-screen controls. */
	public static inline final WHEEL_NOTCH = 60.0;

	/** The driven `UiContext` (not owned or disposed by this driver). */
	public final ui:UiContext;

	/** The viewport layout frame shared with `submitFrame`. */
	public final frame:LayoutFrame;

	/** The font collection used for text layout and `audit()`. */
	public final fonts:FontCollection;

	/** Synthetic pointer timestamp clock advanced on clicks. */
	public var clock:Float;

	final submitFrame:() -> RenderNode;
	final observer:Null<UiDriverObserver>;

	/**
	 * Creates a driver over `ui`, `frame`, and `fonts`, invoking `submitFrame` to advance the application by one frame.
	 * Pass an optional `observer` to capture pointer glides, clicks, key presses, and action labels.
	 */
	public function new(ui:UiContext, frame:LayoutFrame, fonts:FontCollection, escaping submitFrame:() -> RenderNode,
			?observer:UiDriverObserver, reduceMotion:Bool = true) {
		this.ui = ui;
		this.frame = frame;
		this.fonts = fonts;
		this.submitFrame = submitFrame;
		this.observer = observer;
		frame.deltaSeconds = FRAME_SECONDS;
		if (reduceMotion) ui.buildContext.environment.reducedMotion = true;
		clock = PlatformClock.now();
	}

	// Frames

	/** Advances the driven UI by one frame and returns the submitted tree. */
	public function submit():RenderNode return submitFrame();

	/** Resizes the viewport and lets layout settle, notifying the observer when dimensions change. */
	public function resize(width:Float, height:Float):RenderNode {
		final changed = Math.round(frame.width) != Math.round(width) || Math.round(frame.height) != Math.round(height);
		frame.setViewport(width, height);
		final root = settle();
		if (changed) {
			observer?.onActionComplete('Resize window to ${Math.round(width)}x${Math.round(height)}', "resize");
		}
		return root;
	}

	/** Submits frames until the UI requests no further layout work, up to `MAX_SETTLE_FRAMES`. */
	public function settle():RenderNode {
		// Two frames at least: the first shows the input, the second what that frame's own build changed.
		var root = submit();
		root = submit();
		var frames = 2;
		while (ui.dirtyFlags.contains(UiDirtyFlag.NeedsLayout) && frames < MAX_SETTLE_FRAMES) {
			root = submit();
			frames++;
		}
		return root;
	}

	/** Repeatedly submits frames until `ready` returns true, or throws after `seconds`. */
	public function waitFor(description:String, ready:(RenderNode) -> Bool, seconds:Float = 20.0):RenderNode {
		final deadline = PlatformClock.now() + seconds;
		var root = submit();
		while (!ready(root)) {
			if (PlatformClock.now() > deadline)
				throw 'Waited $seconds s for $description; the window shows: ' + labels().join(" | ");
			std.time.Clock.sleep(0.002);
			root = submit();
		}
		return settle();
	}

	/** The last submitted render tree, submitting a frame if none exists yet. */
	public function tree():RenderNode {
		final current = ui.root;
		return current ?? submit();
	}

	/** Runs `UiLayoutAudit.inspect` against the current tree. */
	public function audit():UiAuditReport return UiLayoutAudit.inspect(tree(), frame, fonts);

	// Finding controls

	/**
	 * Finds the control or text named `label`, preferring a visible interactive control, then visible text, then an
	 * off-screen laid-out node. Returns null when absent.
	 */
	public function find(label:String, ?role:AccessibilityRole):Null<RenderNode>
		return findIn(tree(), label, role);

	/** Finds `label` within `scope`, using the same ranking as `find`. */
	public function findIn(scope:RenderNode, label:String, ?role:AccessibilityRole):Null<RenderNode> {
		var best:Null<RenderNode> = null;
		var bestRank = 0;
		scope.walk(node -> {
			final semantics = node.semantics;
			if (semantics == null || semantics.label != label || (role != null && semantics.role != role)) return;
			final rank = (onScreen(node) ? 2 : 0) + (isInteractive(node) ? 1 : 0) + 1;
			if (rank > bestRank) {
				best = node;
				bestRank = rank;
			}
		});
		return best;
	}

	/** Like `find`, but throws with all visible labels when missing. */
	public function require(label:String, ?role:AccessibilityRole):RenderNode {
		final found = find(label, role);
		if (found == null) throw 'No ' + wanted(label, role) + '; the window shows: ' + labels().join(" | ");
		return found;
	}

	/** Whether a control or text named `label` is currently on screen. */
	public function visible(label:String, ?role:AccessibilityRole):Bool {
		final found = find(label, role);
		return found != null && onScreen(found);
	}

	/** Whether any visible text or control label contains `fragment`. */
	public function shows(fragment:String):Bool {
		for (label in labels()) {
			if (label.contains(fragment)) return true;
		}
		return false;
	}

	/** Unique accessible labels currently on screen, in tree order. */
	public function labels(?role:AccessibilityRole):Array<String> {
		final result:Array<String> = [];
		tree().walk(node -> {
			final semantics = node.semantics;
			if (semantics == null || (role != null && semantics.role != role) || !onScreen(node)) return;
			final label = semantics.label;
			if (label != null && label != "" && !result.contains(label)) result.push(label);
		});
		return result;
	}

	/** Whether the checkbox, tab, or toggle named `label` is checked or selected. */
	public function isOn(label:String, ?role:AccessibilityRole):Bool {
		final semantics = require(label, role).semantics;
		return semantics != null && (semantics.states.contains(AccessibilityState.Checked)
			|| semantics.states.contains(AccessibilityState.Selected));
	}

	/** Current accessible value of the text field named `label`. */
	public function fieldValue(label:String):String {
		final value = require(label, AccessibilityRole.TextField).accessibleValue();
		return value ?? "";
	}

	/** Whether the control named `label` and all of its ancestors accept input. */
	public function enabled(label:String, ?role:AccessibilityRole):Bool
		return isEnabled(require(label, role));

	/** Finds the first visible tree row containing a text node labelled `label`. */
	public function row(label:String):Null<RenderNode> {
		var result:Null<RenderNode> = null;
		tree().walk(node -> {
			final semantics = node.semantics;
			if (result == null && semantics != null && semantics.role == AccessibilityRole.TreeItem && onScreen(node)
				&& findIn(node, label, AccessibilityRole.Text) != null) {
				result = node;
			}
		});
		return result;
	}

	/** Like `row`, but throws with visible labels when missing. */
	public function requireRow(label:String):RenderNode {
		final found = row(label);
		if (found == null) throw 'No tree row shows "$label"; the window shows: ' + labels().join(" | ");
		return found;
	}

	// Pointer

	/** Clicks the visible control named `label`. */
	public function click(label:String, ?role:AccessibilityRole):RenderNode
		return clickNode(require(label, role));

	/** Double-clicks the visible control named `label`. */
	public function doubleClick(label:String, ?role:AccessibilityRole):RenderNode {
		final node = require(label, role);
		final at = target(node);
		observer?.onPointerGlide(at.x, at.y);
		clock += CLICK_SPACING;
		press(at, 0, 0.0);
		press(at, 0, 0.1);
		final root = settle();
		observer?.onClickComplete(at.x, at.y, 'Double-click ${describe(node)}', 2);
		return root;
	}

	/** Right-clicks the visible control named `label`. */
	public function rightClick(label:String, ?role:AccessibilityRole):RenderNode
		return rightClickNode(require(label, role));

	/** Moves the pointer over the control named `label` and settles. */
	public function hover(label:String, ?role:AccessibilityRole):RenderNode {
		final node = require(label, role);
		final at = target(node);
		observer?.onPointerGlide(at.x, at.y);
		ui.pointerMove(at.x, at.y);
		final root = settle();
		observer?.onActionComplete('Hover ${describe(node)}', "hover");
		return root;
	}

	/** Left-clicks `node`. */
	public function clickNode(node:RenderNode):RenderNode return pressOnce(node, 0);

	/** Right-clicks `node`. */
	public function rightClickNode(node:RenderNode):RenderNode return pressOnce(node, 1);

	/** Moves the pointer to window coordinates `(x, y)`, clicks, settles, and notifies the observer. */
	public function clickAt(x:Float, y:Float, actionLabel:String = "", clickStyle:Int = 0):RenderNode {
		observer?.onPointerGlide(x, y);
		clock += CLICK_SPACING;
		press({x: x, y: y}, 0, 0.0);
		final root = settle();
		observer?.onClickComplete(x, y, actionLabel, clickStyle);
		return root;
	}

	/** Moves to `at` and sends a pointer down/up pair with a frame between press and release. */
	public function press(at:{x:Float, y:Float}, button:Int, after:Float):Void {
		ui.pointerMove(at.x, at.y);
		submit();
		ui.pointerDown(at.x, at.y, button, UiModifier.empty(), 0, null, clock + after);
		submit();
		ui.pointerUp(at.x, at.y, button, UiModifier.empty(), 0, null, clock + after + 0.05);
	}

	/** Drags from `(fromX, fromY)` to `(toX, toY)` across `steps` pointer-move increments and settles. */
	public function drag(fromX:Float, fromY:Float, toX:Float, toY:Float, steps:Int = 8,
			button:Int = 0):RenderNode {
		final count = steps < 1 ? 1 : steps;
		final held = UiModifier.empty();
		observer?.onPointerGlide(fromX, fromY);
		clock += CLICK_SPACING;
		final start = clock;
		ui.pointerMove(fromX, fromY);
		submit();
		ui.pointerDown(fromX, fromY, button, held, 0, null, start);
		submit();
		for (i in 1...(count + 1)) {
			final t = i / count;
			ui.pointerMove(fromX + (toX - fromX) * t, fromY + (toY - fromY) * t);
			submit();
		}
		ui.pointerUp(toX, toY, button, held, 0, null, start + 0.3);
		final root = settle();
		observer?.onActionComplete('Drag (${Math.round(fromX)}, ${Math.round(fromY)}) -> (${Math.round(toX)}, ${Math.round(toY)})',
			"drag");
		return root;
	}

	/** Scrolls with the wheel over `label`; positive `deltaY` moves content up. */
	public function scroll(label:String, deltaY:Float, ?role:AccessibilityRole):RenderNode {
		final at = target(require(label, role));
		return scrollAt(at.x, at.y, deltaY);
	}

	/** Scrolls with the wheel at window coordinates `(x, y)` and settles. */
	public function scrollAt(x:Float, y:Float, deltaY:Float):RenderNode {
		ui.pointerMove(x, y);
		ui.scroll(x, y, 0.0, deltaY);
		return settle();
	}

	/** Scrolls the container holding `label` until it is on screen, then returns it. */
	public function reveal(label:String, ?role:AccessibilityRole):RenderNode
		return revealed(() -> require(label, role));

	/** Scrolls repeatedly until the node returned by `locate` is within its scroll viewport. */
	public function revealed(locate:() -> RenderNode):RenderNode {
		var node = locate();
		for (_ in 0...40) {
			final clip = scrollViewport(node);
			if (clip == null) return node;
			final bounds = node.viewportBounds();
			final above = bounds.y < clip.y;
			final below = bounds.y + bounds.height > clip.y + clip.height;
			if (!above && !below) return node;
			if (above && below && onScreen(node)) return node;
			final past = above ? clip.y - bounds.y : bounds.y + bounds.height - clip.y - clip.height;
			final turn = Math.fceil(past / WHEEL_NOTCH) * WHEEL_NOTCH;
			scrollAt(clip.x + clip.width / 2, clip.y + clip.height / 2, above ? -turn : turn);
			node = locate();
		}
		throw "Scrolling does not bring " + describe(node) + " on screen";
	}

	// Keyboard

	/** Presses and releases `key` with optional `modifiers`, sent to whatever holds focus. */
	public function pressKey(key:UiKey, ?modifiers:UiModifier):RenderNode {
		final held:UiModifier = modifiers ?? UiModifier.empty();
		ui.key(UiEventKind.KeyDown, key, held);
		ui.key(UiEventKind.KeyUp, key, held);
		final root = settle();
		observer?.onKeyPress(key, held, 'Key: ${formatShortcut(key, held)}');
		return root;
	}

	/** Types `text` into the currently focused control. */
	public function typeText(text:String):RenderNode {
		if (ui.focus.focusedId == null) throw 'Typing "$text" goes nowhere: no control has the focus';
		ui.text(UiEventKind.TextInput, text);
		final root = settle();
		observer?.onActionComplete('Type "$text"', "type");
		return root;
	}

	/** Formats `key` and `modifiers` as a human-readable shortcut such as `Ctrl+Shift+Z`. */
	public static function formatShortcut(key:UiKey, modifiers:UiModifier):String {
		final parts:Array<String> = [];
		if (modifiers.contains(UiModifier.Control)) parts.push("Ctrl");
		if (modifiers.contains(UiModifier.Shift)) parts.push("Shift");
		if (modifiers.contains(UiModifier.Alt)) parts.push("Alt");
		parts.push('$key');
		return parts.join("+");
	}

	/** Clicks the text field named `label`, selects all, and replaces its contents with `text`. */
	public function replaceText(label:String, text:String):RenderNode
		return replaceIn(reveal(label, AccessibilityRole.TextField), text);

	/** Clicks `field`, selects all, and replaces its contents with `text`. */
	public function replaceIn(field:RenderNode, text:String):RenderNode {
		clickNode(field);
		pressKey(UiKey.A, UiModifier.Control);
		return typeText(text);
	}

	// Reading nodes

	/** Whether part of `node` is drawn inside the viewport and its clip rects. */
	public function onScreen(node:RenderNode):Bool {
		if (!node.isLaidOut() || !node.isDrawn()) return false;
		final seen = shownBounds(node, frame);
		return seen.width > 0.0 && seen.height > 0.0;
	}

	/** Returns the click center of `node`, throwing if it is off screen, disabled, or covered. */
	public function target(node:RenderNode):{x:Float, y:Float} {
		if (!onScreen(node)) throw describe(node) + " is not on screen";
		if (isInteractive(node) && !isEnabled(node)) throw describe(node) + " is disabled";
		final bounds = shownBounds(node, frame);
		final x = bounds.x + bounds.width / 2;
		final y = bounds.y + bounds.height / 2;
		final path = ui.events.hitTestPath(x, y);
		for (hit in path) {
			if (hit == node || inside(hit, node)) return {x: x, y: y};
		}
		// Text takes no pointer of its own: the control it labels does.
		if (!isInteractive(node)) {
			for (hit in path) {
				if (isInteractive(hit) && inside(node, hit)) return {x: x, y: y};
			}
		}
		var over:Null<RenderNode> = null;
		for (hit in path) {
			if (hit.semantics != null) over = hit;
		}
		throw describe(node) + ' cannot be clicked at $x, $y: the pointer is over '
			+ (over == null ? "nothing" : describe(over));
	}

	/** The visible viewport of the nearest scroll container enclosing `node`, or null if none. */
	public function scrollViewport(node:RenderNode):Null<Rect> {
		var current:Null<RenderNode> = node;
		while (current != null) {
			final parent = current.parent;
			if (current.scroll != null && parent != null) return shownBounds(parent, frame);
			current = parent;
		}
		return null;
	}

	/** The portion of `node` visible inside its ancestor clip rects and `frame`. */
	public static function shownBounds(node:RenderNode, frame:LayoutFrame):Rect
		return UiLayoutAudit.shownBounds(node, frame);

	/** Whether `node` is an interactive control. */
	public static function isInteractive(node:RenderNode):Bool
		return UiLayoutAudit.isInteractive(node);

	/** Whether `node` and every ancestor accept input. */
	public static function isEnabled(node:RenderNode):Bool
		return UiLayoutAudit.isEnabled(node);

	/** Human-readable description of `node`, such as `button "Save"`. */
	public static function describe(node:RenderNode):String
		return UiLayoutAudit.describe(node);

	/** Human-readable name for an `AccessibilityRole`. */
	public static function roleName(role:AccessibilityRole):String
		return UiLayoutAudit.roleName(role);

	// Internals

	function pressOnce(node:RenderNode, button:Int):RenderNode {
		final at = target(node);
		observer?.onPointerGlide(at.x, at.y);
		clock += CLICK_SPACING;
		press(at, button, 0.0);
		final root = settle();
		final verb = button == 1 ? "Right-click" : "Click";
		observer?.onClickComplete(at.x, at.y, '$verb ${describe(node)}', button == 1 ? 1 : 0);
		return root;
	}

	static function inside(node:RenderNode, container:RenderNode):Bool {
		var current:Null<RenderNode> = node;
		while (current != null) {
			if (current == container) return true;
			current = current.parent;
		}
		return false;
	}

	static function wanted(label:String, role:Null<AccessibilityRole>):String
		return (role == null ? "control or text" : roleName(role)) + ' named "$label"';
}
