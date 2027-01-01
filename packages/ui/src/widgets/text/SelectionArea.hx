package haxeon.ui.widgets.text;

import haxeon.ui.FontCollection;
import haxeon.ui.IntNodeMap;
import haxeon.ui.LayoutStyle;
import haxeon.ui.TextLayout.TextPosition;
import haxeon.ui.TextStyle.TextShapingRun;
import haxeon.ui.core.BuildCallbacks;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.BuildContext.SelectionScope;
import haxeon.ui.core.Child;
import haxeon.ui.core.Handler;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RenderNode.CursorShape;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiEvent.UiModifier;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.text.TextSelectionLogic.SelectionGesture;
import haxeon.ui.widgets.text.TextSelectionLogic.TextHit;
import haxeon.ui.widgets.text.TextSelectionLogic.TextLayoutCache;
import std.reactive.Signal;

/**
 * Container enabling unified text selection and copy across descendant `Text` views.
 *
 * Descendant `Text` nodes inside a `SelectionArea` automatically participate in selection in tree order
 * without needing `selectable: true`. Dragging across multiple `Text` widgets highlights every spanned
 * node (forward or backward), `Ctrl+C` / `Cmd+C` copies the combined selection joined with `"\n"`,
 * `Ctrl+A` / `Cmd+A` selects all participating text inside the focused area, and `Escape`, blur, or
 * clicking outside clears the selection. Wrap any subtree in `SelectionArea.disabled(...)` to opt it out.
 */
struct SelectionArea implements Stateful<SelectionAreaState> implements Equatable {
	/** The kind of component it is, "selection-area". */
	public static final Kind = StyleType("selection-area");

	static final ContentKey = Key("content");

	final child:Child;

	/** The container's box style; defaults to an unstyled wrapping box when omitted. */
	public final style:LayoutStyle;

	/** Creates a selection area around `child`. */
	public function new(child:View, ?style:LayoutStyle) {
		if (child == null) throw Exception("Selection areas require a child view");
		this.child = Child(child);
		this.style = style ?? LayoutStyle();
	}

	/** Opts `child`'s subtree out of an enclosing `SelectionArea`. */
	public static function disabled(child:View):SelectionDisabled
		return SelectionDisabled(child);

	public function kind():StyleType
		return Kind;

	public function createState(context:BuildContext):SelectionAreaState
		return SelectionAreaState();

