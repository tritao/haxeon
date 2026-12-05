import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Transform2D;
import haxeon.ui.style.ComputedStyle;
import haxeon.ui.style.StyleBuilder;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleProperty.StyleColorProperty;
import haxeon.ui.style.StyleResolver;
import haxeon.ui.style.StyleTarget;
import haxeon.ui.style.StyleValue;
import std.math.Constants;

function checkAnimationDeadlines():Int {
	var scheduler = new haxeon.ui.animation.AnimationScheduler(), visible = false;
	var delay = new haxeon.ui.widgets.overlays.Tooltip.TooltipHoverDelay(scheduler, value -> visible = value);
	delay.start();
	if (scheduler.needsFrame || scheduler.waitSeconds() != 0.8) return 12;
	scheduler.advance(0.4);
	if (visible || scheduler.needsFrame) return 13;
	scheduler.advance(0.41);
	if (!visible || scheduler.activeCount != 0) return 14;
	delay.start();
	delay.cancel();
	if (visible || scheduler.activeCount != 0) return 15;
	delay.durationSeconds = 0;
	delay.start();
	if (!scheduler.needsFrame) return 16;
	scheduler.advance(0);
	if (!visible || scheduler.activeCount != 0) return 17;
	delay.dispose();
	return 0;
}

function main():Int {
	var deadline = checkAnimationDeadlines();
	if (deadline != 0) return deadline;
	var declared = StyleValue.background(Color.rgba(0.1, 0.2, 0.3, 1));
	var generic = StyleValue.color(StyleProperty.Background, Color.rgba(0.1, 0.2, 0.3, 1));
	if (!declared.sameAs(generic) || !generic.sameAs(declared)) return 4;
	var font = StyleValue.fontSize(14.0), genericFont = StyleValue.number(StyleProperty.FontSize, 14.0);
	if (!font.sameAs(genericFont) || !genericFont.sameAs(font)) return 5;
	var inspected:Color = cast declared.inspect();
	if (inspected.red != 0.1) return 6;
	var custom = new StyleColorProperty("custom-color", Color.rgba(0, 0, 0), false, StyleImpact.Paint,
		null, (left, right) -> left.red == right.red);
	var customFirst = StyleValue.color(custom, Color.rgba(0.1, 0.2, 0.3));
	var customSecond = StyleValue.color(custom, Color.rgba(0.1, 0.5, 0.6));
	if (!customFirst.sameAs(customSecond)) return 7;
	var applying = new StyleBuilder();
	declared.applyTo(applying, null);
	StyleValue.width(LayoutAxis.fixed(42)).applyTo(applying, null);
	var appliedLayout = applying.build().toNodeStyle();
	if (appliedLayout.background.green != 0.2 || appliedLayout.width.value != 42) return 8;
	var direction = StyleValue.direction(LayoutDirection.LeftToRight);
	var genericDirection = StyleValue.direction(LayoutDirection.LeftToRight);
	if (!direction.sameAs(genericDirection)) return 9;
	StyleValue.boolean(StyleProperty.Visible, true).applyTo(applying, null);
	if (!applying.build().getBoolean(StyleProperty.Visible)) return 10;
	var local = new LayoutStyle();
	local.padding = new Insets(1, 2, 3, 4);
	local.background = Color.rgba(0.1, 0.2, 0.3, 1);
	local.transform = Transform2D.translation(5, 6);
	var resolver = new StyleResolver();
	var computed = resolver.resolve(new StyleTarget("value"), null, null, null, local);
	var fork = computed.edit().build();
	resolver.clearCache();
	local.padding = new Insets(8, 8, 8, 8);
	local.background = Color.rgba(0.8, 0.8, 0.8, 1);
	local.transform = Transform2D.translation(9, 9);
	var copy = computed.edit().build();
	var a = computed.toNodeStyle();
	var b = fork.toNodeStyle();
	if (a.padding.left != 1 || a.background.red != 0.1 || a.transform.tx != 5 || b.padding.top != 2
		|| b.background.green != 0.2 || b.transform.ty != 6) return 1;
	if (StyleDiff.compare(computed, copy).changed || computed.getInsets(StyleProperty.Padding).right != 3) return 2;
	var paddingEntry = computed.entries();
	var found = false;
	for (entry in paddingEntry) if (entry.name == "padding") {
		var inspectedPadding:Insets = cast Reflect.field(entry, "value");
		found = inspectedPadding.left == 1 && inspectedPadding.right == 3;
	}
	if (!found) return 11;
	var zero = 0.0, minusZero = zero * -1.0;
	var positive = new LayoutStyle(), negative = new LayoutStyle();
	positive.padding = new Insets(0.0, 1.0, 0.0, 0.0);
	negative.padding = new Insets(minusZero, 1.0, 0.0, 0.0);
	positive.background = Color.rgba(0.0, 0.2, 0.3, 1.0);
	negative.background = Color.rgba(minusZero, 0.2, 0.3, 1.0);
	positive.transform = Transform2D.translation(0.0, 5.0);
	negative.transform = Transform2D.translation(minusZero, 5.0);
	var signs = new StyleResolver();
	signs.resolve(new StyleTarget("sign", "positive"), null, null, null, positive);
	var signed = signs.resolve(new StyleTarget("sign", "negative"), null, null, null, negative).toNodeStyle();
	if (1.0 / signed.padding.left != Constants.NEGATIVE_INFINITY
		|| 1.0 / signed.background.red != Constants.NEGATIVE_INFINITY
		|| 1.0 / signed.transform.tx != Constants.NEGATIVE_INFINITY) return 3;
	return 42;
}
