package haxeon.ui.widgets.navigation;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;

import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Transform2D;
import haxeon.ui.animation.AnimationController;
import haxeon.ui.animation.AnimationScheduler;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.core.WidgetId;
import haxeon.ui.semantics.Semantics;

/**
 * Slide and drag state of one mounted sheet (ADR 0044). It slides in when the sheet mounts; a sheet dismissed and opened
 * again is a new mount, so it slides in again. The sheet's scope reruns when the progress or the drag changes.
 */
class SheetMotion implements Observable implements Disposable {
	/** How far the sheet has slid in, from 0 to 1. */
	public var progress(default, null):Float = 0.0;

	/** How far the handle is dragged down. */
	internal var dragY:Float = 0.0;

	@:unobservable internal var dragStartY:Float = 0.0;
	@:unobservable internal var dragging:Bool = false;
	@:unobservable final animation:AnimationController;

	internal function new(animations:AnimationScheduler) {
		animation = new AnimationController(animations, (value:Float) -> progress = value);
		slideIn();
	}

	/** Slides in from where it is, unless it is in or sliding already: also after a live patch cancelled the slide. */
	internal function slideIn():Void {
		if (progress < 1.0 && !animation.active) animation.play(progress, 1.0, NavUi.slideSeconds, Easing.EaseOut);
	}

	/** Stops a slide still running when the sheet unmounts. */
	public function dispose():Void
		animation.stop();
}

/**
 * Slides up from the bottom over a scrim; drag the handle down or tap the scrim (or press Escape) to dismiss. It is an
 * overlay like Dialog, so place it last among the siblings it covers; the caller removes it in `onDismiss`.
 */
class BottomSheet implements Stateful<SheetMotion> {
	/** The style type of its root, "bottom-sheet". */
	public static final WidgetType = new StyleType("bottom-sheet");

	/** The style type of its scrim, "bottom-sheet-scrim". */
	public static final ScrimType = new StyleType("bottom-sheet-scrim");

	/** The style type of its holder, "bottom-sheet-holder". */
	public static final HolderType = new StyleType("bottom-sheet-holder");

	/** The style type of its panel, "bottom-sheet-panel". */
	public static final PanelType = new StyleType("bottom-sheet-panel");

	/** The style type of its title, "bottom-sheet-title". */
	public static final TitleType = new StyleType("bottom-sheet-title");

	/** The style type of its handle area, "bottom-sheet-handle-area". */
	public static final HandleAreaType = new StyleType("bottom-sheet-handle-area");

	/** The style type of its handle, "bottom-sheet-handle". */
	public static final HandleType = new StyleType("bottom-sheet-handle");

	static inline var MaxHeightFraction:Float = 0.85;
	static inline var DismissDrag:Float = 80.0;

	/** Identifies the sheet among its siblings, so its state survives rebuilds: required, and never empty. */
	public final key:String;

	/** The title over its content. */
	public final title:String;

	/** What the sheet shows. */
	public final content:View;

	/** Called when the user dismisses the sheet; the caller removes it. */
	public final onDismiss:Void->Void;

	/** The sheet's box. */
	public final style:LayoutStyle;

	/** A sheet titled `title` showing `content`. Throws when `key` is empty or there is no content. */
	public function new(key:String, title:String, content:View, @:escaping onDismiss:Void->Void, ?style:LayoutStyle) {
		if (key == null || key.isEmpty()
			|| content == null) throw new Exception("Bottom sheets require a stable key and content");
		this.key = key;
		this.title = title == null ? "" : title;
		this.content = content;
		this.onDismiss = onDismiss;
		this.style = style ?? new LayoutStyle();
	}

	public function scopeKey():String return key;

	public function inputsEqual(previous:View):Bool {
		// The content view is rebuilt with its caller's state.
		return false;
	}

	public function createState(context:BuildContext):SheetMotion
		return new SheetMotion(context.animations);

	public function updateState(motion:SheetMotion):Void
		motion.slideIn();

	public function body(context:BuildContext, motion:SheetMotion):ViewRoot
		return buildSheet(context, context.rootId(WidgetType.name), motion);


	function dismiss():Void {
		if (onDismiss != null) onDismiss();
	}

