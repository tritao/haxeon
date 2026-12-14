package compiler.types.typing;

import compiler.core.Maps;
import compiler.types.Type.AnonymousField;
import compiler.types.Type.CompilerType;
import compiler.types.analysis.ClosureConversion;
import compiler.types.typing.TypeRepresentation.GenericOwnerRepresentation;

/** A type that names a type parameter, met where a structure or (`isEnum`) an enum it reaches is registered. */
typedef ParameterTypeUse = {
	final type:CompilerType;
	final isEnum:Bool;
}

/** A name given to a type that names a type parameter, by the function that gives it (`TypingSession.representedName`). */
typedef DeferredParameterName = {
	final type:CompilerType;
	final name:CompilerType->String;
}

/** A shared unit a unit used, and how much of each of the user's lists came before the use. */
private typedef UnitUse = {
	final name:String;
	final requests:Int;
	final conversion:ClosureConversionMark;
	final owners:Int;
	final enums:Int;
	final structures:Int;

	/** The unit the shared unit's anonymous types are attributed to when this is its first use, or null for none. */
	final anonymousOwner:Null<String>;
}

/**
 * What typing a unit produced: the helpers it requested, the lambdas, adapters and other functions closure conversion made
 * for it, the generic owners and enum specializations it needs, the anonymous types it uses, its incremental query records and
 * the shared units (generic function specializations, inline constants) it used.
 *
 * A unit is one function body or the field initializers of one class. Typing it reads only the program view and writes only to
 * its own output, so the outputs do not depend on the order units are typed in. `ProgramTyper` merges them into the program's
 * output in declaration order: a list keeps its first entry of each name, and a shared unit's output is merged where its first
 * user (in that order) used it. The program's output is also where typing outside any unit writes directly.
 */
@:lifetime(typed)
@:nullSafety(Strict)
class TypingOutput {
	/** Whether this is the output of a shared unit, typed for the first body that used it. */
	public final shared:Bool;

	/** How many body contexts were open when the unit began: a shared unit used from inside a body is part of its user's. */
	public final baseDepth:Int;

	public final requests = new HelperRequests();
	public final closureConversion = new ClosureConversion();
	public final records = new UnitRecords();

	/** The numbering of the names the unit's bodies generate, and the lambdas typed in them. */
	public final counters = new BodyCounters();

	// The lists below are made with their first entry: most units add to none of them.

	/** The generic owners and enum specializations the unit needs. */
	var discovered:Null<UnitDiscoveries> = null;

	var uses:Null<Array<UnitUse>> = null;

	/**
	 * The structures a shared unit's code met, which become the program's when the output is merged into it: a shared unit no
	 * code uses (an abstract member typed for its errors) is not in the program, and neither are its types.
	 */
	var pendingStructures:Null<Array<ProgramTypeUses>> = null;

	/** Anonymous types a shared unit's bodies use before any of their own body contexts is open: its user's. */
	var userAnonymousUses:Null<Map<String, Array<AnonymousField>>> = null;

	/**
	 * The types the unit's code met that name a type parameter, each a structure use or, with `isEnum`, an enum use: what the
	 * elaboration pass registers for the types it substitutes (`TypingSession.deferParameterUse`).
	 */
	var parameterUses:Null<Array<ParameterTypeUse>> = null;

	/** The names given provisionally to types that name a type parameter, by provisional name (`TypingSession.representedName`). */
	var parameterNames:Null<Map<String, DeferredParameterName>> = null;

	/** Whether this unit's output has already been merged into the program output. */
	public var closed(default, null):Bool = false;

	public function new(shared:Bool, baseDepth:Int) {
		this.shared = shared;
		this.baseDepth = baseDepth;
	}

