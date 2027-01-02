package compiler.semantic;

import compiler.types.analysis.GenericOwnerMembers;
import compiler.query.ComputedQueryKind;
import compiler.query.QueryDatabase;
import compiler.query.QueryDatabase.QuerySnapshotSection;
import compiler.query.QueryStore.QueryKeyIdentity;
import compiler.query.QueryStore.QueryStoreLoad;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;
import compiler.core.IntColumn;
import compiler.core.WideDigest;
import compiler.query.WrittenQueryKind;
import compiler.syntax.CanonicalDigest;
import compiler.syntax.CanonicalDigest.PositionsCount;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.syntax.Ast;

/** A module's canonical declarations, as `SemanticAssembly` keeps them (`CanonicalModule`). */
typedef CanonicalContribution = {
	final aliases:Array<AstTypeAlias>;
	final enums:Array<AstEnum>;
	final abstracts:Array<AstAbstract>;
	final interfaces:Array<AstInterface>;
	final classes:Array<AstClass>;

	/** Every function of the module by its canonical name: module functions, and class and abstract methods. */
	final functions:Array<AstFunction>;
}

/** What `DeclarationPrints.update` gives: the module's new prints, and whether a fact other than a body's changed. */
typedef PrintsUpdate = {
	final prints:ModulePrints;
	final changed:Bool;

	/**
	 * Whether more changed than functions added or given another signature: a declaration is gone, or one that is no function names
	 * other things. The demand walk (`DemandedBodies`) follows the functions an edit changed and compares what each names with
	 * what it named, so only such a change can move what the program reaches of a library without the walk seeing it.
	 */
	final beyondFunctions:Bool;

	/** The functions the module declares and did not: those a walk that keeps its result knows no edge to. Empty for a new module. */
	final addedFunctions:Array<String>;
}

/**
 * The prints of a module's declarations (`DeclarationPrints`): for each fact they make, the 128-bit digest of its canonical form,
 * so that the module's next declarations are compared with these and not with the trees they were made from. An entry is keyed
 * by its fact's id and a slot: the fact itself, a print that only moves kinds (`DeclarationFacts.KIND_*`), and the text of a
 * body or an initializer, which lets an unchanged one keep its print without a walk. Keys are sorted. Never changed once made: a
 * module's next prints are another object (`ModulePrintTables`).
 */
class ModulePrints {
	public static final EMPTY = new ModulePrints(new IntColumn(), new IntColumn(), new IntColumn());

	public final keys:IntColumn;

	/** Per entry, the kinds its change moves and, for a type's shape, the kind of declaration it is. */
	public final tags:IntColumn;

	/** Four per entry: its digest. */
	public final lanes:IntColumn;

	/** Holds the columns themselves, which nothing else changes from here on. */
	public function new(keys:IntColumn, tags:IntColumn, lanes:IntColumn) {
		this.keys = keys;
		this.tags = tags;
		this.lanes = lanes;
	}

	/** Moves the entries out of the heap when a waiting server does so (`compiler.core.ColdArena`). */
	public function keepCold():Void {
		keys.keepCold();
		tags.keepCold();
		lanes.keepCold();
	}

	/** Whether `other` holds the same entries. */
	public function same(other:ModulePrints):Bool
		return sameInts(keys, other.keys) && sameInts(tags, other.tags) && sameInts(lanes, other.lanes);

	static function sameInts(left:IntColumn, right:IntColumn):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	/** The entry of `key`, or -1 for none. */
	public function find(key:Int):Int {
		var low = 0, high = keys.length - 1;
		while (low <= high) {
			var middle = (low + high) >>> 1, found = keys[middle];
			if (found == key)
				return middle;
			if (found < key)
				low = middle + 1;
			else
				high = middle - 1;
		}
		return -1;
	}

	/** Whether entry `entry` has the digest that starts at `lanes[at]` of `other`. */
	public inline function sameLanes(entry:Int, other:IntColumn, at:Int):Bool
		return lanes[entry * 4] == other[at] && lanes[entry * 4 + 1] == other[at + 1]
			&& lanes[entry * 4 + 2] == other[at + 2] && lanes[entry * 4 + 3] == other[at + 3];

	/** Whether entry `entry` has the digest `digest` last finished. */
	public inline function sameDigest(entry:Int, digest:WideDigest):Bool
		return lanes[entry * 4] == digest.first && lanes[entry * 4 + 1] == digest.second
			&& lanes[entry * 4 + 2] == digest.third && lanes[entry * 4 + 3] == digest.fourth;

	/** Writes the entries to a store: a key names its fact by the fact's id, which the facts' section of the segment lists. */
	public static function write(prints:ModulePrints, output:QueryStoreWriter):Void {
		output.count(prints.keys.length);
		output.column(prints.keys, 0, prints.keys.length);
		output.column(prints.tags, 0, prints.tags.length);
		output.column(prints.lanes, 0, prints.lanes.length);
	}

	/**
	 * Reads entries `write` wrote, each key's fact as this process numbers it (`QueryStoreLoad.read`: the facts are the database's
	 * first kind, so a fact's id is its read), sorted again when the facts have other ids here; null when a fact is not in this
	 * process, as the module's declarations are then taken as new.
	 */
	public static function read(input:QueryStoreReader, load:QueryStoreLoad,
			?facts:DeclarationFacts):Null<ModulePrints> {
		var header = input.int(), named = header < 0, count = named ? ~header : header;
		if ((named && facts == null) || count > (compiler.query.QueryKind.QueryRead.KEY_MASK + 1) * 4)
			throw new compiler.core.InternalError("invalid declaration print count");
		var keys:Array<Int> = [], tags:Array<Int> = [], known = true, sorted = true, previous = -1;
		tags.resize(count);
		keys.resize(count);
		for (entry in 0...count) {
			var saved = input.int(), fact:Int;
			if (named && facts != null) {
				var aspect = (saved >>> 2) & 255;
				if (aspect >= DeclarationFacts.ASPECT_COUNT)
					throw new compiler.core.InternalError("invalid declaration print aspect");
				fact = facts.id(cast aspect, input.text());
				tags[entry] = saved >>> 10;
			} else
				fact = load.read(saved >> 2);
			if (fact < 0)
				known = false;
			var key = fact * 4 + (saved & 3);
			if (key < previous)
				sorted = false;
			previous = key;
			keys[entry] = key;
		}
		var lanes:Array<Int> = [];
		if (!named)
			for (entry in 0...count)
				tags[entry] = input.int();
		lanes.resize(count * 4);
		for (lane in 0...count * 4)
			lanes[lane] = input.int();
		if (!known)
			return null;
		if (sorted)
			return new ModulePrints(IntColumn.of(keys), IntColumn.of(tags), IntColumn.of(lanes));
		var order = [for (entry in 0...count) entry];
		order.sort((left, right) -> keys[left] - keys[right]);
		return new ModulePrints(IntColumn.of([for (entry in order) keys[entry]]),
			IntColumn.of([for (entry in order) tags[entry]]),
			IntColumn.of([for (entry in order) for (lane in 0...4) lanes[entry * 4 + lane]]));
	}
}

/**
 * The prints each module's declarations last gave their facts (`ModulePrints`), by module: a written kind of the session's database
 * (`WrittenQueryKind`), registered beside the facts (`DeclarationFacts.prints`), paired with a derived `ComputedQueryKind`
 * (`derived`) whose reads tie each module's prints to its `CanonicalModule` and source input. A build sets the prints of the
 * modules whose declarations it printed (`DeclarationPrints.update`) in its transaction, which the database commits when the build
 * is taken and undoes when the session returns to a state before it: rollback automatically restores `kind` and drops any
 * `derived` memos written after the commit, so the next build re-derives prints (and re-applies `DeclarationFacts` dependencies)
 * only for modules touched by the abandoned build. A store keeps the prints set or removed since its last segment, by module name,
 * and a restarted session takes them back as it first reads them, as it does the facts.
 */