	public function body(context:BuildContext, state:SelectionAreaState):ViewRoot {
		var hasSelection = state.hasSelectionSignal.value;

		var id = context.rootId("selection-area");
		var node = context.styledLocal(id, LayoutVisualKind.Box, StyleIdentity(Kind), style);
		node.focusable = true;
		var areaStates = state.focused ? AccessibilityState.Focused : AccessibilityState.empty();
		node.semantics = Semantics(AccessibilityRole.Group, states: areaStates);

		var childNode = context.withStyleParent(node.computedStyle,
			() -> context.withSelectionScope(state.scope, () -> context.buildKeyed(ContentKey, child.view)));
		node.add(childNode);

		state.areaNode = node;

		state.drag.configureAdapter(context.animations, () -> !state.disposed && state.dragging, () -> node.resolved,
			(x, y) -> state.extendDrag(context.fonts, x, y), delta -> state.scrollForDrag(delta));

		node.onResolved(_ -> state.drag.layoutResolved());

		node.on(UiEventKind.Focus, _ -> state.setFocused(true));

		var onBlur = (_:UiEvent) -> state.handleBlur();
		node.on(UiEventKind.Blur, onBlur);
		node.on(UiEventKind.FocusLost, onBlur);

		if (hasSelection) {
			node.onPointerDownOutside(event -> {
				if (event.button == 0) state.handleOutsidePointerDown();
			});
		}

		node.on(UiEventKind.PointerDown, event -> {
			if (event.button != 0 || event.defaultPrevented) return;
			var target = node.find(event.target);
			var hitParticipant:Null<SelectionParticipantState> = null;
			var fromLink = false;
			var sawInteractiveFocusable = false;
			var cursor:Null<RenderNode> = target;
			while (cursor != null && cursor != node) {
				var participant = state.participantForNode(cursor);
				if (participant != null) {
					hitParticipant = participant;
					fromLink = !event.target.equals(cursor.id);
					break;
				}
				if (cursor.focusable && cursor.enabled) sawInteractiveFocusable = true;
				cursor = cursor.parent;
			}
			// Do not steal clicks from nested interactive controls (buttons, inputs, etc.).
			if (hitParticipant == null && sawInteractiveFocusable) return;

			var extend = event.modifiers.contains(UiModifier.Shift);
			if (hitParticipant != null) {
				var hit = hitParticipant.hitTest(context.fonts, event.x, event.y, false);
				if (hit == null) return;
				if (fromLink && !extend) {
					state.beginPendingLinkDrag(hitParticipant, hit, event.x, event.y);
					event.capturePointer();
					return;
				}
				state.pendingLinkDrag = false;
				if (fromLink && extend) context.requestFocus(id);
				event.capturePointer();
				state.beginPointerSelection(hitParticipant, hit, context.gestures.timeSeconds(),
					event.x, event.y, extend);
				event.preventDefault();
				event.stopPropagation();
				return;
			}

			// Clicked empty whitespace inside the selection area: clear selection unless extending, and allow drag.
			var areaHit = state.hitTestArea(context.fonts, event.x, event.y, false);
			if (!extend) state.clearSelection();
			if (areaHit == null) return;
			state.pendingLinkDrag = false;
			event.capturePointer();
			state.beginPointerSelection(areaHit.participant, areaHit.hit, context.gestures.timeSeconds(),
				event.x, event.y, extend, false);
			event.stopPropagation();
		});

		node.on(UiEventKind.PointerMove, event -> {
			if (state.pendingLinkDrag) {
				var dx = event.x - state.downX;
				var dy = event.y - state.downY;
				if (dx * dx + dy * dy <= TextSelectionLogic.LinkDragThresholdSq) return;
				context.requestFocus(id);
				state.promotePendingLinkDrag(context.fonts, event.x, event.y);
				state.drag.update(event.x, event.y);
				event.preventDefault();
				event.stopPropagation();
				return;
			}
			if (!state.dragging) return;
			state.gesture.cancelIfMoved(event.x, event.y);
			state.extendDrag(context.fonts, event.x, event.y);
			state.drag.update(event.x, event.y);
			event.stopPropagation();
		});

		node.on(UiEventKind.PointerUp, event -> {
			if (state.pendingLinkDrag) {
				state.pendingLinkDrag = false;
				return;
			}
			if (!state.dragging) return;
			state.drag.stop();
			state.gesture.complete(event.x, event.y);
			state.dragging = false;
			event.stopPropagation();
		});

		node.on(UiEventKind.PointerCancel, _ -> {
			state.drag.stop();
			state.pendingLinkDrag = false;
			state.gesture.cancel();
			state.dragging = false;
		});

		node.on(UiEventKind.KeyDown, event -> {
			if (!state.focused) return;
			var command = TextSelectionLogic.isPrimaryCommand(event.modifiers);
			if (command && event.key == UiKey.A) {
				state.selectAll();
				event.preventDefault();
				event.stopPropagation();
			} else if (command && event.key == UiKey.C) {
				if (state.hasSelection()) {
					var selected = state.selectedText();
					if (!selected.isEmpty()) context.clipboard.writeText(selected);
					event.preventDefault();
					event.stopPropagation();
				}
			} else if (event.key == UiKey.Escape && state.hasSelection()) {
				state.clearSelection();
				event.preventDefault();
				event.stopPropagation();
			}
		});

		return node;
	}
}

/** Opts a subtree out of an enclosing `SelectionArea` so descendant `Text` stays non-selectable by default. */
struct SelectionDisabled implements View implements Equatable {
	final child:Child;

	/** Creates a non-selectable boundary around `child`. */
	public function new(child:View) {
		if (child == null) throw Exception("SelectionDisabled requires a child view");
		this.child = Child(child);
	}

	public function build(context:BuildContext):ViewRoot
		return context.withSelectionScope(null, () -> child.view.build(context));
}

/** Lightweight stateful participant mounted automatically for each `Text` inside a `SelectionArea`. */
internal struct SelectionAreaParticipant implements Stateful<SelectionParticipantState> implements Equatable {
	/** Component kind for `Text` participants mounted inside a `SelectionArea`. */
	public static final Kind = StyleType("selection-area-text");

