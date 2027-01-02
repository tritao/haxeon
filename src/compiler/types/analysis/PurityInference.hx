package compiler.types.analysis;

import compiler.core.Maps;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.semantic.DeclarationFacts;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.semantic.DeclarationTable;
import compiler.syntax.Ast;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstExprId;
import compiler.syntax.AstBody.AstExprKind;
import compiler.syntax.AstBody.AstStmtId;
import compiler.syntax.AstBody.AstStmtKind;

/**
 * What a function (or a constructor) was found to depend on, null for a direct effect, with the declaration facts its walk read
 * (`DeclarationFacts`): its own signature and body, and what it asked of the rest of the program (`PurityInference.record`).
 */
class PurityDependencyEntry extends compiler.query.RecordedQueryKind.RecordedResult {
	/**
	 * The names the fact depends on, each once, in the order the walk met them, or null. A list and not the walk's set: a session
	 * keeps one per node, and a map is several blocks.
	 */
	public final dependencies:Null<Array<String>>;

	public function new(revision:Int, reads:Array<Int>, dependencies:Null<Array<String>>,
			?pool:compiler.core.ColdIntPool) {
		super(revision, reads, pool);
		this.dependencies = dependencies;
	}

	/** The walk's set of names as an entry keeps it. */
	public static function listed(dependencies:Null<Map<String, Bool>>):Null<Array<String>> {
		if (dependencies == null)
			return null;
		return [for (name in dependencies.keys()) name];
	}

	/** Whether two entries depend on the same names, in whatever order. */
	public static function sameDependencies(left:Null<Array<String>>, right:Null<Array<String>>):Bool {
		if (left == null || right == null)
			return left == right;
		if (left.length != right.length)
			return false;
		var index = 0;
		while (index < left.length && left[index] == right[index])
			index++;
		if (index == left.length)
			return true;
		var names:Map<String, Bool> = [for (name in right) name => true];
		for (name in left)
			if (!names.exists(name))
				return false;
		return true;
	}
}

/**
 * A walk made on a worker thread (`PurityInference.draft`): what it found, and the facts it read, each once in the order read, for
 * `replay` to record on the thread that owns the database.
 */
class PurityDraft {
	public final aspects:Array<FactAspect> = [];
	public final names:Array<String> = [];
	public var found:Null<Map<String, Bool>> = null;

	public function new() {}

	public function add(aspect:FactAspect, name:String):Void {
		// A walk reads few facts, and recording takes each once: the database's order is that of the first reads.
		for (index in 0...names.length)
			if (names[index] == name && aspects[index] == aspect)
				return;
		aspects.push(aspect);
		names.push(name);
	}
}

/**
 * Infers which static and module functions are pure: their bodies read state, allocate fresh
 * values, and call only pure functions, so calls to them keep mutable flow facts.
 *
 * The analysis is syntactic and conservative. Instance methods qualify only when no subclass
 * overrides them, since a call may otherwise dispatch to another body. Property reads depend on
 * their getters. `toString` runs through string conversion, so a function containing `+` depends on
 * every `toString` being pure, and one that compares, calculates or reads an index on every abstract
 * operator of that kind being pure. Implicit conversions can run at almost any expression, so inference
 * is used only when all of them are pure.
 */
/** What purity inference asks about names, of the declarations it is over. */
interface PurityNames {
	/** Whether the function `name` is declared pure (`@:pure`). */
	function isAnnotatedPure(name:String):Bool;

	/** Whether `name` names a type. */
	function isTypeName(name:String):Bool;
}

/** Declaration-derived indexes shared by local purity walks, independent of function bodies. */
typedef PurityTables = {
	final overridden:Map<String, Bool>;
	final overrideFamilies:Map<String, Array<String>>;
	final getters:Map<String, Array<String>>;
	final setters:Map<String, Bool>;
	final constructors:Map<String, Bool>;
}

class PurityInference {
	public static inline final TO_STRING = "$to-string";
	public static inline final ARITHMETIC_OPERATORS = "$arithmetic";
	public static inline final COMPARISON_OPERATORS = "$comparison";
	public static inline final INDEX_OPERATORS = "$indexing";

	/** The conversions, which any expression may run: no answer holds unless all of them are pure. */
	public static inline final CONVERSIONS = "$conversions";

	/**
	 * The functions an expression may run without naming them, by the role each has (`roleOf`): a body with such an expression
	 * depends on the name of the set, which is pure when all its functions are.
	 */
	public static final SETS:std.collections.ReadonlyArray<{role:Int, name:String}> = [
		{role: STRING, name: TO_STRING},
		{role: ARITHMETIC, name: ARITHMETIC_OPERATORS},
		{role: COMPARISON, name: COMPARISON_OPERATORS},
		{role: INDEX, name: INDEX_OPERATORS},
		{role: CONVERSION, name: CONVERSIONS}
	];

	/**
	 * Whether set `name`'s answer is published, for the bodies typing judges itself (a loop's, a local function's): the operators',
	 * which typing asks about where one runs. It holds whatever the conversions are.
	 */
	public static function publishesSet(name:String):Bool
		return name == ARITHMETIC_OPERATORS || name == COMPARISON_OPERATORS || name == INDEX_OPERATORS;

	static inline final FRESH_CONSTRUCTOR = "$fresh-constructor:";

	final signatures:Map<String, AstFunction>;
	final names:PurityNames;
	final getters:Map<String, Array<String>>;
	final setters:Map<String, Bool>;
	final constructors:Map<String, Bool>;
	final classes:Map<String, AstClass>;
	final overridden:Map<String, Bool>;

	/** For an overridden method key, the concrete override bodies it also requires to be pure
	 * before a call through it can keep flow facts (see `dependenciesOf`).
	 */
	final overrideFamilies:Map<String, Array<String>>;

	/** The facts of the walk being recorded (`record`), which records its reads in a frame of their database; null otherwise. */
	var recordedFacts:Null<DeclarationFacts> = null;

	/** The draft a worker's walk notes its reads in (`draft`); null otherwise. */
	var drafted:Null<PurityDraft> = null;

	/** Records that the walk read fact `aspect` of `name`, when one is being recorded or drafted. */
	function note(aspect:FactAspect, name:String):Void {
		var table = recordedFacts;
		if (table != null) {
			table.database.record(table, table.id(aspect, name));
			return;
		}
		var draft = drafted;
		if (draft != null)
			draft.add(aspect, name);
	}

	/** Records the facts `isAnnotatedPure` reads of `key`: its signature (its metadata), and its class's shape (the class's). */
	function noteAnnotation(key:String):Void {
		if (recordedFacts == null && drafted == null)
			return;
		note(FactAspect.Signature, key);
		var owner = compiler.core.QualifiedName.parent(key);
		if (owner != null)
			note(FactAspect.Shape, owner);
	}

	/** Like `noteAnnotation` when `owner` (from `QualifiedName.parent(key)`) is already known. */
	function noteAnnotationWithOwner(key:String, owner:Null<String>):Void {
		if (recordedFacts == null && drafted == null)
			return;
		note(FactAspect.Signature, key);
		if (owner != null)
			note(FactAspect.Shape, owner);
	}

	/**
	 * What `compute` finds for a function or a constructor fact, with what it read recorded in `table`'s database, from the facts of
	 * `own` (pairs of an aspect and a name) on.
	 */
	public function record(table:DeclarationFacts, own:Array<Dynamic>,
			compute:() -> Null<Map<String, Bool>>):PurityDependencyEntry {
		var outer = recordedFacts;
		recordedFacts = table;
		table.database.beginRecording();
		var found = try {
			var index = 0;
			while (index < own.length) {
				note(cast own[index], cast own[index + 1]);
				index += 2;
			}
			compute();
		} catch (error:Exception) {
			table.database.endRecording();
			recordedFacts = outer;
			throw error;
		}
		var list = table.database.endRecording();
		recordedFacts = outer;
		return new PurityDependencyEntry(table.revision, list, PurityDependencyEntry.listed(found));
	}

	/**
	 * An inference over the same declarations and tables for one worker thread to `draft` with: an inference notes one walk's
	 * reads at a time, so threads cannot share one. Only for an inference made of the declarations themselves (`create`).
	 */
	public function forWorker():PurityInference
		return new PurityInference(signatures, classes, [], names, indexes());

	/**
	 * What `compute` finds, with the facts it reads noted and not recorded. It touches no database, so walks can be drafted on
	 * several threads, each with its own inference (`forWorker`).
	 */
	public function draft(compute:() -> Null<Map<String, Bool>>):PurityDraft {
		var result = new PurityDraft();
		drafted = result;
		result.found = compute();
		drafted = null;
		return result;
	}

	/**
	 * The `compute` of `record` for a walk already made: records the facts `draft` noted, in the order the walk read them, so that
	 * they get the ids and the record the walk itself would have given them.
	 */
	public function replay(draft:PurityDraft):Null<Map<String, Bool>> {
		for (index in 0...draft.names.length)
			note(draft.aspects[index], draft.names[index]);
		return draft.found;
	}

	/**
	 * An inference over these declarations. Its tables (what is overridden, the accessors, the enum constructors) are those of
	 * `tables` when given, an inference over the same declarations' shapes, and are made from the declarations otherwise.
	 */
	function new(signatures:Map<String, AstFunction>, classes:Map<String, AstClass>, enums:Map<String, AstEnum>,
			names:PurityNames, ?tables:PurityTables) {
		this.signatures = signatures;
		this.names = names;
		this.classes = classes;
		overridden = tables != null ? tables.overridden : OverrideAnalysis.overriddenMethods(classes);
		overrideFamilies = tables != null ? tables.overrideFamilies : OverrideAnalysis.overrideFamilies(classes,
			overridden);
		getters = tables != null ? tables.getters : [];
		setters = tables != null ? tables.setters : [];
		constructors = tables != null ? tables.constructors : [];
		if (tables != null)
			return;
		for (className => classDecl in classes)
			for (field in classDecl.fields)
				if (field.readAccess == GetAccess || field.readAccess == DynamicAccess) {
					var accessors = getters.get(field.name);
					if (accessors == null) {
						accessors = [];
						getters.set(field.name, accessors);
					}
					// A dynamic accessor can be replaced at run time, so it never counts as pure.
					accessors.push(field.readAccess == GetAccess
						? className + ".get_" + field.name : "$dynamic-accessor");
				}
		for (enumDecl in enums)
			for (enumCase in enumDecl.cases)
				constructors.set(enumCase.name, true);
		for (classDecl in classes)
			for (field in classDecl.fields)
				if (field.writeAccess == SetAccess || field.writeAccess == DynamicAccess)
					setters.set(field.name, true);
		// Abstracts and interfaces declare setters as methods only; a name match over-approximates safely.
		for (name in signatures.keys()) {
			var bytes = name.utf8Bytes(), start = bytes.lastIndexOf(".") + 1;
			if (bytes.startsAt(start, "set_"))
				setters.set(bytes.drop(start + 4), true);
		}
	}

	/**
	 * `--check-reuse`: the first of the tables in which `kept`, taken for declarations, differs from `fresh`, made from them; null
	 * when none does. Lists are compared as sets, as the inference reads them.
	 */
	public static function differentTable(kept:PurityInference, fresh:PurityInference):Null<String>
		return differentIndexes(kept.indexes(), fresh.indexes());

	public static function differentIndexes(kept:Null<PurityTables>, fresh:Null<PurityTables>):Null<String> {
		if (kept == null || fresh == null)
			return kept == fresh ? null : "missing tables";
		if (!sameKeys(kept.overridden, fresh.overridden))
			return "overridden methods";
		if (!sameLists(kept.overrideFamilies, fresh.overrideFamilies))
			return "override families";
		if (!sameLists(kept.getters, fresh.getters))
			return "getters";
		if (!sameKeys(kept.setters, fresh.setters))
			return "setters";
		if (!sameKeys(kept.constructors, fresh.constructors))
			return "enum constructors";
		return null;
	}

	static function sameKeys<T>(left:Map<String, T>, right:Map<String, T>):Bool {
		var count = 0;
		for (key in left.keys()) {
			if (!right.exists(key))
				return false;
			count++;
		}
		for (_ in right.keys())
			count--;
		return count == 0;
	}

	static function sameLists(left:Map<String, Array<String>>, right:Map<String, Array<String>>):Bool {
		if (!sameKeys(left, right))
			return false;
		for (key => list in left) {
			var rightList = right.get(key);
			if (rightList == null)
				return false;
			var sorted = list.copy(), other = rightList.copy();
			std.Comparison.sort(sorted);
			std.Comparison.sort(other);
			if (sorted.join("\n") != other.join("\n"))
				return false;
		}
		return true;
	}

	/** For calls through a local function whose body is known: the functions that body calls, or null when it has a direct effect. */
	public static function localBodyDependencies(inference:PurityInference, arguments:Array<AstArgument>,
			body:Array<AstStatement>, functionName:String,
			?outerLocals:Array<String>, ?privateMaps:Array<String>):Null<Array<String>> {
		return PurityWalker.walk(inference, functionName, walker -> {
			walker.declare("this");
			if (outerLocals != null)
				for (name in outerLocals)
					walker.declareOuter(name, false, false);
			if (privateMaps != null)
				for (name in privateMaps)
					if (!hasArgument(arguments, name))
						walker.privateMaps.set(SymbolTable.intern(name), true);
			for (argument in arguments) {
				if (argument.defaultValue != null && !walker.value(argument.defaultValue))
					return null;
				walker.declare(argument.name, PurityWalker.isNumericType(argument.type),
					inference.classNameOfType(argument.type),
					PurityWalker.isIterableType(argument.type), PurityWalker.isArrayType(argument.type),
					(switch (argument.type) {
						case StringType: true;
						default: false;
					}),
						PurityWalker.isStringArrayType(argument.type), PurityWalker.isMapType(argument.type));
			}
			if (!walker.statements(body))
				return null;
			return walker.dependencyNames();
		});
	}