class ModulePrintTables {
	final kind:WrittenQueryKind<ModulePrints>;

	/** External declarations observed when a unit was captured. Only canonicalization may compare
	 * against these prints. They do not establish module membership or ownership. */
	final validation:WrittenQueryKind<ModulePrints>;

	/**
	 * By module, the revision of the build it left the program at while the session keeps it (`park`), with its prints: a written
	 * kind beside them, in the same transactions and stores.
	 */
	final parked:WrittenQueryKind<Int>;

	/**
	 * Derived memo of each module's current prints, keyed by module id and reading `canonicalModules` + `moduleInputs`.
	 * `ofState = true` ensures rollback automatically drops entries modified by an untaken build.
	 */
	final derived:ComputedQueryKind<ModulePrints>;

	final moduleIds:Map<String, Int> = [];
	final moduleNames:Array<String> = [];

	final database:QueryDatabase;
	final facts:DeclarationFacts;

	/** The table of `database`, which registers it after the facts (`register`): the facts are the database's first kind. */
	public function new(database:QueryDatabase, facts:DeclarationFacts) {
		this.facts = facts;
		this.database = database;
		var moduleIds = this.moduleIds, moduleNames = this.moduleNames;
		function table(name:String, ?external:DeclarationFacts):WrittenQueryKind<ModulePrints>
			return new WrittenQueryKind<ModulePrints>(name).persistAs(database,
				QueryKeyIdentity.byName(id -> moduleNames[id], name -> internModule(moduleIds, moduleNames, name)),
				ModulePrints.write, (input, load) -> ModulePrints.read(input, load, external));
		kind = table("prints");
		validation = table("validation-prints", facts);
		parked = new WrittenQueryKind<Int>("parked-prints").persistAs(database,
			QueryKeyIdentity.byName(id -> moduleNames[id], name -> internModule(moduleIds, moduleNames, name)),
			(revision, output) -> output.int(revision), (input, _) -> input.int());
		derived = new ComputedQueryKind<ModulePrints>("derived-prints", (left, right) -> left.same(right), null,
			id -> moduleNames[id], true);
	}

	public function register():Void {
		database.register(kind, Decides);
		database.register(parked, Decides);
		database.register(validation, Decides);
		database.register(derived, Decides);
	}

	/** Both sections project the live table. Never propagate an unverified hint into a new unit. */
	public function snapshotModules(@:escaping include:(String) -> Bool):QuerySnapshotSection
		return {kind: kind, write: output -> kind.writeSnapshot(output, id -> include(moduleNames[id]))};

	public function snapshotValidation(@:escaping include:(String) -> Bool):QuerySnapshotSection
		return {
			kind: validation,
			write: output -> kind.writeSnapshot(output, id -> include(moduleNames[id]), writeValidation)
		};

	/** Negative count distinguishes named validation entries from older indexed prints.
	 * A string table reference and one word (tag, eight-bit aspect, two-bit slot) replace
	 * the key, tag and separate fact identity. Keep all four digest lanes. */
	function writeValidation(prints:ModulePrints, output:QueryStoreWriter):Void {
		output.int(~prints.keys.length);
		for (i in 0...prints.keys.length) {
			var key = prints.keys[i], id = key >> 2, tag = prints.tags[i];
			if (tag >>> 22 != 0)
				throw new compiler.core.InternalError("declaration print tag out of range");
			output.int((tag << 10) | ((facts.aspect(id):Int) << 2) | (key & 3));
			output.text(facts.name(id));
		}
		output.column(prints.lanes, 0, prints.lanes.length);
	}

	/** Owned prints use the segment's numbered keys. External comparisons have their own names. */
	public function visitKeys(include:(String) -> Bool, visit:(Int) -> Void):Void {
		for (id in 0...moduleNames.length)
			if (include(moduleNames[id])) {
				var held = kind.value(id);
				if (held != null)
					for (key in held.keys)
						visit(key >> 2);
			}
	}

	/** Moves the prints out of the heap when a waiting server does so (`ModulePrints.keepCold`). */
	public function keepCold():Void
		for (table in [kind, validation])
			table.eachValue(held -> held.keepCold());

	/** The fact of every print the tables hold, the modules' own and those only compared with. */
	public function visitAllKeys(visit:(Int) -> Void):Void
		for (table in [kind, validation])
			table.eachValue(held -> for (key in held.keys) visit(key >> 2));

	/** Compare eager source against its previous declarations without treating it as restored. */
	public function validationOf(module:String):Null<ModulePrints>
		return validation.value(idOf(module));

	static function internModule(moduleIds:Map<String, Int>, moduleNames:Array<String>, name:String):Int {
		var known = moduleIds.get(name);
		if (known != null)
			return known;
		var made = moduleNames.length;
		moduleIds.set(name, made);
		moduleNames.push(name);
		return made;
	}

	inline function idOf(module:String):Int
		return internModule(moduleIds, moduleNames, module);

	/** The prints module `module`'s declarations last gave their facts, or null when it has none: its declarations are new. */
	public function of(module:String):Null<ModulePrints>
		return kind.value(idOf(module));

	/**
	 * Sets the prints module `module`'s declarations give their facts now, whose dependencies the facts hold, in the build's
	 * transaction, and records them in `derived` with `reads` (its `canonicalModules` and source input reads). Prints made again
	 * to what they were keep the object the table holds, so a store's segment holds nothing new.
	 */
	public function set(module:String, prints:ModulePrints, ?reads:Array<Int>):Void {
		var id = idOf(module), before = kind.value(id);
		if (validation.value(id) != null)
			validation.write(id, null);
		if (before == null || !before.same(prints))
			kind.write(id, prints);
		derived.put(database, id, kind.value(id) ?? prints, reads);
	}

	/** Records already-current persisted prints in `derived` with `reads` without rewriting `kind`. */
	public function recordDerived(module:String, prints:ModulePrints, ?reads:Array<Int>):Void
		derived.put(database, idOf(module), prints, reads);

	/** Whether `derived` holds a current memo for `module` whose reads (`canonicalModules` + source) have not changed. */
	public function isDerivedCurrent(module:String):Bool {
		var slot = derived.slotOf(idOf(module));
		return slot >= 0 && derived.current(database, slot);
	}

	/**
	 * Whether `kind` holds prints for `module` whose `derived` memo was dropped by rollback or invalidated by a read change.
	 * Derived directly from `QueryDatabase` without a separate `applied` table.
	 */
	public function stale(module:String):Bool
		return kind.value(idOf(module)) != null && !isDerivedCurrent(module);

	/** Removes the prints of a module that left the session, in the build's transaction: when it comes back, its declarations are new. */
	public function remove(module:String):Void {
		var id = idOf(module);
		kind.write(id, null);
		validation.write(id, null);
		parked.write(id, null);
		derived.put(database, id, ModulePrints.EMPTY);
	}

	/**
	 * Keeps the prints of module `module`, which left the program at the build that started at `revision` while the session keeps it,
	 * for when it comes back (`returned`).
	 */
	public function park(module:String, revision:Int):Void
		parked.write(idOf(module), revision);

	/**
	 * For module `module` back in the program, the revision of the build it left at (`park`), no longer kept; null for a module that
	 * did not leave so.
	 */
	public function returned(module:String):Null<Int> {
		var id = idOf(module), revision = parked.value(id);
		if (revision != null)
			parked.write(id, null);
		return revision;
	}

	/** Drops every module's prints, for a compile that keeps no session. */
	public function clear():Void {
		kind.clear();
		validation.clear();
		parked.clear();
		derived.clear();
	}
}

