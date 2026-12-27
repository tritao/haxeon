package haxeon.ui.widgets;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;

import haxeon.ui.Canvas;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Builder;
import haxeon.ui.core.Handler;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.View;
import haxeon.ui.semantics.Semantics;

/**
 * Custom Haxe-painted region with ordinary Haxe-routed input handlers.
 * Painters draw in local coordinates; native layout places the retained list.
 */
struct CanvasView implements View implements Equatable {
	static final SlotKey = Key("canvas-view");

	/** The style type of CanvasView's nodes, "canvas". */
	public static final Kind = StyleType("canvas");

	/** The ID style rules select it by, or null. */
	public final styleId:Null<String>;

	/** Its accessible name; without one, assistive technology skips it. */
	public final label:Null<String>;

	/** The canvas's box. */
	public final style:LayoutStyle;

	/** Whether it takes pointer events itself, over its own box. */
	public final hitTestSelf:Bool;
	/** Native raster reuse policy for this retained paint plane. */
	public final cachePolicy:CachePolicy;
	final painter:Builder<(Canvas, ResolvedLayoutItem) -> Void>;
	final handlers:Array<CanvasHandler> = [];

	/**
	 * A region painted by `painter`, called with a canvas and the region's laid-out box. Throws when `key` is empty or
	 * there is no painter.
	 */
	public function new(escaping painter:(Canvas, ResolvedLayoutItem) -> Void,
			?style:LayoutStyle,
			?label:String,
			hitTestSelf:Bool = true,
			cachePolicy:CachePolicy = CachePolicy.None, ?styleId:String) {
		this.styleId = styleId;
		if (painter == null) throw Exception("Canvas views require painter");
		this.label = label;
		this.hitTestSelf = hitTestSelf;
		this.cachePolicy = cachePolicy;
		this.painter = Builder(painter);
		this.style = defaultStyle().overriddenBy(style);
	}

	/** Creates a canvas view whose painter does not need resolved geometry. */
	public static function simple(key:String,
			escaping painter:(Canvas) -> Void,
			?style:LayoutStyle,
			?label:String,
			hitTestSelf:Bool = true,
			cachePolicy:CachePolicy = CachePolicy.None):CanvasView {
		if (painter == null) throw Exception("Simple canvas views require a painter");
		return CanvasView((canvas, _) -> painter(canvas), style, label, hitTestSelf, cachePolicy);
	}

	/**
	 * Adds `handler` for events of `kind` on the region, and returns the view, for chaining. Throws without a kind or
	 * handler.
	 */
	public function on(kind:UiEventKind, escaping handler:(UiEvent) -> Void):CanvasView {
		if (kind == null
			|| handler == null) {
			throw Exception("Canvas view handlers require an event kind and callback");
		}
		handlers.push(CanvasHandler(kind, Handler(handler)));
		return this;
	}

	public function build(context:BuildContext):ViewRoot {
		return context.withSlot(SlotKey, () -> {
			var nodeId = context.rootId("canvas");
			var node = context.styled(nodeId, LayoutVisualKind.Custom,
				StyleIdentity(Kind, styleId), style);
			node.hitTestSelf = hitTestSelf;
			node.cachePolicy = cachePolicy;
			if (label != null) node.semantics = Semantics(AccessibilityRole.Group, label);
			node.onPaint(painter.call);
			for (entry in handlers) {
				final handler = entry.handler;
				node.on(entry.kind, event -> handler.call(event));
			}
			return node;
		});
	}

	static function defaultStyle():LayoutStyle {
		var result = LayoutStyle {width = LayoutAxis.fixed(160.0), height = LayoutAxis.fixed(100.0)};
		return result;
	}
}

/** An event handler of a canvas view. */
private struct CanvasHandler implements Equatable {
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
