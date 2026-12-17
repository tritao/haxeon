import haxeon.ui.Color;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleSheet;
import haxeon.ui.style.StyleSheet.StyleSelector;
import haxeon.ui.style.StyleValue;
import haxeon.ui.theme.ThemeTokens;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.ScopedStyleSheet;
import haxeon.ui.widgets.text.Text;
import std.reactive.Signal;
import std.test.Expect;

/** A component showing one text, counting its body's runs: a scope that is kept unless its context changes. */
private class Label implements Component {
	public static var runs = 0;

	final value:String;

	public function new(value:String) this.value = value;

	public function scopeKey():String return "label-" + value;

	public function inputsEqual(previous:View):Bool
		return previous is Label && (cast previous:Label).value == value;

	public function body(context:BuildContext):ViewRoot {
		runs++;
		return new Text(value).build(context);
	}
}

private class Page implements View {
	public final outer:StyleSheet;
	public var inner:StyleSheet;
	/** Read by the body, so a change builds the page again. */
	public final generation = new Signal<Int>(0);

	public function new(outer:StyleSheet, inner:StyleSheet) {
		this.outer = outer;
		this.inner = inner;
	}

	public function build(context:BuildContext):ViewRoot {
		generation.value;
		return new Column("page", [
			new KeyedView("plain", new Text("plain")),
			new KeyedView("outer", new ScopedStyleSheet(outer, new Column("outer-column", [
				new KeyedView("in-outer", new Text("in-outer")),
				new KeyedView("inner", new ScopedStyleSheet(inner, new Label("in-inner")))
			])))
		]).build(context);
	}
}

function textColor(node:RenderNode):Color return node.layout.textColor;

// Shapes text with NativeKit UI's fonts; a Wasm test run has no native libraries.
#if !wasm
/** Scoped sheets style their subtree alone, nearer scopes win, and kept bodies see a changed sheet or token. */
@:test function scopedSheets():Void {
	var fonts = FontCollection.create();
	fonts.add(TestFiles.TEXT_FONT);
	defer fonts.dispose();
	var red = Color.rgba(1.0, 0.0, 0.0, 1.0), blue = Color.rgba(0.0, 0.0, 1.0, 1.0);
	var green = Color.rgba(0.0, 1.0, 0.0, 1.0);
	var outer = new StyleSheet("Outer");
	outer.rule(StyleSelector.widget(Text.WidgetType), [StyleValue.textColor(red), StyleValue.fontSize(30.0)]);
	var inner = new StyleSheet("Inner");
	inner.rule(StyleSelector.widget(Text.WidgetType), [StyleValue.textColor(blue)]);
	var application = new StyleSheet("Application");
	application.rule(StyleSelector.widget(Text.WidgetType), [StyleValue.textColor(green)]);

	var ui = new UiContext(LayoutSession.create(), fonts);
	ui.buildContext.setStyleSheet(application);
	var frame = new LayoutFrame(400, 300);
	var page = new Page(outer, inner);
	function build():View return page;
	Label.runs = 0;
	ui.submit(new KeyedRoot("scoped", build), frame);
	var root = ui.root;
	if (root == null) return Expect.fail("check 1");
	var plain = root.children[0], inOuter = root.children[1].children[0], inInner = root.children[1].children[1];
	// Outside every scope the application's rule holds; a scope's rules win over it.
	if (textColor(plain) != green || textColor(inOuter) != red) return Expect.fail("check 2");
	// The nearer scope wins where both set a property; the outer one's other rules still apply.
	if (textColor(inInner) != blue || inInner.layout.textStyle.fontSize != 30.0) return Expect.fail("check 3");
	if (plain.layout.textStyle.fontSize == 30.0) return Expect.fail("check 4");
	if (Label.runs != 1) return Expect.fail("check 5");

	// The page built again under the same sheets keeps the component's body.
	page.generation.value++;
	ui.submit(new KeyedRoot("scoped", build), frame);
	if (Label.runs != 1) return Expect.fail("check 6");

	// A rule added to a scoped sheet shows when the subtree builds again, kept bodies included.
	inner.rule(StyleSelector.widget(Text.WidgetType), [StyleValue.fontSize(12.0)]);
	page.generation.value++;
	ui.submit(new KeyedRoot("scoped", build), frame);
	root = ui.root;
	if (root == null || Label.runs != 2 || root.children[1].children[1].layout.textStyle.fontSize != 12.0)
		return Expect.fail("check 7");

	// A token a scoped rule names restyles the subtree when it changes.
	var tokened = new StyleSheet("Tokened");
	tokened.rule(StyleSelector.widget(Text.WidgetType),
		[StyleValue.colorToken(StyleProperty.TextColor, \ThemeTokens.danger)]);
	page.inner = tokened;
	page.generation.value++;
	ui.submit(new KeyedRoot("scoped", build), frame);
	var tokens = ui.buildContext.theme.tokens;
	root = ui.root;
	if (root == null || textColor(root.children[1].children[1]) != tokens.danger) return Expect.fail("check 8");
	var runs = Label.runs;
	tokens.danger = Color.rgba(0.5, 0.25, 0.75, 1.0);
	ui.submit(new KeyedRoot("scoped", build), frame);
	root = ui.root;
	if (root == null || Label.runs != runs + 1
		|| textColor(root.children[1].children[1]) != Color.rgba(0.5, 0.25, 0.75, 1.0)) return Expect.fail("check 9");
	if (ui.verifyRetention(frame) != null) return Expect.fail("check 10");
	ui.dispose();
}
#end
