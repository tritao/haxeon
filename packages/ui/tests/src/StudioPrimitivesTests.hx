import haxeon.ui.Color;
import haxeon.ui.FontCollection;
import haxeon.ui.GridItem.GridPlacement;
import haxeon.ui.GridTemplate;
import haxeon.ui.GridTemplate.GridTrack;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutStyle.LayoutAlignmentY;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.style.StyleClass;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleSheet;
import haxeon.ui.style.StyleSheet.StyleSelector;
import haxeon.ui.style.StyleValue;
import haxeon.ui.testing.UiLayoutAudit;
import haxeon.ui.theme.Theme;
import haxeon.ui.theme.ThemeRules;
import haxeon.ui.theme.ThemeTokens;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.widgets.controls.CountBadge;
import haxeon.ui.widgets.controls.SectionHeader;
import haxeon.ui.widgets.controls.StatusBadge;
import haxeon.ui.widgets.controls.StatusBadge.StatusTone;
import haxeon.ui.widgets.layout.Card;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Grid;
import haxeon.ui.widgets.layout.GridCell;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.text.Text;
import std.test.Expect;

#if !wasm
function findFirst(root:RenderNode, pred:(RenderNode) -> Bool):Null<RenderNode> {
	var found:Null<RenderNode> = null;
	root.walk(node -> {
		if (found == null && pred(node)) found = node;
	});
	return found;
}

function hasClass(node:RenderNode, cls:StyleClass):Bool
	return node.styleClasses.indexOf(cls.name) >= 0;

function colorsClose(a:Color, b:Color):Bool
	return (a.red - b.red).abs() < 0.01 && (a.green - b.green).abs() < 0.01 && (a.blue - b.blue).abs() < 0.01
		&& (a.alpha - b.alpha).abs() < 0.01;

@:test function cardThemeRulesSelectedAndOverrides():Void {
	var fonts = FontCollection.create();
	defer fonts.dispose();
	fonts.add(TestFiles.TEXT_FONT);

	var customClass = StyleClass("custom-card");
	var overrideColor = Color.rgba(0.15, 0.25, 0.35, 1.0);
	var sheet = StyleSheet("CardTest");
	sheet.rule(StyleSelector.widget(Card.Kind).className(customClass), [StyleValue.background(overrideColor)]);

	for (theme in [Theme.light(), Theme.dark()]) {
		var tokens = theme.tokens;
		var ui = new UiContext(null, fonts, theme);
		defer ui.dispose();
		ui.setStyleSheet(sheet);

		var inputClasses = [customClass];
		var view = Column([
			Keyed("normal", Card([Keyed("t", Text("Normal"))], styleId: "c-normal")),
			Keyed("selected", Card([Keyed("t", Text("Selected"))], selected: true, styleId: "c-selected")),
			Keyed("override", Card([Keyed("t", Text("Override"))], styleId: "c-override", classes: inputClasses))
		], LayoutStyle {width = LayoutAxis.fixed(300.0)});
		inputClasses.push(StyleClass("mutated"));

		var root = ui.submit(view, LayoutFrame(400.0, 300.0));
		var normal = findFirst(root, n -> n.styleId == "c-normal");
		var selected = findFirst(root, n -> n.styleId == "c-selected");
		var overridden = findFirst(root, n -> n.styleId == "c-override");
		if (normal == null || selected == null || overridden == null) return Expect.fail("missing card nodes");

		var normalComputed = normal.computedStyle;
		var selectedComputed = selected.computedStyle;
		if (normalComputed == null || selectedComputed == null) return Expect.fail("missing computed styles");
		Expect.equal(normal.styleType ?? "", Card.Kind.name);
		Expect.that(colorsClose(normal.style.background, tokens.surfaceRaised));
		Expect.that(colorsClose(normalComputed.getColor(StyleProperty.BorderColor), tokens.border));
		Expect.equal(normalComputed.getNumber(StyleProperty.BorderWidth), 1.0);
		Expect.equal(normal.style.radius.topLeft, tokens.radiusMedium);

		Expect.that(colorsClose(selected.style.background, tokens.selection));
		Expect.that(colorsClose(selectedComputed.getColor(StyleProperty.BorderColor), tokens.accent));

		Expect.that(hasClass(overridden, customClass));
		Expect.that(!hasClass(overridden, StyleClass("mutated")));
		Expect.that(colorsClose(overridden.style.background, overrideColor));
	}

	var a = Card([Keyed("t", Text("Hi"))]);
	var b = Card([Keyed("t", Text("Hi"))]);
	var c = Card([Keyed("t", Text("Hi"))], selected: true);
	var d = Card([Keyed("t", Text("Hi"))], padding: Insets(4.0, 4.0, 4.0, 4.0));
	Expect.that(a == b);
	Expect.that(a != c);
	Expect.that(a != d);
}

