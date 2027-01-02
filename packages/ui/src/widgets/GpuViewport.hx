package haxeon.ui.widgets;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;

import haxeon.ui.Canvas;
import haxeon.ui.Color;
import haxeon.ui.GraphicsSurface;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Paint;
import haxeon.ui.Path;
import haxeon.ui.Point;
import haxeon.ui.Rect;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Builder;
import haxeon.ui.core.Handler;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Shared;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.UiEvent;
import haxeon.ui.semantics.Semantics;
import std.reactive.ReactiveRuntime;

/**
 * Shared editor viewport node for GPU-produced content.
 *
 * The GPU renderer remains application-owned; this node owns compositing,
 * camera navigation, retained invalidation, and pointer interaction. That
 * keeps simulation/CAD renderers independent from the UI tree.
 */
struct GpuViewport implements Stateful<GpuViewportState> implements Equatable {
	static final backgroundStops:Array<GradientStop> = [];

	/** The style type of GpuViewport's nodes, "gpu-viewport". */
	public static final Kind = StyleType("gpu-viewport");

	/** The ID style rules select it by, or null. */
	public final styleId:Null<String>;

	/** What the viewport shows: its size, revision and painting. */
	public final content:Shared<ViewportContent>;

	/** The pan and zoom, which a caller shares to read or move it; without one, the mounted viewport keeps its own. */
	public final camera:Null<Shared<ViewportCamera>>;

	/** The viewport's box. */
	public final style:LayoutStyle;

	/** What it paints behind the content. */
	public final appearance:ViewportAppearance;

	/**
	 * While set, the content is fitted to the laid-out size with this margin and stays fitted as the viewport resizes. The
	 * first pan or zoom continues from the fitted view on the camera and ends the fitting, until a different margin comes.
	 */
	public final fitMargin:Null<Float>;

	/** Paints over the content, in viewport coordinates, or null. */
	public final overlay:Null<Builder<(Canvas, ResolvedLayoutItem) -> Void>>;

	/** Native pointer button used to pan; defaults to the primary button. */
	public final panButton:Int;

	/** Whether the viewport takes input: panning, zooming and the added handlers. */
	public final enabled:Bool;

	/** Its accessible name; without one, assistive technology skips it. */
	public final label:Null<String>;

	final handlers:Array<ViewportHandler> = [];

	/** A viewport showing `content`. Throws when there is no content, or `fitMargin` is negative or not finite. */
	public function new(content:ViewportContent, ?camera:ViewportCamera, ?style:LayoutStyle,
			?label:String,
			panButton:Int = 0,
			enabled:Bool = true, ?styleId:String, ?appearance:ViewportAppearance, ?fitMargin:Float,
			escaping ?overlay:(Canvas, ResolvedLayoutItem) -> Void) {
		this.styleId = styleId;
		if (content == null) throw Exception("GPU viewports require content");
		if (fitMargin != null && (!finite(fitMargin) || fitMargin < 0.0))
			throw Exception("Viewport fit margin must be finite and non-negative");
		this.content = Shared(content);
		this.camera = camera == null ? null : Shared(camera);
		this.style = defaultStyle().overriddenBy(style);
		this.appearance = appearance ?? ViewportAppearance.standard();
		this.fitMargin = fitMargin;
		this.overlay = overlay == null ? null : Builder(overlay);
		this.label = label ?? "GPU viewport";
		this.panButton = panButton;
		this.enabled = enabled;
	}

	/** Adds `handler` for events of `kind` on the viewport, and returns the view, for chaining. */
	public function on(kind:UiEventKind, escaping handler:(UiEvent) -> Void):GpuViewport {
		if (kind == null
			|| handler == null) {
			throw Exception("GPU viewport handlers require an event kind and callback");
		}
		handlers.push(ViewportHandler(kind, Handler(handler)));
		return this;
	}

	public function kind():StyleType
		return Kind;

	public function createState(context:BuildContext):GpuViewportState {
		var given = camera;
		var own = ViewportCamera();
		var limits = given == null ? own : given.value;
		return GpuViewportState(own, ViewportCamera(1.0, 0.0, 0.0, limits.minZoom, limits.maxZoom));
	}

