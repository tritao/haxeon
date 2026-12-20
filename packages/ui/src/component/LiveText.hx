package haxeon.ui.component;
import haxeon.ui.Color;
import haxeon.ui.LayoutStyle;
import haxeon.ui.StyledText;
import haxeon.ui.core.Builder;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.ViewRoot;

import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.View;
import haxeon.ui.theme.TextRole;
import haxeon.ui.widgets.text.Text;

/** Mount a text node and update its value from a tracked getter. */
struct LiveText implements View implements Equatable {
	final read:Builder<Void->StyledText>;
	final style:Null<LayoutStyle>;
	final color:Null<Color>;
	final textStyle:Null<TextStyleOverride>;
	final role:Null<TextRole>;

	/**
	 * A text node keyed `key` whose text is `read()`, updated in place, spans and all, when what `read` depends on
	 * changes.
	 */
	public function new(final key:String, escaping read:Void->StyledText, ?style:LayoutStyle, ?color:Color,
			?textStyle:TextStyleOverride, ?role:TextRole) {
		if (key == null || key.isEmpty() || read == null) throw Exception("A text binding needs a key and getter");
		this.read = Builder(read);
		this.style = style;
		this.color = color;
		this.textStyle = textStyle;
		this.role = role;
	}
	public function build(context:BuildContext):ViewRoot {
		var binding = context.liveTextBinding(key, read.call);
		binding.rebind(read.call);
		var text = Text(binding.value, style, color, textStyle, role);
		var node = text.makeLiveNode(context);
		binding.attach(cast node);
		return node;
	}
}
