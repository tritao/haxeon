package haxeon.ui.style;

import haxeon.ui.LayoutStyle;
import haxeon.ui.animation.AnimationController;
import haxeon.ui.style.ComputedStyle.StyleSource;
import haxeon.ui.style.StyleEnvironment;
import haxeon.ui.style.StyleProperty.StylePropertyBase;
import haxeon.ui.style.StyleResolver;

/** Ordered collection of typed style rules. */
class StyleSheet {
	static var nextIdentity:Int = 0;

	/** Stable resolver-local identity, distinct from the human-readable name. */
	public final identity:Int;

	/** The sheet's name, for inspection. */
	public final name:String;

	/** The rules, in order. */
	public final rules(default, null):Array<StyleRule>;

	/** The transitions, one per property at most. */
	public final transitions(default, null):Array<StyleTransition>;
	var transitionsBySlot:Null<Array<Null<StyleTransition>>> = null;

	/** Counts the changes, so styles are resolved again. */
	public var revision(default, null):Int;

	var indexRevision:Int = -1;
	final rulesByType:Map<String, Array<StyleRule>> = new Map();
	final wildcardRules:Array<StyleRule> = [];
	final referencedKeys:Map<String, Bool> = new Map();
	final referencedIds:Map<String, Bool> = new Map();
	var hasKeyRules:Bool = false;
	var hasIdRules:Bool = false;
	var ownStates:Null<StateRuleIndex> = null;

	/** An empty sheet named `name`. */
	public function new(?name:String) {
		identity = nextIdentity++;
		this.name = name == null || name.isEmpty() ? "StyleSheet" : name;
		rules = [];
		transitions = [];
		revision = 0;
	}

	/** Adds a rule setting `declarations` on boxes `selector` matches, and returns it. */
	public function rule(selector:StyleSelector, declarations:Array<StyleValue>):StyleRule {
		var result = new StyleRule(name, selector, declarations, rules.length);
		rules.push(result);
		revision++;
		return result;
	}

	/** Adds a rule that applies only while the environment meets `condition`. Throws without a condition. */
	public function when(condition:EnvironmentCondition, selector:StyleSelector,
			declarations:Array<StyleValue>):StyleRule {
		if (condition == null)
			throw new Exception("Conditional style rules require an environment condition");
		var result = new StyleRule(name, selector, declarations, rules.length, condition);
		rules.push(result);
		revision++;
		return result;
	}

	/** Removes every rule and transition. */
	public function clear():Void {
		rules.truncate(0);
		transitions.truncate(0);
		transitionsBySlot = null;
		revision++;
	}

	/** Reads every theme token its rules refer to in `tokens`, so a tracked reader sees a change to any of them. */
	public function readTokens(tokens:haxeon.ui.theme.ThemeTokens):Void {
		for (rule in rules)
			for (declaration in rule.declarations)
				declaration.readTokens(tokens, null);
	}

	/** `readTokens`, giving the values the rules take from `tokens` in rule order, or null when they take none. */
	internal function tokenValues(tokens:haxeon.ui.theme.ThemeTokens):Null<Array<Float>> {
		var values:Array<Float> = [];
		for (rule in rules)
			for (declaration in rule.declarations)
				declaration.readTokens(tokens, values);
		return values.length == 0 ? null : values;
	}

	/** Which states this sheet's rules select a widget on, for a sheet scoped to a subtree. */
	internal function stateIndex():StateRuleIndex {
		var index = ownStates;
		if (index == null) {
			index = new StateRuleIndex();
			ownStates = index;
		}
		return index;
	}

	/** Whether it has no rules and no transitions. */
	public function isEmpty():Bool
		return rules.length == 0 && transitions.length == 0;

	/** Animates changes of `property` over `duration` seconds with `easing`, replacing any earlier transition of it. */
	public function transition(property:StylePropertyBase, duration:Float,
			easing:Easing = Easing.EaseOut):StyleTransition {
		var result = new StyleTransition(property, duration, easing);
		var bySlot = transitionsBySlot;
		if (bySlot == null) {
			bySlot = [for (_ in 0...StylePropertyBase.slotCount()) null];
			transitionsBySlot = bySlot;
		}
		var slot = property.slot;
		if (bySlot[slot] != null) {
			for (index in 0...transitions.length) {
				if (transitions[index].property.slot == slot) {
					transitions[index] = result;
					break;
				}
			}
		} else {
			transitions.push(result);
		}
		bySlot[slot] = result;
		revision++;
		return result;
	}

	/** The transition of `property`, or null. */
	public function transitionFor(property:StylePropertyBase):Null<StyleTransition> {
		var bySlot = transitionsBySlot;
		return bySlot == null ? null : bySlot[property.slot];
	}

