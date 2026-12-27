package pages;

import UiExplorer;
import haxeon.ui.Canvas;
import haxeon.ui.Color;
import haxeon.ui.CornerRadii;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Paint;
import haxeon.ui.Rect;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Shared;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.EffectChain;
import haxeon.ui.style.Mask;
import haxeon.ui.style.StyleSheet;
import haxeon.ui.style.StyleType;
import haxeon.ui.style.StyleValue;
import haxeon.ui.style.VisualEffect;
import haxeon.ui.widgets.CanvasView;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Slider;
import haxeon.ui.widgets.controls.Toggle;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.layout.ScopedStyleSheet;

/** Showcase for post-layout effects and their stylesheet-facing contracts. */
class EffectsPage {
	/** Installs the examples as ordinary application stylesheet declarations. */
	public static function installStyles(explorer:UiExplorer):Void {
		explorer.context.buildContext.styleSheet.rule(StyleSelector.id("effects-blur"), [
			StyleValue.effects(EffectChain.of([BlurEffect(5.0)]))
		]);
		explorer.context.buildContext.styleSheet.rule(StyleSelector.id("effects-color"), [
			StyleValue.effects(EffectChain.of([
				ColorFactorEffect.brightness(1.12),
				ColorFactorEffect.contrast(1.18),
				ColorFactorEffect.saturate(1.35),
				HueRotateEffect(10.0)
			]))
		]);
		explorer.context.buildContext.styleSheet.rule(StyleSelector.id("effects-shadow"), [
			StyleValue.effects(EffectChain.of([
				DropShadowEffect(0.0, 8.0, 7.0, Color.rgba(0.02, 0.06, 0.14, 0.55))
			]))
		]);
		explorer.context.buildContext.styleSheet.rule(StyleSelector.id("effects-mask"), [
			StyleValue.effects(EffectChain.of([
				DropShadowEffect(0.0, 4.0, 4.0, Color.rgba(0.05, 0.10, 0.20, 0.35))
			])),
			StyleValue.mask(Mask.linearGradient(0.0, 0.0, 1.0, 1.0, 0.28, 1.0))
		]);
	}

	public static function build(explorer:UiExplorer, items:Array<Keyed>):Void {
		explorer.pageHeading(items, "Effects",
			"Compose blur, color matrix, shadow, opacity, and mask passes through the Haxeon stylesheet.");
		items.push(explorer.keyed("effects-playground", EffectsPlayground(explorer)));

		items.push(explorer.keyed("effects-basic", explorer.panel("effects-basic-panel", [
			explorer.keyed("heading", explorer.heading("Foreground effects")),
			explorer.keyed("copy", explorer.caption("These passes process the preview's rendered pixels in order.")),
			explorer.keyed("samples", Row([
				explorer.keyed("blur", sample(explorer, "effects-blur", "Blur", "blur(5)",
					"Softens the entire rendered source.")),
				explorer.keyed("color",
					sample(explorer, "effects-color", "Color matrix", "brightness · contrast · saturate · hue",
					"Color adjustments collapse into one compositor matrix.")),
				explorer.keyed("shadow", sample(explorer, "effects-shadow", "Drop shadow", "drop-shadow(0, 8, 7)",
					"Preserves the source while expanding its ink overflow."))
			], explorer.rowStyle(12.0)))
		])));

		items.push(explorer.keyed("effects-composition", explorer.panel("effects-composition-panel", [
			explorer.keyed("heading", explorer.heading("Masks and alpha composition")),
			explorer.keyed("copy",
				explorer.caption("Masks constrain source alpha while retaining downstream shadow and compositor passes.")),
			explorer.keyed("samples", Row([
				explorer.keyed("mask", sample(explorer, "effects-mask", "Gradient mask", "mask(linear-gradient)",
					"The source fades toward one edge while retaining its shadow."))
			], explorer.rowStyle(12.0)))
		])));
	}

	static function sample(explorer:UiExplorer, key:String, title:String,
			description:String, caption:String):Column {
		var style = explorer.panelStyle();
		style.width = LayoutAxis.grow();
		style.padding = Insets(12.0, 12.0, 12.0, 12.0);
		style.childGap = 8.0;
		return Column([
			explorer.keyed("title", explorer.label(title)),
			explorer.keyed("preview", preview(explorer, key, caption)),
			explorer.keyed("description", explorer.caption(description)),
			explorer.keyed("inspect", explorer.caption("Inspect: " + key))
		], style);
	}

	@:allow(pages.EffectsPlayground)
	static function preview(explorer:UiExplorer, key:String, caption:String):CanvasView {
		var style = LayoutStyle {
			width = LayoutAxis.stretch(),
			height = LayoutAxis.fixed(132.0),
			clipToParent = true
		};
		return CanvasView((canvas:Canvas, geometry) -> {
			var background = explorer.state.lightTheme
				? UiExplorer.color(0.91, 0.94, 0.99) : UiExplorer.color(0.07, 0.10, 0.16);
			canvas.fillRoundedRect(Rect(0.0, 0.0, geometry.width, geometry.height), 10.0, background);
			var inset = 18.0;
			var width = (geometry.width - inset * 2.0).max(32.0);
			var height = (geometry.height - inset * 2.0).max(28.0);
			var base = Rect(inset, inset, width, height);
			canvas.fillLinearGradientRect(base, base.x, base.y, base.x + base.width, base.y + base.height, [
				GradientStop(0.0, Color.rgba(0.12, 0.42, 0.84, 1.0)),
				GradientStop(0.52, Color.rgba(0.16, 0.72, 0.55, 1.0)),
				GradientStop(1.0, Color.rgba(0.84, 0.30, 0.55, 1.0))
			]);
			canvas.fillRectIfPositive(Rect(base.x + width * 0.16, base.y + height * 0.24,
				width * 0.62, height * 0.18), Color.rgba(1.0, 0.88, 0.34, 0.92));
			canvas.fillRectIfPositive(Rect(base.x + width * 0.38, base.y + height * 0.52,
				width * 0.44, height * 0.24), Color.rgba(0.10, 0.17, 0.32, 0.76));
			canvas.fillRectIfPositive(Rect(base.x + width * 0.08, base.y + height * 0.72,
				width * 0.28, height * 0.12), Color.rgba(1.0, 1.0, 1.0, 0.82));
		}, style, caption, styleId: key);
	}
}

