package haxeon.ui.semantics;

import haxeon.ui.core.RenderNode;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.semantics.Semantics.LiveSemantics;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Checkbox;
import haxeon.ui.widgets.controls.ComboBox;
import haxeon.ui.widgets.controls.ProgressBar;
import haxeon.ui.widgets.controls.Radio;
import haxeon.ui.widgets.controls.Select;
import haxeon.ui.widgets.controls.Slider;
import haxeon.ui.widgets.controls.Toggle;
import haxeon.ui.widgets.overlays.Dialog;
import haxeon.ui.widgets.overlays.Menu;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.TextField;

/** Small deterministic audit for common accessibility mistakes in resolved trees. */
class AccessibilityAudit {
	/**
	 * The problems found in the tree under `root`, such as duplicate ids, missing labels or out-of-range selections.
	 */
	public static function inspect(root:Null<RenderNode>):Array<AccessibilityIssue> {
		var issues:Array<AccessibilityIssue> = [];
		if (root == null)
			return issues;
		var ids:Map<Int, Bool> = Map();
		inspectNode(root, true, ids, issues);
		return issues;
	}

	/** Whether `inspect` finds nothing. */
	public static function isValid(root:Null<RenderNode>):Bool
		return inspect(root).length == 0;

	static function inspectNode(node:RenderNode, ancestorsEnabled:Bool,
			ids:Map<Int, Bool>, issues:Array<AccessibilityIssue>):Void {
		if (ids.exists(node.id.value)) {
			issues.push(AccessibilityIssue(node.id.value, "duplicate-id",
				"Render node IDs must be unique within a frame"));
		}
		ids.set(node.id.value, true);
		var semantics = node.semantics;
		if ((node.focusable || (semantics != null && !semantics.actions.isEmpty())) && semantics == null) {
			issues.push(AccessibilityIssue(node.id.value, "missing-semantics",
				"Interactive nodes need an accessibility role and state"));
		}
		if (semantics != null) {
			var live = node.liveSemantics;
			var value = LiveSemantics.readValue(live, semantics.value);
			var documentLength = LiveSemantics.readDocumentLength(live, value);
			var textStart = LiveSemantics.readTextStart(live, semantics.textStart);
			var selectionStart = LiveSemantics.readSelectionStart(live, semantics.selectionStart);
			var selectionEnd = LiveSemantics.readSelectionEnd(live, semantics.selectionEnd);
			var valueEnd = textStart + (value == null ? 0 : value.codePointCount());
			if (textStart < 0 || valueEnd > documentLength) {
				issues.push(AccessibilityIssue(node.id.value, "text-range-out-of-bounds",
					'Text range ${textStart}...${valueEnd} must fit within document length ${documentLength}'));
			}
			var noSelection = selectionStart == -1 && selectionEnd == -1;
			var validSelection = selectionStart >= textStart
				&& selectionStart <= selectionEnd && selectionEnd <= valueEnd;
			if (!noSelection && !validSelection) {
				issues.push(AccessibilityIssue(node.id.value, "selection-out-of-bounds",
					'Selection ${selectionStart}...${selectionEnd} must be unset or fit within text range ${textStart}...${valueEnd}'));
			}
			if ((semantics.role == AccessibilityRole.Dialog || semantics.role == AccessibilityRole.MenuItem)
				&& (semantics.label == null || isBlank(semantics.label))) {
				var code = semantics.role == AccessibilityRole.Dialog
					? "dialog-missing-name" : "menu-item-missing-name";
				issues.push(AccessibilityIssue(node.id.value, code,
					"This accessibility role needs a non-empty accessible name"));
			}
			if (needsName(semantics.role) && (semantics.label == null || isBlank(semantics.label))) {
				issues.push(AccessibilityIssue(node.id.value, "missing-label",
					"Interactive accessibility nodes need a non-empty label"));
			}
			if (semantics.role == AccessibilityRole.TabList && !hasSelectedTab(node)) {
				issues.push(AccessibilityIssue(node.id.value, "tab-list-no-selected-tab",
					"A tab list needs one selected tab"));
			}
			if (semantics.role == AccessibilityRole.Tab && !semantics.actions.contains(AccessibilityAction.Select)) {
				issues.push(AccessibilityIssue(node.id.value, "tab-no-select",
					"Tabs need to expose the Select action"));
			}
			if (semantics.role == AccessibilityRole.Switch && !semantics.actions.contains(AccessibilityAction.Toggle)) {
				issues.push(AccessibilityIssue(node.id.value, "switch-no-toggle",
					"Switches need to expose the Toggle action"));
			}
			var isExpandable = (semantics.actions.contains(AccessibilityAction.Expand)
				|| semantics.actions.contains(AccessibilityAction.Collapse))
				|| semantics.states.contains(AccessibilityState.Expanded)
				|| (semantics.role == AccessibilityRole.TreeItem && node.children.length > 0);
			var requiredExpansionAction = semantics.states.contains(AccessibilityState.Expanded)
				? AccessibilityAction.Collapse : AccessibilityAction.Expand;
			if (isExpandable && !semantics.actions.contains(requiredExpansionAction)) {
				issues.push(AccessibilityIssue(node.id.value, "expandable-missing-actions",
					"Expandable items need an action matching their current expanded state"));
			}
			var numericValue = LiveSemantics.readRangeValue(live, semantics.numericValue),
				numericMaximum = LiveSemantics.readRangeMaximum(live, semantics.numericMaximum);
			if ((semantics.role == AccessibilityRole.Slider || semantics.role == AccessibilityRole.ProgressBar)
				&& (semantics.numericMinimum > numericMaximum || numericValue < semantics.numericMinimum
				|| numericValue > numericMaximum)) {
				issues.push(AccessibilityIssue(node.id.value, "range-out-of-bounds",
					"The numeric value must fall within its declared range"));
			}
			if (semantics.role == AccessibilityRole.CollectionItem && semantics.setSize > 0
				&& semantics.positionInSet > semantics.setSize) {
				issues.push(AccessibilityIssue(node.id.value, "collection-position-out-of-range",
					"An item's position cannot exceed the collection size"));
			}
			if (semantics.role == AccessibilityRole.Cell)
				auditGridCell(node, semantics, issues);
			if (semantics.states.contains(AccessibilityState.Modal) && !node.focusTrap) {
				issues.push(AccessibilityIssue(node.id.value, "modal-without-focus-trap",
					"Modal elements need a focus trap"));
			}
		}
		var effectiveEnabled = ancestorsEnabled && node.enabled
			&& (semantics == null || !semantics.states.contains(AccessibilityState.Disabled));
		var focusable = node.focusable
			|| (semantics != null && semantics.states.contains(AccessibilityState.Focusable));
		if (focusable && !effectiveEnabled) {
			issues.push(AccessibilityIssue(node.id.value, "focusable-disabled",
				"Disabled nodes cannot remain focusable"));
		}
		var resolved = node.resolved;
		if (node.focusable && resolved != null && resolved.visible
			&& (resolved.width <= 0.0 || resolved.height <= 0.0)) {
			issues.push(AccessibilityIssue(node.id.value, "empty-focus-bounds",
				"Visible focusable nodes need positive resolved bounds"));
		}
		for (child in node.children)
			inspectNode(child, effectiveEnabled, ids, issues);
	}