	/**
		Like `localBodyDependencies`, for a loop body whose facts must survive its own iterations: element and plain
		field stores are allowed and reported instead of making the body impure. Null when the body has any other
		direct effect, or stores to a field some type gives a setter (a setter call can do anything).
	 */
	public static function localBodyStoresColumnar(inference:PurityInference, body:AstBody, start:Int, count:Int,
			extraExprId:AstExprId, functionName:String, outerLocals:Array<String>, ?privateMaps:Array<String>,
			?outerArrays:Array<String>, ?outerMaps:Array<String>):Null<{
				dependencies:Array<String>,
				fields:Array<String>,
				indexed:Bool
			}> {
		return PurityWalker.walk(inference, functionName, walker -> {
			var stores = walker.recordStores();
			walker.declare("this");
			for (name in outerLocals)
				walker.declareOuter(name, outerArrays != null && outerArrays.indexOf(name) >= 0,
					outerMaps != null && outerMaps.indexOf(name) >= 0);
			if (privateMaps != null)
				for (name in privateMaps)
					walker.privateMaps.set(SymbolTable.intern(name), true);
			if (!walker.columnarStatements(body, start, count))
				return null;
			if (extraExprId != AstExprId.NONE && !walker.columnarExpressionPublic(body, extraExprId))
				return null;
			return {
				dependencies: walker.dependencyNames(),
				fields: stores.names(),
				indexed: stores.indexed
			};
		});
	}

	public static function localBodyStores(inference:PurityInference, body:Array<AstStatement>, functionName:String,
			outerLocals:Array<String>,
			?privateMaps:Array<String>, ?outerArrays:Array<String>, ?outerMaps:Array<String>):Null<{
				dependencies:Array<String>,
				fields:Array<String>,
				indexed:Bool
			}> {
		return PurityWalker.walk(inference, functionName, walker -> {
			var stores = walker.recordStores();
			walker.declare("this");
			for (name in outerLocals)
				walker.declareOuter(name, outerArrays != null && outerArrays.indexOf(name) >= 0,
					outerMaps != null && outerMaps.indexOf(name) >= 0);
			if (privateMaps != null)
				for (name in privateMaps)
					walker.privateMaps.set(SymbolTable.intern(name), true);
			if (!walker.statements(body))
				return null;
			return {
				dependencies: walker.dependencyNames(),
				fields: stores.names(),
				indexed: stores.indexed
			};
		});
	}

	/**
		For the setter `fn` of instance property `property` of `owner`: the fields its body stores to, when that is all it does
		to state anyone else can see; null when it may have any other effect. A bare name it stores to must be a field of
		`owner` with no setter of its own, but for `property`, whose setter this is and whose store is a plain one.
	 */
	public static function setterStores(inference:PurityInference, fn:AstFunction, owner:String,
			property:String):Null<{
				dependencies:Array<String>,
				fields:Array<String>
			}> {
		return PurityWalker.walk(inference, owner + "." + fn.name, walker -> {
			var stores = walker.recordStores();
			walker.setterOf = {owner: owner, property: property};
			walker.declare("this");
			for (argument in fn.arguments) {
				if (argument.defaultValue != null && !walker.value(argument.defaultValue))
					return null;
				walker.declare(argument.name, PurityWalker.isNumericType(argument.type));
			}
			if (!walker.body(fn.body) || stores.indexed)
				return null;
			return {
				dependencies: walker.dependencyNames(),
				fields: stores.names()
			};
		});
	}

	/** Whether `owner` declares an instance field `name` that a store in its setter of `property` writes directly. */
	public function plainStoreInSetter(owner:String, property:String, name:String):Bool {
		note(FactAspect.Members, owner);
		var declaration = classOf(owner);
		if (declaration == null)
			return false;
		for (field in declaration.fields)
			if (!field.isStatic && field.name == name)
				return name == property || (field.writeAccess != SetAccess && field.writeAccess != DynamicAccess);
		return false;
	}

	/** Whether assigning a field of this name may run a setter on some type: a `set_` method or a `set`/`dynamic` field. */
	public function mayHaveSetter(field:String):Bool {
		note(FactAspect.Kind, DeclarationFacts.KIND_ACCESSORS);
		note(FactAspect.Kind, DeclarationFacts.KIND_INTERFACES);
		return setters.exists(field);
	}

	static function hasArgument(arguments:Array<AstArgument>, name:String):Bool {
		for (argument in arguments)
			if (argument.name == name)
				return true;
		return false;
	}

	/** An inference over these declarations. */
	public static function create(signatures:Map<String, AstFunction>, classes:Map<String, AstClass>,
			enums:Map<String, AstEnum>,
			names:PurityNames):PurityInference
		return new PurityInference(signatures, classes, enums, names);

	/** What inference takes a function for (`roleOf`): a candidate, published when pure. */
	public static inline final CANDIDATE = 1;

	public function indexes():PurityTables
		return {
			overridden: overridden,
			overrideFamilies: overrideFamilies,
			getters: getters,
			setters: setters,
			constructors: constructors
		};

	var localClasses:Null<DeclarationTable<AstClass>>;
	var localSignatures:Null<DeclarationTable<AstFunction>>;

	inline function classOf(name:String):Null<AstClass>
		return localClasses == null ? classes.get(name) : localClasses.entry(name);

	inline function signatureOf(name:String):Null<AstFunction>
		return localSignatures == null ? signatures.get(name) : localSignatures.entry(name);

	/** With complete indexes, a local walk needs only the declarations it actually looks up. */
	public static function createLocal(signatures:DeclarationTable<AstFunction>, classes:DeclarationTable<AstClass>,
			names:PurityNames, tables:PurityTables):PurityInference {
		var result = new PurityInference(signatures.baseEntries(), classes.loadedEntries(), [], names, tables);
		result.localClasses = classes;
		result.localSignatures = signatures;
		return result;
	}

	/** An abstract's conversion, or an operator that no single kind of expression runs (`CONVERSIONS`). */
	public static inline final CONVERSION = 2;

	/** A class's `toString`, which `+` on a value of the class runs (`TO_STRING`). */
	public static inline final STRING = 4;

	/** An abstract's operator, by the kind of expression that runs it. 8 and 16 are `ProgramPurity`'s. */
	public static inline final ARITHMETIC = 32;

	public static inline final COMPARISON = 64;
	public static inline final INDEX = 128;

	/**
	 * What inference makes of function `name` (`fn`): whether it is a candidate (`CANDIDATE`) and which of `SETS` it is in, each walked for what it depends on; 0 for none of them, or an extern or a function pure by annotation.
	 */
	public function roleOf(name:String, fn:AstFunction, abstracts:Map<String, AstAbstract>):Int {
		if (fn.isExtern == true || names.isAnnotatedPure(name))
			return 0;
		return roleOfWithOwner(name, fn, abstracts, compiler.core.QualifiedName.parent(name), true);
	}

	/** Like `roleOf` when the caller already computed `owner` (from `QualifiedName.parent(name)`). */
	public function roleOfWithOwner(name:String, fn:AstFunction, abstracts:Map<String, AstAbstract>,
			owner:Null<String>, annotatedChecked:Bool = false):Int {
		if (fn.isExtern == true || (!annotatedChecked && names.isAnnotatedPure(name)))
			return 0;
		var role = isCandidateWithOwner(name, owner) ? CANDIDATE : 0;
		role |= operatorRole(fn, owner, abstracts);
		if (!fn.isStatic && fn.name == "toString" && owner != null && classOf(owner) != null)
			role |= STRING;
		return role;
	}

	/**
	 * Whether value-class method `name` (`fn`) writes nothing of its receiver (`ReceiverMutationInference`). A module function,
	 * whose declaration holds its whole name, has none, though the key of one beside its module's own type reads as a method's.
	 */
	public static function readOnlyReceiver(name:String, fn:AstFunction, classes:Map<String, AstClass>,
			abstracts:Map<String, AstAbstract>, aliases:Map<String, AstTypeAlias>):Bool {
		var owner = compiler.core.QualifiedName.parent(name),
			declaration = owner == null ? null : classes.get(owner);
		return declaration != null && !fn.isStatic && fn.name != name && isValueClass(declaration)
			&& ReceiverMutationInference.isReadOnly(declaration, fn,
			type -> isScalarValue(type, abstracts, aliases, 0));
	}

	/**
	 * What construction of class `name` (`declaration`, constructed by `fn`, null for none) depends on, null when it has an effect;
	 * `@:pure` on the constructor says making one has no effect anyone can see (haxe.Exception's, which reads the call stack).
	 */
	public function constructionDependencies(name:String, declaration:AstClass,
			fn:Null<AstFunction>):Null<Map<String, Bool>> {
		if (fn != null && PurityAnnotations.hasPureMetadata(fn.metadata)) {
			var none:Map<String, Bool> = [];
			return none;
		}
		return constructorDependencies(fn, name, declaration);
	}

	/**
	 * Returns inferred-pure static and module function keys, inferred anew: what `compiler.semantic.ProgramPurity` keeps up to date
	 * across builds, and what it is checked against. With `found`, what each function was found to depend on (null for a direct
	 * effect) is put there, by its key.
	 */
	public static function infer(signatures:Map<String, AstFunction>, classes:Map<String, AstClass>,
			abstracts:Map<String, AstAbstract>, aliases:Map<String, AstTypeAlias>,
			enums:Map<String, AstEnum>, names:PurityNames,
			?found:Map<String, Null<Map<String, Bool>>>):Map<String, Bool> {
		var inference = new PurityInference(signatures, classes, enums, names),
			dependencies = new SymbolMap<Map<String, Bool>>(),
			receiverFacts:Map<String, Bool> = [],
			sets = [for (_ in SETS) new Map<String, Bool>()];
		// Receiver writes are a separate property from global purity and its restrictions on conversions.
		for (name => fn in signatures)
			if (readOnlyReceiver(name, fn, classes, abstracts, aliases))
				receiverFacts.set(ReceiverMutationInference.PREFIX + name, true);
		// A constructor writes its fresh receiver, but that is not an observable effect if it cannot
		// escape and all initialization and called functions are pure. Keep these facts inside the
		// same dependency fixpoint as ordinary functions; only synthetic construction facts are published.
		for (name => declaration in classes) {
			var key = inference.freshConstructorKey(name), fn = signatures.get(name + ".new");
			if (key == null || (fn != null && fn.isExtern == true)) continue;
			var needs = inference.constructionDependencies(name, declaration, fn);
			if (found != null) found.set(key, needs);
			if (needs != null) dependencies.set(SymbolTable.intern(key), needs);
		}
		for (name => fn in signatures) {
			var role = inference.roleOf(name, fn, abstracts);
			if (role == 0)
				continue;
			var nameSym = SymbolTable.intern(name);
			for (index in 0...SETS.length)
				if (role & SETS[index].role != 0)
					sets[index].set(name, true);
			var needs = inference.dependenciesOf(fn, name);
			if (found != null)
				found.set(name, needs);
			if (needs != null)
				dependencies.set(nameSym, needs);
		}
		for (index in 0...SETS.length)
			dependencies.set(SymbolTable.intern(SETS[index].name), sets[index]);
		// Greatest fixpoint via reverse-dependency worklist: recursive functions without effects remain pure.
		var dependents = new SymbolMap<Array<SymbolId>>();
		var impureQueue:Array<SymbolId> = [];
		for (nameSym => needs in dependencies) {
			var impure = false;
			for (dependency in needs.keys()) {
				var depSym = SymbolTable.intern(dependency);
				if (!dependencies.exists(depSym) && !names.isAnnotatedPure(dependency)) {
					impure = true;
					break;
				}
				var list = dependents.get(depSym);
				if (list == null) {
					list = [];
					dependents.set(depSym, list);
				}
				list.push(nameSym);
			}
			if (impure)
				impureQueue.push(nameSym);
		}
		var head = 0;
		while (head < impureQueue.length) {
			var dropped = impureQueue[head++];
			if (!dependencies.remove(dropped))
				continue;
			var users = dependents.get(dropped);
			if (users != null)
				for (user in users)
					if (dependencies.exists(user))
						impureQueue.push(user);
		}
		for (set in SETS)
			if (publishesSet(set.name) && dependencies.exists(SymbolTable.intern(set.name)))
				receiverFacts.set(set.name, true);
		if (!dependencies.exists(SymbolTable.intern(CONVERSIONS)))
			return receiverFacts;
		var result = receiverFacts;
		for (nameSym in dependencies.keys()) {
			var name = nameSym.name();
			if (name.startsWith(FRESH_CONSTRUCTOR) || inference.isCandidate(name))
				result.set(name, true);
		}
		return result;
	}

	public static function isValueClass(declaration:AstClass):Bool {
		if (declaration.isStruct == true) return true;
		for (metadata in declaration.metadata) if (metadata.name == "value") return true;
		return false;
	}

