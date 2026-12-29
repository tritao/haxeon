package haxeon.gpu;

import haxeon.platform.BindingError;

import haxeon.gpu.Pipeline;
import haxeon.gpu.Readback;
import haxeon.gpu.RenderPassDesc;
import haxeon.gpu.Shader;
import haxeon.gpu.Timestamp;
import haxeon.platform.window.Surface;

import nativekit.ffi.NativeKitGpu;
import nativekit.ffi.NativeKitGpu.GpuStatus;

import haxeon.gpu.Enums.ImageFormat;
import haxeon.gpu.Pipeline.PipelineBuilder;
import haxeon.gpu.Shader.ShaderBuilder;

/** Owns one renderer and all resources created through it. */
class Renderer implements Disposable {
	final registration:Null<haxeon.platform.interop.DisposalRegistration>;
	final resources = haxeon.platform.interop.DisposalRegistry();
	var disposed:Bool = false;
	var frameActive:Bool = false;
	var passActive:Bool = false;

	private function new(final surface:Null<Surface>, var value:nkgpu_renderer) {
		registration = surface == null ? null : surface.registerDependent(dispose);
	}

	/**
	 * A renderer drawing to `surface`, disposed with it, or why the device cannot give one (`Unsupported` where the
	 * system has no backend the module was built with).
	 */
	public static function create(surface:Surface):Result<Renderer, GpuError> {
		var made = NativeKitGpu.nkgpu_renderer_create(surface.nativeHandle());
		return GpuResult.made(made.status, "renderer.create", () -> Renderer(surface, made.out_renderer));
	}

	/**
	 * A windowless GPU renderer for offscreen render passes, compute, and readback without creating an OS window or
	 * display surface (`Unsupported` where no headless graphics backend is available).
	 */
	public static function createHeadless():Result<Renderer, GpuError> {
		var made = NativeKitGpu.nkgpu_renderer_create_headless();
		return GpuResult.made(made.status, "renderer.createHeadless", () -> Renderer(null, made.out_renderer));
	}

	/**
	 * The native renderer, for a library whose own native code draws through it (a scene renderer attached to the app's
	 * GPU), as `Surface.nativeHandle` gives the surface. It stays the renderer's: the caller neither keeps it past the
	 * renderer's disposal nor destroys it.
	 */
	public function nativeHandle():nkgpu_renderer {
		ensureLive();
		return value;
	}

	/** Returns optional backend capabilities through the portable GPU envelope. */
	public function features():Features {
		ensureLive();
		var result = NativeKitGpu.nkgpu_query_features(value);
		GpuResult.check(result.status, "renderer.features");
		return Features.fromNative(result.out_features);
	}

	/** Returns portable resource and binding limits for this renderer. */
	public function limits():Limits {
		ensureLive();
		var result = NativeKitGpu.nkgpu_query_limits(value);
		GpuResult.check(result.status, "renderer.limits");
		return Limits.fromNative(result.out_limits);
	}

	/** Returns the portable operations supported by one image format. */
	public function imageFormatSupport(format:ImageFormat):ImageFormatSupport {
		ensureLive();
		var result = NativeKitGpu.nkgpu_query_image_format_support(value, format);
		GpuResult.check(result.status, "renderer.imageFormatSupport");
		return ImageFormatSupport.fromNative(result.out_support);
	}

	/** Starts a frame drawing to the window. Throws when one is already active. */
	public function beginFrame():Void {
		ensureLive();
		if (frameActive)
			throw BindingError.invalidState("Renderer.beginFrame", "GPU frame is already active");
		GpuResult.check(NativeKitGpu.nkgpu_begin_frame(value), "renderer.beginFrame");
		frameActive = true;
		passActive = true;
	}

	/** Ends the frame and presents it. */
	public function endFrame():Void {
		ensureLive();
		if (!frameActive)
			throw BindingError.invalidState("Renderer.endFrame", "GPU frame is not active");
		finishFrame(NativeKitGpu.nkgpu_end_frame(value), "renderer.endFrame");
	}

	/** Draws one surface frame and preserves the original error if cleanup also fails. */
	public function withFrame(draw:() -> Void):Void {
		beginFrame();
		try {
			draw();
			endFrame();
		} catch (error:Exception) {
			try abortFrame() catch (_:Exception) {
				// Preserve the original draw/endFrame exception during cleanup.
			}
			throw error;
		}
	}

	/** Ends an interrupted frame so the renderer can be reused or disposed. */
	public function abortFrame():Void {
		ensureLive();
		if (!frameActive)
			return;
		finishFrame(NativeKitGpu.nkgpu_frame_abort(value), "renderer.abortFrame");
	}

