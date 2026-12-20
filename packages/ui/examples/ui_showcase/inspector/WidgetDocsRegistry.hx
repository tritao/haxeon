package inspector;

import haxeon.ui.Rect;
import haxeon.ui.core.RenderNode;
import haxeon.ui.semantics.Semantics;

/** API synopsis keyed by the UI enum case index stored in inspector snapshots. */
class WidgetDocsRegistry {
	public static function describe(role:Null<AccessibilityRole>):{description:String, behavior:String,
		code:String} {
		if (role == null)
			return primitiveDocs();
		return switch role {
			case AccessibilityRole.Button:
				{
					description: "A compositional action control. Haxeon owns its interaction state and semantic action; the render tree contains a box and label.",
					behavior: "Activate with click, Enter or Space. It participates in keyboard focus and exposes an Activate accessibility action.",
					code: 'Button("Save changes", style, onActivate, variant: ButtonVariant.Primary)'
				};
			case AccessibilityRole.Checkbox:
				{
					description: "A boolean selection control composed from ordinary Haxeon layout and paint nodes.",
					behavior: "Click or press Space to toggle. Checked state is reflected in the semantic value and state bits.",
					code: 'Checkbox("Show labels", checked, onChange)'
				};
			case AccessibilityRole.Radio:
				{
					description: "One option in an exclusive radio selection group.",
					behavior: "Arrow keys move between enabled options; Space or Enter selects the focused option.",
					code: 'RadioGroup(options, selected, onChange)'
				};
			case AccessibilityRole.TextField:
				{
					description: "An editable text control backed by Haxeon editor state and native text-input services.",
					behavior: "Pointer hit testing positions the caret; keyboard selection/editing and platform clipboard and IME are supported where available.",
					code: 'TextField(value, onChange, style, "Display name")'
				};
			case AccessibilityRole.Slider:
				{
					description: "A continuous range control with pointer, keyboard and semantic value support.",
					behavior: "Drag the thumb or track; arrow keys and accessibility increment/decrement adjust the snapped value.",
					code: 'Slider("Volume", value, 0.0, 1.0, 0.01, onChange)'
				};
			case AccessibilityRole.ScrollArea:
				{
					description: "A clipped viewport that translates persistent content using Haxeon-owned scroll state.",
					behavior: "Wheel, touch/drag, and semantic forward/back actions update the scroll controller.",
					code: 'ScrollView(content, style, ScrollAxis.Vertical)'
				};
			case AccessibilityRole.List, AccessibilityRole.ListItem:
				{
					description: "A list container or a realized item within a data-oriented view.",
					behavior: "The model-backed list builds only visible rows plus a small overscan window, preserves stable item keys, and exposes collection semantics.",
					code: 'ListView(model, style, controller, viewportHeight)'
				};
			case AccessibilityRole.Image:
				{
					description: "A rendered image with an optional accessible name.",
					behavior: "The image participates in normal layout, clipping and render order.",
					code: 'ImageView(image, "Profile photo")'
				};
			case AccessibilityRole.Heading:
				{
					description: "A heading that identifies a section of the current demo.",
					behavior: "Headings expose a navigable semantic role while rendering with the shared text pipeline.",
					code: 'Text("Section title", role: TextRole.Heading)'
				};
			case AccessibilityRole.Link:
				{
					description: "An inline or standalone interactive link inside text or navigation.",
					behavior: "Click or press Enter to follow the link target; hover and focus styling follow theme tokens.",
					code: 'TextSpan.link("Read docs", "docs")'
				};
			case AccessibilityRole.Group:
				{
					description: "A layout or grouping node in the Haxeon-owned render tree.",
					behavior: "It composes children and contributes resolved bounds, clipping and z-order without adding a native widget abstraction.",
					code: 'Column([Keyed("name", nameField)], LayoutStyle { childGap = 8.0 })'
				};
			case AccessibilityRole.Switch:
				{
					description: "A two-position control with switch semantics and Haxeon-owned checked state.",
					behavior: "Click or press Space to toggle. Checked state is announced as a switch value.",
					code: 'Toggle("Notifications", enabled, onChange)'
				};
			case AccessibilityRole.ComboBox:
				{
					description: "A typed selection control with either a compact trigger or an editable query field and a keyboard-navigable option list.",
					behavior: "Click or press Enter/Space to open. ComboBox text filters options; arrow keys move between enabled options; long lists scroll, Enter selects, Escape or an outside click closes, and the list stays anchored to the control.",
					code: 'ComboBox(options, selected, onChange)'
				};
			case AccessibilityRole.ProgressBar:
				{
					description: "A non-interactive determinate or indeterminate indicator driven by the shared animation scheduler.",
					behavior: "Determinate values animate visually while accessibility receives the current value immediately. Indeterminate mode reports busy state and respects reduced motion.",
					code: 'ProgressBar(value, 0.0, 1.0, "Upload progress", mode: ProgressMode.Indeterminate)'
				};
			case AccessibilityRole.Dialog:
				{
					description: "A modal surface for a focused task, composed above the application tree.",
					behavior: "Dismiss or complete the task with its controls; modal semantics and focus are exposed with the dialog.",
					code: 'Dialog("Confirm", content, onDismiss)'
				};
			case AccessibilityRole.Menu,
				AccessibilityRole.MenuBar, AccessibilityRole.MenuItem:
				{
					description: "A command surface or one of its actionable menu entries.",
					behavior: "Menu commands expose their labels, enabled state and activation action.",
					code: 'Menu([MenuItem("open", "Open", onOpen)], x, y, onDismiss)'
				};
			case AccessibilityRole.TabList,
				AccessibilityRole.Tab, AccessibilityRole.TabPanel:
				{
					description: "A tab navigation surface with an active tab and associated panel.",
					behavior: "Use arrow keys to move between tabs and Enter or Space to activate the focused tab.",
					code: 'Tabs([TabItem("general", "General", panel)], selected, onChange)'
				};
			case AccessibilityRole.Toolbar:
				{
					description: "A horizontal bar grouping related command buttons and controls.",
					behavior: "Supports keyboard focus traversal and compact command actions.",
					code: 'Toolbar([Keyed("save", Button("Save", onClick: onSave))])'
				};
			case AccessibilityRole.Tree, AccessibilityRole.TreeItem:
				{
					description: "A hierarchical outline view with expandable branches and stable node keys.",
					behavior: "Arrow keys navigate rows and expand or collapse branches; selection updates state.",
					code: 'TreeView(model, controller, style)'
				};
			case AccessibilityRole.Grid, AccessibilityRole.Row, AccessibilityRole.Cell,
				AccessibilityRole.ColumnHeader, AccessibilityRole.RowHeader:
				{
					description: "A structured tabular data surface with virtualized rows and column headers.",
					behavior: "Supports keyboard row navigation, sorting headers, and fixed-height virtualization.",
					code: 'TableView(columns, model, controller, style)'
				};
			case AccessibilityRole.Collection, AccessibilityRole.CollectionItem:
				{
					description: "A scrollable collection of repeating cards or items.",
					behavior: "Realizes visible items with stable keys and collection accessibility semantics.",
					code: 'ListView(model, style, controller, viewportHeight)'
				};
			case AccessibilityRole.Separator:
				{
					description: "A visual divider separating adjacent sections or resizable panes.",
					behavior: "Non-interactive unless hosted by a SplitView resize handle.",
					code: 'SplitView(leading, trailing, extent: 240.0)'
				};
			case AccessibilityRole.Status, AccessibilityRole.Alert:
				{
					description: "A live status or alert message communicating state changes to the user.",
					behavior: "Exposes status or alert semantics without stealing keyboard focus.",
					code: 'Text("Saved", color: theme.tokens.success, role: TextRole.Caption)'
				};
			case AccessibilityRole.Text:
				{
					description: "Shaped text rendered through the shared Haxeon text layout pipeline.",
					behavior: "Inherits font metrics from DefaultTextStyle and theme tokens unless overridden.",
					code: 'Text("Hello, Haxeon UI", role: TextRole.Body)'
				};
			default:
				primitiveDocs();
		};
	}

