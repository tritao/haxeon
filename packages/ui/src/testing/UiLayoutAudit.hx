package haxeon.ui.testing;

import haxeon.ui.FontCollection;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutStyle.LayoutDirection;
import haxeon.ui.Rect;
import haxeon.ui.TextLayout;
import haxeon.ui.TextStyle.FontWeight;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RenderNode.LayoutVisualKind;
import haxeon.ui.core.RenderNode.TextTruncation;
import haxeon.ui.semantics.Semantics.AccessibilityAction;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.semantics.Semantics.AccessibilityState;

/** Layout, naming, and readability checks performed by `UiLayoutAudit.inspect`. */
enum UiRule {
	/** An interactive control visible on screen has no accessible name. */
	UnlabeledControl;

	/** A control extends past its clip or the viewport without a scroll container to reveal it. */
	OffscreenControl;

	/** A drawn control has zero width or height and cannot be seen or clicked. */
	ZeroSizeControl;

	/** A text node does not fit its layout box or is clipped horizontally by a non-scrolling container. */
	TextOverflow;

	/** Two or more visible controls share the same role and accessible name. */
	DuplicateLabel;

	/** Visible text fails WCAG 2.1 contrast against its effective composited ancestor background. */
	LowContrast;

	/** A short form label in a horizontal property row wraps across multiple lines at desktop width. */
	WrappedFormLabel;
}

/** One layout, naming, or contrast issue found in a submitted frame. */
class UiFinding {
	/** The rule that flagged this node. */
	public final rule:UiRule;

	/** The control or text it is about, such as `button "Save"`. */
	public final subject:String;

	/** Where it is in the window: the named panels and containers around it. */
	public final place:String;

	/** What is wrong, with measured sizes or contrast values. */
	public final detail:String;

	/** The node's viewport bounds at the time of inspection. */
	public final bounds:Rect;

	/** Creates a finding for `rule` at `bounds`. */
	public function new(rule:UiRule, subject:String, place:String, detail:String, bounds:Rect) {
		this.rule = rule;
		this.subject = subject;
		this.place = place;
		this.detail = detail;
		this.bounds = bounds;
	}

	/** A stable identity key for the same issue across frames whose measurements may shift. */
	public function key():String return UiLayoutAudit.ruleName(rule) + "\n" + subject + "\n" + place;

	/** Formats this finding as a single human-readable line with rounded bounds. */
	public function toString():String {
		final box = Math.round(bounds.x) + "," + Math.round(bounds.y) + " " + Math.round(bounds.width) + "x"
			+ Math.round(bounds.height);
		return UiLayoutAudit.ruleName(rule) + ": " + subject + (place == "" ? "" : " in " + place) + " [" + box
			+ "]: " + detail;
	}
}

/** Summary of inspecting one submitted frame with `UiLayoutAudit.inspect`. */
class UiAuditReport {
	/** All issues detected in the inspected frame. */
	public final findings:Array<UiFinding>;

	/** Number of interactive controls checked. */
	public final controls:Int;

	/** Number of visible text nodes checked. */
	public final texts:Int;

	/** Texts shortened with an ellipsis by design, which are not reported as findings. */
	public final ellipsized:Int;

	/** Multi-style text nodes (`textRuns != null`), which are not measured. */
	public final unmeasured:Int;

	/** Creates an audit report for a single inspected frame. */
	public function new(findings:Array<UiFinding>, controls:Int, texts:Int, ellipsized:Int, unmeasured:Int) {
		this.findings = findings;
		this.controls = controls;
		this.texts = texts;
		this.ellipsized = ellipsized;
		this.unmeasured = unmeasured;
	}

	/** Number of findings matching `rule`. */
	public function count(rule:UiRule):Int return [for (finding in findings) if (finding.rule == rule) finding].length;

	/** Formats the summary counts and every finding as a multi-line string. */
	public function format():String {
		final lines = ['$controls controls and $texts texts checked ($ellipsized ellipsized, $unmeasured unmeasured), '
			+ '${findings.length} findings'];
		for (finding in findings) lines.push("  - " + finding.toString());
		return lines.join("\n");
	}
}

/**
 * Checks a submitted `RenderNode` tree for layout, naming, overflow, duplicate-label, contrast, and wrapped form-label
 * mistakes. Content reachable inside a scroll area is not flagged as off screen, and while a modal dialog or menu is
 * open only that topmost modal subtree is inspected.
 */
class UiLayoutAudit {
	/** Layout snaps to whole pixels, so smaller differences are rounding. */
	static inline final TOLERANCE = 1.5;