@:test function sectionHeaderStaticCollapsibleCountTrailingAndTopSpace():Void {
	var fonts = FontCollection.create();
	defer fonts.dispose();
	fonts.add(TestFiles.TEXT_FONT);

	var toggled = 0;
	var theme = Theme.dark();
	var tokens = theme.tokens;
	var customClass = StyleClass("custom-section");
	var sheet = StyleSheet("SectionTest");
	var overrideColor = Color.rgba(0.22, 0.33, 0.44, 1.0);
	sheet.rule(ThemeRules.select(SectionHeader.Kind, customClass), [
		StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.accent),
		StyleValue.background(overrideColor)
	]);

	var ui = new UiContext(null, fonts, theme);
	defer ui.dispose();
	ui.setStyleSheet(sheet);

	var view = Column([
		Keyed("static", SectionHeader("TOOLS", count: 3, trailing: Text("All"), topSpace: 8.0,
			styleId: "sh-static", classes: [customClass])),
		Keyed("open", SectionHeader("Constraints", true, () -> toggled++, count: 4, trailing: Text("Edit"),
			styleId: "sh-open")),
		Keyed("closed", SectionHeader("History", false, () -> toggled++, styleId: "sh-closed"))
	], LayoutStyle {width = LayoutAxis.fixed(300.0)});

	var root = ui.submit(view, LayoutFrame(400.0, 300.0));
	var staticBar = findFirst(root, n -> n.styleId == "sh-static");
	var openBtn = findFirst(root, n -> n.styleId == "sh-open");
	var closedBtn = findFirst(root, n -> n.styleId == "sh-closed");
	if (staticBar == null || openBtn == null || closedBtn == null)
		return Expect.fail("missing section header nodes");

	Expect.equal(staticBar.styleType ?? "", SectionHeader.Kind.name);
	Expect.that(colorsClose(staticBar.style.background, overrideColor));
	Expect.that(findFirst(staticBar, n -> n.styleType == CountBadge.Kind.name) != null);
	Expect.that(findFirst(staticBar, n -> n.text == "All") != null);
	// topSpace shifts the static bar down by 8px inside its wrapper column.
	Expect.that(staticBar.globalBounds().y >= 7.9);

	Expect.that(hasClass(openBtn, SectionHeader.ButtonClass));
	Expect.that(colorsClose(openBtn.style.background, tokens.surfaceSunken));
	Expect.equal(openBtn.semantics?.label ?? "", "Constraints (4)");
	Expect.that(findFirst(openBtn, n -> n.styleType == CountBadge.Kind.name) != null);
	Expect.that(findFirst(openBtn, n -> n.text == "Edit") != null);

	Expect.equal(closedBtn.semantics?.label ?? "", "History");
	Expect.that(closedBtn.onActivate != null);
}