	/** The `Text` description participating in the enclosing `SelectionArea`. */
	public final text:Text;

	public function new(text:Text) {
		this.text = text;
	}

	public function kind():StyleType
		return Kind;

	public function createState(context:BuildContext):SelectionParticipantState
		return SelectionParticipantState(text.value.text);

	public function updateState(state:SelectionParticipantState):Void
		state.adoptText(text.value.text);

	public function body(context:BuildContext, state:SelectionParticipantState):ViewRoot {
		// Depend on per-participant selection/focus revisions so only affected Text nodes rebuild.
		state.version.value;

		final link = text.onLink;
		var node:RenderNode;
		if (link == null) {
			node = text.makeSelectableNode(context, null);
		} else {
			final handler:Handler<(String) -> Void> = link;
			node = text.makeSelectableNode(context, target -> handler.call(target));
		}

		final rawText = text.value.text;
		final total = rawText.codePointCount();
		final baseRuns = node.textRuns;
		final shapingRuns = baseRuns != null && baseRuns.shaping.length > 0 ? baseRuns.shaping : null;

		var areaScope = context.selectionScope as? SelectionAreaScope;
		var area = areaScope?.state;
		state.attach(area, node, rawText, shapingRuns);

		var selStart = state.selStart.clamp(0, total);
		var selEnd = state.selEnd.clamp(0, total);
		var hasSelection = selStart < selEnd;
		if (hasSelection) {
			var areaFocused = area != null && area.focused;
			var selColor = areaFocused ? context.theme.textSelection : context.theme.textSelectionInactive;
			node.textRuns = TextSelectionLogic.mergeSelectionRuns(baseRuns, selStart, selEnd, selColor);
		}

		node.cursor = CursorShape.Text;
		node.semantics = Semantics(AccessibilityRole.Text, text.value.spokenText(), hasSelection ? rawText : null,
			selectionStart: hasSelection ? selStart : -1, selectionEnd: hasSelection ? selEnd : -1);

		return node;
	}
}

private class AreaHit {
	public function new(public final participant:SelectionParticipantState, public final hit:TextHit) {}
}

/** Internal `SelectionScope` token linking a `BuildContext` subtree to its owning `SelectionAreaState`. */
internal class SelectionAreaScope implements SelectionScope {
	public function new(public final state:SelectionAreaState) {}
}

/** Retained state for one `SelectionArea` mount, coordinating multi-node selection across participating `Text` nodes. */
class SelectionAreaState implements Disposable implements BuildCallbacks {
	/** Internal selection scope token propagated down `BuildContext`. */
	internal final scope:SelectionAreaScope;

	/** Tracks whether any participant currently has a non-empty selection (controls `onPointerDownOutside`). */
	internal final hasSelectionSignal:Signal<Bool> = Signal(false);

	internal var areaNode:Null<RenderNode> = null;
	internal var focused:Bool = false;
	internal var dragging:Bool = false;
	internal var pendingLinkDrag:Bool = false;
	internal var downX:Float = 0.0;
	internal var downY:Float = 0.0;
	internal var disposed:Bool = false;

	internal final gesture:SelectionGesture = SelectionGesture();
	internal final drag:SelectionDragController = SelectionDragController();

	final participantsById:IntNodeMap<SelectionParticipantState> = IntNodeMap(16);

	var anchorId:Int = 0;
	var anchorOffset:Int = 0;
	var focusId:Int = 0;
	var focusOffset:Int = 0;
	var gestureParticipantId:Int = 0;
	var downParticipantId:Int = 0;
	var downOffset:Int = 0;
	var activeSelection:Bool = false;
	var lastHitParticipantId:Int = 0;

	internal function new() {
		scope = SelectionAreaScope(this);
	}

	internal function registerParticipant(id:Int, participant:SelectionParticipantState):Void {
		participantsById.set(id, participant);
	}

	internal function unregisterParticipant(id:Int, participant:SelectionParticipantState):Void {
		if (disposed) return;
		var current = participantsById.get(id);
		if (current == participant) participantsById.remove(id);
		if (anchorId == id) {
			anchorId = 0;
			anchorOffset = 0;
		}
		if (focusId == id) {
			focusId = 0;
			focusOffset = 0;
		}
		if (gestureParticipantId == id) gestureParticipantId = 0;
		if (lastHitParticipantId == id) lastHitParticipantId = 0;
	}