	public function updateState(state:GpuViewportState):Void
		state.adopt(fitMargin);

	public function body(context:BuildContext, state:GpuViewportState):ViewRoot {
		var nodeId = context.rootId("viewport");
		var identity = StyleIdentity(Kind, styleId);
		var computed = context.resolveStyled(nodeId, identity, style);
		var node = context.createResolvedNode(nodeId, LayoutVisualKind.Custom, computed.toNodeStyle());
		context.applyStyled(node, identity, computed);
		node.enabled = enabled;
		node.hitTestSelf = enabled;
		node.cachePolicy = CachePolicy.Raster;
		node.semantics = Semantics(AccessibilityRole.Group, label ?? "GPU viewport");
		node.onPaint((canvas, geometry) -> paint(state, canvas, geometry));
		node.on(UiEventKind.PointerDown, event -> {
			if (!enabled || event.button != panButton) return;
			state.draggingPointer = event.pointerId;
			state.lastPointerX = event.localX;
			state.lastPointerY = event.localY;
			event.capturePointer();
			event.stopPropagation();
		});
		node.on(UiEventKind.PointerMove, event -> {
			if (state.draggingPointer == null || event.pointerId != state.draggingPointer) return;
			takeCamera(state);
			cameraOf(state).panByScreen(event.localX - state.lastPointerX, event.localY - state.lastPointerY);
			state.lastPointerX = event.localX;
			state.lastPointerY = event.localY;
		});
		node.on(UiEventKind.PointerUp, event -> finishPointer(state, event));
		node.on(UiEventKind.PointerCancel, event -> finishPointer(state, event));
		node.on(UiEventKind.Scroll, event -> {
			if (!enabled || event.deltaY == 0.0) return;
			takeCamera(state);
			cameraOf(state).zoomAt((1.1).pow(-event.deltaY / 100.0), event.localX, event.localY);
			event.stopPropagation();
		});
		for (entry in handlers) {
			final handler = entry.handler;
			node.on(entry.kind, event -> handler.call(event));
		}
		return node;
	}

	/** The camera the user navigates: the caller's, or the mount's own. */
	function cameraOf(state:GpuViewportState):ViewportCamera {
		var given = camera;
		return given == null ? state.ownCamera : given.value;
	}

	/** Hands navigation to the camera, starting from the fitted view the user is looking at. */
	function takeCamera(state:GpuViewportState):Void {
		var margin = state.fitting;
		if (margin == null) return;
		var shown = content.value;
		if (state.paintedWidth > 0.0 && state.paintedHeight > 0.0)
			cameraOf(state).fit(shown.width(), shown.height(), state.paintedWidth, state.paintedHeight, margin);
		state.fitting = null;
	}

	function view(state:GpuViewportState):ViewportCamera
		return state.fitting == null ? cameraOf(state) : state.fitted;

	static function finishPointer(state:GpuViewportState, event:UiEvent):Void {
		if (state.draggingPointer == null || event.pointerId != state.draggingPointer) return;
		state.draggingPointer = null;
		event.releasePointer();
	}

	function paint(state:GpuViewportState, canvas:Canvas, geometry:ResolvedLayoutItem):Void {
		state.paintedWidth = geometry.width;
		state.paintedHeight = geometry.height;
		var shownContent = content.value;
		var margin = state.fitting;
		// The fitted view follows the size it paints at: written untracked, as painting tracks what it reads.
		if (margin != null && geometry.width > 0.0 && geometry.height > 0.0 && shownContent.width() > 0.0
			&& shownContent.height() > 0.0) {
			var fitMargin:Float = margin;
			ReactiveRuntime.withoutTracking(() -> state.fitted.fit(shownContent.width(), shownContent.height(),
				geometry.width, geometry.height, fitMargin));
		}
		var shown = view(state);
		shownContent.revision();
		backgroundStops.truncate(0);
		backgroundStops.push(GradientStop(0.0, appearance.backgroundTop));
		backgroundStops.push(GradientStop(1.0, appearance.backgroundBottom));
		defer backgroundStops.truncate(0);
		canvas.fillLinearGradientRect(Rect(0.0, 0.0, geometry.width, geometry.height),
			0.0,
			0.0,
			0.0,
			geometry.height,
			backgroundStops);
		canvas.withState(viewCanvas -> {
			viewCanvas.translate(-shown.panX * shown.zoom, -shown.panY * shown.zoom);
			viewCanvas.scale(shown.zoom, shown.zoom);
			if (appearance.gridEnabled) paintGrid(shown, viewCanvas, geometry);
			shownContent.paint(viewCanvas, Rect(0.0, 0.0, shownContent.width(), shownContent.height()));
		});
		var painter = overlay;
		painter?.call(canvas, geometry);
	}