/**
 * Moves the facts of a module's declarations whose canonical form changed (`DeclarationFacts`), from the prints the module's
 * declarations had (`ModulePrints`) to those they have now, and names what each fact goes through: the shapes of the types its
 * declaration names. A fact a declaration added or removed changes too, and so does the fact of every declaration of its kind
 * (`FactAspect.Kind`). Only a class has members apart from its shape: for every other kind, the two facts change together.
 */
class DeclarationPrints {
	/** What a signature leaves out: its body, and its default values, which are digested with their positions. */
	static final SIGNATURE_PARTS = ["statements", "defaultValue"];

	/** What a class's members leave out: bodies and initializers, which are facts of their own. */
	static final MEMBER_PARTS = ["statements", "initializer"];

	/** What a class's shape leaves out: its members. */
	static final CLASS_SHAPE_PARTS = ["fields", "methods"];

	/** What an interface's shape leaves out: its default methods' bodies, facts of their own (`Interface.method`). */
	static final INTERFACE_SHAPE_PARTS = ["statements"];

	/** What an abstract's shape leaves out: method bodies, and its values, which are digested with their positions. */
	static final ABSTRACT_SHAPE_PARTS = ["statements", "values"];

	/** What an enum's shape leaves out: its constructors and methods. */
	static final ENUM_SHAPE_PARTS = ["cases", "methods"];

	/** What an enum's wire shape leaves out: its methods. */
	static final ENUM_WIRE_PARTS = ["methods"];

	/** The kind of every function, read by code that searches the signature table. */
	public static inline final KIND_FUNCTIONS = "functions";

	/** The kinds an entry's tag names, by bit (the sets of every declaration of a kind, `FactAspect.Kind`). */
	static final KINDS = [
		DeclarationFacts.KIND_CLASSES, DeclarationFacts.KIND_ENUMS, DeclarationFacts.KIND_ABSTRACTS,
		DeclarationFacts.KIND_ENUM_ABSTRACTS, DeclarationFacts.KIND_INTERFACES, DeclarationFacts.KIND_ALIASES,
		DeclarationFacts.KIND_ACCESSORS, KIND_FUNCTIONS
	];

	static inline final CLASSES = 1;
	static inline final ENUMS = 2;
	static inline final ABSTRACTS = 4;
	static inline final ENUM_ABSTRACTS = 8;
	static inline final INTERFACES = 16;
	static inline final ALIASES = 32;
	static inline final ACCESSORS = 64;
	static inline final FUNCTIONS = 128;
	// The next bits are already used by body tags in stored prints.
	static inline final ENUM_SHAPES = 2048;
	static inline final KIND_MASK = 255 | ENUM_SHAPES | EXTENDED_ALIASES;

	/**
	 * A body entry's tag bit: the function leaves its signature, in part, to its body (`AstFunctions.leavesSignatureToInference`),
	 * so a change of the body is one of a declaration too (`DeclarationFacts.declarationsChangedAt`).
	 */
	static inline final SIGNATURE_SOURCE = 512;

	/**
	 * A body entry's tag bit: an instance method of a generic class (or a default of a generic interface, which such a class is
	 * given), whose body deciding a generic owner walks for the generic enums the class holds (`TypeRepresentation.genericOwner`),
	 * so a change of the body may change which owners types resolve to (`DeclarationFacts.ownerBodyChanged`).
	 */
	static inline final OWNER_BODY = 1024;

	/** A signature entry's tag bit: the function is the program's whatever calls it (`DemandedBodies.kept`). */
	static inline final KEPT = 4096;

	/** The kind of a typedef with `@:using` (`DeclarationFacts.KIND_EXTENDED_ALIASES`). */
	static inline final EXTENDED_ALIASES = 8192;

	/** The entry of the fact itself. */
	static inline final FACT = 0;

	/** A print whose change moves only its kinds: which fields have accessors, or which functions are setters. */
	static inline final KINDS_ONLY = 1;

	/** An initializer's print without its positions, which moves nothing: text above the initializer moves its fact and not this. */
	static inline final UNPLACED = 1;

	/** The text of a body or an initializer at its line (and offset, for a generic function's body), which moves nothing. */
	static inline final TEXT = 3;

	final facts:DeclarationFacts;
	final before:ModulePrints;

	/** The facts a `draft` names until `commit` gives them ids; null where they have them as they are named. */
	var drafted:Null<DraftFacts>;

	/**
	 * Whether everything a body's canonical form is made from but its own text is the same as before: the names every module
	 * sees, and the module's imports and declarations. A body whose text and position are the same is then the same.
	 */
	final sameScope:Bool;

	final digest = new WideDigest();
	final canonical:CanonicalDigest;
	// Scratch for one function. Keep parameter flags before types in the persisted print.
	final representationTypes:Array<AstType> = [];

	final keys = new IntColumn();
	final tags = new IntColumn();
	final lanes = new IntColumn();

	var changedKinds = 0;

	/** Whether a fact other than a body's or a file's text changed. */
	var declarationsChanged = false;

	/** Whether more changed than functions (`PrintsUpdate.beyondFunctions`). */
	var beyondFunctions = false;

	/** The functions new to the module (`PrintsUpdate.addedFunctions`). */
	final addedFunctions:Array<String> = [];

	/** The instance methods of the module's generic classes, by canonical name, whose bodies are `OWNER_BODY`s; null for none. */
	var ownerMethods:Null<Map<String, Bool>> = null;

	/**
	 * Every instance method of the module's generic classes, by canonical name; null for none. An owner specialization types each
	 * of them, the `ownerMethods` or not, and its IR names their columns (`PositionsCount.RelativeOffsets`).
	 */
	var specializedMethods:Null<Map<String, Bool>> = null;

	/** The members of the module's abstracts, by canonical name, each call of which is typed as a specialization; null for none. */
	var abstractMembers:Null<Map<String, Bool>> = null;

	final syntaxResolutions:Null<compiler.types.typing.SyntaxResolutions>;

	function new(facts:DeclarationFacts, before:ModulePrints, sameScope:Bool,
			?syntaxResolutions:compiler.types.typing.SyntaxResolutions, ?drafted:DraftFacts) {
		this.drafted = drafted;
		this.syntaxResolutions = syntaxResolutions;
		this.facts = facts;
		this.before = before;
		this.sameScope = sameScope;
		canonical = new CanonicalDigest(digest);
	}

	/**
	 * Moves the facts whose prints differ between `before` (null for a module whose declarations are all new) and the module's
	 * declarations `after` with its file `source` (null for a module that left the program), and gives the prints they have. `sameScope` says whether the module's canonicalization read the
	 * same names as when `before` was made. The update's `changed` says whether a fact other than a function's body changed: what a type
	 * declares, a signature, an initializer, a declaration added or removed.
	 */
	public static function update(facts:DeclarationFacts, before:Null<ModulePrints>, after:CanonicalContribution,
			sameScope:Bool, source:Null<compiler.core.Source.SourceFile>,
			?syntaxResolutions:compiler.types.typing.SyntaxResolutions):PrintsUpdate {
		var prints = new DeclarationPrints(facts, before ?? ModulePrints.EMPTY, sameScope && before != null,
			syntaxResolutions);
		prints.print(after, source);
		return prints.finish(source);
	}

	/**
	 * The first half of `update`: the module's prints, made without changing `facts`, so that modules are printed on several
	 * threads. It only reads `before` and the facts that already have ids, which the caller loads first
	 * (`DeclarationFacts.ensureLoaded`). `commit` then gives the new facts their ids and compares, on one thread and in module
	 * order.
	 */
	public static function draft(facts:DeclarationFacts, before:Null<ModulePrints>, after:CanonicalContribution,
			sameScope:Bool, source:compiler.core.Source.SourceFile, ?index:DraftIndex):DeclarationPrints {
		var draftFacts = new DraftFacts(index);
		var prints = new DeclarationPrints(facts, before ?? ModulePrints.EMPTY, sameScope && before != null, null,
			draftFacts);
		prints.print(after, source);
		draftFacts.finishDraft();
		return prints;
	}