private class EffectsPlaygroundState implements Observable {
	public var blurRadius:Float = 0.0;
	public var saturation:Float = 1.2;
	public var brightness:Float = 1.05;
	public var opacity:Float = 1.0;
	public var dropShadow:Bool = true;
	public var gradientMask:Bool = false;

	public function new() {}
}

private struct EffectsPlayground implements Stateful<EffectsPlaygroundState> implements Equatable {
	public static final Kind = StyleType("effects-playground");

	final explorer:Shared<UiExplorer>;

	public function new(explorer:UiExplorer)
		this.explorer = Shared(explorer);

	public function kind():StyleType
		return Kind;

	public function createState(context:BuildContext):EffectsPlaygroundState
		return EffectsPlaygroundState();

	public function body(context:BuildContext, state:EffectsPlaygroundState):ViewRoot {
		var app = explorer.value;
		var effects:Array<VisualEffect> = [];
		if (state.blurRadius > 0.0)
			effects.push(BlurEffect(state.blurRadius));
		if ((state.brightness - 1.0).abs() > 0.005)
			effects.push(ColorFactorEffect.brightness(state.brightness));
		if ((state.saturation - 1.0).abs() > 0.005)
			effects.push(ColorFactorEffect.saturate(state.saturation));
		if (state.dropShadow) {
			effects.push(DropShadowEffect(0.0, 8.0, 10.0,
				app.state.lightTheme ? Color.rgba(0.02, 0.06, 0.14, 0.50) : Color.rgba(0.0, 0.0, 0.0, 0.80)));
		}

		var declarations:Array<StyleValue> = [
			StyleValue.opacity(state.opacity),
			StyleValue.effects(EffectChain.of(effects))
		];
		if (state.gradientMask)
			declarations.push(StyleValue.mask(Mask.linearGradient(0.0, 0.0, 1.0, 1.0, 0.25, 1.0)));

		var sheet = StyleSheet("effects-live");
		sheet.rule(StyleSelector.id("effects-live-preview"), declarations);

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
			Column([app.keyed("blur-label", app.caption('Blur radius · ${state.blurRadius.toInt()} px')),
			app.keyed("blur-slider", Slider("Blur radius", state.blurRadius, 0.0, 12.0, 1.0, value -> {
				state.blurRadius = value;
			}, sliderStyle)),
				app.keyed("sat-label", app.caption('Saturation · ${(state.saturation * 100).toInt()}%')),
				app.keyed("sat-slider", Slider("Saturation", state.saturation, 0.0, 2.0, 0.05, value -> {
			state.saturation = value;
		}, sliderStyle)),
			app.keyed("bright-label", app.caption('Brightness · ${(state.brightness * 100).toInt()}%')),
			app.keyed("bright-slider", Slider("Brightness", state.brightness, 0.6, 1.6, 0.05, value -> {
			state.brightness = value;
		}, sliderStyle)),
			app.keyed("opacity-label", app.caption('Opacity · ${(state.opacity * 100).toInt()}%')),
			app.keyed("opacity-slider", Slider("Opacity", state.opacity, 0.2, 1.0, 0.05, value -> {
			state.opacity = value;
		}, sliderStyle)),
			app.keyed("toggles", Row([app.keyed("shadow-toggle", Toggle("Drop shadow", state.dropShadow, value -> {
				state.dropShadow = value;
			})),
				app.keyed("mask-toggle", Toggle("Gradient mask", state.gradientMask, value -> {
			state.gradientMask = value;
		}))], app.rowStyle(12.0))),
			app.keyed("actions", Row([app.keyed("reset", app.button("Reset", "effects-reset", () -> {
			state.blurRadius = 0.0;
			state.saturation = 1.2;
			state.brightness = 1.05;
			state.opacity = 1.0;
			state.dropShadow = true;
			state.gradientMask = false;
		}))], app.rowStyle(12.0)))], colStyle);

		var livePreview = Column([
			app.keyed("stage", Column([
				app.keyed("live-card", ScopedStyleSheet(sheet,
					EffectsPage.preview(app, "effects-live-preview",
					"Interactive visual effect chain preview")))
			], stageStyle)),
			app.keyed("summary",
				app.caption('blur=${state.blurRadius.toInt()}px · sat=${(state.saturation * 100).toInt()}% · opacity=${(state.opacity * 100).toInt()}% · passes=${effects.length}'))
		], previewColumnStyle);

		return app.panel("effects-playground-panel", [
			app.keyed("heading", app.heading("Interactive effect playground")),
			app.keyed("copy",
				app.caption("Tune blur, color matrix factors, opacity, shadow, and gradient masking live through a scoped stylesheet.")),
			app.keyed("content", Row([
				app.keyed("controls", controlsColumn),
				app.keyed("preview", livePreview)
			], app.rowStyle(16.0)))
		]).build(context);
	}
}
