package haxeon.ui.widgets.controls;

import haxeon.ui.LayoutStyle;
import haxeon.ui.core.View;

/** Accessible switch-style boolean control composed on the Haxe side: a `BinaryControl` with `toggle` true. */
@:forward
abstract Toggle(BinaryControl) to BinaryControl {
	/** A switch labelled `label`, off unless `checked`; `onChange` receives each new value. */
	public function new(label:String, checked:Bool = false,
			?onChange:Bool->Void, ?style:LayoutStyle, ?accessibilityLabel:String, indeterminate:Bool = false,
			enabled:Bool = true, ?styleId:String) {
		this = new BinaryControl(label, checked, true, onChange, style, accessibilityLabel, indeterminate, enabled,
			styleId);
	}

	/** The control as a view, for a parent's children. */
	@:to inline function toView():View
		return this;
}
