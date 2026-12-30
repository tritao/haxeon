package haxeon.canvas;

import haxeon.platform.window.Surface;
import haxeon.platform.window.SurfaceFrame;
import haxeon.platform.window.SurfaceFrameStep;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitCanvas;
import nativekit.ffi.NativeKitTypes;
import std.bytes.Bytes;

/** Typed renderer facade for retained UI display lists. */
class Renderer implements Disposable {
	var disposed:Bool;

	private function new(var value:nkcanvas_renderer) {
		disposed = false;
	}

	/** A new renderer, with its own GPU resources. */
	public static function create():Renderer {
		var made = NativeKitCanvas.nkcanvas_renderer_create();
		CanvasResult.check(made.status, "renderer.create");
		return Renderer(made.out_renderer);
	}

	/** Prepares the native backend and returns its borrowed GPU renderer. */
	public function prepare(surface:Surface):Int {
		ensureLive();
		CanvasResult.check(NativeKitCanvas.nkcanvas_renderer_prepare(value, surface.nativeHandle()),
			"renderer.prepare");
		var borrowed = NativeKitCanvas.nkcanvas_renderer_get_gpu_renderer(value);
		CanvasResult.check(borrowed.status, "renderer.gpuRenderer");
		return borrowed.out_gpu_renderer_id;
	}

	/** Prepares the native backend for windowless offscreen rendering and returns its borrowed GPU renderer ID. */
	public function prepareHeadless():Int {
		ensureLive();
		CanvasResult.check(NativeKitCanvas.nkcanvas_renderer_prepare_headless(value), "renderer.prepareHeadless");
		var borrowed = NativeKitCanvas.nkcanvas_renderer_get_gpu_renderer(value);
		CanvasResult.check(borrowed.status, "renderer.gpuRenderer");
		return borrowed.out_gpu_renderer_id;
	}

	/** Draws `list` into this headless renderer's offscreen framebuffer with the sizes `frame` gives. */
	public function renderFrameHeadless(list:DisplayList, frame:FrameInfo):Void {
		ensureLive();
		CanvasResult.check(NativeKitCanvas.nkcanvas_renderer_render_frame_headless(value, list.nativeHandle(),
			frame.nativeValue()), "renderer.renderFrameHeadless");
	}

	/**
	 * Reads back the last frame rendered by this headless renderer as tightly packed top-left RGBA8 pixels into
	 * `destination`, returning the number of bytes written.
	 */
	public function readHeadlessRgba(destination:Bytes):Int {
		ensureLive();
		var result = NativeKitCanvas.nkcanvas_renderer_read_headless_rgba(value, destination, destination.length);
		CanvasResult.check(result.status, "renderer.readHeadlessRgba");
		return result.out_written;
	}

	/** Draws `list` into `surface`, at the surface's own size. */
	public function render(list:DisplayList, surface:Surface):Void {
		ensureLive();
		CanvasResult.check(NativeKitCanvas.nkcanvas_renderer_render(value, list.nativeHandle(), surface.nativeHandle()),
			"renderer.render");
	}

	/** Draws `list` into `surface` with the sizes `frame` gives. */
	public function renderFrame(list:DisplayList, surface:Surface, frame:FrameInfo):Void {
		ensureLive();
		CanvasResult.check(NativeKitCanvas.nkcanvas_renderer_render_frame(value, list.nativeHandle(),
			surface.nativeHandle(),
			frame.nativeValue()), "renderer.renderFrame");
	}

	/** Seals the display list for ordered rendering into the acquired frame. */
	public function frameStep(list:DisplayList, frame:SurfaceFrame, info:FrameInfo,
			loadExisting:Bool = true):SurfaceFrameStep {
		ensureLive();
		var made = NativeKitCanvas.nkcanvas_frame_step_display_list(value, list.nativeHandle(), frame.nativeHandle(),
			info.nativeValue(), loadExisting);
		CanvasResult.check(made.status, "renderer.frameStep");
		return SurfaceFrameStep(made.out_step);
	}

	/** Registers a native-owned shader implementation for a custom effect. */
	public function registerCustomEffect(registration:CustomEffectRegistration):Void {
		ensureLive();
		if (registration == null)
			throw Exception("Custom effect registration is required");
		CanvasResult.check(NativeKitCanvas.nkcanvas_renderer_register_custom_effect(value,
			registration.nativeValue()), "renderer.registerCustomEffect");
	}

