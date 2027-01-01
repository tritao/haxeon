import haxeon.ui.Color;
import haxeon.ui.FontCollection;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutStyle;
import haxeon.ui.TextStyle;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent.UiModifier;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.testing.UiLayoutAudit;
import haxeon.ui.testing.UiTestDriver;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Select;
import haxeon.ui.widgets.layout.Box;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.layout.Spacer;
import haxeon.ui.widgets.layout.Stack;
import haxeon.ui.widgets.overlays.Dialog;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.text.MiddleEllipsisText;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.TextField;
import std.reactive.Signal;
import std.test.Expect;

#if !wasm
private class RecordingObserver implements UiDriverObserver {
	public final events:Array<String> = [];

	public function new() {}

	public function onPointerGlide(targetX:Float, targetY:Float):Void
		events.push("glide");

	public function onClickComplete(x:Float, y:Float, actionLabel:String, clickStyle:Int):Void
		events.push('click:$clickStyle:$actionLabel');

	public function onKeyPress(key:UiKey, modifiers:UiModifier, actionLabel:String):Void
		events.push('key:$actionLabel');

	public function onActionComplete(actionLabel:String, kind:String):Void
		events.push('$kind:$actionLabel');
}

function fixedBox(width:Float, height:Float):LayoutStyle
	return new LayoutStyle {width = LayoutAxis.fixed(width), height = LayoutAxis.fixed(height)};

function auditView(fonts:FontCollection, view:View, width:Float = 400.0, height:Float = 300.0):UiAuditReport {
	var ui = new UiContext(null, fonts);
	defer ui.dispose();
	var frame = new LayoutFrame(width, height);
	return UiLayoutAudit.inspect(ui.submit(view, frame), frame, fonts);
}

@:test function layoutAuditDetectsAllCoreRules():Void {
	var fonts = FontCollection.create();
	defer fonts.dispose();
	fonts.add(TestFiles.TEXT_FONT);

	var faintStyle = fixedBox(140.0, 24.0);
	faintStyle.background = Color.rgba(1.0, 1.0, 1.0, 1.0);
	var broken = auditView(fonts, new Stack([
		new StackChild("unnamed", new Button("", fixedBox(60.0, 24.0)), 10.0, 10.0),
		new StackChild("away", new Button("Away", fixedBox(60.0, 24.0)), 500.0, 10.0, 0, null, null, false),
		new StackChild("flat", new Button("Flat", fixedBox(60.0, 0.0)), 10.0, 50.0),
		new StackChild("text", new Text("Much too long for its box", fixedBox(40.0, 20.0), null,
			TextStyleOverride.paragraph(TextWrap.None)), 10.0, 80.0),
		new StackChild("first", new Button("Same", fixedBox(60.0, 24.0)), 10.0, 120.0),
		new StackChild("second", new Button("Same", fixedBox(60.0, 24.0)), 100.0, 120.0),
		new StackChild("faint", new Text("Hard to read", faintStyle, Color.rgba(0.82, 0.82, 0.82, 1.0)), 10.0, 160.0)
	]));

	for (rule in [
		UiRule.UnlabeledControl,
		UiRule.OffscreenControl,
		UiRule.ZeroSizeControl,
		UiRule.DuplicateLabel,
		UiRule.LowContrast
	]) {
		if (broken.count(rule) != 1)
			return Expect.fail(UiLayoutAudit.ruleName(rule) + " expected 1 in: " + broken.format());
	}
	var overflows = [
		for (finding in broken.findings)
			if (finding.rule == UiRule.TextOverflow && finding.subject == 'text "Much too long for its box"') finding
	];
	if (overflows.length != 1) return Expect.fail("text-overflow expected 1 in: " + broken.format());

	var sound = auditView(fonts, new Column([
		new Keyed("title", new Text("Title")),
		new Keyed("save", new Button("Save", fixedBox(80.0, 28.0))),
		new Keyed("open", new Button("Open", fixedBox(80.0, 28.0)))
	]));
	Expect.equal(sound.controls, 2);
	if (sound.findings.length != 0) return Expect.fail("expected clean report, got: " + sound.format());
}

@:test function layoutAuditModalScopingAndScrollExemption():Void {
	var fonts = FontCollection.create();
	defer fonts.dispose();
	fonts.add(TestFiles.TEXT_FONT);

	var scrolled = auditView(fonts, new ScrollView(new Column([
		new Keyed("top", new Button("Top", fixedBox(100.0, 28.0))),
		new Keyed("gap", new Spacer(LayoutAxis.fixed(100.0), LayoutAxis.fixed(280.0))),
		new Keyed("bottom", new Button("Bottom", fixedBox(100.0, 28.0)))
	]),
		fixedBox(140.0, 100.0)));
	if (scrolled.count(UiRule.OffscreenControl) != 0)
		return Expect.fail("scroll child flagged offscreen: " + scrolled.format());

	var modalBody = new Column([
		new Keyed("ok", new Button("OK", fixedBox(80.0, 28.0)))
	]);
	var withModal = auditView(fonts, new Stack([
		new StackChild("bg1", new Button("Dup", fixedBox(60.0, 24.0)), 10.0, 10.0),
		new StackChild("bg2", new Button("Dup", fixedBox(60.0, 24.0)), 90.0, 10.0),
		new StackChild("dialog", new Dialog("Confirm", modalBody, () -> {}, 200.0), 40.0, 40.0)
	]));
	if (withModal.count(UiRule.DuplicateLabel) != 0)
		return Expect.fail("modal should scope audit away from background duplicates: " + withModal.format());
	Expect.equal(withModal.findings.length, 0);
}

