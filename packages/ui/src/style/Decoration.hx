package haxeon.ui.style;

import haxeon.ui.Canvas;
import haxeon.ui.Canvas.LineCap;
import haxeon.ui.Canvas.LineJoin;
import haxeon.ui.Color;
import haxeon.ui.Image;
import haxeon.ui.Paint;
import haxeon.ui.Path.PathScratch;
import haxeon.ui.Rect;
import haxeon.ui.ResolvedLayoutItem;

/**
 * Rendering-independent decoration value painted after layout resolves geometry.
 *
 * Decorations deliberately follow the same value-object contract as VisualEffect:
 * built-ins override copy/equality/interpolation, while custom decorations can
 * inherit the identity/discrete defaults without any runtime type inspection.
 */
class Decoration {
	/** Which decoration this is: a built-in family, or `Custom` for one an application defines. */
	public final kind:DecorationKind;

	/** A decoration of `kind`; a custom decoration passes nothing. */
	public function new(kind:DecorationKind = DecorationKind.Custom)
		this.kind = kind;

	/** Paints this decoration in node-local coordinates; the base value paints nothing. */
	public function paint(canvas:Canvas, geometry:ResolvedLayoutItem, style:ComputedStyle):Void {}

	/** Returns an independent value copy when the decoration has mutable state. */
	public function copy():Decoration
		return this;

	/** Compares the complete semantic value, not just the decoration family. */
	public function isEqual(other:Decoration):Bool
		return other == this;

	/** Interpolates compatible values; custom decorations switch discretely. */
	public function interpolate(other:Decoration, amount:Float):Decoration
		return Decoration.discrete(this, other, amount);

	/** The decoration as a short readable text, such as `border`, which the inspector and style dumps show. */
	public function describe():String
		return switch kind {
			case DecorationKind.Background: "background";
			case DecorationKind.Gradient: "gradient";
			case DecorationKind.Image: "image";
			case DecorationKind.NineSlice: "nine-slice";
			case DecorationKind.Border: "border";
			case DecorationKind.Shadow: "shadow";
			case DecorationKind.Custom: "custom";
		};

	/** The same text as `describe`. */
	public function toString():String
		return describe();

	/** Value-bearing key used by `CustomPaintCache` so parameter edits invalidate cached decoration paint. */
	public function cacheKey():String
		return describe();

	static function colorKey(color:Null<Color>):String
		return color == null ? "null" : '${color.red},${color.green},${color.blue},${color.alpha}';

	static function hasRoundedCorners(radii:haxeon.ui.CornerRadii):Bool
		return radii.topLeft > 0.0 || radii.topRight > 0.0 || radii.bottomRight > 0.0 || radii.bottomLeft > 0.0;

	static function roundedRectPath(width:Float, height:Float, radii:haxeon.ui.CornerRadii):haxeon.ui.Path {
		var limit = (width.min(height) * 0.5).max(0.0);
		var tl = limit.min(radii.topLeft.max(0.0));
		var tr = limit.min(radii.topRight.max(0.0));
		var br = limit.min(radii.bottomRight.max(0.0));
		var bl = limit.min(radii.bottomLeft.max(0.0));
		PathScratch.begin().moveTo(tl, 0.0)
			.lineTo(width - tr, 0.0)
			.arcTo(width, 0.0, width, tr, tr)
			.lineTo(width, height - br)
			.arcTo(width, height, width - br, height, br)
			.lineTo(bl, height)
			.arcTo(0.0, height, 0.0, height - bl, bl)
			.lineTo(0.0, tl)
			.arcTo(0.0, 0.0, tl, 0.0, tl)
			.close();
		return PathScratch.finish();
	}

	/** A copy of `left` before the midpoint of `amount`, and of `right` (or `left` without one) from it on. */
	public static function discrete(left:Decoration, right:Decoration,
			amount:Float):Decoration
		return amount < 0.5 || right == null ? left.copy() : right.copy();
}

/** Typed decoration families understood by the style and paint systems. */
enum DecorationKind implements Equatable {
	/** `BackgroundDecoration`. */
	Background;
	/** `GradientDecoration`. */
	Gradient;
	/** `ImageDecoration`. */
	Image;
	/** `NineSliceDecoration`. */
	NineSlice;
	/** `BorderDecoration`. */
	Border;
	/** `ShadowDecoration`. */
	Shadow;
	/** A user-defined renderer-owned decoration. */
	Custom;
}