	function paintGrid(shown:ViewportCamera, canvas:Canvas, geometry:ResolvedLayoutItem):Void {
		var gridSize = appearance.gridSize;
		var topLeft = shown.viewportToWorld(0.0, 0.0);
		var bottomRight = shown.viewportToWorld(geometry.width, geometry.height);
		var startX = (topLeft.x / gridSize).floor().toInt() * gridSize;
		var startY = (topLeft.y / gridSize).floor().toInt() * gridSize;
		var endX = (bottomRight.x / gridSize).ceil().toInt() * gridSize;
		var endY = (bottomRight.y / gridSize).ceil().toInt() * gridSize;
		var path = PathScratch.begin();
		var count = 0;
		var x = startX;
		while (x <= endX && count < 512) {
			path.moveTo(x, startY).lineTo(x, endY);
			x += gridSize;
			count++;
		}
		var y = startY;
		count = 0;
		while (y <= endY && count < 512) {
			path.moveTo(startX, y).lineTo(endX, y);
			y += gridSize;
			count++;
		}
		if (x != startX || y != startY) {
			canvas.strokeTransient(PathScratch.finish(),
				appearance.gridColor,
				1.0 / shown.zoom,
				LineCap.Butt,
				LineJoin.Miter);
		} else {
			path.clear();
		}
	}

	/** Fills the space its parent leaves, beside other views in a row or column or alone. */
	static function defaultStyle():LayoutStyle {
		var result = LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()};
		return result;
	}

	static inline function finite(value:Float):Bool return value == value && value - value == 0.0;
}

/**
 * A mounted viewport's state: its own camera when the caller shares none, the fitted view while it fits, the size it
 * last painted at and the pointer that pans it.
 */
class GpuViewportState implements Observable {
	@:unobservable internal final ownCamera:ViewportCamera;
	@:unobservable internal final fitted:ViewportCamera;

	/** The margin the content is fitted with, until the user takes the camera; painting reads it. */
	internal var fitting:Null<Float> = null;

	/** The caller's last margin, which only a different one replaces. */
	@:unobservable var given:Null<Float> = null;

	@:unobservable internal var draggingPointer:Null<Int> = null;
	@:unobservable internal var lastPointerX = 0.0;
	@:unobservable internal var lastPointerY = 0.0;
	@:unobservable internal var paintedWidth = 0.0;
	@:unobservable internal var paintedHeight = 0.0;

	internal function new(ownCamera:ViewportCamera, fitted:ViewportCamera) {
		this.ownCamera = ownCamera;
		this.fitted = fitted;
	}

	/** Takes the caller's fit margin where it differs from the last one it gave. */
	internal function adopt(margin:Null<Float>):Void {
		if (margin == given) return;
		given = margin;
		fitting = margin;
	}
}

/** What a viewport paints behind its content: a vertical background gradient, and a grid over it. */
struct ViewportAppearance implements Equatable {
	/** The background gradient's top color. */
	public final backgroundTop:Color;

	/** The background gradient's bottom color. */
	public final backgroundBottom:Color;

	/** The color of the grid's lines. */
	public final gridColor:Color;

	/** The spacing of the grid's lines, in content units. */
	public final gridSize:Float;

	/** Whether the grid is drawn. */
	public final gridEnabled:Bool;

	/** A gradient from `backgroundTop` to `backgroundBottom` under a grid. Throws when `gridSize` is not positive and finite. */
	public function new(backgroundTop:Color, backgroundBottom:Color, gridColor:Color, gridSize:Float = 1.0,
			gridEnabled:Bool = true) {
		if (!(gridSize > 0.0)
			|| gridSize - gridSize != 0.0) {
			throw Exception("Viewport grid size must be positive and finite");
		}
		this.backgroundTop = backgroundTop;
		this.backgroundBottom = backgroundBottom;
		this.gridColor = gridColor;
		this.gridSize = gridSize;
		this.gridEnabled = gridEnabled;
	}