	static function primitiveDocs():{description:String, behavior:String, code:String} return {
		description: "A render primitive produced by a Haxeon widget or layout composition.",
		behavior: "Geometry and clipping are resolved natively; events and semantic identity remain connected to this Haxeon node.",
		code: 'Text("Hello, Haxeon UI")'
	};

	public static function roleName(role:Null<AccessibilityRole>):String {
		if (role == null)
			return "None";
		return switch role {
			case AccessibilityRole.Group:
				"Group";
			case AccessibilityRole.Button:
				"Button";
			case AccessibilityRole.Checkbox:
				"Checkbox";
			case AccessibilityRole.Radio:
				"Radio";
			case AccessibilityRole.Text:
				"Text";
			case AccessibilityRole.TextField:
				"TextField";
			case AccessibilityRole.Link:
				"Link";
			case AccessibilityRole.Image:
				"Image";
			case AccessibilityRole.Heading:
				"Heading";
			case AccessibilityRole.List:
				"List";
			case AccessibilityRole.ListItem:
				"ListItem";
			case AccessibilityRole.Slider:
				"Slider";
			case AccessibilityRole.ScrollArea:
				"ScrollArea";
			case AccessibilityRole.Dialog:
				"Dialog";
			case AccessibilityRole.Menu:
				"Menu";
			case AccessibilityRole.MenuBar:
				"MenuBar";
			case AccessibilityRole.MenuItem:
				"MenuItem";
			case AccessibilityRole.TabList:
				"TabList";
			case AccessibilityRole.Tab:
				"Tab";
			case AccessibilityRole.TabPanel:
				"TabPanel";
			case AccessibilityRole.Switch:
				"Switch";
			case AccessibilityRole.ProgressBar:
				"ProgressBar";
			case AccessibilityRole.ComboBox:
				"ComboBox";
			case AccessibilityRole.Collection:
				"Collection";
			case AccessibilityRole.CollectionItem:
				"CollectionItem";
			case AccessibilityRole.Grid:
				"Grid";
			case AccessibilityRole.Row:
				"Row";
			case AccessibilityRole.Cell:
				"Cell";
			case AccessibilityRole.ColumnHeader:
				"ColumnHeader";
			case AccessibilityRole.RowHeader:
				"RowHeader";
			case AccessibilityRole.Tree:
				"Tree";
			case AccessibilityRole.TreeItem:
				"TreeItem";
			case AccessibilityRole.Separator:
				"Separator";
			case AccessibilityRole.Toolbar:
				"Toolbar";
			case AccessibilityRole.Status:
				"Status";
			case AccessibilityRole.Alert:
				"Alert";
			default:
				"Text";
		};
	}