	/**
	 * Whether `type` holds a value with no identity: Int, Float, Bool or String, through typedefs and abstracts over one
	 * (an enum abstract, a raw-value enum). A copy of it is never a way to write what it was copied from.
	 */
	public static function isScalarValue(type:Null<AstType>, abstracts:Map<String, AstAbstract>,
			aliases:Map<String, AstTypeAlias>, depth:Int):Bool {
		if (depth > 16)
			return false;
		return switch type {
			case IntType, FloatType, BoolType, StringType: true;
			case NamedType(name):
				var alias = aliases.get(name), abstractDecl = abstracts.get(name);
				alias != null ? isScalarValue(alias.type, abstracts, aliases, depth + 1)
					: abstractDecl != null && abstractDecl.typeParameters.length == 0
					&& isScalarValue(abstractDecl.underlying, abstracts, aliases, depth + 1);
			default: false;
		};
	}

	/** The sets `fn`, a method of `owner`, is in as an abstract's operator or conversion; 0 for none. */
	static function operatorRole(fn:AstFunction, owner:Null<String>, abstracts:Map<String, AstAbstract>):Int {
		if (owner == null || !abstracts.exists(owner) || fn.metadata == null)
			return 0;
		var role = 0;
		for (entry in fn.metadata)
			role |= switch entry.name {
				case "op": entry.arguments.length == 1 ? operatorKind(entry.arguments[0]) : CONVERSION;
				// One that stores is run by an assignment to an element, which is an effect already.
				case "arrayAccess": fn.arguments.length - (fn.isStatic ? 1 : 0) == 1 ? INDEX : 0;
				case "from" | "to" | "resolve": CONVERSION;
				default: 0;
			};
		return role;
	}

	static function operatorKind(form:AstExpression):Int
		return switch form {
			case Add(_, _, _), Sub(_, _, _), Mul(_, _, _), Div(_, _, _), Mod(_, _, _), BitAnd(_, _, _), BitXor(_, _, _),
				BitOr(_, _, _), ShiftLeft(_, _, _), ShiftRight(_, _, _), UnsignedShiftRight(_, _, _), Negate(_, _):
				ARITHMETIC;
			case Less(_, _, _), LessEqual(_, _, _), Greater(_, _, _), GreaterEqual(_, _, _), Equal(_, _, _),
				NotEqual(_, _, _): COMPARISON;
			default: CONVERSION;
		};

	/** Callee keys the body depends on, or null when the body has a direct effect.
	 *
	 * An overridden method also depends on every concrete override in its subclasses: a virtual
	 * call through it might run one of them instead, so its own answer is only trustworthy once
	 * theirs is too. Injecting those keys here lets the ordinary fixpoint in `infer` decide it,
	 * exactly as it already does for an ordinary callee.
	 */
	public function dependenciesOf(fn:AstFunction, name:String):Null<Map<String, Bool>>
		return dependenciesOfWithOwner(fn, name, compiler.core.QualifiedName.parent(name));

	/** Like `dependenciesOf` when the caller already computed `owner` (from `QualifiedName.parent(name)`). */
	public function dependenciesOfWithOwner(fn:AstFunction, name:String,
			owner:Null<String>):Null<Map<String, Bool>> {
		return PurityWalker.walkWithOwner(this, name, owner, walker -> {
			walker.declare("this");
			for (argument in fn.arguments) {
				if (argument.defaultValue != null && !walker.value(argument.defaultValue))
					return null;
				walker.declare(argument.name, PurityWalker.isNumericType(argument.type), classNameOfType(argument.type),
					PurityWalker.isIterableType(argument.type), PurityWalker.isArrayType(argument.type),
					(switch (argument.type) {
						case StringType: true;
						default: false;
					}),
						PurityWalker.isStringArrayType(argument.type), PurityWalker.isMapType(argument.type));
			}
			if (!walker.body(fn.body))
				return null;
			var result = walker.keptDependencies();
			// Which methods override this one: every class's base and the methods of this name.
			if (!fn.isStatic) {
				note(FactAspect.Kind, DeclarationFacts.KIND_CLASSES);
				note(FactAspect.Kind, DeclarationFacts.overridesOf(compiler.core.QualifiedName.last(name)));
			}
			var family = overrideFamilies.get(name);
			if (family != null)
				for (overrideKey in family)
					result.set(overrideKey, true);
			return result;
		});
	}

	/** Drops the tables the calling thread's walks reuse, for a host between builds. */
	public static function releaseThreadScratch():Void
		PurityWalkTables.release();

	/** Stable synthetic fact for construction, including unsupported types which cannot have a positive fact. */
	public static function constructorFact(name:String):String return FRESH_CONSTRUCTOR + name;

	/**
	 * Only analyze exact, non-generic declarations whose inherited initialization is analyzed too: a subclass's construction
	 * is fresh when its own constructor is and the base constructor its `super(...)` runs is (`freshBaseKey`).
	 */
	public function freshConstructorKey(name:String):Null<String> {
		// One walk up the base chain. It runs before declarations are validated, so a cyclic chain, which validation rejects,
		// ends the walk with no fact instead of recursing.
		var seen = new SymbolMap<Bool>(), current = name;
		while (true) {
			note(FactAspect.Shape, current);
			var currentSym = SymbolTable.intern(current);
			var declaration = classOf(current);
			if (declaration == null || declaration.isExtern == true || declaration.typeParameters.length != 0
				|| seen.exists(currentSym))
				return null;
			seen.set(currentSym, true);
			var base = declaration.base;
			if (base == null)
				return constructorFact(name);
			switch base {
				case NamedType(baseName) if (classOf(baseName) != null):
					current = baseName;
				default:
					return null;
			}
		}
	}

	/** The construction fact of `name`'s base class, which its constructor's `super(...)` call depends on, or null. */
	public function freshBaseKey(name:String):Null<String> {
		note(FactAspect.Shape, name);
		var declaration = classOf(name);
		if (declaration == null)
			return null;
		var base = switch declaration.base {
			case NamedType(baseName) if (classOf(baseName) != null): baseName;
			default: null;
		};
		return base == null ? null : freshConstructorKey(base);
	}

	/** A direct stored field of the fresh receiver; properties and static fields may have visible effects. */
	public function freshField(owner:String, name:String):Bool {
		note(FactAspect.Members, owner);
		var declaration = classOf(owner);
		if (declaration == null) return false;
		for (field in declaration.fields)
			if (!field.isStatic && field.name == name)
				return field.writeAccess != SetAccess && field.writeAccess != DynamicAccess;
		return false;
	}

	function constructorDependencies(fn:Null<AstFunction>, owner:String, declaration:AstClass):Null<Map<String, Bool>> {
		return PurityWalker.walk(this, owner + ".new", walker -> {
			walker.freshReceiver = owner;
			walker.declare("this");
			if (fn != null) for (argument in fn.arguments) {
				if (argument.defaultValue != null && !walker.value(argument.defaultValue)) return null;
				walker.declare(argument.name, PurityWalker.isNumericType(argument.type), classNameOfType(argument.type),
					PurityWalker.isIterableType(argument.type), PurityWalker.isArrayType(argument.type),
					(switch (argument.type) {
						case StringType: true;
						default: false;
					}),
						PurityWalker.isStringArrayType(argument.type), PurityWalker.isMapType(argument.type));
			}
			for (field in declaration.fields) {
				if (field.initializer != null)
					note(FactAspect.Initializer, owner + "." + field.name);
				// A non-inline static initializer can publish state on first class use; its scheduling is
				// outside this fresh receiver proof.
				if (field.isStatic && !field.isInline && field.initializer != null) return null;
				if (field.initializer != null && !walker.value(field.initializer)) return null;
			}
			return fn == null || walker.body(fn.body) ? walker.keptDependencies() : null;
		});
	}

	/** The known concrete class of a declared type, when it names a class this program declares -
	 * only then can a call through a value of that type be resolved to a specific method key.
	 */
	public function classNameOfType(type:Null<AstType>):Null<String> {
		var name = switch type {
			case NamedType(name), AppliedType(name, _): name;
			default: return null;
		};
		note(FactAspect.Shape, name);
		return classOf(name) != null ? name : null;
	}

	public function resolveCall(name:String, functionName:String):Null<String>
		return resolveCallWithOwner(name, compiler.core.QualifiedName.parent(functionName));

	/** Like `resolveCall` when the caller already computed `owner` (from `QualifiedName.parent(functionName)`). */
	public function resolveCallWithOwner(name:String, owner:Null<String>):Null<String> {
		if (name.contains(".")) {
			noteAnnotation(name);
			return signatureOf(name) != null || names.isAnnotatedPure(name) ? name : null;
		}
		if (owner != null) {
			var qualified = owner + "." + name;
			noteAnnotationWithOwner(qualified, owner);
			if (signatureOf(qualified) != null || names.isAnnotatedPure(qualified))
				return qualified;
		}
		noteAnnotationWithOwner(name, null);
		return signatureOf(name) != null || names.isAnnotatedPure(name) ? name : null;
	}

	/** Whether the direct call declares a numeric result, recording the signature it resolved to. */
	public function callReturnsNumber(name:String, functionName:String):Bool {
		var key = resolveCall(name, functionName);
		var fn = key == null ? null : signatureOf(key);
		return fn != null && PurityWalker.isNumericType(fn.result);
	}

	/** A method on the enclosing class, called through `this`. */
	public function resolveOwnMethod(name:String, functionName:String):Null<String>
		return resolveOwnMethodWithOwner(name, compiler.core.QualifiedName.parent(functionName));

	/** Like `resolveOwnMethod` when `owner` is already known. */
	public function resolveOwnMethodWithOwner(name:String, owner:Null<String>):Null<String> {
		var key = owner == null ? name : owner + "." + name;
		note(FactAspect.Signature, key);
		return signatureOf(key) != null ? key : null;
	}

	public function resolveStatic(typeName:String, method:String, functionName:String):Null<String>
		return resolveStaticWithOwner(typeName, method, compiler.core.QualifiedName.parent(functionName));

	/** Like `resolveStatic` when `owner` is already known. */
	public function resolveStaticWithOwner(typeName:String, method:String, owner:Null<String>):Null<String> {
		var direct = typeName + "." + method;
		noteAnnotationWithOwner(direct, typeName);
		if (names.isAnnotatedPure(direct))
			return direct;
		var signature = signatureOf(direct);
		if (signature != null && signature.isStatic)
			return direct;
		var packageName = owner == null ? null : compiler.core.QualifiedName.parent(owner);
		if (packageName != null) {
			var candidateOwner = packageName + "." + typeName;
			var candidate = candidateOwner + "." + method;
			noteAnnotationWithOwner(candidate, candidateOwner);
			if (names.isAnnotatedPure(candidate))
				return candidate;
			signature = signatureOf(candidate);
			if (signature != null && signature.isStatic)
				return candidate;
		}
		return null;
	}

	/** A method called on a receiver whose static type is a known class of this program. */
	public function resolveInstance(className:String, method:String):Null<String> {
		var candidate = className + "." + method;
		note(FactAspect.Signature, candidate);
		return signatureOf(candidate) != null ? candidate : null;
	}

	/** Functions whose calls always reach the analysed body: statics, module functions, and
	 * instance methods. An overridden instance method is also a candidate - `dependenciesOf`
	 * makes its acceptance depend on every concrete override sharing the same answer.
	 */
	public function isCandidate(key:String):Bool {
		var recording = recordedFacts != null || drafted != null;
		var owner = recording ? compiler.core.QualifiedName.parent(key) : null;
		if (recording)
			noteAnnotationWithOwner(key, owner);
		var fn = signatureOf(key);
		if (fn == null || fn.isExtern == true)
			return names.isAnnotatedPure(key);
		if (fn.isDynamic == true)
			return false;
		if (fn.isStatic)
			return true;
		if (!recording)
			owner = compiler.core.QualifiedName.parent(key);
		if (owner == null || !names.isTypeName(owner))
			return true;
		return classOf(owner) != null && fn.name != "new";
	}

	/** Like `isCandidate` when `owner` (from `QualifiedName.parent(key)`) is already known. */
	public function isCandidateWithOwner(key:String, owner:Null<String>):Bool {
		noteAnnotationWithOwner(key, owner);
		var fn = signatureOf(key);
		if (fn == null || fn.isExtern == true)
			return names.isAnnotatedPure(key);
		if (fn.isDynamic == true)
			return false;
		if (fn.isStatic)
			return true;
		if (owner == null || !names.isTypeName(owner))
			return true;
		return classOf(owner) != null && fn.name != "new";
	}

	/** Getter keys a property read depends on; null when the name has no getter. */
	public function getterDependencies(name:String):Null<Array<String>> {
		note(FactAspect.Kind, DeclarationFacts.KIND_ACCESSORS);
		return getters.get(name);
	}

	/** The declared type of `owner`'s own field named `name`, when it has one. */
	public function ownFieldType(owner:Null<String>, name:String):Null<AstType> {
		if (owner == null)
			return null;
		note(FactAspect.Members, owner);
		var classDecl = classOf(owner);
		if (classDecl == null)
			return null;
		for (field in classDecl.fields)
			if (field.name == name)
				return field.type;
		return null;
	}

	public function isConstructor(name:String):Bool {
		note(FactAspect.Kind, DeclarationFacts.KIND_ENUM_SHAPES);
		return constructors.exists(name);
	}

	static function sibling(functionName:String, name:String):String {
		var owner = compiler.core.QualifiedName.parent(functionName);
		return owner == null ? name : owner + "." + name;
	}
}

