package haxeon.ui;

import haxeon.platform.Surface;
import haxeon.platform.SurfaceFrame;
import haxeon.platform.SurfaceFrameStep;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitTypes;
import nativekit.ffi.NativeKitUI;

/** Typed renderer facade for retained UI display lists. */
class Renderer implements Disposable {
	var value:nkui_renderer;
	var disposed:Bool;

	private function new(value:nkui_renderer) {
		this.value = value;
		disposed = false;
	}

	/** A new renderer, with its own GPU resources. */
	public static function create():Renderer {
		var made = NativeKitUI.nkui_renderer_create();
		UiResult.check(made.status, "renderer.create");
		return new Renderer(made.out_renderer);
	}

	/** Prepares the native backend and returns its borrowed GPU renderer. */
	public function prepare(surface:Surface):Int {
		ensureLive();
		UiResult.check(NativeKitUI.nkui_renderer_prepare(value, surface.nativeHandle()),
			"renderer.prepare");
		var borrowed = NativeKitUI.nkui_renderer_get_gpu_renderer(value);
		UiResult.check(borrowed.status, "renderer.gpuRenderer");
		return borrowed.out_gpu_renderer_id;
	}

	/** Draws `list` into `surface`, at the surface's own size. */
	public function render(list:DisplayList, surface:Surface):Void {
		ensureLive();
		UiResult.check(NativeKitUI.nkui_renderer_render(value, list.nativeHandle(), surface.nativeHandle()),
			"renderer.render");
	}

	/** Draws `list` into `surface` with the sizes `frame` gives. */
	public function renderFrame(list:DisplayList, surface:Surface, frame:FrameInfo):Void {
		ensureLive();
		UiResult.check(NativeKitUI.nkui_renderer_render_frame(value, list.nativeHandle(), surface.nativeHandle(),
			frame.nativeValue()), "renderer.renderFrame");
	}

	/** Seals the display list for ordered rendering into the acquired frame. */
	public function frameStep(list:DisplayList, frame:SurfaceFrame, info:FrameInfo,
			loadExisting:Bool = true):SurfaceFrameStep {
		ensureLive();
		var made = NativeKitUI.nkui_frame_step_display_list(value, list.nativeHandle(), frame.nativeHandle(),
			info.nativeValue(), loadExisting);
		UiResult.check(made.status, "renderer.frameStep");
		return new SurfaceFrameStep(made.out_step);
	}

	/** Registers a native-owned shader implementation for a custom effect. */
	public function registerCustomEffect(registration:CustomEffectRegistration):Void {
		ensureLive();
		if (registration == null)
			throw "Custom effect registration is required";
		UiResult.check(NativeKitUI.nkui_renderer_register_custom_effect(value,
			registration.nativeValue()), "renderer.registerCustomEffect");
	}

	/** Counts of its caches' work, for profiling. */
	public function stats():RendererStats {
		ensureLive();
		var result = NativeKitUI.nkui_renderer_get_stats(value);
		UiResult.check(result.status, "renderer.stats");
		var stats = result.out_stats;
		return new RendererStats(stats.get_path_preparations(), stats.get_path_cache_hits(),
			stats.get_path_cache_misses(),
			stats.get_path_vertices_generated(), stats.get_path_geometry_bytes_allocated(),
			stats.get_path_tessellation_nanoseconds(),
			stats.get_path_geometry_bytes_retained(), stats.get_raster_cache_hits(), stats.get_raster_cache_misses(),
			stats.get_raster_cache_entries(), stats.get_raster_cache_bytes(), stats.get_resource_creations(),
			stats.get_resource_destructions(), stats.get_cache_resources(), stats.get_surface_targets_live(),
			stats.get_image_bytes(), stats.get_render_target_bytes());
	}

	/** What its frames cost, cumulative since it was created: frames, draw calls, uploads, glyph work and plan reuse.
		Cheap to read (one native call); for profiling and the control plane's counters. */
	public function workCounters():RendererWorkCounters {
		ensureLive();
		var result = NativeKitUI.nkui_renderer_get_stats(value);
		UiResult.check(result.status, "renderer.workCounters");
		var s = result.out_stats;
		inline function f(v:haxe.Int64):Float return haxe.Int64.toFloat(v);
		return new RendererWorkCounters(f(s.get_gpu_frames()), f(s.get_gpu_passes()), f(s.get_gpu_draw_calls()),
			f(s.get_upload_bytes()), f(s.get_glyphs_rasterized()), f(s.get_glyph_uploads()), f(s.get_atlas_rebuilds()),
			f(s.get_atlas_partial_updates()), f(s.get_atlas_dirty_upload_bytes()), f(s.get_render_plan_compiles()),
			f(s.get_render_plan_reuses()), f(s.get_display_list_bytes()), f(s.get_text_layout_cache_misses()),
			f(s.get_path_preparations()), f(s.get_render_submissions()));
	}

