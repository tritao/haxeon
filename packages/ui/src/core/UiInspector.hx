package haxeon.ui.core;

import haxeon.ui.core.RenderNode;
import std.text.StringBuilder;
import haxeon.ui.Rect;
import haxeon.ui.core.NodeId;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.EffectChain;
import haxeon.ui.style.VisualEffect;
import haxeon.ui.style.InkOverflow;
import haxeon.ui.style.Mask;
import haxeon.ui.style.ComputedStyle;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleState;

/** Produces deterministic, headless snapshots and readable render-tree dumps. */
class UiInspector {
	// Dump-only records never expose or mutate these arrays. Public snapshots retain independent arrays.
	static final NoEntries:Array<StyleInspectionEntry> = [];
	static final NoRules:Array<StyleSource> = [];
	internal static final NoStrings:Array<String> = [];
	/**
	 * One node of the tree under `root`, without its descendants; `focused`, `hovered` and `pressed` mark interaction
	 * state, and `styleDetails` asks for its style entries and matching rules, as in `snapshot`. Its depth is 0.
	 */
	public static function nodeSnapshot(root:RenderNode, node:RenderNode, focused:Null<NodeId>,
			hovered:Null<NodeId> = null, pressed:Null<NodeId> = null, styleDetails:Bool = true):UiNodeSnapshot {
		return buildSnapshot(node, node.parent == null ? 0 : node.parent.id.value, 0, focused,
			interactionOwner(root, hovered), interactionOwner(root, pressed), styleDetails);
	}

	/**
	 * Records every node under `root`, in tree order, with style details; `focused`, `hovered` and `pressed` mark
	 * interaction state.
	 */
	public static function snapshot(root:Null<RenderNode>, focused:Null<NodeId>,
			hovered:Null<NodeId> = null, pressed:Null<NodeId> = null,
			styleDetails:Bool = true):Array<UiNodeSnapshot> {
		return collect(root, focused, hovered, pressed, styleDetails);
	}

	static function collect(root:Null<RenderNode>, focused:Null<NodeId>, hovered:Null<NodeId>,
			pressed:Null<NodeId>, includeStyleDetails:Bool):Array<UiNodeSnapshot> {
		var result:Array<UiNodeSnapshot> = [];
		if (root != null) {
			var hoveredOwner = interactionOwner(root, hovered);
			var pressedOwner = interactionOwner(root, pressed);
			append(root, 0, 0, focused, hoveredOwner, pressedOwner, result, true, includeStyleDetails);
		}
		return result;
	}

	/** The tree under `root` as indented text, one line per node, leaving out `ignoredInteractionStates`. */
	public static function dump(root:Null<RenderNode>, focused:Null<NodeId>,
			ignoredInteractionStates:StyleState = StyleState.empty()):String {
		// Dumps do not use inspection entries or rule provenance. Keep the full public snapshot unchanged.
		return formatDump(collect(root, focused, null, null, false), ignoredInteractionStates);
	}