/** What is known, purely syntactically, about one local: whether `+` on it can skip `toString`,
 * and whether a call or a loop through it reaches only compiler-owned code.
 */
private typedef LocalFact = {
	final numeric:Bool;
	final className:Null<String>;
	final iterable:Bool;
	final array:Bool;
	final string:Bool;
	final stringArray:Bool;
	final map:Bool;
}

/** What a walk found the body stores to: the fields by name, and whether it stores to an element of an array or a map. */
private class BodyStores {
	public final fields = new SymbolMap<Bool>();
	public var indexed = false;

	public function new() {}

	public function names():Array<String>
		return [for (field in fields.keys()) field.name()];
}

/**
 * The tables a walk of one body fills (`PurityWalker.walk`). Each thread keeps one between walks, emptied after each, so it holds
 * nothing of the last body; `release` drops it.
 */
private class PurityWalkTables {
	/** Entries past which a table is dropped after a walk rather than kept. */
	static inline final KEPT_ENTRIES = 1024;

	/** Scopes past which those of a deeply nested body are dropped. */
	static inline final KEPT_SCOPES = 64;

	@:processWide("per-thread tables of the purity walks, which run on the typing workers")
	static final threadTables = new std.thread.ThreadLocal<Null<PurityWalkTables>>();

	/** Whether a walk is using the tables: one started meanwhile makes its own. */
	var taken = false;

	public var dependencies:Map<String, Bool> = [];
	public final privateMaps = new SymbolMap<Bool>();
	public final stores = new BodyStores();

	/** The locals of each open scope, outermost first: the first `depth`; the others are empty, for scopes to come. */
	final scopes:Array<SymbolMap<LocalFact>> = [];

	public var depth(default, null) = 0;

	function new() {}

	/** The calling thread's tables, or new ones while another walk of it has them. */
	public static function take():PurityWalkTables {
		var tables = threadTables.value;
		if (tables == null) {
			tables = new PurityWalkTables();
			threadTables.value = tables;
		} else if (tables.taken)
			tables = new PurityWalkTables();
		tables.taken = true;
		return tables;
	}

	/** Empties the tables for the next walk. One a throw ended keeps them taken, and they are not used again. */
	public function giveBack():Void {
		while (depth > 0)
			leave();
		if (scopes.length > KEPT_SCOPES)
			scopes.truncate(KEPT_SCOPES);
		if (Maps.size(dependencies) > KEPT_ENTRIES)
			dependencies = [];
		else
			dependencies.clear();
		privateMaps.clear();
		stores.fields.clear();
		stores.indexed = false;
		taken = false;
	}

	public static function release():Void
		threadTables.value = null;

	/** The locals of open scope `index`. */
	public inline function at(index:Int):SymbolMap<LocalFact>
		return scopes[index];

	public function enter():Void {
		if (depth == scopes.length)
			scopes.push(new SymbolMap());
		depth++;
	}

	public function leave():Void {
		var scope = scopes[--depth];
		if (!scope.isEmpty())
			scope.clear();
	}
}

/** Walks one body with lexical locals, collecting callees and rejecting direct effects. */
private class PurityWalker {
	final tables:PurityWalkTables;

	public final dependencies:Map<String, Bool>;

	/** Outer locals that are maps nothing else can reach: operating on one changes no state anyone else can see. */
	public final privateMaps:SymbolMap<Bool>;

	/** When set, element and plain field stores are recorded here instead of rejected (see `localBodyStores`). */
	public var stores:Null<BodyStores> = null;

	/** When analyzing a setter (`setterStores`): its class and property, whose bare field stores it records. */
	public var setterOf:Null<{owner:String, property:String}> = null;

	/** When analyzing construction, direct stores to this fresh receiver do not affect prior state. */
	public var freshReceiver:Null<String> = null;

	final inference:PurityInference;
	final functionName:String;
	final ownerName:Null<String>;

	function new(inference:PurityInference, functionName:String, ownerName:Null<String>, tables:PurityWalkTables) {
		this.inference = inference;
		this.functionName = functionName;
		this.ownerName = ownerName;
		this.tables = tables;
		dependencies = tables.dependencies;
		privateMaps = tables.privateMaps;
		tables.enter();
	}

	/**
	 * What `find` finds of the function `functionName` with a walker, which is over when it returns: nothing it gives may be the
	 * walker's own tables.
	 */
	public static function walk<T>(inference:PurityInference, functionName:String,
			find:(walker:PurityWalker) -> Null<T>):Null<T>
		return walkWithOwner(inference, functionName, compiler.core.QualifiedName.parent(functionName), find);

	public static function walkWithOwner<T>(inference:PurityInference, functionName:String, ownerName:Null<String>,
			find:(walker:PurityWalker) -> Null<T>):Null<T> {
		var tables = PurityWalkTables.take(),
			found = find(new PurityWalker(inference, functionName, ownerName, tables));
		tables.giveBack();
		return found;
	}

	/** Records stores from here on, and returns where. */
	public function recordStores():BodyStores {
		stores = tables.stores;
		return tables.stores;
	}

	/** The names the body depends on. */
	public function dependencyNames():Array<String>
		return [for (key in dependencies.keys()) key];

	/** The names the body depends on, for the caller to keep. */
	public function keptDependencies():Map<String, Bool>
		return dependencies.copy();

	/**
	 * The byte offset of the sole `.` in `name` from byte `from` on, when it has exactly two non-empty segments there, else -1.
	 * An offset and not the two segments, so that a caller makes only the ones it reads.
	 */
	static function soleDot(name:String, from:Int = 0):Int {
		var bytes = name.utf8Bytes(), dot = bytes.indexOf(".", from);
		return dot > from && dot + 1 < bytes.length && bytes.lastIndexOf(".") == dot ? dot : -1;
	}

	public function declare(name:String, numeric:Bool = false, ?className:String, iterable:Bool = false,
			array:Bool = false, string:Bool = false,
			stringArray:Bool = false, map:Bool = false):Void
		tables.at(tables.depth - 1).set(SymbolTable.intern(name),
			className == null ? UNNAMED_FACTS[
				(numeric ? NUMERIC : 0) | (iterable ? ITERABLE : 0) | (array ? ARRAY : 0) | (string ? STRING : 0)
					| (stringArray ? STRING_ARRAY : 0) | (map ? MAP : 0)
			] : {
				numeric: numeric,
				className: className,
				iterable: iterable,
				array: array,
				string: string,
				stringArray: stringArray,
				map: map
			});

	/** Declares a local of an enclosing body, known only as an array or a map or neither. */
	public function declareOuter(name:String, array:Bool, map:Bool):Void
		tables.at(tables.depth - 1).set(SymbolTable.intern(name),
			UNNAMED_FACTS[(array ? ARRAY : 0) | (map ? MAP : 0)]);

	static inline final NUMERIC = 1;
	static inline final ITERABLE = 2;
	static inline final ARRAY = 4;
	static inline final STRING = 8;
	static inline final STRING_ARRAY = 16;
	static inline final MAP = 32;

	/** The facts of locals of no known class, by the flags above: most are, and share these, which are never changed. */
	static final UNNAMED_FACTS:std.collections.ReadonlyArray<LocalFact> = [
		for (flags in 0...64)
			{
				numeric: flags & NUMERIC != 0,
				className: null,
				iterable: flags & ITERABLE != 0,
				array: flags & ARRAY != 0,
				string: flags & STRING != 0,
				stringArray: flags & STRING_ARRAY != 0,
				map: flags & MAP != 0
			}
	];

	public static function isNumericType(type:Null<AstType>):Bool
		return switch type {
			case IntType, FloatType: true;
			case NamedType("Int64"): true;
			default: false;
		};

	/** `Array<T>`/`Map<K, V>` values are backed by a runtime iterator: looping over one runs no
	 * user code, however its elements were produced.
	 */
	public static function isIterableType(type:Null<AstType>):Bool
		return switch type {
			case ArrayType(_), MapType(_, _): true;
			default: false;
		};

	public static function isArrayType(type:Null<AstType>):Bool
		return switch type {
			case ArrayType(_): true;
			default: false;
		};

	public static function isStringArrayType(type:Null<AstType>):Bool
		return switch type {
			case ArrayType(StringType): true;
			default: false;
		};

	function localFact(name:String):Null<LocalFact> {
		var id = SymbolTable.known(name);
		if (id.isNone())
			return null;
		var index = tables.depth;
		while (index > 0) {
			index--;
			var found = tables.at(index).get(id);
			if (found != null)
				return found;
		}
		return null;
	}

	function isNumericLocal(name:String):Bool {
		var fact = localFact(name);
		return fact != null && fact.numeric;
	}

	/** The known concrete class of a local, if any - lets `obj.m()` resolve to a method key
	 * instead of unconditionally rejecting the call.
	 */
	function classNameOfLocal(name:String):Null<String> {
		var fact = localFact(name);
		return fact == null ? null : fact.className;
	}

	function isIterableLocal(name:String):Bool {
		var fact = localFact(name);
		return fact != null && fact.iterable;
	}

	/** Syntactically numeric: numeric literals, locals, declared call results, and arithmetic over them. */
	function isNumeric(value:AstExpression):Bool
		return switch value {
			case IntegerLiteral(_, _), HexBitsLiteral(_, _), Int64Literal(_, _), FloatLiteral(_, _),
				QuantityLiteral(_, _, _): true;
			case Variable(name, _): isNumericLocal(name);
			case Add(left, right, _), Sub(left, right, _), Mul(left, right, _), Div(left, right, _),
				Mod(left, right, _): isNumeric(left) && isNumeric(right);
			case Negate(inner, _): isNumeric(inner);
			case Conditional(_, left, right, _): isNumeric(left) && isNumeric(right);
			case Member(object, "length", _) if (isStringReceiver(object) || isArrayReceiver(object)): true;
			case MethodCall(object, name, _,
				_) if (name == "indexOf" || name == "lastIndexOf"): isStringReceiver(object);
			case Call(name, _, _):
				var dot = soleDot(name);
				var isStringIndex = dot > 0 && {
					var method = name.utf8Bytes().drop(dot + 1);
					(method == "indexOf" || method == "lastIndexOf") && isStringName(name.utf8Bytes().take(dot));
				};
				isStringIndex
					|| (!isLocal(name) && !inference.isConstructor(name)
					&& inference.callReturnsNumber(name, functionName));
			default: false;
		};

	public function value(expression:AstExpression):Bool
		return this.expression(expression);

	function isLocal(name:String):Bool {
		var id = SymbolTable.known(name);
		if (id.isNone())
			return false;
		for (index in 0...tables.depth)
			if (tables.at(index).exists(id))
				return true;
		return false;
	}

	function scoped(action:() -> Bool):Bool {
		tables.enter();
		var result = action();
		tables.leave();
		return result;
	}

	public function statements(body:Array<AstStatement>):Bool
		return scoped(() -> {
			for (statement in body)
				if (!this.statement(statement))
					return false;
			return true;
		});

	function statement(value:AstStatement):Bool {
		return switch value {
			case AnnotatedStatement(_, inner, _): statement(inner);
			case ErrorStatement(_): false;
			case ScopedDeclaration(_, _, _, _, _): false;
			case UninitializedDeclaration(name, type, _, _):
				declare(name, isNumericType(type), classNameOfType(type), isIterableType(type), isArrayType(type),
					(switch (type) {
						case StringType: true;
						default: false;
					}),
						isStringArrayType(type), isMapType(type));
				true;
			case VarDeclaration(name, type, initializer, _, _):
				var pure = expression(initializer);
				if (type == null || (switch (type) {
					case InferredType: true;
					default: false;
				}))
					declare(name, isNumeric(initializer), null, isIterableInitializer(initializer),
					isArrayInitializer(initializer),
					isStringReceiver(initializer), isStringArrayInitializer(initializer),
					isMapInitializer(initializer));
				else
					declare(name, isNumericType(type), classNameOfType(type), isIterableType(type), isArrayType(type),
						(switch (type) {
							case StringType: true;
							default: false;
						}),
							isStringArrayType(type), isMapType(type));
				pure;
			case Assignment(name, value, _):
				if (freshReceiver != null && freshAssignment(name))
					freshFieldValue(value);
				else {
					var field = setterField(name);
					if (field != null) {
						recordFieldStore(field);
						expression(value);
					} else if (stores != null && !isLocal(name))
						dottedFieldStore(name) && expression(value);
					else
						isLocal(name) && expression(value);
				}
			case TemporaryDeclaration(local, _, initializer, _):
				var pure = expression(initializer);
				declare(local.name, isNumeric(initializer), null, isIterableInitializer(initializer),
					isArrayInitializer(initializer), isStringReceiver(initializer),
					isStringArrayInitializer(initializer),
					isMapInitializer(initializer));
				pure;
			case TemporaryAssignment(local, value, _): isLocal(local.name) && expression(value);
			case DeclaredAssignment(name, _, value, _): isLocal(name) && expression(value);
			case Increment(name, _, _):
				increments(name);
				var field = setterField(name);
				if (field != null) {
					recordFieldStore(field);
					true;
				} else if (stores != null && !isLocal(name))
					dottedFieldStore(name);
				else
					isLocal(name);
			case IndexAssignment(Variable(name, _), key, value, _) if (isOuterPrivateMap(name)): expression(key)
				&& expression(value);
			case IndexAssignment(target, key, value, _) if (stores != null): recordIndexedStore();
				expression(target) && expression(key) && expression(value);
			case FieldAssignment(Variable("this", _), field, value,
				_) if (freshReceiver != null && inference.freshField(freshReceiver, field)):
				freshFieldValue(value);
			case FieldAssignment(Variable("this", _), field, value,
				_) if (setterField("this." + field) != null): recordFieldStore(field);
				expression(value);
			case FieldAssignment(object, field, value,
				_) if (stores != null && !inference.mayHaveSetter(field)): recordFieldStore(field);
				expression(object) && expression(value);
			case IndexAssignment(_, _, _, _), FieldAssignment(_, _, _, _): false;
			case Return(value, _), Throw(value, _), Expression(value, _): expression(value);
			case ReturnVoid(_), Break(_), Continue(_): true;
			case Defer(body, _): statements(body);
			case Try(body, catches, _):
				if (!statements(body))
					return false;
				for (handler in catches)
					if (!scoped(() -> {
						declare(handler.name);
						return statements(handler.statements);
					}))
						return false;
				true;
			case If(test, yes, no, _): expression(test) && statements(yes) && statements(no);
			case While(test, body, _), DoWhile(body, test, _): expression(test) && statements(body);
			case ForIn(key, item, iterable, body, _, _, _): isPureIterable(iterable) && expression(iterable)
				&& scoped(() -> {
						declare(key, true);
						var valueName = item;
						if (valueName != null)
							declare(valueName);
						return statements(body);
					});
			case Switch(subject, cases, fallback, _, _):
				// A pattern that is a value is compared with the subject.
				dependencies.set(PurityInference.COMPARISON_OPERATORS, true);
				if (!expression(subject) || !statements(fallback))
					return false;
				for (entry in cases)
					if (!scoped(() -> {
						bindCasePatterns(entry.patterns);
						return (entry.guard == null || expression(entry.guard)) && statements(entry.statements);
					}))
						return false;
				true;
		};
	}