@:test function gridClassesAndColumnSpan():Void {
	var fonts = FontCollection.create();
	defer fonts.dispose();
	fonts.add(TestFiles.TEXT_FONT);

	var gridClass = StyleClass("studio-tool-grid");
	var sheet = StyleSheet("GridClassTest");
	var gridBg = Color.rgba(0.11, 0.12, 0.13, 1.0);
	sheet.rule(ThemeRules.select(Grid.Kind, gridClass), [StyleValue.background(gridBg)]);

	var ui = new UiContext(null, fonts, Theme.dark());
	defer ui.dispose();
	ui.setStyleSheet(sheet);

	var classes = [gridClass];
	var cellStyle = LayoutStyle {
		width = LayoutAxis.grow(0.0, 0.0, 1.0, 0.0),
		childAlignY = LayoutAlignmentY.Center,
		clipHorizontal = true
	};
	var btnStyle = LayoutStyle {
		width = LayoutAxis.grow(0.0, 0.0, 1.0, 0.0),
		clipHorizontal = true
	};
	var view = Grid([
		Keyed("a", GridCell(Button("Short", btnStyle, variant: ButtonVariant.Secondary, ellipsizeLabel: true),
			style: cellStyle)),
		Keyed("b", GridCell(Button("Very Long Tool Name That Should Clip", btnStyle,
			variant: ButtonVariant.Secondary, ellipsizeLabel: true), style: cellStyle)),
		Keyed("c", GridCell(Button("Full Width Trailing Action", btnStyle,
			variant: ButtonVariant.Secondary, ellipsizeLabel: true), column: GridPlacement.at(0, 2),
			style: cellStyle))
	], GridTemplate.of([
		GridTrack.fraction(1.0, 0.0),
		GridTrack.fraction(1.0, 0.0)
	]),
		LayoutStyle {width = LayoutAxis.fixed(220.0), columnGap = 4.0, rowGap = 4.0},
		styleId: "tool-grid", classes: classes);
	classes.push(StyleClass("mutated"));

	var root = ui.submit(view, LayoutFrame(320.0, 300.0));
	var gridNode = findFirst(root, n -> n.styleId == "tool-grid");
	if (gridNode == null) return Expect.fail("missing grid node");
	Expect.that(hasClass(gridNode, gridClass));
	Expect.that(!hasClass(gridNode, StyleClass("mutated")));
	Expect.that(colorsClose(gridNode.style.background, gridBg));

	var cellA = gridNode.children[0].globalBounds();
	var cellB = gridNode.children[1].globalBounds();
	var cellC = gridNode.children[2].globalBounds();
	// Equal columns even with a much longer label in column 2.
	Expect.that((cellA.width - cellB.width).abs() < 0.5);
	Expect.that((cellA.width - 108.0).abs() < 0.5);
	// Trailing item spans both columns + 4px gap = 220px.
	Expect.that((cellC.width - 220.0).abs() < 0.5);
}

@:test function statusBadgeSemanticAndDotModes():Void {
	var fonts = FontCollection.create();
	defer fonts.dispose();
	fonts.add(TestFiles.TEXT_FONT);

	for (theme in [Theme.light(), Theme.dark()]) {
		var tokens = theme.tokens;
		var ui = new UiContext(null, fonts, theme);
		defer ui.dispose();
		var customTint = Color.rgba(0.9, 0.4, 0.1, 1.0);
		var dotClass = StyleClass("custom-dot");
		var view = Row([
			Keyed("neutral", StatusBadge("Idle", StatusTone.Neutral)),
			Keyed("info", StatusBadge("Info", StatusTone.Info)),
			Keyed("ok", StatusBadge("Ready", StatusTone.Success)),
			Keyed("warn", StatusBadge("Warn", StatusTone.Warning)),
			Keyed("err", StatusBadge("Error", StatusTone.Danger)),
			Keyed("dot", StatusBadge.dot("Live", customTint, classes: [dotClass]))
		], LayoutStyle {childGap = 6.0});

		var root = ui.submit(view, LayoutFrame(600.0, 120.0));
		var dotPill = findFirst(root, n -> hasClass(n, dotClass));
		if (dotPill == null) return Expect.fail("missing dot status badge");
		Expect.that(colorsClose(dotPill.style.background, tokens.surfaceSunken));
		Expect.equal(dotPill.children.length, 2);
		Expect.equal(dotPill.children[0].globalBounds().width, 6.0);
		Expect.equal(dotPill.children[0].globalBounds().height, 6.0);
		Expect.that(colorsClose(dotPill.children[0].style.background, customTint));
		Expect.equal(dotPill.children[1].text, "Live");
		Expect.that(colorsClose(dotPill.children[1].textColor, tokens.textPrimary));

		var okText = findFirst(root, n -> n.text == "Ready");
		if (okText == null || okText.parent == null) return Expect.fail("missing success status badge");
		Expect.that(colorsClose(okText.parent.style.background, tokens.successSurface));
		Expect.that(colorsClose(okText.textColor, tokens.success));
	}
}

