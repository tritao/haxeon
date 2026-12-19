package haxeon.gpu;

import haxeon.platform.BindingError;

import haxeon.gpu.CommandBuffer;
import haxeon.gpu.Enums;

import haxeon.gpu.Renderer;

import haxeon.gpu.GpuResult;
import nativekit.ffi.NativeKitGpu;

import haxeon.gpu.Enums.Filter;
import haxeon.gpu.Enums.Wrap;

/** Renderer-owned texture sampler with typed filter and wrap modes. */
class Sampler implements Disposable {
	final renderer:Renderer;
	final registration:haxeon.platform.interop.DisposalRegistration;
	final value:nkgpu_sampler;
	var disposed:Bool = false;

	private function new(renderer:Renderer, value:nkgpu_sampler) {
		this.renderer = renderer;
		this.value = value;
		registration = renderer.registerResource(rendererClosed);
	}

	/** A sampler filtering and wrapping as given, nearest and clamped by default. */
	public static function create(renderer:Renderer, minFilter:Filter = Filter.Nearest,
			magFilter:Filter = Filter.Nearest, wrapU:Wrap = Wrap.ClampToEdge,
			wrapV:Wrap = Wrap.ClampToEdge):Sampler {
		renderer.ensureResourceOperation();
		var made = NativeKitGpu.nkgpu_sampler_create(renderer.nativeHandle(), minFilter, magFilter, wrapU, wrapV);
		GpuResult.check(made.status, "sampler.create");
		return new Sampler(renderer, made.out_sampler);
	}

	internal function nativeHandle():nkgpu_sampler {
		ensureLive();
		return value;
	}

	/** Binds it to sampler `slot` for the next draws. */
	public function apply(slot:Int):Void {
		ensureLive();
		renderer.ensureFrame();
		if (slot < 0)
			throw BindingError.invalidArgument("Sampler.apply", "GPU sampler slot must be non-negative");
		GpuResult.check(NativeKitGpu.nkgpu_apply_sampler(renderer.nativeHandle(), slot, value), "sampler.apply");
	}

	public function dispose():Void {
		if (disposed)
			return;
		renderer.ensureResourceOperation();
		GpuResult.check(NativeKitGpu.nkgpu_sampler_destroy(renderer.nativeHandle(), value), "sampler.dispose");
		disposed = true;
		registration.detach();
	}

	/** Whether it has been disposed. */
	public function isDisposed():Bool
		return disposed;

	@:allow(haxeon.gpu.CommandBuffer)
	function rendererOwner():Renderer
		return renderer;

	@:allow(haxeon.gpu.Renderer)
	function rendererClosed():Void {
		disposed = true;
		registration.detach();
	}

	function ensureLive():Void {
		if (disposed)
			throw BindingError.disposed("Sampler.ensureLive", "GPU sampler has been disposed");
		renderer.ensureLive();
	}
}