	function freshFieldValue(expr:AstExpression):Bool
		return switch expr {
			case Variable("this", _): true;
			case Conditional(cond, yes, no, _): expression(cond) && freshFieldValue(yes) && freshFieldValue(no);
			default: expression(expr);
		};

	function freshFieldValueCol(b:AstBody, id:AstExprId):Bool
		return switch b.exprKindAt(id) {
			case KVariable if (b.strings[b.exprArg0At(id)] == "this"): true;
			case KConditional: columnarExpression(b, b.exprArg0At(id))
				&& freshFieldValueCol(b, b.exprArg1At(id))
				&& freshFieldValueCol(b, b.exprAuxAt(id));
			default: columnarExpression(b, id);
		};

	function freshAssignment(name:String):Bool {
		var receiver = freshReceiver;
		if (receiver == null) return false;
		var field = name.removePrefix("this.");
		return !field.contains(".") && (!isLocal(name) || name.startsWith("this."))
			&& inference.freshField(receiver, field);
	}

	/** Records that the function stores into an array element, when stores are being recorded. */
	function storesIndexed():Void {
		var recorded = stores;
		if (recorded != null)
			recorded.indexed = true;
	}

	function expression(value:AstExpression):Bool {
		return switch value {
			case AnnotatedExpression(_, inner, _): expression(inner);
			case IntegerLiteral(_, _), HexBitsLiteral(_, _), Int64Literal(_, _), FloatLiteral(_, _),
				QuantityLiteral(_, _, _),
				StringLiteral(_, _), BoolLiteral(_, _),
				NullLiteral(_),
				Unreachable(_), EmptyExpression(_), BreakExpression(_), ContinueExpression(_),
				NativeLayoutQuery(_, _, _, _), KeyPathLiteral(_, _, _), NewMap(_, _, _), DefaultArgument(_):
				true;
			case Lambda(_, _, _, _): freshReceiver == null;
			case New(typeName, arguments, _):
				var key = inference.freshConstructorKey(typeName);
				if (key == null || !all(arguments)) return false;
				dependencies.set(key, true);
				true;
			case ErrorExpression(_), ClosureCall(_, _, _), NewGeneric(_, _, _, _),
				MapComprehension(_, _, _, _, _, _, _, _, _):
				false;
			case Variable("this", _) if (freshReceiver != null): false;
			case TemporaryVariable(local, _): isLocal(local.name);
			case DeclaredVariable(name, _, _): isLocal(name);
			case Variable(name, _):
				if (name.startsWith("this.")) {
					var parts = name.split("."), pure = true;
					for (index in 1...parts.length) if (!readsProperty(parts[index])) pure = false;
					pure;
				} else isLocal(name) || readsProperty(name);
			case Member(Variable("this", _), name, _) if (freshReceiver != null): readsProperty(name);
			case Member(object, "length",
				_) if (isStringReceiver(object) || isArrayReceiver(object)): expression(object);
			case Member(object, name, _): readsProperty(name) && expression(object);
			case TextOf(value, _):
				// Text of a value that is no number may run its toString.
				if (!isNumeric(value) && !isStringReceiver(value))
					dependencies.set(PurityInference.TO_STRING, true);
				expression(value);
			case Add(left, right, _):
				// `+` may convert an object operand through its toString, unless both sides are numbers.
				if ((!isNumeric(left) || !isNumeric(right))
					&& !(isStringReceiver(left) && isStringReceiver(right))) dependencies.set(PurityInference.TO_STRING,
					true);
				operates(PurityInference.ARITHMETIC_OPERATORS, left, right);
			case Sub(left, right, _), Mul(left, right, _), Div(left, right, _), Mod(left, right, _),
				BitAnd(left, right, _), BitXor(left, right, _),
				BitOr(left, right, _), ShiftLeft(left, right, _), ShiftRight(left, right, _),
				UnsignedShiftRight(left, right, _): operates(PurityInference.ARITHMETIC_OPERATORS, left, right);
			case Less(left, right, _), LessEqual(left, right, _), Greater(left, right, _),
				GreaterEqual(left, right, _), Equal(left, right, _),
				NotEqual(left, right, _): operates(PurityInference.COMPARISON_OPERATORS, left, right);
			case Index(left, right, _):
				dependencies.set(PurityInference.INDEX_OPERATORS, true);
				expression(left) && expression(right);
			case And(left, right, _), Or(left, right, _), Range(left, right, _): expression(left) && expression(right);
			case Negate(value, _):
				if (!isNumeric(value))
					dependencies.set(PurityInference.ARITHMETIC_OPERATORS, true);
				expression(value);
			case Await(_, _): false;
			case Not(value, _), Propagate(value, _), ThrowExpression(value, _), Cast(value, _, _),
				CheckType(value, _, _), IsType(value, _, _), SafeCast(value, _, _), GenericCall(value, _, _),
				NewArray(_, value, _), Capture(_, value, _), Spread(value, _),
				NamedArgument(_, value, _): expression(value);
			case Extractor(source, pattern, _): expression(source) && expression(pattern);
			case Conditional(test, yes, no, _): expression(test) && expression(yes) && expression(no);
			case AssignmentValue(store, _): statement(store);
			case BlockExpression(body, result, _):
				scoped(() -> {
					for (statement in body)
						if (!this.statement(statement))
							return false;
					return expression(result);
				});
			case SwitchExpression(subject, cases, fallback, _):
				dependencies.set(PurityInference.COMPARISON_OPERATORS, true);
				if (!expression(subject) || (fallback != null && !expression(fallback)))
					return false;
				for (entry in cases)
					if (!scoped(() -> {
						bindCasePatterns(entry.patterns);
						return (entry.guard == null || expression(entry.guard)) && expression(entry.result);
					}))
						return false;
				true;
			case ObjectLiteral(fields, _):
				for (field in fields)
					if (!expression(field.value))
						return false;
				true;
			case ObjectInitializer(_, _, _): false;
			case ArrayLiteral(values, _): all(values);
			case MapLiteral(entries, _):
				for (entry in entries)
					if (!expression(entry.key) || !expression(entry.value))
						return false;
				true;
			case ArrayComprehension(key, item, iterable, filter, result, _, _, _, _): isPureIterable(iterable)
				&& expression(iterable) && scoped(() -> {
						declare(key);
						var valueName = item, guard = filter;
						if (valueName != null)
							declare(valueName);
						return (guard == null || expression(guard)) && expression(result);
					});
			case Call(name, arguments, _) if (isMapReadCall(name) || isStringCall(name) || isStringArrayJoinCall(name)):
				all(arguments);
			case Call(name, arguments, _) if (stores != null && isArrayStorageCall(name)):
				storesIndexed();
				all(arguments);
			case Call(name, arguments, _) if (isPrivateMapOperation(name)):
				all(arguments);
			case Call("super", arguments, _) if (freshReceiver != null):
				var key = inference.freshBaseKey(freshReceiver);
				if (key == null || !all(arguments))
					return false;
				dependencies.set(key, true);
				true;
			case Call(name, arguments, _):
				if (!all(arguments))
					return false;
				if (!isLocal(name) && inference.isConstructor(name))
					return true;
				var key = isLocal(name) ? null : inference.resolveCallWithOwner(name, ownerName);
				if (key == null || !inference.isCandidate(key))
					return false;
				dependencies.set(key, true);
				true;
			case MethodCall(Variable(local, _), name, arguments, _) if (isOuterPrivateMap(local)
				&& MapEscapeAnalysis.MAP_OPERATIONS.indexOf(name) >= 0):
				all(arguments);
			case MethodCall(object, name, arguments,
				_) if (isMapReadOperation(name) && isMapReceiver(object)): expression(object) && all(arguments);
			case MethodCall(object, name, arguments, _)
				if ((isStringOperation(name) && isStringReceiver(object)) || (name == "join"
				&& isStringArrayReceiver(object))): expression(object) && all(arguments);
			case MethodCall(object, name, arguments, _) if (stores != null && isArrayStorageOperation(name)
				&& isArrayReceiver(object)): storesIndexed();
				expression(object) && all(arguments);
			case MethodCall(Variable("this", _), _, _, _) if (freshReceiver != null): false;
			case MethodCall(object, name, arguments, _):
				var key = switch object {
					case Variable("this", _): inference.resolveOwnMethodWithOwner(name, ownerName);
					case Variable(typeName, _) if (!isLocal(typeName)): inference.resolveStaticWithOwner(typeName, name,
						ownerName);
					case Variable(local, _):
						var localClass = classNameOfLocal(local);
						localClass != null ? inference.resolveInstance(localClass, name) : null;
					case Member(Variable("this", _), field, _):
						var fieldClass = fieldClassName(field);
						fieldClass != null && readsProperty(field) ? inference.resolveInstance(fieldClass, name) : null;
					default: null;
				};
				if (key != null && !inference.isCandidate(key))
					key = null;
				if (key == null || !all(arguments))
					return false;
				dependencies.set(key, true);
				true;
			case PostfixIncrement(target, _, _):
				switch target {
					case Variable(name, _):
						increments(name);
						var field = setterField(name);
						if (field != null) {
							recordFieldStore(field);
							true;
						} else if (stores != null && !isLocal(name))
							dottedFieldStore(name);
						else
							isLocal(name);
					case Member(object, field, _) if (stores != null && !inference.mayHaveSetter(field)):
						recordFieldStore(field);
						expression(object);
					default: false;
				}
		};
	}

	/** An operation on two values runs an abstract's operator of its kind, unless both are numbers or both strings. */
	function operates(operators:String, left:AstExpression, right:AstExpression):Bool {
		if (!(isNumeric(left) && isNumeric(right)) && !(isStringReceiver(left) && isStringReceiver(right)))
			dependencies.set(operators, true);
		return expression(left) && expression(right);
	}

	function operatesCol(operators:String, b:AstBody, id:AstExprId):Bool {
		var left:AstExprId = b.exprArg0At(id), right:AstExprId = b.exprArg1At(id);
		if (!(isNumericCol(b, left) && isNumericCol(b, right))
			&& !(isStringReceiverCol(b, left) && isStringReceiverCol(b, right)))
			dependencies.set(operators, true);
		return columnarExpression(b, left) && columnarExpression(b, right);
	}

	/** Adding one to variable `name` runs an abstract's operator, unless it is a number. */
	function increments(name:String):Void
		if (!isNumericLocal(name))
			dependencies.set(PurityInference.ARITHMETIC_OPERATORS, true);

	/** Primitive map reads cannot call user code; mutations remain effects. */
	public static function isMapType(type:Null<AstType>):Bool
		return switch type {
			case MapType(StringType, _), MapType(IntType, _): true;
			default: false;
		};

	static function isMapReadOperation(name:String):Bool
		return switch name {
			case "exists" | "get" | "keys" | "values" | "keyArray" | "valueArray" | "size": true;
			default: false;
		};

	function isMapReceiver(value:AstExpression):Bool
		return switch value {
			case Variable(name, _):
				var fact = localFact(name);
				fact == null ? isMapType(inference.ownFieldType(ownerName, name))
					&& readsProperty(name) : fact.map;
			case Member(Variable("this", _), name,
				_): isMapType(inference.ownFieldType(ownerName,
				name)) && readsProperty(name);
			default: false;
		};

	function isMapReadCall(name:String):Bool {
		if (name.startsWith("this.")) {
			var dot = soleDot(name, 5);
			if (dot > 0 && isMapReadOperation(name.utf8Bytes().drop(dot + 1))) {
				var field = name.utf8Bytes().slice(5, dot);
				return isMapType(inference.ownFieldType(ownerName, field)) && readsProperty(field);
			}
			return false;
		}
		var dot = soleDot(name);
		if (dot < 0 || !isMapReadOperation(name.utf8Bytes().drop(dot + 1)))
			return false;
		var receiver = name.utf8Bytes().take(dot), fact = localFact(receiver);
		return fact == null ? isMapType(inference.ownFieldType(ownerName, receiver))
			&& readsProperty(receiver) : fact.map;
	}