@:test function studioPrimitivesPassLayoutAuditAtWideAndNarrowWidths():Void {
	var fonts = FontCollection.create();
	defer fonts.dispose();
	fonts.add(TestFiles.TEXT_FONT);

	for (theme in [Theme.light(), Theme.dark()]) {
		for (dims in [[1024.0, 720.0], [320.0, 480.0]]) {
			var ui = new UiContext(null, fonts, theme);
			defer ui.dispose();
			var tokens = theme.tokens;
			var cellStyle = LayoutStyle {
				width = LayoutAxis.grow(0.0, 0.0, 1.0, 0.0),
				childAlignY = LayoutAlignmentY.Center,
				clipHorizontal = true
			};
			var btnStyle = LayoutStyle {
				width = LayoutAxis.grow(0.0, 0.0, 1.0, 0.0),
				clipHorizontal = true
			};
			var screen = Column([
				Keyed("sh-static", SectionHeader("INSPECTOR", count: 2)),
				Keyed("card-main", Card([
					Keyed("badge-row", Row([
						Keyed("label", Text("Status", LayoutStyle {width = LayoutAxis.grow()})),
						Keyed("sem", StatusBadge("Ready", StatusTone.Success)),
						Keyed("dot", StatusBadge.dot("Live", tokens.accent))
					], LayoutStyle {
						width = LayoutAxis.stretch(),
						childGap = 6.0,
						childAlignY = LayoutAlignmentY.Center
					})),
					Keyed("sh-open", SectionHeader("Tools", true, () -> {}, count: 3)),
					Keyed("grid", Grid([
						Keyed("t1", GridCell(Button("Select", btnStyle, variant: ButtonVariant.Secondary,
							ellipsizeLabel: true), style: cellStyle)),
						Keyed("t2", GridCell(Button("Extrude", btnStyle, variant: ButtonVariant.Secondary,
							ellipsizeLabel: true), style: cellStyle)),
						Keyed("t3", GridCell(Button("Export All", btnStyle, variant: ButtonVariant.Secondary,
							ellipsizeLabel: true), column: GridPlacement.at(0, 2), style: cellStyle))
					], GridTemplate.of([
						GridTrack.fraction(1.0, 0.0),
						GridTrack.fraction(1.0, 0.0)
					]),
						LayoutStyle {width = LayoutAxis.stretch(), columnGap = 4.0, rowGap = 4.0}))
				])),
				Keyed("card-sel", Card([
					Keyed("sel-text", Text("Selected axis card"))
				], selected: true))
			], LayoutStyle {
				width = LayoutAxis.stretch(),
				padding = Insets(12.0, 12.0, 12.0, 12.0),
				childGap = 8.0,
				background = tokens.surface
			});
			var frame = LayoutFrame(dims[0], dims[1]);
			var report = UiLayoutAudit.inspect(ui.submit(screen, frame), frame, fonts);
			if (report.findings.length != 0) {
				return Expect.fail('expected 0 findings at ${dims[0]}x${dims[1]} (dark=${tokens.isDark}), got: '
					+ report.format());
			}
		}
	}
}
#end