	/**
	 * The second half of `update` for a `draft` of `source`: the facts it named get their ids in the order it named them, as
	 * `update` gives them.
	 */
	public function commit(source:compiler.core.Source.SourceFile):PrintsUpdate {
		var named = drafted;
		if (named == null)
			throw new compiler.core.InternalError("These declaration prints are no draft");
		drafted = null;
		var ids:Array<Int> = [];
		ids.resize(named.names.length);
		var memberAt = 0,
			memberLocals = named.memberLocals,
			memberOwners = named.memberOwners,
			memberNames = named.memberNames;
		var memberCount = memberLocals == null ? 0 : memberLocals.length;
		for (local in 0...named.names.length) {
			if (memberAt < memberCount && memberLocals != null && memberOwners != null && memberNames != null
				&& memberLocals[memberAt] == local) {
				ids[local] = facts.memberId(named.aspects[local], memberOwners[memberAt], memberNames[memberAt]);
				memberAt++;
			} else
				ids[local] = facts.id(named.aspects[local], named.names[local]);
		}
		for (index in 0...named.dependents.length) {
			var through = named.dependencies[index];
			facts.setDependencies(ids[named.dependents[index]], through == null ? null : [for (id in through) ids[id]]);
		}
		for (index in 0...keys.length)
			keys[index] = ids[keys[index] >> 2] * 4 + (keys[index] & 3);
		return finish(source);
	}

	/** Makes the entries of the declarations `after` and of their file `source`. */
	function print(after:CanonicalContribution, source:Null<compiler.core.Source.SourceFile>):Void {
		declarations(after);
		// A unit that copied a default argument from the module's file reads where the file's defaults are (`defaultPlaces`); one
		// that made code from its comments names the file's text, by the identity the file already has of its bytes.
		if (source != null) {
			defaultPlaces(after, source.path);
			digest.int(source.contentHash());
			digest.int(source.secondContentHash());
			digest.int(source.bytes.length);
			entry(factId(FactAspect.Snapshot, source.path), FACT, 0);
		}
	}

	function finish(source:Null<compiler.core.Source.SourceFile>):PrintsUpdate {
		var current = sorted();
		if (before == ModulePrints.EMPTY) {
			// Every entry is new. Preserve the same change order as the merge below.
			for (index in 0...current.keys.length) {
				var key = current.keys[index], tag = current.tags[index];
				moved(key, tag);
				if (!beyondFunctions && declares(key, tag))
					beyondFunctions = true;
			}
		} else
			compare(current);
		for (bit in 0...KINDS.length)
			if ((changedKinds & (1 << bit)) != 0)
				changedDeclaration(facts.id(FactAspect.Kind, KINDS[bit]));
		if ((changedKinds & ENUM_SHAPES) != 0)
			changedDeclaration(facts.id(FactAspect.Kind, DeclarationFacts.KIND_ENUM_SHAPES));
		return {
			prints: current,
			changed: declarationsChanged,
			beyondFunctions: beyondFunctions,
			addedFunctions: addedFunctions
		};
	}

	function factId(aspect:FactAspect, name:String):Int {
		var draft = drafted;
		return draft == null ? facts.id(aspect, name) : draft.id(aspect, name, null, "");
	}

	function memberFactId(aspect:FactAspect, owner:String, member:String):Int {
		var draft = drafted;
		return draft == null
			? facts.memberId(aspect, owner, member) : draft.id(aspect, owner + "." + member, owner, member);
	}

	function factName(id:Int):String {
		var draft = drafted;
		return draft == null ? facts.name(id) : draft.names[id];
	}

	/** Fact `id` as `before` keys it: a draft's fact that has no id yet is in no entry of `before`, and gives -1. */
	function printedId(id:Int):Int {
		var draft = drafted;
		return draft == null ? id : facts.existing(draft.aspects[id], draft.names[id]);
	}

	function depend(id:Int, through:Null<Array<Int>>):Void {
		var draft = drafted;
		if (draft == null)
			facts.setDependencies(id, through);
		else {
			draft.dependents.push(id);
			draft.dependencies.push(through);
		}
	}

	/**
	 * Moves the kinds of the declarations `prints` holds (`FactAspect.Kind`), and each of their facts that changed at `since` or later,
	 * for a module whose declarations enter or leave the program while the session keeps them: the program's sets of every
	 * declaration of a kind change, not the declarations; a fact another module moved while this one was out (a declaration of the
	 * same name) is this module's again. `since` is -1 for a module leaving.
	 */
	public static function moveMembership(facts:DeclarationFacts, prints:ModulePrints, since:Int):Void {
		var kinds = 0;
		for (index in 0...prints.keys.length) {
			kinds |= prints.tags[index] & KIND_MASK;
			var key = prints.keys[index];
			if ((key & 3) == FACT && (facts.aspect(key >> 2) == FactAspect.Kind
				|| (since >= 0 && facts.changedRevision(key >> 2) >= since)))
				facts.changed(key >> 2);
		}
		for (bit in 0...KINDS.length)
			if ((kinds & (1 << bit)) != 0)
				facts.changed(facts.id(FactAspect.Kind, KINDS[bit]));
		if ((kinds & ENUM_SHAPES) != 0)
			facts.changed(facts.id(FactAspect.Kind, DeclarationFacts.KIND_ENUM_SHAPES));
		if ((kinds & EXTENDED_ALIASES) != 0)
			facts.changed(facts.id(FactAspect.Kind, DeclarationFacts.KIND_EXTENDED_ALIASES));
	}

	function changedDeclaration(id:Int):Void {
		declarationsChanged = true;
		facts.changed(id);
	}

	/** Moves what differs between `before` and `current`, entry by entry in key order. */
	function compare(current:ModulePrints):Void {
		var left = 0, right = 0;
		while (left < before.keys.length || right < current.keys.length) {
			var leftKey = left < before.keys.length ? before.keys[left] : 0x7FFFFFFF,
				rightKey = right < current.keys.length ? current.keys[right] : 0x7FFFFFFF;
			if (leftKey == rightKey) {
				var leftTag = before.tags[left], rightTag = current.tags[right];
				if (leftTag != rightTag || !before.sameLanes(left, current.lanes, right * 4)) {
					if (onlyPlaced(leftKey, current))
						facts.placed(leftKey >> 2);
					else
						moved(leftKey, leftTag | rightTag);
					if (declares(leftKey, leftTag | rightTag) || leftTag & ~rightTag & KEPT != 0)
						beyondFunctions = true;
				}
				left++;
				right++;
			} else if (leftKey < rightKey) {
				// A fact gone from this module goes through nothing, unless a module printed before this one in the build declares
				// it now (a declaration moved between modules), which gave it what it goes through.
				var id = leftKey >> 2, gone = (leftKey & 3) == FACT && facts.changedRevision(id) < facts.buildRevision;
				moved(leftKey, before.tags[left]);
				if ((leftKey & 3) == FACT)
					beyondFunctions = true;
				if (gone)
					facts.setDependencies(id, null);
				left++;
			} else {
				moved(rightKey, current.tags[right]);
				if (declares(rightKey, current.tags[right]))
					beyondFunctions = true;
				if ((rightKey & 3) == FACT && before != ModulePrints.EMPTY
					&& facts.aspect(rightKey >> 2) == FactAspect.Signature)
					addedFunctions.push(facts.name(rightKey >> 2));
				right++;
			}
		}
	}

	/** Whether entry `key`, which differs in `current`, is an initializer that is only at other lines there. */
	function onlyPlaced(key:Int, current:ModulePrints):Bool {
		if ((key & 3) != FACT || facts.aspect(key >> 2) != FactAspect.Initializer)
			return false;
		var was = before.find(key + UNPLACED), now = current.find(key + UNPLACED);
		return was >= 0 && now >= 0 && before.sameLanes(was, current.lanes, now * 4);
	}

