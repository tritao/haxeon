package compiler.types.analysis;

import compiler.core.Maps;
import compiler.types.Type.CompilerType;
import compiler.types.TypeRelations;

/**
 * The facts one branch records. Refinements are the common fact; every other table is made with its first entry, since a
 * branch's tables seldom hold more than one or two kinds, and is null until then.
 */
private class FactTables {
	public final refinedTypes:Map<String, CompilerType> = [];
	public var assignmentTypes:Null<Map<String, Null<CompilerType>>> = null;
	public var stableRefinedTypes:Null<Map<String, CompilerType>> = null;
	public var invalidated:Null<Map<String, Bool>> = null;
	public var invalidatedPrefixes:Null<Array<String>> = null;
	public var invalidatedNamespaces:Null<Array<String>> = null;
	public var erasedNamespaces:Null<Array<String>> = null;
	public var erasedMentions:Null<Array<String>> = null;
	public var invalidatedFields:Null<Array<String>> = null;

	/** The keys whose refinement an invalidation removed from these tables, made with the first; for explaining a lost check. */
	public var cleared:Null<Map<String, Bool>> = null;

	/**
	 * The refinements a call or a store to a same-named field removed from these tables, with their types, made with the first:
	 * Loose null safety still trusts them, as Haxe's does (`resolveAcrossCalls`).
	 */
	public var callCleared:Null<Map<String, CompilerType>> = null;

	public function new() {}

	public function assignments():Map<String, Null<CompilerType>> {
		var table = assignmentTypes;
		if (table == null)
			table = assignmentTypes = [];
		return table;
	}

	public function stable():Map<String, CompilerType> {
		var table = stableRefinedTypes;
		if (table == null)
			table = stableRefinedTypes = [];
		return table;
	}

	public function invalidatedKeys():Map<String, Bool> {
		var table = invalidated;
		if (table == null)
			table = invalidated = [];
		return table;
	}

	/** `list` with `value` added, made when there is none yet. */
	public static function added(list:Null<Array<String>>, value:String):Array<String> {
		if (list == null)
			return [value];
		list.push(value);
		return list;
	}

	/** Whether this branch forgot facts wholesale: by path prefix, namespace, field or mention. */
	public function forgetsWholesale():Bool
		return invalidatedPrefixes != null || invalidatedNamespaces != null || erasedNamespaces != null
			|| erasedMentions != null || invalidatedFields != null;
}

/** Branch-local facts keyed by resolved binding identity. */
class FlowFacts {
	final parent:Null<FlowFacts>;
	var invalidationSink:Null<FlowFacts>;

	/** Most branches record no fact, so a branch's tables are made with its first one (`own`); until then it has none. */
	var tables:Null<FactTables> = null;

	/** How many expression-path facts this branch refined: with none along its chain, no expression path resolves. */
	var expressionRefinements = 0;

	/** The namespace of facts about expression paths. */
	static inline final EXPRESSION_PREFIX = "$expression:";

	/** Whether `bindingId` is `prefix` or a path below it (`prefix.`...), without making `prefix + "."`. */
	static function isUnder(bindingId:String, prefix:String):Bool
		return bindingId == prefix
			|| (bindingId.length > prefix.length
			&& bindingId.charCodeAt(prefix.length) == 46
			&& StringTools.startsWith(bindingId, prefix));

	public function new(?parent:FlowFacts) {
		this.parent = parent;
		invalidationSink = parent == null ? null : parent.invalidationSink;
	}

	/** This branch's tables, made on the first fact it records. */
	function own():FactTables {
		var current = tables;
		if (current == null) {
			current = new FactTables();
			tables = current;
		}
		return current;
	}

	/** Keep all invalidations, including those later hidden by a new refinement, for exceptional exits. */
	public function trackInvalidations():FlowFacts {
		var summary = new FlowFacts();
		summary.invalidationSink = invalidationSink;
		invalidationSink = summary;
		return summary;
	}

	/** Retain the type guaranteed by every assignment; null denotes an unknown write. */
	function captureWrite(bindingId:String, type:Null<CompilerType>):Void {
		var facts = own();
		facts.invalidatedKeys().set(bindingId, true);
		var assignments = facts.assignments();
		if (!assignments.exists(bindingId))
			assignments.set(bindingId, type);
		else {
			var previous = assignments.get(bindingId);
			if (previous == null || type == null || !TypeRelations.equals(previous, type))
				assignments.set(bindingId, null);
		}
		if (invalidationSink != null)
			invalidationSink.captureWrite(bindingId, type);
	}