	function isMapInitializer(value:AstExpression):Bool
		return switch value {
			case MapLiteral(entries, _):
				var primitive = entries.length > 0;
				for (entry in entries)
					switch entry.key {
						case StringLiteral(_, _), IntegerLiteral(_, _), HexBitsLiteral(_, _):
						default: primitive = false;
					}
				primitive;
			default: isMapReceiver(value);
		};

	/** Primitive string methods cannot dispatch to user code. */
	static function isStringOperation(name:String):Bool
		return switch name {
			case "charAt" | "charCodeAt" | "substring" | "substr" | "indexOf" | "lastIndexOf" | "toLowerCase"
				| "toUpperCase" | "split": true;
			// The standard library's own String methods, which read the text and no more.
			case "byteLength" | "codePointCount" | "codePointAt" | "isEmpty" | "contains" | "startsWith" | "endsWith"
				| "find"
				| "findLast" | "slice" | "removePrefix" | "removeSuffix" | "trim" | "trimStart" | "trimEnd" | "replace"
				| "padStart" | "padEnd": true;
			default: false;
		};

	static function stringResult(name:String):Bool
		return switch name {
			case "charAt" | "substring" | "substr" | "toLowerCase" | "toUpperCase" | "slice" | "removePrefix"
				| "removeSuffix"
				| "trim" | "trimStart" | "trimEnd" | "replace" | "padStart" | "padEnd": true;
			default: false;
		};

	function isStringReceiver(value:AstExpression):Bool
		return switch value {
			case StringLiteral(_, _): true;
			case Variable(name, _):
				var fact = localFact(name);
				fact == null
					? (switch (inference.ownFieldType(ownerName, name)) {
						case StringType: true;
						default: false;
					}) : fact.string;
			case Member(Variable("this", _), name,
				_): (switch (inference.ownFieldType(ownerName, name)) {
						case StringType: true;
						default: false;
					});
			case Conditional(_, left, right, _), Add(left, right, _): isStringReceiver(left) && isStringReceiver(right);
			case MethodCall(receiver, name, _, _): (stringResult(name) && isStringReceiver(receiver)) || (name == "join"
				&& isStringArrayReceiver(receiver));
			case Call(name, _, _):
				var dot = soleDot(name);
				dot > 0 && stringResult(name.utf8Bytes().drop(dot + 1)) && isStringName(name.utf8Bytes().take(dot));
			default: false;
		};

	function isStringName(name:String):Bool {
		var fact = localFact(name);
		return fact == null ? (switch (inference.ownFieldType(ownerName, name)) {
			case StringType: true;
			default: false;
		})
			&& readsProperty(name) : fact.string;
	}

	function isStringCall(name:String):Bool {
		var dot = soleDot(name);
		return dot > 0 && isStringOperation(name.utf8Bytes().drop(dot + 1)) && isStringName(name.utf8Bytes().take(dot));
	}

	function isStringArrayReceiver(value:AstExpression):Bool
		return switch value {
			case Variable(name, _):
				var fact = localFact(name);
				fact == null ? isStringArrayType(inference.ownFieldType(ownerName, name)) : fact.stringArray;
			case Member(Variable("this", _), name, _): isStringArrayType(inference.ownFieldType(ownerName, name));
			default: false;
		};

	function isStringArrayJoinCall(name:String):Bool {
		if (!name.endsWith(".join"))
			return false;
		var dot = soleDot(name);
		if (dot < 0)
			return false;
		var receiver = name.utf8Bytes().take(dot), fact = localFact(receiver);
		return fact == null ? isStringArrayType(inference.ownFieldType(ownerName, receiver))
			&& readsProperty(receiver) : fact.stringArray;
	}

	function isStringArrayInitializer(value:AstExpression):Bool
		return switch value {
			case ArrayLiteral(values, _):
				var strings = values.length > 0;
				for (value in values)
					if (!isStringReceiver(value))
						strings = false;
				strings;
			default: isStringArrayReceiver(value);
		};

	/** These built-in array operations change storage without invoking user callbacks. */
	static function isArrayStorageOperation(name:String):Bool
		return switch name {
			case "push" | "pop" | "shift" | "unshift" | "resize" | "truncate" | "reserve" | "insert" | "splice"
				| "reverse": true;
			default: false;
		};

	function isArrayReceiver(value:AstExpression):Bool
		return switch value {
			case Variable(name, _):
				var fact = localFact(name);
				fact == null
					? isArrayType(inference.ownFieldType(ownerName, name))
					&& readsProperty(name) : fact.array;
			case Member(Variable("this", _), field,
				_): isArrayType(inference.ownFieldType(ownerName,
				field)) && readsProperty(field);
			default: false;
		};

	function isArrayStorageCall(name:String):Bool {
		if (name.startsWith("this.")) {
			var dot = soleDot(name, 5);
			if (dot > 0 && isArrayStorageOperation(name.utf8Bytes().drop(dot + 1))) {
				var field = name.utf8Bytes().slice(5, dot);
				return isArrayType(inference.ownFieldType(ownerName, field)) && readsProperty(field);
			}
			return false;
		}
		var dot = soleDot(name);
		if (dot < 0 || !isArrayStorageOperation(name.utf8Bytes().drop(dot + 1)))
			return false;
		var receiver = name.utf8Bytes().take(dot), fact = localFact(receiver);
		return fact == null ? isArrayType(inference.ownFieldType(ownerName, receiver))
			&& readsProperty(receiver) : fact.array;
	}

	function isArrayInitializer(value:AstExpression):Bool
		return switch value {
			case ArrayLiteral(_, _), NewArray(_, _, _), ArrayComprehension(_, _, _, _, _, _, _, _, _): true;
			case Variable(name, _): var fact = localFact(name);
				fact != null && fact.array;
			default: false;
		};

	/**
		The parser spells `a.b.c = v` as an assignment to the dotted name. In store-recording mode that is a store to
		field `c`, allowed when no type gives `c` a setter and reading `a.b` runs no impure getter.
	 */
	function dottedFieldStore(path:String):Bool {
		var stores = this.stores;
		if (stores == null)
			return false;
		var segments = path.split(".");
		if (segments.length < 2)
			return false;
		var field = segments[segments.length - 1];
		if (inference.mayHaveSetter(field))
			return false;
		for (index in 1...segments.length - 1)
			if (!readsProperty(segments[index]))
				return false;
		recordFieldStore(field);
		return true;
	}

	/** In a setter, the receiver's field that a store to `name` (bare or through `this.`) writes directly, or null. */
	function setterField(name:String):Null<String> {
		var setter = setterOf;
		if (setter == null)
			return null;
		var field = name.removePrefix("this.");
		if (field.contains(".") || (field == name && isLocal(name)))
			return null;
		return inference.plainStoreInSetter(setter.owner, setter.property, field) ? field : null;
	}

	function recordFieldStore(field:String):Void {
		var recorded = stores;
		if (recorded != null)
			recorded.fields.set(SymbolTable.intern(field), true);
	}

	function recordIndexedStore():Void {
		var recorded = stores;
		if (recorded != null)
			recorded.indexed = true;
	}

	/**
	 * Whether `name` refers to one of the private maps of the enclosing function, not to something the body declares
	 * under the same name, which is a different variable.
	 */
	function isOuterPrivateMap(name:String):Bool {
		var id = SymbolTable.known(name);
		if (id.isNone() || !privateMaps.exists(id))
			return false;
		var index = tables.depth;
		while (index > 0) {
			index--;
			if (tables.at(index).exists(id))
				return index == 0;
		}
		return false;
	}

	/** The parser may spell `map.set(k, v)` as a call to the dotted name `map.set`. */
	function isPrivateMapOperation(name:String):Bool {
		var dot = soleDot(name);
		return dot > 0 && isOuterPrivateMap(name.utf8Bytes().take(dot))
			&& MapEscapeAnalysis.MAP_OPERATIONS.contains(name.utf8Bytes().drop(dot + 1));
	}

	/** A property read runs its getter; plain field reads have no effect. */
	function readsProperty(name:String):Bool {
		var accessors = inference.getterDependencies(name);
		if (accessors == null)
			return true;
		for (accessor in accessors) {
			if (!inference.isCandidate(accessor))
				return false;
			dependencies.set(accessor, true);
		}
		return true;
	}

	function all(values:Array<AstExpression>):Bool {
		for (value in values)
			if (!expression(value))
				return false;
		return true;
	}

	/** The patterns of one case bind the same names (`SwitchCaseTyper`), all fresh locals of the case. */
	function bindCasePatterns(patterns:Array<AstExpression>):Void
		for (pattern in patterns)
			bindPattern(pattern);

	/** Pattern names are fresh locals; constructors and literals in patterns have no effect. */
	function bindPattern(pattern:AstExpression):Void {
		switch pattern {
			case Variable(name, _):
				declare(name);
			case Capture(name, inner, _):
				declare(name);
				bindPattern(inner);
			case Extractor(_, inner, _), IsType(inner, _, _):
				bindPattern(inner);
			case Call(_, arguments, _):
				for (argument in arguments)
					bindPattern(argument);
			case ArrayLiteral(values, _):
				for (value in values)
					bindPattern(value);
			case ObjectLiteral(fields, _):
				for (field in fields)
					bindPattern(field.value);
			case Or(left, right, _):
				bindPattern(left);
				bindPattern(right);
			default:
		}
	}

	function classNameOfType(type:Null<AstType>):Null<String>
		return inference.classNameOfType(type);

	/** Infer iterable shapes from literals, not from arbitrary constructor results. */
	function isIterableInitializer(initializer:AstExpression):Bool
		return switch initializer {
			case ArrayLiteral(_, _), MapLiteral(_, _), NewArray(_, _, _), NewMap(_, _, _): true;
			default: false;
		};

	/** A loop runs no user code when its iterable is a numeric range, a fresh array/map literal,
	 * or a value already known to be `Array<T>`/`Map<K, V>` - a local of that type, or one of the
	 * enclosing class's own fields declared with that type.
	 */
	function isPureIterable(iterable:AstExpression):Bool
		return switch iterable {
			case Range(_, _, _), ArrayLiteral(_, _), MapLiteral(_, _): true;
			case Variable(name, _): isIterableLocal(name);
			case Member(Variable("this", _), field, _): fieldIsIterable(field);
			default: false;
		};

	/** The known concrete class of `this`'s own field, when its declared type names one. */
	function fieldClassName(field:String):Null<String>
		return classNameOfType(inference.ownFieldType(ownerName, field));

	function fieldIsIterable(field:String):Bool
		return PurityWalker.isIterableType(inference.ownFieldType(ownerName,
			field));

	public function body(b:AstBody):Bool
		return columnarStatements(b, b.rootStart, b.rootCount);

	public function columnarStatements(b:AstBody, start:Int, count:Int):Bool {
		tables.enter();
		var ok = true;
		for (i in 0...count)
			if (!columnarStatement(b, b.poolAt(start + i))) {
				ok = false;
				break;
			}
		tables.leave();
		return ok;
	}

