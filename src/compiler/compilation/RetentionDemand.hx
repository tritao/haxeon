package compiler.compilation;

import compiler.compilation.ModuleFunctionEdges.RetentionEntry;
import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.semantic.DeclarationFacts;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.semantic.DeclarationFacts.UnitReads;
import compiler.types.typing.RetainedFromPrevious.RetainedTypes;

enum RetentionGroup {
	Owner;
	EnumHelper;
	Specialization;
}

/** Flat edges read from every module when the index is unavailable or being checked. */
class RetentionScan {
	public final roots:Array<RetentionEntry> = [];
	public final requests:Array<Int> = [];
	public final byOwner:Map<String, Array<RetentionEntry>> = [];
	public final byEnum:Map<String, Array<RetentionEntry>> = [];
	public final bySpecialization:Map<String, Array<RetentionEntry>> = [];

	public function new() {}

	public function members(kind:RetentionGroup, key:String, into:Array<RetentionEntry>):Void {
		var group = switch kind {
			case Owner: byOwner.get(key);
			case EnumHelper: byEnum.get(key);
			case Specialization: bySpecialization.get(key);
		};
		if (group != null)
			for (member in group)
				into.push(member);
	}
}

/**
 * Generated types needed by code retained from the previous build. Both the module index and
 * the full scan supply roots and member lookups. Each reached unit is queued once, before
 * following its requests, so recursive calls cannot keep an unrooted cycle alive.
 */
class RetentionDemand {
	final facts:DeclarationFacts;
	public final classes:Map<String, Bool> = [];
	public final enums:Map<String, Bool> = [];
	final reached:Map<Int, Bool> = [];
	final units:Array<Int> = [];
	final owners:Array<String> = [];
	final helpers:Array<String> = [];
	public final entries:Array<RetentionEntry> = [];

	public function new(facts:DeclarationFacts)
		this.facts = facts;

	public function retain(name:String):Void {
		if (!classes.exists(name)) {
			classes.set(name, true);
			owners.push(name);
		}
	}

	public function retainEnum(name:String):Void {
		if (!enums.exists(name)) {
			enums.set(name, true);
			helpers.push(name);
		}
	}

	public function request(id:Int):Void {
		if (!reached.exists(id)) {
			reached.set(id, true);
			units.push(id);
		}
	}

	public function requests(record:Null<UnitReads>):Void {
		var asked = record?.specializations;
		if (asked != null)
			for (id in asked)
				request(id);
	}

	function fromUnit(name:String):Void
		requests(facts.unitRecord(facts.existing(FactAspect.Unit, name)));

	public function drain(known:Map<String, Bool>, knownEnums:Map<String, Bool>,
			members:(RetentionGroup, String, Array<RetentionEntry>) -> Void):Void {
		while (true) {
			var id = units.pop();
			if (id != null) {
				members(Specialization, facts.name(id), entries);
				requests(facts.unitRecord(id));
				continue;
			}
			var owner = owners.pop();
			if (owner != null) {
				members(Owner, owner, entries);
				fromUnit(owner);
				continue;
			}
			var en = helpers.pop();
			if (en != null) {
				members(EnumHelper, en, entries);
				continue;
			}
			var entry = entries.pop();
			if (entry == null)
				break;
			// A specialized owner's method contributes calls only once its owner is retained.
			if (entry.owner != null)
				fromUnit(entry.name);
			var named = entry.mentions;
			if (named == null)
				continue;
			for (name in named.classes)
				if (known.exists(name))
					retain(name);
			for (name in named.enums)
				if (knownEnums.exists(name))
					retainEnum(name);
		}
	}