/** Ordered, value-aware collection of post-layout style decorations. */
class DecorationChain {
	/** The decorations, drawn in order: later ones on top. */
	public final decorations:Array<Decoration>;

	function new(decorations:Array<Decoration> = null) {
		this.decorations = [];
		if (decorations != null) {
			for (decoration in decorations) {
				if (decoration == null)
					throw Exception("Decoration chains cannot contain null decorations");
				this.decorations.push(decoration.copy());
			}
		}
	}

	/** A chain of no decorations. */
	public static function empty():DecorationChain
		return DecorationChain();

	/** Registered on demand by `DecorationChain.of` so apps without decorations tree-shake interpolation. */
	@:allow(haxeon.ui.style.StyleProperty)
	static var interpolator:Null<(DecorationChain, DecorationChain, Float) -> DecorationChain> = null;

	/** A chain of `decorations`. Throws when one is null. */
	public static function of(decorations:Array<Decoration>):DecorationChain {
		if (decorations != null && decorations.length > 0) {
			haxeon.ui.core.CustomPaintCache.enable();
			if (interpolator == null) interpolator = interpolate;
		}
		return DecorationChain(decorations);
	}

	/** A chain of the same decorations. */
	public function copy():DecorationChain
		return DecorationChain(decorations);

	/** Whether `other` has equal decorations in the same order. */
	public function isEqual(other:DecorationChain):Bool {
		if (other == null || decorations.length != other.decorations.length)
			return false;
		for (index in 0...decorations.length) {
			if (!equalDecoration(decorations[index], other.decorations[index]))
				return false;
		}
		return true;
	}

	/** Interpolates the ordered decoration values, preserving chain shape. */
	public static function interpolate(left:DecorationChain, right:DecorationChain,
			amount:Float):DecorationChain {
		if (left == null)
			return right == null ? empty() : right.copy();
		if (right == null)
			return left.copy();
		if (left.decorations.length != right.decorations.length)
			return amount < 0.5 ? left.copy() : right.copy();
		var result:Array<Decoration> = [];
		for (index in 0...left.decorations.length)
			result.push(left.decorations[index].interpolate(right.decorations[index], amount));
		return DecorationChain(result);
	}

	/** Stable cache and inspection key for the resolved decoration sequence. */
	public function key():String {
		var values:Array<String> = [];
		for (decoration in decorations)
			values.push(decoration.describe());
		return values.join("|");
	}

	/** Value-bearing cache key for `CustomPaintCache` invalidation. */
	public function cacheKey():String {
		var values:Array<String> = [];
		for (decoration in decorations)
			values.push(decoration.cacheKey());
		return values.join("|");
	}

	/** A description for inspection. */
	public function toString():String
		return "[" + key() + "]";

	static function equalDecoration(left:Decoration, right:Decoration):Bool {
		if (left == right)
			return true;
		return left.isEqual(right);
	}
}

/** Paints the computed background as a custom decoration when native fill is unsuitable. */
class BackgroundDecoration extends Decoration {
	/** The fill; the box's `Background` when null. */
	public final color:Null<Color>;

	/** A fill of `color`, or of the box's background. */
	public function new(?color:Color) {
		super(DecorationKind.Background);
		this.color = color == null ? null : VisualEffect.copyColor(color);
	}

	override public function paint(canvas:Canvas, geometry:ResolvedLayoutItem, style:ComputedStyle):Void {
		var resolved = color ?? style.getColor(StyleProperty.Background);
		if (resolved.alpha <= 0.0 || geometry.width <= 0.0 || geometry.height <= 0.0)
			return;
		var radii = style.getRadii(StyleProperty.Radius);
		if (Decoration.hasRoundedCorners(radii))
			canvas.fillTransient(Decoration.roundedRectPath(geometry.width, geometry.height, radii), resolved);
		else
			canvas.fillRectIfPositive(Rect(0.0, 0.0, geometry.width, geometry.height), resolved);
	}

	override public function copy():Decoration
		return BackgroundDecoration(color);

	override public function cacheKey():String
		return 'background:${Decoration.colorKey(color)}';

