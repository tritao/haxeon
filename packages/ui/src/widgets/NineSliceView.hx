package haxeon.ui.widgets;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;

import haxeon.ui.Image;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.Shared;
import haxeon.ui.core.View;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.Decoration;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.ComputedStyle;

/** Accessible image view that preserves four edge insets while stretching its center. */
struct NineSliceView implements View implements Equatable {
	static final SlotKey = haxeon.ui.core.Key("nine-slice-view");

	/** The style type of NineSliceView's nodes, "nine-slice". */
	public static final Kind = StyleType("nine-slice");

	/** The ID style rules select it by, or null. */
	public final styleId:Null<String>;

	/* A nine-slice's own decoration, where no rule gives one. */
	static final NineSliceSource = StyleSource("framework", "nine-slice", -1, "default");


	/** The image sliced. */
	public final image:Shared<Image>;

	/** Its accessible name; without one, assistive technology skips it. */
	public final label:Null<String>;

	/** The view's box. */
	public final style:LayoutStyle;

	/** The width of the left edge kept unstretched, in image pixels. */
	public final left:Float;

	/** The height of the top edge kept unstretched. */
	public final top:Float;

	/** The width of the right edge kept unstretched. */
	public final right:Float;

	/** The height of the bottom edge kept unstretched. */
	public final bottom:Float;

	/** `image` stretched to the box, its corners kept and its edges stretched along their length only. */
	public function new(image:Image,
			left:Float,
			top:Float,
			right:Float,
			bottom:Float,
			?label:String,
			?style:LayoutStyle, ?styleId:String) {
		this.styleId = styleId;
		if (image == null || image.isDisposed() || left < 0.0 || top < 0.0
			|| right < 0.0
			|| bottom < 0.0)
			throw Exception("Nine-slice views require live image, and non-negative insets");
		this.image = Shared(image);
		this.left = left;
		this.top = top;
		this.right = right;
		this.bottom = bottom;
		this.label = label;
		this.style = style ?? LayoutStyle();
	}

	public function build(context:BuildContext):ViewRoot {
		return context.withSlot(SlotKey, () -> {
			var nodeId = context.rootId("nine-slice");
			var identity = StyleIdentity(Kind, styleId);
			var computed = context.resolveStyled(nodeId, identity, style);
			var resolvedDecorations = computed.getDecorationsReadOnly();
			var decorationSource = computed.source(StyleProperty.Decorations);
			if ((resolvedDecorations == null || resolvedDecorations.decorations.length == 0)
				&& decorationSource != null && decorationSource.stylesheet == "framework"
				&& decorationSource.selector == "default") {
				var edited = computed.edit();
				edited.setDecorations(DecorationChain.of([NineSliceDecoration(image.value, left, top, right, bottom)]),
					NineSliceSource);
				computed = edited.build();
			}
			var node = context.createResolvedNode(nodeId, LayoutVisualKind.Custom, computed.toNodeStyle());
			context.applyStyled(node, identity, computed);
			if (label != null) node.semantics = Semantics(AccessibilityRole.Image, label);
			return node;
		});
	}
}