	static inline final DESKTOP_MIN_WIDTH = 1280.0;
	static inline final WRAP_HEIGHT_RATIO = 1.6;
	static inline final MAX_FORM_LABEL_CHARS = 18;
	static final HEX_DIGITS = ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "a", "b", "c", "d", "e", "f"];

	final frame:LayoutFrame;
	final fonts:FontCollection;
	final findings:Array<UiFinding> = [];
	final named:Map<String, Array<RenderNode>> = Map();
	final names:Array<String> = [];
	var controls = 0;
	var texts = 0;
	var ellipsized = 0;
	var unmeasured = 0;

	function new(frame:LayoutFrame, fonts:FontCollection) {
		this.frame = frame;
		this.fonts = fonts;
	}

	/** Audits `root` within `frame`, measuring single-style text nodes with `fonts`. */
	public static function inspect(root:RenderNode, frame:LayoutFrame, fonts:FontCollection):UiAuditReport {
		final audit = new UiLayoutAudit(frame, fonts);
		audit.visit(modalOf(root) ?? root);
		audit.reportDuplicates();
		return new UiAuditReport(audit.findings, audit.controls, audit.texts, audit.ellipsized, audit.unmeasured);
	}

	/** The kebab-case identifier used for `rule` in reports and finding keys. */
	public static function ruleName(rule:UiRule):String return switch rule {
		case UnlabeledControl: "unlabeled-control";
		case OffscreenControl: "offscreen-control";
		case ZeroSizeControl: "zero-size-control";
		case TextOverflow: "text-overflow";
		case DuplicateLabel: "duplicate-label";
		case LowContrast: "low-contrast";
		case WrappedFormLabel: "wrapped-form-label";
	}

	/** The portion of `node` visible inside its ancestor clip rects and `frame`. */
	public static function shownBounds(node:RenderNode, frame:LayoutFrame):Rect {
		final bounds = node.clippedViewportBounds();
		final left = Math.max(0.0, bounds.x);
		final top = Math.max(0.0, bounds.y);
		final right = Math.min(frame.width, bounds.x + bounds.width);
		final bottom = Math.min(frame.height, bounds.y + bounds.height);
		return Rect(left, top, Math.max(0.0, right - left), Math.max(0.0, bottom - top));
	}

	/** Whether `node` is an interactive control (takes focus or exposes an actionable semantic). */
	public static function isInteractive(node:RenderNode):Bool {
		final semantics = node.semantics;
		if (semantics == null) return node.focusable;
		final role = semantics.role;
		if (role == AccessibilityRole.ScrollArea || role == AccessibilityRole.Menu || role == AccessibilityRole.List
			|| role == AccessibilityRole.Dialog || role == AccessibilityRole.Tree || role == AccessibilityRole.TabList
			|| role == AccessibilityRole.Collection || role == AccessibilityRole.Grid) {
			return false;
		}
		if (node.focusable) return true;
		final actions = semantics.actions;
		return actions.contains(AccessibilityAction.Activate) || actions.contains(AccessibilityAction.Toggle)
			|| actions.contains(AccessibilityAction.Select) || actions.contains(AccessibilityAction.SetValue)
			|| actions.contains(AccessibilityAction.Increment) || actions.contains(AccessibilityAction.Expand);
	}

	/** Whether `node` and every ancestor accept input. */
	public static function isEnabled(node:RenderNode):Bool {
		var current:Null<RenderNode> = node;
		while (current != null) {
			final semantics = current.semantics;
			if (!current.enabled || (semantics != null && semantics.states.contains(AccessibilityState.Disabled)))
				return false;
			current = current.parent;
		}
		return true;
	}

	/** Human-readable description of `node`, such as `button "Save"`. */
	public static function describe(node:RenderNode):String {
		final semantics = node.semantics;
		if (semantics == null) {
			return node.text != "" ? 'text "${node.text}"' : "unnamed " + (node.styleType ?? "node");
		}
		final label = semantics.label;
		return roleName(semantics.role) + (label == null || label == "" ? " without a name" : ' "$label"');
	}

	/** Human-readable name for an `AccessibilityRole`. */
	public static function roleName(role:AccessibilityRole):String return switch role {
		case AccessibilityRole.Text: "text";
		case AccessibilityRole.Button: "button";
		case AccessibilityRole.Checkbox: "checkbox";
		case AccessibilityRole.Radio: "radio button";
		case AccessibilityRole.Switch: "switch";
		case AccessibilityRole.Slider: "slider";
		case AccessibilityRole.TextField: "text field";
		case AccessibilityRole.ComboBox: "combo box";
		case AccessibilityRole.Link: "link";
		case AccessibilityRole.Tab: "tab";
		case AccessibilityRole.MenuItem: "menu item";
		case AccessibilityRole.ListItem: "list item";
		case AccessibilityRole.TreeItem: "tree item";
		case AccessibilityRole.CollectionItem: "collection item";
		case AccessibilityRole.Cell: "cell";
		case AccessibilityRole.ColumnHeader: "column header";
		case AccessibilityRole.Separator: "separator";
		case AccessibilityRole.Dialog: "dialog";
		case AccessibilityRole.ScrollArea: "scroll area";
		case AccessibilityRole.Group: "group";
		case AccessibilityRole.Image: "image";
		case AccessibilityRole.TabList: "tab list";
		case AccessibilityRole.TabPanel: "panel";
		case AccessibilityRole.Menu: "menu";
		case AccessibilityRole.Tree: "tree";
		default: "control";
	};

	/** The topmost drawn modal node (which paints last), or null when none is open. */
	static function modalOf(root:RenderNode):Null<RenderNode> {
		var found:Null<RenderNode> = null;
		root.walk(node -> {
			final semantics = node.semantics;
			if (semantics != null && semantics.states.contains(AccessibilityState.Modal) && node.isDrawn())
				found = node;
		});
		return found;
	}

	function visit(node:RenderNode):Void {
		if (!node.isLaidOut() || !node.style.visible) return;
		if (isInteractive(node)) checkControl(node);
		if (node.visualKind == LayoutVisualKind.Text && node.text != "") checkText(node);
		for (child in node.children) visit(child);
	}

	function checkControl(node:RenderNode):Void {
		if (!node.isDrawn() || isScrollbar(node)) return;
		controls++;
		final semantics = node.semantics;
		final label = semantics?.label;
		final bounds = node.viewportBounds();
		if (bounds.width <= 0.0 || bounds.height <= 0.0) {
			report(ZeroSizeControl, node, "it has no area to see or click");
			return;
		}
		final shown = shownBounds(node, frame);
		final seen = shown.width > 0.0 && shown.height > 0.0;
		if (seen && (label == null || label.trim() == ""))
			report(UnlabeledControl, node, "it has no accessible name");
		final hidden = lost(node, bounds, shown);
		if (hidden.x > TOLERANCE || hidden.y > TOLERANCE) {
			report(OffscreenControl, node, (seen ? "it is cut off by " : "it is out of reach, beyond the edge by ")
				+ pixels(hidden.x) + " x " + pixels(hidden.y) + ", and nothing scrolls it into view");
		}
		if (seen && semantics != null && label != null && label.trim() != ""
			&& semantics.role != AccessibilityRole.Separator) {
			final name = describe(node);
			final same = named.get(name);
			if (same == null) {
				named.set(name, [node]);
				names.push(name);
			} else {
				same.push(node);
			}
		}
	}

	/** A scroll view's own thumb: present only while scrollable and named alike everywhere. */
	static function isScrollbar(node:RenderNode):Bool {
		final semantics = node.semantics;
		return semantics != null && semantics.role == AccessibilityRole.Slider && node.styleType == "scrollbar-thumb";
	}

	/** How much of `bounds` is not shown on each axis, excluding axes covered by a scroll ancestor. */
	static function lost(node:RenderNode, bounds:Rect, shown:Rect):{x:Float, y:Float} {
		final scrolls = scrollAxes(node);
		return {
			x: scrolls.x ? 0.0 : bounds.width - shown.width,
			y: scrolls.y ? 0.0 : bounds.height - shown.height
		};
	}

	static function scrollAxes(node:RenderNode):{x:Bool, y:Bool} {
		var x = false;
		var y = false;
		var current:Null<RenderNode> = node;
		while (current != null) {
			final viewport = current.parent;
			if (current.scroll != null && viewport != null) {
				// A vertical scroll area may clip its width too, but only content wider than it scrolls sideways.
				if (viewport.style.clipVertical) y = true;
				if (viewport.style.clipHorizontal && !viewport.style.clipVertical) x = true;
			}
			current = viewport;
		}
		return {x: x, y: y};
	}

	function checkText(node:RenderNode):Void {
		if (!node.isDrawn()) return;
		final shown = shownBounds(node, frame);
		final bounds = node.viewportBounds();
		// Text scrolled or clipped entirely away is not on this screen; text squeezed to nothing is.
		if (bounds.width > 0.0 && bounds.height > 0.0 && (shown.width <= 0.0 || shown.height <= 0.0)) return;
		texts++;
		checkContrast(node);
		if (node.truncation != TextTruncation.None) {
			final resolved = node.resolved;
			if (resolved != null && resolved.shownText != null && resolved.shownText != node.text) ellipsized++;
			return;
		}
		checkWrappedFormLabel(node);
		if (node.textRuns != null) {
			unmeasured++;
			return;
		}
		final resolved = node.resolved;
		if (resolved == null) return;
		final padding = node.style.padding;
		final width = resolved.width - padding.left - padding.right;
		final height = resolved.height - padding.top - padding.bottom;
		if (width <= 0.0) {
			report(TextOverflow, node, "it is given no width");
			return;
		}
		final layout = TextLayout.create(fonts, node.text, width, node.textStyle, node.paragraphStyle);
		final needed = layout.measure();
		layout.dispose();
		if (needed.width > width + TOLERANCE || needed.height > height + TOLERANCE) {
			report(TextOverflow, node, "it needs " + pixels(needed.width) + " x " + pixels(needed.height)
				+ " but is given " + pixels(width) + " x " + pixels(height));
			return;
		}
		// The box may be big enough and still reach past the panel that clips it; only its glyphs matter there.
		final axes = scrollAxes(node);
		final cut = axes.x ? 0.0 : needed.width - Math.max(0.0, shown.width);
		if (cut > TOLERANCE) report(TextOverflow, node, "its container cuts off " + pixels(cut) + " of its width");
	}

	/** Checks WCAG 2.1 contrast of `node.textColor` against the effective composited ancestor background. */
	function checkContrast(node:RenderNode):Void {
		final fg = node.textColor;
		if (fg.alpha < 0.05) return;
		final chain:Array<RenderNode> = [];
		var current:Null<RenderNode> = node;
		while (current != null) {
			final semantics = current.semantics;
			if (semantics != null && semantics.states.contains(AccessibilityState.Disabled)) return;
			chain.unshift(current);
			current = current.parent;
		}
		var bgR = 1.0;
		var bgG = 1.0;
		var bgB = 1.0;
		var hasBg = false;
		var overCustom = false;
		for (ancestor in chain) {
			if (ancestor.visualKind == LayoutVisualKind.Custom) overCustom = true;
			final bg = ancestor.style.background;
			if (bg.alpha > 0.01) {
				final a = bg.alpha;
				if (!hasBg && a >= 0.99) {
					bgR = bg.red;
					bgG = bg.green;
					bgB = bg.blue;
				} else {
					bgR = bg.red * a + bgR * (1.0 - a);
					bgG = bg.green * a + bgG * (1.0 - a);
					bgB = bg.blue * a + bgB * (1.0 - a);
				}
				if (a >= 0.85) {
					hasBg = true;
					overCustom = false;
				}
			}
		}
		if (!hasBg || overCustom) return;
		final fgR = fg.red * fg.alpha + bgR * (1.0 - fg.alpha);
		final fgG = fg.green * fg.alpha + bgG * (1.0 - fg.alpha);
		final fgB = fg.blue * fg.alpha + bgB * (1.0 - fg.alpha);
		final ratio = contrastRatio(luminance(fgR, fgG, fgB), luminance(bgR, bgG, bgB));
		final size = node.textStyle.fontSize;
		final bold = node.textStyle.fontWeight == FontWeight.Bold || node.textStyle.fontWeight == FontWeight.SemiBold;
		final minRatio = (size >= 18.0 || (size >= 14.0 && bold)) ? 3.0 : 4.5;
		if (ratio < minRatio) {
			report(LowContrast, node, 'contrast ${ratio.roundTo(2)}:1 is below ${minRatio}:1 '
				+ '(fg ${hexColor(fgR, fgG, fgB)} on bg ${hexColor(bgR, bgG, bgB)})');
		}
	}

	/** Flags short form field labels that wrap across multiple lines at desktop window widths. */
	function checkWrappedFormLabel(node:RenderNode):Void {
		if (frame.width < DESKTOP_MIN_WIDTH) return;
		if (!isFormLabel(node)) return;
		final resolved = node.resolved;
		if (resolved == null) return;
		final padding = node.style.padding;
		final contentHeight = resolved.height - padding.top - padding.bottom;
		if (contentHeight <= node.textStyle.fontSize * 1.4) return;
		final explicitLine = node.paragraphStyle.lineHeight;
		final lineHeight = if (explicitLine != null && explicitLine > 0.0) {
			explicitLine;
		} else {
			final single = TextLayout.create(fonts, node.text, 10000.0, node.textStyle,
				node.paragraphStyle.withWrap(TextWrap.None));
			final measured = single.measure().height;
			single.dispose();
			measured > 0.0 ? measured : node.textStyle.fontSize * 1.25;
		};
		if (contentHeight > lineHeight * WRAP_HEIGHT_RATIO) {
			report(WrappedFormLabel, node, 'form label wraps across multiple lines ('
				+ pixels(contentHeight) + ' height vs ' + pixels(lineHeight) + ' line height in '
				+ pixels(resolved.width) + ' width)');
		}
	}

	static function isFormLabel(node:RenderNode):Bool {
		final text = node.text.trim();
		if (text == "" || text.contains("\n") || text.codePointCount() > MAX_FORM_LABEL_CHARS) return false;
		if (text.endsWith(".") || text.endsWith("!") || text.endsWith("?")) return false;
		if (isInsideInteractive(node)) return false;
		final parent = node.parent;
		if (parent == null || parent.style.direction != LayoutDirection.LeftToRight) return false;
		if (parent.children.length < 2 || parent.children[0] != node) return false;
		final inPropertyRow = parent.styleId == "row"
			|| (parent.parent != null && parent.parent.styleId == "row");
		if (inPropertyRow) return hasSiblingMatching(parent, node, isInteractive);
		return hasSiblingMatching(parent, node, isFormInput);
	}

	static function isInsideInteractive(node:RenderNode):Bool {
		var current = node.parent;
		while (current != null) {
			if (isInteractive(current)) return true;
			current = current.parent;
		}
		return false;
	}

	static function isFormInput(node:RenderNode):Bool {
		final semantics = node.semantics;
		if (semantics == null) return false;
		return switch semantics.role {
			case AccessibilityRole.TextField | AccessibilityRole.ComboBox | AccessibilityRole.Checkbox
				| AccessibilityRole.Radio | AccessibilityRole.Switch | AccessibilityRole.Slider:
				true;
			default:
				false;
		};
	}

	static function hasSiblingMatching(parent:RenderNode, skip:RenderNode, predicate:(RenderNode) -> Bool):Bool {
		for (child in parent.children) {
			if (child == skip) continue;
			if (subtreeMatches(child, predicate)) return true;
		}
		return false;
	}

	static function subtreeMatches(root:RenderNode, predicate:(RenderNode) -> Bool):Bool {
		if (predicate(root)) return true;
		for (child in root.children) {
			if (subtreeMatches(child, predicate)) return true;
		}
		return false;
	}

	static function linearize(c:Float):Float
		return c <= 0.03928 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4);

	static function luminance(r:Float, g:Float, b:Float):Float
		return 0.2126 * linearize(r) + 0.7152 * linearize(g) + 0.0722 * linearize(b);

	static function contrastRatio(l1:Float, l2:Float):Float
		return (Math.max(l1, l2) + 0.05) / (Math.min(l1, l2) + 0.05);

	static function clampByte(v:Float):Int {
		final n = Math.round(v * 255.0);
		if (n < 0) return 0;
		if (n > 255) return 255;
		return n;
	}

	static function hexColor(r:Float, g:Float, b:Float):String
		return "#" + hexByte(clampByte(r)) + hexByte(clampByte(g)) + hexByte(clampByte(b));

	static function hexByte(v:Int):String
		return HEX_DIGITS[(v >> 4) & 0xf] + HEX_DIGITS[v & 0xf];

	function reportDuplicates():Void {
		for (name in names) {
			final nodes = named.get(name);
			if (nodes == null || nodes.length < 2) continue;
			final places = [for (node in nodes) place(node)];
			findings.push(new UiFinding(DuplicateLabel, name, "", nodes.length + " visible controls share this name: "
				+ [for (index => where in places)(where == "" ? "window" : where) + " at "
				+ Math.round(nodes[index].viewportBounds().x) + ","
				+ Math.round(nodes[index].viewportBounds().y)].join("; "), nodes[0].viewportBounds()));
		}
	}

	function report(rule:UiRule, node:RenderNode, detail:String):Void
		findings.push(new UiFinding(rule, describe(node), place(node), detail, node.viewportBounds()));

	/** The named containers around `node`, outermost first. */
	static function place(node:RenderNode):String {
		final result:Array<String> = [];
		var current = node.parent;
		while (current != null) {
			final semantics = current.semantics;
			final label = semantics?.label;
			if (semantics != null && label != null && label != "" && semantics.role != AccessibilityRole.Text)
				result.unshift(describe(current));
			current = current.parent;
		}
		return result.join(" > ");
	}

	static function pixels(value:Float):String return value.roundTo(1) + "px";
}
