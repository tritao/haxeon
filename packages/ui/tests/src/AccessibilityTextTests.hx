import haxeon.editor.TextDocument;
import haxeon.ui.FontCollection;
import haxeon.ui.Rect;
import haxeon.ui.semantics.AccessibilityBridge;
import haxeon.ui.semantics.AccessibilityBridge.AccessibilitySnapshotNode;
import haxeon.ui.semantics.Semantics.AccessibilityAction;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.semantics.Semantics.AccessibilityState;
import haxeon.ui.widgets.text.TextEditorState;

// Shapes text with NativeKit UI's fonts; a Wasm test run has no native libraries.
#if !wasm
/**
	A document can change between the build that described its editor and the projection of that description. NativeKit refuses
	an update whose text or selection does not fit its document, so the record must take them all from the text it sends.
 **/
@:test function accessibilityTextFitsItsDocument():Void {
	var fonts = FontCollection.create();
	defer fonts.dispose();
	fonts.add(TestFiles.TEXT_FONT);
	var document = new TextDocument(accessibilityTextOf("é", 122));
	var editor = new TextEditorState(fonts, "", null, null, document);
	defer editor.dispose();
	var bounds = new Rect(0.0, 0.0, 100.0, 20.0), role = AccessibilityRole.TextField;
	var states = AccessibilityState.empty(), actions = AccessibilityAction.empty();

	/** Projects what the editor said before `change`, as a frame that did not build its field again does. */
	function changedAfterBuild(name:String, length:Int, change:() -> Void):Void {
		var semantics = editor.describeText(role, "Console", states, actions), live = editor.liveSemantics();
		var before = new AccessibilitySnapshotNode(1, -1, 0, role, states, actions, bounds, 0, bounds, semantics, live);
		accessibilityTextCheck(before.projects(-1, 0, states, actions, bounds, 0, bounds, semantics, live),
			'$name: unchanged');
		change();
		accessibilityTextCheck(!before.projects(-1, 0, states, actions, bounds, 0, bounds, semantics, live),
			'$name: changed');
		var after = new AccessibilitySnapshotNode(1, -1, 0, role, states, actions, bounds, 0, bounds, semantics, live);
		accessibilityTextCheck(!before.sameAs(after), '$name: sent again');
		var node = AccessibilityBridge.buildNodes([after])[0];
		var value = after.value ?? "", end = node.text_start + value.codePointCount();
		accessibilityTextCheck(node.document_length == length, '$name: document length');
		accessibilityTextCheck(node.text_start >= 0 && end <= node.document_length,
			'$name: text ${node.text_start}...$end');
		accessibilityTextCheck(node.selection_start >= node.text_start && node.selection_start <= node.selection_end
			&& node.selection_end <= end, '$name: selection ${node.selection_start}...${node.selection_end}');
	}
	function replaceAll(length:Int):Void
		document.replace(0, document.codepointCount, accessibilityTextOf("é", length));

	changedAfterBuild("longer", 201, () -> replaceAll(201));
	editor.syncDocument(document);
	editor.setSelection(150, 201);
	changedAfterBuild("shorter than its selection", 12, () -> replaceAll(12));
	editor.syncDocument(document);
	editor.setSelection(0, 0);
	changedAfterBuild("another selection", 12, () -> editor.setSelection(3, 7));
	// Past 8192 code points the value is a window around the caret, which starts after the document does.
	changedAfterBuild("long enough for a window", 30000, () -> replaceAll(30000));
	editor.syncDocument(document);
	editor.setSelection(30000, 30000);
	changedAfterBuild("a window past the new end", 9000, () -> replaceAll(9000));
	editor.syncDocument(document);
	editor.setSelection(9000, 9000);
	changedAfterBuild("whole again", 40, () -> replaceAll(40));
}

function accessibilityTextCheck(ok:Bool, message:String):Void
	if (!ok) throw new Exception(message);

function accessibilityTextOf(text:String, count:Int):String
	return [for (_ in 0...count) text].join("");
#end