	static function formatDump(records:Array<UiNodeSnapshot>, ignoredInteractionStates:StyleState):String {
		var lines:Array<String> = [];
		for (record in records) {
			var prefix = "";
			for (_ in 0...record.depth)
				prefix += "  ";
			var line = prefix + "#" + record.id + " " + visualName(record.visualKind) + " ["
				+ number(record.bounds.x) + "," + number(record.bounds.y) + " " + number(record.bounds.width) + "x"
				+ number(record.bounds.height) + "]";
			if (!record.visible)
				line += " hidden";
			if (record.focused)
				line += " focused";
			if (record.hovered && !ignoredInteractionStates.contains(StyleState.Hovered))
				line += " hovered";
			if (record.pressed && !ignoredInteractionStates.contains(StyleState.Pressed))
				line += " pressed";
			if (record.styleType != null)
				line += " type=" + record.styleType;
			if (record.causesIsolation)
				line += " isolation";
			if (record.isolationReasons.length > 0)
				line += " isolation=" + record.isolationReasons.join(",");
			if (record.effectPasses > 0)
				line += " effectPasses=" + record.effectPasses;
			if (record.effectDescriptions.length > 0)
				line += " effects=" + record.effectDescriptions.join(",");
			if (record.backdropEffectDescriptions.length > 0)
				line += " backdropEffects=" + record.backdropEffectDescriptions.join(",");
			if (record.maskPasses > 0)
				line += " maskPasses=" + record.maskPasses;
			if (record.estimatedIntermediateTargets > 0) {
				line += " rtTargets=" + record.estimatedIntermediateTargets + " rtBytes="
					+ number(record.estimatedRenderTargetBytes);
			}
			var states = record.interactionStates.remove(ignoredInteractionStates);
			if (!states.isEmpty())
				line += " states=" + interactionStateNames(states);
			if (record.focusable)
				line += " focusable";
			if (record.zIndex != 0)
				line += " z=" + record.zIndex;
			var role = record.role;
			if (role != null) {
				line += " role=" + role.rawValue + " states="
					+ record.semanticStates.rawValue;
			}
			if (record.label != null && !record.label.isEmpty())
				line += ' label="' + escape(record.label) + '"';
			if (record.value != null)
				line += ' value="' + escape(record.value) + '"';
			lines.push(line);
		}
		return lines.join("\n");
	}

	static function append(node:RenderNode, parentId:Int, depth:Int,
			focused:Null<NodeId>, hovered:Null<NodeId>, pressed:Null<NodeId>,
			output:Array<UiNodeSnapshot>, recursive:Bool = true, includeStyleDetails:Bool = true):Void {
		output.push(buildSnapshot(node, parentId, depth, focused, hovered, pressed, includeStyleDetails));
		if (recursive) {
			for (child in node.children)
				append(child, node.id.value, depth + 1, focused, hovered, pressed, output, true, includeStyleDetails);
		}
	}

