package haxeon.ui.widgets.navigation;
import haxeon.ui.core.Component;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;

import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiEvent;
import haxeon.ui.icons.IconName;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.widgets.Icon;

/** Pill chip: label, optional trailing chevron or clear (x); `active` uses the dark fill. */
class Chip implements Component {
	/** The style type of its root, "chip". */
	public static final WidgetType = new StyleType("chip");

	/** The style type of its clear, "chip-clear". */
	public static final ClearType = new StyleType("chip-clear");

	/** Identifies the chip among its siblings, so its state survives rebuilds: required, and never empty. */
	public final key:String;

	/** The text it shows. */
	public final label:String;

	/** Called when the chip is activated. */
	public final onClick:Void->Void;

	/** Whether it shows as on, in the dark fill. */
	public final active:Bool;

	/** What follows the label. */
	public final trailing:ChipTrailing;

	/** The chip's box. */
	public final style:LayoutStyle;

	/** A chip labelled `label`. */
	public function new(key:String, label:String, @:escaping onClick:Void->Void, active:Bool = false,
			trailing:ChipTrailing = None, ?style:LayoutStyle) {
		if (key == null || key.isEmpty()
			|| label == null) throw new Exception("Chips require a stable key and a label");
		this.key = key;
		this.label = label;
		this.onClick = onClick;
		this.active = active;
		this.trailing = trailing == null ? ChipTrailing.None : trailing;
		this.style = style ?? new LayoutStyle();
	}

	public function scopeKey():String return key;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is Chip)) return false;
		var other:Chip = cast previous;
		return key == other.key && label == other.label && (onClick == null) == (other.onClick == null)
			&& active == other.active
			&& sameTrailing(trailing, other.trailing) && haxeon.Diff.mask(style, other.style) == 0;
	}

	static function sameTrailing(a:ChipTrailing, b:ChipTrailing):Bool {
		return switch [a, b] {
			case [None, None]: true;
			case [Chevron, Chevron]: true;
			case [Clear(x), Clear(y)]: x == y;
			default: false;
		};
	}

	public function body(context:BuildContext):ViewRoot return buildChip(context, context.rootId(WidgetType.name));


	function buildChip(context:BuildContext, id:haxeon.ui.core.WidgetId):RenderNode {
		var rootStyle = style;
		rootStyle.direction = LayoutDirection.LeftToRight;
		rootStyle.childAlignY = LayoutAlignmentY.Center;
		rootStyle.childDistribution = LayoutDistribution.Center;
		rootStyle.height = LayoutAxis.fixed(36.0);
		rootStyle.padding = new Insets(14.0, 0.0, 14.0, 0.0);
		rootStyle.childGap = 6.0;
		rootStyle.background = active ? NavUi.chipActiveFill : NavUi.chipFill;
		rootStyle.radiusTopLeft = 18.0;
		rootStyle.radiusTopRight = 18.0;
		rootStyle.radiusBottomLeft = 18.0;
		rootStyle.radiusBottomRight = 18.0;
		var node = NavUi.box(context, id, WidgetType, key, rootStyle);
		node.focusable = true;
		node.enabled = true;
		var semantics = new Semantics(AccessibilityRole.Button, label);
		semantics.actions = AccessibilityAction.Activate;
		if (active) semantics.states |= AccessibilityState.Selected;
		node.semantics = semantics;
		if (onClick != null) {
			var latest = context.latestOf(this);
			node.onActivate((_:UiEvent) -> {
				var handler = latest().onClick;
				if (handler != null) handler();
			});
		}

		var foreground = active ? NavUi.white : NavUi.text;
		node.add(NavUi.label(context, "label", label, 14.0, foreground));
		switch trailing {
			case None:
			case Chevron:
				node.add(context.withScope(new Key("trailing"),
					() -> new Icon("chevron", IconName.ChevronDown, 14.0, foreground).build(context)));
			case Clear(onClear):
				var clearStyle = new LayoutStyle {
					width = LayoutAxis.fixed(24.0),
					height = LayoutAxis.fixed(24.0),
					childAlignX = LayoutAlignmentX.Center,
					childAlignY = LayoutAlignmentY.Center,
					childDistribution = LayoutDistribution.Center
				};
				var clear = context.withScope(new Key("clear"), () -> {
					var clearNode = NavUi.box(context, context.rootId(ClearType.name), ClearType, "clear", clearStyle);
					clearNode.focusable = true;
					clearNode.enabled = true;
					var clearSemantics = new Semantics(AccessibilityRole.Button, "Clear " + label);
					clearSemantics.actions = AccessibilityAction.Activate;
					clearNode.semantics = clearSemantics;
					clearNode.onActivate((event:UiEvent) -> {
						event.stopPropagation();
						if (onClear != null) onClear();
					});
					clearNode.add(new Icon("x", IconName.Close, 12.0, foreground).build(context));
					return clearNode;
				});
				node.add(clear);
		}
		return node;
	}
}

/** What a Chip shows after its label. */
enum ChipTrailing {
	/** Nothing. */
	None;
	/** A chevron, for a chip that opens a choice. */
	Chevron;
	/** A clear button, which calls `onClear`. */
	Clear(onClear:Void->Void);
}
