package components;

import haxeon.ui.LayoutStyle;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Row;

/** Simple responsive row container for peer demo cards. */
class DemoGrid {
	public static function build(key:String, children:Array<Keyed>, style:LayoutStyle):Row
		return new Row(children, style);
}