	static function buildSnapshot(node:RenderNode, parentId:Int, depth:Int,
			focused:Null<NodeId>, hovered:Null<NodeId>, pressed:Null<NodeId>,
			includeStyleDetails:Bool):UiNodeSnapshot {
		var semantics = node.semantics;
		var geometry = node.resolved;
		var bounds = geometry == null ? Rect(0.0, 0.0, 0.0, 0.0) : geometry.bounds();
		var clip = geometry == null ? Rect(0.0, 0.0, 0.0, 0.0) : geometry.clipBounds;
		var content = geometry == null ? Rect(0.0, 0.0, 0.0, 0.0) : geometry.contentBounds;
		var role:Null<AccessibilityRole> = semantics?.role;
		var styleEntries:Array<StyleInspectionEntry> = includeStyleDetails ? [] : NoEntries;
		var matchingStyleRules:Array<StyleSource> = includeStyleDetails ? [] : NoRules;
		var style = node.computedStyle;
		if (style != null) {
			if (includeStyleDetails) {
				styleEntries = style.entries();
				matchingStyleRules = style.matchingStyleRules();
			} else {
				style.copyInspectionValues();
			}
		}
		var effects:Null<EffectChain> = style?.getEffectsReadOnly(StyleProperty.Effects);
		var backdropEffects:Null<EffectChain> =
			style?.getEffectsReadOnly(StyleProperty.BackdropEffects);
		var mask:Null<Mask> = style?.getMaskReadOnly();
		var opacity:Float = style == null ? 1.0 : style.getNumber(StyleProperty.Opacity);
		var overflow:InkOverflow = effects == null ? InkOverflow.zero() : effects.inkOverflow();
		var paintBounds = Rect(bounds.x - overflow.left, bounds.y - overflow.top,
			bounds.width + overflow.left + overflow.right,
			bounds.height + overflow.top + overflow.bottom);
		var foregroundEffectPasses = effectPassCount(effects);
		var backdropEffectPasses = effectPassCount(backdropEffects);
		var effectPasses = foregroundEffectPasses + backdropEffectPasses;
		var maskPasses = mask == null ? 0 : 1;
		var isolated = opacity < 1.0 || foregroundEffectPasses > 0 || backdropEffectPasses > 0 || maskPasses > 0;
		var estimatedBytes = 0.0;
		var effectInfo:Null<UiNodeEffectInfo> = null;
		if (isolated || (effects != null && effects.effects.length > 0)
			|| (backdropEffects != null && backdropEffects.effects.length > 0)) {
			var isolationReasons:Array<String> = [];
			if (opacity < 1.0)
				isolationReasons.push("opacity");
			if (foregroundEffectPasses > 0)
				isolationReasons.push("effects");
			if (backdropEffectPasses > 0)
				isolationReasons.push("backdrop-effects");
			if (maskPasses > 0)
				isolationReasons.push("mask");
			var ownArea = paintBounds.width * paintBounds.height;
			var backdropArea = bounds.width * bounds.height;
			estimatedBytes = (isolated ? ownArea : 0.0) * 4.0 + ownArea * foregroundEffectPasses * 4.0 + maskPasses
				* ownArea * 4.0 + backdropArea * backdropEffectPasses * 4.0;
			var estimatedIntermediateTargets = (isolated ? 1 : 0) + foregroundEffectPasses + maskPasses
				+ backdropEffectPasses;
			var effectDescriptions = describeEffects(effects);
			var backdropEffectDescriptions = describeEffects(backdropEffects);
			effectInfo = UiNodeEffectInfo(effectDescriptions, backdropEffectDescriptions,
				backdropEffectPasses, maskPasses, isolationReasons, estimatedIntermediateTargets);
		}
		return UiNodeSnapshot(node.id.value, parentId, depth,
			node.visualKind, bounds, clip, content,
			geometry != null && geometry.visible, node.enabled, node.focusable,
			focused != null && focused.equals(node.id),
			(node.states).contains(StyleState.Hovered) || (hovered != null && hovered.equals(node.id)),
			(node.states).contains(StyleState.Pressed) || (pressed != null && pressed.equals(node.id)),
			node.style.zIndex,
			role, semantics == null ? haxeon.ui.semantics.Semantics.AccessibilityState.empty() : semantics.states,
			semantics?.label,
			node.accessibleValue(),
			semantics == null ? haxeon.ui.semantics.Semantics.AccessibilityAction.empty() : semantics.actions,
			node.states, node.styleType, node.computedStyle,
			styleEntries, matchingStyleRules, isolated, overflow, paintBounds,
			effectPasses, estimatedBytes, effectInfo);
	}

	static function effectPassCount(chain:Null<EffectChain>):Int {
		if (chain == null || chain.effects.length == 0)
			return 0;
		var result = 0;
		var colorPending = false;
		for (effect in chain.effects) {
			switch effect.kind {
				case EffectKind.Brightness | EffectKind.Contrast | EffectKind.Saturate | EffectKind.HueRotate
					| EffectKind.ColorMatrix:
					colorPending = true;
				case EffectKind.Blur | EffectKind.DropShadow:
					if (colorPending) {
						result++;
						colorPending = false;
					}
					result += 2;
				case EffectKind.Custom:
					if (colorPending) {
						result++;
						colorPending = false;
					}
					result++;
				default:
			}
		}
		return result + (colorPending ? 1 : 0);
	}

	static function describeEffects(chain:Null<EffectChain>):Array<String> {
		if (chain == null || chain.effects.length == 0)
			return NoStrings;
		var result:Array<String> = [];
		for (effect in chain.effects)
			result.push(effect.describe());
		return result;
	}

	static function interactionOwner(root:RenderNode, id:Null<NodeId>):Null<NodeId> {
		if (id == null)
			return null;
		var node = root.find(id);
		if (node == null)
			return id;
		var semantic:Null<NodeId> = null;
		var current:Null<RenderNode> = node;
		while (current != null) {
			var present:RenderNode = cast current;
			if (present.semantics != null && semantic == null)
				semantic = present.id;
			if (present.focusable)
				return present.id;
			current = present.parent;
		}
		return semantic ?? id;
	}

