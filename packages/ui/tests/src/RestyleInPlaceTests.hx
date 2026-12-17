import haxeon.platform.Runtime;
import haxeon.ui.Canvas;
import haxeon.ui.Color;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutNode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Rect;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.TextStyle;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.WidgetId;
import haxeon.ui.icons.IconName;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Checkbox;
import haxeon.ui.widgets.controls.IconButton;
import haxeon.ui.widgets.controls.ProgressBar;
import haxeon.ui.widgets.controls.Radio;
import haxeon.ui.widgets.controls.RadioGroup;
import haxeon.ui.widgets.controls.Slider;
import haxeon.ui.widgets.controls.Toggle;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.TextField;
import std.reactive.Signal;

/** A control the way a container uses one: built, then given a listener, a style change and an overlay child by its caller. */
/** Builds a view with a caller's additions: a listener, a placement and an overlay child, passed as a RootModifier. */
/** Text whose equality can lie: a dishonest probe calls every description equal, so its body keeps a stale label. */
private class LabelProbe implements Component {
	final label:String;
	final honest:Bool;
	public function new(label:String, honest:Bool) {
		this.label = label;
		this.honest = honest;
	}
	public function scopeKey():String return "labelled";
	public function inputsEqual(previous:View):Bool {
		return (previous is LabelProbe) && (!honest || (cast previous:LabelProbe).label == label);
	}
	public function body(context:BuildContext):ViewRoot return new haxeon.ui.widgets.text.Text(label)
		.build(context);
}

private class DecoratedControl implements View {
	public var presses = 0;
	public var builtNode(default, null):Null<ViewRoot> = null;
	public final key:String;
	final make:BuildContext->View;
	final decorate:Null<(BuildContext, RootModifier) -> Void>;

	public function new(key:String, @:escaping make:BuildContext->View,
			?decorate:(BuildContext, RootModifier) -> Void) {
		this.key = key;
		this.make = make;
		this.decorate = decorate;
	}

	/** A decorated plain node, which its builder makes in each pass. */
	public static function ofNodes(key:String, @:escaping make:BuildContext->RenderNode):DecoratedControl
		return new DecoratedControl(key, _ -> new NodeView(make));

	public function build(context:BuildContext):ViewRoot {
		var modifier = new RootModifier();
		modifier.on(UiEventKind.PointerDown, _ -> presses++);
		modifier.zIndex = 3;
		// As a dock host does with a tab header: an overlay child added by the caller.
		var overlayStyle = new LayoutStyle {width = LayoutAxis.fixed(5.5), height = LayoutAxis.fixed(7.5)};
		modifier.add(new RenderNode(context.id("caller-overlay"), haxeon.ui.LayoutNode.LayoutVisualKind.Box,
			overlayStyle));
		if (decorate != null) decorate(context, modifier);
		var node = context.build(make(context), modifier);
		builtNode = node;
		return node;
	}
}

private class TestRange implements haxeon.ui.semantics.Semantics.SemanticsRangeSource {
	public var value:Float = 0.0;

	public function new() {}

	public function semanticsRangeValue():Float return value;

	public function semanticsRangeMaximum():Float return 100.0;
}

private class NodeView implements View {
	final make:BuildContext->RenderNode;

	public function new(@:escaping make:BuildContext->RenderNode) this.make = make;

	public function build(context:BuildContext):ViewRoot return make(context);
}

/** Registers listeners during routing to exercise hover preflight and the dispatcher snapshot. */
@:access(haxeon.ui.core.RenderNode) private class HoverRoutingProbe implements View {
	public final events:Array<String> = [];
	public var alternate:Bool = false;
	public function new() {}
	public function build(context:BuildContext):ViewRoot {
		var rootStyle = new LayoutStyle {width = LayoutAxis.fixed(160), height = LayoutAxis.fixed(80)};
		var childStyle = new LayoutStyle {width = LayoutAxis.fixed(80), height = LayoutAxis.fixed(40)};
		var root = new RenderNode(context.id("hover-root"), LayoutVisualKind.Box, rootStyle);
		var child = new RenderNode(context.id("hover-child"),
			alternate ? LayoutVisualKind.Custom : LayoutVisualKind.Box,
			childStyle);
		root.add(child);
		root.on(UiEventKind.HoverEnter, event -> {
			if (!event.target.equals(root.id)) return;
			events.push("root");
			child.on(UiEventKind.HoverEnter, childEvent -> {
				if (!childEvent.target.equals(child.id)) return;
				events.push("child");
				child.on(UiEventKind.HoverEnter, _ -> events.push("added"), UiEventPhase.Target);
			}, UiEventPhase.Target);
		}, UiEventPhase.Target);
		root.onTargetBubble(UiEventKind.HoverEnter, _ -> events.push("direct"));
		root.on(UiEventKind.HoverEnter, event -> {
			if (event.target.equals(child.id)) events.push("capture");
		}, UiEventPhase.Capture);
		root.on(UiEventKind.HoverEnter, event -> {
			if (event.target.equals(child.id)) events.push("bubble");
		});
		root.on(UiEventKind.HoverLeave, event -> {
			if (event.target.equals(child.id)) events.push("leave");
		});
		return root;
	}
}

private class InspectionDecoration extends haxeon.ui.style.Decoration {
	public static var copies:Int = 0;
	public static var fail:Bool = false;
	public function new() super();
	override public function copy():haxeon.ui.style.Decoration {
		copies++;
		if (fail) throw new Exception("inspection copy failed");
		return this;
	}
}

private class WindowItems implements haxeon.ui.widgets.collections.ListView.ListViewModel {
	public function new() {}
	public function count():Int return 40;
	public function keyAt(index:Int):String return "row-" + index;
	public function estimatedExtent():Float return 20;
	public function extentIsUniform():Bool return true;
	public function extentAt(index:Int):Float return 20;
	public function totalExtent():Null<Float> return 800;
	public function buildItem(index:Int):View return new Text("row-" + index);
}

private class ListInputs implements Observable {
	public var height:Int;
	public var fractional:Bool = false;
	public function new(height:Int) this.height = height;
}

private class EnabledInput implements Observable {
	public var enabled:Bool = true;
	public function new() {}
}

private class TextInput implements Observable {
	public var title:String;
	public function new(title:String) this.title = title;
}

/** Records the controls' actual drawing, including caller paint, without depending on native resource IDs. */
private class PaintTrace extends Canvas {
	public final rectangles:Array<Rect> = [];
	public final colors:Array<Color> = [];
	public function new() super();
	public override function fillRect(rect:Rect, color:Color):Void {
		rectangles.push(rect);
		colors.push(color);
	}
	public function same(other:PaintTrace):Bool {
		if (rectangles.length != other.rectangles.length) return false;
		for (index in 0...rectangles.length) if (!haxeon.Equality.equals(rectangles[index],
			other.rectangles[index]) || !haxeon.Equality.equals(colors[index],
			other.colors[index])) return false;
		return true;
	}
}

private class MotionRig {
	/** Counts submissions, so the reference's root key changes and its body runs again every frame. */
	var submissions = 0;

	public final ui:UiContext;
	/** The progress this rig shows, in a signal so the bar reading it runs again; the slider keeps its own value. */
	public final progressValue = new std.reactive.Signal(0.0);
	public final decorated:Array<DecoratedControl>;
	public var panelBuilds = 0;
	final frame = new LayoutFrame(240.0, 140.0);
	final view:View;
	final patched:Bool;

	public function new(fonts:FontCollection, patched:Bool) {
		this.patched = patched;
		ui = new UiContext(null, fonts);
		ui.buildContext.updateInPlace = patched;
		ui.buildContext.environment.reducedMotion = false;
		decorated = [
			new DecoratedControl("slider-host",
				_ -> new Slider("live-slider", "Live slider", 0.0, 0.0, 1.0, 0.05),
				decorate),
			new DecoratedControl("progress-host",
				_ -> new ProgressBar("live-progress", progressValue.value, animationDuration: 0.3), decorate)
		];
		view = panel();
	}

	/** The panel as a new description: the reference rig submits a new one each time, so its body always runs again. */
	function panel():View {
		return new TrackedScope("motion-panel", () -> {
			panelBuilds++;
			return new Column("motion-column",
				[
					new KeyedView("slider-host", decorated[0]),
					new KeyedView("progress-host", decorated[1])
				]);
		});
	}

	static function decorate(_:BuildContext, modifier:RootModifier):Void {
		modifier.width = LayoutAxis.fixed(180.0);
	}

	public function submit():RenderNode {
		frame.deltaSeconds = 0.1;
		return ui.submit(new KeyedRoot(patched ? "motion" : "motion:" + submissions++, () -> patched ? view : panel()),
			frame);
	}
}

/** One UI with a retained panel of controls: buttons, or the other controls that restyle themselves. */
private class Rig {
	/** Counts submissions, so the reference's root key changes and its body runs again every frame. */
	var submissions = 0;

	public final ui:UiContext;
	public final frame:LayoutFrame;
	public final decorated:Array<DecoratedControl>;
	public var panelBuilds = 0;
	public var clicks = 0;
	public final checked:Signal<Bool> = new Signal(false);
	public final toggled:Signal<Bool> = new Signal(false);
	public var chosen = "";
	/** Makes the panel; the reference rig calls it for every frame, so the panel never compares equal and always runs. */
	final panel:Void->View;
	final view:View;
	final restyleInPlace:Bool;

	/**
   * `scrolling` puts the buttons in a scroll view that overflows, with motion on, so the scrollbar fades frame by frame.
   * `controls` fills the panel with icon buttons, checkboxes, switches and radio options instead of buttons.
   */
	public function new(fonts:FontCollection, restyleInPlace:Bool, scrolling:Bool = false,
			controls:Bool = false) {
		ui = new UiContext(null, fonts);
		ui.buildContext.environment.reducedMotion = !scrolling;
		ui.buildContext.updateInPlace = restyleInPlace;
		frame = new LayoutFrame(240.0, controls ? 460.0 : 200.0);
		var rig = this;
		decorated = controls ? [
			new DecoratedControl("decorated-icon",
				_ -> new IconButton("decorated-icon", IconName.Search, "Decorated icon", () -> rig.clicks++)),
			new DecoratedControl("decorated-check",
				_ -> new Checkbox("decorated-check", "Decorated check", false, _ -> rig.clicks++)),
			new DecoratedControl("decorated-radio",
				_ -> new Radio("decorated-radio", "Decorated radio", "d", false, _ -> rig.clicks++))
		] : [new DecoratedControl("decorated", _ -> new Button("Decorated", null, null, "decorated"))];
		this.restyleInPlace = restyleInPlace;
		panel = () -> new TrackedScope("panel", () -> {
			rig.panelBuilds++;
			var items:Array<KeyedView> = controls ? [
				new KeyedView("icon", new IconButton("icon", IconName.Close, "Close", () -> rig.clicks++)),
				new KeyedView("check",
					new Checkbox("check", "Check", rig.checked.value, value -> rig.checked.value = value)),
				new KeyedView("toggle",
					new Toggle("toggle", "Toggle", rig.toggled.value, value -> rig.toggled.value = value)),
				new KeyedView("radio", new Radio("radio", "Radio", "r", false, _ -> rig.clicks++)),
				new KeyedView("group",
					new RadioGroup("group",
					[
						new RadioOption("alpha", "Alpha", "a"),
						new RadioOption("beta", "Beta", "b")
					],
					"a",
					value -> rig.chosen = value)),
				new KeyedView("disabled",
					new Radio("disabled", "Disabled", "x", false, _ -> rig.clicks++, null, false)),
			] : [
				new KeyedView("one", new Button("One", null, () -> rig.clicks++, "one")),
				new KeyedView("two", new Button("Two", null, () -> rig.clicks++, "two")),
			];
			for (control in rig.decorated) items.push(new KeyedView(control.key, control));
			if (!controls) {
				items.push(new KeyedView("three", new Button("Three", null, () -> rig.clicks++, "three")));
				items.push(new KeyedView("four", new Button("Four", null, () -> rig.clicks++, "four")));
			}
			var column = new Column("column", items);
			if (!scrolling) return column;
			var style = new LayoutStyle {width = LayoutAxis.fixed(200.0), height = LayoutAxis.fixed(90.0)};
			return new ScrollView("scroll", column, style, ScrollAxis.Vertical);
		});
		view = panel();
	}