	internal function participantForNode(node:RenderNode):Null<SelectionParticipantState> {
		var participant = participantsById.get(node.id.value);
		return participant != null && !participant.disposed && participant.node == node ? participant : null;
	}

	internal function onParticipantTextChanged(participant:SelectionParticipantState):Void {
		if (disposed) return;
		var id = participant.nodeId;
		if (anchorId == id) {
			anchorId = 0;
			anchorOffset = 0;
		}
		if (focusId == id) {
			focusId = 0;
			focusOffset = 0;
		}
		if (gestureParticipantId == id) gestureParticipantId = 0;
	}

	internal inline function hasSelection():Bool
		return activeSelection;

	internal function setFocused(next:Bool):Void {
		if (focused == next) return;
		focused = next;
		if (activeSelection) {
			for (participant in collectParticipants()) {
				if (participant.hasSelection()) participant.changed();
			}
		}
	}

	internal function handleBlur():Void {
		drag.stop();
		dragging = false;
		pendingLinkDrag = false;
		gesture.cancel();
		var wasFocused = focused;
		focused = false;
		if (!clearSelection() && wasFocused) {
			// Nothing selected; no participant rebuild needed.
		}
	}

	internal function handleOutsidePointerDown():Void {
		drag.stop();
		dragging = false;
		pendingLinkDrag = false;
		gesture.cancel();
		clearSelection();
	}

	internal function beginPendingLinkDrag(participant:SelectionParticipantState, hit:TextHit,
			x:Float, y:Float):Void {
		gesture.cancel();
		dragging = false;
		pendingLinkDrag = true;
		downX = x;
		downY = y;
		downParticipantId = participant.nodeId;
		downOffset = hit.offset;
	}

	internal function promotePendingLinkDrag(fonts:Null<FontCollection>, x:Float, y:Float):Void {
		pendingLinkDrag = false;
		dragging = true;
		gesture.cancel();
		gesture.granularity = 1;
		gestureParticipantId = downParticipantId;
		anchorId = downParticipantId;
		anchorOffset = downOffset;
		focusId = downParticipantId;
		focusOffset = downOffset;
		gesture.anchor(downOffset, downOffset);
		extendDrag(fonts, x, y);
	}

	internal function beginPointerSelection(participant:SelectionParticipantState, hit:TextHit,
			timestamp:Float, x:Float, y:Float, extend:Bool, allowMultiClick:Bool = true):Void {
		lastHitParticipantId = participant.nodeId;
		if (extend && anchorId != 0) {
			gesture.cancel();
			gesture.granularity = 1;
			gestureParticipantId = anchorId;
			focusId = participant.nodeId;
			focusOffset = hit.offset;
			dragging = true;
			applySelection();
			return;
		}
		if (extend) gesture.cancel();
		var clicks = (!allowMultiClick || extend) ? 1 : TextSelectionLogic.registerLayoutClick(gesture, hit,
			timestamp, x, y, participant.nodeId + ":");
		var span = TextSelectionLogic.beginSelection(gesture, hit, clicks, false, hit.offset, hit.position.affinity);
		gestureParticipantId = participant.nodeId;
		anchorId = participant.nodeId;
		anchorOffset = span.anchor;
		focusId = participant.nodeId;
		focusOffset = span.focus;
		dragging = true;
		applySelection();
	}

