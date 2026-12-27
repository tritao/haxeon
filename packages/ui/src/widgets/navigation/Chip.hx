package haxeon.ui.widgets.navigation;
import haxeon.ui.CornerRadii;
import haxeon.ui.Length;
import haxeon.ui.core.Component;
import haxeon.ui.core.Handler;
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
struct Chip implements Component implements Equatable {
	/** The style type of its root, "chip". */
	public static final Kind = StyleType("chip");

	/** The ID style rules select it by, or null. */
	public final styleId:Null<String>;

	/** The style type of its clear, "chip-clear". */
	public static final ClearType = StyleType("chip-clear");

	/** The text it shows. */
	public final label:String;

	/** Called when the chip is activated. */
	public final onClick:Handler<() -> Void>;

	/** Whether it shows as on, in the dark fill. */
	public final active:Bool;

	/** Whether a chevron follows the label. */
	public final chevron:Bool;

	/** The clear button's action, when a clear button follows the label. */
	public final onClear:Null<Handler<() -> Void>>;

	/** The chip's box. */
	public final style:LayoutStyle;

	/** A chip labelled `label`. */
	public function new(label:String, escaping onClick:() -> Void, active:Bool = false,
			trailing:ChipTrailing = None, ?style:LayoutStyle, ?styleId:String) {
		this.styleId = styleId;
		if (label == null) throw Exception("Chips require a label");
		this.label = label;
		this.onClick = Handler(onClick);
		this.active = active;
		this.chevron = switch trailing {
			case Chevron: true;
			case None | Clear(_) | null: false;
		};
		this.onClear = switch trailing {
			case Clear(clear): Handler(clear);
			case None | Chevron | null: null;
		};
		this.style = style ?? LayoutStyle();
	}

	public function kind():StyleType
		return Kind;

	public function body(context:BuildContext):ViewRoot return buildChip(context, context.rootId(Kind.name));

	function buildChip(context:BuildContext, id:haxeon.ui.core.NodeId):RenderNode {
		var rootStyle = style;
		rootStyle.direction = LayoutDirection.LeftToRight;
		rootStyle.childAlignY = LayoutAlignmentY.Center;
		rootStyle.childDistribution = LayoutDistribution.Center;
		rootStyle.height = LayoutAxis.fixed(context.rem(2.25));
		rootStyle.padding = Insets(14.0, 0.0, 14.0, 0.0);
		rootStyle.childGap = 6.0;
		rootStyle.background = active ? NavUi.chipActiveFill : NavUi.chipFill;
		rootStyle.radius = CornerRadii.all(18.0);
		var node = NavUi.box(context, id, Kind, styleId, rootStyle);
		node.focusable = true;
		node.enabled = true;
		node.semantics = Semantics(AccessibilityRole.Button, label,
			states: active ? AccessibilityState.Selected : AccessibilityState.empty(),
			actions: AccessibilityAction.Activate);
		node.onActivate((_:UiEvent) -> onClick.call());

		var foreground = active ? NavUi.white : NavUi.text;
		node.add(NavUi.label(context, "label", label, Length.rem(0.875), foreground));
		if (chevron) {
			node.add(context.buildKeyed(Key("trailing"),
				Icon(IconName.ChevronDown, Length.rem(0.875), foreground)));
		}
		var clearAction = onClear;
		if (clearAction != null) {
			final clearHandler:Handler<() -> Void> = clearAction;
			var clearStyle = LayoutStyle {
				width = LayoutAxis.fixed(context.rem(1.5)),
				height = LayoutAxis.fixed(context.rem(1.5)),
				childAlignX = LayoutAlignmentX.Center,
				childAlignY = LayoutAlignmentY.Center,
				childDistribution = LayoutDistribution.Center
			};
			var clear = context.withSlot(Key("clear"), () -> {
				var clearNode = NavUi.box(context, context.rootId(ClearType.name), ClearType, "clear", clearStyle);
				clearNode.focusable = true;
				clearNode.enabled = true;
				clearNode.semantics = Semantics(AccessibilityRole.Button, "Clear " + label,
					actions: AccessibilityAction.Activate);
				clearNode.onActivate((event:UiEvent) -> {
					event.stopPropagation();
					clearHandler.call();
				});
				clearNode.add(Icon(IconName.Close, Length.rem(0.75), foreground).build(context));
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
	Clear(onClear:() -> Void);
}