	public function submit():RenderNode {
		frame.deltaSeconds = 0.1;
		// The reference never reuses its panel, so everything in it, the scrollbar too, is built from scratch on every frame.
		return ui.submit(new KeyedRoot(restyleInPlace ? "panel" : "panel:" + submissions++,
			() -> restyleInPlace ? view : panel()), frame);
	}
}

/** A component whose label a caller edits in place between frames, announcing it, while its level makes it run again. */
private class EditedGauge implements Component {
	final key:String;
	public final level = new Signal(1);
	public var offset = 0.0;
	public function new(key:String) this.key = key;
	public function scopeKey():String return key;
	public function inputsEqual(previous:View):Bool return previous == this;
	public function body(context:BuildContext):ViewRoot {
		var shown = level.value;
		var style = new LayoutStyle {width = LayoutAxis.fixed(100.0), height = LayoutAxis.fixed(30.0), zIndex = shown};
		var node = context.createNode(context.rootId("gauge"), LayoutVisualKind.Box, style);
		var label = context.createNode(context.rootId("label"), LayoutVisualKind.Text);
		label.layout.text = "level " + shown;
		var labelStyle = label.layout.style;
		labelStyle.transform = haxeon.ui.Transform2D.identity().translated(0, -offset);
		label.layout.style = labelStyle;
		node.add(label);
		return node;
	}
	/** The label in `root`'s tree. */
	public function label(root:RenderNode):RenderNode {
		var found:Null<RenderNode> = null;
		root.walk(node -> if (found == null && node.layout.text != null
			&& node.layout.text.indexOf("level ") == 0) found = node);
		if (found == null) throw new Exception("Missing composite child");
		return found;
	}
}

/** A text field given a listener by its caller. */
private class FieldDecoration implements View {
	final field:TextField;
	final onPress:Void->Void;

	public function new(field:TextField, @:escaping onPress:Void->Void) {
		this.field = field;
		this.onPress = onPress;
	}

	public function build(context:BuildContext):ViewRoot {
		var modifier = new RootModifier();
		modifier.on(UiEventKind.PointerDown, _ -> onPress());
		return context.build(field, modifier);
	}
}

private class TabsRig {
	/** Counts submissions, so the reference's root key changes and its body runs again every frame. */
	var submissions = 0;

	public final ui:UiContext;
	public final tabs:haxeon.ui.widgets.controls.Tabs;
	public final decorated:DecoratedControl;
	public var panelBuilds = 0;
	public var changes = 0;
	public var closes = 0;
	final view:View;
	final patched:Bool;
	final frame = new LayoutFrame(320, 240);
	public function new(fonts:FontCollection, patched:Bool) {
		this.patched = patched;
		ui = new UiContext(null, fonts);
		ui.buildContext.updateInPlace = patched;
		ui.buildContext.environment.reducedMotion = true;
		var first = new haxeon.ui.widgets.controls.Tabs.TabItem("first",
			"First",
			new TrackedScope("first-page", () -> new Text("First page")), onClose: () -> closes++);
		var second = new haxeon.ui.widgets.controls.Tabs.TabItem("second",
			"Second",
			new TrackedScope("second-page", () -> new Text("Second page")), onClose: () -> closes++);
		var disabled = new haxeon.ui.widgets.controls.Tabs.TabItem("disabled", "Disabled", new Text("Disabled page"),
			false);
		var style = new LayoutStyle {width = LayoutAxis.fixed(280), height = LayoutAxis.fixed(200)};
		tabs = new haxeon.ui.widgets.controls.Tabs("local-tabs", [first, disabled, second], "first", _ -> changes++,
			style);
		decorated = new DecoratedControl("tabs-host", _ -> tabs);
		view = panel();
	}
	/** The panel as a new description: the reference rig submits a new one each time, so its body always runs again. */
	function panel():View {
		return new TrackedScope("tabs-panel", () -> {
			panelBuilds++;
			return decorated;
		});
	}
	public function submit():RenderNode return ui.submit(new KeyedRoot(patched ? "tabs" : "tabs:" + submissions++,
		() -> patched ? view : panel()), frame);
}

/** The popup's caller: it owns the chosen and active option, which a host inside its panel reads. */
private class PopupRig implements View {
	/** Counts submissions, so the reference's root key changes and its body runs again every frame. */
	var submissions = 0;

	public final ui:UiContext;
	public final link = new haxeon.ui.widgets.controls.SelectionPopup.SelectionPopupLink();
	public var caller:Null<RenderNode>;
	public var panelBuilds = 0;
	public var hostBuilds = 0;
	public var chosen(get, never):Int;
	public var active(get, never):Int;
	public var selections = 0;
	public var closes = 0;
	public var presses = 0;
	public var backgroundWheels = 0;
	final chosenSignal = new Signal(0);
	final activeSignal = new Signal(0);
	final options:Array<haxeon.ui.widgets.controls.Select.SelectOption<Dynamic>>;
	final view:View;
	final hostBody:Void->View;
	final patched:Bool;
	final frame = new LayoutFrame(240, 240);
	var submitted:Null<RenderNode>;
	public function new(fonts:FontCollection, patched:Bool) {
		this.patched = patched;
		ui = new UiContext(null, fonts);
		ui.buildContext.updateInPlace = patched;
		ui.buildContext.environment.reducedMotion = true;
		options = [for (index in 0...24) new haxeon.ui.widgets.controls.Select.SelectOption<Dynamic>("option-" + index,
			"Option " + index,
			index,
			index != 3)];
		hostBody = () -> new PopupHost(this);
		view = panel();
	}
	function get_chosen():Int return chosenSignal.value;
	function get_active():Int return activeSignal.value;
	/** The panel as a new description: the reference rig submits a new one each time, so its body always runs again. */
	function panel():View {
		return new TrackedScope("popup-panel", () -> {
			panelBuilds++;
			return this;
		});
	}
	public function build(context:BuildContext):ViewRoot {
		var style = new LayoutStyle {width = LayoutAxis.fixed(150), height = LayoutAxis.fixed(36),
			clipToParent = false};
		// The panel scope reserves its root identity for the node this returns.
		var root = context.createNode(context.rootId("popup-anchor"), LayoutVisualKind.Box, style);
		anchor = root.id;
		root.on(UiEventKind.Scroll, _ -> backgroundWheels++);
		root.onPointerDownOutside(event -> if (event.button == 0) closes++);
		// The reference rig describes its host afresh too, so that it never keeps a body.
		root.add(context.build(new TrackedScope("popup-host", patched ? hostBody : () -> hostBody())));
		return root;
	}
	/** The popup's description from the current state, with what this caller adds to its root. */
	public function describe(context:BuildContext):ViewRoot {
		hostBuilds++;
		var popup = new haxeon.ui.widgets.controls.SelectionPopup(options, [for (index in 0...24) index],
			chosenSignal.value, activeSignal.value, anchorId(), link, index -> {
				chosenSignal.value = index;
				activeSignal.value = index;
				selections++;
			}, () -> closes++, index -> activeSignal.value = index);
		var overlay = new LayoutStyle {
			width = LayoutAxis.fixed(3),
			height = LayoutAxis.fixed(3),
			positioning = haxeon.ui.LayoutStyle.LayoutPositioning.Absolute
		};
		var added = new RenderNode(context.id("popup-caller"), LayoutVisualKind.Box, overlay);
		caller = added;
		var modifier = new RootModifier();
		modifier.zIndex = 11;
		modifier.on(UiEventKind.PointerDown, _ -> presses++);
		modifier.add(added);
		return context.build(popup, modifier);
	}
	/** The node the popup opens against: the rig's root, built before the popup. */
	var anchor:Null<haxeon.ui.core.WidgetId> = null;

	function anchorId():haxeon.ui.core.WidgetId {
		var id = anchor;
		if (id == null) throw new Exception("The popup's anchor is not built");
		return id;
	}

	/** The popup's current root. */
	public function menu():RenderNode {
		var root = submitted;
		if (root == null) throw new Exception("Popup is not built");
		var found:Null<RenderNode> = null;
		root.walk(node -> if (found == null && node.styleType == "selection-popup") found = node);
		if (found == null) throw new Exception("Popup is not built");
		return found;
	}
	/** The popup's option row at `position`. */
	public function option(position:Int):RenderNode {
		var root = submitted;
		var node = root == null ? null : root.find(link.optionIds[position]);
		if (node == null) throw new Exception("Missing popup option " + position);
		return node;
	}
	public function submit():RenderNode {
		var root = ui.submit(new KeyedRoot(patched ? "popup" : "popup:" + submissions++,
			() -> patched ? view : panel()), frame);
		submitted = root;
		return root;
	}
}

/** Builds the popup inside its own scope, so state changes rerun this host and the popup but not the panel. */
private class PopupHost implements View {
	final rig:PopupRig;
	public function new(rig:PopupRig) this.rig = rig;
	public function build(context:BuildContext):ViewRoot {
		var style = new LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow(), clipToParent = false};
		var root = context.createNode(context.rootId("popup-host"), LayoutVisualKind.Box, style);
		root.add(rig.describe(context));
		return root;
	}
}