@:test function layoutAuditWrappedFormLabelAtDesktopWidth():Void {
	var fonts = FontCollection.create();
	defer fonts.dispose();
	fonts.add(TestFiles.TEXT_FONT);

	var makeRow = (labelWidth:Float, labelHeight:Float) -> {
		return new Row([
			new Keyed("label", new Text("Hole diameter", fixedBox(labelWidth, labelHeight))),
			new Keyed("input", new TextField("10", null, fixedBox(100.0, 28.0), "Hole diameter"))
		], fixedBox(280.0, 60.0), "row");
	};

	var crampedDesktop = auditView(fonts, makeRow(48.0, 48.0), 1400.0, 800.0);
	if (crampedDesktop.count(UiRule.WrappedFormLabel) != 1)
		return Expect.fail("expected wrapped-form-label at 1400x800: " + crampedDesktop.format());

	var crampedNarrow = auditView(fonts, makeRow(48.0, 48.0), 900.0, 720.0);
	if (crampedNarrow.count(UiRule.WrappedFormLabel) != 0)
		return Expect.fail("wrapped-form-label should be silent below 1280px: " + crampedNarrow.format());

	var spaciousDesktop = auditView(fonts, makeRow(140.0, 24.0), 1400.0, 800.0);
	if (spaciousDesktop.count(UiRule.WrappedFormLabel) != 0)
		return Expect.fail("spacious label should not trigger wrapped-form-label: " + spaciousDesktop.format());
}

@:test function layoutAuditEllipsisAccounting():Void {
	var fonts = FontCollection.create();
	defer fonts.dispose();
	fonts.add(TestFiles.TEXT_FONT);

	var ellipsized = auditView(fonts, new Box(LayoutAxis.fixed(90.0),
		LayoutAxis.fixed(24.0),
		Color.rgba(1.0, 1.0, 1.0, 1.0),
		0.0,
		new MiddleEllipsisText("A very long heading that truncates cleanly", false)));
	if (ellipsized.count(UiRule.TextOverflow) != 0)
		return Expect.fail("ellipsized text should not be TextOverflow: " + ellipsized.format());
	Expect.equal(ellipsized.ellipsized, 1);
}

@:test function testDriverDrivesWidgetsAndAuditsCleanlyAtTwoSizes():Void {
	var fonts = FontCollection.create();
	defer fonts.dispose();
	fonts.add(TestFiles.TEXT_FONT);

	var ui = new UiContext(null, fonts);
	defer ui.dispose();
	var frame = new LayoutFrame(1024.0, 720.0);
	var observer = new RecordingObserver();

	var name = new Signal<String>("Alpha");
	var choice = new Signal<String>("a");
	var saves = 0;
	var revealedClicks = 0;

	var options = [
		new SelectOption("a", "Apple", "a"),
		new SelectOption("b", "Banana", "b"),
		new SelectOption("c", "Cherry", "c")
	];

	var app = new TrackedScope("app", () -> {
		var scrollStyle = new LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow()
		};
		var contentStyle = new LayoutStyle {
			padding = new Insets(16.0, 16.0, 16.0, 16.0)
		};
		return new Box(LayoutAxis.grow(),
			LayoutAxis.grow(),
			Color.rgba(0.10, 0.11, 0.14, 1.0),
			0.0,
			new ScrollView(new Column([
				new Keyed("title", new Text("Widget harness")),
				new Keyed("name", new TextField(name.value, next -> name.value = next, fixedBox(220.0, 32.0), "Name")),
				new Keyed("fruit", new Select<String>(options, choice.value, next -> choice.value = next,
					fixedBox(220.0, 32.0))),
				new Keyed("save", new Button("Save", fixedBox(120.0, 32.0), () -> saves++)),
				new Keyed("gap", new Spacer(LayoutAxis.fixed(100.0), LayoutAxis.fixed(520.0))),
				new Keyed("far", new Button("Far action", fixedBox(140.0, 32.0), () -> revealedClicks++))
			], contentStyle), scrollStyle));
	});

	var driver = new UiTestDriver(ui, frame, fonts, () -> ui.submit(app, frame), observer);
	driver.settle();

	// Responsive clean audit at 1024x720.
	var wideReport = driver.audit();
	if (wideReport.findings.length != 0)
		return Expect.fail("1024x720 audit had findings: " + wideReport.format());

	// Interact with TextField, Select, and Button.
	driver.replaceText("Name", "Beta");
	Expect.equal(driver.fieldValue("Name"), "Beta");
	driver.click("Save", AccessibilityRole.Button);
	Expect.equal(saves, 1);

	driver.click("Apple", AccessibilityRole.ComboBox);
	driver.click("Banana", AccessibilityRole.ListItem);
	Expect.equal(choice.value, "b");

	// Resize to 480x360 and verify scroll-to-reveal + clean responsive audit.
	driver.resize(480.0, 360.0);
	var narrowReport = driver.audit();
	if (narrowReport.findings.length != 0)
		return Expect.fail("480x360 audit had findings: " + narrowReport.format());

	var farButton = driver.reveal("Far action", AccessibilityRole.Button);
	driver.clickNode(farButton);
	Expect.equal(revealedClicks, 1);

	if (observer.events.length == 0) return Expect.fail("expected observer events");
	var sawResize = [for (e in observer.events) if (e.startsWith("resize:")) e].length > 0;
	var sawClick = [for (e in observer.events) if (e.startsWith("click:0:")) e].length > 0;
	var sawKey = [for (e in observer.events) if (e.startsWith("key:")) e].length > 0;
	var sawType = [for (e in observer.events) if (e.startsWith("type:")) e].length > 0;
	if (!sawResize || !sawClick || !sawKey || !sawType)
		return Expect.fail("missing observer events: " + observer.events.join(", "));
}
#end