	/** Check mode only. Scan append-only lists of requests and member groups until both are exhausted. This uses
	 * neither the indexed root counts nor the production worklist and its member lookup. */
	public function check(known:Map<String, Bool>, knownEnums:Map<String, Bool>, scan:RetentionScan):Void {
		var types:Map<String, Bool> = [], enumTypes:Map<String, Bool> = [], calls:Map<Int, Bool> = [];
		var queued = scan.requests.copy(), groups = [scan.roots];
		function follow(id:Int):Void {
			var asked = facts.unitRecord(id)?.specializations;
			if (asked != null)
				for (next in asked)
					queued.push(next);
		}
		function visit(group:Null<Array<RetentionEntry>>):Void {
			if (group != null)
				groups.push(group);
		}
		var nextUnit = 0, nextGroup = 0;
		while (nextUnit < queued.length || nextGroup < groups.length) {
			while (nextUnit < queued.length) {
				var id = queued[nextUnit++];
				if (calls.exists(id))
					continue;
				calls.set(id, true);
				follow(id);
				visit(scan.bySpecialization.get(facts.name(id)));
			}
			while (nextGroup < groups.length)
				for (entry in groups[nextGroup++]) {
					if (entry.owner != null)
						follow(facts.existing(FactAspect.Unit, entry.name));
					var named = entry.mentions;
					if (named == null)
						continue;
					for (name in named.classes)
						if (known.exists(name) && !types.exists(name)) {
							types.set(name, true);
							follow(facts.existing(FactAspect.Unit, name));
							visit(scan.byOwner.get(name));
						}
					for (name in named.enums)
						if (knownEnums.exists(name) && !enumTypes.exists(name)) {
							enumTypes.set(name, true);
							visit(scan.byEnum.get(name));
						}
				}
		}
		function compare(kind:String, actual:Map<String, Bool>, expected:Map<String, Bool>):Void {
			for (name in expected.keys())
				if (!actual.exists(name))
					throw new InternalError('Retention index missed $kind "$name"');
			for (name in actual.keys())
				if (!expected.exists(name))
					throw new InternalError('Retention index kept unreachable $kind "$name"');
		}
		compare("class", classes, types);
		compare("enum", enums, enumTypes);
		for (id in calls.keys())
			if (!reached.exists(id))
				throw new InternalError('Retention index missed specialization "${facts.name(id)}"');
		for (id in reached.keys())
			if (!calls.exists(id))
				throw new InternalError('Retention index kept unreachable specialization "${facts.name(id)}"');
	}
}

/**
 * The demand of a build whose bodies compilation units gave (`RestoredReach`): each function's as the walk reaches it. The units
 * hold bodies only other programs reach, and the generated types those name are no part of this one: code that tests a value
 * against every class or enum the program has would test for them too.
 */
class ReachedDemand {
	final reach:ProgramUnits.RestoredReach;
	final demand:RetentionDemand;
	final scan:RetentionScan;
	final roots:Map<String, RetentionEntry>;

	/** By unit, the specializations its record asks for. */
	final asked:Map<String, Array<Int>>;

	var next = 0;

	public function new(reach:ProgramUnits.RestoredReach, demand:RetentionDemand, scan:RetentionScan,
			asked:Map<String, Array<Int>>) {
		this.reach = reach;
		this.demand = demand;
		this.scan = scan;
		this.asked = asked;
		roots = [for (entry in scan.roots) entry.name => entry];
	}

	/** The types the functions reached since the last call take besides those taken before; null for none. */
	public function take(known:Map<String, Bool>, knownEnums:Map<String, Bool>):Null<RetainedTypes> {
		var classes = demand.classes.copy(), enums = demand.enums.copy();
		while (next < reach.walked.length) {
			var name = reach.walked[next++], root = roots.get(name);
			if (root != null)
				demand.entries.push(root);
			for (id in asked.get(name) ?? [])
				demand.request(id);
		}
		demand.drain(known, knownEnums, scan.members);
		function added(before:Map<String, Bool>, after:Map<String, Bool>):Map<String, Bool>
			return [for (name in after.keys()) if (!before.exists(name)) name => true];
		var moreClasses = added(classes, demand.classes), moreEnums = added(enums, demand.enums);
		return Maps.isEmpty(moreClasses) && Maps.isEmpty(moreEnums) ? null : {classes: moreClasses, enums: moreEnums};
	}
}