	/** Counts of its caches' and cumulative frame work, for profiling. */
	public function stats():RendererStats {
		ensureLive();
		var result = NativeKitCanvas.nkcanvas_renderer_get_stats(value);
		CanvasResult.check(result.status, "renderer.stats");
		return RendererStats.fromNative(result.out_stats);
	}

	var gpuFrameTiming = false;

	/** Measures the GPU time of the renderer's frames while enabled. Off by default; cheap to call each frame. */
	public function setGpuFrameTiming(enabled:Bool):Void {
		if (enabled == gpuFrameTiming)
			return;
		ensureLive();
		CanvasResult.check(NativeKitCanvas.nkcanvas_renderer_set_gpu_frame_timing(value, enabled ? 1 : 0),
			"renderer.setGpuFrameTiming");
		gpuFrameTiming = enabled;
	}

	/** GPU time of the newest measured frame in nanoseconds, as of the last pollGpuFrameTime. */
	public private(set) var gpuFrameNanoseconds:Float = 0;

	var gpuTimedFrames:Int64 = 0;

	/** Reads the newest GPU frame time while timing is enabled; true when a result arrived since the last poll. A result
		belongs to a frame a few frames back. */
	public function pollGpuFrameTime():Bool {
		ensureLive();
		var result = NativeKitCanvas.nkcanvas_renderer_get_gpu_frame_time(value);
		CanvasResult.check(result.status, "renderer.pollGpuFrameTime");
		if (result.out_timed_frames == gpuTimedFrames)
			return false;
		gpuTimedFrames = result.out_timed_frames;
		gpuFrameNanoseconds = result.out_nanoseconds.toFloat();
		return true;
	}

	/** Releases the renderer and its backend resources. Repeated disposal is safe. */
	public function dispose():Void {
		if (disposed)
			return;
		var status = NativeKitCanvas.nkcanvas_renderer_destroy(value);
		disposed = true;
		CanvasResult.check(status, "renderer.dispose");
	}

	/** Whether it was disposed. */
	public function isDisposed():Bool
		return disposed;

	@:allow(haxeon.ui.LayoutSession)
	private function nativeHandle():nkcanvas_renderer {
		ensureLive();
		return value;
	}

	function ensureLive():Void {
		if (disposed)
			throw Exception("Renderer has been disposed");
	}
}

/** Hit, miss, entry count, and retained byte counters for a bounded renderer cache or pool. */
class CacheStats {
	/** Lookups served from retained entries. */
	public final hits:Int64;

	/** Lookups that required preparation or allocation. */
	public final misses:Int64;

	/** Entries currently retained in the cache or pool. */
	public final entries:Int64;

	/** Estimated bytes currently retained by cached or pooled entries. */
	public final bytes:Int64;

	internal static function fromNative(value:nkcanvas_cache_stats):CacheStats
		return CacheStats(value.get_hits(), value.get_misses(), value.get_entries(), value.get_bytes());

	internal function new(hits:Int64, misses:Int64, entries:Int64, bytes:Int64) {
		this.hits = hits;
		this.misses = misses;
		this.entries = entries;
		this.bytes = bytes;
	}
}

/** Vector path tessellation and geometry-cache counters. */
class PathStats {
	/** Retained path geometry cache occupancy and hit/miss counters. */
	public final cache:CacheStats;

	/** Fill/stroke tessellations performed after cache misses. */
	public final preparations:Int64;

	/** Vertices produced by path tessellation. */
	public final verticesGenerated:Int64;

	/** Vector capacity bytes allocated for newly prepared path geometry. */
	public final geometryBytesAllocated:Int64;

	/** Cumulative nanoseconds spent tessellating paths. */
	public final tessellationNanoseconds:Int64;

	internal static function fromNative(value:nkcanvas_path_stats):PathStats
		return PathStats(CacheStats.fromNative(value.get_cache()), value.get_preparations(),
			value.get_vertices_generated(), value.get_geometry_bytes_allocated(), value.get_tessellation_ns());

	internal function new(cache:CacheStats, preparations:Int64, verticesGenerated:Int64,
			geometryBytesAllocated:Int64, tessellationNanoseconds:Int64) {
		this.cache = cache;
		this.preparations = preparations;
		this.verticesGenerated = verticesGenerated;
		this.geometryBytesAllocated = geometryBytesAllocated;
		this.tessellationNanoseconds = tessellationNanoseconds;
	}
}

/** Text layout and glyph-atlas counters. */
class TextStats {
	/** Live glyph atlas pages. */
	public final atlasPages:Int64;

