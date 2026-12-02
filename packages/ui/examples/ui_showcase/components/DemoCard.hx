package components;

import haxeon.ui.Color;
import haxeon.ui.core.View;

import haxeon.ui.LayoutStyle;
import haxeon.ui.theme.TextRole;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.text.Text;

/** Overview card composed from ordinary NativeKit layout and text widgets. */
class DemoCard {
	public static function build(key:String, title:String, value:String, description:String,
			style:LayoutStyle, eyebrowColor:Color):Column
		return withDescription(key, title, value, new Text(description, null, null, null, TextRole.Caption), style,
			eyebrowColor);

	/** A card whose description is a view of its own, such as a caption that follows live readings. */
	public static function withDescription(key:String, title:String, value:String, description:View,
			style:LayoutStyle, eyebrowColor:Color):Column {
		return new Column(key, [
			new KeyedView("eyebrow", new Text(title, null, eyebrowColor, null, TextRole.Label)),
			new KeyedView("value", new Text(value, null, null, null, TextRole.Heading)),
			new KeyedView("description", description)
		], style);
	}
}
