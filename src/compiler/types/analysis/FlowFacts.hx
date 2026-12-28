package compiler.types.analysis;

import compiler.core.Maps;
import compiler.types.Type.CompilerType;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.analysis.FlowPlace.FlowRegion;
import compiler.types.analysis.FlowPlace.FlowRegions;

/**
 * The facts one branch records. Refinements are the common fact; every other table is made with its first entry, since a
 * branch's tables seldom hold more than one or two kinds, and is null until then.
 */
private class FactTables {
	public final refinedTypes:Map<FlowPlace, CompilerType> = [];
	public var assignmentTypes:Null<Map<FlowPlace, Null<CompilerType>>> = null;
	public var stableRefinedTypes:Null<Map<FlowPlace, CompilerType>> = null;
	public var invalidated:Null<Map<FlowPlace, Bool>> = null;

	/** The other types of a refined place's value, beside its refinement here (`FlowFacts.views`). */
	public var views:Null<Map<FlowPlace, Array<CompilerType>>> = null;

	/** Places forgotten with every place read through them (`FlowFacts.invalidateUnder`). */
	public var invalidatedPrefixes:Null<Array<FlowPlace>> = null;

	public var invalidatedNamespaces:Null<Array<FlowRegion>> = null;
	public var erasedNamespaces:Null<Array<FlowRegion>> = null;

	/** Locals every expression place mentioning which was forgotten (`FlowFacts.invalidateMentioning`). */
	public var erasedMentions:Null<Array<TypedLocal>> = null;

	public var invalidatedFields:Null<Array<String>> = null;

	/** The keys whose refinement an invalidation removed from these tables, made with the first; for explaining a lost check. */
	public var cleared:Null<Map<FlowPlace, Bool>> = null;

	public function new() {}

	/**
	 * Empties the tables for another branch's facts. The maps stay, which is what reusing them saves; clearing an empty one
	 * could still allocate (`ObjectMap.clear`). What is null by meaning (`forgetsWholesale`) is null again.
	 */
	public function reset():Void {
		clear(refinedTypes);
		clear(assignmentTypes);
		clear(stableRefinedTypes);
		clear(invalidated);
		clear(views);
		clear(cleared);
		invalidatedPrefixes = null;
		invalidatedNamespaces = null;
		erasedNamespaces = null;
		erasedMentions = null;
		invalidatedFields = null;
	}

	static inline function clear<V>(table:Null<Map<FlowPlace, V>>):Void
		if (table != null && !Maps.isEmpty(table))
			table.clear();

	public function assignments():Map<FlowPlace, Null<CompilerType>> {
		var table = assignmentTypes;
		if (table == null)
			table = assignmentTypes = [];
		return table;
	}

	public function stable():Map<FlowPlace, CompilerType> {
		var table = stableRefinedTypes;
		if (table == null)
			table = stableRefinedTypes = [];
		return table;
	}

	public function invalidatedKeys():Map<FlowPlace, Bool> {
		var table = invalidated;
		if (table == null)
			table = invalidated = [];
		return table;
	}

	public function setViews(place:FlowPlace, types:Null<Array<CompilerType>>):Void {
		var table = views;
		if (types == null) {
			if (table != null)
				table.remove(place);
			return;
		}
		if (table == null)
			table = views = [];
		table.set(place, types);
		place.hasViews = true;
	}

