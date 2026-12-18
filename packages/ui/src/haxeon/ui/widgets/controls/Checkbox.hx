package haxeon.ui.widgets.controls;

import haxeon.ui.LayoutStyle;
import haxeon.ui.core.View;

/** Accessible boolean checkbox composed from Haxe layout and paint nodes: a `BinaryControl` with `toggle` false. */
@:forward
abstract Checkbox(BinaryControl) to BinaryControl {
	/** A checkbox labelled `label`, off unless `checked`; `onChange` receives each new value. */
	public function new(label:String, checked:Bool = false,
			?onChange:Bool->Void, ?style:LayoutStyle, ?accessibilityLabel:String, indeterminate:Bool = false,
			enabled:Bool = true, ?styleId:String) {
		this = new BinaryControl(label, checked, false, onChange, style, accessibilityLabel, indeterminate, enabled,
			styleId);
	}

	/** The control as a view, for a parent's children. */
	@:to inline function toView():View
		return this;
}