	/** Live glyph atlas bytes mirrored by the renderer. */
	public final atlasBytes:Int64;

	/** Atlas page uploads issued by the renderer. */
	public final glyphUploads:Int64;

	/** Monotonic text raster-scale generation observed by the renderer. */
	public final atlasScaleGeneration:Int64;

	/** Retained text-layout cache hits. */
	public final layoutCacheHits:Int64;

	/** Retained text-layout cache misses. */
	public final layoutCacheMisses:Int64;

	/** Glyphs rasterized into the retained text atlas. */
	public final glyphsRasterized:Int64;

	/** Atlas page generations created or rebuilt on the GPU. */
	public final atlasRebuilds:Int64;

	/** Atlas dirty-subregion uploads issued instead of full page uploads. */
	public final atlasPartialUpdates:Int64;

	/** Bytes dirtied by glyph rasterization and submitted for atlas upload. */
	public final atlasDirtyUploadBytes:Int64;

	internal static function fromNative(value:nkcanvas_text_stats):TextStats
		return TextStats(value);

	internal function new(value:nkcanvas_text_stats) {
		atlasPages = value.get_atlas_pages();
		atlasBytes = value.get_atlas_bytes();
		glyphUploads = value.get_glyph_uploads();
		atlasScaleGeneration = value.get_atlas_scale_generation();
		layoutCacheHits = value.get_layout_cache_hits();
		layoutCacheMisses = value.get_layout_cache_misses();
		glyphsRasterized = value.get_glyphs_rasterized();
		atlasRebuilds = value.get_atlas_rebuilds();
		atlasPartialUpdates = value.get_atlas_partial_updates();
		atlasDirtyUploadBytes = value.get_atlas_dirty_upload_bytes();
	}
}

/** Display-list, compositor pass, and target/effect cache counters. */
class CompositorStats {
	/** Render-plan commands submitted through this renderer. */
	public final renderPlanCommands:Int64;

	/** Display-list render calls submitted through this renderer. */
	public final displayListCount:Int64;

	/** Cumulative display-list bytes processed by this renderer. */
	public final displayListBytes:Int64;

	/** Effect passes compiled by the compositor. */
	public final effectPasses:Int64;

	/** Mask passes compiled by the compositor. */
	public final maskPasses:Int64;

	/** Backdrop effect passes compiled by the compositor. */
	public final backdropPasses:Int64;

	/** Isolated layers compiled by the compositor. */
	public final isolatedLayers:Int64;

	/** Bounded layers compiled by the compositor. */
	public final boundedLayers:Int64;

	/** Transient render-target pool occupancy and hit/miss counters. */
	public final transientTargetPool:CacheStats;

	/** Persistent effect-result cache occupancy and hit/miss counters. */
	public final effectCache:CacheStats;

	/** Persistent rasterized-plane cache occupancy and hit/miss counters. */
	public final rasterCache:CacheStats;

	internal static function fromNative(value:nkcanvas_compositor_stats):CompositorStats
		return CompositorStats(value);

	internal function new(value:nkcanvas_compositor_stats) {
		renderPlanCommands = value.get_render_plan_commands();
		displayListCount = value.get_display_list_count();
		displayListBytes = value.get_display_list_bytes();
		effectPasses = value.get_effect_passes();
		maskPasses = value.get_mask_passes();
		backdropPasses = value.get_backdrop_passes();
		isolatedLayers = value.get_isolated_layers();
		boundedLayers = value.get_bounded_layers();
		transientTargetPool = CacheStats.fromNative(value.get_transient_target_pool());
		effectCache = CacheStats.fromNative(value.get_effect_cache());
		rasterCache = CacheStats.fromNative(value.get_raster_cache());
	}
}

/** Serialized render-thread submission and latency counters. */
class SchedulerStats {
	/** Sealed render plans accepted by the render scheduler. */
	public final submissions:Int64;

	/** Sealed render plans executed on the render thread. */
	public final executions:Int64;

	/** Render plans whose frame tickets were cancelled before presentation. */
	public final cancellations:Int64;

	/** Render plans that failed execution or could not be dispatched. */
	public final failures:Int64;

	/** Cumulative nanoseconds spent preparing sealed render plans. */
	public final buildNanoseconds:Int64;

	/** Cumulative nanoseconds sealed plans waited in the scheduler queue. */
	public final queueLatencyNanoseconds:Int64;