	override public function isEqual(other:Decoration):Bool {
		if (other == null || other.kind != kind)
			return false;
		var value:BackgroundDecoration = cast other;
		return VisualEffect.equalColor(color, value.color);
	}

	override public function interpolate(other:Decoration, amount:Float):Decoration {
		if (other == null || other.kind != kind)
			return Decoration.discrete(this, other, amount);
		var value:BackgroundDecoration = cast other;
		if (color == null || value.color == null)
			return amount < 0.5 ? copy() : value.copy();
		return BackgroundDecoration(VisualEffect.interpolateColor(color, value.color, amount));
	}

	override public function describe():String
		return color == null
			? "background(style)" : 'background(${color.red},${color.green},${color.blue},${color.alpha})';
}

/** Inset solid border aligned by the renderer at the final device transform. */
class BorderDecoration extends Decoration {
	/** The border's color; the box's `BorderColor` when null. */
	public final color:Null<Color>;
	/** Its width; the box's `BorderWidth` when null. */
	public final width:Null<Float>;
	/** Fixed one-device-pixel outline instead of a scaled logical width. */
	public final hairline:Bool;

	/** A border inside the box's edge; `hairline` draws it one device pixel wide whatever the scale. */
	public function new(?color:Color, ?width:Float, hairline:Bool = false) {
		super(DecorationKind.Border);
		this.color = color;
		this.width = width;
		this.hairline = hairline;
	}

	/** Width remains one device pixel on axis-aligned surfaces at every zoom. */
	public static function deviceHairline(?color:Color):BorderDecoration
		return BorderDecoration(color, null, true);

	override public function paint(canvas:Canvas, geometry:ResolvedLayoutItem, style:ComputedStyle):Void
		paintBorder(canvas, geometry, style, color ?? style.getColor(StyleProperty.BorderColor),
			width ?? style.getNumber(StyleProperty.BorderWidth), hairline);

	/**
	 * A border inside the box's edge, `width` wide (one device pixel for a `hairline`). It follows the box's corner radii,
	 * as its background does; a square box gets the device-aligned rectangle.
	 */
	public static function paintBorder(canvas:Canvas, geometry:ResolvedLayoutItem, style:ComputedStyle, color:Color,
			width:Float, hairline:Bool = false):Void {
		if ((!hairline && width <= 0.0) || color.alpha <= 0.0 || geometry.width <= 0.0 || geometry.height <= 0.0)
			return;
		var radii = style.getRadii(StyleProperty.Radius),
			topLeft = radii.topLeft,
			topRight = radii.topRight,
			bottomRight = radii.bottomRight,
			bottomLeft = radii.bottomLeft;
		if (hairline || (topLeft <= 0.0 && topRight <= 0.0 && bottomRight <= 0.0 && bottomLeft <= 0.0)) {
			canvas.drawRectBorder(Rect(0.0, 0.0, geometry.width, geometry.height), hairline ? 0.0 : width, color);
			return;
		}
		// The stroke is centred on the path: inset by half the width, the border stays inside the box.
		var inset = width * 0.5,
			left = inset,
			top = inset,
			right = geometry.width - inset,
			bottom = geometry.height - inset;
		var limit = ((right - left).min(bottom - top) * 0.5).max(0.0);
		inline function corner(radius:Float):Float
			return limit.min((radius - inset).max(0.0));
		var tl = corner(topLeft), tr = corner(topRight), br = corner(bottomRight), bl = corner(bottomLeft);
		PathScratch.begin().moveTo(left + tl, top)
			.lineTo(right - tr, top)
			.arcTo(right, top, right, top + tr, tr)
			.lineTo(right, bottom - br)
			.arcTo(right, bottom, right - br, bottom, br)
			.lineTo(left + bl, bottom)
			.arcTo(left, bottom, left, bottom - bl, bl)
			.lineTo(left, top + tl)
			.arcTo(left, top, left + tl, top, tl)
			.close();
		var path = PathScratch.finish();
		canvas.strokeTransient(path, color, width, LineCap.Butt, LineJoin.Miter);
	}

	override public function copy():Decoration
		return BorderDecoration(color, width, hairline);

	override public function cacheKey():String
		return 'border:${Decoration.colorKey(color)}:$width:$hairline';