	/** Whether typing recorded nothing in this output, so it can be reused as scratch and omitted from per-method caches. */
	public function isEmpty():Bool {
		var found = discovered, unitUses = uses, pending = pendingStructures, userUses = userAnonymousUses;
		return requests.count() == 0
			&& closureConversion.isEmpty()
			&& (found == null || found.owners.length == 0 && found.enums.length == 0)
			&& (unitUses == null || unitUses.length == 0)
			&& (pending == null || pending.length == 0)
			&& records.isEmpty()
			&& counters.isEmpty()
			&& (userUses == null || Maps.isEmpty(userUses));
	}

	function discoveries():UnitDiscoveries {
		var made = discovered;
		if (made == null)
			discovered = made = new UnitDiscoveries();
		return made;
	}

	/** Records a use of `type`, which names a type parameter, for the elaboration pass (`parameterUses`). */
	public function deferParameterUse(type:CompilerType, isEnum:Bool):Void {
		var made = parameterUses;
		if (made == null)
			parameterUses = made = [];
		made.push({type: type, isEnum: isEnum});
	}

	/** Records that `provisional` stands for the name `name` gives `type`, which names a type parameter. */
	public function deferParameterName(provisional:String, type:CompilerType,
			@:escaping name:CompilerType->String):Void {
		var made = parameterNames;
		if (made == null)
			parameterNames = made = [];
		made.set(provisional, {type: type, name: name});
	}

	/** What `provisional` stands for (`deferParameterName`), or null when this unit did not give it. */
	public function deferredParameterName(provisional:String):Null<DeferredParameterName> {
		var made = parameterNames;
		return made == null ? null : made.get(provisional);
	}

	/** How many uses `deferParameterUse` recorded. */
	public function parameterUseCount():Int {
		var made = parameterUses;
		return made == null ? 0 : made.length;
	}

	/** Removes and returns the uses recorded since the first `from`. */
	public function takeParameterUses(from:Int):Array<ParameterTypeUse> {
		var made = parameterUses;
		return made == null || made.length <= from ? [] : made.splice(from, made.length - from);
	}

	/** Adds a generic owner to be typed, unless it was requested before. */
	public function requestOwner(owner:GenericOwnerRepresentation):Void {
		var made = discoveries();
		if (made.ownerNames.exists(owner.name))
			return;
		made.ownerNames.set(owner.name, true);
		made.owners.push(owner);
	}

	/**
	 * On an unchanged rebuild retained callers can request owners before retyped callers do.
	 * Drain the merged program's pending requests in their previous order. Keep the actual
	 * requests, never revive an absent owner, and leave the queue alone if any owner is new.
	 * Further requests discovered while draining append as usual.
	 */
	public function restoreOwnerOrder(previous:compiler.types.TypedDeclarations):Void {
		var made = discovered;
		if (made == null || made.owners.length < 2)
			return;
		var owners = made.owners;
		var pending = [for (owner in owners) owner.name => owner];
		var ordered:Array<GenericOwnerRepresentation> = [];
		for (entry in previous.classes)
			if (entry.specializationOrigin != null) {
				var owner = pending.get(entry.name);
				if (owner != null)
					ordered.push(owner);
			}
		if (ordered.length == owners.length)
			for (i in 0...ordered.length)
				owners[i] = ordered[i];
	}

	public function ownerCount():Int {
		var made = discovered;
		return made == null ? 0 : made.owners.length;
	}

	public function owner(index:Int):GenericOwnerRepresentation
		return discoveries().owners[index];

	/** Adds an enum specialization to be declared, unless it was discovered before. */
	public function discoverEnum(name:String, type:CompilerType):Void {
		var made = discoveries();
		if (made.enumNames.exists(name))
			return;
		made.enumNames.set(name, true);
		made.enumKeys.push(name);
		made.enums.push(type);
	}

	public function enumCount():Int {
		var made = discovered;
		return made == null ? 0 : made.enums.length;
	}

	public function enumType(index:Int):CompilerType
		return discoveries().enums[index];