	public function recordAssignment(bindingId:String, type:CompilerType):Void {
		if (invalidationSink != null)
			invalidationSink.captureWrite(bindingId, type);
	}

	public function applyInvalidations(summary:FlowFacts):Void {
		var recorded = summary.tables;
		if (recorded == null)
			return;
		var preserved:Map<String, CompilerType> = [], assignments = recorded.assignmentTypes;
		if (assignments != null)
			for (key in assignments.keys()) {
				var assigned = assignments.get(key),
					entry = resolve(key);
				// Replacing a non-null local with another non-null value keeps its type, but not its field facts.
				if (!StringTools.startsWith(key, "$expression:")
					&& assigned != null
					&& entry != null
					&& TypeRelations.equals(entry, assigned))
					preserved.set(key, entry);
			}
		// These effects were already recorded in enclosing tries; replaying them is not a new unknown write.
		var outerSink = invalidationSink;
		invalidationSink = null;
		var invalidated = recorded.invalidated;
		if (invalidated != null)
			for (key in invalidated.keys())
				invalidate(key);
		var prefixes = recorded.invalidatedPrefixes;
		if (prefixes != null)
			for (prefix in prefixes)
				invalidatePrefix(prefix);
		var namespaces = recorded.invalidatedNamespaces;
		if (namespaces != null)
			for (prefix in namespaces)
				invalidateNamespace(prefix);
		var erased = recorded.erasedNamespaces;
		if (erased != null)
			for (prefix in erased)
				invalidateNamespaceCompletely(prefix);
		var mentions = recorded.erasedMentions;
		if (mentions != null)
			for (fragment in mentions)
				invalidateMentioning(fragment);
		var fields = recorded.invalidatedFields;
		if (fields != null)
			for (field in fields)
				invalidateField(field);
		for (key => type in preserved)
			refine(key, type);
		invalidationSink = outerSink;
	}

	public function refine(bindingId:String, type:CompilerType, stable:Bool = false):Void {
		var facts = own();
		if (StringTools.startsWith(bindingId, EXPRESSION_PREFIX))
			expressionRefinements++;
		var invalidated = facts.invalidated;
		if (invalidated != null)
			invalidated.remove(bindingId);
		forgetCallCleared(facts, bindingId);
		if (stable) {
			facts.refinedTypes.remove(bindingId);
			facts.stable().set(bindingId, type);
		} else {
			var stableTypes = facts.stableRefinedTypes;
			if (stableTypes != null)
				stableTypes.remove(bindingId);
			facts.refinedTypes.set(bindingId, type);
		}
	}

	public function invalidate(bindingId:String):Void {
		if (invalidationSink != null)
			invalidationSink.captureWrite(bindingId, null);
		var facts = own();
		forgetRefined(facts, bindingId);
		forgetStable(facts, bindingId);
		forgetCallCleared(facts, bindingId);
		facts.invalidatedKeys().set(bindingId, true);
	}

	/** Whether an expression path may resolve here: false when no branch along the chain refined one, so callers skip spelling it. */
	public function mayResolveExpressions():Bool {
		var current = this;
		while (current != null) {
			if (current.expressionRefinements > 0)
				return true;
			current = current.parent;
		}
		return false;
	}

	public function resolve(bindingId:String):Null<CompilerType> {
		var facts = tables;
		if (facts != null) {
			if (facts.refinedTypes.exists(bindingId))
				return facts.refinedTypes.get(bindingId);
			var stableTypes = facts.stableRefinedTypes;
			if (stableTypes != null && stableTypes.exists(bindingId))
				return stableTypes.get(bindingId);
			if (forgets(facts, bindingId))
				return null;
			if (forgetsAcrossCalls(facts, bindingId))
				return parent == null ? null : parent.resolveStable(bindingId);
		}
		var outer = parent;
		return outer == null ? null : outer.resolve(bindingId);
	}

	/**
	 * Adds to `into` each key this branch's own tables name (refined, or forgotten one by one), and returns whether it also
	 * forgot facts wholesale, by path prefix, namespace, field or mention: those name no key, and can hide any expression
	 * fact it inherits. A branch that recorded nothing adds nothing.
	 */
	public function collectOwnKeys(into:Map<String, Bool>):Bool {
		var facts = tables;
		if (facts == null)
			return false;
		if (!Maps.isEmpty(facts.refinedTypes))
			for (key in facts.refinedTypes.keys())
				into.set(key, true);
		var stableTypes = facts.stableRefinedTypes;
		if (stableTypes != null)
			for (key in stableTypes.keys())
				into.set(key, true);
		var invalidated = facts.invalidated;
		if (invalidated != null)
			for (key in invalidated.keys())
				into.set(key, true);
		return facts.forgetsWholesale();
	}