	internal function extendDrag(fonts:Null<FontCollection>, x:Float, y:Float):Void {
		var areaHit = hitTestArea(fonts, x, y, true);
		if (areaHit == null) return;
		var target = areaHit.participant;
		var hit = areaHit.hit;
		lastHitParticipantId = target.nodeId;

		if (anchorId == 0) {
			anchorId = target.nodeId;
			anchorOffset = hit.offset;
			focusId = target.nodeId;
			focusOffset = hit.offset;
			applySelection();
			return;
		}

		if (gesture.granularity > 1 && target.nodeId == gestureParticipantId) {
			var span = TextSelectionLogic.extendSelection(gesture, hit, anchorOffset, 0);
			anchorId = target.nodeId;
			anchorOffset = span.anchor;
			focusId = target.nodeId;
			focusOffset = span.focus;
			applySelection();
			return;
		}

		if (gesture.granularity > 1 && gestureParticipantId != 0) {
			var ordered = collectParticipants();
			var gestureIndex = indexOfParticipant(ordered, gestureParticipantId);
			var targetIndex = indexOfParticipant(ordered, target.nodeId);
			if (gestureIndex >= 0 && targetIndex >= 0) {
				var targetOffset = hit.offset;
				var layout = hit.layout;
				if (layout != null && hit.count > 0) {
					if (gesture.granularity == 2) {
						var word = layout.wordRange(hit.position);
						targetOffset = targetIndex > gestureIndex
							? word[1].clamp(0, hit.count) : word[0].clamp(0, hit.count);
					} else if (gesture.granularity == 3) {
						var line = layout.lineRangeAt(hit.offset);
						targetOffset = targetIndex > gestureIndex
							? line.end.clamp(0, hit.count) : line.start.clamp(0, hit.count);
					}
				}
				anchorId = gestureParticipantId;
				anchorOffset = targetIndex > gestureIndex ? gesture.anchorFirst : gesture.anchorLast;
				focusId = target.nodeId;
				focusOffset = targetOffset;
				applySelection();
				return;
			}
		}

		focusId = target.nodeId;
		focusOffset = hit.offset;
		applySelection();
	}

	internal function selectAll():Bool {
		var ordered = collectParticipants();
		if (ordered.length == 0) return false;
		var first = ordered[0];
		var last = ordered[ordered.length - 1];
		anchorId = first.nodeId;
		anchorOffset = 0;
		focusId = last.nodeId;
		focusOffset = last.shownCodePointCount();
		gesture.cancel();
		gesture.granularity = 1;
		return applySelection(ordered);
	}

	internal function clearSelection():Bool {
		var had = activeSelection || anchorId != 0 || focusId != 0;
		anchorId = 0;
		anchorOffset = 0;
		focusId = 0;
		focusOffset = 0;
		gestureParticipantId = 0;
		var anyChanged = false;
		for (participant in collectParticipants()) {
			if (participant.setRange(0, 0)) anyChanged = true;
		}
		if (activeSelection) {
			activeSelection = false;
			hasSelectionSignal.value = false;
		}
		return had || anyChanged;
	}

	internal function selectedText():String {
		if (!activeSelection) return "";
		var ordered = collectParticipants();
		var parts:Array<String> = [];
		for (participant in ordered) {
			var piece = participant.selectedText();
			if (!piece.isEmpty()) parts.push(piece);
		}
		return parts.join("\n");
	}

	internal function scrollForDrag(delta:Float):Bool {
		var root = areaNode;
		if (root != null && TextSelectionLogic.scrollAncestor(root, delta)) return true;
		if (lastHitParticipantId != 0) {
			var participant = participantsById.get(lastHitParticipantId);
			var node = participant?.node;
			if (node != null && TextSelectionLogic.scrollAncestor(node, delta)) return true;
		}
		return false;
	}

