import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.core.RenderNode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiEvent.UiModifier;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.NodeId;
import haxeon.ui.semantics.AccessibilityAudit;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.widgets.text.TextInput;
import std.test.Expect;

// Lays out through NativeKit UI's layout session; a Wasm test run has no native libraries.
#if !wasm
@:test function textInputEditingAndSelection():Void {
	var fonts = FontCollection.create();
	defer fonts.dispose();
	fonts.addDefaultFonts();

	var ui = new UiContext(null, fonts);
	defer ui.dispose();

	var current = "";
	var submitted = "";
	var frame = new LayoutFrame(320.0, 64.0);
	function render() {
		return ui.submit(new TextInput(current, next -> current = next, label: "Search",
			placeholder: "Type here", onSubmit: value -> submitted = value), frame);
	}

	var root = render();
	Expect.that(ui.focusWidget(root.id), "TextInput should accept focus");
	render();

	ui.text(UiEventKind.TextInput, "hello");
	Expect.equal(current, "hello");
	render();

	ui.key(UiEventKind.KeyDown, UiKey.Backspace);
	Expect.equal(current, "hell");
	render();

	ui.key(UiEventKind.KeyDown, UiKey.Home);
	ui.text(UiEventKind.TextInput, "s");
	Expect.equal(current, "shell");
	render();

	ui.key(UiEventKind.KeyDown, UiKey.A, UiModifier.Control);
	var selectedRoot = render();
	Expect.that(AccessibilityAudit.isValid(selectedRoot),
		'invalid TextInput accessibility tree with selection: '
		+ [for (issue in AccessibilityAudit.inspect(selectedRoot)) issue.code + ":" + issue.message].join("; "));
	ui.text(UiEventKind.TextInput, "ok\n!");
	Expect.equal(current, "ok!");
	var finalRoot = render();
	Expect.that(AccessibilityAudit.isValid(finalRoot),
		'invalid TextInput accessibility tree after edit: '
		+ [for (issue in AccessibilityAudit.inspect(finalRoot)) issue.code + ":" + issue.message].join("; "));

	ui.key(UiEventKind.KeyDown, UiKey.Enter);
	Expect.equal(submitted, "ok!");
}
#end

/** Lays out a text input, `input` or nothing, under a sized column. */
@:access(haxeon.ui.core.ViewRoot) private class InputHost implements View {
	public var input:Null<View> = null;

	public function new() {}

	public function build(context:BuildContext):ViewRoot {
		var style = new LayoutStyle {width = LayoutAxis.fixed(320.0), height = LayoutAxis.fixed(64.0)};
		var root = context.createNode(context.rootId("host"), LayoutVisualKind.Box, style);
		var shown = input;
		if (shown != null) root.add(shown.build(context).node());
		return root;
	}
}

function shownText(ui:UiContext):String {
	var text = "", root = ui.root;
	if (root != null) {
		root.walk(node -> {
			var semantics:Null<Semantics> = cast node.semantics;
			if (semantics != null && semantics.role == AccessibilityRole.TextField) text = node.accessibleValue() ?? "";
		});
	}
	return text;
}

function focusInput(ui:UiContext):Bool {
	var found:Null<NodeId> = null, root = ui.root;
	root?.walk(node -> if (node.focusable && found == null) found = node.id);
	return found != null && ui.focusWidget(found);
}

// Lays out through NativeKit UI's layout session; a Wasm test run has no native libraries.
#if !wasm
@:test function textInputAdoptsOnlyANewCallerValue():Void {
	var fonts = FontCollection.create();
	defer fonts.dispose();
	fonts.addDefaultFonts();
	var ui = new UiContext(null, fonts);
	defer ui.dispose();
	var frame = new LayoutFrame(320.0, 64.0);
	var host = new InputHost();
	function build():View return host;
	host.input = new TextInput("");
	ui.submit(new KeyedRoot("a", build), frame);
	Expect.that(focusInput(ui), "the input takes focus");
	ui.submit(new KeyedRoot("a", build), frame);
	ui.text(UiEventKind.TextInput, "abc");
	ui.submit(new KeyedRoot("a", build), frame);
	Expect.equal(shownText(ui), "abc");
	// The caller describes the input again with the value it gave before: the user's text stays.
	host.input = new TextInput("");
	ui.submit(new KeyedRoot("b", build), frame);
	Expect.equal(shownText(ui), "abc");
	// A value it had not given replaces it.
	host.input = new TextInput("reset");
	ui.submit(new KeyedRoot("c", build), frame);
	Expect.equal(shownText(ui), "reset");
}

@:test function textInputStateEndsWithItsMount():Void {
	var fonts = FontCollection.create();
	defer fonts.dispose();
	fonts.addDefaultFonts();
	var ui = new UiContext(null, fonts);
	defer ui.dispose();
	var frame = new LayoutFrame(320.0, 64.0);
	var host = new InputHost();
	function build():View return host;
	ui.submit(new KeyedRoot("empty", build), frame);
	var baseline = ui.buildContext.stateStore.diagnosticCounts();
	for (index in 0...8) {
		host.input = new TextInput("text " + index);
		ui.submit(new KeyedRoot("shown-" + index, build), frame);
		host.input = null;
		ui.submit(new KeyedRoot("hidden-" + index, build), frame);
	}
	var after = ui.buildContext.stateStore.diagnosticCounts();
	Expect.that(after.values <= baseline.values && after.resources <= baseline.resources,
		'inputs left state behind: values ${baseline.values} -> ${after.values}, resources ${baseline.resources} -> ${after.resources}');
	// A remounted input starts from its caller's value, not from the text of an earlier mount.
	host.input = new TextInput("fresh");
	ui.submit(new KeyedRoot("again", build), frame);
	Expect.equal(shownText(ui), "fresh");
}
#end
