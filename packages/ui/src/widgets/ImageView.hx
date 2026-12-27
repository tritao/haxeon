package haxeon.ui.widgets;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;

import haxeon.ui.Canvas;
import haxeon.ui.Image;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Rect;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Shared;
import haxeon.ui.core.View;
import haxeon.ui.semantics.Semantics;

/** Accessible image view that records its draw in the node's custom display list. */
struct ImageView implements View implements Equatable {
	static final SlotKey = Key("image-view");

	/** The style type of ImageView's nodes, "image". */
	public static final Kind = StyleType("image");

	/** The ID style rules select it by, or null. */
	public final styleId:Null<String>;

	/** The image shown. */
	public final image:Shared<Image>;

	/** Its accessible name; without one, assistive technology skips it. */
	public final label:Null<String>;

	/** The image's box. */
	public final style:LayoutStyle;

	/** How the image fills its box. */
	public final fit:ImageFit;

	/** A view showing `image`. */
	public function new(image:Image, ?label:String, ?style:LayoutStyle, fit:ImageFit = ImageFit.Stretch,
			?styleId:String) {
		this.styleId = styleId;
		if (image == null
			|| image.isDisposed()) {
			throw Exception("Image views require live image");
		}
		this.image = Shared(image);
		this.label = label;
		if (style == null) {
			this.style = LayoutStyle();
			this.style.width = LayoutAxis.fixed(image.width);
			this.style.height = LayoutAxis.fixed(image.height);
		} else {
			this.style = style;
		}
		this.fit = fit;
	}

	public function build(context:BuildContext):ViewRoot {
		return context.withSlot(SlotKey, () -> {
			var nodeId = context.rootId("image");
			var identity = StyleIdentity(Kind, styleId);
			var computed = context.resolveStyled(nodeId, identity, style);
			var node = context.createResolvedNode(nodeId, LayoutVisualKind.Custom, computed.toNodeStyle());
			context.applyStyled(node, identity, computed);
			if (label != null) node.semantics = Semantics(AccessibilityRole.Image, label);
			var image = this.image.value;
			node.onPaint((canvas:Canvas, geometry:ResolvedLayoutItem) -> {
				if (image.isDisposed() || geometry.width <= 0.0 || geometry.height <= 0.0) return;
				var scale = switch fit {
					case ImageFit.Contain:
						(geometry.width / image.width).min(geometry.height / image.height);
					case ImageFit.Cover:
						(geometry.width / image.width).max(geometry.height / image.height);
					case ImageFit.None:
						1.0;
					case ImageFit.Stretch:
						0.0;
				};
				if (fit == ImageFit.Stretch) {
					canvas.drawImage(image, Rect(0.0, 0.0, geometry.width, geometry.height));
					return;
				}
				var width = image.width * scale;
				var height = image.height * scale;
				var destination = Rect((geometry.width - width) * 0.5, (geometry.height - height) * 0.5, width,
					height);
				canvas.withClip(Rect(0.0, 0.0, geometry.width, geometry.height),
					target -> target.drawImage(image, destination));
			});
			return node;
		});
	}
}

/** Controls how an image's intrinsic aspect ratio maps into its view bounds. */
enum ImageFit implements Hashable {
	/** Fills the box, distorting the image if the shapes differ. */
	Stretch;
	/** The largest size that fits whole, keeping the shape; the rest of the box is empty. */
	Contain;
	/** The smallest size that fills the box, keeping the shape; the overflow is cut off. */
	Cover;
	/** The image's own size, centered. */
	None;
}
