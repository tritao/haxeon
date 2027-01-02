import haxeon.ui.core.Command.CommandContext;
import haxeon.ui.core.Command.Undoable;
import haxeon.ui.core.CommandRegistry;
import haxeon.ui.core.UiEvent.UiModifier;
import haxeon.ui.core.UiKey;
import haxeon.ui.editing.EditHistory;
import haxeon.ui.editing.EditorDocument;
import std.test.Expect;
#if !wasm
import std.bytes.BytesBuffer;
import std.fs.Files;
#end

private class CustomUndoable implements Undoable {
	public var undos:Int = 0;
	public var redos:Int = 0;
	var undoAvailable:Bool = true;
	var redoAvailable:Bool = false;

	public function new() {}

	public function hasUndo():Bool
		return undoAvailable;

	public function hasRedo():Bool
		return redoAvailable;

	public function undo():Bool {
		if (!undoAvailable) return false;
		undos++;
		undoAvailable = false;
		redoAvailable = true;
		return true;
	}

	public function redo():Bool {
		if (!redoAvailable) return false;
		redos++;
		undoAvailable = true;
		redoAvailable = false;
		return true;
	}
}

/** Verifies `Undoable` decouples `CommandContext` and `CommandRegistry` from `haxeon.ui.editing`. */
@:test function coreCommandsWorkWithUndoableInterface():Void {
	var custom = new CustomUndoable();
	var registry = new CommandRegistry();
	registry.installDocumentHistoryCommands(custom);
	var context = new CommandContext(custom);
	Expect.that(registry.dispatchContext(UiKey.Z, UiModifier.Control, context).succeeded,
		"custom Undoable document should execute undo");
	Expect.equal(custom.undos, 1);
	Expect.that(registry.dispatchContext(UiKey.Y, UiModifier.Control, context).succeeded,
		"custom Undoable document should execute redo");
	Expect.equal(custom.redos, 1);

	var history = new EditHistory();
	var historyRegistry = new CommandRegistry();
	historyRegistry.installHistoryCommands(history);
	Expect.that(!historyRegistry.dispatch(UiKey.Z, UiModifier.Control),
		"empty EditHistory should keep undo disabled");

	var document = new EditorDocument("layering-doc");
	var docContext = new CommandContext(document);
	Expect.that(docContext.document == document,
		"CommandContext preserves identity for EditorDocument via Undoable");
}

#if !wasm
function stripComments(source:String):String {
	var bytes = source.utf8Bytes();
	var output = new BytesBuffer();
	var index = 0;
	var length = bytes.length;
	while (index < length) {
		var code = bytes.get(index);
		var next = index + 1 < length ? bytes.get(index + 1) : -1;
		if (code == 47 && next == 47) {
			index += 2;
			while (index < length && bytes.get(index) != 10) index++;
			continue;
		}
		if (code == 47 && next == 42) {
			index += 2;
			while (index + 1 < length && !(bytes.get(index) == 42 && bytes.get(index + 1) == 47)) {
				index++;
			}
			index += 2;
			output.addByte(32);
			continue;
		}
		output.addByte(code);
		index++;
	}
	return output.getBytes().toString();
}

function collapseDotWhitespace(source:String):String {
	var bytes = source.utf8Bytes();
	var output = new BytesBuffer();
	var index = 0;
	var length = bytes.length;
	while (index < length) {
		var code = bytes.get(index);
		if (code == 32 || code == 9 || code == 10 || code == 13) {
			var scan = index;
			while (scan < length) {
				var c = bytes.get(scan);
				if (c == 32 || c == 9 || c == 10 || c == 13) scan++;
				else break;
			}
			if (scan < length && bytes.get(scan) == 46) {
				index = scan;
				continue;
			}
		}
		output.addByte(code);
		index++;
	}
	return output.getBytes().toString();
}

/**
 * Guards `packages/ui/src/core/` against upward imports or qualified references into
 * `haxeon.ui.debug`, `haxeon.ui.widgets`, `haxeon.ui.component`, and `haxeon.ui.editing`.
 */
@:test function coreHasNoUpwardLayerDependencies():Void {
	var coreDir = "../src/core";
	var entries = Expect.ok(Files.list(coreDir));
	if (entries == null)
		return;
	var forbidden = [
		"haxeon.ui.debug",
		"haxeon.ui.widgets",
		"haxeon.ui.component",
		"haxeon.ui.editing"
	];
	var checked = 0;
	var violations:Array<String> = [];
	for (entry in entries) {
		if (!entry.name.endsWith(".hx"))
			continue;
		checked++;
		var text = Expect.ok(Files.readText('$coreDir/${entry.name}'));
		if (text == null)
			continue;
		var code = collapseDotWhitespace(stripComments(text));
		for (layer in forbidden) {
			if (code.contains('$layer.') || code.contains('$layer;'))
				violations.push('${entry.name} references $layer');
		}
	}
	Expect.that(checked > 0, "expected to scan .hx files in packages/ui/src/core/");
	Expect.that(violations.length == 0,
		'packages/ui/src/core/ must not depend upward on debug/widgets/component/editing: ${violations.join(", ")}');
}
#end
