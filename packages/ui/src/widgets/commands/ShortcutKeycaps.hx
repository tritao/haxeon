package haxeon.ui.widgets.commands;
import haxeon.ui.CornerRadii;
import haxeon.ui.Length;
import haxeon.ui.core.ViewRoot;

import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.text.Text;
import std.regex.Regex;

/** Alternatives use “or”; whitespace separates sequential chords, + joins simultaneous keys. */
struct ShortcutKeycaps implements View implements Equatable {
	static final whitespacePattern = Regex.compile("\\s+").unwrap();

	/** Shows `shortcut` as keycaps, in the selected row's colors when `selected`, or slimmer when `compact`. */
	public function new(final shortcut:String, final selected:Bool = false, final compact:Bool = false) {}

	public function build(context:BuildContext):ViewRoot {
		var children:Array<Keyed> = [];
		var color = selected ? context.theme.tokens.textOnAccent : context.theme.tokens.textSecondary;
		var sepSize = compact ? Length.rem(0.625) : Length.rem(0.6875);
		for (alternative in shortcut.split(",")) {
			if (children.length > 0) {
				children.push(Keyed("or-" + children.length,
					Text("or", null, color, TextStyleOverride.text(sepSize))));
			}
			var chords = whitespacePattern.split(alternative.trim());
			for (chord in chords) {
				if (chord.isEmpty()) continue;
				var keys = chord.split("+");
				// A literal '+' key is represented by the final empty pair in Ctrl++.
				if (chord.endsWith("++")) {
					keys.pop();
					keys[keys.length - 1] = "+";
				}
				var caps:Array<Keyed> = [];
				for (key in keys) {
					if (key.isEmpty()) continue;
					if (caps.length > 0) {
						caps.push(Keyed("plus-" + caps.length,
							Text("+", null, color, TextStyleOverride.text(sepSize))));
					}
					caps.push(Keyed("key-" + caps.length, ShortcutKeycap(key, selected, compact)));
				}
				var chordStyle = LayoutStyle {
					childGap = compact ? 3.0 : 4.0,
					childAlignY = LayoutAlignmentY.Center
				};
				children.push(Keyed("chord-" + children.length, Row(caps, chordStyle)));
			}
		}
		var style = LayoutStyle {
			childGap = compact ? 6.0 : 10.0,
			childAlignY = LayoutAlignmentY.Center
		};
		var modifier = RootModifier {
			semantics = haxeon.ui.semantics.Semantics(haxeon.ui.semantics.Semantics.AccessibilityRole.Text,
				shortcut),
			hitTestSelf = false
		};
		return context.build(Row(children, style), modifier);
	}
}

private struct ShortcutKeycap implements View implements Equatable {
	public function new(final label:String, final selected:Bool, final compact:Bool) {}

	public function build(context:BuildContext):ViewRoot {
		var tokens = context.theme.tokens;
		var capHeight = compact ? 18.0 : 24.0;
		var style = LayoutStyle {
			width = LayoutAxis.fit(capHeight),
			height = LayoutAxis.fixed(capHeight),
			padding = Insets(compact ? 4.5 : 5.0, 0.0, compact ? 4.5 : 5.0, 0.0)
		};
		// A Row distributes spare horizontal space through childDistribution.
		style.childDistribution = haxeon.ui.LayoutStyle.LayoutDistribution.Center;
		style.childAlignY = LayoutAlignmentY.Center;
		var base = selected ? tokens.accent : tokens.surface;
		var ink = selected ? tokens.textOnAccent : tokens.textPrimary;
		style.background = blend(base, ink, selected ? 0.12 : 0.04);
		style.radius = CornerRadii.all(compact ? 3.5 : 4.0);
		var arrow:Null<haxeon.ui.icons.IconName> = switch label.toLowerCase() {
			case "up", "uparrow":
				haxeon.ui.icons.IconName.ArrowUp;
			case "down", "downarrow":
				haxeon.ui.icons.IconName.ArrowDown;
			case "left", "leftarrow":
				haxeon.ui.icons.IconName.ArrowLeft;
			case "right", "rightarrow":
				haxeon.ui.icons.IconName.ArrowRight;
			default:
				null;
		};
		var foreground = selected ? tokens.textOnAccent : tokens.textSecondary;
		var textSize = compact ? Length.rem(0.6875) : Length.rem(0.75);
		var lineHeight = compact ? Length.rem(0.875) : Length.rem(1.0);
		var content:View = arrow == null ? Text(label,
			null,
			foreground,
			TextStyleOverride(null, textSize, null, null, null, haxeon.ui.TextStyle.TextWrap.None,
			haxeon.ui.TextStyle.TextAlignment.Center,
			lineHeight))
			: haxeon.ui.widgets.Icon(arrow,
			compact ? Length.rem(0.75) : Length.rem(0.875),
			foreground);
		var surfaceStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			positioning = haxeon.ui.LayoutStyle.LayoutPositioning.Absolute
		};
		var surface = context.createNode(context.rootId("keycap-surface"),
			haxeon.ui.core.RenderNode.LayoutVisualKind.Custom,
			surfaceStyle);
		surface.hitTestSelf = false;
		var border = blend(base, ink, selected ? 0.35 : 0.20);
		var cornerRadius = compact ? 3.0 : 3.5;
		var lipInset = compact ? 3.0 : 4.0;
		surface.onPaint((canvas, geometry) -> {
			if (geometry.width <= 2 || geometry.height <= 3) return;
			haxeon.ui.Path.PathScratch.begin().roundRect(0.5, 0.5, geometry.width - 1,
				geometry.height - 1, cornerRadius);
			canvas.strokeTransient(haxeon.ui.Path.PathScratch.finish(),
				border,
				1.0);
			haxeon.ui.Path.PathScratch.begin().moveTo(lipInset,
				geometry.height - 1.5).lineTo(geometry.width - lipInset, geometry.height - 1.5);
			canvas.strokeTransient(haxeon.ui.Path.PathScratch.finish(),
				border,
				1.0);
		});
		var modifier = RootModifier().add(surface);
		modifier.hitTestSelf = false;
		return context.build(Row([Keyed("label", content)], style), modifier);
	}

	static function blend(base:Color, ink:Color, amount:Float):Color {
		return Color.rgba(base.red + (ink.red - base.red) * amount,
			base.green + (ink.green - base.green) * amount,
			base.blue + (ink.blue - base.blue) * amount);
	}
}