	function ensureRuleIndex():Void {
		if (indexRevision == revision)
			return;
		indexRevision = revision;
		rulesByType.clear();
		wildcardRules.truncate(0);
		referencedKeys.clear();
		referencedIds.clear();
		hasKeyRules = false;
		hasIdRules = false;
		for (rule in rules) {
			var selector = rule.selector;
			var type = selector.widgetType;
			if (type == null) {
				wildcardRules.push(rule);
			} else {
				var bucket = rulesByType.get(type);
				if (bucket == null) {
					bucket = [];
					rulesByType.set(type, bucket);
				}
				bucket.push(rule);
			}
			var key = selector.keyValue;
			if (key != null) {
				referencedKeys.set(key, true);
				hasKeyRules = true;
			}
			var id = selector.idValue;
			if (id != null) {
				referencedIds.set(id, true);
				hasIdRules = true;
			}
		}
	}

	/** Whether any rule in this sheet selects by key or ID. */
	internal function hasIdentityRules():Bool {
		ensureRuleIndex();
		return hasKeyRules || hasIdRules;
	}

	/** Whether any rule or transition in this sheet can match a widget of `type`. */
	internal function hasRulesForType(type:String):Bool {
		ensureRuleIndex();
		return wildcardRules.length > 0 || transitions.length > 0 || rulesByType.exists(type);
	}

	/** Whether any rule in this sheet selects on `key`. */
	internal function referencesKey(key:String):Bool {
		ensureRuleIndex();
		return hasKeyRules && referencedKeys.exists(key);
	}

	/** Whether any rule in this sheet selects on `id`. */
	internal function referencesId(id:String):Bool {
		ensureRuleIndex();
		return hasIdRules && referencedIds.exists(id);
	}

	/** Rules in this sheet targeting `widgetType`, in original sheet order, or null if none. */
	internal function rulesForType(widgetType:String):Null<Array<StyleRule>> {
		ensureRuleIndex();
		return rulesByType.get(widgetType);
	}

	/** Rules in this sheet with no `widgetType` constraint, in original sheet order. */
	internal function anyTypeRules():Array<StyleRule> {
		ensureRuleIndex();
		return wildcardRules;
	}
}

/** One ordered typed selector/declaration rule. */
class StyleRule {
	/** Which boxes the rule applies to. */
	public final selector:StyleSelector;
	/** The values it sets. */
	public final declarations:Array<StyleValue>;
	/** Its place in its sheet: later rules win over earlier ones. */
	public final order:Int;
	/** The name of its sheet. */
	public final stylesheet:String;
	/** The environment it applies in; always when null. */
	public final condition:Null<EnvironmentCondition>;

	/** A rule; sheets make them with `StyleSheet.rule` and `when`. Throws without a selector or declarations. */
	public function new(stylesheet:String, selector:StyleSelector,
			declarations:Array<StyleValue>, order:Int, ?condition:EnvironmentCondition) {
		if (selector == null || declarations == null || declarations.length == 0)
			throw new Exception("Style rules require a selector and declarations");
		this.stylesheet = stylesheet == null ? "" : stylesheet;
		this.selector = selector;
		this.declarations = declarations.copy();
		this.order = order;
		this.condition = condition;
	}

	internal static inline function assignsBackground(local:Null<LayoutStyle>):Bool
		return local != null && (local.assigned & haxeon.Diff.bit(\LayoutStyle.background)) != 0;

	// One other declaration is enough to keep the state dependency, even for a mixed rule.
	internal inline function backgroundOnly():Bool
		return declarations.length == 1 && declarations[0].property == StyleProperty.Background;

	/** Whether the rule applies to `target` in `environment`. */
	public function matches(target:StyleTarget, ?environment:StyleEnvironment):Bool
		return target != null && target.states.contains(selector.stateMask)
			&& matchesWithoutStates(target, environment);

	internal inline function matchesWithoutStates(target:StyleTarget, environment:Null<StyleEnvironment>):Bool
		return selector.matchesWithoutStates(target)
			&& (condition == null || (environment != null && condition.matches(environment)));

	var source:Null<StyleSource> = null;
	var coveredSource:Null<StyleSource> = null;

	/**
	 * Where the values it sets come from when its sheet is applied as `layer`: one object every style it sets shares, made
	 * when the rule first applies, as the resolver's caches also take the rule to be fixed by then.
	 */
	internal function sourceIn(layer:String, covered:Bool):StyleSource {
		var known = covered ? coveredSource : source;
		if (known != null && known.layer == layer)
			return known;
		var made = new StyleSource(stylesheet, selector.describe(), order, layer);
		if (covered) {
			made.requiredStates = selector.stateMask;
			coveredSource = made;
		} else source = made;
		return made;
	}
}