	/** A flat `background` under a grid. */
	public static function flat(background:Color, gridColor:Color, gridSize:Float = 1.0,
			gridEnabled:Bool = true):ViewportAppearance
		return ViewportAppearance(background, background, gridColor, gridSize, gridEnabled);

	/** A light gradient under a dark grid, what a viewport has unless it is given another. */
	public static function standard():ViewportAppearance
		return ViewportAppearance(Color.rgba(0.894, 0.910, 0.922, 1.0), Color.rgba(0.847, 0.867, 0.882, 1.0),
			Color.rgba(0.18, 0.21, 0.26, 0.7));
}

/** An event handler of a viewport. */
private struct ViewportHandler implements Equatable {
	/** The events it handles. */
	public final kind:UiEventKind;

	/** What handles them. */
	public final handler:Handler<(UiEvent) -> Void>;

	/** `handler` for events of `kind`. */
	public function new(kind:UiEventKind, handler:Handler<(UiEvent) -> Void>) {
		this.kind = kind;
		this.handler = handler;
	}
}

/**
 * Renderable content contract a GPU viewport shows. The viewport keeps what it painted until a reactive
 * value its painting read changes, `revision` among them: content that changes is `Observable`.
 */
interface ViewportContent extends Reference {
	/** The content width, in logical pixels. */
	function width():Float;

	/** The content height, in logical pixels. */
	function height():Float;

	/** Changes whenever the content does; the viewport reads it as it paints. */
	function revision():Int;

	/** Draws the content scaled into `destination` on `canvas`. */
	function paint(canvas:Canvas, destination:Rect):Void;
}

/** Camera state shared by GPU viewport widgets and application overlays. */
class ViewportCamera implements Observable {
	/** The smallest zoom allowed. */
	public final minZoom:Float;

	/** The largest zoom allowed. */
	public final maxZoom:Float;

	/** How many viewport pixels one world unit spans. */
	public private(set) var zoom:Float;

	/** The world x at the viewport's left edge. */
	public private(set) var panX:Float;

	/** The world y at the viewport's top edge. */
	public private(set) var panY:Float;

	/** Counts the camera's changes, so a viewport redraws only when it moved. */
	public private(set) var revision:Int;

	/**
	 * A camera at `zoom`, clamped into `minZoom`...`maxZoom`, panned to (`panX`, `panY`). Throws when a value is not
	 * finite or the zoom range is empty.
	 */
	public function new(zoom:Float = 1.0, panX:Float = 0.0, panY:Float = 0.0,
			minZoom:Float = 0.01, maxZoom:Float = 100.0) {
		if (!finite(zoom) || !finite(panX) || !finite(panY) || !finite(minZoom) || !finite(maxZoom) || minZoom <= 0.0
			|| maxZoom < minZoom) {
			throw Exception("Viewport camera values must be finite and ordered");
		}
		this.minZoom = minZoom;
		this.maxZoom = maxZoom;
		this.zoom = zoom.clamp(minZoom, maxZoom);
		this.panX = panX;
		this.panY = panY;
		revision = 1;
	}

	/** Sets the zoom, clamped into range. Returns whether it changed. Throws when `value` is not finite. */
	public function setZoom(value:Float):Bool {
		if (!finite(value))
			throw Exception("Viewport zoom must be finite");
		var next = value.clamp(minZoom, maxZoom);
		if (next == zoom)
			return false;
		zoom = next;
		revision++;
		return true;
	}

	/** Sets the pan. Returns whether it changed. */
	public function setPan(x:Float, y:Float):Bool {
		if (!finite(x) || !finite(y))
			throw Exception("Viewport pan must be finite");
		if (x == panX && y == panY)
			return false;
		panX = x;
		panY = y;
		revision++;
		return true;
	}

	/** Moves the world under the pointer by a screen-space delta. */
	public function panByScreen(deltaX:Float, deltaY:Float):Bool
		return setPan(panX - deltaX / zoom, panY - deltaY / zoom);