	/**
	 * Whether entry `key` with the tags `tag`, changed or made, is of a declaration that is no function (`beyondFunctions`). A class's
	 * members, a wire shape and a place in a file only sum up what other entries hold; an enum's methods have no other entry a walk sees.
	 */
	function declares(key:Int, tag:Int):Bool {
		var slot = key & 3;
		return switch facts.aspect(key >> 2) {
			case Shape, TypeKind, ClassField, Case: slot == FACT;
			case Members: slot == FACT && tag & ENUMS != 0;
			case Initializer: slot == UNPLACED;
			default: false;
		};
	}

	/**
	 * An entry that changed, made, or gone. A type's kind is an entry of its own (`FactAspect.TypeKind`), so the type becoming another
	 * kind of declaration, or a declaration at all, moves that fact as any other.
	 */
	function moved(key:Int, tag:Int):Void {
		var slot = key & 3, id = key >> 2;
		if (slot == TEXT)
			return;
		changedKinds |= tag & KIND_MASK;
		if (slot != FACT)
			return;
		var aspect = facts.aspect(id);
		if (aspect == FactAspect.Body || aspect == FactAspect.OwnerBody || aspect == FactAspect.Snapshot
			|| aspect == FactAspect.Location) {
			facts.changed(id);
			if ((tag & SIGNATURE_SOURCE) != 0)
				facts.signatureSourceChanged();
			if ((tag & OWNER_BODY) != 0)
				facts.ownerBodyChanged();
		} else {
			changedDeclaration(id);
			if ((tag & (OWNER_BODY | ENUMS)) != 0)
				facts.ownerBodyChanged();
		}
	}

	/** The entries made, sorted by key; the entries of a name declared twice are digested as one. */
	function sorted():ModulePrints {
		var ordered = true;
		for (index in 1...keys.length)
			if (keys[index - 1] >= keys[index]) {
				ordered = false;
				break;
			}
		if (ordered)
			return new ModulePrints(keys.copy(), tags.copy(), lanes.copy());
		var order = [for (index in 0...keys.length) index];
		// New ids arrive nearly in order. Keep equal keys in declaration order for
		// digest folding, and bound the work on a reordered or restored module.
		var budget = keys.length * 2;
		for (index in 1...order.length) {
			var key = keys[index], at = index;
			while (at > 0 && keys[order[at - 1]] > key) {
				order[at] = order[at - 1];
				at--;
			}
			order[at] = index;
			budget -= index - at;
			if (budget < 0) {
				order.sort((left, right) -> keys[left] != keys[right]
					? (keys[left] < keys[right] ? -1 : 1) : left - right);
				break;
			}
		}
		var sortedKeys = new IntColumn(), sortedTags = new IntColumn(), sortedLanes = new IntColumn();
		sortedKeys.reserve(keys.length);
		sortedTags.reserve(keys.length);
		sortedLanes.reserve(lanes.length);
		for (index in order) {
			var key = keys[index], last = sortedKeys.length - 1;
			if (last >= 0 && sortedKeys[last] == key) {
				digest.digest(sortedLanes[last * 4], sortedLanes[last * 4 + 1], sortedLanes[last * 4 + 2],
					sortedLanes[last * 4 + 3]);
				digest.digest(lanes[index * 4], lanes[index * 4 + 1], lanes[index * 4 + 2], lanes[index * 4 + 3]);
				digest.finish();
				sortedTags[last] |= tags[index];
				sortedLanes[last * 4] = digest.first;
				sortedLanes[last * 4 + 1] = digest.second;
				sortedLanes[last * 4 + 2] = digest.third;
				sortedLanes[last * 4 + 3] = digest.fourth;
				continue;
			}
			sortedKeys.push(key);
			sortedTags.push(tags[index]);
			sortedLanes.push4(lanes[index * 4], lanes[index * 4 + 1], lanes[index * 4 + 2], lanes[index * 4 + 3]);
		}
		// A name declared twice left room over, which the prints, kept with the session, do not take along.
		return sortedKeys.length == keys.length ? new ModulePrints(sortedKeys, sortedTags, sortedLanes)
			: new ModulePrints(sortedKeys.copy(), sortedTags.copy(), sortedLanes.copy());
	}

	/** Ends the digest fed since the last entry, and records it as the entry of fact `id`'s `slot`. */
	function entry(id:Int, slot:Int, tag:Int):Void {
		digest.finish();
		sameEntry(id, slot, tag);
	}

	/** Records the digest last finished again, as the entry of another fact. */
	function sameEntry(id:Int, slot:Int, tag:Int):Void
		record(id, slot, tag, digest.first, digest.second, digest.third, digest.fourth);

	function record(id:Int, slot:Int, tag:Int, first:Int, second:Int, third:Int, fourth:Int):Void {
		keys.push(id * 4 + slot);
		tags.push(tag);
		lanes.push4(first, second, third, fourth);
	}

	function declarations(after:CanonicalContribution):Void {
		for (alias in after.aliases) {
			var wireId = factId(FactAspect.WireShape, alias.name);
			canonical.alias(alias, PositionsCount.Ignored);
			var through = kindsOf([alias.type]);
			var extended = false;
			for (entry in alias.metadata)
				if (entry.name == "using")
					extended = true;
			shapeEntries(alias.name, extended ? ALIASES | EXTENDED_ALIASES : ALIASES, through);
			sameEntry(wireId, FACT, 0);
			depend(wireId, through);
			kindEntry(alias.name, ALIASES, true);
			location(alias.name, alias.span);
		}
		for (decl in after.enums)
			enumPrints(decl);
		for (decl in after.interfaces) {
			canonical.interfaceDeclaration(decl, PositionsCount.Ignored, INTERFACE_SHAPE_PARTS);
			shapeEntries(decl.name, INTERFACES,
				kindsOf(decl.bases.concat([for (field in decl.fields) if (field.type != null) field.type])
				.concat(signatureTypes(decl.methods))));
			kindEntry(decl.name, INTERFACES, false);
			// A default's body is what each class's copy of it reads (`InterfaceDefaults`).
			for (method in decl.methods)
				if (method.isDefault == true)
					body(factId(FactAspect.Body, decl.name + "." + method.name), method,
						decl.typeParameters.length > 0 ? OWNER_BODY : 0);
		}
		for (decl in after.abstracts) {
			var wireId = factId(FactAspect.WireShape, decl.name);
			canonical.abstractDeclaration(decl, PositionsCount.Ignored, ABSTRACT_SHAPE_PARTS);
			canonical.abstractValues(decl.values, PositionsCount.Lines);
			shapeEntries(decl.name, ABSTRACTS | (decl.values != null ? ENUM_ABSTRACTS : 0),
				kindsOf([decl.underlying].concat(decl.fromTypes).concat(decl.toTypes)
				.concat([for (field in decl.fields) if (field.type != null) field.type])
				.concat(signatureTypes(decl.methods))));
			sameEntry(wireId, FACT, 0);
			depend(wireId, kindsOf([decl.underlying]));
			kindEntry(decl.name, ABSTRACTS, true);
			location(decl.name, decl.span);
			for (method in decl.methods) {
				var members = abstractMembers ?? [];
				abstractMembers = members;
				members.set(decl.name + "." + method.name, true);
			}
		}
		for (decl in after.classes)
			classPrints(decl);
		for (decl in after.classes)
			if (decl.typeParameters.length > 0)
				for (method in decl.methods)
					if (!method.isStatic) {
						var specialized = specializedMethods ?? [];
						specializedMethods = specialized;
						specialized.set(decl.name + "." + method.name, true);
						if (GenericOwnerMembers.method(decl, method)) {
							var methods = ownerMethods ?? [];
							ownerMethods = methods;
							methods.set(decl.name + "." + method.name, true);
						}
					}
		for (fn in after.functions)
			functionPrints(fn);
	}

