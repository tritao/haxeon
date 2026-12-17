import haxeon.ui.FontCollection;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.StateStore;
import haxeon.ui.theme.Theme;
import haxeon.ui.widgets.text.TextField;

// Shapes text with NativeKit UI's fonts; a Wasm test run has no native libraries.
#if !wasm
@:test function scopeTextFieldState():Void {
	var fonts = FontCollection.create();
	fonts.add(TestFiles.TEXT_FONT);
	var context = new BuildContext(new StateStore(), fonts, null, null, Theme.light());
	var view = new TrackedScope("editor", () -> new TextField("field", "Text"));
	for (_ in 0...3) {
		context.beginFrame();
		var root = view.build(context);
		if (context.renderScopeAt(@:privateAccess root.node()) == null)
			throw new Exception("Editor root lost its scope owner");
		context.stateStore.endFrame();
	}
	context.dispose();
	context.stateStore.dispose();
	fonts.dispose();
}
#end