	/** `list` with `value` added, made when there is none yet. */
	public static function added<T>(list:Null<Array<T>>, value:T):Array<T> {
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

/** Branch-local facts about places (`FlowPlace`): a binding's value, or a place an expression reads. */
class FlowFacts {
	var parent:Null<FlowFacts>;
	var invalidationSink:Null<FlowFacts>;

	/** Most branches record no fact, so a branch's tables are made with its first one (`own`); until then it has none. */
	var tables:Null<FactTables> = null;

	/** Emptied tables for the next branch this is reused for to record its facts in (`recycle`). */
	var spareTables:Null<FactTables> = null;

	/** How many expression-place facts this branch refined: with none along its chain, no expression place resolves. */
	var expressionRefinements = 0;

	/** Whether this is a try's summary of invalidations (`trackInvalidations`), which keeps each one whatever it holds. */
	var summarizes = false;

	public function new(?parent:FlowFacts) {
		this.parent = parent;
		invalidationSink = parent == null ? null : parent.invalidationSink;
	}

	/** Makes this, which nothing refers to any more, empty for `reuse`: it keeps its emptied tables, and refers to nothing. */
	public function recycle():Void {
		var used = tables;
		if (used != null) {
			used.reset();
			spareTables = used;
			tables = null;
		}
		parent = null;
		invalidationSink = null;
		expressionRefinements = 0;
		summarizes = false;
	}

	/** Makes this, recycled, the facts of a branch of `parent`, as a new one is. */
	public function reuse(parent:Null<FlowFacts>):Void {
		this.parent = parent;
		invalidationSink = parent == null ? null : parent.invalidationSink;
	}

	/** This branch's tables, made on the first fact it records. */
	function own():FactTables {
		var current = tables;
		if (current == null) {
			current = spareTables;
			if (current == null)
				current = new FactTables();
			else
				spareTables = null;
			tables = current;
		}
		return current;
	}

	/** Keep all invalidations, including those later hidden by a new refinement, for exceptional exits. */
	public function trackInvalidations():FlowFacts {
		var summary = new FlowFacts();
		summary.summarizes = true;
		summary.invalidationSink = invalidationSink;
		invalidationSink = summary;
		return summary;
	}

	/** Retain the type guaranteed by every assignment; null denotes an unknown write. */
	function captureWrite(place:FlowPlace, type:Null<CompilerType>):Void {
		var facts = own();
		facts.invalidatedKeys().set(place, true);
		var assignments = facts.assignments();
		if (!assignments.exists(place))
			assignments.set(place, type);
		else {
			var previous = assignments.get(place);
			if (previous == null || type == null)
				assignments.set(place, null);
			else if (!TypeRelations.equals(previous, type))
				assignments.set(place, null);
		}
		if (invalidationSink != null)
			invalidationSink.captureWrite(place, type);
	}

	/** Whether an enclosing try keeps this branch's writes (`trackInvalidations`): otherwise `recordAssignment` does nothing. */
	public function recordsAssignments():Bool
		return invalidationSink != null;

	public function recordAssignment(place:FlowPlace, type:CompilerType):Void {
		if (invalidationSink != null)
			invalidationSink.captureWrite(place, type);
	}

	public function applyInvalidations(summary:FlowFacts):Void {
		var recorded = summary.tables;
		if (recorded == null)
			return;
		var preserved:Map<FlowPlace, CompilerType> = [], assignments = recorded.assignmentTypes;
		if (assignments != null)
			for (place in assignments.keys()) {
				var assigned = assignments.get(place),
					entry = resolve(place);
				// Replacing a non-null local with another non-null value keeps its type, but not its field facts.
				if (place.isBinding()
					&& assigned != null
					&& entry != null
					&& TypeRelations.equals(entry, assigned))
					preserved.set(place, entry);
			}
		// These effects were already recorded in enclosing tries; replaying them is not a new unknown write.
		var outerSink = invalidationSink;
		invalidationSink = null;
		var invalidated = recorded.invalidated;
		if (invalidated != null)
			for (place in invalidated.keys())
				invalidate(place);
		var prefixes = recorded.invalidatedPrefixes;
		if (prefixes != null)
			for (prefix in prefixes)
				invalidateUnder(prefix);
		var namespaces = recorded.invalidatedNamespaces;
		if (namespaces != null)
			for (region in namespaces)
				invalidateRegion(region);
		var erased = recorded.erasedNamespaces;
		if (erased != null)
			for (region in erased)
				eraseRegion(region);
		var mentions = recorded.erasedMentions;
		if (mentions != null)
			for (local in mentions)
				invalidateMentioning(local);
		var fields = recorded.invalidatedFields;
		if (fields != null)
			for (field in fields)
				invalidateField(field);
		for (place => type in preserved)
			refine(place, type);
		invalidationSink = outerSink;
	}

	/** Records that the value of `place` is a `type`, and one of each of `views` too. */
	public function refine(place:FlowPlace, type:CompilerType, stable:Bool = false,
			?views:Array<CompilerType>):Void {
		var facts = own();
		if (!place.isBinding())
			expressionRefinements++;
		var invalidated = facts.invalidated;
		if (invalidated != null)
			invalidated.remove(place);
		if (stable) {
			facts.refinedTypes.remove(place);
			facts.stable().set(place, type);
		} else {
			var stableTypes = facts.stableRefinedTypes;
			if (stableTypes != null)
				stableTypes.remove(place);
			facts.refinedTypes.set(place, type);
		}
		facts.setViews(place, views);
	}

	public function invalidate(place:FlowPlace):Void {
		if (invalidationSink != null)
			invalidationSink.captureWrite(place, null);
		var facts = own();
		forgetRefined(facts, place);
		forgetStable(facts, place);
		facts.invalidatedKeys().set(place, true);
	}

	/** Whether an expression place may resolve here: false when no branch along the chain refined one, so callers skip naming it. */
	public function mayResolveExpressions():Bool {
		// A summary holds no fact of its own, but records every invalidation the branches it summarizes make: the facts it
		// replays them into are the try's, which it does not see.
		if (summarizes)
			return true;
		var current:Null<FlowFacts> = this;
		while (current != null) {
			if (current.expressionRefinements > 0)
				return true;
			current = current.parent;
		}
		return false;
	}

	public function resolve(place:FlowPlace):Null<CompilerType> {
		var facts = tables;
		if (facts != null) {
			if (facts.refinedTypes.exists(place))
				return facts.refinedTypes.get(place);
			var stableTypes = facts.stableRefinedTypes;
			if (stableTypes != null && stableTypes.exists(place))
				return stableTypes.get(place);
			if (forgets(facts, place))
				return null;
			if (forgetsAcrossCalls(facts, place))
				return parent == null ? null : parent.resolveStable(place);
		}
		var outer = parent;
		return outer == null ? null : outer.resolve(place);
	}

	/**
	 * The other types the value of `place` has, beside the one it resolves to: a `Base` that tested as an interface is still a
	 * `Base`. Null where its fact has one type. They are a part of that fact, recorded and forgotten with it.
	 */
	public function views(place:FlowPlace):Null<Array<CompilerType>> {
		if (!place.hasViews)
			return null;
		var current:Null<FlowFacts> = this, stableOnly = false;
		while (current != null) {
			var facts = current.tables;
			if (facts != null) {
				var stableTypes = facts.stableRefinedTypes;
				if ((!stableOnly && facts.refinedTypes.exists(place))
					|| (stableTypes != null && stableTypes.exists(place))) {
					var table = facts.views;
					return table == null ? null : table.get(place);
				}
				if (forgets(facts, place))
					return null;
				stableOnly = stableOnly || forgetsAcrossCalls(facts, place);
			}
			current = current.parent;
		}
		return null;
	}

	/**
	 * Adds to `into` each place this branch's own tables name (refined, or forgotten one by one), and returns whether it also
	 * forgot facts wholesale, under a place, by region, field or mention: those name no place, and can hide any expression
	 * fact it inherits. A branch that recorded nothing adds nothing.
	 */
	public function collectOwnKeys(into:Map<FlowPlace, Bool>):Bool {
		var facts = tables;
		if (facts == null)
			return false;
		if (!Maps.isEmpty(facts.refinedTypes))
			for (place in facts.refinedTypes.keys())
				into.set(place, true);
		var stableTypes = facts.stableRefinedTypes;
		if (stableTypes != null)
			for (place in stableTypes.keys())
				into.set(place, true);
		var invalidated = facts.invalidated;
		if (invalidated != null)
			for (place in invalidated.keys())
				into.set(place, true);
		return facts.forgetsWholesale();
	}

	/** Whether this branch recorded no fact of its own. */
	public function recordsNothing():Bool
		return tables == null;

	/** Every place a fact visible from this branch names, its parent's included. */
	public function keys():Array<FlowPlace> {
		var result:Array<FlowPlace> = [], seen = ScopeScratch.worker().places;
		collectKeys(result, seen);
		seen.clear();
		return result;
	}

	function collectKeys(result:Array<FlowPlace>, seen:Map<FlowPlace, Bool>):Void {
		if (parent != null)
			parent.collectKeys(result, seen);
		var facts = tables;
		if (facts == null)
			return;
		if (!Maps.isEmpty(facts.refinedTypes))
			for (place in facts.refinedTypes.keys())
				if (!seen.exists(place)) {
					seen.set(place, true);
					result.push(place);
				}
		var stableTypes = facts.stableRefinedTypes;
		if (stableTypes != null)
			for (place in stableTypes.keys())
				if (!seen.exists(place)) {
					seen.set(place, true);
					result.push(place);
				}
		var invalidated = facts.invalidated;
		if (invalidated != null)
			for (place in invalidated.keys())
				if (!seen.exists(place)) {
					seen.set(place, true);
					result.push(place);
				}
	}

	function resolveStable(place:FlowPlace):Null<CompilerType> {
		var facts = tables;
		if (facts != null) {
			if (forgets(facts, place))
				return null;
			var stableTypes = facts.stableRefinedTypes;
			if (stableTypes != null && stableTypes.exists(place))
				return stableTypes.get(place);
		}
		return parent == null ? null : parent.resolveStable(place);
	}

	/** Whether the visible fact survives calls, including facts inherited through a branch. */
	public function isStable(place:FlowPlace):Bool {
		if (resolve(place) == null)
			return false;
		var facts = tables;
		if (facts != null) {
			if (facts.refinedTypes.exists(place))
				return false;
			var stableTypes = facts.stableRefinedTypes;
			if (stableTypes != null && stableTypes.exists(place))
				return true;
			if (forgetsAcrossCalls(facts, place))
				return parent != null && parent.resolveStable(place) != null;
		}
		return parent != null && parent.isStable(place);
	}

	/** Forgets `prefix` and every place read through it, at any depth, or picked by it (`a`, `a.b`, `a[0]`, `m[a]`). */
	public function invalidateUnder(prefix:FlowPlace):Void {
		if (!prefix.isBinding() && !mayResolveExpressions())
			return;
		if (invalidationSink != null)
			invalidationSink.invalidateUnder(prefix);
		var facts = own();
		if (!Maps.isEmpty(facts.refinedTypes))
			for (place in facts.refinedTypes.keys())
				if (place.reads(prefix))
					forgetRefined(facts, place);
		var stableTypes = facts.stableRefinedTypes;
		if (stableTypes != null)
			for (place in stableTypes.keys())
				if (place.reads(prefix))
					forgetStable(facts, place);
		var prefixes = facts.invalidatedPrefixes;
		if (prefixes == null || !containsPlace(prefixes, prefix))
			facts.invalidatedPrefixes = FactTables.added(prefixes, prefix);
	}

	static function containsPlace(places:Array<FlowPlace>, place:FlowPlace):Bool {
		for (each in places)
			if (each == place)
				return true;
		return false;
	}

	/** Forgets what a call may change in `region`, keeping what calls cannot change (`resolveAcrossCalls`). */
	public function invalidateRegion(region:FlowRegion):Void {
		// With no expression fact along the chain there is nothing in a region to forget: not here, not in the branch a merge
		// replays this into, nor at an exceptional exit, whose branches extend part of this chain. Most calls are such, and
		// recording them made a branch's tables for nothing.
		if (!mayResolveExpressions())
			return;
		if (invalidationSink != null)
			invalidationSink.invalidateRegion(region);
		var facts = own();
		if (!Maps.isEmpty(facts.refinedTypes))
			for (place in facts.refinedTypes.keys())
				if (FlowRegions.contains(region, place))
					forgetRefined(facts, place);
		// Every unknown call forgets the same region again; once recorded, it is recorded.
		var namespaces = facts.invalidatedNamespaces;
		if (namespaces == null || !containsRegion(namespaces, region))
			facts.invalidatedNamespaces = FactTables.added(namespaces, region);
	}

	static function containsRegion(regions:Array<FlowRegion>, region:FlowRegion):Bool {
		for (each in regions)
			if (FlowRegions.same(each, region))
				return true;
		return false;
	}

	/** Forgets every fact in `region`, including stable ones, in this branch and the branches it extends. */
	public function eraseRegion(region:FlowRegion):Void {
		if (!mayResolveExpressions())
			return;
		if (invalidationSink != null)
			invalidationSink.eraseRegion(region);
		var facts = own();
		if (!Maps.isEmpty(facts.refinedTypes))
			for (place in facts.refinedTypes.keys())
				if (FlowRegions.contains(region, place))
					forgetRefined(facts, place);
		var stableTypes = facts.stableRefinedTypes;
		if (stableTypes != null)
			for (place in stableTypes.keys())
				if (FlowRegions.contains(region, place))
					forgetStable(facts, place);
		var erased = facts.erasedNamespaces;
		if (erased == null || !containsRegion(erased, region))
			facts.erasedNamespaces = FactTables.added(erased, region);
	}

	/** Forgets every expression fact whose place reads `local`, such as a map entry keyed by a reassigned local. */
	public function invalidateMentioning(local:TypedLocal):Void {
		if (!mayResolveExpressions())
			return;
		if (invalidationSink != null)
			invalidationSink.invalidateMentioning(local);
		var facts = own();
		if (!Maps.isEmpty(facts.refinedTypes))
			for (place in facts.refinedTypes.keys())
				if (place.mentions(local))
					forgetRefined(facts, place);
		var stableTypes = facts.stableRefinedTypes;
		if (stableTypes != null)
			for (place in stableTypes.keys())
				if (place.mentions(local))
					forgetStable(facts, place);
		var mentions = facts.erasedMentions;
		if (mentions == null || mentions.indexOf(local) < 0)
			facts.erasedMentions = FactTables.added(mentions, local);
	}

	/**
	 * Whether these tables forget `place` outright: invalidated, under an invalidated place or in an erased region, or reading
	 * an erased local.
	 */
	static function forgets(facts:FactTables, place:FlowPlace):Bool {
		var prefixes = facts.invalidatedPrefixes;
		if (prefixes != null)
			for (prefix in prefixes)
				if (place.reads(prefix))
					return true;
		var invalidated = facts.invalidated;
		if (invalidated != null && invalidated.exists(place))
			return true;
		if (place.isBinding())
			return false;
		var erased = facts.erasedNamespaces;
		if (erased != null)
			for (region in erased)
				if (FlowRegions.contains(region, place))
					return true;
		var mentions = facts.erasedMentions;
		if (mentions != null)
			for (local in mentions)
				if (place.mentions(local))
					return true;
		return false;
	}

	/** Whether these tables forget `place` as a call does, keeping what calls cannot change: by region or field. */
	static function forgetsAcrossCalls(facts:FactTables, place:FlowPlace):Bool {
		if (place.isBinding())
			return false;
		var namespaces = facts.invalidatedNamespaces;
		if (namespaces != null)
			for (region in namespaces)
				if (FlowRegions.contains(region, place))
					return true;
		var fields = facts.invalidatedFields;
		if (fields != null)
			for (field in fields)
				if (place.readsField(field))
					return true;
		return false;
	}

	public function invalidateAllExpressions():Void
		invalidateRegion(FlowRegion.Expressions);

	/**
	 * Forgets the expression facts a store to any object's field `field` could falsify: every place read through a field of
	 * that name, whatever the receiver, since another name may alias it. Like `invalidateAllExpressions`, facts calls cannot
	 * change survive.
	 */
	public function invalidateField(field:String):Void {
		if (!mayResolveExpressions())
			return;
		if (invalidationSink != null)
			invalidationSink.invalidateField(field);
		var facts = own();
		if (!Maps.isEmpty(facts.refinedTypes))
			for (place in facts.refinedTypes.keys())
				if (place.readsField(field))
					forgetRefined(facts, place);
		var fields = facts.invalidatedFields;
		if (fields == null || fields.indexOf(field) < 0)
			facts.invalidatedFields = FactTables.added(fields, field);
	}

	/** Removes a refinement an assignment or call may have falsified, remembering that it was there. */
	static function forgetRefined(facts:FactTables, place:FlowPlace):Void
		if (facts.refinedTypes.remove(place)) {
			facts.setViews(place, null);
			markCleared(facts, place);
		}

	static function forgetStable(facts:FactTables, place:FlowPlace):Void {
		var stableTypes = facts.stableRefinedTypes;
		if (stableTypes != null && stableTypes.remove(place)) {
			facts.setViews(place, null);
			markCleared(facts, place);
		}
	}

	static function markCleared(facts:FactTables, place:FlowPlace):Void {
		var cleared = facts.cleared;
		if (cleared == null)
			cleared = facts.cleared = [];
		cleared.set(place, true);
	}

	/**
	 * Whether `place`, which no longer resolves here, had a refinement that an assignment or call cleared: one this branch or
	 * a branch it extends removed, or one a branch it extends still holds but a nearer invalidation hides. A place never
	 * refined has neither.
	 */
	public function wasCleared(place:FlowPlace):Bool {
		var current:Null<FlowFacts> = this;
		while (current != null) {
			var facts = current.tables;
			if (facts != null) {
				var cleared = facts.cleared;
				if (cleared != null && cleared.exists(place))
					return true;
				var stableTypes = facts.stableRefinedTypes;
				if (facts.refinedTypes.exists(place) || (stableTypes != null && stableTypes.exists(place)))
					return true;
			}
			current = current.parent;
		}
		return false;
	}
}