	function columnarStatement(b:AstBody, id:AstStmtId):Bool {
		return switch b.stmtKindAt(id) {
			case SAnnotatedStatement: columnarStatement(b, b.stmtArg1At(id));
			case SErrorStatement | SScopedDeclaration: false;
			case SUninitializedDeclaration:
				var name = b.strings[b.stmtArg0At(id)];
				var type = b.typeAt(b.stmtArg1At(id));
				declare(name, isNumericType(type), classNameOfType(type), isIterableType(type), isArrayType(type),
					(switch (type) {
						case StringType: true;
						default: false;
					}), isStringArrayType(type), isMapType(type));
				true;
			case SVarDeclaration:
				var name = b.strings[b.stmtArg0At(id)];
				var initId:AstExprId = b.stmtArg1At(id);
				var arg2 = b.stmtArg2At(id);
				var type:Null<AstType> = arg2 >= 0 ? null : b.typeAt(b.poolAt(~arg2));
				var pure = columnarExpression(b, initId);
				if (type == null || (switch (type) {
					case InferredType: true;
					default: false;
				}))
					declare(name, isNumericCol(b, initId), null, isIterableInitializerCol(b, initId),
					isArrayInitializerCol(b, initId), isStringReceiverCol(b, initId),
					isStringArrayInitializerCol(b, initId), isMapInitializerCol(b, initId));
				else
					declare(name, isNumericType(type), classNameOfType(type), isIterableType(type), isArrayType(type),
						(switch (type) {
							case StringType: true;
							default: false;
						}), isStringArrayType(type), isMapType(type));
				pure;
			case SAssignment:
				var name = b.strings[b.stmtArg0At(id)];
				var valId:AstExprId = b.stmtArg1At(id);
				if (freshReceiver != null && freshAssignment(name))
					freshFieldValueCol(b, valId);
				else {
					var field = setterField(name);
					if (field != null) {
						recordFieldStore(field);
						columnarExpression(b, valId);
					} else if (stores != null && !isLocal(name))
						dottedFieldStore(name) && columnarExpression(b, valId);
					else
						isLocal(name) && columnarExpression(b, valId);
				}
			case STemporaryDeclaration:
				var local = b.decodeTemporaryAt(b.stmtArg0At(id));
				var initId:AstExprId = b.stmtArg1At(id);
				var pure = columnarExpression(b, initId);
				declare(local.name, isNumericCol(b, initId), null, isIterableInitializerCol(b, initId),
					isArrayInitializerCol(b, initId), isStringReceiverCol(b, initId),
					isStringArrayInitializerCol(b, initId), isMapInitializerCol(b, initId));
				pure;
			case STemporaryAssignment:
				var local = b.decodeTemporaryAt(b.stmtArg0At(id));
				isLocal(local.name) && columnarExpression(b, b.stmtArg1At(id));
			case SDeclaredAssignment:
				isLocal(b.strings[b.stmtArg0At(id)]) && columnarExpression(b, b.stmtArg2At(id));
			case SIncrement:
				var name = b.strings[b.stmtArg0At(id)];
				increments(name);
				var field = setterField(name);
				if (field != null) {
					recordFieldStore(field);
					true;
				} else if (stores != null && !isLocal(name))
					dottedFieldStore(name);
				else
					isLocal(name);
			case SIndexAssignment:
				var targetId:AstExprId = b.stmtArg0At(id);
				var keyId:AstExprId = b.stmtArg1At(id);
				var valId:AstExprId = b.stmtArg2At(id);
				if (b.exprKindAt(targetId) == KVariable && isOuterPrivateMap(b.strings[b.exprArg0At(targetId)]))
					columnarExpression(b, keyId) && columnarExpression(b, valId);
				else if (isAsyncSlotCol(b, targetId))
					columnarExpression(b, valId);
				else if (stores != null) {
					recordIndexedStore();
					columnarExpression(b, targetId) && columnarExpression(b, keyId) && columnarExpression(b, valId);
				} else
					false;
			case SFieldAssignment:
				var objId:AstExprId = b.stmtArg0At(id);
				var field = b.strings[b.stmtArg1At(id)];
				var valId:AstExprId = b.stmtArg2At(id);
				if (b.exprKindAt(objId) == KVariable && b.strings[b.exprArg0At(objId)] == "this") {
					if (freshReceiver != null && inference.freshField(freshReceiver, field))
						freshFieldValueCol(b, valId);
					else if (setterField("this." + field) != null) {
						recordFieldStore(field);
						columnarExpression(b, valId);
					} else if (stores != null && !inference.mayHaveSetter(field)) {
						recordFieldStore(field);
						columnarExpression(b, objId) && columnarExpression(b, valId);
					} else
						false;
				} else if (stores != null && !inference.mayHaveSetter(field)) {
					recordFieldStore(field);
					columnarExpression(b, objId) && columnarExpression(b, valId);
				} else
					false;
			case SReturn | SThrow | SExpression:
				columnarExpression(b, b.stmtArg0At(id));
			case SReturnVoid | SBreak | SContinue:
				true;
			case SDefer:
				columnarStatements(b, b.stmtArg0At(id), b.stmtArg1At(id));
			case STry:
				if (!columnarStatements(b, b.stmtArg0At(id), b.stmtArg1At(id)))
					return false;
				var meta = b.stmtArg2At(id);
				if (meta >= 0) {
					var cStart = b.poolAt(meta), cCount = b.poolAt(meta + 1);
					var coldData = b.cold;
					var catchTable = coldData == null ? null : coldData.catches;
					if (catchTable != null)
						for (i in 0...cCount) {
							var c = catchTable[cStart + i];
							tables.enter();
							declare(b.strings[c.name]);
							var ok = columnarStatements(b, c.stmtsStart, c.stmtsCount);
							tables.leave();
							if (!ok)
								return false;
						}
				}
				true;
			case SIf:
				if (!columnarExpression(b, b.stmtArg0At(id)))
					return false;
				var arg2 = b.stmtArg2At(id);
				if (arg2 >= 0)
					columnarStatements(b, b.stmtArg1At(id), arg2);
				else {
					var meta = b.stmtArg1At(id);
					columnarStatements(b, b.poolAt(meta), b.poolAt(meta + 1))
						&& columnarStatements(b, b.poolAt(meta + 2), b.poolAt(meta + 3));
				}
			case SWhile | SDoWhile:
				columnarExpression(b, b.stmtArg0At(id)) && columnarStatements(b, b.stmtArg1At(id), b.stmtArg2At(id));
			case SForIn:
				var iterId:AstExprId = b.stmtArg0At(id);
				if (!isPureIterableCol(b, iterId) || !columnarExpression(b, iterId))
					return false;
				var meta = b.stmtArg1At(id);
				var keyName = b.strings[b.poolAt(meta)];
				var valNameId = b.poolAt(meta + 1);
				tables.enter();
				declare(keyName, true);
				if (valNameId >= 0)
					declare(b.strings[valNameId]);
				var ok = columnarStatements(b, b.poolAt(meta + 4), b.poolAt(meta + 5));
				tables.leave();
				ok;
			case SSwitch:
				dependencies.set(PurityInference.COMPARISON_OPERATORS, true);
				if (!columnarExpression(b, b.stmtArg0At(id)))
					return false;
				var meta = b.stmtArg1At(id);
				if (!columnarStatements(b, b.poolAt(meta + 2), b.poolAt(meta + 3)))
					return false;
				var cStart = b.poolAt(meta), cCount = b.poolAt(meta + 1);
				var coldData = b.cold;
				var caseTable = coldData == null ? null : coldData.switchCases;
				if (caseTable != null)
					for (i in 0...cCount) {
						var sc = caseTable[cStart + i];
						tables.enter();
						bindCasePatternsCol(b, sc.patternsStart, sc.patternsCount);
						var ok = (sc.guardExpr == AstExprId.NONE || columnarExpression(b, sc.guardExpr))
							&& columnarStatements(b, sc.stmtsStart, sc.stmtsCount);
						tables.leave();
						if (!ok)
							return false;
					}
				true;
		};
	}

	function allCol(b:AstBody, start:Int, count:Int):Bool {
		for (i in 0...count)
			if (!columnarExpression(b, b.poolAt(start + i)))
				return false;
		return true;
	}

	public function columnarExpressionPublic(b:AstBody, id:AstExprId):Bool
		return columnarExpression(b, id);

	function columnarExpression(b:AstBody, id:AstExprId):Bool {
		return switch b.exprKindAt(id) {
			case KAnnotatedExpression: columnarExpression(b, b.exprArg1At(id));
			case KIntegerLiteral | KHexBitsLiteral | KInt64Literal | KFloatLiteral | KQuantityLiteral
				| KStringLiteral | KBoolLiteral
				| KNullLiteral | KUnreachable | KEmptyExpression | KBreakExpression | KContinueExpression
				| KNativeLayoutQuery | KKeyPathLiteral | KNewMap | KDefaultArgument:
				true;
			case KLambda: freshReceiver == null;
			case KNew:
				var key = inference.freshConstructorKey(b.strings[b.exprArg0At(id)]);
				if (key == null || !allCol(b, b.exprArg1At(id), b.exprAuxAt(id)))
					return false;
				dependencies.set(key, true);
				true;
			case KErrorExpression | KClosureCall | KNewGeneric | KMapComprehension:
				false;
			case KTemporaryVariable: isLocal(b.decodeTemporaryAt(b.exprArg0At(id)).name);
			case KDeclaredVariable: isLocal(b.strings[b.exprArg0At(id)]);
			case KVariable:
				var name = b.strings[b.exprArg0At(id)];
				if (name == "this" && freshReceiver != null)
					false;
				else if (name.startsWith("this.")) {
					var parts = name.split("."), pure = true;
					for (index in 1...parts.length)
						if (!readsProperty(parts[index]))
							pure = false;
					pure;
				} else
					isLocal(name) || readsProperty(name);
			case KMember:
				var objId:AstExprId = b.exprArg0At(id);
				var name = b.strings[b.exprArg1At(id)];
				if (freshReceiver != null && b.exprKindAt(objId) == KVariable
					&& b.strings[b.exprArg0At(objId)] == "this")
					readsProperty(name);
				else if (name == "length" && (isStringReceiverCol(b, objId) || isArrayReceiverCol(b, objId)))
					columnarExpression(b, objId);
				else
					readsProperty(name) && columnarExpression(b, objId);
			case KTextOf:
				var valId:AstExprId = b.exprArg0At(id);
				if (!isNumericCol(b, valId) && !isStringReceiverCol(b, valId))
					dependencies.set(PurityInference.TO_STRING, true);
				columnarExpression(b, valId);
			case KAdd:
				var lId:AstExprId = b.exprArg0At(id), rId:AstExprId = b.exprArg1At(id);
				if ((!isNumericCol(b, lId) || !isNumericCol(b, rId))
					&& !(isStringReceiverCol(b, lId) && isStringReceiverCol(b, rId)))
					dependencies.set(PurityInference.TO_STRING, true);
				operatesCol(PurityInference.ARITHMETIC_OPERATORS, b, id);
			case KSub | KMul | KDiv | KMod | KBitAnd | KBitXor | KBitOr | KShiftLeft | KShiftRight
				| KUnsignedShiftRight:
				operatesCol(PurityInference.ARITHMETIC_OPERATORS, b, id);
			case KLess | KLessEqual | KGreater | KGreaterEqual | KEqual | KNotEqual:
				operatesCol(PurityInference.COMPARISON_OPERATORS, b, id);
			case KIndex:
				dependencies.set(PurityInference.INDEX_OPERATORS, true);
				columnarExpression(b, b.exprArg0At(id)) && columnarExpression(b, b.exprArg1At(id));
			case KNegate:
				if (!isNumericCol(b, b.exprArg0At(id)))
					dependencies.set(PurityInference.ARITHMETIC_OPERATORS, true);
				columnarExpression(b, b.exprArg0At(id));
			case KAnd | KOr | KRange | KExtractor:
				columnarExpression(b, b.exprArg0At(id)) && columnarExpression(b, b.exprArg1At(id));
			case KAwait: false;
			case KNot | KPropagate | KThrowExpression | KCast | KCheckType | KIsType | KSafeCast
				| KGenericCall
				| KSpread:
				columnarExpression(b, b.exprArg0At(id));
			case KNewArray | KCapture | KNamedArgument:
				columnarExpression(b, b.exprArg1At(id));
			case KConditional:
				columnarExpression(b, b.exprArg0At(id)) && columnarExpression(b, b.exprArg1At(id))
					&& columnarExpression(b, b.exprAuxAt(id));
			case KAssignmentValue:
				columnarStatement(b, b.exprArg0At(id));
			case KBlockExpression:
				tables.enter();
				var ok = true;
				var start = b.exprArg0At(id), count = b.exprArg1At(id);
				for (i in 0...count)
					if (!columnarStatement(b, b.poolAt(start + i))) {
						ok = false;
						break;
					}
				if (ok)
					ok = columnarExpression(b, b.exprAuxAt(id));
				tables.leave();
				ok;
			case KSwitchExpression:
				dependencies.set(PurityInference.COMPARISON_OPERATORS, true);
				if (!columnarExpression(b, b.exprArg0At(id)))
					return false;
				var def:AstExprId = b.exprArg1At(id);
				if (def != AstExprId.NONE && !columnarExpression(b, def))
					return false;
				var meta = b.exprAuxAt(id);
				if (meta >= 0) {
					var cStart = b.poolAt(meta), cCount = b.poolAt(meta + 1);
					var coldData = b.cold;
					var caseTable = coldData == null ? null : coldData.switchExprCases;
					if (caseTable != null)
						for (i in 0...cCount) {
							var sc = caseTable[cStart + i];
							tables.enter();
							bindCasePatternsCol(b, sc.patternsStart, sc.patternsCount);
							var ok = (sc.guardExpr == AstExprId.NONE || columnarExpression(b, sc.guardExpr))
								&& columnarExpression(b, sc.resultExpr);
							tables.leave();
							if (!ok)
								return false;
						}
				}
				true;
			case KObjectLiteral:
				var start = b.exprArg0At(id), count = b.exprArg1At(id);
				for (i in 0...count)
					if (!columnarExpression(b, b.poolAt(start + i * 3 + 1)))
						return false;
				true;
			case KObjectInitializer | KRecordUpdate: false;
			case KArrayLiteral:
				allCol(b, b.exprArg0At(id), b.exprArg1At(id));
			case KMapLiteral:
				var start = b.exprArg0At(id), count = b.exprArg1At(id);
				for (i in 0...count)
					if (!columnarExpression(b, b.poolAt(start + i * 3))
						|| !columnarExpression(b, b.poolAt(start + i * 3 + 1)))
						return false;
				true;
			case KArrayComprehension:
				var iterId:AstExprId = b.exprArg0At(id);
				if (!isPureIterableCol(b, iterId) || !columnarExpression(b, iterId))
					return false;
				var meta = b.exprAuxAt(id);
				var keyName = b.strings[b.poolAt(meta)];
				var valNameId = b.poolAt(meta + 1);
				var filterId:AstExprId = b.poolAt(meta + 2);
				tables.enter();
				declare(keyName);
				if (valNameId >= 0)
					declare(b.strings[valNameId]);
				var ok = (filterId == AstExprId.NONE || columnarExpression(b, filterId))
					&& columnarExpression(b, b.exprArg1At(id));
				tables.leave();
				ok;
			case KCall:
				var name = b.strings[b.exprArg0At(id)];
				var start = b.exprArg1At(id), aux = b.exprAuxAt(id);
				var count = aux >= 0 ? (aux >>> 1) : b.poolAt(~aux);
				if (isMapReadCall(name) || isStringCall(name) || isStringArrayJoinCall(name))
					allCol(b, start, count);
				else if (stores != null && isArrayStorageCall(name)) {
					storesIndexed();
					allCol(b, start, count);
				} else if (isPrivateMapOperation(name))
					allCol(b, start, count);
				else if (name == "super" && freshReceiver != null) {
					var key = inference.freshBaseKey(freshReceiver);
					if (key == null || !allCol(b, start, count))
						false;
					else {
						dependencies.set(key, true);
						true;
					}
				} else {
					if (!allCol(b, start, count))
						false;
					else if (!isLocal(name) && inference.isConstructor(name))
						true;
					else {
						var key = isLocal(name) ? null : inference.resolveCallWithOwner(name, ownerName);
						if (key == null || !inference.isCandidate(key))
							false;
						else {
							dependencies.set(key, true);
							true;
						}
					}
				}
			case KMethodCall:
				var objId:AstExprId = b.exprArg0At(id);
				var name = b.strings[b.exprArg1At(id)];
				var meta = b.exprAuxAt(id);
				var argStart = meta < 0 ? 0 : b.poolAt(meta);
				var argCount = meta < 0 ? 0 : b.poolAt(meta + 1);
				if (b.exprKindAt(objId) == KVariable && isOuterPrivateMap(b.strings[b.exprArg0At(objId)])
					&& MapEscapeAnalysis.MAP_OPERATIONS.indexOf(name) >= 0)
					allCol(b, argStart, argCount);
				else if (name == "push" && isAsyncSlotCol(b, objId))
					allCol(b, argStart, argCount);
				else if (isMapReadOperation(name) && isMapReceiverCol(b, objId))
					columnarExpression(b, objId) && allCol(b, argStart, argCount);
				else if ((isStringOperation(name) && isStringReceiverCol(b, objId))
					|| (name == "join" && isStringArrayReceiverCol(b, objId)))
					columnarExpression(b, objId) && allCol(b, argStart, argCount);
				else if (stores != null && isArrayStorageOperation(name) && isArrayReceiverCol(b, objId)) {
					storesIndexed();
					columnarExpression(b, objId) && allCol(b, argStart, argCount);
				} else if (freshReceiver != null && b.exprKindAt(objId) == KVariable
					&& b.strings[b.exprArg0At(objId)] == "this")
					false;
				else {
					var key:Null<String> = switch b.exprKindAt(objId) {
						case KVariable:
							var vname = b.strings[b.exprArg0At(objId)];
							if (vname == "this") inference.resolveOwnMethodWithOwner(name, ownerName);
							else if (!isLocal(vname)) inference.resolveStaticWithOwner(vname, name, ownerName);
							else {
								var localClass = classNameOfLocal(vname);
								localClass != null ? inference.resolveInstance(localClass, name) : null;
							}
						case KMember:
							var innerObj:AstExprId = b.exprArg0At(objId);
							var field = b.strings[b.exprArg1At(objId)];
							var fieldClass = (b.exprKindAt(innerObj) == KVariable
								&& b.strings[b.exprArg0At(innerObj)] == "this") ? fieldClassName(field) : null;
							if (fieldClass != null && readsProperty(field))
								inference.resolveInstance(fieldClass, name);
							else null;
						default: null;
					};
					if (key != null && !inference.isCandidate(key))
						key = null;
					if (key == null || !allCol(b, argStart, argCount))
						false;
					else {
						dependencies.set(key, true);
						true;
					}
				}
			case KPostfixIncrement:
				var targetId:AstExprId = b.exprArg0At(id);
				switch b.exprKindAt(targetId) {
					case KVariable:
						var name = b.strings[b.exprArg0At(targetId)];
						increments(name);
						var field = setterField(name);
						if (field != null) {
							recordFieldStore(field);
							true;
						} else if (stores != null && !isLocal(name))
							dottedFieldStore(name);
						else
							isLocal(name);
					case KMember:
						var field = b.strings[b.exprArg1At(targetId)];
						if (stores != null && !inference.mayHaveSetter(field)) {
							recordFieldStore(field);
							columnarExpression(b, b.exprArg0At(targetId));
						} else
							false;
					case KIndex: isAsyncSlotCol(b, b.exprArg0At(targetId));
					default: false;
				}
		};
	}