	/** Holds `uses` until this shared unit's output is merged into the program's (`takePendingStructures`). */
	public function deferStructures(uses:ProgramTypeUses):Void {
		var pending = pendingStructures;
		if (pending == null)
			pendingStructures = pending = [];
		pending.push(uses);
	}

	/** The anonymous types merged shared units met, for the program to register; the list starts over. */
	public function takePendingStructures():Array<ProgramTypeUses> {
		var pending = pendingStructures;
		if (pending == null)
			return [];
		var types = pending.copy();
		pending.truncate(0);
		return types;
	}

	/** Attributes an anonymous type to `unit`; null for the user of this shared unit. */
	public function recordAnonymousUse(unit:Null<String>, name:String, fields:Array<AnonymousField>):Void {
		if (unit == null) {
			var userUses = userAnonymousUses;
			if (userUses == null)
				userAnonymousUses = userUses = [];
			userUses.set(name, fields);
		} else
			records.recordAnonymousUse(unit, name, fields);
	}

	/** Records that the unit used the shared unit `name` here. */
	public function recordUse(name:String, anonymousOwner:Null<String>):Void {
		var made = uses;
		if (made == null)
			uses = made = [];
		var pending = pendingStructures;
		made.push({
			name: name,
			requests: requests.count(),
			conversion: closureConversion.mark(),
			owners: ownerCount(),
			enums: enumCount(),
			structures: pending == null ? 0 : pending.length,
			anonymousOwner: anonymousOwner
		});
	}

	/**
	 * Makes again, where `session` types now, what this output's body made: a generic body typed once (`GenericBody`), for a
	 * function made from it, whose names `copy` gives (`BodyRename`). The helper requests, closures, generic owners, enums,
	 * structures and shared unit uses are made in the order the body's typing made them, then its records, counters and the
	 * uses and names it left for the elaboration pass. This output is left as it is, for the next function made from it.
	 */
	public function replayInto(session:TypingSession, copy:compiler.types.TypedTypeMap):Void {
		var requestsFrom = 0,
			conversionFrom = ClosureConversion.START,
			ownersFrom = 0,
			enumsFrom = 0,
			structuresFrom = 0,
			unitUses = uses;
		if (unitUses != null)
			for (use in unitUses) {
				replayRange(session, copy, requestsFrom, use.requests, conversionFrom, use.conversion, ownersFrom,
					use.owners, enumsFrom, use.enums, structuresFrom, use.structures);
				requestsFrom = use.requests;
				conversionFrom = use.conversion;
				ownersFrom = use.owners;
				enumsFrom = use.enums;
				structuresFrom = use.structures;
				session.useSharedUnit(use.name);
			}
		var pending = pendingStructures;
		replayRange(session, copy, requestsFrom, requests.count(), conversionFrom, closureConversion.mark(),
			ownersFrom, ownerCount(), enumsFrom, enumCount(), structuresFrom, pending == null ? 0 : pending.length);
		var target = session.output;
		records.replayInto(target.records, copy.name);
		records.forEachRecordedAnonymousUse(session.recordAnonymousUse);
		var userUses = userAnonymousUses;
		if (userUses != null)
			for (name => fields in userUses)
				session.recordAnonymousUse(name, fields);
		counters.replayInto(session.counters, copy);
		var deferred = parameterUses;
		if (deferred != null)
			for (use in deferred)
				target.deferParameterUse(use.type, use.isEnum);
		var names = parameterNames;
		if (names != null)
			for (provisional => deferredName in names)
				target.deferParameterName(provisional, deferredName.type, deferredName.name);
	}

