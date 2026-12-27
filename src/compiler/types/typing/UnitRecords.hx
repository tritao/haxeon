package compiler.types.typing;

import compiler.core.Maps;
import compiler.types.Type.AnonymousField;
import compiler.types.TypedAst.LintFact;

/** How many of each lint fact a `UnitRecords` holds: see `UnitRecords.lintFactCounts`. */
typedef LintFactCounts = {
	final unboundLocals:Int;
	final nonExceptionThrows:Int;
	final lambdaTrailingValues:Int;
	final integerTextUses:Int;
	final typedefMutations:Int;
	final discardedResults:Int;
	final unclosedDisposables:Int;
	final mutexDeferReleases:Int;
}

/** The lint facts a `UnitRecords` holds, made with the first one: most units record none. */
@:lifetime(typed)
class UnitLintFacts {
	/**
	 * The locals whose type nothing fixed, in the order their bodies settled. A body whose typing fails takes back what it added
	 * (`TypingSession.recover`), so only bodies that typed are here.
	 */
	public final unboundLocals:Array<compiler.types.TypedAst.UnboundLocal> = [];

	/** The `throw`s of a value not statically a haxe.Exception, in typing order; kept, like `unboundLocals`, only for bodies that typed. */
	public final nonExceptionThrows:Array<compiler.types.TypedAst.NonExceptionThrow> = [];

	/** The lambdas whose block ends in an expression, in typing order; kept, like `unboundLocals`, only for bodies that typed. */
	public final lambdaTrailingValues:Array<compiler.types.TypedAst.LambdaTrailingValue> = [];

	/**
	 * The uses of String's integer API in the bodies checked alone, found when a session keeps each unit's facts
	 * (`TypingSession.recordsUnitLintFacts`): the program's functions' are found as they are published, with their bodies.
	 */
	public final integerTextUses:Array<compiler.types.TypedAst.IntegerTextUse> = [];

	/** In-place field mutations on anonymous structural types (`TAnonymous`), in typing order; kept only for bodies that typed. */
	public final typedefMutations:Array<compiler.types.TypedAst.TypedefMutation> = [];

	/** Discarded `std.Result` values in statement or contextual-void position; kept only for bodies that typed. */
	public final discardedResults:Array<compiler.types.TypedAst.DiscardedResult> = [];

	/** Unclosed freshly-owned `std.Disposable` locals; kept only for bodies that typed. */
	public final unclosedDisposables:Array<compiler.types.TypedAst.UnclosedDisposable> = [];

	/** Unreleased `std.thread.Mutex.acquire()` calls; kept only for bodies that typed. */
	public final mutexDeferReleases:Array<compiler.types.TypedAst.MutexDeferRelease> = [];

	public function new() {}

	public function isEmpty():Bool
		return unboundLocals.length == 0 && nonExceptionThrows.length == 0 && lambdaTrailingValues.length == 0
			&& integerTextUses.length == 0 && typedefMutations.length == 0 && discardedResults.length == 0
			&& unclosedDisposables.length == 0 && mutexDeferReleases.length == 0;

	/** These facts by the unit that recorded each, in recording order. */
	public function byUnit():Map<String, Array<LintFact>> {
		var result:Map<String, Array<LintFact>> = [];
		function add(unit:String, fact:LintFact):Void {
			var facts = result.get(unit);
			if (facts == null)
				result.set(unit, facts = []);
			facts.push(fact);
		}
		for (local in unboundLocals)
			add(local.unit, Unbound(local));
		for (thrown in nonExceptionThrows)
			add(thrown.unit, NonExceptionThrown(thrown));
		for (lambda in lambdaTrailingValues)
			add(lambda.unit, TrailingValue(lambda));
		for (use in integerTextUses)
			add(use.unit, IntegerText(use));
		for (mutation in typedefMutations)
			add(mutation.unit, TypedefMutated(mutation));
		for (result in discardedResults)
			add(result.unit, ResultDiscarded(result));
		for (disposable in unclosedDisposables)
			add(disposable.unit, DisposableUnclosed(disposable));
		for (release in mutexDeferReleases)
			add(release.unit, MutexWithoutDefer(release));
		return result;
	}
}

/** One unit's answers, by the name it asked about. */
class UnitAnswers {
	public final answers:Map<String, Bool> = [];

	public function new() {}
}