	function finishFrame(status:GpuStatus, operation:String):Void {
		if (status == GpuStatus.Ok || status == GpuStatus.ErrorDeviceLost) {
			frameActive = false;
			passActive = false;
		}
		GpuResult.check(status, operation);
	}

	/** Begins a frame that will contain explicit render, compute, or copy passes. */
	public function beginPassFrame():Void {
		ensureLive();
		if (frameActive)
			throw BindingError.invalidState("Renderer.beginPassFrame", "GPU frame is already active");
		GpuResult.check(NativeKitGpu.nkgpu_frame_begin(value), "renderer.beginPassFrame");
		frameActive = true;
		passActive = false;
	}

	/** Begins a generic render pass inside an explicit pass frame. */
	public function beginRenderPass(desc:RenderPassDesc):Void {
		ensureLive();
		if (!frameActive || passActive) {
			throw BindingError.invalidState("Renderer.beginRenderPass",
				"GPU render pass requires a frame without an active pass");
		}
		if (desc == null) {
			throw BindingError.invalidArgument("Renderer.beginRenderPass",
				"GPU render-pass descriptor must not be null");
		}
		GpuResult.check(NativeKitGpu.nkgpu_begin_render_pass(value, desc.nativeValue()),
			"renderer.beginRenderPass");
		passActive = true;
	}

	/** Begins a compute pass inside an explicit pass frame. */
	public function beginComputePass():Void {
		ensureLive();
		if (!frameActive || passActive) {
			throw BindingError.invalidState("Renderer.beginComputePass",
				"GPU compute pass requires a frame without an active pass");
		}
		GpuResult.check(NativeKitGpu.nkgpu_begin_compute_pass(value), "renderer.beginComputePass");
		passActive = true;
	}

	/** Begins a transfer pass inside an explicit pass frame. */
	public function beginCopyPass():Void {
		ensureLive();
		if (!frameActive || passActive) {
			throw BindingError.invalidState("Renderer.beginCopyPass",
				"GPU copy pass requires a frame without an active pass");
		}
		GpuResult.check(NativeKitGpu.nkgpu_begin_copy_pass(value), "renderer.beginCopyPass");
		passActive = true;
	}

	/** Ends the active generic render, compute, or copy pass. */
	public function endPass():Void {
		ensureFrame();
		if (!passActive)
			throw BindingError.invalidState("Renderer.endPass", "GPU pass is not active");
		GpuResult.check(NativeKitGpu.nkgpu_end_pass(value), "renderer.endPass");
		passActive = false;
	}

	/** Dispatches compute workgroups in the active compute pass. */
	public function dispatch(x:Int, y:Int = 1, z:Int = 1):Void {
		ensureFrame();
		if (x <= 0 || y <= 0 || z <= 0)
			throw BindingError.invalidArgument("Renderer.dispatch", "GPU dispatch dimensions must be positive");
		GpuResult.check(NativeKitGpu.nkgpu_dispatch(value, x, y, z), "renderer.dispatch");
	}

	/** Copies a byte range between buffers in the active copy pass. */
	public function copyBuffer(source:Buffer, destination:Buffer, size:Int,
			sourceOffset:Int = 0, destinationOffset:Int = 0):Void {
		ensureFrame();
		source.ensureLive();
		destination.ensureLive();
		if (source.rendererOwner() != this || destination.rendererOwner() != this || size <= 0 || sourceOffset < 0
			|| destinationOffset < 0) {
			throw BindingError.invalidArgument("Renderer.copyBuffer", "GPU buffer-copy arguments are invalid");
		}
		var desc = new nkgpu_buffer_copy_desc {
			struct_size = nkgpu_buffer_copy_desc.byteSize(),
			source = source.nativeHandle(),
			source_offset = sourceOffset,
			destination = destination.nativeHandle(),
			destination_offset = destinationOffset,
			size = size
		};
		GpuResult.check(NativeKitGpu.nkgpu_buffer_copy(value, desc), "renderer.copyBuffer");
	}