	/** Whether this branch recorded no fact of its own. */
	public function recordsNothing():Bool
		return tables == null;

	/** All fact keys visible from this branch, including facts inherited from its parent. */
	public function keys():Array<String> {
		var result:Array<String> = [], seen:Map<String, Bool> = [];
		collectKeys(result, seen);
		return result;
	}

	function collectKeys(result:Array<String>, seen:Map<String, Bool>):Void {
		if (parent != null)
			parent.collectKeys(result, seen);
		var facts = tables;
		if (facts == null)
			return;
		if (!Maps.isEmpty(facts.refinedTypes))
			for (key in facts.refinedTypes.keys())
				if (!seen.exists(key)) {
					seen.set(key, true);
					result.push(key);
				}
		var stableTypes = facts.stableRefinedTypes;
		if (stableTypes != null)
			for (key in stableTypes.keys())
				if (!seen.exists(key)) {
					seen.set(key, true);
					result.push(key);
				}
		var invalidated = facts.invalidated;
		if (invalidated != null)
			for (key in invalidated.keys())
				if (!seen.exists(key)) {
					seen.set(key, true);
					result.push(key);
				}
	}

	function resolveStable(bindingId:String):Null<CompilerType> {
		var facts = tables;
		if (facts != null) {
			if (forgets(facts, bindingId))
				return null;
			var stableTypes = facts.stableRefinedTypes;
			if (stableTypes != null && stableTypes.exists(bindingId))
				return stableTypes.get(bindingId);
		}
		return parent == null ? null : parent.resolveStable(bindingId);
	}

	/** Whether the visible fact survives calls, including facts inherited through a branch. */
	public function isStable(bindingId:String):Bool {
		if (resolve(bindingId) == null)
			return false;
		var facts = tables;
		if (facts != null) {
			if (facts.refinedTypes.exists(bindingId))
				return false;
			var stableTypes = facts.stableRefinedTypes;
			if (stableTypes != null && stableTypes.exists(bindingId))
				return true;
			if (forgetsAcrossCalls(facts, bindingId))
				return parent != null && parent.resolveStable(bindingId) != null;
		}
		return parent != null && parent.isStable(bindingId);
	}

	public function invalidatePrefix(prefix:String):Void {
		if (invalidationSink != null)
			invalidationSink.invalidatePrefix(prefix);
		var facts = own();
		if (!Maps.isEmpty(facts.refinedTypes))
			for (bindingId in facts.refinedTypes.keys())
				if (isUnder(bindingId, prefix))
					forgetRefined(facts, bindingId);
		var stableTypes = facts.stableRefinedTypes;
		if (stableTypes != null)
			for (bindingId in stableTypes.keys())
				if (isUnder(bindingId, prefix))
					forgetStable(facts, bindingId);
		var callCleared = facts.callCleared;
		if (callCleared != null)
			for (bindingId in [for (key in callCleared.keys()) key])
				if (isUnder(bindingId, prefix))
					callCleared.remove(bindingId);
		facts.invalidatedPrefixes = FactTables.added(facts.invalidatedPrefixes, prefix);
	}

	public function invalidateNamespace(prefix:String):Void {
		// With no expression fact along the chain there is nothing under an expression prefix to forget: not here, not in the
		// branch a merge replays this into, nor at an exceptional exit, whose branches extend part of this chain. Most calls
		// are such, and recording them made a branch's tables for nothing.
		if (StringTools.startsWith(prefix, EXPRESSION_PREFIX) && !mayResolveExpressions())
			return;
		if (invalidationSink != null)
			invalidationSink.invalidateNamespace(prefix);
		var facts = own();
		if (!Maps.isEmpty(facts.refinedTypes))
			for (bindingId in facts.refinedTypes.keys())
				if (StringTools.startsWith(bindingId, prefix))
					forgetRefinedByCall(facts, bindingId);
		// Every unknown call forgets the same namespace again; once recorded, it is recorded.
		var namespaces = facts.invalidatedNamespaces;
		if (namespaces == null || namespaces.indexOf(prefix) < 0)
			facts.invalidatedNamespaces = FactTables.added(namespaces, prefix);
	}