	static function hasSelectedTab(node:RenderNode):Bool {
		for (child in node.children) {
			var semantics = child.semantics;
			if (semantics != null && semantics.role == AccessibilityRole.TabList)
				continue;
			if (semantics != null && semantics.role == AccessibilityRole.Tab
				&& semantics.states.contains(AccessibilityState.Selected)) {
				return true;
			}
			if (hasSelectedTab(child))
				return true;
		}
		return false;
	}

	static function auditGridCell(node:RenderNode, cell:Semantics,
			issues:Array<AccessibilityIssue>):Void {
		var grid:Null<Semantics> = null;
		var ancestor = node.parent;
		while (ancestor != null && grid == null) {
			var current:RenderNode = cast ancestor;
			var semantics = current.semantics;
			if (semantics != null && semantics.role == AccessibilityRole.Grid)
				grid = semantics;
			ancestor = current.parent;
		}
		if (grid == null)
			return;
		var rowSpan = cell.rowSpan == 0 ? 1 : cell.rowSpan;
		var columnSpan = cell.columnSpan == 0 ? 1 : cell.columnSpan;
		var outside = cell.rowIndex >= 0 && grid.rowCount > 0
			&& (cell.rowIndex >= grid.rowCount || rowSpan > grid.rowCount - cell.rowIndex);
		outside = outside || (cell.columnIndex >= 0 && grid.columnCount > 0
			&& (cell.columnIndex >= grid.columnCount || columnSpan > grid.columnCount - cell.columnIndex));
		if (outside) {
			issues.push(AccessibilityIssue(node.id.value, "grid-cell-out-of-bounds",
				"A grid cell must fit within its declared row and column counts"));
		}
	}

	static function needsName(role:AccessibilityRole):Bool {
		return role == AccessibilityRole.Button || role == AccessibilityRole.Checkbox || role == AccessibilityRole.Radio
			|| role == AccessibilityRole.Link || role == AccessibilityRole.Slider || role == AccessibilityRole.TextField
			|| role == AccessibilityRole.Switch || role == AccessibilityRole.Tab || role == AccessibilityRole.ComboBox
			|| role == AccessibilityRole.ProgressBar;
	}

	static function isBlank(value:String):Bool {
		for (code in value.codePoints()) {
			if (code != 9 && code != 10 && code != 11 && code != 12 && code != 13 && code != 32 && code != 160
				&& code != 0x3000) {
				return false;
			}
		}
		return true;
	}
}

/** One actionable accessibility audit finding: a value, so two audits' findings compare by what they say. */
struct AccessibilityIssue implements Equatable {
	/** The render node it is about. */
	public final nodeId:Int;

	/** A stable name for the problem, such as `missing-label`. */
	public final code:String;

	/** What is wrong, for a person. */
	public final message:String;

	/** A finding `code` on node `nodeId`. */
	public function new(nodeId:Int, code:String, message:String) {
		this.nodeId = nodeId;
		this.code = code;
		this.message = message;
	}
}
