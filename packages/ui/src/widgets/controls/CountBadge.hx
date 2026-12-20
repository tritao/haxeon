package haxeon.ui.widgets.controls;
import haxeon.ui.CornerRadii;
import haxeon.ui.Length;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;

import haxeon.ui.core.RenderNode;

import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.widgets.text.Text;

/** Compact, decorative count inside the containing control's accessible label. */
struct CountBadge implements View implements Equatable {
	/** The style type of CountBadge's nodes, "count-badge". */
	public static final Kind = StyleType("count-badge");

	final count:Int;
	/** A badge showing `count`, for a control whose own accessible label already says it. */
	public function new(count:Int) this.count = count;
	public function build(context:BuildContext):ViewRoot {
		var style = LayoutStyle {
			width = LayoutAxis.fit(22),
			height = LayoutAxis.fixed(context.rem(1.125)),
			direction = LayoutDirection.LeftToRight,
			childDistribution = LayoutDistribution.Center,
			padding = Insets(6, 0, 6, 0),
			childAlignX = LayoutAlignmentX.Center,
			childAlignY = LayoutAlignmentY.Center,
			background = context.theme.tokens.surfaceHover
		};
		style.radius = CornerRadii.all(9);
		var node = context.createNode(context.rootId("count-badge"), LayoutVisualKind.Box, style);
		node.setStyleIdentity(StyleIdentity(Kind, "count-badge"));
		node.add(Text('$count',
			null,
			context.theme.tokens.textPrimary,
			TextStyleOverride(null, Length.rem(0.6875), null, null, null,
			haxeon.ui.TextStyle.TextWrap.None)).build(context));
		node.walk(child -> child.hitTestSelf = false);
		return node;
	}
}
