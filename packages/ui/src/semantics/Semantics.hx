package haxeon.ui.semantics;

import haxeon.ui.core.Shared;

/**
	What a node declares to assistive technology: its role, name, value, states and the actions it supports, with a range,
	a text position and the positions in a set, table or tree where they apply. A value: two are the same when their fields
	are, and a variant (another label, a selected state) is a new one made with `with`, so a description never changes the
	semantics its caller passed in (ADR 0046).

	What is read while the node is shown rather than declared, an editor's document or a scrollbar's offset, is the node's
	`LiveSemantics`, beside these.
**/
struct Semantics implements Equatable {
	/** What kind of control or content it is. */
	public final role:AccessibilityRole;

	/** Its accessible name. */
	public final label:Null<String> = null;

	/** Its value as text, such as a field's contents. */
	public final value:Null<String> = null;

	/** Its states, such as checked, selected or disabled. */
	public final states:AccessibilityState = AccessibilityState.empty();

	/** The actions assistive technology may request of it. */
	public final actions:AccessibilityAction = AccessibilityAction.empty();

	/** Its value, for a slider, progress bar or other range. */
	public final numericValue:Float = 0.0;

	/** The range's minimum. */
	public final numericMinimum:Float = 0.0;

	/** The range's maximum. */
	public final numericMaximum:Float = 0.0;

	/** Where `value` starts within the whole document, in code points, when it holds only part of it. */
	public final textStart:Int = 0;

	/** Where the text selection starts, in document code points, or -1 for none. */
	public final selectionStart:Int = -1;

	/** Where it ends, or -1 for none. */
	public final selectionEnd:Int = -1;

	/** How many items its group has, or zero when unspecified. */
	public final setSize:Int = 0;

	/** Its one-based position in that group, or zero when unspecified. */
	public final positionInSet:Int = 0;

	/** How many rows a table or grid has, or zero when unspecified. */
	public final rowCount:Int = 0;

	/** How many columns, or zero when unspecified. */
	public final columnCount:Int = 0;

	/** Zero-based row index; -1 means unspecified. */
	public final rowIndex:Int = -1;

	/** Zero-based column index; -1 means unspecified. */
	public final columnIndex:Int = -1;

	/** How many rows a cell spans, or zero when unspecified. */
	public final rowSpan:Int = 0;

	/** How many columns a cell spans, or zero when unspecified. */
	public final columnSpan:Int = 0;

	/** One-based hierarchy depth; zero means unspecified. */
	public final hierarchyLevel:Int = 0;

	/** Which way it is laid out, for lists, sliders and scroll bars. */
	public final orientation:AccessibilityOrientation = AccessibilityOrientation.Unspecified;
}

/**
	What a node's semantics read while it is shown instead of declaring: a value or a range that follows state, such as an
	editor's document or a scrollbar's offset, which layout settles after the node is built. The node holds it beside its
	`Semantics` (`RenderNode.liveSemantics`), and the projection reads the sources each time it makes the node's record.

	Two are the same when they read the same sources, the value's at the same revision, so an editor whose document did not
	change compares equal without its text being assembled.
**/
struct LiveSemantics implements Equatable {
	/** Where the value is read from, in place of `Semantics.value`. */
	public final value:Null<Shared<SemanticsValueSource>> = null;

	/** The value source's revision when the node was built. */
	public final valueRevision:Int = 0;

	/** Where the range's value and maximum are read from, in place of `Semantics.numericValue` and `numericMaximum`. */
	public final range:Null<Shared<SemanticsRangeSource>> = null;

	/** A value read from `source`, with where it lies in its document. */
	public static function ofValue(source:SemanticsValueSource):LiveSemantics
		return LiveSemantics(value: Shared(source), valueRevision: source.semanticsValueRevision());

	/** A range read from `source`. */
	public static function ofRange(source:SemanticsRangeSource):LiveSemantics
		return LiveSemantics(range: Shared(source));