/** Typed selector; deliberately does not parse or emit CSS syntax. */
class StyleSelector {
	/** The widget type it requires, or null for any. */
	public final widgetType:Null<String>;
	/** The key it requires, or null for any. */
	public final keyValue:Null<String>;
	/** The ID it requires, or null for any. */
	public final idValue:Null<String>;
	/** The classes it requires, all of them. */
	public final classNames:Array<String>;
	/** The states it requires, all of them. */
	public var stateMask(default, null):StyleState;

	function new(?widgetType:String,
			?keyValue:String,
			?idValue:String,
			?classNames:Array<String>,
			stateMask:StyleState = StyleState.empty()) {
		this.widgetType = widgetType;
		this.keyValue = keyValue;
		this.idValue = idValue;
		this.classNames = classNames == null ? [] : classNames;
		this.stateMask = stateMask;
	}

	/** Matches every box. */
	public static function any():StyleSelector return new StyleSelector();

	/** Matches widgets of `type`, such as `Button.WidgetType`. */
	public static function widget(type:StyleType):StyleSelector
		return new StyleSelector(type.name);

	/** Matches the box keyed `value`. */
	public static function key(value:String):StyleSelector {
		if (value == null || value.isEmpty()) throw new Exception("Key selectors require a value");
		return new StyleSelector(null, value);
	}

	/** Matches the box with the ID `value`. */
	public static function id(value:String):StyleSelector {
		if (value == null || value.isEmpty()) throw new Exception("ID selectors require a value");
		return new StyleSelector(null, null, value);
	}

	/** Adds a class constraint and returns this selector for fluent composition. */
	public function className(value:StyleClass):StyleSelector {
		classNames.push(value.name);
		return this;
	}

	/** Adds a pseudo-state constraint and returns this selector for fluent composition. */
	public function state(value:StyleState):StyleSelector {
		stateMask |= value;
		return this;
	}

	/** Whether it requires any state. */
	public function hasState():Bool return !stateMask.isEmpty();

	/** Whether `target` meets every requirement. */
	public inline function matches(target:StyleTarget):Bool return matchesWithoutStates(target)
		&& target.states.contains(stateMask);

	/** Structural matching for queries about rules that may become active. */
	public function matchesWithoutStates(target:StyleTarget):Bool {
		return target != null && matchesIdentity(target.widgetType, target.key, target.id, target.classes);
	}

	/** Match an existing node's selector identity without allocating a temporary target. */
	public function matchesIdentity(type:String,
			key:Null<String>,
			id:Null<String>,
			classes:Array<String>):Bool {
		if (widgetType != null && widgetType != type) return false;
		if (keyValue != null && keyValue != key) return false;
		if (idValue != null && idValue != id) return false;
		for (name in classNames) if (classes.indexOf(name) < 0) return false;
		return true;
	}

	/** Deterministic cascade specificity, used only between matching rules in one layer. */
	public function specificity():Int return (idValue == null
		? 0 : 100) + (classNames.length + countStates(stateMask)) * 10 + (widgetType == null ? 0 : 1);

	/** The selector as text, for inspection. */
	public function describe():String {
		var result = widgetType == null ? "*" : widgetType;
		if (idValue != null) result += "#" + idValue;
		if (keyValue != null) result += "@" + keyValue;
		for (name in classNames) result += "." + name;
		var states:Array<String> = [];
		if (stateMask.contains(StyleState.Hovered)) states.push("hovered");
		if (stateMask.contains(StyleState.Pressed)) states.push("pressed");
		if (stateMask.contains(StyleState.Focused)) states.push("focused");
		if (stateMask.contains(StyleState.Disabled)) states.push("disabled");
		if (stateMask.contains(StyleState.Selected)) states.push("selected");
		if (stateMask.contains(StyleState.Checked)) states.push("checked");
		for (state in states) result += ":" + state;
		return result;
	}
	static function countStates(states:StyleState):Int {
		var remaining = states.rawValue, result = 0;
		while (remaining != 0) {
			result += remaining & 1;
			remaining = remaining >>> 1;
		}
		return result;
	}
}

/** Which states the rules of a theme sheet and an application sheet, or of one sheet alone, select a widget on, indexed by widget type. */
internal class StateRuleIndex {
	/** The style revision the types were collected at. */
	var revision:Int = -1;

	/** Per widget type, the states its rules select on and whether all of them are pure type+state rules. */
	final types:Map<String, StateTypeEntry> = new Map();

	/** The states rules that name no type select on. */
	var anyType:Int = 0;

	public function new() {}

