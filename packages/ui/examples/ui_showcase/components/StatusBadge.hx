package components;

import haxeon.ui.Color;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.text.Text;

/** Colored status line used for visible-range and live demo feedback. */
class StatusBadge {
	public static function build(key:String, label:String, color:Color):Keyed
		return new Keyed(key, new Text(label, null, color));
}