	/** Forgets every fact under `prefix`, including stable ones, in this branch and the branches it extends. */
	public function invalidateNamespaceCompletely(prefix:String):Void {
		if (invalidationSink != null)
			invalidationSink.invalidateNamespaceCompletely(prefix);
		var facts = own();
		if (!Maps.isEmpty(facts.refinedTypes))
			for (bindingId in facts.refinedTypes.keys())
				if (StringTools.startsWith(bindingId, prefix))
					forgetRefined(facts, bindingId);
		var stableTypes = facts.stableRefinedTypes;
		if (stableTypes != null)
			for (bindingId in stableTypes.keys())
				if (StringTools.startsWith(bindingId, prefix))
					forgetStable(facts, bindingId);
		var callCleared = facts.callCleared;
		if (callCleared != null)
			for (bindingId in [for (key in callCleared.keys()) key])
				if (StringTools.startsWith(bindingId, prefix))
					callCleared.remove(bindingId);
		facts.erasedNamespaces = FactTables.added(facts.erasedNamespaces, prefix);
	}

	/** Forgets every expression fact whose path mentions `fragment`, such as a map entry keyed by a reassigned local. */
	public function invalidateMentioning(fragment:String):Void {
		if (invalidationSink != null)
			invalidationSink.invalidateMentioning(fragment);
		var facts = own(), expressionPrefix = EXPRESSION_PREFIX;
		if (!Maps.isEmpty(facts.refinedTypes))
			for (bindingId in facts.refinedTypes.keys())
				if (StringTools.startsWith(bindingId, expressionPrefix) && bindingId.indexOf(fragment) >= 0)
					forgetRefined(facts, bindingId);
		var stableTypes = facts.stableRefinedTypes;
		if (stableTypes != null)
			for (bindingId in stableTypes.keys())
				if (StringTools.startsWith(bindingId, expressionPrefix) && bindingId.indexOf(fragment) >= 0)
					forgetStable(facts, bindingId);
		var callCleared = facts.callCleared;
		if (callCleared != null)
			for (bindingId in [for (key in callCleared.keys()) key])
				if (bindingId.indexOf(fragment) >= 0)
					callCleared.remove(bindingId);
		facts.erasedMentions = FactTables.added(facts.erasedMentions, fragment);
	}

	/**
	 * Whether these tables forget `bindingId` outright: invalidated, under an invalidated prefix or erased namespace, or
	 * mentioning an erased fragment.
	 */
	static function forgets(facts:FactTables, bindingId:String):Bool {
		var prefixes = facts.invalidatedPrefixes;
		if (prefixes != null)
			for (prefix in prefixes)
				if (isUnder(bindingId, prefix))
					return true;
		var invalidated = facts.invalidated;
		if (invalidated != null && invalidated.exists(bindingId))
			return true;
		var erased = facts.erasedNamespaces;
		if (erased != null)
			for (prefix in erased)
				if (StringTools.startsWith(bindingId, prefix))
					return true;
		return mentionsErased(facts, bindingId);
	}

	/** Whether these tables forget `bindingId` as a call does, keeping what calls cannot change: by namespace or field. */
	static function forgetsAcrossCalls(facts:FactTables, bindingId:String):Bool {
		var namespaces = facts.invalidatedNamespaces;
		if (namespaces != null)
			for (prefix in namespaces)
				if (StringTools.startsWith(bindingId, prefix))
					return true;
		return mentionsInvalidatedField(facts, bindingId);
	}

	static function mentionsErased(facts:FactTables, bindingId:String):Bool {
		var mentions = facts.erasedMentions;
		if (mentions == null || !StringTools.startsWith(bindingId, EXPRESSION_PREFIX))
			return false;
		for (fragment in mentions)
			if (bindingId.indexOf(fragment) >= 0)
				return true;
		return false;
	}


	public function invalidateAllExpressions():Void
		invalidateNamespace("$expression:");

	/**
	 * Forgets the expression facts a store to any object's field `field` could falsify: every path with a `field`
	 * segment, whatever the receiver, since another name may alias it. Like `invalidateAllExpressions`, facts calls
	 * cannot change survive.
	 */
	public function invalidateField(field:String):Void {
		if (invalidationSink != null)
			invalidationSink.invalidateField(field);
		var facts = own();
		if (!Maps.isEmpty(facts.refinedTypes))
			for (bindingId in facts.refinedTypes.keys())
				if (mentionsField(bindingId, field))
					forgetRefinedByCall(facts, bindingId);
		facts.invalidatedFields = FactTables.added(facts.invalidatedFields, field);
	}