/** The anonymous types one unit registered, by name; a class for the same reason as `UnitAnswers`. */
class UnitAnonymousUses {
	public final types:Map<String, Array<AnonymousField>> = [];

	public function new() {}
}

/**
 * What each typed unit produced besides its code, for the program and the next incremental build: the anonymous types it
 * registered, the key path literals it uses, and the lint facts. A unit is a function body or a field initializer
 * (`Class.__init.x`). What a unit read is recorded apart (`DeclarationReads`).
 */
@:lifetime(typed)
class UnitRecords {
	/** No lint fact recorded. */
	static final NO_LINT_FACTS:LintFactCounts = {
		unboundLocals: 0,
		nonExceptionThrows: 0,
		lambdaTrailingValues: 0,
		integerTextUses: 0,
		typedefMutations: 0,
		discardedResults: 0,
		unclosedDisposables: 0,
		mutexDeferReleases: 0
	};

	/** The units whose bodies this session typed. */
	public final typedUnits:Map<String, Bool> = [];

	// The records below are made with their first entry: most units record none.

	/**
	 * The anonymous types registered while each unit was typed, and those its signature reaches. A nested body (a lambda) belongs to
	 * the unit it is written in. The unit's module keeps them for the builds that do not type it again
	 * (`compiler.compilation.ModuleStructures`), so a type only unchanged code uses stays.
	 */
	var anonymousUnits:Null<Map<String, UnitAnonymousUses>> = null;

	/** The structure shapes each body opens (ADR 0040): converted from Dynamic or another type. */
	var openedStructures:Null<Map<String, UnitAnswers>> = null;

	/** The enum specializations each body's typing made (`EnumRuntimeType.SEPARATOR`). */
	var enumSpecializations:Null<Map<String, UnitAnswers>> = null;

	var lint:Null<UnitLintFacts> = null;

	public function new() {}

	/** Whether no records or lint facts were added to this unit. */
	public function isEmpty():Bool {
		var units = anonymousUnits, lintFacts = lint;
		return Maps.isEmpty(typedUnits)
			&& (units == null || Maps.isEmpty(units))
			&& (lintFacts == null || lintFacts.isEmpty());
	}

	/** The lint facts recorded, to add to or read. */
	public function lintFacts():UnitLintFacts {
		var made = lint;
		if (made == null)
			lint = made = new UnitLintFacts();
		return made;
	}

	/** Each record by unit, its answers as a map: the shapes the build publishes. */
	public function openedStructuresByUnit():Map<String, Map<String, Bool>>
		return answersByUnit(openedStructures);

	public function enumSpecializationsByUnit():Map<String, Map<String, Bool>>
		return answersByUnit(enumSpecializations);

	/** All structure shapes opened by any unit recorded here. */
	public function allOpenedStructures():Map<String, Bool> {
		var result:Map<String, Bool> = [], records = openedStructures;
		if (records != null)
			for (record in records)
				for (shape in record.answers.keys())
					result.set(shape, true);
		return result;
	}

	/** The anonymous types each unit registered, by unit, each unit's ordered by name. */
	public function orderedAnonymousUnits():Map<String, Array<compiler.types.TypedAst.TypedAnonymous>> {
		var result:Map<String, Array<compiler.types.TypedAst.TypedAnonymous>> = [], units = anonymousUnits;
		if (units == null)
			return result;
		for (unit => uses in units) {
			var types = uses.types, names = [for (name in types.keys()) name];
			names.sort(Reflect.compare);
			var ordered:Array<compiler.types.TypedAst.TypedAnonymous> = [];
			for (name in names) {
				var fields = types.get(name);
				if (fields != null) {
					var nonNullFields:Array<AnonymousField> = fields;
					ordered.push({name: name, fields: nonNullFields});
				}
			}
			result.set(unit, ordered);
		}
		return result;
	}

	/** Calls `each` with every anonymous type a unit registered, once per unit that did. */
	public function forEachAnonymousType(each:(name:String, fields:Array<AnonymousField>) -> Void):Void {
		var units = anonymousUnits;
		if (units != null)
			for (uses in units)
				for (name => fields in uses.types)
					each(name, fields);
	}

	static function answersByUnit(records:Null<Map<String, UnitAnswers>>):Map<String, Map<String, Bool>>
		return records == null ? [] : [for (unit => record in records) unit => record.answers];

