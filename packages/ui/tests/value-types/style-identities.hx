import haxeon.ui.style.StyleClass;
import haxeon.ui.style.StyleSheet.StyleSelector;
import haxeon.ui.style.StyleTarget;
import haxeon.ui.style.StyleType;

final Card = new StyleType("card");
final Raised = new StyleClass("raised");

function main():Int {
	var target = new StyleTarget(Card, "first", null, [Raised]);
	if (!StyleSelector.widget(Card).className(Raised).matches(target)) return 1;
	if (StyleSelector.widget(new StyleType("panel")).matches(target)) return 2;
	if (!target.hasClass(Raised) || target.widgetType != Card.name) return 3;
	return 42;
}
