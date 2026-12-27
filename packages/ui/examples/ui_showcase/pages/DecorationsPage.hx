package pages;

import UiExplorer;
import haxeon.ui.Canvas;
import haxeon.ui.Color;
import haxeon.ui.CornerRadii;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Rect;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Shared;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.Decoration;
import haxeon.ui.style.StyleSheet;
import haxeon.ui.style.StyleType;
import haxeon.ui.style.StyleValue;
import haxeon.ui.widgets.CanvasView;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Slider;
import haxeon.ui.widgets.controls.Toggle;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.layout.ScopedStyleSheet;

/** Showcase for first-class, stylesheet-driven post-layout decorations. */
class DecorationsPage {
	/** Registers the page examples as ordinary application style rules. */
	public static function installStyles(explorer:UiExplorer):Void {
		explorer.context.buildContext.styleSheet.rule(StyleSelector.id("decorations-card"), [
			StyleValue.decorations(DecorationChain.of([
				ShadowDecoration(Color.rgba(0.04, 0.08, 0.16, 0.34), 0.0, 5.0, 10.0, 0.0),
				BackgroundDecoration(Color.rgba(0.97, 0.98, 1.0, 1.0)),
				BorderDecoration(Color.rgba(0.73, 0.80, 0.91, 1.0), 1.0)
			]))
		]);
		explorer.context.buildContext.styleSheet.rule(StyleSelector.id("decorations-gradient"), [
			StyleValue.decorations(DecorationChain.of([
				GradientDecoration(Color.rgba(0.10, 0.42, 0.84, 1.0),
					Color.rgba(0.12, 0.72, 0.56, 1.0)),
				BorderDecoration(Color.rgba(0.68, 0.88, 1.0, 0.82), 2.0)
			]))
		]);
		explorer.context.buildContext.styleSheet.rule(StyleSelector.id("decorations-image"), [
			StyleValue.decorations(DecorationChain.of([
				ImageDecoration(explorer.demoImage),
				BorderDecoration(Color.rgba(1.0, 1.0, 1.0, 0.72), 2.0)
			]))
		]);
		explorer.context.buildContext.styleSheet.rule(StyleSelector.id("decorations-nine-slice"), [
			StyleValue.decorations(DecorationChain.of([
				ShadowDecoration(Color.rgba(0.03, 0.07, 0.14, 0.28), 0.0, 3.0, 6.0, 0.0),
				NineSliceDecoration(explorer.demoNineSliceImage, 10.0, 10.0, 10.0, 10.0)
			]))
		]);
	}

	public static function build(explorer:UiExplorer, items:Array<Keyed>):Void {
		explorer.pageHeading(items, "Decorations",
			"Compose geometry and image decoration values through the same stylesheet cascade as every other visual property.");
		items.push(explorer.keyed("decorations-playground", DecorationsPlayground(explorer)));

		items.push(explorer.keyed("decorations-basic", explorer.panel("decorations-basic-panel", [
			explorer.keyed("heading", explorer.heading("Geometry and color")),
			explorer.keyed("copy",
				explorer.caption("Each preview uses a normal CanvasView. The stylesheet supplies its decoration chain before the small content painter runs.")),
			explorer.keyed("samples", Row([
				explorer.keyed("card", sample(explorer, "decorations-card", "Background + border + shadow",
					"Three ordered decorations form a reusable surface.")),
				explorer.keyed("gradient", sample(explorer, "decorations-gradient", "GPU gradient + border",
					"The gradient is one native paint operation, not a band approximation."))
			], explorer.rowStyle(12.0)))
		])));

		items.push(explorer.keyed("decorations-assets", explorer.panel("decorations-assets-panel", [
			explorer.keyed("heading", explorer.heading("Images and scalable frames")),
			explorer.keyed("copy",
				explorer.caption("Image-backed decorations share the same value and cascade contract. Nine-slice preserves its corners while the center stretches with the resolved geometry.")),
			explorer.keyed("samples", Row([
				explorer.keyed("image", sample(explorer, "decorations-image", "Image decoration",
					"A decoded image fills the resolved bounds.")),
				explorer.keyed("nine-slice", sample(explorer, "decorations-nine-slice", "Nine-slice decoration",
					"Edge insets remain stable as the preview resizes."))
			], explorer.rowStyle(12.0)))
		])));
	}

