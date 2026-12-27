import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.icons.IconName;
import haxeon.ui.widgets.Icon;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.IconButton;
import haxeon.ui.widgets.text.Text;
import std.test.Expect;

/** Final component inputs include whether there is an action, authored style and accessible presentation. */
class ScopeInputsMain {
	static var invoked = 0;
	static function action():Void invoked++;
	static function otherAction():Void invoked += 2;
	public static function scopeInputs():Void {
		var activate = action;
		var alternate = otherAction;
		var left = new Button("Save", null, activate);
		var equal = new Button("Save", null, activate);
		if (left != equal || equal != left) return Expect.fail("check 1");
		// A new callback alone keeps the body, which calls callbacks through the latest description; only presence counts.
		if (left != new Button("Save", null, alternate)) return Expect.fail("check 2");
		if (left == new Button("Save", null, null)) return Expect.fail("check 14");
		if (left == new Button("Save", onClick: activate, enabled: false))
			return Expect.fail("check 3");
		var style = new LayoutStyle();
		style.width = LayoutAxis.fixed(90);
		if (left == new Button("Save", style, activate)) return Expect.fail("check 4");
		if (left == new Button("Save", onClick: activate, accessibilityLabel: "Save document"))
			return Expect.fail("check 5");
		if (left == new Button("Save", onClick: activate, selected: true))
			return Expect.fail("check 6");
		var classed = new Button("Save", onClick: activate, classes: [TestStyles.ToolbarClass]);
		if (classed != new Button("Save", onClick: activate, classes: [TestStyles.ToolbarClass]))
			return Expect.fail("check 12");
		if (classed == new Button("Save", onClick: activate, classes: [TestStyles.OtherClass]))
			return Expect.fail("check 13");
		// Child views are compared as descriptions: equal struct views made again are the same child.
		var described = new Button("Save", onClick: activate, leadingView: new Icon(IconName.Check),
			labelView: new Text("Save"));
		if (described != new Button("Save", onClick: activate, leadingView: new Icon(IconName.Check),
			labelView: new Text("Save"))) {
			return Expect.fail("check 15");
		}
		if (described == new Button("Save", onClick: activate, leadingView: new Icon(IconName.Check),
			labelView: new Text("Saved"))) {
			return Expect.fail("check 16");
		}
		var icon = new IconButton(IconName.Check, "Save", activate);
		var equalIcon = new IconButton(IconName.Check, "Save", activate);
		// Descriptions of two kinds are never equal, as the framework compares them through `Equatable`.
		var iconValue:Equatable = icon, buttonValue:Equatable = left;
		if (icon != equalIcon || iconValue == buttonValue) return Expect.fail("check 7");
		if (icon != new IconButton(IconName.Check, "Save", alternate))
			return Expect.fail("check 8");
		var unequal = false;
		Expect.noAllocations("scope-inputs", () -> {
			for (_ in 0...1024) {
				if (left != equal || icon != equalIcon)
					unequal = true;
			}
		});
		if (unequal) return Expect.fail("check 9");
		return invoked == 0 ? 42 : 11;
	}
}

@:test function scopeInputs():Void
	ScopeInputsMain.scopeInputs();