	/**
	 * Whether `id` is the slot of a lifted `async` local (`AsyncLowerer`), so that a store to its element assigns that local: a
	 * loop's are known apart (`AsyncPlan.slotsWrittenBy`). Only a body's stores are asked about within one.
	 */
	function isAsyncSlotCol(b:AstBody, id:AstExprId):Bool
		return stores != null && b.exprKindAt(id) == KTemporaryVariable
			&& b.decodeTemporaryAt(b.exprArg0At(id)).asyncSlot != null;

	function isNumericCol(b:AstBody, id:AstExprId):Bool
		return switch b.exprKindAt(id) {
			case KIntegerLiteral | KHexBitsLiteral | KInt64Literal | KFloatLiteral | KQuantityLiteral: true;
			case KVariable: isNumericLocal(b.strings[b.exprArg0At(id)]);
			case KAdd | KSub | KMul | KDiv | KMod: isNumericCol(b, b.exprArg0At(id))
				&& isNumericCol(b, b.exprArg1At(id));
			case KNegate: isNumericCol(b, b.exprArg0At(id));
			case KConditional: isNumericCol(b, b.exprArg1At(id)) && isNumericCol(b, b.exprAuxAt(id));
			case KMember:
				var objId:AstExprId = b.exprArg0At(id);
				b.strings[b.exprArg1At(id)] == "length"
					&& (isStringReceiverCol(b, objId) || isArrayReceiverCol(b, objId));
			case KMethodCall:
				var name = b.strings[b.exprArg1At(id)];
				(name == "indexOf" || name == "lastIndexOf") && isStringReceiverCol(b, b.exprArg0At(id));
			case KCall:
				var name = b.strings[b.exprArg0At(id)];
				var dot = soleDot(name);
				var isStringIndex = dot > 0 && {
					var method = name.utf8Bytes().drop(dot + 1);
					(method == "indexOf" || method == "lastIndexOf") && isStringName(name.utf8Bytes().take(dot));
				};
				isStringIndex
					|| (!isLocal(name) && !inference.isConstructor(name)
					&& inference.callReturnsNumber(name, functionName));
			default: false;
		};

	function isMapReceiverCol(b:AstBody, id:AstExprId):Bool
		return switch b.exprKindAt(id) {
			case KVariable:
				var name = b.strings[b.exprArg0At(id)];
				var fact = localFact(name);
				fact == null ? isMapType(inference.ownFieldType(ownerName, name))
					&& readsProperty(name) : fact.map;
			case KMember:
				var objId:AstExprId = b.exprArg0At(id);
				var name = b.strings[b.exprArg1At(id)];
				b.exprKindAt(objId) == KVariable && b.strings[b.exprArg0At(objId)] == "this"
					&& isMapType(inference.ownFieldType(ownerName, name))
					&& readsProperty(name);
			default: false;
		};

	function isMapInitializerCol(b:AstBody, id:AstExprId):Bool
		return switch b.exprKindAt(id) {
			case KMapLiteral:
				var start = b.exprArg0At(id), count = b.exprArg1At(id);
				var primitive = count > 0;
				for (i in 0...count)
					switch b.exprKindAt(b.poolAt(start + i * 3)) {
						case KStringLiteral | KIntegerLiteral | KHexBitsLiteral:
						default: primitive = false;
					}
				primitive;
			default: isMapReceiverCol(b, id);
		};

	function isStringReceiverCol(b:AstBody, id:AstExprId):Bool
		return switch b.exprKindAt(id) {
			case KStringLiteral: true;
			case KVariable:
				var name = b.strings[b.exprArg0At(id)];
				var fact = localFact(name);
				fact == null
					? (switch (inference.ownFieldType(ownerName, name)) {
						case StringType: true;
						default: false;
					}) : fact.string;
			case KMember:
				var objId:AstExprId = b.exprArg0At(id);
				b.exprKindAt(objId) == KVariable && b.strings[b.exprArg0At(objId)] == "this"
					&& (switch (inference.ownFieldType(ownerName,
					b.strings[b.exprArg1At(id)])) {
						case StringType: true;
						default: false;
					});
			case KConditional: isStringReceiverCol(b, b.exprArg1At(id)) && isStringReceiverCol(b, b.exprAuxAt(id));
			case KAdd: isStringReceiverCol(b, b.exprArg0At(id)) && isStringReceiverCol(b, b.exprArg1At(id));
			case KMethodCall:
				var name = b.strings[b.exprArg1At(id)];
				var recvId:AstExprId = b.exprArg0At(id);
				(stringResult(name) && isStringReceiverCol(b, recvId))
					|| (name == "join" && isStringArrayReceiverCol(b, recvId));
			case KCall:
				var name = b.strings[b.exprArg0At(id)];
				var dot = soleDot(name);
				dot > 0 && stringResult(name.utf8Bytes().drop(dot + 1)) && isStringName(name.utf8Bytes().take(dot));
			default: false;
		};

	function isStringArrayReceiverCol(b:AstBody, id:AstExprId):Bool
		return switch b.exprKindAt(id) {
			case KVariable:
				var name = b.strings[b.exprArg0At(id)];
				var fact = localFact(name);
				fact == null ? isStringArrayType(inference.ownFieldType(ownerName, name)) : fact.stringArray;
			case KMember:
				var objId:AstExprId = b.exprArg0At(id);
				b.exprKindAt(objId) == KVariable && b.strings[b.exprArg0At(objId)] == "this"
					&& isStringArrayType(inference.ownFieldType(ownerName, b.strings[b.exprArg1At(id)]));
			default: false;
		};

	function isStringArrayInitializerCol(b:AstBody, id:AstExprId):Bool
		return switch b.exprKindAt(id) {
			case KArrayLiteral:
				var start = b.exprArg0At(id), count = b.exprArg1At(id);
				var strings = count > 0;
				for (i in 0...count)
					if (!isStringReceiverCol(b, b.poolAt(start + i)))
						strings = false;
				strings;
			default: isStringArrayReceiverCol(b, id);
		};

	function isArrayReceiverCol(b:AstBody, id:AstExprId):Bool
		return switch b.exprKindAt(id) {
			case KVariable:
				var name = b.strings[b.exprArg0At(id)];
				var fact = localFact(name);
				fact == null
					? isArrayType(inference.ownFieldType(ownerName, name))
					&& readsProperty(name) : fact.array;
			case KMember:
				var objId:AstExprId = b.exprArg0At(id);
				var field = b.strings[b.exprArg1At(id)];
				b.exprKindAt(objId) == KVariable && b.strings[b.exprArg0At(objId)] == "this"
					&& isArrayType(inference.ownFieldType(ownerName, field))
					&& readsProperty(field);
			case KTemporaryVariable: isAsyncSlotCol(b, id);
			default: false;
		};

	function isArrayInitializerCol(b:AstBody, id:AstExprId):Bool
		return switch b.exprKindAt(id) {
			case KArrayLiteral | KNewArray | KArrayComprehension: true;
			case KVariable:
				var fact = localFact(b.strings[b.exprArg0At(id)]);
				fact != null && fact.array;
			default: false;
		};

	function bindCasePatternsCol(b:AstBody, start:Int, count:Int):Void
		for (i in 0...count)
			bindPatternCol(b, b.poolAt(start + i));

	function bindPatternCol(b:AstBody, id:AstExprId):Void {
		switch b.exprKindAt(id) {
			case KVariable:
				declare(b.strings[b.exprArg0At(id)]);
			case KCapture:
				declare(b.strings[b.exprArg0At(id)]);
				bindPatternCol(b, b.exprArg1At(id));
			case KExtractor:
				bindPatternCol(b, b.exprArg1At(id));
			case KIsType:
				bindPatternCol(b, b.exprArg0At(id));
			case KCall:
				var start = b.exprArg1At(id), aux = b.exprAuxAt(id);
				var count = aux >= 0 ? (aux >>> 1) : b.poolAt(~aux);
				for (i in 0...count)
					bindPatternCol(b, b.poolAt(start + i));
			case KArrayLiteral:
				var start = b.exprArg0At(id), count = b.exprArg1At(id);
				for (i in 0...count)
					bindPatternCol(b, b.poolAt(start + i));
			case KObjectLiteral:
				var start = b.exprArg0At(id), count = b.exprArg1At(id);
				for (i in 0...count)
					bindPatternCol(b, b.poolAt(start + i * 3 + 1));
			case KOr:
				bindPatternCol(b, b.exprArg0At(id));
				bindPatternCol(b, b.exprArg1At(id));
			default:
		}
	}

	function isIterableInitializerCol(b:AstBody, id:AstExprId):Bool
		return switch b.exprKindAt(id) {
			case KArrayLiteral | KMapLiteral | KNewArray | KNewMap: true;
			default: false;
		};

	function isPureIterableCol(b:AstBody, id:AstExprId):Bool
		return switch b.exprKindAt(id) {
			case KRange | KArrayLiteral | KMapLiteral: true;
			case KVariable: isIterableLocal(b.strings[b.exprArg0At(id)]);
			case KMember:
				var objId:AstExprId = b.exprArg0At(id);
				b.exprKindAt(objId) == KVariable && b.strings[b.exprArg0At(objId)] == "this"
					&& fieldIsIterable(b.strings[b.exprArg1At(id)]);
			default: false;
		};
}