	static function visualName(kind:LayoutVisualKind):String {
		return switch kind {
			case LayoutVisualKind.Box: "Box";
			case LayoutVisualKind.Text: "Text";
			case LayoutVisualKind.Image: "Image";
			case LayoutVisualKind.Custom: "Custom";
		};
	}

	static function number(value:Float):String
		return '${(value * 100.0).toInt() / 100.0}';

	static function interactionStateNames(flags:StyleState):String {
		var names:Array<String> = [];
		if (flags.contains(StyleState.Hovered)) names.push("hovered");
		if (flags.contains(StyleState.Pressed)) names.push("pressed");
		if (flags.contains(StyleState.Focused)) names.push("focused");
		if (flags.contains(StyleState.FocusVisible)) names.push("focus-visible");
		if (flags.contains(StyleState.Disabled)) names.push("disabled");
		if (flags.contains(StyleState.Selected)) names.push("selected");
		if (flags.contains(StyleState.Checked)) names.push("checked");
		return names.join(",");
	}

	/** Escapes backslashes, quotes and line breaks. */
	static function escape(value:String):String {
		var result = StringBuilder();
		for (code in value.codePoints()) {
			switch code {
				case "\\".code: result.append("\\\\");
				case "\"".code: result.append("\\\"");
				case "\n".code: result.append("\\n");
				case "\r".code: result.append("\\r");
				case _: result.appendChar(code);
			}
		}
		return result.toString();
	}
}

/** Grouped effect diagnostics carried by a node inspection snapshot. */
internal class UiNodeEffectInfo {
	public final effectDescriptions:Array<String>;
	public final backdropEffectDescriptions:Array<String>;
	public final isolationReasons:Array<String>;

	public function new(effectDescriptions:Array<String> = null,
			backdropEffectDescriptions:Array<String> = null, public final backdropEffectPasses:Int = 0,
			public final maskPasses:Int = 0, isolationReasons:Array<String> = null,
			public final estimatedIntermediateTargets:Int = 0) {
		this.effectDescriptions = effectDescriptions == null ? [] : effectDescriptions.copy();
		this.backdropEffectDescriptions = backdropEffectDescriptions == null
			? [] : backdropEffectDescriptions.copy();
		this.isolationReasons = isolationReasons == null ? [] : isolationReasons.copy();
	}
}

/** Stable headless inspection record for one resolved Haxe render node. */
class UiNodeSnapshot {
	/** The node's id. */
	public final id:Int;

	/** Its parent's id, or zero for the root. */
	public final parentId:Int;

	/** How deep it is; the root is zero. */
	public final depth:Int;

	/** What it draws: a box, text, an image and so on. */
	public final visualKind:LayoutVisualKind;

	/** Its laid-out bounds. */
	public final bounds:Rect;

	/** The area it is clipped to. */
	public final clipBounds:Rect;

	/** Its content area, inside padding. */
	public final contentBounds:Rect;

	/** Whether it is shown. */
	public final visible:Bool;

	/** Whether it reacts to input. */
	public final enabled:Bool;

	/** Whether it can take focus. */
	public final focusable:Bool;

	/** Whether it has focus. */
	public final focused:Bool;

	/** Whether the pointer is over it. */
	public final hovered:Bool;

	/** Whether it is being pressed. */
	public final pressed:Bool;

	/** Its interaction states, as style rules see them. */
	public final interactionStates:StyleState;

	/** The style type it matches rules by, or null. */
	public final styleType:Null<String>;

	/** Its resolved style, or null. */
	public final computedStyle:Null<ComputedStyle>;

	/** Each resolved property with the rule it came from. */
	public final styleEntries:Array<StyleInspectionEntry>;