	/** Cumulative nanoseconds spent executing sealed plans on the render thread. */
	public final executionNanoseconds:Int64;

	/** Cumulative nanoseconds from frame acquisition until platform frame close. */
	public final acquireToPresentNanoseconds:Int64;

	internal static function fromNative(value:nkcanvas_scheduler_stats):SchedulerStats
		return SchedulerStats(value);

	internal function new(value:nkcanvas_scheduler_stats) {
		submissions = value.get_submissions();
		executions = value.get_executions();
		cancellations = value.get_cancellations();
		failures = value.get_failures();
		buildNanoseconds = value.get_build_ns();
		queueLatencyNanoseconds = value.get_queue_latency_ns();
		executionNanoseconds = value.get_execution_ns();
		acquireToPresentNanoseconds = value.get_acquire_to_present_ns();
	}
}

/** GPU frame, draw-call, live resource, and memory counters. */
class GpuStats {
	/** Completed GPU window and offscreen frames. */
	public final frames:Int64;

	/** GPU passes submitted by this renderer. */
	public final passes:Int64;

	/** GPU draw calls submitted by this renderer. */
	public final drawCalls:Int64;

	/** Live GPU buffer count. */
	public final buffersLive:Int64;

	/** Live GPU image count, excluding render-target images. */
	public final imagesLive:Int64;

	/** Live GPU sampler count. */
	public final samplersLive:Int64;

	/** Live GPU shader count. */
	public final shadersLive:Int64;

	/** Live GPU pipeline count. */
	public final pipelinesLive:Int64;

	/** Live offscreen render-target count. */
	public final renderTargetsLive:Int64;

	/** Estimated live GPU buffer bytes. */
	public final bufferBytes:Int64;

	/** Estimated live GPU image bytes, excluding render targets. */
	public final imageBytes:Int64;

	/** Estimated render-target color and depth storage bytes. */
	public final renderTargetBytes:Int64;

	/** Bytes uploaded into GPU resources. */
	public final uploadBytes:Int64;

	/** Successfully created GPU resources. */
	public final resourceCreations:Int64;

	/** GPU resource destruction requests completed. */
	public final resourceDestructions:Int64;

	/** Surface/device identity changes observed by the GPU adapter. */
	public final surfaceRecreations:Int64;

	/** Fatal device-loss transitions. */
	public final deviceLosses:Int64;

	/** Failed GPU resource allocations. */
	public final failedAllocations:Int64;

	/** Targets kept for surface producers, each released with its surface resource. */
	public final surfaceTargetsLive:Int64;

	/** Live GPU resources held by the renderer's bounded caches. */
	public final cacheResources:Int64;

	internal static function fromNative(value:nkcanvas_gpu_stats):GpuStats
		return GpuStats(value);

	internal function new(value:nkcanvas_gpu_stats) {
		frames = value.get_frames();
		passes = value.get_passes();
		drawCalls = value.get_draw_calls();
		buffersLive = value.get_buffers_live();
		imagesLive = value.get_images_live();
		samplersLive = value.get_samplers_live();
		shadersLive = value.get_shaders_live();
		pipelinesLive = value.get_pipelines_live();
		renderTargetsLive = value.get_render_targets_live();
		bufferBytes = value.get_buffer_bytes();
		imageBytes = value.get_image_bytes();
		renderTargetBytes = value.get_render_target_bytes();
		uploadBytes = value.get_upload_bytes();
		resourceCreations = value.get_resource_creations();
		resourceDestructions = value.get_resource_destructions();
		surfaceRecreations = value.get_surface_recreations();
		deviceLosses = value.get_device_losses();
		failedAllocations = value.get_failed_allocations();
		surfaceTargetsLive = value.get_surface_targets_live();
		cacheResources = value.get_cache_resources();
	}
}

/**
 * Immutable grouped renderer counters and live gauges (deltas between two reads give per-frame costs).
 */
class RendererStats {
	/** Vector path tessellation and geometry-cache counters. */
	public final paths:PathStats;

	/** Text layout and glyph-atlas counters. */
	public final text:TextStats;

	/** Display-list, compositor pass, and target/effect cache counters. */
	public final compositor:CompositorStats;

	/** Render-thread submission and latency counters. */
	public final scheduler:SchedulerStats;

	/** GPU frame, draw-call, live resource, and memory counters. */
	public final gpu:GpuStats;

	/** Shorthand for `paths.preparations`. */
	public var pathPreparations:Int64 {
		inline get return paths.preparations;
	}