	internal function hitTestArea(fonts:Null<FontCollection>, x:Float, y:Float, clampToClip:Bool):Null<AreaHit> {
		var ordered = collectParticipants();
		if (ordered.length == 0) return null;

		var sampleY = y;
		var rootGeometry = areaNode?.resolved;
		if (clampToClip && rootGeometry != null && rootGeometry.clipBounds.height > 0.0) {
			var clip = rootGeometry.clipBounds;
			sampleY = clip.y.max((clip.y + clip.height).min(y));
		}

		// Pass 1: exact hit inside a participant's viewport bounds.
		for (participant in ordered) {
			var geometry = participant.node?.resolved;
			if (geometry == null || !geometry.canMapViewport()) continue;
			var bounds = geometry.viewportBounds();
			if (x >= bounds.x && x <= bounds.x + bounds.width
				&& sampleY >= bounds.y && sampleY <= bounds.y + bounds.height) {
				var hit = participant.hitTest(fonts, x, sampleY, clampToClip);
				if (hit != null) return AreaHit(participant, hit);
			}
		}

		// Pass 2: same horizontal band as one or more participants (pick nearest horizontally).
		var bestBand:Null<SelectionParticipantState> = null;
		var bestBandDx = 0.0;
		for (participant in ordered) {
			var geometry = participant.node?.resolved;
			if (geometry == null || !geometry.canMapViewport()) continue;
			var bounds = geometry.viewportBounds();
			if (sampleY >= bounds.y && sampleY <= bounds.y + bounds.height) {
				var dx = x < bounds.x
					? bounds.x - x : (x > bounds.x + bounds.width ? x - (bounds.x + bounds.width) : 0.0);
				if (bestBand == null || dx < bestBandDx) {
					bestBand = participant;
					bestBandDx = dx;
				}
			}
		}
		if (bestBand != null) {
			var hit = bestBand.hitTest(fonts, x, sampleY, clampToClip);
			if (hit != null) return AreaHit(bestBand, hit);
		}

		// Pass 3: above all, below all, or in a vertical gap between participants.
		var firstLaidOut:Null<SelectionParticipantState> = null;
		var lastLaidOut:Null<SelectionParticipantState> = null;
		var minTop = 0.0;
		var maxBottom = 0.0;
		var lastAbove:Null<SelectionParticipantState> = null;

		for (participant in ordered) {
			var geometry = participant.node?.resolved;
			if (geometry == null || !geometry.canMapViewport()) continue;
			var bounds = geometry.viewportBounds();
			if (firstLaidOut == null) {
				firstLaidOut = participant;
				minTop = bounds.y;
				maxBottom = bounds.y + bounds.height;
			} else {
				if (bounds.y < minTop) minTop = bounds.y;
				if (bounds.y + bounds.height > maxBottom) maxBottom = bounds.y + bounds.height;
			}
			lastLaidOut = participant;
			if (bounds.y + bounds.height <= sampleY) lastAbove = participant;
		}

		if (firstLaidOut == null || lastLaidOut == null) return null;
		if (sampleY < minTop) {
			return AreaHit(firstLaidOut, TextHit(TextPosition(0, 0), 0, null, firstLaidOut.shownCodePointCount()));
		}
		if (sampleY > maxBottom) {
			var endCount = lastLaidOut.shownCodePointCount();
			return AreaHit(lastLaidOut, TextHit(TextPosition(endCount, 0), endCount, null, endCount));
		}
		var boundary = lastAbove ?? firstLaidOut;
		var offset = lastAbove != null ? boundary.shownCodePointCount() : 0;
		return AreaHit(boundary, TextHit(TextPosition(offset, 0), offset, null, boundary.shownCodePointCount()));
	}

	function applySelection(?existingOrdered:Array<SelectionParticipantState>):Bool {
		var ordered = existingOrdered ?? collectParticipants();
		var aIdx = indexOfParticipant(ordered, anchorId);
		var fIdx = indexOfParticipant(ordered, focusId);
		if (aIdx < 0 || fIdx < 0) {
			return clearSelection();
		}

		var startIdx:Int;
		var startOff:Int;
		var endIdx:Int;
		var endOff:Int;
		if (aIdx < fIdx || (aIdx == fIdx && anchorOffset <= focusOffset)) {
			startIdx = aIdx;
			startOff = anchorOffset;
			endIdx = fIdx;
			endOff = focusOffset;
		} else {
			startIdx = fIdx;
			startOff = focusOffset;
			endIdx = aIdx;
			endOff = anchorOffset;
		}

		var anyChanged = false;
		var anySelected = false;
		for (index in 0...ordered.length) {
			var participant = ordered[index];
			var count = participant.shownCodePointCount();
			var pStart = 0;
			var pEnd = 0;
			if (index == startIdx && index == endIdx) {
				pStart = startOff.clamp(0, count);
				pEnd = endOff.clamp(0, count);
			} else if (index == startIdx) {
				pStart = startOff.clamp(0, count);
				pEnd = count;
			} else if (index == endIdx) {
				pStart = 0;
				pEnd = endOff.clamp(0, count);
			} else if (index > startIdx && index < endIdx) {
				pStart = 0;
				pEnd = count;
			}
			if (pStart < pEnd) anySelected = true;
			if (participant.setRange(pStart, pEnd)) anyChanged = true;
		}

		if (activeSelection != anySelected) {
			activeSelection = anySelected;
			hasSelectionSignal.value = anySelected;
		}
		return anyChanged;
	}