	override public function isEqual(other:Decoration):Bool {
		if (other == null || other.kind != kind)
			return false;
		var value:BorderDecoration = cast other;
		return VisualEffect.equalColor(color, value.color) && width == value.width && hairline == value.hairline;
	}

	override public function interpolate(other:Decoration, amount:Float):Decoration {
		if (other == null || other.kind != kind)
			return Decoration.discrete(this, other, amount);
		var value:BorderDecoration = cast other;
		if (hairline != value.hairline || color == null || value.color == null || width == null || value.width == null)
			return amount < 0.5 ? copy() : value.copy();
		return BorderDecoration(VisualEffect.interpolateColor(color, value.color, amount),
			width + (value.width - width) * amount, hairline);
	}

	override public function describe():String
		return 'border(${color == null ? "style" : color.red + "," + color.green + "," +
			color.blue + "," + color.alpha},${width ?? "style"},${hairline ? "hairline" : "logical"})';
}

/** Horizontal linear gradient backed by the renderer's native gradient paint. */
class GradientDecoration extends Decoration {
	/** The color at the left edge. */
	public final start:Color;
	/** The color at the right edge. */
	public final end:Color;

	final stops:Array<GradientStop>;

	/** A horizontal gradient from `start` at the left to `end` at the right. */
	public function new(start:Color, end:Color) {
		super(DecorationKind.Gradient);
		this.start = VisualEffect.copyColor(start);
		this.end = VisualEffect.copyColor(end);
		this.stops = [GradientStop(0.0, this.start), GradientStop(1.0, this.end)];
	}

	override public function paint(canvas:Canvas, geometry:ResolvedLayoutItem, style:ComputedStyle):Void {
		if (geometry.width <= 0.0 || geometry.height <= 0.0)
			return;
		var radii = style.getRadii(StyleProperty.Radius);
		if (Decoration.hasRoundedCorners(radii)) {
			canvas.fillLinearGradientTransient(Decoration.roundedRectPath(geometry.width, geometry.height, radii),
				0.0, 0.0, geometry.width, 0.0, stops);
		}
		else {
			canvas.fillLinearGradientRect(Rect(0.0, 0.0, geometry.width, geometry.height),
				0.0, 0.0, geometry.width, 0.0, stops);
		}
	}

	override public function copy():Decoration
		return GradientDecoration(start, end);

	override public function cacheKey():String
		return 'gradient:${Decoration.colorKey(start)}:${Decoration.colorKey(end)}';

	override public function isEqual(other:Decoration):Bool {
		if (other == null || other.kind != kind)
			return false;
		var value:GradientDecoration = cast other;
		return VisualEffect.equalColor(start, value.start) && VisualEffect.equalColor(end, value.end);
	}

	override public function interpolate(other:Decoration, amount:Float):Decoration {
		if (other == null || other.kind != kind)
			return Decoration.discrete(this, other, amount);
		var value:GradientDecoration = cast other;
		return GradientDecoration(VisualEffect.interpolateColor(start, value.start, amount),
			VisualEffect.interpolateColor(end, value.end, amount));
	}

	override public function describe():String
		return 'linear-gradient(${start.red},${start.green},${start.blue},${start.alpha},'
			+ '${end.red},${end.green},${end.blue},${end.alpha})';
}

/** Fills the resolved node bounds with an image. */
class ImageDecoration extends Decoration {
	/** The image, stretched to the box. */
	public final image:Image;

	/** Draws `image` over the box. */
	public function new(image:Image) {
		super(DecorationKind.Image);
		if (image == null || image.isDisposed())
			throw Exception("Image decorations require a live image");
		this.image = image;
	}

	override public function paint(canvas:Canvas, geometry:ResolvedLayoutItem, style:ComputedStyle):Void
		canvas.drawImage(image, Rect(0.0, 0.0, geometry.width, geometry.height));

	override public function copy():Decoration
		return ImageDecoration(image);

	override public function cacheKey():String
		return 'image:${image.identity}';

	override public function isEqual(other:Decoration):Bool {
		final otherImage = other as? ImageDecoration;
		return otherImage != null && image == otherImage.image;
	}

	override public function interpolate(other:Decoration, amount:Float):Decoration
		return Decoration.discrete(this, other, amount);

	override public function describe():String
		return 'image(${image.identity},${image.width}x${image.height})';
}