@:access(haxeon.ui.core.UiContext) @:access(haxeon.ui.core.UiInspector) class RestyleInPlaceTests {
	static function inlineAxisSnapshots():Void {
		var width = haxeon.ui.style.StyleProperty.Width;
		var height = haxeon.ui.style.StyleProperty.Height;
		var builder = new haxeon.ui.style.StyleBuilder();
		builder.setAxis(width, LayoutAxis.fixed(7), null);
		builder.setAxis(height, LayoutAxis.grow(), null);
		var built = builder.build();
		builder.setAxis(width, LayoutAxis.fixed(9), null);
		var rebuilt = builder.build();
		check(built.getAxis(width).value == 7 && rebuilt.getAxis(width).value == 9,
			"A builder changed a style it had built");
		var constructed = built;
		var edit = built.edit();
		edit.setAxis(height, LayoutAxis.fixed(11), null);
		check(constructed.getAxis(height).sizing == haxeon.ui.LayoutAxis.LayoutSizing.Grow
			&& edit.build().getAxis(height).value == 11,
			"An edit changed the style it started from");
		var copy = constructed.edit().build();
		check(!haxeon.ui.style.ComputedStyle.StyleDiff.compare(constructed, copy).changed,
			"Copied inline axes compare differently");
		var dynamicBuilder = new haxeon.ui.style.StyleBuilder();
		dynamicBuilder.setAxis(width, LayoutAxis.fixed(7), null);
		dynamicBuilder.setAxis(height, LayoutAxis.grow(), null);
		var dynamicStyle = dynamicBuilder.build();
		check(!haxeon.ui.style.ComputedStyle.StyleDiff.compare(constructed, dynamicStyle).changed,
			"Inline and dynamically stored axes compare differently");
		var copyEdit = copy.edit();
		copyEdit.setAxis(width, LayoutAxis.fixed(3), null);
		copy = copyEdit.build();
		check(copy.getAxis(width).value == 3 && constructed.getAxis(width).value == 7
			&& haxeon.ui.style.ComputedStyle.StyleDiff.compare(constructed,
			copy).changed,
			"Dynamic axis replacement lost value or isolation");
		var entries = constructed.entries();
		check(entries.length == 2, "Inline axis inspection omitted a property");
		var description = entries[0].describe();
		var constructedEdit = constructed.edit();
		constructedEdit.setAxis(width, LayoutAxis.fixed(13), null);
		constructed = constructedEdit.build();
		var inspected:LayoutAxis = cast entries[0].value;
		var reflected:Null<LayoutAxis> = cast Reflect.field(entries[0], "value");
		check(inspected.value == 7 && constructed.getAxis(width).value == 13 && entries[0].describe() == description,
			"Changing an inline axis mutated an existing inspection snapshot");
		check(Reflect.hasField(entries[0],
			"value") && Reflect.fields(entries[0]).indexOf("value") >= 0 && reflected != null && reflected.value == 7,
			"Reflection lost the inspected axis value");
		var node = new RenderNode(new WidgetId(723), LayoutVisualKind.Box);
		constructedEdit.setDecorations(haxeon.ui.style.Decoration.DecorationChain.of([new InspectionDecoration()]),
			null);
		constructed = constructedEdit.build();
		node.computedStyle = constructed;
		InspectionDecoration.copies = 0;
		var snapshots = haxeon.ui.core.UiInspector.snapshot(node, null);
		var snapshotCopies = InspectionDecoration.copies;
		check(snapshots.length == 1 && snapshots[0].styleEntries.length == 3 && snapshotCopies == 1,
			"A public inspection snapshot lost style entries");
		InspectionDecoration.copies = 0;
		check(haxeon.ui.core.UiInspector.dump(node, null) == haxeon.ui.core.UiInspector.formatDump(snapshots,
			haxeon.ui.style.StyleState.empty()),
			"A tree dump changed when unused inspection data was skipped");
		check(InspectionDecoration.copies == snapshotCopies, "A tree dump skipped an inspection copy hook");
		InspectionDecoration.fail = true;
		var snapshotFailed = false, dumpFailed = false;
		try haxeon.ui.core.UiInspector.snapshot(node, null) catch (_:Exception) snapshotFailed = true;
		try haxeon.ui.core.UiInspector.dump(node, null) catch (_:Exception) dumpFailed = true;
		InspectionDecoration.fail = false;
		check(snapshotFailed && dumpFailed, "A tree dump swallowed an inspection copy failure");
		var undisturbedBuilder = new haxeon.ui.style.StyleBuilder();
		undisturbedBuilder.setAxis(width, LayoutAxis.fixed(23), null);
		var undisturbed = undisturbedBuilder.build();
		node.computedStyle = undisturbed;
		haxeon.ui.core.UiInspector.dump(node, null);
		var detailed = haxeon.ui.core.UiInspector.snapshot(node, null);
		var detailedAxis:LayoutAxis = cast detailed[0].styleEntries[0].value;
		check(detailedAxis.value == 23, "Detailed inspection lost its axis value");
	}
	static function inlineLocalSnapshots():Void {
		var padding = haxeon.ui.style.StyleProperty.Padding, background = haxeon.ui.style.StyleProperty.Background;
		var transform = haxeon.ui.style.StyleProperty.Transform;
		var local = new LayoutStyle {
			padding = new haxeon.ui.Insets(1, 2, 3, 4),
			background = Color.rgba(0.1, 0.2, 0.3, 1),
			transform = haxeon.ui.Transform2D.translation(5, 6)
		};
		var resolver = new haxeon.ui.style.StyleResolver();
		var target = new haxeon.ui.style.StyleTarget(TestStyles.LocalSnapshotType);
		var computed = resolver.resolve(target, null, null, null, local), fork = computed.edit().build();
		resolver.clearCache();
		// The same target resolved again with other local values, through the cache the first resolution filled.
		var other = new LayoutStyle {
			padding = new haxeon.ui.Insets(8, 8, 8, 8),
			background = Color.rgba(0.8, 0.8, 0.8, 1),
			transform = haxeon.ui.Transform2D.translation(9, 9)
		};
		var recomputed = resolver.resolve(target, null, null, null, other).toNodeStyle();
		var materialized = computed.toNodeStyle(), forked = fork.toNodeStyle();
		check(materialized.padding.left == 1 && materialized.background.red == 0.1 && materialized.transform.tx == 5
			&& forked.padding.left == 1 && forked.background.red == 0.1 && forked.transform.tx == 5,
			"A local snapshot changed when its target resolved again with other values");
		check(recomputed.padding.left == 8 && recomputed.background.red == 0.8 && recomputed.transform.tx == 9,
			"Resolving the target again kept the earlier local values");
		var clone = computed.edit().build();
		check(!haxeon.ui.style.ComputedStyle.StyleDiff.compare(computed, clone).changed,
			"Copying lazy local values changed their style");
		var typedBuilder = new haxeon.ui.style.StyleBuilder();
		typedBuilder.setInsets(padding, materialized.padding, null);
		typedBuilder.setColor(background, materialized.background, null);
		typedBuilder.setMatrix(transform, materialized.transform, null);
		var oldFork = typedBuilder.build();
		typedBuilder.setInsets(padding, new haxeon.ui.Insets(11, 12, 13, 14), null);
		var typedStyle = typedBuilder.build();
		var after = typedStyle.toNodeStyle(), oldAfter = oldFork.toNodeStyle();
		check(after.padding.left == 11 && after.background.red == 0.1 && after.transform.tx == 5
			&& oldAfter.padding.left == 1 && oldAfter.background.red == 0.1 && oldAfter.transform.tx == 5,
			"Replacing a typed value lost untouched values");
		var zero = 0.0, minusZero = zero * -1.0;

		var positive = new LayoutStyle(), negative = new LayoutStyle();
		positive.padding = new haxeon.ui.Insets(0.0, 1.0, 0.0, 0.0);
		negative.padding = new haxeon.ui.Insets(minusZero, 1.0, 0.0, 0.0);
		positive.background = Color.rgba(0.0, 0.2, 0.3, 1.0);
		negative.background = Color.rgba(minusZero, 0.2, 0.3, 1.0);
		positive.transform = haxeon.ui.Transform2D.translation(0.0, 5.0);
		negative.transform = haxeon.ui.Transform2D.translation(minusZero, 5.0);
		var signs = new haxeon.ui.style.StyleResolver();
		signs.resolve(new haxeon.ui.style.StyleTarget(TestStyles.SignType, "positive"), null, null, null, positive);
		var signed = signs.resolve(new haxeon.ui.style.StyleTarget(TestStyles.SignType,
			"negative"), null, null, null, negative).toNodeStyle();
		check(1.0 / signed.padding.left == Float.NEGATIVE_INFINITY
			&& 1.0 / signed.background.red == Float.NEGATIVE_INFINITY
			&& 1.0 / signed.transform.tx == Float.NEGATIVE_INFINITY,
			"A cached local snapshot changed a signed zero");
	}
	/** A transition in a sheet keeps every settled style cached; only a style mid-animation is resolved live. */
	public static function checkStyleCacheTransitions():Void {
		var background = haxeon.ui.style.StyleProperty.Background;
		var sheet = new haxeon.ui.style.StyleSheet("TransitionCache");
		sheet.rule(haxeon.ui.style.StyleSheet.StyleSelector.widget(Button.WidgetType),
			[haxeon.ui.style.StyleValue.background(Color.rgba(0.0, 0.0, 0.0, 1.0))]);
		sheet.rule(haxeon.ui.style.StyleSheet.StyleSelector.widget(Button.WidgetType)
			.state(haxeon.ui.style.StyleState.Hovered),
			[haxeon.ui.style.StyleValue.background(Color.rgba(1.0, 1.0, 1.0, 1.0))]);
		sheet.rule(haxeon.ui.style.StyleSheet.StyleSelector.widget(TestStyles.LabelType),
			[haxeon.ui.style.StyleValue.background(Color.rgba(0.5, 0.5, 0.5, 1.0))]);
		// Kept in the one sheet: another sheet would start the cache over, hiding what the last check is about.
		sheet.rule(haxeon.ui.style.StyleSheet.StyleSelector.widget(TestStyles.LabelType)
			.className(TestStyles.SharedClass),
			[haxeon.ui.style.StyleValue.background(Color.rgba(0.25, 0.25, 0.25, 1.0))]);
		sheet.transition(background, 0.1, haxeon.ui.animation.AnimationController.Easing.Linear);
		var scheduler = new haxeon.ui.animation.AnimationScheduler();
		var resolver = new haxeon.ui.style.StyleResolver(scheduler);
		var label = new haxeon.ui.style.StyleTarget(TestStyles.LabelType, "cache-label");
		var box = new haxeon.ui.style.StyleTarget(TestStyles.BoxType, "cache-box");
		var button = new haxeon.ui.style.StyleTarget(Button.WidgetType, "cache-button");
		var hovered = new haxeon.ui.style.StyleTarget(Button.WidgetType, "cache-button", null, null,
			haxeon.ui.style.StyleState.Hovered);
		resolver.resolve(label, null, sheet);
		resolver.resolve(box, null, sheet);
		resolver.resolve(button, null, sheet);
		var labelAgain = resolver.resolve(label, null, sheet);
		resolver.resolve(box, null, sheet);
		check(resolver.cacheMisses == 3 && resolver.cacheHits == 2 && labelAgain.getColor(background).red == 0.5,
			"A sheet with a transition disabled the cache for settled styles");
		var start = resolver.resolve(hovered, null, sheet);
		check(start.getColor(background).red == 0.0 && scheduler.activeCount == 1 && resolver.cacheMisses == 4,
			"A changed transitioned value did not start its animation");
		var labelDuring = resolver.resolve(label, null, sheet);
		check(resolver.cacheHits == 3 && labelDuring.getColor(background).red == 0.5,
			"An animation on one target stopped other targets from hitting the cache");
		scheduler.advance(0.05);
		var middle = resolver.resolve(hovered, null, sheet);
		resolver.resolve(box, null, sheet);
		check(middle.getColor(background).red > 0.0 && middle.getColor(background).red < 1.0
			&& resolver.cacheMisses == 5 && resolver.cacheHits == 4,
			"A style mid-animation was served from the cache");
		scheduler.advance(0.05);
		var end = resolver.resolve(hovered, null, sheet);
		var endAgain = resolver.resolve(hovered, null, sheet);
		check(end.getColor(background).red == 1.0 && scheduler.activeCount == 0 && resolver.cacheMisses == 6
			&& resolver.cacheHits == 5 && endAgain.getColor(background).red == 1.0,
			"A settled animated style was not cached");
		var back = resolver.resolve(button, null, sheet);
		check(back.getColor(background).red == 1.0 && scheduler.activeCount == 1 && resolver.cacheMisses == 7,
			"A cached style hid the transition back to it");
		scheduler.advance(0.1);
		var settled = resolver.resolve(button, null, sheet);
		var settledAgain = resolver.resolve(button, null, sheet);
		check(settled.getColor(background).red == 0.0 && settledAgain.getColor(background).red == 0.0
			&& resolver.cacheMisses == 8 && resolver.cacheHits == 6,
			"A style settled after a transition was not cached again");
		// Targets with one ID or key (or one type, without either) share an animation key: another target's change
		// makes the cached style stale.
		var shared = new haxeon.ui.style.StyleTarget(TestStyles.LabelType, "cache-label", null,
			[TestStyles.SharedClass]);
		resolver.resolve(shared, null, sheet);
		var misses = resolver.cacheMisses;
		var labelAfterShared = resolver.resolve(label, null, sheet);
		check(resolver.cacheMisses == misses + 1 && labelAfterShared.getColor(background).red == 0.5
			&& scheduler.activeCount == 1,
			"A cached style ignored an animation another target started on its animation key");
	}

	/** The cache stays bounded by turning generations, and styles in use survive every turn. */
	public static function checkStyleCacheEviction():Void {
		var resolver = new haxeon.ui.style.StyleResolver();
		var limit = haxeon.ui.style.StyleResolver.MaxCacheEntries;
		var hot = new haxeon.ui.style.StyleTarget(Button.WidgetType, "hot");
		var hotLocal = new LayoutStyle();
		hotLocal.width = LayoutAxis.fixed(-1.0);
		resolver.resolve(hot);
		resolver.resolve(hot, null, null, null, hotLocal);
		var probes = 0, hotHits = 0;
		for (index in 0...limit * 3) {
			var coldLocal = new LayoutStyle();
			coldLocal.width = LayoutAxis.fixed(index);
			resolver.resolve(new haxeon.ui.style.StyleTarget(TestStyles.BoxType, "cold-" + index), null, null, null,
				coldLocal);
			check(resolver.cachedStyleCount <= limit, "The style cache grew past its bound");
			if (index >= limit >> 1)
				check(resolver.cachedStyleCount >= limit >> 1, "Eviction dropped the whole style cache");
			if (index % 512 == 0) {
				var hits = resolver.cacheHits;
				resolver.resolve(hot);
				// An equal local style, not the one first resolved with.
				var local = new LayoutStyle();
				local.width = LayoutAxis.fixed(-1.0);
				var hotStyle = resolver.resolve(hot, null, null, null, local);
				probes += 2;
				hotHits += resolver.cacheHits - hits;
				check(hotStyle.getAxis(haxeon.ui.style.StyleProperty.Width).value == -1.0,
					"A cached hot style lost its local value");
			}
		}
		check(probes > 0 && hotHits == probes, "Eviction dropped a style in use");
		var misses = resolver.cacheMisses;
		var coldLocal = new LayoutStyle();
		coldLocal.width = LayoutAxis.fixed(0);
		resolver.resolve(new haxeon.ui.style.StyleTarget(TestStyles.BoxType, "cold-0"), null, null, null, coldLocal);
		check(resolver.cacheMisses == misses + 1, "A style unused for two generations was kept");
		resolver.clearCache();
		check(resolver.cachedStyleCount == 0, "clearCache kept styles");
	}

	static function check(value:Bool, message:String):Void if (!value) throw message;

	/** Everything a user could see or interact with, per node. */
	static function signature(root:RenderNode):String {
		var out = new StringBuf();
		root.walk(node -> {
			var style = node.layout.style, color = style.background, text = node.layout.textColor;
			// State routed onto a node that no widget built from is invisible; a rebuilt node starts without it.
			out.add(node.id.value + "|" + node.styleType + "|" + (node.recordsInteraction ? node.states.rawValue
				: -1) + "|" + color.red + "," + color.green + "," + color.blue + "," + color.alpha + "|" + (text
				== null ? "-" : text.red + "," + text.green + "," + text.blue + "," + text.alpha)
				+ "|" + style.visible + "|" + style.zIndex + "|" + node.layout.text + "|" + node.children.length + "|");
			var bounds = node.resolved == null ? null : node.globalBounds();
			out.add(bounds == null ? "-" : bounds.x + "," + bounds.y + "," + bounds.width + "," + bounds.height);
			out.add("\n");
		});
		return out.toString();
	}

	/** The node of a control that restyles itself, by its key. */
	static function control(root:RenderNode, key:String):RenderNode {
		var found:Null<RenderNode> = null;
		root.walk(node -> {
			if (node.styleKey == key && (node.styleType == "button"
				|| node.styleType == "checkbox" || node.styleType == "toggle" || node.styleType == "radio")) found =
				node;
		});
		check(found != null, "No control " + key);
		return cast found;
	}

	static function center(root:RenderNode, key:String):{x:Float, y:Float} {
		var bounds = control(root, key).globalBounds();
		return {x: bounds.x + bounds.width / 2, y: bounds.y + bounds.height / 2};
	}

	/**
   * Drives both rigs through `script`, requiring the patched tree to match the full rebuild after every frame.
   * `rebuilds` is how many times the retained panel may build in the patched rig: once, plus once per step that changes what it shows.
   */
	static function run(fonts:FontCollection,
			name:String,
			scrolling:Bool,
			controls:Bool,
			rebuilds:Int,
			script:Array<{
				action:String,
				key:String
			}>):Void {
		var patched = new Rig(fonts, true, scrolling, controls), reference = new Rig(fonts, false, scrolling, controls);
		var patchedRoot = patched.submit(), referenceRoot = reference.submit();
		check(signature(patchedRoot) == signature(referenceRoot), "The first frames differ");
		var changed = 0, waitsChanged = 0;
		for (index in 0...script.length) {
			var step = script[index];
			var before = signature(patchedRoot);
			for (rig in [patched, reference]) {
				var at = center(rig == patched ? patchedRoot : referenceRoot, step.key);
				switch step.action {
					case "move":
						rig.ui.pointerMove(at.x, at.y);
					case "down":
						rig.ui.pointerDown(at.x, at.y, 0);
					case "up":
						rig.ui.pointerUp(at.x, at.y, 0);
					// Released away from the control it was pressed on: nothing activates.
					case "release":
						rig.ui.pointerUp(-20.0, -20.0, 0);
					case "wait":
					default:
						rig.ui.pointerMove(-20.0, -20.0);
				}
				var root = rig.submit();
				if (rig == patched) patchedRoot = root;
				else referenceRoot = root;
			}
			check(signature(patchedRoot) == signature(referenceRoot),
				"Step " + index + " (" + step.action + " " + step.key
				+ ") differs from the full rebuild:\n--- patched\n"
				+ signature(patchedRoot) + "--- reference\n" + signature(referenceRoot));
			if (signature(patchedRoot) != before) {
				changed++;
				if (step.action == "wait") waitsChanged++;
			}
		}
		check(changed >= 6, name + ": pointer changes did not restyle anything (" + changed + ")");
		if (scrolling) check(waitsChanged >= 3, "The scrollbar did not fade frame by frame (" + waitsChanged + ")");
		check(patched.clicks == reference.clicks, "Clicks differ: " + patched.clicks + " vs " + reference.clicks);
		check(patched.checked.value == reference.checked.value
			&& patched.toggled.value == reference.toggled.value && patched.chosen == reference.chosen,
			name + ": activations differ from the full rebuild");
		for (index in 0...patched.decorated.length) {
			var key = patched.decorated[index].key;
			check(patched.decorated[index].presses == reference.decorated[index].presses,
				"A listener added after build was lost on "
				+ key + ": " + patched.decorated[index].presses + " vs " + reference.decorated[index].presses);
			// Component roots can be replaced under one stable widget ID. Follow their native owner and
			// require every caller contribution to remain on the mounted body.
			var built = patched.decorated[index].builtNode;
			check(built != null, "The decorated control was never built: " + key);
			var previousNode:RenderNode = cast built;
			var decoratedNode = patched.ui.buildContext.currentRoot(previousNode);
			check(decoratedNode.id.equals(previousNode.id),
				"The decorated control changed its widget identity: " + key);
			var attached = false;
			patchedRoot.walk(node -> {
				if (node == decoratedNode) attached = true;
			});
			check(attached, "The node decorated by the caller was removed on " + key);
			check(decoratedNode.layout.style.zIndex == 3, "A style change made after build was lost on " + key);
			var overlays = 0;
			decoratedNode.walk(node -> {
				if (node.layout.style.width.value == 5.5 && node.layout.style.height.value == 7.5) overlays++;
			});
			check(overlays == 1, "A child added after build was lost or duplicated on " + key + " (" + overlays + ")");
		}
		check(patched.panelBuilds == rebuilds,
			name + ": the retained panel built " + patched.panelBuilds + " times, expected " + rebuilds);
		check(reference.panelBuilds > patched.panelBuilds, name + ": the reference did not rebuild the panel");
		patched.ui.dispose();
		reference.ui.dispose();
	}


	static function find(root:RenderNode, text:String):Null<RenderNode> {
		var found:Null<RenderNode> = null;
		root.walk(node -> {
			if (node.layout.text == text) found = node;
		});
		return found;
	}

	/**
   * One rebuild of a self-updating widget, applied to the node it built before: the node stays with what its caller attached,
   * takes the callbacks, style and children of the new build, and is only replaced when its kind changes.
   */
	static function paintTrace(node:RenderNode, expected:Int = 2):PaintTrace {
		var trace = new PaintTrace();
		var paintData:Dynamic = Reflect.field(node, "paintData");
		var handlers:Array<Dynamic> = paintData == null ? null : Reflect.field(paintData, "handlers");
		check(handlers != null && handlers.length == expected, "Builder or caller paint was lost or duplicated");
		for (handler in handlers) {
			var paint:Canvas->ResolvedLayoutItem->Void = cast handler;
			paint(trace, cast node.resolved);
		}
		return trace;
	}

	/** Repeated drag callbacks use live geometry; both controls keep caller additions while their paint matches a rebuild. */
	static function motion(fonts:FontCollection):Void {
		var patched = new MotionRig(fonts, true), reference = new MotionRig(fonts, false);
		var left = patched.submit(), right = reference.submit();
		var slider = left.children[0], progress = left.children[1];
		var overlaySlider = slider.children[0], overlayProgress = progress.children[0];
		var previousPaint = paintTrace(progress, 1), animatedSteps = 0, steps = 0;
		var compare = (?callerChanged:Bool) -> {
			left = patched.submit();
			right = reference.submit();
			steps++;
			// A motion step reruns the control's own scope, which builds a new body root; the caller's additions move to it.
			slider = left.children[0];
			progress = left.children[1];
			// A caller that gives the bar a new value runs again, and builds its additions again.
			if (callerChanged == true) {
				overlaySlider = slider.children[0];
				overlayProgress = progress.children[0];
			}
			check(patched.ui.buildContext.currentRoot(cast patched.decorated[0].builtNode) == slider
				&& patched.ui.buildContext.currentRoot(cast patched.decorated[1].builtNode) == progress,
				"A build root did not resolve to the live node");
			check(slider.children[0] == overlaySlider && progress.children[0] == overlayProgress,
				"The caller's child was replaced at step " + steps);
			check(signature(left) == signature(right), "Motion step " + steps + " differs from a full rebuild");
			check(cast(slider.semantics, Semantics).numericValue == cast(right.children[0].semantics,
				Semantics).numericValue,
				"Slider values differ after a drag");
			var sliderSemantics:Semantics = cast slider.semantics,
				otherSlider:Semantics = cast right.children[0].semantics;
			var progressSemantics:Semantics = cast progress.semantics,
				otherProgress:Semantics = cast right.children[1].semantics;
			check(Semantics.same(sliderSemantics, otherSlider) && Semantics.same(progressSemantics, otherProgress),
				"Motion semantics differ at step "
				+ steps + ": slider=" + sliderSemantics.value + "/" + otherSlider.value + " progress="
				+ progressSemantics.value
				+ "/" + otherProgress.value + " targets=" + patched.progressValue.value + "/"
				+ reference.progressValue.value);
			check(paintTrace(slider, 1).same(paintTrace(right.children[0], 1)),
				"Slider paint differs at step " + steps);
			var painted = paintTrace(progress, 1);
			check(painted.same(paintTrace(right.children[1], 1)), "Progress paint differs at step " + steps);
			if (!painted.same(previousPaint)) animatedSteps++;
			previousPaint = painted;
			for (node in [slider, progress]) check(node.layout.style.zIndex == 3
				&& node.layout.style.width.value == 180.0 && node.children.length == 1,
				"Caller style or children were lost or duplicated");
			for (index in 0...2) check(patched.decorated[index].presses == reference.decorated[index].presses,
				"Caller listeners differ");
		};
		for (fraction in [0.1, 0.3, 0.7, 0.95, 0.2, 0.6]) {
			for (rig in [patched, reference]) {
				var node = rig == patched ? slider : right.children[0];
				var bounds = node.globalBounds();
				var x = bounds.x + 10.0 + fraction * (bounds.width - 20.0), y = bounds.y + bounds.height * 0.5;
				if (fraction == 0.1) rig.ui.pointerDown(x, y, 0);
				else rig.ui.pointerMove(x, y);
			}
			compare();
			check((cast(patched.submit().children[0].semantics, Semantics).numericValue - fraction).abs() < 0.000001,
				"The drag stopped using live geometry");
		}
		for (rig in [patched, reference]) rig.ui.pointerUp(-10.0, -10.0, 0);
		compare();
		for (key in [UiKey.Right, UiKey.End, UiKey.Home]) {
			patched.ui.key(UiEventKind.KeyDown, key);
			reference.ui.key(UiEventKind.KeyDown, key);
			compare();
		}
		var progressValues = [0.2, 0.6, 0.9, 0.1, 1.0];
		for (value in progressValues) {
			patched.progressValue.value = reference.progressValue.value = value;
			compare(true);
			for (_ in 0...3) compare();
		}
		for (rig in [patched, reference]) {
			var bounds = (rig == patched ? progress : right.children[1]).globalBounds();
			rig.ui.pointerDown(bounds.x + bounds.width * 0.5, bounds.y + bounds.height * 0.5, 0);
		}
		compare();
		for (rig in [patched, reference]) rig.ui.pointerUp(-10.0, -10.0, 0);
		compare();
		check(patched.decorated[0].presses > 0 && patched.decorated[1].presses > 0, "Caller listeners never ran");
		check(animatedSteps >= 10, "Progress paint did not advance through the animation");
		// The patched panel runs again only for each value its caller gives the bar, never for a motion step.
		check(patched.panelBuilds == 1 + progressValues.length && reference.panelBuilds > patched.panelBuilds,
			'Motion did not keep the patched panel stable: patched=${patched.panelBuilds} reference=${reference.panelBuilds}');
		patched.ui.dispose();
		reference.ui.dispose();
	}

	/** Typing reruns only the text field: the panel around it stays, the caller's additions stay, and it matches a full rebuild. */
	static function textField(fonts:FontCollection):Void {
		var ui = new UiContext(null, fonts);
		var field = new TextField("name", "abc");
		var presses = 0, panelBuilds = 0;
		var decorated = new FieldDecoration(field, () -> presses++);
		var view:View = new TrackedScope("field-panel", () -> {
			panelBuilds++;
			return decorated;
		});
		var frame = new LayoutFrame(240.0, 60.0);
		var build = () -> view;
		var submit = () -> ui.submit(new KeyedRoot("field", build), frame);
		var root = submit();
		check(ui.focusWidget(root.id), "The field did not take focus");
		root = submit();
		for (letter in ["d", "e", "f"]) {
			var builds = panelBuilds;
			ui.text(UiEventKind.TextInput, letter);
			root = submit();
			check(panelBuilds == builds, "Typing rebuilt the panel around the field");
			check(ui.verifyRetention(frame) == null, "The updated field differs from a fresh build");
			root = submit();
		}
		var typed:Null<RenderNode> = null;
		root.walk(child -> {
			if (child.layout.text != null && child.layout.text.length == 6) typed = child;
		});
		check(typed != null, "The typed text is not shown");
		var bounds = root.globalBounds();
		ui.pointerDown(bounds.x + 2, bounds.y + 2, 0);
		ui.pointerUp(bounds.x + 2, bounds.y + 2, 0);
		check(presses == 1, "The caller's listener ran " + presses + " times, expected 1");
		ui.dispose();
	}

	static function buildFeedbackFocus(fonts:FontCollection):Void {
		var ui = new UiContext(null, fonts), frame = new LayoutFrame(240, 120);
		ui.verifyRetentionEvery = 1;
		var revealed = false, target = 0;
		var view:View = DecoratedControl.ofNodes("feedback-focus", context -> {
			var root = new RenderNode(context.id("feedback-root"),
				LayoutVisualKind.Box);
			var id = context.id("late-target");
			target = id.value;
			if (revealed) {
				var style = new LayoutStyle {width = LayoutAxis.fixed(20), height = LayoutAxis.fixed(20)};
				var child = new RenderNode(id, LayoutVisualKind.Box, style) {
					focusable = true,
					states = context.interactionStates.get(id)
				};
				root.add(child);
			} else {
				context.requestFocusAfterLayout(id);
				root.onResolved(_ -> {
					revealed = true;
					context.requestBuildFeedback();
				});
			}
			return root;
		});
		ui.submit(view, frame);
		var focused = ui.focus.focusedId;
		check(focused != null && focused.value == target,
			"Build feedback consumed deferred focus before its target was built");
		check(ui.verifyRetention(frame) == null, "Focus after build feedback differs from a fresh build");
		ui.dispose();
	}

	static function resolvedList(fonts:FontCollection):Void {
		var ui = new UiContext(null, fonts), frame = new LayoutFrame(240, 600);
		ui.buildContext.environment.reducedMotion = true;
		ui.verifyRetentionEvery = 1;
		var controller = new ScrollController(),
			inputs = new ListInputs(480),
			selected = new std.reactive.Signal<Int>(-1),
			notifications = 0;
		var view:View = new TrackedScope("resolved-list", () -> {
			var style = new LayoutStyle();
			style.width = LayoutAxis.grow();
			var requested = inputs.height;
			style.height = LayoutAxis.fixed(inputs.fractional ? requested / 3.14159 : requested);
			return new haxeon.ui.widgets.collections.ListView("rows", new WindowItems(), style, controller, 300,
				onSelectionChanged: index -> {
					selected.value = index;
					notifications++;
				}, selectionProvider: () -> selected.value);
		});
		var build = () -> view;
		for (nextHeight in [480, 137, 341, 1, 480]) {
			inputs.height = nextHeight;
			ui.submit(new KeyedRoot("list-height-" + inputs.height, build), frame);
			check(controller.viewportHeight == inputs.height,
				"List did not settle its resolved height: actual=" + controller.viewportHeight + " requested="
				+ inputs.height);
			check(ui.verifyRetention(frame) == null, "Resolved list window differs from a fresh build");
		}
		inputs.fractional = true;
		ui.submit(new KeyedRoot("fractional-list", build), frame);
		check(controller.viewportHeight > 0 && ui.verifyRetention(frame) == null,
			"Fractional list viewport did not settle");
		inputs.fractional = false;
		ui.submit(new KeyedRoot("list-height-480", build), frame);
		controller.jumpTo(0, 240);
		var scrolled = ui.submit(new KeyedRoot("list-height-480", build), frame), found = false;
		scrolled.walk(node -> {
			if (node.layout.text == "row-30") found = true;
		});
		check(found, "A retained list did not materialize the newly scrolled window");
		controller.jumpTo(0, 0);
		ui.submit(new KeyedRoot("list-height-480", build), frame);
		for (next in [8, -1, 1000, 3]) {
			selected.value = next;
			var root = ui.submit(new KeyedRoot("list-selection-" + selected.value, build), frame), count = 0;
			root.walk(node -> {
				if (node.semantics != null && node.semantics.role == AccessibilityRole.CollectionItem
					&& node.semantics.states.contains(haxeon.ui.semantics.Semantics.AccessibilityState.Selected))
					count++;
			});
			check(count == (selected.value < 0 || selected.value >= 40 ? 0 : 1), "Controlled list selection is stale");
			check(notifications == 0, "External list selection notified its owner");
		}
		var root = ui.root;
		if (root == null) throw new Exception("Missing controlled list");
		var row:Null<RenderNode> = null;
		root.walk(node -> {
			if (node.semantics != null
				&& node.semantics.role == AccessibilityRole.CollectionItem
				&& node.semantics.positionInSet == 1) row = node;
		});
		var target = row;
		if (target == null) throw new Exception("Missing first list row");
		var bounds = target.globalBounds();
		ui.pointerDown(bounds.x + 10, bounds.y + 10, 0);
		ui.pointerUp(bounds.x + 10, bounds.y + 10, 0);
		ui.submit(new KeyedRoot("list-input", build), frame);
		check(selected.value == 0 && notifications == 1, "Controlled list input did not notify its owner exactly once");
		check(ui.verifyRetention(frame) == null, "Controlled list input differs from a fresh build");
		ui.dispose();
	}

	static function verifyDisabledFocus(fonts:FontCollection):Void {
		var ui = new UiContext(null, fonts), frame = new LayoutFrame(240, 120), input = new EnabledInput();
		ui.verifyRetentionEvery = 1;
		var view:View = new TrackedScope("focus-disabling", () -> {
			var button = new Button("Focus",
				onClick: () -> {},
				enabled: input.enabled);
			return button;
		});
		var build = () -> view;
		var root = ui.submit(new KeyedRoot("focus-initial", build), frame);
		check(ui.focusWidget(root.id), "Enabled Button did not accept focus");
		ui.submit(new KeyedRoot("focus-settled", build), frame);
		input.enabled = false;
		root = ui.submit(new KeyedRoot("focus-disabled", build), frame);
		check(!root.enabled && ui.focus.focusedId == null, "Disabling a retained focus target did not clear focus");
		check(ui.verifyRetention(frame) == null, "A committed focus pass differs from a full rebuild");
		ui.dispose();
	}

	static function verifyPointerFlags(fonts:FontCollection):Void {
		var ui = new UiContext(null, fonts), frame = new LayoutFrame(240, 120);
		var flags:haxeon.ui.style.StyleState = haxeon.ui.style.StyleState.Checked;
		var label = "hovered pressed";
		var view:View = new TrackedScope("flag-verification",
			() -> DecoratedControl.ofNodes("flags", context -> {
				// The scope's root: it takes the identity the scope reserved for it.
				var node = context.createNode(context.rootId("flags"), LayoutVisualKind.Box);
				node.states = flags;
				node.semantics = new Semantics(AccessibilityRole.Checkbox, label);
				return node;
			}));
		var build = () -> view;
		var root = ui.submit(new KeyedRoot("flags", build), frame);
		// Routing may add pointer flags to a node that did not build from them. Checked still has to compare.
		root.states |= haxeon.ui.style.StyleState.Hovered | haxeon.ui.style.StyleState.Pressed;
		check(ui.verifyRetention(frame) == null, "Pointer normalization corrupted combined checked flags");
		flags = haxeon.ui.style.StyleState.empty();
		check(ui.verifyRetention(frame) != null, "Pointer normalization hid a checked-state mismatch");
		label = "pressed hovered";
		check(ui.verifyRetention(frame) != null, "Pointer normalization hid hovered/pressed words in a label");
		ui.dispose();
	}

	/** Verify mode must pass with honest input equality and catch one that misses an input. */
	static function verifyMode(fonts:FontCollection):Void {
		var ui = new UiContext(null, fonts);
		ui.buildContext.environment.reducedMotion = true;
		var frame = new LayoutFrame(240.0, 120.0);
		var label = "first";
		var honest = true;
		var build = function():View return new LabelProbe(label, honest);
		ui.submit(new KeyedRoot("verify", build), frame);
		check(ui.verifyRetention(frame) == null, "An honest cache failed verification");
		label = "second";
		ui.submit(new KeyedRoot("verify-2", build), frame);
		check(ui.verifyRetention(frame) == null, "An honest cache failed verification after a change");
		honest = false;
		ui.submit(new KeyedRoot("verify-3", build), frame);
		label = "third";
		ui.submit(new KeyedRoot("verify-4", build), frame);
		var difference = ui.verifyRetention(frame);
		check(difference != null && difference.indexOf("third") >= 0,
			"Verification missed a cache whose key leaves out what it shows: " + difference);
		// The automatic mode reports through the callback.
		var reported:Null<String> = null;
		ui.onRetentionMismatch = text -> reported = text;
		ui.verifyRetentionEvery = 1;
		label = "fourth";
		ui.submit(new KeyedRoot("verify-5", build), frame);
		check(reported != null, "The automatic check did not report a stale cache");
		ui.dispose();
		geometryCallbackEdits(fonts);
		retainedLayout(fonts);
		observedReads(fonts);
	}

	/**
	 * Verify mode reports a geometry callback that edits a node layout already placed; reading geometry, or writing state
	 * in `afterBuild`, passes.
	 */
	static function geometryCallbackEdits(fonts:FontCollection):Void {
		var ui = new UiContext(null, fonts);
		var frame = new LayoutFrame(240.0, 120.0);
		var reported:Null<String> = null;
		ui.onRetentionMismatch = text -> reported = text;
		ui.verifyRetentionEvery = 1;
		var mode = "read", seen = 0.0;
		var written = new Signal(0);
		var build = () -> new NodeView(context -> {
			var style = new LayoutStyle {width = LayoutAxis.fixed(80.0), height = LayoutAxis.fixed(20.0)};
			var node = new RenderNode(context.id("callback-target"), haxeon.ui.LayoutNode.LayoutVisualKind.Box, style);
			written.value;
			node.onResolved(geometry -> {
				seen = geometry.width;
				if (mode == "edit") {
					var edited = node.layout.style;
					edited.width = LayoutAxis.fixed(geometry.width + 1.0);
					node.layout.style = edited;
				}
			});
			context.afterBuild(() -> if (written.value == 0) written.value = 1);
			return node;
		});
		ui.submit(build(), frame);
		check(reported == null && seen == 80.0 && written.value == 1,
			"Reading geometry and writing state in afterBuild must pass verification: " + reported);
		mode = "edit";
		ui.submit(build(), frame);
		check(reported != null && reported.indexOf("Geometry callbacks edited") >= 0,
			"Verification missed a geometry callback that edited its node: " + reported);
		ui.dispose();
	}

	/**
	 * Layout lays out again only what a change reaches: a changed row and its ancestors, not its siblings; each solve is
	 * checked against a full one. A new viewport lays everything out.
	 */
	static function retainedLayout(fonts:FontCollection):Void {
		var ui = new UiContext(null, fonts);
		ui.verifyLayout = true;
		var frame = new LayoutFrame(320.0, 2000.0);
		var label = new Signal("row 7");
		var build = () -> new NodeView(context -> {
			var columnStyle = new LayoutStyle();
			columnStyle.direction = haxeon.ui.LayoutStyle.LayoutDirection.TopToBottom;
			// A fixed width, so a wider label does not widen every row.
			columnStyle.width = LayoutAxis.fixed(300.0);
			var column = new RenderNode(context.id("rows"), haxeon.ui.LayoutNode.LayoutVisualKind.Box, columnStyle);
			for (index in 0...40) {
				var rowStyle = new LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.fixed(24.0)};
				var row = new RenderNode(context.id("row-" + index), haxeon.ui.LayoutNode.LayoutVisualKind.Box,
					rowStyle);
				var text = index == 7 ? label.value : "row " + index;
				row.add(context.withScope(new haxeon.ui.core.Key("row-" + index),
					() -> new haxeon.ui.widgets.text.Text(text).build(context)));
				column.add(row);
			}
			return column;
		});
		function laidOut():Int {
			var metrics = ui.frameMetrics;
			return metrics == null ? -1 : metrics.layoutNodesLaidOut;
		}
		ui.submit(build(), frame);
		var all = laidOut();
		check(all >= 81, "The first frame did not lay out every node: " + all);
		label.value = "row seven, renamed";
		ui.submit(build(), frame);
		var some = laidOut();
		check(some > 0 && some <= 6, "A changed row laid out " + some + " nodes, not only its row and ancestors");
		ui.submit(build(), new LayoutFrame(300.0, 2000.0));
		check(laidOut() >= 81, "A new viewport did not lay everything out");
		ui.dispose();
	}

	/** A tracked scope follows observable fields, including reads nested under another scope. */
	static function observedReads(fonts:FontCollection):Void {
		var ui = new UiContext(null, fonts);
		var frame = new LayoutFrame(240.0, 120.0);
		var input = new TextInput("first"), builds = 0, frameNumber = 0;
		var inner:View = new TrackedScope("inner", () -> {
			builds++;
			return new haxeon.ui.widgets.text.Text(input.title);
		});
		// An outer scope around the inner one must let the inner read rerun the inner scope.
		var view:View = new TrackedScope("outer", () -> inner);
		var build = () -> view;
		var shown = function():String {
			var found = "";
			ui.submit(new KeyedRoot("observed-" + (frameNumber++), build), frame).walk(node -> {
				if (node.layout.text != null) found = node.layout.text;
			});
			return found;
		};
		check(shown() == "first" && builds == 1, "The first build did not show the observed value");
		check(shown() == "first" && builds == 1, "An unchanged observed read rebuilt the view");
		input.title = "second";
		check(shown() == "second" && builds == 2, "A changed observed read was not picked up through the outer cache");
		check(ui.verifyRetention(frame) == null, "Observed reads left the retained tree stale");
		ui.dispose();
		var siblings = new UiContext(null, fonts), shared = new TextInput("a"), leftBuilds = 0, rightBuilds = 0;
		var left:View = new TrackedScope("left", () -> {
			leftBuilds++;
			return new haxeon.ui.widgets.text.Text(shared.title);
		});
		var right:View = new TrackedScope("right", () -> {
			rightBuilds++;
			return new haxeon.ui.widgets.text.Text(shared.title);
		});
		var pair:View = new haxeon.ui.widgets.layout.Row("observed-siblings",
			[
				new KeyedView("left", left),
				new KeyedView("right", right)
			]);
		siblings.submit(pair, frame);
		shared.title = "b";
		var pairRoot = siblings.submit(pair, frame), changedLabels = 0;
		pairRoot.walk(node -> {
			if (node.layout.text == "b") changedLabels++;
		});
		check(leftBuilds == 2 && rightBuilds == 2 && changedLabels == 2,
			"Sibling scopes did not independently subscribe to the same Observable field");
		siblings.dispose();
		unannouncedEdits(fonts);
	}

	/** With verification on, a node of the submitted tree changed between frames, outside a build, is reported. */
	static function unannouncedEdits(fonts:FontCollection):Void {
		var ui = new UiContext(null, fonts);
		var frame = new LayoutFrame(240.0, 120.0);
		// The edited text sits inside the scope's column: the scope's own root may only change through a modifier.
		var view:View = new TrackedScope("edited",
			() -> new Column("edited-column",
			[new KeyedView("label", new haxeon.ui.widgets.text.Text("label"))]));
		var build = () -> view;
		var reported:Null<String> = null;
		ui.onRetentionMismatch = text -> reported = text;
		ui.verifyRetentionEvery = 1000;
		var frameNumber = 0;
		var submit = () -> ui.submit(new KeyedRoot("edits-" + (frameNumber++), build), frame);
		var text:Null<RenderNode> = null;
		submit().walk(node -> {
			if (node.layout.text == "label") text = node;
		});
		check(text != null, "No text node");
		var node:RenderNode = cast text;
		var nodeStyle = node.layout.style;
		nodeStyle.positionX = 7.0;
		node.layout.style = nodeStyle;
		submit();
		check(reported != null && reported.indexOf("changed outside a build") >= 0,
			"A change outside a build was not reported: " + reported);
		ui.dispose();
	}

	/**
   * Equality of text styles, paragraph styles, rectangles, shortcuts and effect parameters follows their declared conformances, and
   * the hand-written comparisons and keys that remain must name every field: adding one to a class fails here until they do.
   */
	static function structuralValues():Void {
		var text = new TextStyle(14.0), changedText = text;
		check(haxeon.Equality.equals(text, changedText), "TextStyle value copy is not equal");
		changedText = changedText.withLetterSpacing(0.5);
		check(!haxeon.Equality.equals(text, changedText), "TextStyle equality ignores letter spacing");
		var paragraph = new ParagraphStyle(), changedParagraph = paragraph;
		changedParagraph = changedParagraph.withTabWidth(4);
		check(!haxeon.Equality.equals(paragraph, changedParagraph), "ParagraphStyle equality ignores the tab width");
		changedParagraph = paragraph.withLineHeight(20.0);
		check(!haxeon.Equality.equals(paragraph, changedParagraph), "ParagraphStyle equality ignores the line height");

		check(haxeon.Equality.equals(new haxeon.ui.Rect(1.0,
			2.0, 3.0, 4.0), new haxeon.ui.Rect(1.0, 2.0, 3.0, 4.0))
			&& !haxeon.Equality.equals(new haxeon.ui.Rect(1.0, 2.0, 3.0, 4.0),
			new haxeon.ui.Rect(1.0, 2.0, 3.0, 5.0)),
			"Rect equality is wrong");
		var caret = new haxeon.ui.TextLayout.TextCaret(1, 2, -3, 4, 0.5, haxeon.ui.TextStyle.TextDirection.Ltr);
		check(haxeon.Equality.equals(caret,
			new haxeon.ui.TextLayout.TextCaret(1, 2, -3, 4, 0.5, haxeon.ui.TextStyle.TextDirection.Ltr))
			&& !haxeon.Equality.equals(caret,
			new haxeon.ui.TextLayout.TextCaret(1, 2, -3, 4, 0.5, haxeon.ui.TextStyle.TextDirection.Rtl)),
			"Caret geometry equality ignores a field");
		var metrics = new haxeon.ui.TextLayout.TextMetrics(1, 2, 3, 4);
		check(haxeon.Equality.equals(metrics, new haxeon.ui.TextLayout.TextMetrics(1, 2, 3, 4))
			&& !haxeon.Equality.equals(metrics,
			new haxeon.ui.TextLayout.TextMetrics(1, 2, 3, 5)),
			"Text metrics equality ignores a field");
		check(new haxeon.ui.core.Shortcut(haxeon.ui.core.UiKey.A, haxeon.ui.core.UiEvent.UiModifier.Control)
			== new haxeon.ui.core.Shortcut(haxeon.ui.core.UiKey.A,
			haxeon.ui.core.UiEvent.UiModifier.Control) && new haxeon.ui.core.Shortcut(haxeon.ui.core.UiKey.A,
			haxeon.ui.core.UiEvent.UiModifier.Control) != new haxeon.ui.core.Shortcut(haxeon.ui.core.UiKey.A,
			haxeon.ui.core.UiEvent.UiModifier.Alt),
			"Shortcut equality is wrong");
		check(haxeon.ui.style.CustomEffect.EffectParameter.vec2(1.0,
			2.0) == haxeon.ui.style.CustomEffect.EffectParameter.vec2(1.0, 2.0)
			&& haxeon.ui.style.CustomEffect.EffectParameter.vec2(1.0,
			2.0) != haxeon.ui.style.CustomEffect.EffectParameter.vec2(1.0,
			3.0) && haxeon.ui.style.CustomEffect.EffectParameter.scalar(1.0)
			!= haxeon.ui.style.CustomEffect.EffectParameter.vec2(1.0,
			0.0),
			"EffectParameter equality is wrong");

		check(new haxeon.ui.style.InkOverflow(1.0,
			2.0, 3.0, 4.0) == new haxeon.ui.style.InkOverflow(1.0, 2.0, 3.0, 4.0)
			&& new haxeon.ui.style.InkOverflow(1.0,
			2.0,
			3.0,
			4.0) != new haxeon.ui.style.InkOverflow(1.0,
			2.0,
			3.0,
			5.0),
			"InkOverflow equality is wrong");
		var definition = (id:Int, overflow:Float,
			types:Array<haxeon.ui.style.CustomEffect.EffectParameterType>) -> new haxeon.ui.style.CustomEffect
			.CustomEffectDefinition(id,
			"effect",
			types,
			new haxeon.ui.style.InkOverflow(overflow, 0.0, 0.0, 0.0));
		check(definition(1, 1.0, [haxeon.ui.style.CustomEffect.EffectParameterType.Float]) == definition(1,
			1.0,
			[haxeon.ui.style.CustomEffect.EffectParameterType.Float]) && definition(1,
			1.0,
			[haxeon.ui.style.CustomEffect.EffectParameterType.Float]) != definition(2,
			1.0,
			[haxeon.ui.style.CustomEffect.EffectParameterType.Float]) && definition(1,
			1.0,
			[haxeon.ui.style.CustomEffect.EffectParameterType.Float]) != definition(1,
			2.0,
			[haxeon.ui.style.CustomEffect.EffectParameterType.Float]) && definition(1,
			1.0,
			[haxeon.ui.style.CustomEffect.EffectParameterType.Float]) != definition(1,
			1.0,
			[haxeon.ui.style.CustomEffect.EffectParameterType.Vec2]),
			"CustomEffectDefinition equality is wrong");
		semanticsFields();
	}

	/** Semantics.same is written by hand (its value compares through sameValue); changing any other field in turn must show. */
	static function semanticsFields():Void {
		var base = new Semantics(AccessibilityRole.Button, "label", "value");
		// A deferred value's source and revision, and a range's source, are compared through sameValue and sameRange,
		// not as fields of their own.
		var notCompared = ["valueSource", "valueRevision", "rangeSource"], compared = 0;
		check(Semantics.same(base, new Semantics(AccessibilityRole.Button, "label", "value")),
			"Equal semantics differ");
		for (name in Reflect.fields(base)) {
			if (notCompared.indexOf(name) >= 0) continue;
			var changed = new Semantics(AccessibilityRole.Button, "label", "value");
			var current:Dynamic = Reflect.field(changed, name), next:Dynamic;
			// The role and orientation are enum abstracts, which have no runtime type to test: they are chosen by name.
			if (name == "role") next = AccessibilityRole.Text;
			else if (name == "orientation") next = haxeon.ui.semantics.Semantics.AccessibilityOrientation.Horizontal;
			else if (current is String) next = current + "!";
			else if (current is Bool) next = !current;
			else if (current is Int) next = current + 1;
			else if (current is Float) next = current + 1.0;
			else throw new Exception("Semantics gained the field "
				+ name + " of a type this test cannot change; extend it, and Semantics.same");
			Reflect.setField(changed, name, next);
			check(!Semantics.same(base, changed), "Semantics.same ignores " + name);
			compared++;
		}
		check(compared >= 20, "Semantics fields were not found by reflection (" + compared + ")");
		// A range read from a source follows it; two descriptions on one source are the same; setting drops the source.
		var range = new TestRange();
		var left = new Semantics(AccessibilityRole.Slider), right = new Semantics(AccessibilityRole.Slider);
		left.setRangeSource(range);
		right.setRangeSource(range);
		range.value = 30.0;
		check(left.numericValue == 30.0 && left.numericMaximum == 100.0 && Semantics.same(left, right),
			"A range source is not read, or two descriptions on it differ");
		right.numericValue = 10.0;
		range.value = 40.0;
		check(right.numericValue == 10.0 && right.numericMaximum == 100.0 && !Semantics.same(left, right),
			"Setting a range value did not drop its source");
	}

	/** A build reparents a cached subtree; its old membership and topology must still compare as the submitted frame. */
	static function submittedIndex(fonts:FontCollection):Void {
		var ui = new UiContext(null, fonts), builds = 0;
		var retained = new TrackedScope("membership", () -> {
			builds++;
			return new Text("kept child");
		});
		var frame = new LayoutFrame(240, 160);
		var build = () -> new Column("membership-host",
			[
				new KeyedView("kept", retained),
				new KeyedView("other", new Text("other child"))
			]);
		var first = ui.submit(build(), frame), child = first.children[0];
		for (_ in 0...4) {
			var next = ui.submit(build(), frame), metrics = ui.frameMetrics;
			check(next != first && next.children[0] == child && builds == 1,
				"The membership fixture did not reparent a retained child");
			check(metrics != null && metrics.styleChangedNodes == 0 && metrics.nativeLayoutReused,
				"Reparenting while rebuilding treated unchanged nodes as new inputs or changed topology");
		}
		var reordered = () -> new Column("membership-host",
			[
				new KeyedView("other", new Text("other child")),
				new KeyedView("kept", retained)
			]);
		var moved = ui.submit(reordered(), frame), metrics = ui.frameMetrics;
		check(moved.children[1] == child && metrics != null && metrics.nativeLayoutSubmitted
			&& metrics.styleChangedNodes == 0,
			"An actual child reordering was lost or invalidated unchanged styles");
		check(ui.verifyRetention(frame) == null, "Reordered retained children differ from a full build");
		ui.dispose();
	}

	static function tabsAndPopup(fonts:FontCollection):Void {
		var patched = new TabsRig(fonts, true), reference = new TabsRig(fonts, false);
		var root = patched.submit();
		reference.submit();
		var caller = root.children[root.children.length - 1], steps = 0;
		function compareTabs():Void {
			var left = patched.submit(), right = reference.submit();
			steps++;
			// The strip is a component: a rerun replaces its root node, and its modifier puts the caller's additions back.
			check(left.id.equals(root.id) && left.children.indexOf(caller) >= 0 && left.layout.style.zIndex == 3,
				"Tabs lost their identity or caller additions at step " + steps);
			check(signature(left) == signature(right), "Tabs differ from a full rebuild at step " + steps);
			check(patched.tabs.selectedKey == reference.tabs.selectedKey && patched.changes == reference.changes
				&& patched.closes == reference.closes && patched.decorated.presses == reference.decorated.presses,
				"Tab callbacks or selection differ at step " + steps);
		}
		for (name in ["second", "first", "second"]) {
			for (rig in [patched, reference]) {
				var current = rig.ui.root;
				if (current == null) throw new Exception("Missing tabs");
				var target = control(current, name), bounds = target.globalBounds();
				rig.ui.pointerMove(bounds.x + 10, bounds.y + bounds.height / 2);
			}
			compareTabs();
			for (rig in [patched, reference]) {
				var current = rig.ui.root;
				if (current == null) throw new Exception("Missing tabs");
				var bounds = control(current, name).globalBounds();
				rig.ui.pointerDown(bounds.x + 10, bounds.y + bounds.height / 2, 0);
				rig.ui.pointerUp(bounds.x + 10, bounds.y + bounds.height / 2, 0);
			}
			compareTabs();
		}
		for (key in [UiKey.Right, UiKey.Left, UiKey.Right]) {
			for (rig in [patched, reference]) {
				rig.ui.key(UiEventKind.KeyDown, key);
				rig.ui.key(UiEventKind.KeyUp, key);
			}
			compareTabs();
		}
		check(patched.panelBuilds == 1, "Local tabs rebuilt their enclosing panel");
		check(patched.decorated.presses > 0, "Tabs did not invoke the caller listener");
		patched.ui.dispose();
		reference.ui.dispose();

		var popup = new PopupRig(fonts, true), rebuilt = new PopupRig(fonts, false);
		popup.submit();
		rebuilt.submit();
		var popupSteps = 0;
		function comparePopup():Void {
			var left = popup.submit(), right = rebuilt.submit();
			popupSteps++;
			var node = popup.menu();
			check(node.children.indexOf(cast popup.caller) >= 0 && node.layout.style.zIndex == 11,
				"Popup lost its caller additions at step " + popupSteps);
			check(signature(left) == signature(right),
				"Popup differs from a full rebuild at step "
				+ popupSteps + ":\n--- patched\n" + signature(left) + "--- reference\n" + signature(right));
			var nodePaint:Dynamic = Reflect.field(node, "paintData");
			var rebuiltPaint:Dynamic = Reflect.field(rebuilt.menu(), "paintData");
			check((nodePaint == null || Reflect.field(nodePaint, "handlers") == null)
				&& (rebuiltPaint == null || Reflect.field(rebuiltPaint, "handlers") == null),
				"Popup should render natively without custom paint at step " + popupSteps);
			check(popup.active == rebuilt.active && popup.chosen == rebuilt.chosen
				&& popup.selections == rebuilt.selections && popup.closes == rebuilt.closes
				&& popup.presses == rebuilt.presses,
				"Popup callbacks differ at step " + popupSteps);
		}
		for (rig in [popup, rebuilt]) rig.ui.focusWidget(rig.option(0).id);
		comparePopup();
		for (key in [UiKey.Down, UiKey.Down, UiKey.Down, UiKey.End, UiKey.Up, UiKey.Home]) {
			for (rig in [popup, rebuilt]) {
				rig.ui.key(UiEventKind.KeyDown, key);
				rig.ui.key(UiEventKind.KeyUp, key);
			}
			comparePopup();
		}
		for (rig in [popup, rebuilt]) {
			var option = rig.option(4), resolved = option.resolved;
			if (resolved == null) throw new Exception("Missing popup option geometry");
			var bounds = resolved.clippedViewportBounds();
			rig.ui.pointerDown(bounds.x + bounds.width / 2, bounds.y + bounds.height / 2, 0);
			rig.ui.pointerUp(bounds.x + bounds.width / 2, bounds.y + bounds.height / 2, 0);
		}
		comparePopup();
		check(popup.chosen == 4 && popup.selections == 1, "Popup did not select exactly once");
		check(popup.presses > 0, "Popup did not invoke the caller listener");
		for (rig in [popup, rebuilt]) {
			var bounds = rig.menu().globalBounds();
			rig.ui.scroll(bounds.x + 5, bounds.y + bounds.height / 2, 0, 60);
		}
		comparePopup();
		check(popup.backgroundWheels == 0 && rebuilt.backgroundWheels == 0,
			"Popup wheel input reached its enclosing view");
		for (rig in [popup, rebuilt]) rig.ui.key(UiEventKind.KeyDown, UiKey.Escape);
		comparePopup();
		check(popup.panelBuilds == 1, "Popup navigation rebuilt its enclosing panel");
		check(popup.hostBuilds > 1, "Popup navigation did not reach the state's owner");
		popup.ui.dispose();
		rebuilt.ui.dispose();
	}

	static function buttonIdentityOwnership(fonts:FontCollection):Void {
		var ui = new UiContext(null, fonts), callerClasses = [TestStyles.OwnedClass];
		var left = new Button("Left",
			variant: haxeon.ui.widgets.controls.Button.ButtonVariant.Navigation,
			classes: callerClasses);
		var right = new Button("Right",
			variant: haxeon.ui.widgets.controls.Button.ButtonVariant.Navigation,
			classes: callerClasses);
		callerClasses[0] = TestStyles.CallerChangeClass;
		var column = new Column("identity-test", [new KeyedView("left", left), new KeyedView("right", right)]);
		var frame = new LayoutFrame(300, 100), root = ui.submit(column, frame);
		check(root.children[0].styleClasses[0] == "owned-class", "Button did not snapshot its constructor classes");
		root.children[0].styleClasses[0] = "node-change";
		check(root.children[1].styleClasses[0] == "owned-class", "Buttons shared a mutable class list");
		var replacement = new Button("Left",
			variant: haxeon.ui.widgets.controls.Button.ButtonVariant.Navigation,
			classes: callerClasses);
		root = ui.submit(new Column("identity-test",
			[new KeyedView("left", replacement), new KeyedView("right", right)]),
			frame);
		check(root.children[0].styleClasses[0] == "caller-change",
			"Replacement Button reused an obsolete selector snapshot");
		ui.dispose();
	}

	static function hoverRouting(fonts:FontCollection):Void {
		var ui = new UiContext(null, fonts), probe = new HoverRoutingProbe();
		ui.submit(probe, new LayoutFrame(200, 100));
		ui.pointerMove(10, 10);
		check(probe.events.join(",") == "root,direct,capture,child,added,bubble",
			"Hover routing lost a phase or a newly added listener");
		var firstPath = ui.submitted.hitPath;
		ui.pointerMove(11, 11);
		check(firstPath != null && ui.submitted.hitPath == firstPath, "Unchanged hit paths were not retained");
		ui.pointerLeave();
		check(probe.events.indexOf("leave") >= 0, "Hover leave did not bubble to its ancestor");
		probe.alternate = true;
		ui.submit(probe, new LayoutFrame(200, 100));
		check(ui.submitted.hitPath == null, "A replaced node kept an old hit path alive");
		ui.releaseRetained();
		check(ui.submitted.hitPath == null, "Releasing the tree retained its hit path");
		ui.submit(probe, new LayoutFrame(200, 100));
		ui.pointerMove(10, 10);
		check(ui.submitted.hitPath != null && ui.submitted.hitPath != firstPath,
			"A rebuilt tree reused nodes from its old hit path");
		ui.dispose();
	}

	static function editedComposite(fonts:FontCollection):Void {
		var ui = new UiContext(null, fonts), gauge = new EditedGauge("gauge");
		var view:View = new TrackedScope("edited-composite",
			() -> new Column("edited-column", [new KeyedView("gauge", gauge)])),
			frame = new LayoutFrame(200, 100);
		var build = () -> view;
		var root = ui.submit(new KeyedRoot("edited-composite", build), frame);
		var label = gauge.label(root);
		gauge.offset = 20;
		@:privateAccess ui.buildContext.recordPrior(label);
		var labelStyle = label.layout.style;
		labelStyle.transform = haxeon.ui.Transform2D.identity().translated(0, -gauge.offset);
		label.layout.style = labelStyle;
		// The component runs again in the same frame as the announced edit to its child.
		gauge.level.value = 2;
		ui.submit(new KeyedRoot("edited-composite", build), frame);
		check(ui.verifyRetention(frame) == null, "A recorded child edit was lost when its component ran again");
		ui.dispose();
	}

	public static function checkRestyleInPlace():Void {
		inlineAxisSnapshots();
		inlineLocalSnapshots();
		scoped var runtime = Runtime.start();
		var fonts = FontCollection.create();
		fonts.addDefaultFonts();
		buttonIdentityOwnership(fonts);
		hoverRouting(fonts);
		tabsAndPopup(fonts);
		editedComposite(fonts);
		verifyMode(fonts);
		verifyPointerFlags(fonts);
		verifyDisabledFocus(fonts);
		resolvedList(fonts);
		buildFeedbackFocus(fonts);
		textField(fonts);
		submittedIndex(fonts);
		motion(fonts);
		run(fonts,
			"buttons",
			false,
			false,
			1,
			[
				{action: "move", key: "one"},
				{action: "move", key: "two"},
				{action: "move", key: "decorated"},
				{action: "down", key: "decorated"},
				{action: "up", key: "decorated"},
				{action: "move", key: "one"},
				{action: "down", key: "one"},
				{action: "move", key: "two"},
				{action: "up", key: "two"},
				{action: "move", key: "decorated"},
				{action: "away", key: "one"},
				{action: "move", key: "two"},
				{action: "down", key: "two"},
				{action: "up", key: "two"},
			]);
		// The scrollbar fades in on hover, waits, and fades out once the pointer leaves: every frame of it must match.
		var wait = {action: "wait", key: "one"};
		run(fonts,
			"scrolling",
			true,
			false,
			1,
			[
				{action: "move", key: "one"},
				wait,
				wait,
				wait,
				wait,
				{action: "move", key: "two"},
				wait,
				{action: "down", key: "two"},
				{action: "up", key: "two"},
				wait,
				{action: "away", key: "one"},
				wait,
				wait,
				wait,
				wait,
				wait,
				wait,
				wait,
				wait,
				wait,
				{action: "move", key: "one"},
				wait,
				wait,
			]);
		// Icon buttons, checkboxes, switches and radio options follow hover and press without rebuilding the panel. Pressing and
		// releasing elsewhere activates nothing, and the clicks change nothing the panel reads (the decorated checkbox's
		// caller keeps it off), so it builds once. The group's keyed options and the disabled option are covered as well.
		run(fonts,
			"controls",
			false,
			true,
			1,
			[
				{action: "move", key: "icon"},
				{action: "move", key: "check"},
				{action: "move", key: "toggle"},
				{action: "move", key: "radio"},
				{action: "move", key: "alpha"},
				{action: "move", key: "beta"},
				{action: "move", key: "disabled"},
				{action: "move", key: "decorated-icon"},
				{action: "down", key: "decorated-icon"},
				{action: "release", key: "decorated-icon"},
				{action: "move", key: "decorated-check"},
				{action: "down", key: "decorated-check"},
				{action: "release", key: "decorated-check"},
				{action: "move", key: "decorated-radio"},
				{action: "down", key: "decorated-radio"},
				{action: "release", key: "decorated-radio"},
				{action: "move", key: "check"},
				{action: "down", key: "check"},
				{action: "release", key: "check"},
				{action: "move", key: "toggle"},
				{action: "down", key: "toggle"},
				{action: "release", key: "toggle"},
				{action: "move", key: "beta"},
				{action: "down", key: "beta"},
				{action: "release", key: "beta"},
				{action: "away", key: "icon"},
				{action: "move", key: "icon"},
				{action: "down", key: "icon"},
				{action: "up", key: "icon"},
				{action: "move", key: "radio"},
				{action: "down", key: "radio"},
				{action: "up", key: "radio"},
				{action: "move", key: "decorated-icon"},
				{action: "down", key: "decorated-icon"},
				{action: "up", key: "decorated-icon"},
				{action: "move", key: "decorated-radio"},
				{action: "down", key: "decorated-radio"},
				{action: "up", key: "decorated-radio"},
				{action: "move", key: "decorated-check"},
				{action: "down", key: "decorated-check"},
				{action: "up", key: "decorated-check"},
			]);
		// The frame comparison and local style resolution name LayoutStyle fields by hand; each must name every one.
		check(RenderNode.styleFieldsClassified(),
			"A LayoutStyle field is in no invalidation group of the frame comparison");
		check(haxeon.ui.style.StyleResolver.localFieldsHandled == LayoutStyle.valueFields,
			"A LayoutStyle field has no style property in local style resolution");
		// A node's resolved style holds every field a widget's style can set, and nothing more.
		check(haxeon.Diff.all<haxeon.ui.NodeStyle>() == LayoutStyle.valueFields,
			"NodeStyle and LayoutStyle no longer have the same fields");
		var style = new LayoutStyle();
		style.padding = new haxeon.ui.Insets(1.0, 2.0, 3.0, 4.0);
		var copied = style;
		var styleFingerprint = haxeon.Diff.fingerprint(style);
		check(haxeon.Diff.mask(copied, style) == 0 && styleFingerprint == haxeon.Diff.fingerprint(copied),
			"A copied LayoutStyle is not equal to its source");
		var resolver = new haxeon.ui.style.StyleResolver();
		var target = new haxeon.ui.style.StyleTarget(TestStyles.BoxType, "snapshot-content");
		resolver.resolve(target, null, null, null, style);
		resolver.resolve(target, null, null, null, copied);
		check(resolver.cacheMisses == 1 && resolver.cacheHits == 1,
			"Equal LayoutStyle snapshots must share the style cache despite different identities");
		copied.childGap = 17.0;
		check(style.childGap == 0.0, "A copied LayoutStyle shares fields with its source");
		check(styleFingerprint != haxeon.Diff.fingerprint(copied),
			"LayoutStyle cache fingerprint ignored a changed field");
		structuralValues();
		fonts.dispose();
		runtime.dispose();
	}
}

@:test function styleCacheTransitions():Void
	RestyleInPlaceTests.checkStyleCacheTransitions();

@:test function styleCacheEviction():Void
	RestyleInPlaceTests.checkStyleCacheEviction();

// Starts a NativeKit runtime; a Wasm test run has no native libraries.
#if !wasm
@:test function restyleInPlace():Void
	RestyleInPlaceTests.checkRestyleInPlace();
#end