	/** How often layout-session frames compiled a render plan or reused the last one, and why each compile was needed.
		Cumulative; the reasons add up to `compiles`. */
	internal function planReuse():RenderPlanReuse {
		ensureLive();
		var result = NativeKitUI.nkui_renderer_get_stats(value);
		UiResult.check(result.status, "renderer.planReuse");
		var stats = result.out_stats;
		return new RenderPlanReuse(haxe.Int64.toFloat(stats.get_render_plan_compiles()),
			haxe.Int64.toFloat(stats.get_render_plan_reuses()),
			haxe.Int64.toFloat(stats.get_render_plan_miss_epoch()),
			haxe.Int64.toFloat(stats.get_render_plan_miss_frame()),
			haxe.Int64.toFloat(stats.get_render_plan_miss_lists()),
			haxe.Int64.toFloat(stats.get_render_plan_miss_dependencies()),
			haxe.Int64.toFloat(stats.get_render_plan_miss_atlas()),
			haxe.Int64.toFloat(stats.get_render_plan_miss_unsettled()));
	}

	var gpuFrameTiming = false;

	/** Measures the GPU time of the renderer's frames while enabled. Off by default; cheap to call each frame. */
	public function setGpuFrameTiming(enabled:Bool):Void {
		if (enabled == gpuFrameTiming)
			return;
		ensureLive();
		UiResult.check(NativeKitUI.nkui_renderer_set_gpu_frame_timing(value, enabled ? 1 : 0),
			"renderer.setGpuFrameTiming");
		gpuFrameTiming = enabled;
	}

	/** GPU time of the newest measured frame in nanoseconds, as of the last pollGpuFrameTime. */
	public var gpuFrameNanoseconds(default, null):Float = 0;

	var gpuTimedFrames:haxe.Int64 = 0;

	/** Reads the newest GPU frame time while timing is enabled; true when a result arrived since the last poll. A result
		belongs to a frame a few frames back. */
	public function pollGpuFrameTime():Bool {
		ensureLive();
		var result = NativeKitUI.nkui_renderer_get_gpu_frame_time(value);
		UiResult.check(result.status, "renderer.pollGpuFrameTime");
		if (result.out_timed_frames == gpuTimedFrames)
			return false;
		gpuTimedFrames = result.out_timed_frames;
		gpuFrameNanoseconds = haxe.Int64.toFloat(result.out_nanoseconds);
		return true;
	}

	/** Releases the renderer and its backend resources. Repeated disposal is safe. */
	public function dispose():Void {
		if (disposed)
			return;
		var status = NativeKitUI.nkui_renderer_destroy(value);
		disposed = true;
		UiResult.check(status, "renderer.dispose");
	}

	/** Whether it was disposed. */
	public function isDisposed():Bool
		return disposed;

	@:allow(haxeon.ui.LayoutSession)
	private function nativeHandle():nkui_renderer {
		ensureLive();
		return value;
	}

	function ensureLive():Void {
		if (disposed)
			throw "Renderer has been disposed";
	}
}

/** Cumulative render plan compile and reuse counts, with the reason for each compile. */
internal class RenderPlanReuse {
	public final compiles:Float;
	public final reuses:Float;
	/** The session's layout changed. */
	public final missEpoch:Float;
	/** The frame size, scale, target or load mode changed. */
	public final missFrame:Float;
	/** A custom paint list, composite or cache policy changed. */
	public final missLists:Float;
	/** A text layout or render target the plan read changed. */
	public final missDependencies:Float;
	/** The session text engine's atlas, layout or fonts changed. */
	public final missAtlas:Float;
	/** The first plan, or one not yet confirmed by a second identical build. */
	public final missUnsettled:Float;

	public function new(compiles:Float, reuses:Float, missEpoch:Float, missFrame:Float, missLists:Float,
			missDependencies:Float, missAtlas:Float,
			missUnsettled:Float) {
		this.compiles = compiles;
		this.reuses = reuses;
		this.missEpoch = missEpoch;
		this.missFrame = missFrame;
		this.missLists = missLists;
		this.missDependencies = missDependencies;
		this.missAtlas = missAtlas;
		this.missUnsettled = missUnsettled;
	}
}

/** Immutable renderer counters: path preparation, the raster cache, and the GPU resources it holds. */
class RendererStats {
	/** How many paths were prepared for drawing. */
	public final pathPreparations:haxe.Int64;

	/** How many the path cache answered. */
	public final pathCacheHits:haxe.Int64;

	/** How many it did not. */
	public final pathCacheMisses:haxe.Int64;

	/** How many vertices tessellation produced. */
	public final pathVerticesGenerated:haxe.Int64;

	/** How many bytes tessellated geometry allocated. */
	public final pathGeometryBytesAllocated:haxe.Int64;

	/** The time tessellation took. */
	public final pathTessellationNanoseconds:haxe.Int64;

	/** How many bytes of geometry the cache keeps. */
	public final pathGeometryBytesRetained:haxe.Int64;

	/** How many drawings the raster cache answered. */
	public final rasterCacheHits:haxe.Int64;

	/** How many it did not. */
	public final rasterCacheMisses:haxe.Int64;

	/** How many rasters it keeps. */
	public final rasterCacheEntries:haxe.Int64;

	/** How many bytes they take. */
	public final rasterCacheBytes:haxe.Int64;

