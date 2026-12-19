package haxeon.canvas;

import haxeon.canvas.Canvas.CompositeMode;
import haxeon.canvas.Canvas.LineCap;
import haxeon.canvas.Canvas.LineJoin;
import haxeon.canvas.Mask.MaskKind;
import haxeon.canvas.VisualEffect.*;

import nativekit.ffi.NativeKitCanvas;
import std.bytes.BytesBuffer;

internal class CanvasCommandBuffer {
	final buffer:BytesBuffer;

	public function new(capacity:Int) {
		if (capacity <= 0)
			throw new Exception("command buffer capacity must be positive");
		buffer = new BytesBuffer(capacity);
	}

	internal function reset():Void
		buffer.reset();

	public function save():Void
		header(NativeKitCanvas.CommandOpcode.PushState, nkcanvas_command_header.byteSize());

	public function restore():Void
		header(NativeKitCanvas.CommandOpcode.PopState, nkcanvas_command_header.byteSize());

	public function transform(a:Float, b:Float, c:Float, d:Float, x:Float, y:Float):Void {
		header(NativeKitCanvas.CommandOpcode.SetTransform, nkcanvas_transform_command.byteSize());
		float(a);
		float(b);
		float(c);
		float(d);
		float(x);
		float(y);
	}

	public function globalAlpha(alpha:Float):Void {
		header(NativeKitCanvas.CommandOpcode.SetGlobalAlpha, nkcanvas_scalar_command.byteSize());
		float(alpha);
	}

	public function composite(mode:CompositeMode):Void {
		header(NativeKitCanvas.CommandOpcode.SetCompositeMode, nkcanvas_composite_command.byteSize());
		word(mode.rawValue);
	}

	public function paint(value:Paint):Void
		resource(NativeKitCanvas.CommandOpcode.SetPaint, value);

	public function clipRect(x:Float, y:Float, width:Float, height:Float):Void {
		header(NativeKitCanvas.CommandOpcode.ClipRect, nkcanvas_rect_command.byteSize());
		float(x);
		float(y);
		float(width);
		float(height);
	}

	public function drawPath(path:Path):Void
		resource(NativeKitCanvas.CommandOpcode.DrawPath, path);

	public function drawImage(image:Image, x:Float, y:Float, width:Float,
			height:Float):Void
		drawRect(NativeKitCanvas.CommandOpcode.DrawImage, image, x, y, width, height);

	public function drawSurface(surface:GraphicsSurface, x:Float, y:Float, width:Float,
			height:Float):Void
		drawRect(NativeKitCanvas.CommandOpcode.DrawRenderTarget, surface, x, y, width, height);

	/** Internal display-list encoding; blurSigma is already in renderer sigma units. */
	public function drawBoxShadow(x:Float, y:Float, width:Float, height:Float, offsetX:Float,
			offsetY:Float, blurSigma:Float, spread:Float, radii:Array<Float>, color:Color):Void {
		if (radii == null || radii.length != 4)
			throw new Exception("Box shadow requires four corner radii and a color");
		header(NativeKitCanvas.CommandOpcode.DrawBoxShadow, nkcanvas_draw_box_shadow_command.byteSize());
		float(x);
		float(y);
		float(width);
		float(height);
		float(offsetX);
		float(offsetY);
		float(blurSigma);
		float(spread);
		for (radius in radii)
			float(radius);
		float(color.red);
		float(color.green);
		float(color.blue);
		float(color.alpha);
	}

	public function drawText(layout:TextLayout, x:Float, y:Float):Void
		drawRect(NativeKitCanvas.CommandOpcode.DrawTextLayout, layout, x, y, 0.0, 0.0);

	public function drawRectBorder(rect:Rect, width:Float, color:Color):Void {
		header(NativeKitCanvas.CommandOpcode.DrawRectBorder, nkcanvas_draw_rect_border_command.byteSize());
		float(rect.x);
		float(rect.y);
		float(rect.width);
		float(rect.height);
		float(width);
		float(color.red);
		float(color.green);
		float(color.blue);
		float(color.alpha);
	}

	static final EMPTY_EFFECTS:Array<VisualEffect> = [];

	public function beginLayer(opacity:Float, mode:CompositeMode = CompositeMode.SourceOver,
			?bounds:Rect, ?effects:EffectChain, ?mask:Mask, ?backdropEffects:EffectChain):Void {
		var foreground = effects == null ? EMPTY_EFFECTS : effects.normalized().effects;
		var backdrop = backdropEffects == null ? EMPTY_EFFECTS : backdropEffects.normalized().effects;
		if (foreground.length > NativeKitCanvasConstants.NKCANVAS_EFFECT_PROGRAM_MAX_OPS
			|| backdrop.length > NativeKitCanvasConstants.NKCANVAS_EFFECT_PROGRAM_MAX_OPS)
			throw new Exception("Effect chains exceed the native operation limit");
		var hasMask = mask != null;
		var isolated = opacity < 1.0 || bounds != null || foreground.length > 0 || backdrop.length > 0 || hasMask;
		var flags = isolated ? 1 : 0;
		if (bounds != null)
			flags |= 2;
		// Fixed prefix + only the active foreground and backdrop operations.
		var commandSize = nkcanvas_layer_command.byteSize()
			+ (foreground.length + backdrop.length) * nkcanvas_effect_op_command.byteSize();
		header(NativeKitCanvas.CommandOpcode.BeginLayer, commandSize,
			NativeKitCanvasConstants.NKCANVAS_LAYER_COMMAND_VERSION);
		float(opacity);
		word(mode.rawValue);
		if (bounds == null) {
			float(0.0);
			float(0.0);
			float(0.0);
			float(0.0);
		} else {
			float(bounds.x);
			float(bounds.y);
			float(bounds.width);
			float(bounds.height);
		}
		word(flags);
		writeMask(mask);
		word(foreground.length);
		word(backdrop.length);
		for (effect in foreground)
			effect.writeTo(this);
		for (effect in backdrop)
			effect.writeTo(this);
	}