	/**
	 * The shape and members of a declaration other than a class or an enum, which change together: the digest fed last, moving
	 * the kinds `kinds`; and what they go through.
	 */
	function shapeEntries(name:String, kinds:Int, through:Null<Array<Int>>):Void {
		var shapeId = factId(FactAspect.Shape, name), membersId = factId(FactAspect.Members, name);
		entry(shapeId, FACT, kinds);
		sameEntry(membersId, FACT, 0);
		depend(shapeId, through);
		depend(membersId, through);
	}

	/**
	 * The kind of declaration type `name` is (`FactAspect.TypeKind`): `declaration`, one of the kind bits. A typedef's or an
	 * abstract's (`expanded`) goes through its shape, which naming it expands.
	 */
	function kindEntry(name:String, declaration:Int, expanded:Bool):Void {
		var id = factId(FactAspect.TypeKind, name);
		digest.int(declaration);
		entry(id, FACT, 0);
		depend(id, expanded ? [factId(FactAspect.Shape, name)] : null);
	}

	/**
	 * Where declaration `name` is (`FactAspect.Location`): its file, its offset and line, and its text, which places its members.
	 * Text after it, or in another declaration, leaves it.
	 */
	function location(name:String, span:compiler.core.Source.SourceSpan):Void {
		var file = span.file;
		digest.string(file.path);
		digest.int(span.start);
		digest.int(span.end);
		if (!file.text.isEmpty()) {
			digest.int(file.lineAt(span.start));
			digest.int(file.columnAt(span.start));
			digest.byteRange(file.bytes, span.start, span.end);
		}
		entry(factId(FactAspect.Location, name), FACT, 0);
	}

	/**
	 * The defaults declared in the file at `path`, which a call that omits an argument copies into its unit
	 * (`FactAspect.Location` of the path): the place, text and canonical form of each. A memberwise constructor's defaults are its
	 * class's field initializers. A body edit after them leaves the fact, so it does not type the callers again.
	 */
	function defaultPlaces(after:CanonicalContribution, path:String):Void {
		var found = false;
		function place(expression:Null<AstExpression>, span:Null<compiler.core.Source.SourceSpan>):Void {
			if (expression == null || span == null || span.file.path != path)
				return;
			found = true;
			var file = span.file;
			digest.int(span.start);
			digest.int(span.end);
			if (!file.text.isEmpty()) {
				digest.int(file.lineAt(span.start));
				digest.int(file.columnAt(span.start));
				digest.byteRange(file.bytes, span.start, span.end);
			}
			canonical.expression(expression, PositionsCount.Lines);
		}
		function arguments(functions:Array<AstFunction>):Void
			for (fn in functions)
				for (argument in fn.arguments)
					place(argument.defaultValue, argument.defaultValueSpan ?? argument.span);
		arguments(after.functions);
		for (decl in after.interfaces)
			arguments(decl.methods);
		for (decl in after.enums) {
			var methods = decl.methods;
			if (methods != null)
				arguments(methods);
		}
		for (decl in after.classes) {
			var memberwise = true;
			for (method in decl.methods)
				if (method.name == "new")
					memberwise = false;
			if (memberwise)
				for (field in decl.fields)
					place(field.initializer, field.span);
		}
		if (found)
			entry(factId(FactAspect.Location, path), FACT, 0);
	}

	/**
	 * An enum's shape (its type parameters, metadata and conformances), its members (its constructors and methods, wherever they
	 * are: what copies a method's code reads the method's own facts) and each constructor alone: its index and parameters, and the
	 * shape.
	 */
	function enumPrints(decl:AstEnum):Void {
		var name = decl.name,
			shapeId = factId(FactAspect.Shape, name),
			membersId = factId(FactAspect.Members, name),
			wireId = factId(FactAspect.WireShape, name);
		canonical.enumDeclaration(decl, PositionsCount.Ignored, ENUM_SHAPE_PARTS);
		entry(shapeId, FACT, 0);
		var shape = new MemberSums();
		shape.add(digest);
		canonical.enumDeclaration(decl, PositionsCount.Ignored);
		entry(membersId, FACT, ENUMS);
		canonical.enumDeclaration(decl, PositionsCount.Ignored, ENUM_WIRE_PARTS);
		// Recursion and constructor lookup depend on exactly the parts the wire shape includes.
		entry(wireId, FACT, ENUM_SHAPES);
		var through = kindsOf([for (enumCase in decl.cases) for (parameter in enumCase.params) parameter.type]);
		depend(shapeId, null);
		depend(membersId, through);
		depend(wireId, through);
		for (index in 0...decl.cases.length) {
			var enumCase = decl.cases[index], id = factId(FactAspect.Case, name + "." + enumCase.name);
			shape.feed(digest);
			digest.int(index);
			canonical.enumCase(enumCase, PositionsCount.Ignored);
			entry(id, FACT, 0);
			depend(id, kindsOf([for (parameter in enumCase.params) parameter.type]));
		}
		kindEntry(name, ENUMS, false);
		location(name, decl.span);
		// An enum's methods are functions of their own, by their qualified names, which the module's functions list leaves out.
		if (decl.methods != null)
			for (method in decl.methods)
				functionPrints(compiler.syntax.AstFunctions.withName(method, name + "." + method.name));
	}

	function classPrints(decl:AstClass):Void {
		var name = decl.name,
			shapeId = factId(FactAspect.Shape, name),
			membersId = factId(FactAspect.Members, name),
			wireId = factId(FactAspect.WireShape, name);
		canonical.classDeclaration(decl, PositionsCount.Ignored, CLASS_SHAPE_PARTS);
		if (isValueClass(decl))
			canonical.fields(decl.fields, PositionsCount.Ignored, MEMBER_PARTS);
		entry(shapeId, FACT, CLASSES);
		var shape = new MemberSums();
		shape.add(digest);
		// JSON writes named record fields in declaration order, and decoders can use their initializers.
		var wireFields = [for (field in decl.fields) if (!field.isStatic) field];
		canonical.fields(wireFields, PositionsCount.Ignored);
		entry(wireId, FACT, 0);
		depend(wireId, kindsOf([for (field in wireFields) if (field.type != null) field.type]));
		// Members are found by name, so their order is no part of them (a value type's field order is part of its shape).
		var fields = new MemberSums(),
			genericFields = decl.typeParameters.length == 0 ? null : new MemberSums(),
			genericMethods = new MemberSums(),
			methods = new MemberSums(),
			accessors = new MemberSums();
		for (field in decl.fields) {
			canonical.field(field, PositionsCount.Ignored, MEMBER_PARTS);
			digest.finish();
			fields.add(digest);
			if (genericFields != null && GenericOwnerMembers.field(decl, field))
				genericFields.add(digest);
			var fieldId = memberFactId(FactAspect.ClassField, name, field.name);
			sameEntry(fieldId, FACT, 0);
			depend(fieldId, field.type == null ? null : kindsOf([field.type]));
			if (field.readAccess != null || field.writeAccess != null) {
				digest.string(field.name);
				digest.int(access(field.readAccess));
				digest.int(access(field.writeAccess));
				digest.finish();
				accessors.add(digest);
			}
		}
		for (method in decl.methods) {
			digest.string(method.name);
			methodKind(method);
			digest.finish();
			methods.add(digest);
			if (genericFields != null && GenericOwnerMembers.method(decl, method))
				genericMethods.add(digest);
		}
		shape.feed(digest);
		fields.feed(digest);
		methods.feed(digest);
		entry(membersId, FACT, 0);
		if (genericFields != null) {
			genericFields.feed(digest);
			genericMethods.feed(digest);
			entry(factId(FactAspect.GenericMembers, name), FACT, 0);
		}
		if (accessors.count > 0) {
			accessors.feed(digest);
			entry(membersId, KINDS_ONLY, ACCESSORS);
		}
		if (decl.base != null)
			for (method in decl.methods)
				if (!method.isStatic && method.name != "new") {
					digest.string(name);
					entry(factId(FactAspect.Kind, DeclarationFacts.overridesOf(method.name)), FACT, 0);
				}
		var named = decl.interfaces.concat([for (field in decl.fields) if (field.type != null) field.type]);
		if (decl.base != null)
			named.push(decl.base);
		depend(shapeId, kindsOf(isValueClass(decl) ? named : decl.base == null ? [] : [decl.base]));
		var memberKinds = kindsOf(named);
		depend(membersId, memberKinds);
		if (genericFields != null)
			depend(factId(FactAspect.GenericMembers, name), memberKinds);
		kindEntry(name, CLASSES, false);
		location(name, decl.span);
		for (field in decl.fields) {
			var initializer = field.initializer;
			if (initializer != null) {
				var id = factId(FactAspect.Initializer, name + "." + field.name);
				var isInferredGenericInit = decl.typeParameters.length > 0 && !field.isStatic
					&& (field.type == null || field.type.match(InferredType));
				// A generic class's specialized constructor runs its instance initializers, whose IR names their columns.
				var positions = decl.typeParameters.length > 0 && !field.isStatic ? PositionsCount.Offsets
					: PositionsCount.Lines;
				printOrWalk(id, field.span, positions, isInferredGenericInit ? OWNER_BODY : 0, false,
					() -> canonical.expression(initializer, positions));
				canonical.expression(initializer, PositionsCount.Ignored);
				entry(id, UNPLACED, 0);
			}
		}
	}

