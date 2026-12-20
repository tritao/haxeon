package components;

import haxeon.ui.theme.TextRole;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.text.Text;

/** Standard Explorer page title and supporting description. */
class PageHeader {
	public static function append(items:Array<Keyed>, title:String, description:String):Void {
		items.push(Keyed("page-title", Text(title, null, null, null, TextRole.Heading)));
		items.push(Keyed("page-description",
			Text(description, null, null, null, TextRole.Caption)));
	}
}
