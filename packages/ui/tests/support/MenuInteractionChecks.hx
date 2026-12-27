import haxeon.ui.LayoutFrame;
import haxeon.ui.core.NodeId;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.overlays.Menu;

/** Behavioral coverage for opening modality, navigation, activation and dismissal. */
class MenuInteractionChecks {
	static function focusedOn(context:UiContext, id:NodeId):Bool {
		var focused = context.focus.focusedId;
		return focused != null && focused.equals(id);
	}

	public static function run(context:UiContext):Void {
		var dialogFrame = new LayoutFrame(320.0, 240.0);
		var returnFocusView = new Button("Menu origin", null, null);
		// Pointer invocation owns keyboard focus without choosing an action.
		var origin = context.submit(returnFocusView, dialogFrame);
		if (!context.focusWidget(origin.id)) throw new Exception("Menu origin must accept focus");
		var pointerChoice = "";
		var menuFocusLabel = function():String {
			var focused = context.focus.focusedNode();
			return focused == null || focused.semantics == null ? "" : (focused.semantics.label ?? "");
		};
		var pointerDismissals = 0;
		function pointerMenuView(selectFirstOnOpen:Bool):Menu
			return new Menu([new MenuItem("disabled-first", "Unavailable", null, false),
				new MenuItem("first", "First", () -> {
					pointerChoice = "first";
				}), new MenuItem("disabled-middle", "Unavailable", null, false),
					new MenuItem("last", "Last", () -> {
				pointerChoice = "last";
			})], 16.0, 16.0, () -> {
				pointerDismissals++;
			}, selectFirstOnOpen:);
		var pointerMenu = pointerMenuView(false);
		var pointerRoot = context.submit(pointerMenu, dialogFrame);
		if (context.focus.focusedId == null || !context.focus.focusedId.equals(pointerRoot.id))
			throw new Exception("Pointer menu must focus the menu without selecting an item");
		context.key(UiEventKind.KeyDown, UiKey.Enter);
		context.key(UiEventKind.KeyDown, UiKey.Space);
		if (pointerChoice != ""
			|| pointerDismissals != 0) {
			throw new Exception("An unselected menu must ignore Enter and Space");
		}
		context.key(UiEventKind.KeyDown, UiKey.Down);
		if (menuFocusLabel() != "First") throw new Exception("Down must select the first enabled action");
		pointerRoot = context.submit(pointerMenu, dialogFrame);
		if (menuFocusLabel() != "First") throw new Exception("Rebuilding a menu must preserve its selection");
		context.key(UiEventKind.KeyRepeat, UiKey.Down);
		if (menuFocusLabel() != "Last") throw new Exception("Held Down must skip disabled actions");
		context.key(UiEventKind.KeyRepeat, UiKey.Up);
		if (menuFocusLabel() != "First") throw new Exception("Held Up must skip disabled actions");
		context.key(UiEventKind.KeyDown, UiKey.Up);
		if (menuFocusLabel() != "Last") throw new Exception("Up must wrap past disabled actions");
		context.key(UiEventKind.KeyDown, UiKey.Enter);
		if (pointerChoice != "last"
			|| pointerDismissals != 1) {
			throw new Exception("Enter must activate the selected action exactly once");
		}
		origin = context.submit(returnFocusView, dialogFrame);
		if (!focusedOn(context, origin.id))
			throw new Exception("Menu dismissal must restore the originating focus");
		pointerRoot = context.submit(pointerMenu, dialogFrame);
		if (!focusedOn(context, pointerRoot.id))
			throw new Exception("Reopening a pointer menu must clear the previous selection");
		context.key(UiEventKind.KeyDown, UiKey.Up);
		if (menuFocusLabel() != "Last")
			throw new Exception("Up from an unselected menu must select the last enabled action");
		var firstPointerItem:Null<RenderNode> = null;
		pointerRoot.walk(node -> {
			if (node.semantics != null && node.semantics.role == AccessibilityRole.MenuItem
				&& node.semantics.label == "First") {
				firstPointerItem = node;
			}
		});
		if (firstPointerItem == null) throw new Exception("Missing first menu item");
		var firstItemId = firstPointerItem.id;
		var firstBounds = firstPointerItem.globalBounds();
		context.pointerMove(firstBounds.x + firstBounds.width / 2, firstBounds.y + firstBounds.height / 2);
		if (!focusedOn(context, firstItemId))
			throw new Exception("Pointer movement must replace the keyboard selection");
		context.key(UiEventKind.KeyDown, UiKey.Escape);
		if (pointerDismissals != 2) throw new Exception("Escape must dismiss an unactivated menu");
		context.submit(returnFocusView, dialogFrame);
		// Opened from the keyboard, the same menu selects its first enabled action.
		pointerMenu = pointerMenuView(true);
		context.submit(pointerMenu, dialogFrame);
		if (menuFocusLabel() != "First")
			throw new Exception("Keyboard invocation must select the first enabled action");
		context.pointerMove(1.0, 1.0);
		var backdropFocus = menuFocusLabel();
		if (backdropFocus != "First")
			throw new Exception('Moving over the backdrop must preserve keyboard selection. Focus: $backdropFocus');
		context.pointerMove(firstBounds.x + firstBounds.width / 2, firstBounds.y + firstBounds.height / 2);
		context.pointerMove(1.0, 1.0);
		if (menuFocusLabel() != "Menu")
			throw new Exception("Moving from an item to the backdrop must clear pointer selection");
		context.submit(returnFocusView, dialogFrame);
		var emptyDismissals = 0;
		var emptyMenuRoot = context.submit(new Menu([], 16.0, 16.0, () -> {
			emptyDismissals++;
		}), dialogFrame);
		if (!focusedOn(context, emptyMenuRoot.id))
			throw new Exception("Empty menus must own keyboard focus");
		context.key(UiEventKind.KeyDown, UiKey.Down);
		context.key(UiEventKind.KeyDown, UiKey.Enter);
		context.key(UiEventKind.KeyDown, UiKey.Escape);
		if (emptyDismissals != 1) throw new Exception("Empty menus must ignore activation and support Escape");
		context.submit(returnFocusView, dialogFrame);
	}
}