	function collectParticipants():Array<SelectionParticipantState> {
		var result:Array<SelectionParticipantState> = [];
		var root = areaNode;
		if (root == null) return result;
		root.walk(node -> {
			var participant = participantsById.get(node.id.value);
			if (participant != null && !participant.disposed && participant.node == node) {
				result.push(participant);
			}
		});
		return result;
	}

	static function indexOfParticipant(ordered:Array<SelectionParticipantState>, nodeId:Int):Int {
		if (nodeId == 0) return -1;
		for (index in 0...ordered.length) {
			if (ordered[index].nodeId == nodeId) return index;
		}
		return -1;
	}

	/** Releases references to the current build's render nodes and drag callbacks. */
	public function releaseBuild():Void {
		drag.releaseBuild();
		areaNode = null;
		dragging = false;
		pendingLinkDrag = false;
	}

	/** Disposes drag animations and clears registered participants when the selection area unmounts. */
	public function dispose():Void {
		drag.dispose();
		areaNode = null;
		participantsById.clear();
		disposed = true;
	}
}

/** Retained state for one `Text` participating inside a `SelectionArea`. */
internal class SelectionParticipantState implements Disposable implements BuildCallbacks {
	/** Bumped only when this participant's selection range or highlight color changes. */
	public final version:Signal<Int> = Signal(0);

	var changes:Int = 0;

	public var nodeId:Int = 0;
	public var node:Null<RenderNode> = null;
	public var rawText:String = "";
	public var shapingRuns:Null<Array<TextShapingRun>> = null;
	public var selStart:Int = 0;
	public var selEnd:Int = 0;
	public var disposed:Bool = false;

	var area:Null<SelectionAreaState> = null;
	var lastText:String;
	final layoutCache:TextLayoutCache = TextLayoutCache();

	public function new(initialText:String) {
		lastText = initialText ?? "";
		rawText = lastText;
	}

	public function changed():Void
		version.value = ++changes;

	public function attach(nextArea:Null<SelectionAreaState>, nextNode:RenderNode, text:String,
			shaping:Null<Array<TextShapingRun>>):Void {
		var nextId = nextNode.id.value;
		if (area != nextArea || nodeId != nextId) {
			if (area != null && nodeId != 0) area.unregisterParticipant(nodeId, this);
			area = nextArea;
			nodeId = nextId;
			nextArea?.registerParticipant(nextId, this);
		} else {
			nextArea?.registerParticipant(nextId, this);
		}
		node = nextNode;
		rawText = text;
		shapingRuns = shaping;
	}

	/** Clears stale selection safely when this participant's text changes. Idempotent for `updateState`. */
	public function adoptText(next:String):Void {
		var value = next ?? "";
		if (value == lastText) return;
		lastText = value;
		rawText = value;
		selStart = 0;
		selEnd = 0;
		var owner = area;
		owner?.onParticipantTextChanged(this);
	}

	public inline function hasSelection():Bool
		return selStart < selEnd;

	public function setRange(start:Int, end:Int):Bool {
		var nextStart = start < end ? start : 0;
		var nextEnd = start < end ? end : 0;
		if (selStart == nextStart && selEnd == nextEnd) return false;
		selStart = nextStart;
		selEnd = nextEnd;
		changed();
		return true;
	}

	public function shownText():String
		return node?.resolved?.shownText ?? rawText;

	public function shownCodePointCount():Int
		return shownText().codePointCount();

	public function selectedText():String {
		if (!hasSelection()) return "";
		var text = shownText();
		var count = text.codePointCount();
		var start = selStart.clamp(0, count);
		var end = selEnd.clamp(0, count);
		if (start >= end) return "";
		return TextSelectionLogic.sliceCodePoints(text, start, end);
	}

	public function hitTest(fonts:Null<FontCollection>, x:Float, y:Float, clampToClip:Bool):Null<TextHit> {
		var current = node;
		if (current == null) return null;
		return TextSelectionLogic.hitTestTextNode(current, fonts, rawText, shapingRuns, layoutCache,
			x, y, clampToClip);
	}

	public function releaseBuild():Void {
		node = null;
		shapingRuns = null;
	}

	public function dispose():Void {
		if (area != null && !area.disposed && nodeId != 0) {
			area.unregisterParticipant(nodeId, this);
		}
		area = null;
		node = null;
		shapingRuns = null;
		layoutCache.dispose();
		disposed = true;
	}
}