	/** How many GPU resources it has created. */
	public final resourceCreations:haxe.Int64;

	/** How many it has destroyed: live resources are the creations less these. */
	public final resourceDestructions:haxe.Int64;

	/**
	 * How many of the live resources its bounded caches hold (cached and pooled targets, depth images, glyph atlas pages,
	 * uploaded images); each keeps itself within its limits, so live resources beyond these are what a leak would grow.
	 */
	public final cacheResources:haxe.Int64;

	/** How many targets it keeps for surface producers, each released with its surface resource. */
	public final surfaceTargetsLive:haxe.Int64;

	/** The estimated bytes of its live GPU images, render targets apart. */
	public final imageBytes:haxe.Int64;

	/** The estimated bytes of its render targets' color and depth storage. */
	public final renderTargetBytes:haxe.Int64;

	internal function new(pathPreparations:haxe.Int64, pathCacheHits:haxe.Int64, pathCacheMisses:haxe.Int64,
			pathVerticesGenerated:haxe.Int64,
			pathGeometryBytesAllocated:haxe.Int64, pathTessellationNanoseconds:haxe.Int64,
			pathGeometryBytesRetained:haxe.Int64,
			rasterCacheHits:haxe.Int64, rasterCacheMisses:haxe.Int64, rasterCacheEntries:haxe.Int64,
			rasterCacheBytes:haxe.Int64, resourceCreations:haxe.Int64, resourceDestructions:haxe.Int64,
			cacheResources:haxe.Int64, surfaceTargetsLive:haxe.Int64, imageBytes:haxe.Int64,
			renderTargetBytes:haxe.Int64) {
		this.pathPreparations = pathPreparations;
		this.pathCacheHits = pathCacheHits;
		this.pathCacheMisses = pathCacheMisses;
		this.pathVerticesGenerated = pathVerticesGenerated;
		this.pathGeometryBytesAllocated = pathGeometryBytesAllocated;
		this.pathTessellationNanoseconds = pathTessellationNanoseconds;
		this.pathGeometryBytesRetained = pathGeometryBytesRetained;
		this.rasterCacheHits = rasterCacheHits;
		this.rasterCacheMisses = rasterCacheMisses;
		this.rasterCacheEntries = rasterCacheEntries;
		this.rasterCacheBytes = rasterCacheBytes;
		this.resourceCreations = resourceCreations;
		this.resourceDestructions = resourceDestructions;
		this.cacheResources = cacheResources;
		this.surfaceTargetsLive = surfaceTargetsLive;
		this.imageBytes = imageBytes;
		this.renderTargetBytes = renderTargetBytes;
	}
}

/** Cumulative counts of a renderer's frame work (Renderer.workCounters); deltas between two reads give per-frame costs. */
class RendererWorkCounters {
	/** Completed GPU window and offscreen frames. */
	public final gpuFrames:Float;
	/** GPU passes. */
	public final passes:Float;
	/** GPU draw calls. */
	public final drawCalls:Float;
	/** Bytes uploaded into GPU resources (vertices, uniforms, images, atlas pages). */
	public final uploadBytes:Float;
	/** Glyphs rasterized into the text atlas. */
	public final glyphsRasterized:Float;
	/** Glyph uploads into atlas pages. */
	public final glyphUploads:Float;
	/** Whole atlas rebuilds. */
	public final atlasRebuilds:Float;
	/** Partial atlas updates. */
	public final atlasPartialUpdates:Float;
	/** Bytes of dirty atlas regions uploaded. */
	public final atlasDirtyUploadBytes:Float;
	/** Render plans compiled. */
	public final planCompiles:Float;
	/** Render plans reused. */
	public final planReuses:Float;
	/** Display-list bytes processed. */
	public final displayListBytes:Float;
	/** Text layout cache misses. */
	public final textLayoutMisses:Float;
	/** Paths prepared (tessellated) after cache misses. */
	public final pathPreparations:Float;
	/** Render submissions. */
	public final submissions:Float;

	@:allow(haxeon.ui.Renderer)
	function new(gpuFrames:Float, passes:Float, drawCalls:Float, uploadBytes:Float, glyphsRasterized:Float,
			glyphUploads:Float,
			atlasRebuilds:Float, atlasPartialUpdates:Float, atlasDirtyUploadBytes:Float, planCompiles:Float,
			planReuses:Float,
			displayListBytes:Float, textLayoutMisses:Float, pathPreparations:Float, submissions:Float) {
		this.gpuFrames = gpuFrames;
		this.passes = passes;
		this.drawCalls = drawCalls;
		this.uploadBytes = uploadBytes;
		this.glyphsRasterized = glyphsRasterized;
		this.glyphUploads = glyphUploads;
		this.atlasRebuilds = atlasRebuilds;
		this.atlasPartialUpdates = atlasPartialUpdates;
		this.atlasDirtyUploadBytes = atlasDirtyUploadBytes;
		this.planCompiles = planCompiles;
		this.planReuses = planReuses;
		this.displayListBytes = displayListBytes;
		this.textLayoutMisses = textLayoutMisses;
		this.pathPreparations = pathPreparations;
		this.submissions = submissions;
	}
}
