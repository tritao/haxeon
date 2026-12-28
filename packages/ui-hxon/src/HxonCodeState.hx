package haxeon.ui.hxon;

import haxeon.ui.widgets.text.TextEditorState.TextSelection;
import std.document.DocumentVariant;
import std.document.ImportResolver;
import std.regex.Regex;
import std.schema.HxonAssist;
import std.schema.HxonAssist.HxonDefinition;
import std.schema.HxonCodeHints;
import std.schema.HxonCodeHints.HxonBoundDocument;
import std.schema.HxonCodeHints.HxonCompletion;
import std.schema.HxonCodeHints.HxonHint;
import std.schema.HxonCodeHints.HxonSuggestion;
import std.schema.HxonCodeIndex;
import std.schema.HxonSourceLinks;
import std.schema.HxonSourceLinks.HxonSourceLocation;
import std.schema.Schema;

/**
 * What an editor of HXON text remembers between builds: the schema and files that hover, completion and go to definition
 * use, and which part of the text the view shows. It holds no text; the caller passes the current one to each call.
 *
 * Offsets are Unicode codepoints and lines count from 1. The text field scrolls only to an offset that changed, so
 * `problemReveal` and `focusReveal` alternate between 0 and 1: add them to the offset to scroll to the same place again.
 */
class HxonCodeState implements Observable {
	@:processWide("a compiled pattern: matching only fills its automata, which lock themselves")
	static final BytePosition = Regex.compile("\\(byte ([0-9]+)\\)").unwrap();
	@:processWide("a compiled pattern: matching only fills its automata, which lock themselves")
	static final BlockId = Regex.compile("#([A-Za-z0-9][A-Za-z0-9_-]*)").unwrap();

	/** The schema that hover, completion and the index use. */
	@:unobservable public var activeSchema:Schema;

	/** Finds the files the text imports, or null to leave them out. */
	@:unobservable public var importResolver:Null<ImportResolver>;

	/** The path of the text's file, which its imports are relative to, or null. */
	@:unobservable public var sourcePath:Null<String>;

	/** What the view says about the text under the pointer. */
	public var hover:Null<HxonHint> = null;

	/** The caret, while the text field reports one. */
	public var caret:Null<Int> = null;

	/** Where a chosen suggestion left the caret, until the user moves it or edits. */
	public private(set) var inserted:Null<Int> = null;

	/** The ID of the block the user jumped to, until the caret moves. */
	public var jump:Null<String> = null;

	/** What was selected in the application when the user jumped: the jump holds while that is. */
	public var jumpSelection:String = "";

	/** Whether the text field selects the line of the draft's error, until the user moves the caret or edits. */
	public private(set) var showProblem:Bool = false;

	/** Alternates with every request to show the error. */
	public private(set) var problemReveal:Int = 0;

	/** The ID of the block in focus, or null. */
	public private(set) var focusedBlockId:Null<String> = null;

	/** The line in focus, or null. In an imported file when `focusImported` is set. */
	public private(set) var focusLine:Null<Int> = null;

	/** The column in focus, from 1. */
	public private(set) var focusColumn:Int = 1;

	/** The path of the file in focus. */
	public private(set) var focusFile:String = "";

	/** Whether the focus is in an imported file, so that this text has no line to show for it. */
	public private(set) var focusImported:Bool = false;

	/** The line in focus as a selection of the text, or null. */
	public private(set) var focusRange:Null<TextSelection> = null;

	/** What to tell the user about the focus, or `""`. */
	public private(set) var focusNotice:String = "";

	/** Alternates with every line focused in this text. */
	public private(set) var focusReveal:Int = 0;

	@:unobservable var cached:Null<HxonCodeIndex> = null;
	@:unobservable var lastSelection:Null<String> = null;
	@:unobservable var revealOffset:Null<Int> = null;

	/** The state of an editor of `schema`'s documents. Without a schema it knows only the text itself. */
	public function new(?schema:Schema, ?importResolver:ImportResolver, ?sourcePath:String) {
		activeSchema = schema ?? Schema.fromFields("document", []).unwrap();
		this.importResolver = importResolver;
		this.sourcePath = sourcePath;
	}

	/** Uses another file: its path, its imports and, when given, its schema. */
	public function configure(?schema:Schema, ?importResolver:ImportResolver, ?sourcePath:String):Void {
		if (schema != null) activeSchema = schema;
		this.importResolver = importResolver;
		this.sourcePath = sourcePath;
	}

	/** Forgets the block and line in focus. */
	public function clearFocus():Void {
		focusedBlockId = null;
		focusLine = null;
		focusColumn = 1;
		focusFile = "";
		focusImported = false;
		focusRange = null;
		focusNotice = "";
	}

	/** Leaves the caret to the user: forgets the jump, the suggestion, the error and the focus. */
	public function clearJump():Void {
		jump = null;
		inserted = null;
		showProblem = false;
		clearFocus();
	}

	/** The whole of `line`, without its line break, or null when `source` has no such line. */
	public static function lineSelection(source:String, line:Int):Null<TextSelection> {
		var current = 1;
		var start = 0;
		for (row in source.split("\n")) {
			final end = start + row.codePointCount();
			if (current == line) return TextSelection(start, row.endsWith("\r") ? end - 1 : end);
			start = end + 1;
			current++;
		}
		return null;
	}

