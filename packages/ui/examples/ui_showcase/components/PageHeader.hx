package components;

import haxeon.ui.theme.TextRole;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.text.Text;

/** Standard Explorer page title and supporting description. */
class PageHeader {
	public static function append(items:Array<Keyed>, title:String, description:String):Void {
		items.push(new Keyed("page-title", new Text(title, null, null, null, TextRole.Heading)));
		items.push(new Keyed("page-description",
			new Text(description, null, null, null, TextRole.Caption)));
	}
}
