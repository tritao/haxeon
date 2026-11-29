package haxeon.gpu;

import haxeon.platform.BindingError;

import haxeon.gpu.BufferDesc;
import haxeon.gpu.CommandBuffer;
import haxeon.gpu.Enums;

import haxeon.gpu.Renderer;

import haxeon.gpu.GpuResult;
import nativekit.ffi.NativeKitGpu;

import haxeon.gpu.Enums.BufferUsage;
import std.bytes.Bytes;

/** Renderer-owned GPU buffer; its handle cannot be used after disposal. */
class Buffer implements Disposable {
	final renderer:Renderer;
	final registration:haxeon.platform.DisposalRegistration;
	final value:nkgpu_buffer;
	var disposed:Bool = false;

	private function new(renderer:Renderer, value:nkgpu_buffer) {
		this.renderer = renderer;
		this.value = value;
		registration = renderer.registerResource(rendererClosed);
	}

	/** Creates a buffer from the current generic buffer descriptor. */
	public static function create(renderer:Renderer, desc:BufferDesc):Buffer {
		if (desc == null || desc.size <= 0)
			throw BindingError.invalidArgument("Buffer.create", "GPU buffer descriptor size must be positive");
		renderer.ensureResourceOperation();
		var made = NativeKitGpu.nkgpu_buffer_create_desc(renderer.nativeHandle(), desc.nativeValue());
		GpuResult.check(made.status, "buffer.create");
		return new Buffer(renderer, made.out_buffer);
	}

	/** An immutable vertex buffer holding `data`. */
	public static function fromBytes(renderer:Renderer, data:Bytes):Buffer {
		if (data == null || data.length == 0)
			throw BindingError.invalidArgument("Buffer.fromBytes", "GPU buffer data must not be empty");
		renderer.ensureResourceOperation();
		var made = NativeKitGpu.nkgpu_buffer_create(renderer.nativeHandle(), data, data.length);
		GpuResult.check(made.status, "buffer.create");
		return new Buffer(renderer, made.out_buffer);
	}

	/** An immutable vertex buffer holding `values` as 32-bit floats. */
	public static function vertexFloats(renderer:Renderer, values:Array<Float>):Buffer {
		if (values == null || values.length == 0 || values.length > 536870911)
			throw BindingError.invalidArgument("Buffer.vertexFloats",
				"GPU vertex buffer requires a non-empty, bounded float array");
		renderer.ensureResourceOperation();
		var madeBuilder = NativeKitGpu.nkgpu_buffer_begin_kind(renderer.nativeHandle(), values.length * 4,
			BufferUsage.Vertex);
		GpuResult.check(madeBuilder.status, "buffer.beginVertex");
		for (index in 0...values.length)
			GpuResult.check(NativeKitGpu.nkgpu_buffer_write_f32(madeBuilder.out_builder, index * 4, values[index]),
				"buffer.writeFloat");
		var made = NativeKitGpu.nkgpu_buffer_end(madeBuilder.out_builder);
		GpuResult.check(made.status, "buffer.endVertex");
		return new Buffer(renderer, made.out_buffer);
	}

	/** An immutable index buffer holding `values` as 16-bit indices. */
	public static function indices16(renderer:Renderer, values:Array<Int>):Buffer {
		if (values == null || values.length == 0 || values.length > 1073741823)
			throw BindingError.invalidArgument("Buffer.indices16",
				"GPU index buffer requires a non-empty, bounded index array");
		renderer.ensureResourceOperation();
		var madeBuilder = NativeKitGpu.nkgpu_buffer_begin_kind(renderer.nativeHandle(), values.length * 2,
			BufferUsage.Index);
		GpuResult.check(madeBuilder.status, "buffer.beginIndex");
		for (index in 0...values.length)
			GpuResult.check(NativeKitGpu.nkgpu_buffer_write_u16(madeBuilder.out_builder, index * 2, values[index]),
				"buffer.writeIndex");
		var made = NativeKitGpu.nkgpu_buffer_end(madeBuilder.out_builder);
		GpuResult.check(made.status, "buffer.endIndex");
		return new Buffer(renderer, made.out_buffer);
	}

	internal function nativeHandle():nkgpu_buffer {
		ensureLive();
		return value;
	}

	/** Binds it as vertex buffer `slot` for the next draws, reading from byte `offset`. */
	public function applyVertex(slot:Int, offset:Int = 0):Void {
		ensureLive();
		renderer.ensureFrame();
		if (slot < 0 || offset < 0)
			throw BindingError.invalidArgument("Buffer.applyVertex",
				"GPU vertex-buffer slot and offset must be non-negative");
		GpuResult.check(NativeKitGpu.nkgpu_apply_vertex_buffer(renderer.nativeHandle(), slot, value, offset),
			"buffer.applyVertex");
	}

	/** Binds it as the index buffer for the next draws, reading from byte `offset`. */
	public function applyIndex(offset:Int = 0):Void {
		ensureLive();
		renderer.ensureFrame();
		if (offset < 0)
			throw BindingError.invalidArgument("Buffer.applyIndex", "GPU index-buffer offset must be non-negative");
		GpuResult.check(NativeKitGpu.nkgpu_apply_index_buffer(renderer.nativeHandle(), value, offset),
			"buffer.applyIndex");
	}

	/** Binds this buffer as a storage resource in the active pass. */
	public function applyStorage(slot:Int):Void {
		ensureLive();
		renderer.ensureFrame();
		if (slot < 0)
			throw BindingError.invalidArgument("Buffer.applyStorage", "GPU storage-buffer slot must be non-negative");
		GpuResult.check(NativeKitGpu.nkgpu_apply_storage_buffer(renderer.nativeHandle(), slot, value),
			"buffer.applyStorage");
	}

	/** Updates an arbitrary byte range of a dynamic buffer. */
	public function update(offset:Int, data:Bytes):Void {
		ensureLive();
		if (offset < 0 || data == null || data.length == 0)
			throw BindingError.invalidArgument("Buffer.update", "GPU buffer update arguments are invalid");
		GpuResult.check(NativeKitGpu.nkgpu_buffer_update(renderer.nativeHandle(), value, offset, data,
			data.length), "buffer.update");
	}

	public function dispose():Void {
		if (disposed)
			return;
		renderer.ensureResourceOperation();
		GpuResult.check(NativeKitGpu.nkgpu_buffer_destroy(renderer.nativeHandle(), value), "buffer.dispose");
		disposed = true;
		registration.detach();
	}

	/** Whether it has been disposed. */
	public function isDisposed():Bool
		return disposed;

	@:allow(haxeon.gpu.CommandBuffer, haxeon.gpu.Renderer)
	@:allow(haxeon.gpu.Readback)
	function rendererOwner():Renderer
		return renderer;

	@:allow(haxeon.gpu.Renderer)
	function rendererClosed():Void {
		disposed = true;
		registration.detach();
	}

	@:allow(haxeon.gpu.Renderer)
	function ensureLive():Void {
		if (disposed)
			throw BindingError.disposed("Buffer.ensureLive", "GPU buffer has been disposed");
		renderer.ensureLive();
	}
}