	/** States selected by the last lookup, including rules whose background is overridden. */
	public var selected(default, null):StyleState = StyleState.empty();

	/** Select the states for inspection, returning only the ones that can change the resolved values. */
	public function dependencies(theme:StyleSheet, application:Null<StyleSheet>, revision:Int, type:String,
			key:Null<String>,
			id:Null<String>, classes:Array<String>, ownsBackground:Bool):StyleState {
		// Most types no stateful rule names: answered from the types the current sheets name, without matching.
		if (this.revision != revision) {
			this.revision = revision;
			types.clear();
			anyType = 0;
			collect(theme);
			if (application != null) collect(application);
		}
		var entry = types.get(type);
		if (entry == null && anyType == 0) {
			selected = StyleState.empty();
			return StyleState.empty();
		}
		if (entry != null && !entry.hasGeneralComplex && anyType == 0) {
			var all = entry.plainAllMask;
			var eff = ownsBackground ? entry.plainNonBgMask : all;
			if (classes.length > 0 && entry.classAllMask != null) {
				var classAll = entry.classAllMask;
				var classNonBg = entry.classNonBgMask;
				for (cls in classes) {
					var ca = classAll.get(cls);
					if (ca != null) {
						all |= ca;
						if (!ownsBackground) eff |= ca;
					}
					if (ownsBackground && classNonBg != null) {
						var cn = classNonBg.get(cls);
						if (cn != null) eff |= cn;
					}
				}
			}
			selected = StyleState.fromRaw(all);
			return StyleState.fromRaw(eff);
		}
		selected = StyleState.empty();
		return StyleState.fromRaw(sheetStates(theme, type, key, id, classes, ownsBackground)
			| (application == null ? 0 : sheetStates(application, type, key, id, classes, ownsBackground)));
	}

	function collect(sheet:StyleSheet):Void {
		for (rule in sheet.rules) {
			var mask = rule.selector.stateMask.rawValue;
			if (mask == 0) continue;
			var selector = rule.selector;
			var type = selector.widgetType;
			if (type == null) anyType |= mask;
			else {
				var entry = types.get(type);
				if (entry == null) {
					entry = new StateTypeEntry();
					types.set(type, entry);
				}
				var bgOnly = rule.backgroundOnly();
				if (selector.keyValue == null && selector.idValue == null) {
					if (selector.classNames.length == 0) {
						entry.plainAllMask |= mask;
						if (!bgOnly) entry.plainNonBgMask |= mask;
					} else if (selector.classNames.length == 1) {
						var cls = selector.classNames[0];
						if (entry.classAllMask == null) entry.classAllMask = new Map();
						var prevAll = entry.classAllMask.get(cls);
						entry.classAllMask.set(cls, (prevAll == null ? 0 : prevAll) | mask);
						if (!bgOnly) {
							if (entry.classNonBgMask == null) entry.classNonBgMask = new Map();
							var prevNonBg = entry.classNonBgMask.get(cls);
							entry.classNonBgMask.set(cls, (prevNonBg == null ? 0 : prevNonBg) | mask);
						}
					} else {
						entry.hasGeneralComplex = true;
					}
				} else {
					entry.hasGeneralComplex = true;
				}
			}
		}
	}

	function sheetStates(sheet:StyleSheet, type:String, key:Null<String>, id:Null<String>,
			classes:Array<String>, ownsBackground:Bool):Int {
		if (sheet.isEmpty()) return 0;
		var result = 0;
		var typed = sheet.rulesForType(type);
		if (typed != null)
			result = collectSheetStates(typed, result, type, key, id, classes, ownsBackground);
		var wildcards = sheet.anyTypeRules();
		if (wildcards.length > 0)
			result = collectSheetStates(wildcards, result, type, key, id, classes, ownsBackground);
		return result;
	}

	function collectSheetStates(rules:Array<StyleRule>, result:Int, type:String, key:Null<String>, id:Null<String>,
			classes:Array<String>, ownsBackground:Bool):Int {
		for (rule in rules) {
			var mask = rule.selector.stateMask.rawValue;
			if (mask != 0 && (result | mask) != result
				&& rule.selector.matchesIdentity(type, key, id, classes)) {
				selected |= rule.selector.stateMask;
				if (!(ownsBackground && rule.backgroundOnly())) result |= mask;
			}
		}
		return result;
	}
}

private class StateTypeEntry {
	public var plainAllMask:Int = 0;
	public var plainNonBgMask:Int = 0;
	public var classAllMask:Null<Map<String, Int>> = null;
	public var classNonBgMask:Null<Map<String, Int>> = null;
	public var hasGeneralComplex:Bool = false;

	public function new() {}
}