	/** Keeps the world point under the given viewport point fixed while zooming. */
	public function zoomAt(factor:Float, viewportX:Float, viewportY:Float):Bool {
		if (!finite(factor) || factor <= 0.0 || !finite(viewportX) || !finite(viewportY))
			throw Exception("Viewport zoom gesture values must be finite and positive");
		var worldX = panX + viewportX / zoom;
		var worldY = panY + viewportY / zoom;
		var nextZoom = (zoom * factor).clamp(minZoom, maxZoom);
		if (nextZoom == zoom)
			return false;
		zoom = nextZoom;
		panX = worldX - viewportX / zoom;
		panY = worldY - viewportY / zoom;
		revision++;
		return true;
	}

	/** Fits a content rectangle into a viewport, preserving its center. */
	public function fit(contentWidth:Float, contentHeight:Float, viewportWidth:Float,
			viewportHeight:Float, margin:Float = 16.0):Bool {
		if (!finite(contentWidth) || !finite(contentHeight) || !finite(viewportWidth) || !finite(viewportHeight)
			|| contentWidth <= 0.0 || contentHeight <= 0.0 || viewportWidth <= 0.0 || viewportHeight <= 0.0
			|| margin < 0.0) {
			throw Exception("Viewport fit dimensions must be finite and positive");
		}
		var availableWidth = (viewportWidth - margin * 2.0).max(1.0);
		var availableHeight = (viewportHeight - margin * 2.0).max(1.0);
		var nextZoom = ((availableWidth / contentWidth).min(availableHeight / contentHeight)).clamp(minZoom, maxZoom);
		var worldWidth = viewportWidth / nextZoom;
		var worldHeight = viewportHeight / nextZoom;
		var nextPanX = (contentWidth - worldWidth) * 0.5;
		var nextPanY = (contentHeight - worldHeight) * 0.5;
		if (nextZoom == zoom && nextPanX == panX && nextPanY == panY)
			return false;
		zoom = nextZoom;
		panX = nextPanX;
		panY = nextPanY;
		revision++;
		return true;
	}

	/** Where the world point (`x`, `y`) appears in the viewport. */
	public function worldToViewport(x:Float, y:Float):Point
		return Point((x - panX) * zoom, (y - panY) * zoom);

	/** The world point under the viewport point (`x`, `y`). */
	public function viewportToWorld(x:Float, y:Float):Point
		return Point(panX + x / zoom, panY + y / zoom);

	static inline function finite(value:Float):Bool
		return value == value && value - value == 0.0;
}

/** Adapts a retained NativeKit GPU image/surface to a viewport content plane. */
class GraphicsSurfaceViewportContent implements ViewportContent implements Observable {
	/** The GPU surface shown. */
	public final surface:GraphicsSurface;

	/** The content width, in logical pixels. */
	public final contentWidth:Float;

	/** The content height, in logical pixels. */
	public final contentHeight:Float;

	/** Counts the changes `invalidate` reports. */
	public private(set) var contentRevision:Int;

	/** Viewport content showing `surface` at `width` by `height` logical pixels. */
	public function new(surface:GraphicsSurface, width:Float, height:Float) {
		if (surface == null || surface.isDisposed() || width <= 0.0 || height <= 0.0 || !finite(width)
			|| !finite(height)) {
			throw Exception("Graphics viewport content requires a live surface and positive dimensions");
		}
		this.surface = surface;
		contentWidth = width;
		contentHeight = height;
		contentRevision = 1;
	}

	/** The content width, in logical pixels. */
	public function width():Float
		return contentWidth;

	/** The content height, in logical pixels. */
	public function height():Float
		return contentHeight;

	/** Changes whenever the surface's pixels do. */
	public function revision():Int
		return contentRevision;

	/** Marks the surface pixels as changed without replacing the GPU resource. */
	public function invalidate():Void
		contentRevision++;

	/** Draws the surface scaled into `destination`. */
	public function paint(canvas:Canvas, destination:Rect):Void {
		if (canvas == null || destination == null)
			throw Exception("Graphics viewport painting requires a canvas and destination");
		canvas.drawSurface(surface, destination);
	}

	static inline function finite(value:Float):Bool
		return value == value && value - value == 0.0;
}