	/** How many lint facts (`UnitLintFacts`) are recorded, for `truncateLintFacts`. */
	public function lintFactCounts():LintFactCounts {
		var facts = lint;
		return facts == null ? NO_LINT_FACTS : {
			unboundLocals: facts.unboundLocals.length,
			nonExceptionThrows: facts.nonExceptionThrows.length,
			lambdaTrailingValues: facts.lambdaTrailingValues.length,
			integerTextUses: facts.integerTextUses.length,
			typedefMutations: facts.typedefMutations.length,
			discardedResults: facts.discardedResults.length,
			unclosedDisposables: facts.unclosedDisposables.length,
			mutexDeferReleases: facts.mutexDeferReleases.length
		};
	}

	/** Drops the lint facts recorded after `counts`. */
	public function truncateLintFacts(counts:LintFactCounts):Void {
		var facts = lint;
		if (facts == null)
			return;
		var unboundLocals = facts.unboundLocals,
			nonExceptionThrows = facts.nonExceptionThrows,
			lambdaTrailingValues = facts.lambdaTrailingValues,
			integerTextUses = facts.integerTextUses,
			typedefMutations = facts.typedefMutations,
			discardedResults = facts.discardedResults,
			unclosedDisposables = facts.unclosedDisposables,
			mutexDeferReleases = facts.mutexDeferReleases;
		if (unboundLocals.length > counts.unboundLocals)
			unboundLocals.splice(counts.unboundLocals, unboundLocals.length - counts.unboundLocals);
		if (nonExceptionThrows.length > counts.nonExceptionThrows)
			nonExceptionThrows.splice(counts.nonExceptionThrows, nonExceptionThrows.length - counts.nonExceptionThrows);
		if (lambdaTrailingValues.length > counts.lambdaTrailingValues)
			lambdaTrailingValues.splice(counts.lambdaTrailingValues,
				lambdaTrailingValues.length - counts.lambdaTrailingValues);
		if (integerTextUses.length > counts.integerTextUses)
			integerTextUses.splice(counts.integerTextUses, integerTextUses.length - counts.integerTextUses);
		if (typedefMutations.length > counts.typedefMutations)
			typedefMutations.splice(counts.typedefMutations, typedefMutations.length - counts.typedefMutations);
		if (discardedResults.length > counts.discardedResults)
			discardedResults.splice(counts.discardedResults, discardedResults.length - counts.discardedResults);
		if (unclosedDisposables.length > counts.unclosedDisposables)
			unclosedDisposables.splice(counts.unclosedDisposables,
				unclosedDisposables.length - counts.unclosedDisposables);
		if (mutexDeferReleases.length > counts.mutexDeferReleases)
			mutexDeferReleases.splice(counts.mutexDeferReleases,
				mutexDeferReleases.length - counts.mutexDeferReleases);
	}

	public function recordAnonymousUse(unit:String, name:String, fields:Array<AnonymousField>):Void {
		var units = anonymousUnits;
		if (units == null)
			anonymousUnits = units = [];
		var uses = units.get(unit);
		if (uses == null) {
			uses = new UnitAnonymousUses();
			units.set(unit, uses);
		}
		uses.types.set(name, fields);
	}

	public function recordOpenedStructure(unit:String, shape:String):Void {
		var records = openedStructures;
		if (records == null)
			openedStructures = records = [];
		mark(records, unit, shape);
	}

	public function recordEnumSpecialization(unit:String, name:String):Void {
		var records = enumSpecializations;
		if (records == null)
			enumSpecializations = records = [];
		mark(records, unit, name);
	}

	/** Adds these records to `target`. */
	public function mergeInto(target:UnitRecords):Void {
		var units = anonymousUnits;
		if (units != null)
			for (unit => uses in units)
				for (name => fields in uses.types)
					target.recordAnonymousUse(unit, name, fields);
		for (unit in typedUnits.keys())
			target.typedUnits.set(unit, true);
		mergeLintFactsInto(target);
		var opened = openedStructures;
		if (opened != null)
			for (unit => record in opened)
				for (shape in record.answers.keys())
					target.recordOpenedStructure(unit, shape);
		var made = enumSpecializations;
		if (made != null)
			for (unit => record in made)
				for (name in record.answers.keys())
					target.recordEnumSpecialization(unit, name);
	}