	function buildSheet(context:BuildContext, id:WidgetId, motion:SheetMotion):RenderNode {
		var progress = motion.progress;
		var maxHeight = context.viewportHeight * MaxHeightFraction;

		var rootStyle = style;
		rootStyle.width = LayoutAxis.grow();
		rootStyle.height = LayoutAxis.grow();
		rootStyle.positioning = LayoutPositioning.Absolute;
		rootStyle.overlay = true;
		var root = NavUi.box(context, id, WidgetType, key, rootStyle);
		root.focusTrap = true;
		root.hitTestSelf = false;
		var semantics = new Semantics(AccessibilityRole.Dialog, title);
		semantics.states |= AccessibilityState.Modal;
		semantics.actions |= AccessibilityAction.Dismiss;
		root.semantics = semantics;
		root.on(UiEventKind.KeyDown, (event:UiEvent) -> {
			if (event.key == UiKey.Escape) {
				event.preventDefault();
				dismiss();
			}
		});

		var scrimStyle = new LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			positioning = LayoutPositioning.Absolute,
			background = Color.rgba(0.0, 0.0, 0.0, 0.4 * progress)
		};
		var scrim = NavUi.child(context, "scrim", ScrimType, scrimStyle);
		var scrimSemantics = new Semantics(AccessibilityRole.Button, "Dismiss");
		scrimSemantics.actions = AccessibilityAction.Activate;
		scrim.semantics = scrimSemantics;
		scrim.on(UiEventKind.Click, (event:UiEvent) -> {
			dismiss();
			event.stopPropagation();
		});
		root.add(scrim);

		var holderStyle = new LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			positioning = LayoutPositioning.Absolute,
			zIndex = 1,
			direction = LayoutDirection.TopToBottom,
			childDistribution = LayoutDistribution.End
		};
		var holder = NavUi.child(context, "holder", HolderType, holderStyle);
		holder.hitTestSelf = false;

		var panelStyle = new LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(0.0, maxHeight),
			direction = LayoutDirection.TopToBottom,
			background = NavUi.surface,
			radiusTopLeft = 16.0,
			radiusTopRight = 16.0,
			clipVertical = true,
			clipHorizontal = true,
			transform = Transform2D.translation(0.0, (1.0 - progress) * maxHeight + motion.dragY)
		};
		var panel = NavUi.child(context, "panel", PanelType, panelStyle);

		panel.add(buildHeader(context, motion));
		if (!title.isEmpty()) {
			var titleRow = new LayoutStyle {width = LayoutAxis.grow(), padding = new Insets(16.0, 0.0, 16.0, 10.0)};
			var row = NavUi.child(context, "title-row", TitleType, titleRow);
			var heading = NavUi.label(context, "title", title, 17.0, NavUi.text);
			heading.semantics = new Semantics(AccessibilityRole.Heading, title);
			row.add(heading);
			panel.add(row);
		}
		var body = context.withStyleParent(panel.computedStyle,
			() -> context.withScope(new Key("content"), () -> content.build(context)));
		panel.add(body);
		holder.add(panel);
		root.add(holder);
		return root;
	}

	/** The grab handle; dragging it down past a threshold dismisses the sheet. */
	function buildHeader(context:BuildContext, motion:SheetMotion):RenderNode {
		var headerStyle = new LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(24.0),
			direction = LayoutDirection.TopToBottom,
			childAlignX = LayoutAlignmentX.Center,
			childDistribution = LayoutDistribution.Center
		};
		var header = NavUi.child(context, "handle-area", HandleAreaType, headerStyle);
		// First in the sheet's focus trap, so opening a sheet focuses the handle, not a search field: a touch device would
		// otherwise raise its keyboard over the sheet. Tab still reaches the field.
		header.focusable = true;
		header.on(UiEventKind.PointerDown, (event:UiEvent) -> {
			motion.dragging = true;
			motion.dragStartY = event.y;
			event.capturePointer();
		});
		header.on(UiEventKind.PointerMove, (event:UiEvent) -> {
			if (!motion.dragging) return;
			motion.dragY = (event.y - motion.dragStartY).max(0.0);
		});
		var finish = (event:UiEvent) -> {
			if (!motion.dragging) return;
			motion.dragging = false;
			var far = motion.dragY >= DismissDrag;
			motion.dragY = 0.0;
			if (far) dismiss();
		};
		header.on(UiEventKind.PointerUp, finish);
		header.on(UiEventKind.PointerCancel, (event:UiEvent) -> {
			motion.dragging = false;
			motion.dragY = 0.0;
		});
		var barStyle = new LayoutStyle {
			width = LayoutAxis.fixed(36.0),
			height = LayoutAxis.fixed(4.0),
			background = NavUi.rgb(0xd0d3da),
			radiusTopLeft = 2.0,
			radiusTopRight = 2.0,
			radiusBottomLeft = 2.0,
			radiusBottomRight = 2.0
		};
		header.add(NavUi.child(context, "bar", HandleType, barStyle));
		return header;
	}
}
