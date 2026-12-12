package haxeon.gpu;

import haxeon.platform.BindingError;

import haxeon.gpu.CommandBuffer;
import haxeon.gpu.Enums;
import haxeon.gpu.RenderPassDesc;
import haxeon.platform.SurfaceFrame;
import haxeon.platform.SurfaceFrameStep;

import haxeon.gpu.Renderer;

import haxeon.gpu.GpuResult;

import haxeon.gpu.Enums.BatchPassKind;
import nativekit.ffi.NativeKitGpu;

/** Reusable sealed submission batch owned by one renderer. */
class Batch implements Disposable {
	final renderer:Renderer;
	final registration:haxeon.platform.DisposalRegistration;
	final value:nkgpu_batch;
	var sealed:Bool = false;
	var disposed:Bool = false;

	private function new(renderer:Renderer, value:nkgpu_batch) {
		this.renderer = renderer;
		this.value = value;
		registration = renderer.registerResource(rendererClosed);
	}

	internal static function begin(renderer:Renderer):Batch {
		renderer.ensureLive();
		var made = NativeKitGpu.nkgpu_batch_begin(renderer.nativeHandle());
		GpuResult.check(made.status, "batch.begin");
		return new Batch(renderer, made.out_batch);
	}

	/** Appends a window-surface pass to this batch. */
	public function windowPass(width:Int, height:Int, clear:Bool = true):Batch {
		appendPass(BatchPassKind.Window, width, height, clear);
		return this;
	}

	/** Appends a compute pass to this batch. */
	public function computePass():Batch {
		appendPass(BatchPassKind.Compute, 0, 0, false);
		return this;
	}

	/** Appends a general attachment-based render pass to this batch. */
	public function renderPass(desc:RenderPassDesc):Batch {
		ensureMutable();
		if (desc == null)
			throw BindingError.invalidArgument("Batch.renderPass", "GPU batch render-pass descriptor must not be null");
		GpuResult.check(NativeKitGpu.nkgpu_batch_append_render_pass(value, desc.nativeValue()),
			"batch.renderPass");
		return this;
	}

	/** Appends a copy/transfer pass to this batch. */
	public function copyPass():Batch {
		appendPass(BatchPassKind.Copy, 0, 0, false);
		return this;
	}

	/** Appends a packed command buffer to the most recent pass. */
	public function commands(commands:CommandBuffer):Batch {
		ensureMutable();
		if (commands == null || commands.size() <= 0)
			throw BindingError.invalidArgument("Batch.commands", "GPU batch command buffer must not be empty");
		commands.ensureRenderer(renderer);
		GpuResult.check(NativeKitGpu.nkgpu_batch_append_command(value, commands.data(), commands.size()),
			"batch.commands");
		return this;
	}

	/** Freezes this batch; repeated sealing is safe. */
	public function seal():Batch {
		ensureLive();
		GpuResult.check(NativeKitGpu.nkgpu_batch_seal(value), "batch.seal");
		sealed = true;
		return this;
	}

	/** Replays a sealed batch on the render executor. The caller presents an acquired frame. */
	public function submit(?frame:SurfaceFrame):Void {
		ensureLive();
		if (!sealed)
			throw BindingError.invalidState("Batch.submit", "GPU batch must be sealed before submission");
		renderer.ensureResourceOperation();
		if (frame == null)
			// C takes a null frame target as "no frame", but the header does not mark it NK_NULLABLE for the binding.
			GpuResult.check(@:nullSafety(Off) NativeKitGpu.nkgpu_batch_submit(renderer.nativeHandle(), value, null),
				"batch.submit");
		else {
			if (!renderer.ownsFrame(frame))
				throw BindingError.invalidArgument("Batch.submit", "Frame belongs to another surface");
			GpuResult.check(NativeKitGpu.nkgpu_batch_submit(renderer.nativeHandle(), value,
				frame.nativeTarget()), "batch.submit");
		}
	}

	/** Prepares this sealed batch for platform-frame submission. */
	public function frameStep():SurfaceFrameStep {
		ensureLive();
		var made = NativeKitGpu.nkgpu_frame_step_batch(renderer.nativeHandle(), value);
		GpuResult.check(made.status, "batch.frameStep");
		return new SurfaceFrameStep(made.out_step);
	}

	public function dispose():Void {
		if (disposed)
			return;
		GpuResult.check(NativeKitGpu.nkgpu_batch_destroy(value), "batch.dispose");
		disposed = true;
		registration.detach();
	}

	/** Whether it has been disposed. */
	public function isDisposed():Bool
		return disposed;

	@:allow(haxeon.gpu.Renderer)
	function rendererClosed():Void {
		disposed = true;
		registration.detach();
	}

	function appendPass(kind:BatchPassKind, width:Int, height:Int, clear:Bool):Void {
		ensureMutable();
		if (kind == BatchPassKind.Window && (width <= 0 || height <= 0))
			throw BindingError.invalidArgument("Batch.appendPass", "GPU batch window-pass dimensions must be positive");
		var pass = new nkgpu_batch_pass {
			struct_size = nkgpu_batch_pass.byteSize(),
			kind = kind,
			clear = clear ? 1 : 0,
			width = width,
			height = height
		};
		GpuResult.check(NativeKitGpu.nkgpu_batch_append_pass(value, pass), "batch.appendPass");
	}

	function ensureMutable():Void {
		ensureLive();
		if (sealed)
			throw BindingError.invalidState("Batch.ensureMutable", "GPU batch has been sealed");
	}

	function ensureLive():Void {
		if (disposed)
			throw BindingError.disposed("Batch.ensureLive", "GPU batch has been disposed");
		renderer.ensureLive();
	}
}