	internal function writeBlurEffect(sigma:Float):Void {
		word(NativeKitCanvas.CanvasEffectKind.Blur.rawValue);
		float(sigma);
		for (_ in 1...20)
			float(0.0);
		writeEmptyCustom();
	}

	internal function writeDropShadowEffect(sigma:Float, offsetX:Float, offsetY:Float, color:Color):Void {
		word(NativeKitCanvas.CanvasEffectKind.DropShadow.rawValue);
		float(sigma);
		float(0.0);
		float(offsetX);
		float(offsetY);
		float(color.red);
		float(color.green);
		float(color.blue);
		float(color.alpha);
		for (_ in 8...20)
			float(0.0);
		writeEmptyCustom();
	}

	internal function writeColorMatrixEffect(matrix:Array<Float>):Void {
		word(NativeKitCanvas.CanvasEffectKind.ColorMatrix.rawValue);
		for (component in matrix)
			float(component);
		writeEmptyCustom();
	}

	internal function writeCustomEffect(id:Int, overflow:InkOverflow, components:Array<Float>):Void {
		word(NativeKitCanvas.CanvasEffectKind.Custom.rawValue);
		for (_ in 0...20)
			float(0.0);
		word(id);
		word(components.length);
		word(1);
		word(1);
		float(overflow.left);
		float(overflow.top);
		float(overflow.right);
		float(overflow.bottom);
		for (index in 0...NativeKitCanvasConstants.NKCANVAS_CUSTOM_EFFECT_PARAMETER_COMPONENTS)
			float(index < components.length ? components[index] : 0.0);
	}

	function writeEmptyCustom():Void {
		for (_ in 0...4)
			word(0);
		for (_ in 0...4)
			float(0.0);
		for (_ in 0...NativeKitCanvasConstants.NKCANVAS_CUSTOM_EFFECT_PARAMETER_COMPONENTS)
			float(0.0);
	}

	function writeMask(value:Null<Mask>):Void {
		if (value == null) {
			word(NativeKitCanvas.CanvasMaskKind.None.rawValue);
			word(0);
			for (_ in 0...8)
				float(0.0);
			return;
		}
		word(value.kind.rawValue);
		word(value.image == null ? 0 : value.image.nativeHandle().rawValue);
		for (index in 0...8) {
			var parameter = 0.0;
			switch value.kind {
				case MaskKind.RoundedRect | MaskKind.Circle:
					if (index == 0) parameter = value.radius;
				case MaskKind.LinearGradient:
					parameter = switch index {
						case 0: value.x0;
						case 1: value.y0;
						case 2: value.x1;
						case 3: value.y1;
						case 4: value.alpha0;
						case 5: value.alpha1;
						default: 0.0;
					};
				default:
			}
			float(parameter);
		}
	}

	public function endLayer():Void
		header(NativeKitCanvas.CommandOpcode.EndLayer, nkcanvas_command_header.byteSize());

	public function strokePath(path:Path, width:Float, cap:LineCap = LineCap.Butt, join:LineJoin = LineJoin.Miter,
			miterLimit:Float = 4.0):Void {
		header(NativeKitCanvas.CommandOpcode.StrokePath, nkcanvas_stroke_path_command.byteSize());
		word(path.nativeHandle().rawValue);
		float(width);
		word(cap.rawValue);
		word(join.rawValue);
		float(miterLimit);
	}

	/** Internal submission bridge; public callers should use Canvas and DisplayList. */
	internal function submit(list:nkcanvas_display_list):NativeKitCanvas.CanvasStatus
		return submitRange(list, 0, buffer.length);

	/** Internal range submission bridge. */
	internal function submitRange(list:nkcanvas_display_list, offset:Int, count:Int):NativeKitCanvas.CanvasStatus {
		var length = buffer.length;
		if (offset < 0 || offset > length || count < 0 || count > length - offset)
			throw new Exception("Command range is out of bounds");
		return NativeKitCanvas.nkcanvas_display_list_submit_slice(list, buffer.rawBytes(), offset, count);
	}

	function resource(opcode:NativeKitCanvas.CommandOpcode, value:CanvasResource):Void {
		header(opcode, nkcanvas_resource_command.byteSize());
		word(value.nativeHandle().rawValue);
	}

	function drawRect(opcode:NativeKitCanvas.CommandOpcode, value:CanvasResource, x:Float, y:Float, width:Float,
			height:Float):Void {
		header(opcode, nkcanvas_draw_rect_command.byteSize());
		word(value.nativeHandle().rawValue);
		float(x);
		float(y);
		float(width);
		float(height);
	}

	function header(opcode:NativeKitCanvas.CommandOpcode, size:Int,
			version:Int = NativeKitCanvasConstants.NKCANVAS_COMMAND_VERSION):Void {
		// One growth check for the whole record; the writes below then fit.
		buffer.ensure(size);
		buffer.addUInt16(opcode.rawValue);
		buffer.addUInt16(version);
		buffer.addInt32(size);
	}

	inline function word(value:Int):Void
		buffer.addInt32(value);

	inline function float(value:Float):Void
		buffer.addFloat(value);
}
