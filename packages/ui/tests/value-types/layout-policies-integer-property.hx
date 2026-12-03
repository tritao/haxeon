// Rejected with: E1009: Type mismatch for argument 1 to "haxeon.ui.style.ComputedStyle.setInteger"
import haxeon.ui.style.ComputedStyle;
import haxeon.ui.style.StyleProperty;
function main():Int {
	var style = new ComputedStyle();
	style.setInteger(StyleProperty.Direction, 0, null);
	return 42;
}