	/** Copies a 2D image region in the active copy pass. */
	public function copyImage(source:Image, destination:Image, width:Int, height:Int,
			sourceX:Int = 0, sourceY:Int = 0, destinationX:Int = 0, destinationY:Int = 0):Void {
		ensureFrame();
		source.ensureLive();
		destination.ensureLive();
		if (source.rendererOwner() != this || destination.rendererOwner() != this || width <= 0 || height <= 0
			|| sourceX < 0 || sourceY < 0 || destinationX < 0 || destinationY < 0) {
			throw BindingError.invalidArgument("Renderer.copyImage", "GPU image-copy arguments are invalid");
		}
		var desc = new nkgpu_image_copy_desc {
			struct_size = nkgpu_image_copy_desc.byteSize(),
			source = source.nativeHandle(),
			source_mip = 0,
			source_layer = 0,
			source_x = sourceX,
			source_y = sourceY,
			destination = destination.nativeHandle(),
			destination_mip = 0,
			destination_layer = 0,
			destination_x = destinationX,
			destination_y = destinationY,
			width = width,
			height = height
		};
		GpuResult.check(NativeKitGpu.nkgpu_image_copy(value, desc), "renderer.copyImage");
	}

	/** Uploads a buffer rectangle into an image in the active copy pass. */
	public function bufferToImage(source:Buffer, destination:Image, width:Int, height:Int,
			rowPitch:Int = 0, bufferOffset:Int = 0, x:Int = 0, y:Int = 0,
			mipLevel:Int = 0, layer:Int = 0):Void {
		ensureFrame();
		source.ensureLive();
		destination.ensureLive();
		if (source.rendererOwner() != this || destination.rendererOwner() != this || width <= 0 || height <= 0
			|| rowPitch < 0 || bufferOffset < 0 || x < 0 || y < 0 || mipLevel < 0 || layer < 0) {
			throw BindingError.invalidArgument("Renderer.bufferToImage", "GPU buffer-to-image arguments are invalid");
		}
		var desc = new nkgpu_buffer_image_copy_desc {
			struct_size = nkgpu_buffer_image_copy_desc.byteSize(),
			buffer = source.nativeHandle(),
			buffer_offset = bufferOffset,
			row_pitch = rowPitch,
			image = destination.nativeHandle(),
			mip_level = mipLevel,
			layer = layer,
			x = x,
			y = y,
			width = width,
			height = height
		};
		GpuResult.check(NativeKitGpu.nkgpu_buffer_to_image(value, desc), "renderer.bufferToImage");
	}

	/** Downloads an image rectangle into a buffer in top-to-bottom row order. */
	public function imageToBuffer(source:Image, destination:Buffer, width:Int, height:Int,
			rowPitch:Int = 0, bufferOffset:Int = 0, x:Int = 0, y:Int = 0,
			mipLevel:Int = 0, layer:Int = 0):Void {
		ensureFrame();
		source.ensureLive();
		destination.ensureLive();
		if (source.rendererOwner() != this || destination.rendererOwner() != this || width <= 0 || height <= 0
			|| rowPitch < 0 || bufferOffset < 0 || x < 0 || y < 0 || mipLevel < 0 || layer < 0) {
			throw BindingError.invalidArgument("Renderer.imageToBuffer", "GPU image-to-buffer arguments are invalid");
		}
		var desc = new nkgpu_buffer_image_copy_desc {
			struct_size = nkgpu_buffer_image_copy_desc.byteSize(),
			buffer = destination.nativeHandle(),
			buffer_offset = bufferOffset,
			row_pitch = rowPitch,
			image = source.nativeHandle(),
			mip_level = mipLevel,
			layer = layer,
			x = x,
			y = y,
			width = width,
			height = height
		};
		GpuResult.check(NativeKitGpu.nkgpu_image_to_buffer(value, desc), "renderer.imageToBuffer");
	}

	/** Applies a framebuffer-pixel viewport to the active render pass. */
	public function viewport(x:Int, y:Int, width:Int, height:Int):Void {
		ensureFrame();
		if (width <= 0 || height <= 0)
			throw BindingError.invalidArgument("Renderer.viewport", "GPU viewport dimensions must be positive");
		GpuResult.check(NativeKitGpu.nkgpu_apply_viewport(value, x, y, width, height), "renderer.viewport");
	}

	/** Applies or disables a framebuffer-pixel scissor rectangle. */
	public function scissor(enabled:Bool, x:Int = 0, y:Int = 0, width:Int = 0,
			height:Int = 0):Void {
		ensureFrame();
		if (enabled && (width <= 0 || height <= 0)) {
			throw BindingError.invalidArgument("Renderer.scissor",
				"GPU scissor dimensions must be positive when enabled");
		}
		GpuResult.check(NativeKitGpu.nkgpu_apply_scissor(value, enabled ? 1 : 0, x, y, width, height),
			"renderer.scissor");
	}