	/**
	 * Adds to `target` the opened structures and enum specializations of a body typed once (`GenericBody`), each unit's renamed by
	 * `rename` for the function made from it, and its lint facts. Its anonymous types are recorded where they are used again
	 * (`TypingOutput.replayInto`).
	 */
	public function replayInto(target:UnitRecords, rename:(String) -> String):Void {
		mergeRenamedLintFactsInto(target, rename);
		var opened = openedStructures;
		if (opened != null)
			for (unit => record in opened)
				for (shape in record.answers.keys())
					target.recordOpenedStructure(rename(unit), shape);
		var made = enumSpecializations;
		if (made != null)
			for (unit => record in made)
				for (name in record.answers.keys())
					target.recordEnumSpecialization(rename(unit), name);
	}

	/** The anonymous types recorded for any unit, by name (`replayInto`). */
	public function forEachRecordedAnonymousUse(each:(name:String, fields:Array<AnonymousField>) -> Void):Void {
		var units = anonymousUnits;
		if (units != null)
			for (uses in units)
				for (name => fields in uses.types)
					each(name, fields);
	}

	/** Adds these records' lint facts to `target`: of a body checked for its errors, whose other records the program drops. */
	public function mergeLintFactsInto(target:UnitRecords):Void {
		var facts = lint;
		if (facts != null)
			target.addLintFacts(facts);
	}

	/**
	 * Adds these records' lint facts to `target`, each as the unit `rename` gives for the one that recorded it: a function made
	 * from a generic body, or the body checked alone its lambdas are written in.
	 */
	public function mergeRenamedLintFactsInto(target:UnitRecords, rename:(String) -> String):Void {
		var facts = lint;
		if (facts == null || facts.isEmpty())
			return;
		var into = target.lintFacts();
		for (local in facts.unboundLocals)
			into.unboundLocals.push({
				name: local.name,
				span: local.span,
				what: local.what,
				unit: rename(local.unit)
			});
		for (thrown in facts.nonExceptionThrows)
			into.nonExceptionThrows.push({span: thrown.span, thrown: thrown.thrown, unit: rename(thrown.unit)});
		for (lambda in facts.lambdaTrailingValues)
			into.lambdaTrailingValues.push({
				span: lambda.span,
				arrowAgrees: lambda.arrowAgrees,
				unit: rename(lambda.unit)
			});
		for (use in facts.integerTextUses)
			into.integerTextUses.push({span: use.span, operation: use.operation, unit: rename(use.unit)});
		for (mutation in facts.typedefMutations)
			into.typedefMutations.push({
				span: mutation.span,
				typeName: mutation.typeName,
				field: mutation.field,
				unit: rename(mutation.unit)
			});
		for (result in facts.discardedResults)
			into.discardedResults.push({
				span: result.span,
				typeName: result.typeName,
				unit: rename(result.unit)
			});
		for (disposable in facts.unclosedDisposables)
			into.unclosedDisposables.push({
				span: disposable.span,
				name: disposable.name,
				typeName: disposable.typeName,
				unit: rename(disposable.unit)
			});
		for (release in facts.mutexDeferReleases)
			into.mutexDeferReleases.push({
				span: release.span,
				receiver: release.receiver,
				unit: rename(release.unit)
			});
	}

	/** Takes the lint facts recorded, leaving none: what a typing worker recorded outside its units, for the program's. */
	public function takeLintFacts():Null<UnitLintFacts> {
		var facts = lint;
		lint = null;
		return facts == null || facts.isEmpty() ? null : facts;
	}

	/** Adds `facts` to these records. */
	public function addLintFacts(facts:UnitLintFacts):Void {
		if (facts.isEmpty())
			return;
		var into = lintFacts();
		for (local in facts.unboundLocals)
			into.unboundLocals.push(local);
		for (thrown in facts.nonExceptionThrows)
			into.nonExceptionThrows.push(thrown);
		for (lambda in facts.lambdaTrailingValues)
			into.lambdaTrailingValues.push(lambda);
		for (use in facts.integerTextUses)
			into.integerTextUses.push(use);
		for (mutation in facts.typedefMutations)
			into.typedefMutations.push(mutation);
		for (result in facts.discardedResults)
			into.discardedResults.push(result);
		for (disposable in facts.unclosedDisposables)
			into.unclosedDisposables.push(disposable);
		for (release in facts.mutexDeferReleases)
			into.mutexDeferReleases.push(release);
	}

	static function mark(target:Map<String, UnitAnswers>, owner:String, name:String):Void {
		var record = target.get(owner);
		if (record == null) {
			record = new UnitAnswers();
			target.set(owner, record);
		}
		record.answers.set(name, true);
	}
}
