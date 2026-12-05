// Rejected with: E1009: Type mismatch for argument 1 to "haxeon.ui.style.StyleBuilder.setInteger"
import haxeon.ui.style.StyleBuilder;
import haxeon.ui.style.StyleProperty;
function main():Int {
	var style = new StyleBuilder();
	style.setInteger(StyleProperty.Direction, 0, null);
	return 42;
}