	/** Whether an expression fact's path has a `.field` segment, ending the path or followed by `.` or a map-entry `:`. */
	static function mentionsField(bindingId:String, field:String):Bool {
		if (field.length == 0 || !StringTools.startsWith(bindingId, EXPRESSION_PREFIX))
			return false;
		// ".field" followed by the end, "." or ":"; found as `field` with a "." before it, so no "." + field string is made per call.
		var from = 0;
		while (true) {
			var at = bindingId.indexOf(field, from);
			if (at < 0)
				return false;
			if (at > 0 && bindingId.charCodeAt(at - 1) == 46) {
				var end = at + field.length;
				if (end == bindingId.length)
					return true;
				var next = bindingId.charCodeAt(end);
				if (next == 46 || next == 58)
					return true;
			}
			from = at + 1;
		}
	}

	/** Removes a refinement a call may have falsified, keeping its type for `resolveAcrossCalls`. */
	static function forgetRefinedByCall(facts:FactTables, bindingId:String):Void {
		var type = facts.refinedTypes.get(bindingId);
		if (type == null)
			return;
		var callCleared = facts.callCleared;
		if (callCleared == null)
			callCleared = facts.callCleared = [];
		callCleared.set(bindingId, type);
		forgetRefined(facts, bindingId);
	}

	static function forgetCallCleared(facts:FactTables, bindingId:String):Void {
		var callCleared = facts.callCleared;
		if (callCleared != null)
			callCleared.remove(bindingId);
	}

	/**
	 * What `bindingId` resolves to when calls and stores to other objects' fields of its name are taken to change nothing, as Haxe's
	 * Loose null safety takes them: the refinement a call cleared still holds, until an assignment to the path itself.
	 */
	public function resolveAcrossCalls(bindingId:String):Null<CompilerType> {
		var facts = tables;
		if (facts != null) {
			if (facts.refinedTypes.exists(bindingId))
				return facts.refinedTypes.get(bindingId);
			var stableTypes = facts.stableRefinedTypes;
			if (stableTypes != null && stableTypes.exists(bindingId))
				return stableTypes.get(bindingId);
			var callCleared = facts.callCleared;
			if (callCleared != null && callCleared.exists(bindingId))
				return callCleared.get(bindingId);
			if (forgets(facts, bindingId))
				return null;
		}
		var outer = parent;
		return outer == null ? null : outer.resolveAcrossCalls(bindingId);
	}

	/** Removes a refinement an assignment or call may have falsified, remembering that it was there. */
	static function forgetRefined(facts:FactTables, bindingId:String):Void
		if (facts.refinedTypes.remove(bindingId))
			markCleared(facts, bindingId);

	static function forgetStable(facts:FactTables, bindingId:String):Void {
		var stableTypes = facts.stableRefinedTypes;
		if (stableTypes != null && stableTypes.remove(bindingId))
			markCleared(facts, bindingId);
	}

	static function markCleared(facts:FactTables, bindingId:String):Void {
		var cleared = facts.cleared;
		if (cleared == null)
			cleared = facts.cleared = [];
		cleared.set(bindingId, true);
	}

	/**
	 * Whether `bindingId`, which no longer resolves here, had a refinement that an assignment or call cleared: one this branch
	 * or a branch it extends removed, or one a branch it extends still holds but a nearer invalidation hides. A path never
	 * refined has neither.
	 */
	public function wasCleared(bindingId:String):Bool {
		var current = this;
		while (current != null) {
			var facts = current.tables;
			if (facts != null) {
				var cleared = facts.cleared;
				if (cleared != null && cleared.exists(bindingId))
					return true;
				var stableTypes = facts.stableRefinedTypes;
				if (facts.refinedTypes.exists(bindingId) || stableTypes != null && stableTypes.exists(bindingId))
					return true;
			}
			current = current.parent;
		}
		return false;
	}

	static function mentionsInvalidatedField(facts:FactTables, bindingId:String):Bool {
		var fields = facts.invalidatedFields;
		if (fields == null)
			return false;
		for (field in fields)
			if (mentionsField(bindingId, field))
				return true;
		return false;
	}
}