/** Draws an image as nine independently clipped, stretched slices. */
class NineSliceDecoration extends Decoration {
	/** The image sliced. */
	public final image:Image;
	/** The width of the left edge kept unstretched, in image pixels. */
	public final left:Float;
	/** The height of the top edge kept unstretched. */
	public final top:Float;
	/** The width of the right edge kept unstretched. */
	public final right:Float;
	/** The height of the bottom edge kept unstretched. */
	public final bottom:Float;

	/** Draws `image` stretched to the box, its corners kept and its edges stretched along their length only. */
	public function new(image:Image, left:Float, top:Float, right:Float, bottom:Float) {
		super(DecorationKind.NineSlice);
		if (image == null || image.isDisposed() || left < 0.0 || top < 0.0 || right < 0.0 || bottom < 0.0)
			throw Exception("Nine-slice decorations require a live image and non-negative insets");
		this.image = image;
		this.left = left;
		this.top = top;
		this.right = right;
		this.bottom = bottom;
	}

	override public function paint(canvas:Canvas, geometry:ResolvedLayoutItem, style:ComputedStyle):Void {
		if (geometry.width <= 0.0 || geometry.height <= 0.0)
			return;
		var imgWidth:Float = image.width;
		var imgHeight:Float = image.height;
		var sourceLeft = left.min(imgWidth);
		var sourceTop = top.min(imgHeight);
		var sourceRight = right.min(imgWidth - sourceLeft);
		var sourceBottom = bottom.min(imgHeight - sourceTop);
		var destinationLeft = left.min(geometry.width * 0.5);
		var destinationTop = top.min(geometry.height * 0.5);
		var destinationRight = right.min(geometry.width - destinationLeft);
		var destinationBottom = bottom.min(geometry.height - destinationTop);
		var sourceMidW = imgWidth - sourceLeft - sourceRight;
		var sourceMidH = imgHeight - sourceTop - sourceBottom;
		var destMidW = geometry.width - destinationLeft - destinationRight;
		var destMidH = geometry.height - destinationTop - destinationBottom;
		var imageRect = Rect(0.0, 0.0, imgWidth, imgHeight);
		for (column in 0...3) {
			var sw = column == 0 ? sourceLeft : column == 1 ? sourceMidW : sourceRight;
			var dw = column == 0 ? destinationLeft : column == 1 ? destMidW : destinationRight;
			if (sw <= 0.0 || dw <= 0.0) continue;
			var sx = column == 0 ? 0.0 : column == 1 ? sourceLeft : imgWidth - sourceRight;
			var dx = column == 0 ? 0.0 : column == 1 ? destinationLeft : geometry.width - destinationRight;
			var scaleX = dw / sw;
			for (row in 0...3) {
				var sh = row == 0 ? sourceTop : row == 1 ? sourceMidH : sourceBottom;
				var dh = row == 0 ? destinationTop : row == 1 ? destMidH : destinationBottom;
				if (sh <= 0.0 || dh <= 0.0) continue;
				var sy = row == 0 ? 0.0 : row == 1 ? sourceTop : imgHeight - sourceBottom;
				var dy = row == 0 ? 0.0 : row == 1 ? destinationTop : geometry.height - destinationBottom;
				var scaleY = dh / sh;
				canvas.save();
				canvas.clip(Rect(dx, dy, dw, dh));
				canvas.translate(dx - sx * scaleX, dy - sy * scaleY);
				canvas.scale(scaleX, scaleY);
				canvas.drawImage(image, imageRect);
				canvas.restore();
			}
		}
	}

	override public function copy():Decoration
		return NineSliceDecoration(image, left, top, right, bottom);

	override public function cacheKey():String
		return 'nine-slice:${image.identity}:$left,$top,$right,$bottom';

	override public function isEqual(other:Decoration):Bool {
		if (other == null || other.kind != kind)
			return false;
		var value:NineSliceDecoration = cast other;
		return image == value.image && left == value.left && top == value.top && right == value.right
			&& bottom == value.bottom;
	}

	override public function interpolate(other:Decoration, amount:Float):Decoration {
		if (other == null || other.kind != kind)
			return Decoration.discrete(this, other, amount);
		var value:NineSliceDecoration = cast other;
		if (image != value.image)
			return amount < 0.5 ? copy() : value.copy();
		return NineSliceDecoration(image, left + (value.left - left) * amount,
			top + (value.top - top) * amount, right + (value.right - right) * amount,
			bottom + (value.bottom - bottom) * amount);
	}