	static function access(access:Null<AstFieldAccess>):Int
		return switch access {
			case null: 0;
			case DefaultAccess: 1;
			case NullAccess: 2;
			case NeverAccess: 3;
			case GetAccess: 4;
			case SetAccess: 5;
			case DynamicAccess: 6;
		};

	/**
	 * A method of a class as a member: its kind. Its signature is a fact of its own (`FactAspect.Signature`), so a reader that
	 * names one method does not depend on the others.
	 */
	function methodKind(method:AstFunction):Void {
		digest.bool(method.isStatic);
		digest.int(cast method.visibility);
		digest.int(flag(method.isOverride));
		digest.int(flag(method.isFinal));
		digest.int(flag(method.isDynamic));
		digest.int(flag(method.isExtern));
		digest.int(flag(method.isAbstract));
	}

	static inline function flag(value:Null<Bool>):Int
		return value == null ? 2 : value ? 1 : 0;

	function functionPrints(fn:AstFunction):Void {
		var name = fn.name,
			signatureId = factId(FactAspect.Signature, name);
		canonical.functionDeclaration(fn, PositionsCount.Ignored, SIGNATURE_PARTS);
		canonical.expressions([for (argument in fn.arguments) argument.defaultValue], PositionsCount.Lines);
		var methods = ownerMethods;
		var isOwnerMethod = methods != null && methods.exists(name);
		entry(signatureId, FACT,
			FUNCTIONS | (DemandedBodies.kept(fn.metadata) ? KEPT : 0) | (isOwnerMethod ? OWNER_BODY : 0));
		// A function named as a setter, added or removed, is a setter some type may have (`DeclarationFacts.KIND_ACCESSORS`).
		if (name.utf8Bytes().startsAt(name.utf8Bytes().lastIndexOf(".") + 1, "set_"))
			record(signatureId, KINDS_ONLY, ACCESSORS, 0, 0, 0, 0);
		var kinds:Array<Int> = [];
		for (argument in fn.arguments)
			addKinds(argument.type, kinds);
		addKinds(fn.result, kinds);
		if (fn.typeConstraints != null)
			for (constraint in fn.typeConstraints)
				addKinds(constraint.type, kinds);
		depend(signatureId, kinds.length == 0 ? null : kinds);
		body(factId(FactAspect.Body, name), fn, isOwnerMethod ? OWNER_BODY : 0);
	}

	/** An unannotated result with no value return closes to Void (BodyTyper.closeSignature).
	 * Comparing both tags still invalidates callers when the first value return appears or the
	 * last disappears. Inferred parameters can depend on any use in the body. */
	static function bodyDeterminesSignature(fn:AstFunction):Bool {
		for (argument in fn.arguments)
			if (compiler.syntax.AstFunctions.isInferred(argument.type))
				return true;
		if (!compiler.syntax.AstFunctions.isInferred(fn.result) || fn.body.isEmpty())
			return false;
		// Scan the flat columns conservatively, including nested closures. Propagating a Result
		// can constrain the enclosing result even without a written return (ExpressionTyper).
		for (id in 0...fn.body.stmtCount())
			if (fn.body.stmtKindAt(id) == compiler.syntax.AstBody.AstStmtKind.SReturn)
				return true;
		for (id in 0...fn.body.exprCount)
			if (fn.body.exprKindAt(id) == compiler.syntax.AstBody.AstExprKind.KPropagate)
				return true;
		return false;
	}

	/** Records the print of `fn`'s body, fact `id`, with the tag bits `tag` beside what the body itself gives. */
	function body(id:Int, fn:AstFunction, tag:Int):Void {
		var positions = (fn.typeParameters != null
			&& fn.typeParameters.length > 0) ? PositionsCount.Offsets
			: ((tag & OWNER_BODY) != 0 || isSpecialized(id) ? PositionsCount.RelativeOffsets : PositionsCount.Lines);
		printOrWalk(id, fn.span, positions,
			bodyDeterminesSignature(fn) ? SIGNATURE_SOURCE : 0, fn.body.skipped,
			() -> {
				if (positions == PositionsCount.RelativeOffsets)
					digest.int(fn.span.end - fn.span.start);
				canonical.body(fn.body, positions, fn.span.start);
			});
		// Generic methods on ordinary owners and an abstract's members also need a contract. Only OWNER_BODY triggers owner analysis.
		var members = abstractMembers;
		if ((tag & OWNER_BODY) != 0 || positions == PositionsCount.Offsets
			|| (members != null && members.exists(factName(id))))
			printOrWalk(factId(FactAspect.OwnerBody, factName(id)), fn.span, PositionsCount.Ignored, tag,
				fn.body.skipped, () -> representationInputs(fn));
	}

	/** Whether body fact `id` is of an instance method of a generic class (`specializedMethods`). */
	function isSpecialized(id:Int):Bool {
		var methods = specializedMethods;
		return methods != null && methods.exists(factName(id));
	}

	/** The signature is a separate read. For explicit generic methods the remaining call decisions
	 * observe written types, parameter writes and mutable iteration aliases. Compare parameters by
	 * ordinal because binding identities themselves include source positions. */
	function representationInputs(fn:AstFunction):Void {
		if (fn.typeParameters == null || fn.typeParameters.length == 0
			|| compiler.syntax.AstFunctions.leavesSignatureToInference(fn)) {
			canonical.body(fn.body, PositionsCount.Ignored);
			return;
		}
		representationTypes.truncate(0);
		var aliases = new compiler.types.analysis.MutableIterationAliases(fn, syntaxResolutions, representationTypes);
		digest.int(fn.arguments.length);
		for (argument in fn.arguments) {
			var id = compiler.types.analysis.BindingWalker.parameterIdentity(argument);
			digest.bool(aliases.assignments.exists(id));
			digest.bool(aliases.contains(id));
		}
		for (type in representationTypes)
			canonical.representationType(type);
	}

