package haxeon.ui.properties;

import haxeon.ui.Length;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleClass;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.scroll.ScrollView;

import haxeon.platform.app.PlatformClock;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Handler;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.View;
import haxeon.ui.icons.IconName;
import haxeon.ui.properties.PropertyDescriptor;
import haxeon.ui.properties.PropertyEditor.PropertyEditorState;
import haxeon.ui.properties.PropertyEditorRegistry;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleSheet.StyleRule;
import haxeon.ui.style.StyleState;
import haxeon.ui.style.StyleValue;
import haxeon.ui.theme.ThemeRules;
import haxeon.ui.theme.ThemeTokens;

/**
 * Shared scrollable inspector composition.
 *
 * Descriptors remain application-owned. This view only groups them into
 * stable sections and delegates row editing to PropertyEditor, preserving the
 * same binding, validation, custom-extension, and undo behavior.
 */
struct PropertyInspector implements Stateful<PropertyInspectorMount> implements Equatable {
	/** The kind of component it is, "property-inspector". */
	public static final Kind = StyleType("property-inspector");

	/** The class of a section's header button. */
	public static final SectionHeaderClass = StyleClass("inspector-section-header");

	/** The theme's rules for section headers, over its tokens. */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.rule(ThemeRules.select(Button.Kind, SectionHeaderClass), [
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.surfaceSunken),
			StyleValue.borderWidth(0.0),
			StyleValue.radiusToken(\ThemeTokens.radiusSmall)
		]),
		ThemeRules.background(Button.Kind, \ThemeTokens.surfaceHover, SectionHeaderClass, StyleState.Hovered),
		ThemeRules.border(Button.Kind, \ThemeTokens.focusRing, 1.0, SectionHeaderClass, StyleState.FocusVisible)
	];

	/** The properties shown when there are no sections. */
	public final descriptors:Array<PropertyDescriptor>;

	/** The properties grouped under collapsible headings. */
	public final sections:Array<PropertyInspectorSection>;

	/** The inspector's box. */
	public final style:LayoutStyle;

	/** Which control edits each kind of value, including the application's own. */
	public final registry:PropertyEditorRegistry;

	/**
	 * The caller's state of the inspector, which outlives its mount: open sections, each row's draft, error and edit in flight,
	 * and the scroll position. With none, the inspector keeps its own while it is mounted.
	 */
	public final controller:Null<PropertyInspectorController>;

	/** Whether the rows take input. */
	public final enabled:Bool;

	/** The label column's width, in logical pixels. Values `<= 0` auto-size from the widest visible row label. */
	public final labelWidth:Float;

	/** Whether labels sit above their controls rather than beside them, for narrow panes. */
	public final stackedRows:Bool;

	/** Text that filters the rows by label. */
	public final searchQuery:String;
	/** Disable when a parent pane already owns scrolling. */
	public final scrollable:Bool;

	/** Whether the scrollbar is shown when the content overflows. */
	public final showScrollbar:Bool;

	/** The inspector's accessible name. */
	public final label:Null<String>;

	/** Called with a section's ID and whether it is now expanded, when the user toggles it. */
	public final onSectionExpanded:Null<(String, Bool) -> Void>;

	/**
	 * An inspector of `sections`, or of `descriptors` grouped by category when there are none. Each section opens as its
	 * `expanded` gives, and again whenever a later description gives a different value.
	 */
	public function new(?descriptors:Array<PropertyDescriptor>,
			?style:LayoutStyle,
			?registry:PropertyEditorRegistry,
			?sections:Array<PropertyInspectorSection>,
			?controller:PropertyInspectorController,
			?label:String,
			enabled:Bool = true,
			labelWidth:Float = 140.0,
			stackedRows:Bool = false,
			searchQuery:String = "",
			scrollable:Bool = true,
			showScrollbar:Bool = true,
			?onSectionExpanded:(String, Bool) -> Void) {
		this.registry = registry ?? PropertyEditorRegistry();
		this.sections = sections == null ? groupDescriptors(descriptors ?? []) : sections.copy();
		if (this.sections.length == 0) throw Exception("Property inspectors require at least one section");
		this.descriptors = collectDescriptors(this.sections);
		if (descriptors != null && sections != null) validateDescriptorSet(descriptors, this.descriptors);
		this.style = defaultStyle().overriddenBy(style);
		this.controller = controller;
		this.label = label ?? "Inspector";
		var sectionIds:Map<String, Bool> = Map(), descriptorIds:Map<String, Bool> = Map();
		for (section in this.sections) {
			if (sectionIds.exists(section.id)) throw Exception("Inspector section IDs must be unique");
			sectionIds.set(section.id, true);
			for (descriptor in section.descriptors) {
				if (descriptorIds.exists(descriptor.id))
					throw Exception("Inspector descriptor IDs must be unique across sections");
				descriptorIds.set(descriptor.id, true);
			}
		}
		this.enabled = enabled;
		this.labelWidth = labelWidth;
		this.stackedRows = stackedRows;
		this.searchQuery = searchQuery;
		this.scrollable = scrollable;
		this.showScrollbar = showScrollbar;
		this.onSectionExpanded = onSectionExpanded;
	}

	public function kind():StyleType
		return Kind;

	/**
	 * Whether `other` describes the same PropertyInspector. Hand-written: its descriptors are collected from its sections,
	 * which are compared instead.
	 */
	public function equals(other:PropertyInspector):Bool {
		if (registry != other.registry || controller != other.controller || enabled != other.enabled
			|| labelWidth != other.labelWidth || stackedRows != other.stackedRows || searchQuery != other.searchQuery
			|| scrollable != other.scrollable || showScrollbar != other.showScrollbar || label != other.label
			|| onSectionExpanded != other.onSectionExpanded || sections.length != other.sections.length
			|| std.Diff.mask(style, other.style) != 0) {
			return false;
		}
		for (index in 0...sections.length) {
			if (!sections[index].same(other.sections[index])) return false;
		}
		return true;
	}

	public function createState(context:BuildContext):PropertyInspectorMount {
		var mount = PropertyInspectorMount();
		mount.controllerOf(this).take(sections);
		return mount;
	}

	public function updateState(mount:PropertyInspectorMount):Void
		mount.controllerOf(this).take(sections);

	public function body(context:BuildContext, mount:PropertyInspectorMount):ViewRoot {
		var observed = context.buildProbe != null;
		var started = observed ? PlatformClock.now() : 0.0;
		var state = mount.controllerOf(this);
		var result = {var children: Array<Keyed> = [];
		var effectiveLabelWidth = labelWidth;
		if (labelWidth <= 0.0 && !stackedRows) {
			var expandedDescriptors:Array<PropertyDescriptor> = [];
			for (section in sections) {
				if (state.isExpanded(section.id)) {
					for (descriptor in section.descriptors) expandedDescriptors.push(descriptor);
				}
			}
			effectiveLabelWidth = PropertyEditor.measureLabelWidth(expandedDescriptors, context);
		}
		for (section in sections) {
			var expanded = state.isExpanded(section.id), id = section.id;
			var header = PropertyInspectorSectionHeader(section.label, expanded, () -> {
				if (state.setExpanded(id, !expanded) && onSectionExpanded != null) onSectionExpanded(id, !expanded);
			});
			children.push(Keyed("section:" + section.id + ":header", header));
			if (expanded) {
				children.push(Keyed("section:" + section.id + ":body",
					PropertyEditor(section.descriptors, null, registry, enabled, effectiveLabelWidth,
					stackedRows, searchQuery, false, state.editState(section.id))));
			}
		}
		var contentStyle = scrollable ? LayoutStyle() : style;
		if (scrollable) {
			contentStyle.width = LayoutAxis.grow();
			contentStyle.height = LayoutAxis.fit();
		}
		contentStyle.childGap = 6.0;
		var content = Column(children, contentStyle);
		if (scrollable) {
			ScrollView(content, style, ScrollAxis.Vertical, state.scroll,
				showScrollbar:, label:).build(context);
		}
		else {
			var group = haxeon.ui.core.RootModifier();
			group.semantics = Semantics(AccessibilityRole.Group, label);
			context.build(content, group);
		}
		};
		if (observed) context.reportBuild("inspector", 0.0, PlatformClock.now() - started, result);
		return result;
	}

	static function groupDescriptors(descriptors:Array<PropertyDescriptor>):Array<PropertyInspectorSection> {
		var ids:Array<String> = [];
		var labels:Array<String> = [];
		var groups:Array<Array<PropertyDescriptor>> = [];
		var groupOf:Map<String, Int> = Map();
		for (descriptor in descriptors ?? []) {
			if (descriptor == null) throw Exception("Inspector descriptors cannot be null");
			var category = (descriptor.category == null
				|| descriptor.category.isEmpty()) ? "General" : descriptor.category;
			var id = category == "General" ? "general" : "category:" + category;
			var group = groupOf.get(id);
			if (group == null) {
				group = groups.length;
				groupOf.set(id, group);
				ids.push(id);
				labels.push(category);
				groups.push([]);
			}
			groups[group].push(descriptor);
		}
		return [for (index in 0...groups.length) PropertyInspectorSection(ids[index], labels[index],
			groups[index])];
	}

	static function collectDescriptors(sections:Array<PropertyInspectorSection>):Array<PropertyDescriptor> {
		var result:Array<PropertyDescriptor> = [];
		for (section in sections) {
			if (section == null) throw Exception("Inspector sections cannot be null");
			else for (descriptor in section.descriptors) result.push(descriptor);
		}
		return result;
	}

	static function validateDescriptorSet(expected:Array<PropertyDescriptor>, actual:Array<PropertyDescriptor>):Void {
		if (expected.length != actual.length) throw Exception("Inspector descriptors must match its sections");
		var ids:Map<String, Bool> = Map();
		for (descriptor in expected) {
			if (descriptor == null
				|| ids.exists(descriptor.id)) {
				throw Exception("Inspector descriptor IDs must be unique");
			}
			ids.set(descriptor.id, true);
		}
		for (descriptor in actual) {
			if (!ids.exists(descriptor.id))
				throw Exception("Inspector descriptors must match its sections");
		}
	}

	static function defaultStyle():LayoutStyle {
		var result = LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()};
		return result;
	}
}