	static function sample(explorer:UiExplorer, key:String, title:String,
			caption:String):Column {
		var style = explorer.panelStyle();
		style.width = LayoutAxis.grow();
		style.padding = Insets(12.0, 12.0, 12.0, 12.0);
		style.childGap = 8.0;
		return Column([
			explorer.keyed("title", explorer.label(title)),
			explorer.keyed("preview", preview(explorer, key, caption)),
			explorer.keyed("caption", explorer.caption(caption)),
			explorer.keyed("inspect", explorer.caption("Inspect: " + key))
		], style);
	}

	@:allow(pages.DecorationsPlayground)
	static function preview(explorer:UiExplorer, key:String, label:String, radius:Float = 0.0):CanvasView {
		var style = LayoutStyle {
			width = LayoutAxis.stretch(),
			height = LayoutAxis.fixed(126.0),
			clipToParent = false
		};
		if (radius > 0.0) {
			style.radius = CornerRadii.all(radius);
		}
		return CanvasView((canvas:Canvas, geometry) -> {
			var inset = 18.0;
			var width = (geometry.width - inset * 2.0).max(30.0);
			var height = (geometry.height - inset * 2.0).max(24.0);
			canvas.fillRoundedRect(Rect(inset + width * 0.08, inset + height * 0.18,
				width * 0.84, height * 0.18), 4.0,
				Color.rgba(1.0, 0.88, 0.34, 0.92));
			canvas.fillRoundedRect(Rect(inset + width * 0.28, inset + height * 0.48,
				width * 0.56, height * 0.24), 4.0,
				Color.rgba(0.08, 0.15, 0.28, 0.78));
			canvas.fillRoundedRect(Rect(inset + width * 0.06, inset + height * 0.72,
				width * 0.26, height * 0.12), 3.0,
				Color.rgba(1.0, 1.0, 1.0, 0.84));
		}, style, label, styleId: key);
	}
}

private class DecorationsPlaygroundState implements Observable {
	public var cornerRadius:Float = 12.0;
	public var borderWidth:Float = 2.0;
	public var shadowEnabled:Bool = true;
	public var shadowBlur:Float = 14.0;
	public var shadowOffsetY:Float = 8.0;
	public var useGradient:Bool = true;

	public function new() {}
}

private struct DecorationsPlayground implements Stateful<DecorationsPlaygroundState> implements Equatable {
	public static final Kind = StyleType("decorations-playground");

	final explorer:Shared<UiExplorer>;

	public function new(explorer:UiExplorer)
		this.explorer = Shared(explorer);

	public function kind():StyleType
		return Kind;

	public function createState(context:BuildContext):DecorationsPlaygroundState
		return DecorationsPlaygroundState();

