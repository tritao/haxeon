import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.icons.IconName;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.IconButton;
import std.test.Expect;

/** Final component inputs include whether there is an action, authored style and accessible presentation. */
class ScopeInputsMain {
	static var invoked = 0;
	static function action():Void invoked++;
	static function otherAction():Void invoked += 2;
	public static function scopeInputs():Void {
		var activate = action;
		var alternate = otherAction;
		var left = new Button("Save", null, activate, "save");
		var equal = new Button("Save", null, activate, "save");
		if (!left.inputsEqual(equal) || !equal.inputsEqual(left)) return Expect.fail("check 1");
		// A new callback alone keeps the body, which calls callbacks through the latest description; only presence counts.
		if (!left.inputsEqual(new Button("Save", null, alternate, "save"))) return Expect.fail("check 2");
		if (left.inputsEqual(new Button("Save", null, null, "save"))) return Expect.fail("check 14");
		if (left.inputsEqual(new Button("Save", null, activate, "save", false))) return Expect.fail("check 3");
		var style = new LayoutStyle();
		style.width = LayoutAxis.fixed(90);
		if (left.inputsEqual(new Button("Save", style, activate, "save"))) return Expect.fail("check 4");
		if (left.inputsEqual(new Button("Save",
			null,
			activate,
			"save",
			null,
			null,
			null,
			null,
			null,
			null,
			null,
			null,
			null,
			null,
			null,
			"Save document"))) return Expect.fail("check 5");
		if (left.inputsEqual(new Button("Save", null, activate, "save", null, null, true)))
			return Expect.fail("check 6");
		var classed = new Button("Save", null, activate, "save", null, null, null, ["toolbar"]);
		if (!classed.inputsEqual(new Button("Save", null, activate, "save", null, null, null, ["toolbar"])))
			return Expect.fail("check 12");
		if (classed.inputsEqual(new Button("Save", null, activate, "save", null, null, null, ["other"])))
			return Expect.fail("check 13");
		var icon = new IconButton("save-icon", IconName.Check, "Save", activate);
		var equalIcon = new IconButton("save-icon", IconName.Check, "Save", activate);
		if (!icon.inputsEqual(equalIcon) || left.inputsEqual(icon)
			|| icon.inputsEqual(left)) return Expect.fail("check 7");
		if (!icon.inputsEqual(new IconButton("save-icon", IconName.Check, "Save", alternate)))
			return Expect.fail("check 8");
		var unequal = false;
		Expect.noAllocations("scope-inputs", () -> {
			for (_ in 0...1024)
				if (!left.inputsEqual(equal) || !icon.inputsEqual(equalIcon))
					unequal = true;
		});
		if (unequal) return Expect.fail("check 9");
		return invoked == 0 ? 42 : 11;
	}
}

@:test function scopeInputs():Void
	ScopeInputsMain.scopeInputs();