	/** Replays `commands` in the active pass. */
	public function submit(commands:CommandBuffer):Void {
		ensureFrame();
		commands.ensureRenderer(this);
		GpuResult.check(NativeKitGpu.nkgpu_submit_commands(value, commands.data(), commands.size()), "renderer.submit");
	}

	/** A command buffer with room for `capacity` bytes of commands; it grows when full. */
	public function commandBuffer(capacity:Int):CommandBuffer {
		ensureLive();
		return CommandBuffer(this, capacity);
	}

	/** Starts a batch of passes to seal and submit together. */
	public function batch():Batch
		return Batch.begin(this);

	@:allow(haxeon.gpu.Batch)
	function ownsFrame(frame:haxeon.platform.window.SurfaceFrame):Bool
		return surface != null && frame.belongsTo(surface);

	/** Starts a uniform block of `size` bytes for the next draws. */
	public function uniforms(size:Int):Uniforms {
		ensureFrame();
		if (size <= 0)
			throw BindingError.invalidArgument("Renderer.uniforms", "GPU uniform block size must be positive");
		var made = NativeKitGpu.nkgpu_uniforms_begin(value, size);
		GpuResult.check(made.status, "renderer.uniforms");
		return Uniforms(this, made.out_builder);
	}

	/** Draws `elementCount` elements from `baseElement`, `instanceCount` times. */
	public function draw(baseElement:Int, elementCount:Int, instanceCount:Int = 1):Void {
		ensureFrame();
		if (baseElement < 0 || elementCount <= 0 || instanceCount <= 0)
			throw BindingError.invalidArgument("Renderer.draw", "GPU draw range and instance count must be positive");
		GpuResult.check(NativeKitGpu.nkgpu_draw(value, baseElement, elementCount, instanceCount), "renderer.draw");
	}

	public function dispose():Void {
		if (disposed)
			return;
		if (frameActive)
			throw BindingError.invalidState("Renderer.dispose", "Cannot dispose a GPU renderer during an active frame");
		GpuResult.check(NativeKitGpu.nkgpu_renderer_destroy(value), "renderer.dispose");
		disposed = true;
		registration?.detach();
		resources.releaseAll();
	}

	/** Whether it has been disposed. */
	public function isDisposed():Bool
		return disposed;

	@:allow(haxeon.gpu.Buffer, haxeon.gpu.Image, haxeon.gpu.Sampler, haxeon.gpu.Shader, haxeon.gpu.Pipeline,
		haxeon.gpu.Readback, haxeon.gpu.Timestamp, haxeon.gpu.Batch, haxeon.gpu.CommandBuffer, haxeon.gpu.Uniforms)
	function ensureFrame():Void {
		ensureLive();
		if (!frameActive)
			throw BindingError.invalidState("Renderer.ensureFrame", "GPU operation requires an active frame");
	}

	@:allow(haxeon.gpu.Buffer, haxeon.gpu.Image, haxeon.gpu.Sampler, haxeon.gpu.Shader, haxeon.gpu.ShaderBuilder,
		haxeon.gpu.Pipeline, haxeon.gpu.PipelineBuilder, haxeon.gpu.Readback, haxeon.gpu.Timestamp, haxeon.gpu.Batch,
		haxeon.gpu.CommandBuffer, haxeon.gpu.Uniforms)
	function ensureLive():Void {
		if (disposed)
			throw BindingError.disposed("Renderer.ensureLive", "GPU renderer has been disposed");
	}

	@:allow(haxeon.gpu.Buffer, haxeon.gpu.Image, haxeon.gpu.Sampler, haxeon.gpu.Shader, haxeon.gpu.ShaderBuilder,
		haxeon.gpu.Pipeline, haxeon.gpu.PipelineBuilder, haxeon.gpu.Readback, haxeon.gpu.Timestamp, haxeon.gpu.Batch,
		haxeon.gpu.Uniforms)
	function registerResource(escaping release:() -> Void):haxeon.platform.interop.DisposalRegistration {
		ensureLive();
		return resources.register(release);
	}

	@:allow(haxeon.gpu.Buffer, haxeon.gpu.Image, haxeon.gpu.Sampler, haxeon.gpu.Shader, haxeon.gpu.ShaderBuilder,
		haxeon.gpu.Pipeline, haxeon.gpu.PipelineBuilder, haxeon.gpu.Readback, haxeon.gpu.Batch,
		haxeon.gpu.Uniforms)
	@:allow(haxeon.gpu.Timestamp)
	function ensureResourceOperation():Void {
		ensureLive();
		if (frameActive) {
			throw BindingError.invalidState("Renderer.ensureResourceOperation",
				"GPU resources can only change while the renderer is idle");
		}
	}
}
