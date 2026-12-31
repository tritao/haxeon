package compiler.semantic;

/** Source names and built-in companions referenced by a module's syntax. */
class ScannedDependencies {
	public final required:Map<String, Bool> = [];
	public final optional:Map<String, Bool> = [];
	public final companionOwners:Map<String, Bool> = [];

	/**
	 * Each type a module's bodies write where only a type can stand: in an annotation, a `new`, a cast or a type test. It names a
	 * type even where a value of the module has its name. Empty when the scan is asked for `references`, which hold them.
	 */
	public final writtenTypes:Map<String, Bool> = [];

	/**
	 * Whether the scan is in a case pattern, where a bare call such as `Leaf(value)` matches an enum constructor the subject's type
	 * gives and never constructs a class, so it names no module.
	 */
	public var inPattern = false;

	/** What a body names, member by member, when the scan is asked for it (`DemandedBodies`); null for a module's loading. */
	public final references:Null<BodyReferences>;

	public function new(withReferences = false)
		references = withReferences ? new BodyReferences() : null;

	/** Empties this for another scan. */
	public function clear():Void {
		required.clear();
		optional.clear();
		companionOwners.clear();
		writtenTypes.clear();
		inPattern = false;
		var held = references;
		if (held != null) {
			held.names.clear();
			held.types.clear();
			held.methods.clear();
		}
	}
}

/** The names a body uses, at the grain demand typing reaches by (docs/design/DEMAND_TYPING.md). */
class BodyReferences {
	/** Each qualified name it calls or reads: a function, a static field, or a type used as a value. */
	public final names:Map<String, Bool> = [];

	/** Each type it writes: in an annotation, a `new`, a cast or a type test. */
	public final types:Map<String, Bool> = [];

	/** Each method name it calls on a value, which a static extension can answer. */
	public final methods:Map<String, Bool> = [];

	public function new() {}
}

/**
 * A body's references as one scan found them, kept with its module (`ModuleSessionRecord.bodyReferences`): a walk that has to know
 * everything the program reaches follows them in place of scanning the body again, and an edit that leaves out one of them is
 * what can stop the program reaching a library body (docs/design/DEMAND_TYPING.md, "Incremental builds").
 */
@:allow(compiler.modules.StoredModules)
class StoredReferences {
	static final EMPTY_VALUES:std.collections.ReadonlyArray<String> = [];
	public static final EMPTY = new StoredReferences(EMPTY_VALUES, 0, 0);

	/**
	 * `scannedAt` of the scan of a body the parse skipped (`AstBody.skipped`): the walk that made it follows it, and nothing
	 * keeps it, as it names nothing the body does.
	 */
	public static inline final PLACEHOLDER = -1;

	/** The names, then the types, then the methods, each part in its map's order. */
	var values:std.collections.ReadonlyArray<String>;

	/** Whether `values` are the session's shared strings (`shareNames`). */
	var shared = false;

	final typesStart:Int;
	final methodsStart:Int;

	/**
	 * The revision of the declarations' facts the scan was made at (`DeclarationFacts.revision`), 0 for one a store gave back.
	 * A scan reads the function's signature and body alone, so it stands while neither changed after that revision
	 * (`DemandedBodies.keptScan`).
	 */
	public final scannedAt:Int;

	function new(values:std.collections.ReadonlyArray<String>, typesStart:Int, methodsStart:Int, scannedAt = 0) {
		this.values = values;
		this.typesStart = typesStart;
		this.methodsStart = methodsStart;
		this.scannedAt = scannedAt;
	}

	public static function of(references:BodyReferences, scannedAt = 0):StoredReferences {
		if (compiler.core.Maps.isEmpty(references.names) && compiler.core.Maps.isEmpty(references.types)
			&& compiler.core.Maps.isEmpty(references.methods))
			return scannedAt == 0 ? EMPTY : new StoredReferences(EMPTY_VALUES, 0, 0, scannedAt);
		var values = [for (name in references.names.keys()) name], typesStart = values.length;
		for (type in references.types.keys())
			values.push(type);
		var methodsStart = values.length;
		for (method in references.methods.keys())
			values.push(method);
		return new StoredReferences(values, typesStart, methodsStart, scannedAt);
	}

	/** Holds `names`' strings in place of the scan's own. */
	public function shareNames(names:compiler.core.SharedNames):Void {
		if (shared || values.length == 0)
			return;
		values = names.list(values);
		shared = true;
	}

	/** Whether `other` names what these do, in whatever order. */
	public function same(other:StoredReferences):Bool
		return other == this || (!anyLeftOutOf(other) && !other.anyLeftOutOf(this));

	public inline function namesCount():Int
		return typesStart;

	public inline function name(index:Int):String
		return values[index];

	public inline function typesCount():Int
		return methodsStart - typesStart;

	public inline function type(index:Int):String
		return values[typesStart + index];

	public inline function methodsCount():Int
		return values.length - methodsStart;

	public inline function method(index:Int):String
		return values[methodsStart + index];

	/** Whether `later`, the same body's references after an edit, leaves out any of these. */
	public function anyLeftOutOf(later:StoredReferences):Bool {
		if (later == this || values.length == 0)
			return false;
		if (later.values.length == 0)
			return true;
		if (later.typesStart == typesStart && later.methodsStart == methodsStart
			&& later.values.length == values.length) {
			var same = true;
			for (index in 0...values.length)
				if (values[index] != later.values[index])
					same = false;
			if (same)
				return false;
		}
		return leftOutOf(later).length > 0;
	}

	/** What these name that `later`, the same body's references after an edit, does not. */
	public function leftOutOf(later:StoredReferences):Array<String> {
		var kept:Map<String, Bool> = [];
		for (index in 0...later.values.length)
			kept.set(later.part(index) + later.values[index], true);
		return [
			for (index in 0...values.length)
				if (!kept.exists(part(index) + values[index])) values[index]
		];
	}

	inline function part(index:Int):String
		return index < typesStart ? "n" : index < methodsStart ? "t" : "m";
}
