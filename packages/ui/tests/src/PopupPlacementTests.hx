import haxeon.ui.Rect;
import haxeon.ui.widgets.overlays.Popup;
import haxeon.ui.widgets.text.Text;

/** A popup opened at a pointer lands on whole layout units, as one opened at a laid-out box's edge does, so it is crisp. */
@:test function popupSnapsAPointerPositionToWholeUnits():Void {
	var popup = new Popup(new Text("Menu"), 100.4, 60.6);
	if (popup.x != 100.0 || popup.y != 61.0)
		throw new Exception('Popup at (100.4, 60.6) placed at (${popup.x}, ${popup.y}), not (100, 61)');
	var anchored = new Popup(new Text("Menu"), anchor: new Rect(10.3, 20.7, 5.5, 0.4));
	var anchor = anchored.anchor;
	if (anchor == null || anchor.x != 10.0 || anchor.y != 21.0 || anchor.width != 6.0 || anchor.height != 0.0)
		throw new Exception('Anchor (10.3, 20.7, 5.5, 0.4) became $anchor, not (10, 21, 6, 0)');
	var whole = new Popup(new Text("Menu"), 228.0, 38.0);
	if (whole.x != 228.0 || whole.y != 38.0) throw new Exception("A whole position moved");
}
