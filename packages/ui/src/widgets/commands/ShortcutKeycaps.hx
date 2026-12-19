package haxeon.ui.widgets.commands;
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
class ShortcutKeycaps implements View {
	static final whitespacePattern = Regex.compile("\\s+").unwrap();

	final shortcut:String;
	final selected:Bool;

	/** Shows `shortcut` as keycaps, in the selected row's colors when `selected`. */
	public function new(shortcut:String, selected:Bool = false) {
		this.shortcut = shortcut;
		this.selected = selected;
	}

	public function build(context:BuildContext):ViewRoot {
		var children:Array<Keyed> = [];
		var color = selected ? context.theme.tokens.textOnAccent : context.theme.tokens.textSecondary;
		for (alternative in shortcut.split(",")) {
			if (children.length > 0) children.push(new Keyed("or-" + children.length,
				new Text("or", null, color, TextStyleOverride.text(11.0))));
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
					if (caps.length > 0) caps.push(new Keyed("plus-" + caps.length,
						new Text("+", null, color, TextStyleOverride.text(11.0))));
					caps.push(new Keyed("key-" + caps.length, new ShortcutKeycap(key, selected)));
				}
				var chordStyle = new LayoutStyle {childGap = 4.0, childAlignY = LayoutAlignmentY.Center};
				children.push(new Keyed("chord-" + children.length, new Row(caps, chordStyle)));
			}
		}
		var style = new LayoutStyle {childGap = 10.0, childAlignY = LayoutAlignmentY.Center};
		var modifier = new RootModifier {
			semantics = new haxeon.ui.semantics.Semantics(haxeon.ui.semantics.Semantics.AccessibilityRole.Text,
				shortcut),
			hitTestSelf = false
		};
		return context.build(new Row(children, style), modifier);
	}
}

private class ShortcutKeycap implements View {
	final label:String;
	final selected:Bool;
	public function new(label:String, selected:Bool) {
		this.label = label;
		this.selected = selected;
	}

	public function build(context:BuildContext):ViewRoot {
		var tokens = context.theme.tokens;
		var style = new LayoutStyle {
			width = LayoutAxis.fit(24.0),
			height = LayoutAxis.fixed(24.0),
			padding = new Insets(5.0, 0.0, 5.0, 0.0)
		};
		// A Row distributes spare horizontal space through childDistribution.
		style.childDistribution = haxeon.ui.LayoutStyle.LayoutDistribution.Center;
		style.childAlignY = LayoutAlignmentY.Center;
		var base = selected ? tokens.accent : tokens.surface;
		var ink = selected ? tokens.textOnAccent : tokens.textPrimary;
		style.background = blend(base, ink, selected ? 0.12 : 0.04);
		style.radiusTopLeft = style.radiusTopRight = style.radiusBottomLeft = style.radiusBottomRight = 4.0;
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
		var content:View = arrow == null ? new Text(label,
			null,
			foreground,
			new TextStyleOverride(null, 12.0, null, null, null, haxeon.ui.TextStyle.TextWrap.None,
			haxeon.ui.TextStyle.TextAlignment.Center,
			16.0))
			: new haxeon.ui.widgets.Icon(arrow,
			14.0,
			foreground);
		var surfaceStyle = new LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			positioning = haxeon.ui.LayoutStyle.LayoutPositioning.Absolute
		};
		var surface = context.createNode(context.rootId("keycap-surface"),
			haxeon.ui.core.RenderNode.LayoutVisualKind.Custom,
			surfaceStyle);
		surface.hitTestSelf = false;
		var border = blend(base, ink, selected ? 0.35 : 0.20);
		surface.onPaint((canvas, geometry) -> {
			if (geometry.width <= 2 || geometry.height <= 3) return;
			canvas.strokeTransient(new haxeon.ui.Path.PathBuilder().roundRect(0.5, 0.5, geometry.width - 1,
				geometry.height - 1, 3.5).build(),
				border,
				1.0);
			canvas.strokeTransient(new haxeon.ui.Path.PathBuilder().moveTo(4,
				geometry.height - 1.5).lineTo(geometry.width - 4, geometry.height - 1.5).build(),
				border,
				1.0);
		});
		var modifier = new RootModifier().add(surface);
		modifier.hitTestSelf = false;
		return context.build(new Row([new Keyed("label", content)], style), modifier);
	}

	static function blend(base:Color, ink:Color, amount:Float):Color {
		return Color.rgba(base.red + (ink.red - base.red) * amount,
			base.green + (ink.green - base.green) * amount,
			base.blue + (ink.blue - base.blue) * amount);
	}
}