private struct PropertyInspectorSectionHeader implements View implements Equatable {
	final onToggle:Handler<() -> Void>;

	public function new(final label:String, final expanded:Bool, escaping onToggle:() -> Void) {
		this.onToggle = Handler(onToggle);
	}

	public function build(context:BuildContext):ViewRoot {
		var style = LayoutStyle();
		style.width = LayoutAxis.grow();
		// Keep the header's text inside its available width when the dock narrows.
		style.clipHorizontal = true;
		var button = Button(label,
			style,
			() -> onToggle.call(),
			variant: ButtonVariant.Secondary,
			classes: [PropertyInspector.SectionHeaderClass],
			leadingIcon: expanded ? IconName.ChevronDown : IconName.ChevronRight,
			iconSize: Length.rem(0.875));
		return button.build(context);
	}
}

/** What a mounted inspector keeps: the state it was given, or its own when it was given none. */
private class PropertyInspectorMount {
	var own:Null<PropertyInspectorController> = null;

	public function new() {}

	public function controllerOf(view:PropertyInspector):PropertyInspectorController {
		var given = view.controller;
		if (given != null) return given;
		var kept = own;
		if (kept == null) own = kept = PropertyInspectorController();
		return kept;
	}
}

/**
 * A property inspector's state: which of its sections are open, by section id, each row's draft, error and edit in flight,
 * and its scroll position. An inspector keeps one while it is mounted; a caller that keeps one and gives it to each
 * description (`PropertyInspector.controller`) carries the state across mounts, for example one per selected object, so
 * that selecting an object again shows it as it was left. One mounted inspector uses it at a time.
 */