	override public function describe():String
		return 'nine-slice(${'$image'},$left,$top,$right,$bottom)';
}

/** Geometry-based rounded-rectangle shadow; distinct from subtree DropShadowEffect. */
class ShadowDecoration extends Decoration {
	static final scratchRadii:Array<Float> = [0.0, 0.0, 0.0, 0.0];
	/** The shadow's color; the box's `ShadowColor` when null. */
	public final color:Null<Color>;
	/** How far it is moved right; the box's `ShadowOffsetX` when null. */
	public final offsetX:Null<Float>;
	/** How far it is moved down; the box's `ShadowOffsetY` when null. */
	public final offsetY:Null<Float>;
	/** Optional UI-facing blur radius override. */
	public final blurRadius:Null<Float>;
	/** How far it grows beyond the box; the box's `ShadowSpread` when null. */
	public final spread:Null<Float>;

	/** A shadow of the box's rounded shape; values left out come from the box's style. */
	public function new(?color:Color, ?offsetX:Float, ?offsetY:Float, ?blurRadius:Float, ?spread:Float) {
		super(DecorationKind.Shadow);
		this.color = color;
		this.offsetX = offsetX;
		this.offsetY = offsetY;
		this.blurRadius = blurRadius;
		this.spread = spread;
	}

	override public function paint(canvas:Canvas, geometry:ResolvedLayoutItem, style:ComputedStyle):Void {
		var shadowColor = color ?? style.getColor(StyleProperty.ShadowColor);
		var x = offsetX ?? style.getNumber(StyleProperty.ShadowOffsetX);
		var y = offsetY ?? style.getNumber(StyleProperty.ShadowOffsetY);
		var radius = blurRadius ?? style.getNumber(StyleProperty.ShadowBlur);
		if (shadowColor == null || shadowColor.alpha <= 0.0)
			return;
		var radii = style.getRadii(StyleProperty.Radius);
		var resolvedSpread = spread ?? style.getNumber(StyleProperty.ShadowSpread);
		scratchRadii[0] = radii.topLeft;
		scratchRadii[1] = radii.topRight;
		scratchRadii[2] = radii.bottomRight;
		scratchRadii[3] = radii.bottomLeft;
		canvas.drawBoxShadow(Rect(0.0, 0.0, geometry.width, geometry.height), x, y, radius,
			resolvedSpread, scratchRadii, shadowColor);
	}

	override public function copy():Decoration
		return ShadowDecoration(color, offsetX, offsetY, blurRadius, spread);

	override public function cacheKey():String
		return 'shadow:${Decoration.colorKey(color)}:$offsetX,$offsetY,$blurRadius,$spread';

	override public function isEqual(other:Decoration):Bool {
		if (other == null || other.kind != kind)
			return false;
		var value:ShadowDecoration = cast other;
		return VisualEffect.equalColor(color, value.color) && offsetX == value.offsetX && offsetY == value.offsetY
			&& blurRadius == value.blurRadius && spread == value.spread;
	}

	override public function interpolate(other:Decoration, amount:Float):Decoration {
		if (other == null || other.kind != kind)
			return Decoration.discrete(this, other, amount);
		var value:ShadowDecoration = cast other;
		if (color == null || value.color == null || offsetX == null || value.offsetX == null || offsetY == null
			|| value.offsetY == null || blurRadius == null || value.blurRadius == null || spread == null
			|| value.spread == null) {
			return amount < 0.5 ? copy() : value.copy();
		}
		return ShadowDecoration(VisualEffect.interpolateColor(color, value.color, amount),
			offsetX + (value.offsetX - offsetX) * amount,
			offsetY + (value.offsetY - offsetY) * amount,
			blurRadius + (value.blurRadius - blurRadius) * amount,
			spread + (value.spread - spread) * amount);
	}

	override public function describe():String
		return 'shadow(${color == null ? "style" : color.red + "," + color.green + "," +
			color.blue + "," + color.alpha},${offsetX ?? "style"},'
			+ '${offsetY ?? "style"},${blurRadius ?? "style"},'
			+ '${spread ?? "style"})';
}