	/** Where `line` starts: 0 before the first line, and the end of `source` past the last. */
	public static function offsetAtLine(source:String, line:Int):Int
		return line <= 1 ? 0 : lineSelection(source, line)?.anchor ?? source.codePointCount();

	/** The line that `offset` is in. */
	public static function lineAtOffset(source:String, offset:Int):Int {
		final before = HxonCodeIndex.slice(source, 0, offset);
		return before.split("\n").length;
	}

	/**
	 * Shows `line` of `source`, or the header of the block `blockId` when the text has it: an edit since may have moved it.
	 * With `imported`, records the place in the imported `file` and says so in `focusNotice` instead. `notice` replaces what it
	 * would say. Returns false when there is no such line.
	 */
	public function focusLineInSource(source:String, line:Int, ?blockId:String, file:String = "",
			imported:Bool = false, column:Int = 1, ?notice:String):Bool {
		clearJump();
		final id = blockId ?? "";
		focusedBlockId = blockId;
		focusFile = file;
		focusImported = imported;
		focusColumn = column.max(1);
		if (imported) {
			focusLine = line;
			final place = '${HxonSourceLinks.fileName(file)}:$line:$focusColumn';
			focusNotice = notice ?? '${id == "" ? "Block" : "#" + id} is defined in imported file $place';
			return true;
		}
		var target = line;
		final header = id == "" ? null : index(source).definition(id)?.header;
		if (header != null) {
			target = lineAtOffset(source, header.start);
			focusColumn = header.start - offsetAtLine(source, target) + 1;
		}
		final range = lineSelection(source, target);
		if (range == null) return false;
		focusLine = target;
		focusRange = range;
		focusNotice = notice ?? "";
		focusReveal = 1 - focusReveal;
		return true;
	}

	/** `focusLineInSource` for the block at `location`. `importedNotice` is what to say when it is in an imported file. */
	public function focusLocation(source:String, location:HxonSourceLocation, ?importedNotice:String):Bool
		return focusLineInSource(source, location.line, location.blockId, location.file, location.imported,
			location.column, location.imported ? importedNotice : null);

	/** `source` with `choice` in place of what `completion` replaces. The caret goes after it. */
	public function insert(source:String, completion:HxonCompletion, choice:HxonSuggestion):String {
		clearJump();
		hover = null;
		final end = completion.start + choice.text.codePointCount();
		inserted = end;
		caret = end;
		return HxonCodeIndex.slice(source, 0, completion.start) + choice.text
			+ HxonCodeIndex.slice(source, completion.end, source.codePointCount());
	}

	/** Shows the line of the draft's error (`problemLine`). */
	public function jumpToProblem():Void {
		jump = null;
		showProblem = true;
		problemReveal = 1 - problemReveal;
	}

	/** Where to scroll for what is selected in the application: `offset` as it was when `selection` last changed. */
	public function reveal(selection:String, offset:Null<Int>):Null<Int> {
		if (selection != lastSelection) {
			lastSelection = selection;
			revealOffset = offset;
		}
		return revealOffset;
	}

	/**
	 * The line an error in `source` is on: that of the byte position its message gives, or else of the block whose ID it
	 * names. Null when it gives neither.
	 */
	public function problemLine(source:String, problem:String):Null<TextSelection> {
		final byte = BytePosition.find(problem)?.group(1);
		if (byte != null) {
			final offset = HxonCodeIndex.toCodepointOffset(source, Int.parse(byte).unwrapOr(0));
			return lineSelection(source, lineAtOffset(source, offset));
		}
		final id = BlockId.find(problem)?.group(1);
		final block = id == null ? null : index(source).definition(id);
		return block == null ? null : lineSelection(source, lineAtOffset(source, block.header.start));
	}

	/** What can be written at `offset`, or null for nothing. */
	public function complete(source:String, offset:Int):Null<HxonCompletion>
		return hintsFor(source).complete(offset);

	/** What to say about the text at `offset`, or null for nothing. */
	public function hoverAt(source:String, offset:Int, ?binding:HxonBoundDocument,
			?variant:DocumentVariant):Null<HxonHint>
		return hintsFor(source, binding, variant).hover(offset);

	/** Where the import, `#id` or `#id.field` at `offset` is defined, in bytes of its own file, or null. */
	public function definitionAt(source:String, offset:Int):Null<HxonDefinition>
		return HxonAssist.definition(source, HxonCodeIndex.toByteOffset(source, offset), importResolver, sourcePath);

	/** The hints for `source`, with the values of `binding` and the files of `variant` when they were made from it. */
	public function hintsFor(source:String, ?binding:HxonBoundDocument, ?variant:DocumentVariant):HxonCodeHints
		return HxonCodeHints(index(source), activeSchema, binding, variant, importResolver, sourcePath);

	/** The index of `source`, kept until the text or the schema is another. */
	public function index(source:String):HxonCodeIndex {
		final current = cached;
		if (current != null && current.source == source && current.schema == activeSchema) return current;
		final next = HxonCodeIndex(source, activeSchema);
		cached = next;
		return next;
	}
}
