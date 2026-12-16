import haxeon.ui.FontCollection;
import haxeon.ui.LayoutFrame;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiEvent.UiModifier;
import haxeon.ui.core.UiKey;
import haxeon.ui.widgets.text.TextInput;
import std.test.Expect;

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
		return ui.submit(new TextInput("search", current, next -> current = next, label: "Search",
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
	ui.text(UiEventKind.TextInput, "ok\n!");
	Expect.equal(current, "ok!");
	render();

	ui.key(UiEventKind.KeyDown, UiKey.Enter);
	Expect.equal(submitted, "ok!");
}