	/** The value: read from `live`'s source, or `declared` when it reads none. */
	public static function readValue(live:Null<LiveSemantics>, declared:Null<String>):Null<String> {
		var source = live == null ? null : live.value;
		return source == null ? declared : source.value.semanticsValue();
	}

	/** The length of the document `value`, as `readValue` gave it, is part of: the live document's, or `value`'s own. */
	public static function readDocumentLength(live:Null<LiveSemantics>, value:Null<String>):Int {
		var source = live == null ? null : live.value;
		if (source != null)
			return source.value.semanticsDocumentLength();
		return value == null ? 0 : value.codePointCount();
	}

	/** Where the value starts in its document: read from `live`'s source, or `declared` when it reads none. */
	public static function readTextStart(live:Null<LiveSemantics>, declared:Int):Int {
		var source = live == null ? null : live.value;
		return source == null ? declared : source.value.semanticsTextStart();
	}

	/** Where the selection starts: read from `live`'s source, or `declared` when it reads none. */
	public static function readSelectionStart(live:Null<LiveSemantics>, declared:Int):Int {
		var source = live == null ? null : live.value;
		return source == null ? declared : source.value.semanticsSelectionStart();
	}

	/** Where the selection ends: read from `live`'s source, or `declared` when it reads none. */
	public static function readSelectionEnd(live:Null<LiveSemantics>, declared:Int):Int {
		var source = live == null ? null : live.value;
		return source == null ? declared : source.value.semanticsSelectionEnd();
	}

	/** The range's value: read from `live`'s source, or `declared` when it reads none. */
	public static function readRangeValue(live:Null<LiveSemantics>, declared:Float):Float {
		var range = live == null ? null : live.range;
		return range == null ? declared : range.value.semanticsRangeValue();
	}

	/** The range's maximum: read from `live`'s source, or `declared` when it reads none. */
	public static function readRangeMaximum(live:Null<LiveSemantics>, declared:Float):Float {
		var range = live == null ? null : live.range;
		return range == null ? declared : range.value.semanticsRangeMaximum();
	}
}

/**
	A value read only when a consumer asks for it, and compared by revision instead of by content, so an editor's whole
	document is neither assembled nor compared on frames where it did not change. Its document can change after the node that
	shows it was built, so where the value lies in the document is read with it: a length or a selection of the text before the
	change does not fit the text after it, and NativeKit refuses the whole update.
**/
interface SemanticsValueSource extends Reference {
	/** The current value. */
	function semanticsValue():String;

	/** A number that changes whenever `semanticsValue`, its start or its document's length would be different. */
	function semanticsValueRevision():Int;

	/** Where the current value starts in the document, in code points. */
	function semanticsTextStart():Int;

	/** The document's current length, in code points. */
	function semanticsDocumentLength():Int;

	/** Where the selection starts, in document code points and within the current value, or -1 for none. */
	function semanticsSelectionStart():Int;

	/** Where it ends, or -1 for none. */
	function semanticsSelectionEnd():Int;
}

/** A range read when asked, for a range that follows state, such as a scroll offset. */
interface SemanticsRangeSource extends Reference {
	/** The range's current value. */
	function semanticsRangeValue():Float;

	/** The range's current maximum. */
	function semanticsRangeMaximum():Float;
}

/** Roles already understood by NativeKit's virtual accessibility tree. */
typedef AccessibilityRole = nativekit.ffi.NativeKitTypes.NativeAccessibilityRole;

/** State bits shared with NativeKit's accessibility backend. */
typedef AccessibilityState = nativekit.ffi.NativeKitTypes.AccessibilityStates;

/** Action capability bits shared with NativeKit's accessibility backend. */
typedef AccessibilityAction = nativekit.ffi.NativeKitTypes.AccessibilityActions;

/** Generic orientation values shared with NativeKit's accessibility ABI. */
typedef AccessibilityOrientation = nativekit.ffi.NativeKitTypes.NativeAccessibilityOrientation;