	/** Shorthand for `paths.cache.hits`. */
	public var pathCacheHits:Int64 {
		inline get return paths.cache.hits;
	}

	/** Shorthand for `paths.cache.misses`. */
	public var pathCacheMisses:Int64 {
		inline get return paths.cache.misses;
	}

	/** Shorthand for `paths.verticesGenerated`. */
	public var pathVerticesGenerated:Int64 {
		inline get return paths.verticesGenerated;
	}

	/** Shorthand for `paths.geometryBytesAllocated`. */
	public var pathGeometryBytesAllocated:Int64 {
		inline get return paths.geometryBytesAllocated;
	}

	/** Shorthand for `paths.tessellationNanoseconds`. */
	public var pathTessellationNanoseconds:Int64 {
		inline get return paths.tessellationNanoseconds;
	}

	/** Shorthand for `paths.cache.bytes`. */
	public var pathGeometryBytesRetained:Int64 {
		inline get return paths.cache.bytes;
	}

	/** Shorthand for `compositor.rasterCache.hits`. */
	public var rasterCacheHits:Int64 {
		inline get return compositor.rasterCache.hits;
	}

	/** Shorthand for `compositor.rasterCache.misses`. */
	public var rasterCacheMisses:Int64 {
		inline get return compositor.rasterCache.misses;
	}

	/** Shorthand for `compositor.rasterCache.entries`. */
	public var rasterCacheEntries:Int64 {
		inline get return compositor.rasterCache.entries;
	}

	/** Shorthand for `compositor.rasterCache.bytes`. */
	public var rasterCacheBytes:Int64 {
		inline get return compositor.rasterCache.bytes;
	}

	/** Shorthand for `gpu.resourceCreations`. */
	public var resourceCreations:Int64 {
		inline get return gpu.resourceCreations;
	}

	/** Shorthand for `gpu.resourceDestructions`. */
	public var resourceDestructions:Int64 {
		inline get return gpu.resourceDestructions;
	}

	/** Shorthand for `gpu.cacheResources`. */
	public var cacheResources:Int64 {
		inline get return gpu.cacheResources;
	}

	/** Shorthand for `gpu.surfaceTargetsLive`. */
	public var surfaceTargetsLive:Int64 {
		inline get return gpu.surfaceTargetsLive;
	}

	/** Shorthand for `gpu.imageBytes`. */
	public var imageBytes:Int64 {
		inline get return gpu.imageBytes;
	}

	/** Shorthand for `gpu.renderTargetBytes`. */
	public var renderTargetBytes:Int64 {
		inline get return gpu.renderTargetBytes;
	}

	/** Shorthand for `gpu.frames`. */
	public var gpuFrames:Int64 {
		inline get return gpu.frames;
	}

	/** Shorthand for `gpu.drawCalls`. */
	public var drawCalls:Int64 {
		inline get return gpu.drawCalls;
	}

	/** Shorthand for `gpu.uploadBytes`. */
	public var uploadBytes:Int64 {
		inline get return gpu.uploadBytes;
	}

	/** Shorthand for `text.glyphsRasterized`. */
	public var glyphsRasterized:Int64 {
		inline get return text.glyphsRasterized;
	}

	/** Shorthand for `text.glyphUploads`. */
	public var glyphUploads:Int64 {
		inline get return text.glyphUploads;
	}

	/** Shorthand for `text.atlasRebuilds`. */
	public var atlasRebuilds:Int64 {
		inline get return text.atlasRebuilds;
	}

	/** Shorthand for `compositor.displayListBytes`. */
	public var displayListBytes:Int64 {
		inline get return compositor.displayListBytes;
	}

	/** Shorthand for `text.layoutCacheMisses`. */
	public var textLayoutMisses:Int64 {
		inline get return text.layoutCacheMisses;
	}

	internal static function fromNative(value:nkcanvas_renderer_stats):RendererStats
		return RendererStats(PathStats.fromNative(value.get_paths()),
			TextStats.fromNative(value.get_text()),
			CompositorStats.fromNative(value.get_compositor()),
			SchedulerStats.fromNative(value.get_scheduler()),
			GpuStats.fromNative(value.get_gpu()));

	internal function new(paths:PathStats, text:TextStats, compositor:CompositorStats,
			scheduler:SchedulerStats, gpu:GpuStats) {
		this.paths = paths;
		this.text = text;
		this.compositor = compositor;
		this.scheduler = scheduler;
		this.gpu = gpu;
	}
}