	function replayRange(session:TypingSession, copy:compiler.types.TypedTypeMap, requestsFrom:Int, requestsTo:Int,
			conversionFrom:ClosureConversionMark, conversionTo:ClosureConversionMark, ownersFrom:Int, ownersTo:Int,
			enumsFrom:Int, enumsTo:Int, structuresFrom:Int, structuresTo:Int):Void {
		for (index in requestsFrom...requestsTo)
			session.requestHelper(HelperRequests.withOrigin(requests.entry(index), copy.name));
		closureConversion.copyTo(session.closureConversion, conversionFrom, conversionTo, copy);
		var target = session.output, made = discovered;
		if (made != null) {
			for (index in ownersFrom...ownersTo)
				target.requestOwner(made.owners[index]);
			for (index in enumsFrom...enumsTo)
				target.discoverEnum(made.enumKeys[index], made.enums[index]);
		}
		var pending = pendingStructures;
		if (pending != null)
			for (index in structuresFrom...structuresTo)
				if (target.shared)
					target.deferStructures(pending[index]);
				else
					pending[index].registerStructures(session);
	}

	/**
	 * Adds this output to `program`, with the outputs of the shared units it used first (among those not merged yet, in
	 * `merged`) at the points it used them. `user` is the unit this shared unit's own user-attributed anonymous types go to.
	 */
	public function mergeInto(program:TypingOutput, sharedOutputs:Map<String, TypingOutput>, merged:Map<String, Bool>,
			user:Null<String>):Void {
		var requestsFrom = 0,
			conversionFrom = ClosureConversion.START,
			ownersFrom = 0,
			enumsFrom = 0,
			unitUses = uses;
		if (unitUses != null)
			for (use in unitUses) {
				appendRange(program, requestsFrom, use.requests, conversionFrom, use.conversion, ownersFrom, use.owners,
					enumsFrom, use.enums);
				requestsFrom = use.requests;
				conversionFrom = use.conversion;
				ownersFrom = use.owners;
				enumsFrom = use.enums;
				// A shared unit this session did not type (one a kept unit used, `TypingSession.keepOwnerSpecialization`) is merged
				// where its first user typed now uses it, if one does.
				var output = merged.exists(use.name) ? null : sharedOutputs.get(use.name);
				if (output == null)
					continue;
				merged.set(use.name, true);
				output.mergeInto(program, sharedOutputs, merged,
					use.anonymousOwner == null ? user : use.anonymousOwner);
			}
		appendRange(program, requestsFrom, requests.count(), conversionFrom, closureConversion.mark(), ownersFrom,
			ownerCount(), enumsFrom, enumCount());
		records.mergeInto(program.records);
		counters.mergeInto(program.counters);
		var pending = pendingStructures;
		if (pending != null)
			for (uses in pending)
				program.deferStructures(uses);
		var userUses = userAnonymousUses;
		if (user != null && userUses != null)
			for (name => fields in userUses)
				program.records.recordAnonymousUse(user, name, fields);
		closed = true;
	}

	function appendRange(program:TypingOutput, requestsFrom:Int, requestsTo:Int, conversionFrom:ClosureConversionMark,
			conversionTo:ClosureConversionMark, ownersFrom:Int, ownersTo:Int, enumsFrom:Int, enumsTo:Int):Void {
		requests.appendTo(program.requests, requestsFrom, requestsTo);
		closureConversion.appendTo(program.closureConversion, conversionFrom, conversionTo);
		var made = discovered;
		if (made == null)
			return;
		for (index in ownersFrom...ownersTo)
			program.requestOwner(made.owners[index]);
		for (index in enumsFrom...enumsTo)
			program.discoverEnum(made.enumKeys[index], made.enums[index]);
	}
}

/** The generic owners and enum specializations a unit's code needs, each once by name, in the order they were found. */
@:lifetime(typed)
@:nullSafety(Strict)
private class UnitDiscoveries {
	public final owners:Array<GenericOwnerRepresentation> = [];
	public final ownerNames:Map<String, Bool> = [];
	public final enums:Array<CompilerType> = [];
	public final enumKeys:Array<String> = [];
	public final enumNames:Map<String, Bool> = [];

	public function new() {}
}
