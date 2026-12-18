package haxeon.ui.widgets.controls;

import haxeon.ui.LayoutStyle;

/** Accessible switch-style boolean control composed on the Haxe side. */
class Toggle extends BinaryControl {
	/** A switch labelled `label`, off unless `checked`; `onChange` receives each new value. */
	public function new(label:String, checked:Bool = false,
			?onChange:Bool->Void, ?style:LayoutStyle, ?accessibilityLabel:String, indeterminate:Bool = false,
			enabled:Bool = true, ?styleId:String) {
		super(label, checked, true, onChange, style, accessibilityLabel, indeterminate, enabled, styleId);
	}
}