class PropertyInspectorController implements Observable {
	/**
	 * The sections the user opened or closed, each kept until its description changes. `setExpanded` replaces the map,
	 * from input, so `isExpanded` readers track it; `take` only drops entries in place, during the build that the
	 * description change makes anyway.
	 */
	var overrides:Map<String, Bool> = Map();
	/** What each described section's description says, as of the latest build. */
	@:unobservable var given:Map<String, Bool> = Map();
	@:unobservable final editors:Map<String, PropertyEditorState> = Map();

	/** The inspector's scroll position, or its parent's when the parent scrolls it (`PropertyInspector.scrollable` false). */
	@:unobservable public final scroll:ScrollController;

	/** A state with every section as its description gives, scrolled by `scroll`, or by a scroll position of its own. */
	public function new(?scroll:ScrollController) {
		this.scroll = scroll ?? ScrollController();
	}

	/**
	 * Takes the sections a build describes: a section whose description changed, or that is gone, loses the user's
	 * toggle, and one that is gone its edit state. It runs inside the build, so it writes no field a reader tracks.
	 */
	internal function take(sections:Array<PropertyInspectorSection>):Void {
		var next:Map<String, Bool> = Map();
		for (section in sections) next.set(section.id, section.expanded);
		var toggled = overrides;
		for (id in [for (id in toggled.keys()) id]) {
			if (next.get(id) != given.get(id)) toggled.remove(id);
		}
		for (id in [for (id in editors.keys()) id]) {
			if (!next.exists(id)) editors.remove(id);
		}
		given = next;
	}

	/** Whether the section `id` is open: as the user left it, or as described when they did not or it changed since. */
	public function isExpanded(id:String):Bool {
		var toggled = overrides.get(id);
		var described = given.get(id);
		return described != null && (toggled ?? described);
	}

	/** Opens or closes the section `id`, reporting whether that changed it; one the inspector does not describe is unchanged. */
	public function setExpanded(id:String, value:Bool):Bool {
		var described = given.get(id);
		if (described == null || isExpanded(id) == value) return false;
		var next = overrides.copy();
		next.set(id, value);
		overrides = next;
		return true;
	}

	/** The current validation or edit error of the property `id`, in any section, or null. */
	public function errorFor(id:String):Null<String> {
		for (editor in editors) {
			var error = editor.errorFor(id);
			if (error != null) return error;
		}
		return null;
	}

	/** The edit state of the rows of section `id`. */
	internal function editState(id:String):PropertyEditorState {
		var kept = editors.get(id);
		if (kept != null) return kept;
		var made = PropertyEditorState();
		editors.set(id, made);
		return made;
	}
}