	public static function visualName(kind:LayoutVisualKind):String {
		return switch kind {
			case LayoutVisualKind.Box:
				"Box";
			case LayoutVisualKind.Text:
				"Text";
			case LayoutVisualKind.Image:
				"Image";
			case LayoutVisualKind.Custom:
				"Custom";
		};
	}

	public static function semanticStateNames(states:AccessibilityState):String {
		var values:Array<String> = [];
		if (states.contains(AccessibilityState.Focusable)) values.push("Focusable");
		if (states.contains(AccessibilityState.Focused)) values.push("Focused");
		if (states.contains(AccessibilityState.Selected)) values.push("Selected");
		if (states.contains(AccessibilityState.Checked)) values.push("Checked");
		if (states.contains(AccessibilityState.Disabled)) values.push("Disabled");
		if (states.contains(AccessibilityState.ReadOnly)) values.push("ReadOnly");
		if (states.contains(AccessibilityState.Multiline)) values.push("Multiline");
		if (states.contains(AccessibilityState.Password)) values.push("Password");
		if (states.contains(AccessibilityState.Expanded)) values.push("Expanded");
		return values.length == 0 ? "(none)" : values.join(", ");
	}

	public static function actionNames(actions:AccessibilityAction):String {
		var values:Array<String> = [];
		if (actions.contains(AccessibilityAction.Activate)) values.push("Activate");
		if (actions.contains(AccessibilityAction.Focus)) values.push("Focus");
		if (actions.contains(AccessibilityAction.SetValue)) values.push("SetValue");
		if (actions.contains(AccessibilityAction.SetSelection)) values.push("SetSelection");
		if (actions.contains(AccessibilityAction.Increment)) values.push("Increment");
		if (actions.contains(AccessibilityAction.Decrement)) values.push("Decrement");
		if (actions.contains(AccessibilityAction.ScrollForward)) values.push("ScrollForward");
		if (actions.contains(AccessibilityAction.ScrollBackward)) values.push("ScrollBackward");
		if (actions.contains(AccessibilityAction.MoveNext)) values.push("MoveNext");
		if (actions.contains(AccessibilityAction.MovePrevious)) values.push("MovePrevious");
		return values.length == 0 ? "(none)" : values.join(", ");
	}

	public static function rectText(rect:Rect):String return '${rect.x.toInt()},${rect.y.toInt()} ${rect.width.toInt()}×${rect.height.toInt()}';
}