	public function body(context:BuildContext, state:DecorationsPlaygroundState):ViewRoot {
		var app = explorer.value;
		var decorations:Array<Decoration> = [];
		if (state.shadowEnabled && (state.shadowBlur > 0.0 || state.shadowOffsetY > 0.0)) {
			decorations.push(ShadowDecoration(app.state.lightTheme ? Color.rgba(0.02, 0.06, 0.14,
				0.42) : Color.rgba(0.0, 0.0, 0.0, 0.78),
				0.0, state.shadowOffsetY, state.shadowBlur, 0.0));
		}
		if (state.useGradient) {
			decorations.push(GradientDecoration(Color.rgba(0.10, 0.42, 0.84, 1.0),
				Color.rgba(0.12, 0.72, 0.56, 1.0)));
		}
		else {
			decorations.push(BackgroundDecoration(app.state.lightTheme
				? Color.rgba(0.95, 0.97, 1.0, 1.0) : Color.rgba(0.13, 0.19, 0.29, 1.0)));
		}
		if (state.borderWidth > 0.0) {
			decorations.push(BorderDecoration(state.useGradient
				? Color.rgba(0.74, 0.90, 1.0, 0.88) : Color.rgba(0.45, 0.58, 0.78, 0.95),
				state.borderWidth));
		}

		var sheet = StyleSheet("decorations-live");
		sheet.rule(StyleSelector.id("decorations-live-preview"), [
			StyleValue.decorations(DecorationChain.of(decorations))
		]);

		var sliderStyle = LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.fixed(30.0)};
		var colStyle = LayoutStyle {width = LayoutAxis.fixed(300.0), height = LayoutAxis.fit(), childGap = 6.0};
		var previewColumnStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			childGap = 10.0
		};
		var stageStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			padding = Insets(24.0, 24.0, 24.0, 32.0),
			background = app.state.lightTheme
				? Color.rgba(0.93, 0.95, 0.98, 1.0) : Color.rgba(0.16, 0.20, 0.28, 1.0),
			radius = CornerRadii.all(8.0)
		};

		var controlsColumn =
			Column([app.keyed("radius-label", app.caption('Corner radius · ${state.cornerRadius.toInt()} px')),
			app.keyed("radius-slider", Slider("Corner radius", state.cornerRadius, 0.0, 28.0, 1.0, value -> {
				state.cornerRadius = value;
			}, sliderStyle)),
				app.keyed("border-label", app.caption('Border width · ${state.borderWidth.toInt()} px')),
				app.keyed("border-slider", Slider("Border width", state.borderWidth, 0.0, 6.0, 1.0, value -> {
			state.borderWidth = value;
		}, sliderStyle)),
			app.keyed("blur-label", app.caption('Shadow blur · ${state.shadowBlur.toInt()} px')),
			app.keyed("blur-slider", Slider("Shadow blur", state.shadowBlur, 0.0, 24.0, 1.0, value -> {
			state.shadowBlur = value;
		}, sliderStyle)),
			app.keyed("offset-label", app.caption('Shadow offset Y · ${state.shadowOffsetY.toInt()} px')),
			app.keyed("offset-slider", Slider("Shadow offset Y", state.shadowOffsetY, 0.0, 16.0, 1.0, value -> {
			state.shadowOffsetY = value;
		}, sliderStyle)),
			app.keyed("toggles", Row([app.keyed("shadow-toggle", Toggle("Shadow", state.shadowEnabled, value -> {
				state.shadowEnabled = value;
			})),
				app.keyed("gradient-toggle", Toggle("Gradient", state.useGradient, value -> {
			state.useGradient = value;
		}))], app.rowStyle(12.0))),
			app.keyed("actions", Row([app.keyed("reset", app.button("Reset", "decorations-reset", () -> {
			state.cornerRadius = 12.0;
			state.borderWidth = 2.0;
			state.shadowEnabled = true;
			state.shadowBlur = 14.0;
			state.shadowOffsetY = 8.0;
			state.useGradient = true;
		}))], app.rowStyle(12.0)))], colStyle);

		var livePreview = Column([
			app.keyed("stage", Column([
				app.keyed("live-card", ScopedStyleSheet(sheet,
					DecorationsPage.preview(app, "decorations-live-preview",
					"Interactive decoration chain preview", state.cornerRadius)))
			], stageStyle)),
			app.keyed("summary",
				app.caption('radius=${state.cornerRadius.toInt()}px · border=${state.borderWidth.toInt()}px · shadow=${state.shadowEnabled ? '(0, ${state.shadowOffsetY.toInt()}, ${state.shadowBlur.toInt()})' : "off"}'))
		], previewColumnStyle);

		return app.panel("decorations-playground-panel", [
			app.keyed("heading", app.heading("Interactive decoration playground")),
			app.keyed("copy",
				app.caption("Adjust corner radius, border thickness, shadow geometry, and fill mode live via a scoped stylesheet.")),
			app.keyed("content", Row([
				app.keyed("controls", controlsColumn),
				app.keyed("preview", livePreview)
			], app.rowStyle(16.0)))
		]).build(context);
	}
}