	/**
	 * Reuse the canonical print when text, scope and the positions observed by this reader are unchanged. A body the parse
	 * skipped (`AstBody.skipped`) may take the print made of that text, but its walk sees an empty placeholder, so it records no
	 * text: the parse of the whole body walks it and moves the fact.
	 */
	function printOrWalk(id:Int, span:compiler.core.Source.SourceSpan, positions:PositionsCount, tag:Int,
			skipped:Bool, walk:() -> Void):Void {
		var file = span.file;
		if (!file.text.isEmpty()) {
			digest.string(file.path);
			digest.int(positions == PositionsCount.Ignored ? -1 : file.lineAt(span.start));
			digest.int(positions == PositionsCount.Offsets ? span.start : -1);
			digest.byteRange(file.bytes, span.start, span.end);
			digest.finish();
			var known = sameScope ? printedId(id) : -1,
				text = known >= 0 ? before.find(known * 4 + TEXT) : -1,
				kept = text >= 0 ? before.find(known * 4 + FACT) : -1;
			if (kept >= 0 && before.sameDigest(text, digest)) {
				sameEntry(id, TEXT, 0);
				var at = kept * 4;
				record(id, FACT, tag, before.lanes[at], before.lanes[at + 1], before.lanes[at + 2],
					before.lanes[at + 3]);
				return;
			}
			if (!skipped)
				sameEntry(id, TEXT, 0);
		}
		walk();
		entry(id, FACT, tag);
	}

	static function isValueClass(decl:AstClass):Bool {
		if (decl.isStruct == true)
			return true;
		for (metadata in decl.metadata)
			if (metadata.name == "value" || metadata.name == "repr")
				return true;
		return false;
	}

	static function signatureTypes(functions:Array<AstFunction>):Array<AstType> {
		var types:Array<AstType> = [];
		for (fn in functions) {
			for (argument in fn.arguments)
				types.push(argument.type);
			types.push(fn.result);
			if (fn.typeConstraints != null)
				for (constraint in fn.typeConstraints)
					types.push(constraint.type);
		}
		return types;
	}

	/** The kind facts of the declarations `types` name (`FactAspect.TypeKind`), each once; null for none. */
	function kindsOf(types:Array<AstType>):Null<Array<Int>> {
		var found:Array<Int> = [];
		for (type in types)
			addKinds(type, found);
		return found.length == 0 ? null : found;
	}

	function addKind(name:String, found:Array<Int>):Void {
		// A name's fact has one id, and a declaration names few types.
		var id = factId(FactAspect.TypeKind, name);
		if (found.indexOf(id) < 0)
			found.push(id);
	}

	function addKinds(type:AstType, found:Array<Int>):Void
		switch type {
			case NativeAbstractType(declaration, _):
				addKind(declaration, found);
			case NamedType(name):
				addKind(name, found);
			case AppliedType(name, arguments):
				addKind(name, found);
				for (argument in arguments)
					addKinds(argument, found);
			case ArrayType(element), NullableType(element):
				addKinds(element, found);
			case MapType(key, value):
				addKinds(key, found);
				addKinds(value, found);
			case FunctionType(arguments, result, _):
				for (argument in arguments)
					addKinds(argument, found);
				addKinds(result, found);
			case AnonymousType(fields):
				for (field in fields)
					addKinds(field.type, found);
			case IntType, BoolType, FloatType, StringType, VoidType, InferredType, ErrorType(_):
		}
}

/**
 * Reusable per-worker deduplication table for `DeclarationPrints.draft`. Lives only for one batch
 * of `draft` calls and is dropped afterward, so it adds zero persistent heap state.
 */
class DraftIndex {
	static inline final INITIAL_CAPACITY = 64;

	var stamps:Array<Int> = [];
	var aspects:Array<Int> = [];
	var names:Array<Null<String>> = [];
	var ids:Array<Int> = [];
	var generation = 1;
	var count = 0;

	public function new() {
		grow(INITIAL_CAPACITY);
	}

	public function reset():Void {
		count = 0;
		generation++;
		if (generation == 0) {
			for (i in 0...stamps.length)
				stamps[i] = 0;
			generation = 1;
		}
	}

	function grow(newSize:Int):Void {
		var oldStamps = stamps, oldAspects = aspects, oldNames = names, oldIds = ids;
		var gen = generation;
		stamps = [];
		stamps.resize(newSize);
		aspects = [];
		aspects.resize(newSize);
		names = [];
		names.resize(newSize);
		ids = [];
		ids.resize(newSize);
		if (count > 0) {
			var mask = newSize - 1;
			for (i in 0...oldStamps.length) {
				if (oldStamps[i] != gen)
					continue;
				var name = oldNames[i];
				if (name == null)
					continue;
				var aspect = oldAspects[i], at = hash(aspect, name) & mask;
				while (stamps[at] == gen)
					at = (at + 1) & mask;
				stamps[at] = gen;
				aspects[at] = aspect;
				names[at] = name;
				ids[at] = oldIds[i];
			}
		}
	}

	static inline function hash(aspect:Int, name:String):Int {
		var mixed = (std.Hashing.hash(name) ^ (aspect * 0x9e3779b1)) * -1640531535;
		return mixed ^ (mixed >>> 16);
	}

	public function findOrInsert(aspect:FactAspect, name:String, nextId:Int):Int {
		var a:Int = aspect;
		var mask = stamps.length - 1, at = hash(a, name) & mask, gen = generation;
		while (stamps[at] == gen) {
			if (aspects[at] == a && names[at] == name)
				return ids[at];
			at = (at + 1) & mask;
		}
		if ((count + 1) * 3 > stamps.length * 2) {
			grow(stamps.length << 1);
			mask = stamps.length - 1;
			at = hash(a, name) & mask;
			while (stamps[at] == gen)
				at = (at + 1) & mask;
		}
		stamps[at] = gen;
		aspects[at] = a;
		names[at] = name;
		ids[at] = nextId;
		count++;
		return -1;
	}
}

/** The facts a draft of a module's prints names, numbered in the order they are first named, and what each goes through. */
private class DraftFacts {
	public final aspects:Array<FactAspect> = [];
	public final names:Array<String> = [];

	/** Sparse member facts (`DeclarationFacts.memberId`), allocated only when a module has one. */
	public var memberLocals:Null<Array<Int>> = null;

	public var memberOwners:Null<Array<String>> = null;
	public var memberNames:Null<Array<String>> = null;

	/** `DeclarationFacts.setDependencies` calls, in order. */
	public final dependents:Array<Int> = [];

	public final dependencies:Array<Null<Array<Int>>> = [];

	/** Deduplication table used only while drafting; released by `finishDraft`. */
	var index:Null<DraftIndex>;

	public function new(?sharedIndex:DraftIndex) {
		if (sharedIndex != null) {
			sharedIndex.reset();
			index = sharedIndex;
		} else
			index = new DraftIndex();
	}

	public function finishDraft():Void {
		index = null;
	}

	public function id(aspect:FactAspect, name:String, owner:Null<String>, member:String):Int {
		var table = index;
		if (table == null)
			throw new compiler.core.InternalError("draft facts were already finished");
		var made = names.length;
		var known = table.findOrInsert(aspect, name, made);
		if (known >= 0)
			return known;
		aspects.push(aspect);
		names.push(name);
		if (owner != null) {
			var locals = memberLocals, owners = memberOwners, members = memberNames;
			if (locals == null || owners == null || members == null) {
				memberLocals = locals = [];
				memberOwners = owners = [];
				memberNames = members = [];
			}
			locals.push(made);
			owners.push(owner);
			members.push(member);
		}
		return made;
	}
}

/** Digests added lane by lane, so that the order they come in is no part of the sum: members found by name. */
private class MemberSums {
	public var count(default, null) = 0;

	var first = 0;
	var second = 0;
	var third = 0;
	var fourth = 0;

	public function new() {}

	/** Adds the digest `digest` last finished. */
	public function add(digest:WideDigest):Void {
		count++;
		first += digest.first;
		second += digest.second;
		third += digest.third;
		fourth += digest.fourth;
	}

	public function feed(digest:WideDigest):Void {
		digest.int(count);
		digest.digest(first, second, third, fourth);
	}
}
