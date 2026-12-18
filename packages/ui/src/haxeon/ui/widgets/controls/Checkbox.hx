package haxeon.ui.widgets.controls;

import haxeon.ui.LayoutStyle;

/** Accessible boolean checkbox composed from Haxe layout and paint nodes. */
class Checkbox extends BinaryControl {
	/** A checkbox labelled `label`, off unless `checked`; `onChange` receives each new value. */
	public function new(label:String, checked:Bool = false,
			?onChange:Bool->Void, ?style:LayoutStyle, ?accessibilityLabel:String, indeterminate:Bool = false,
			enabled:Bool = true, ?styleId:String) {
		super(label, checked, false, onChange, style, accessibilityLabel, indeterminate, enabled, styleId);
	}
}