	/** The style rules that matched it. */
	public final matchingStyleRules:Array<StyleSource>;
	/** True when opacity, effects, backdrop effects, or a mask require isolation. */
	public final causesIsolation:Bool;
	/** Logical ink expansion requested by subtree effects. */
	public final inkOverflow:InkOverflow;
	/** Logical paint bounds after applying ink overflow. */
	public final paintBounds:Rect;
	/** Estimated sampled effect passes for this node and its backdrop. */
	public final effectPasses:Int;
	/** Descriptions of foreground effects in application order. */
	public final effectDescriptions:Array<String>;
	/** Descriptions of effects applied to the backdrop input. */
	public final backdropEffectDescriptions:Array<String>;
	/** Estimated effect passes applied to the backdrop input. */
	public final backdropEffectPasses:Int;
	/** Number of mask composition passes estimated for this node. */
	public final maskPasses:Int;
	/** Reasons this node requires an isolated layer. */
	public final isolationReasons:Array<String>;
	/** Estimated number of intermediate RGBA targets used by this node. */
	public final estimatedIntermediateTargets:Int;
	/** Logical RGBA bytes estimated for the node's intermediate targets. */
	public final estimatedRenderTargetBytes:Float;

	/** Its stacking order among siblings. */
	public final zIndex:Int;
	/** The semantic role, or null for a node without semantics. */
	public final role:Null<AccessibilityRole>;

	/** Its accessibility states. */
	public final semanticStates:AccessibilityState;

	/** Its accessible name, or null. */
	public final label:Null<String>;

	/** Its accessible value, or null. */
	public final value:Null<String>;

	/** The accessibility actions it supports. */
	public final actions:AccessibilityAction;

	internal function new(id:Int, parentId:Int, depth:Int, visualKind:LayoutVisualKind, bounds:Rect,
			clipBounds:Rect, contentBounds:Rect, visible:Bool, enabled:Bool,
			focusable:Bool, focused:Bool, hovered:Bool, pressed:Bool, zIndex:Int, role:Null<AccessibilityRole>,
			semanticStates:AccessibilityState, label:Null<String>, value:Null<String>, actions:AccessibilityAction,
			interactionStates:StyleState = StyleState.empty(), styleType:Null<String> = null,
			computedStyle:Null<ComputedStyle> = null,
			?styleEntries:Array<StyleInspectionEntry>, ?matchingStyleRules:Array<StyleSource>,
			causesIsolation:Bool = false, ?inkOverflow:InkOverflow, ?paintBounds:Rect,
			effectPasses:Int = 0, estimatedRenderTargetBytes:Float = 0.0,
			?effectInfo:UiNodeEffectInfo) {
		this.id = id;
		this.parentId = parentId;
		this.depth = depth;
		this.visualKind = visualKind;
		this.bounds = bounds;
		this.clipBounds = clipBounds;
		this.contentBounds = contentBounds;
		this.visible = visible;
		this.enabled = enabled;
		this.focusable = focusable;
		this.focused = focused;
		this.hovered = hovered;
		this.pressed = pressed;
		this.interactionStates = interactionStates;
		this.styleType = styleType;
		this.computedStyle = computedStyle;
		this.styleEntries = styleEntries ?? [];
		this.matchingStyleRules = matchingStyleRules ?? [];
		this.causesIsolation = causesIsolation;
		this.inkOverflow = inkOverflow ?? InkOverflow.zero();
		this.paintBounds = paintBounds ?? bounds;
		this.effectPasses = effectPasses;
		this.effectDescriptions = effectInfo == null ? UiInspector.NoStrings : effectInfo.effectDescriptions;
		this.backdropEffectDescriptions = effectInfo == null ? UiInspector.NoStrings
			: effectInfo.backdropEffectDescriptions;
		this.backdropEffectPasses = effectInfo == null ? 0 : effectInfo.backdropEffectPasses;
		this.maskPasses = effectInfo == null ? 0 : effectInfo.maskPasses;
		this.isolationReasons = effectInfo == null ? UiInspector.NoStrings : effectInfo.isolationReasons;
		this.estimatedIntermediateTargets = effectInfo == null ? 0 : effectInfo.estimatedIntermediateTargets;
		this.estimatedRenderTargetBytes = estimatedRenderTargetBytes;
		this.zIndex = zIndex;
		this.role = role;
		this.semanticStates = semanticStates;
		this.label = label;
		this.value = value;
		this.actions = actions;
	}
}
