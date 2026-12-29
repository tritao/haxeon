package compiler.types.typing;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolTable;
import compiler.types.Monomorphs;
import compiler.types.Type.AnonymousField;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedAnonymous;
import compiler.types.typing.TypeRepresentation.GenericOwnerRepresentation;
import compiler.types.typing.enums.EnumRuntimeType;

/**
 * What types give the program's registries: the structures and key path descriptors they reach (`TypingSession.anonymousTypes`),
 * the enum specializations (`EnumRuntimeRepresentations`), and the class instances with arguments and the maps that may need a
 * generic owner (`TypeRepresentation.genericOwner`), each in the order the walk meets it. This is the one walk of types for those
 * registries: a body's types are collected and registered at once (`AnonymousTypeRegistry.register`,
 * `EnumRuntimeRepresentations.discover`), and a declaration's are collected once and kept while it is the same object
 * (`TypedProgramAssembler.registerProgramTypes`, `SessionState.programTypeUses`). What is registered already stays as it is, so
 * registering the same uses again changes nothing. Whether an instance needs an owner, or a map which one, reads the program's
 * declarations, so that is decided when the uses are registered.
 *
 * The walk makes the uses when it first meets something to register, so types that reach nothing (most of them) give null and
 * cost no allocation. Settled uses keep the owners they resolved to while nothing owners are decided from changes
 * (`ResolvedOwners`), so a declaration a build keeps asks for its owners again without deciding them.
 */
typedef ReflectedEnumUse = {
	final type:CompilerType;
	final span:compiler.core.Source.SourceSpan;
	final bareEnumId:Int;
	final reflectiveName:String;
}

class ProgramTypeUses {
	/** The typed object a declaration's uses were made of: a function, the natives, or a class's fields. */
	public var source(default, null):Null<Any> = null;

	public var structures(default, null):Null<Array<TypedAnonymous>> = null;

	var structureNames:Null<Map<String, Bool>> = null;
	var enumNames:Null<Array<String>> = null;
	var enumTypes:Null<Array<CompilerType>> = null;

	/** Each class instance with arguments, and each map, in the order the walk for generic owners meets it. */
	var owners:Null<Array<CompilerType>> = null;

	/** What `owners` last resolved to (`register`), and at which state of what owners are decided from; null for none. */
	var resolved:Null<ResolvedOwners> = null;

	/** Structures and enum instances that still hold a type variable: registered once typing settles them. */
	var waitingStructures:Null<Array<CompilerType>> = null;

	var waitingEnums:Null<Array<CompilerType>> = null;

	/** Whether these types reach any `Enum` nominal (used to skip full field reflection walks when none is present). */
	public var hasReflectedEnums(default, null) = false;

	/**
	 * Cached deduplicated enum reflections discovered while walking `classDecl.fields` or `typedNatives`, populated
	 * lazily on first reflection walk while `settled` holds.
	 */
	public var cachedReflected(default, null):Null<Array<ReflectedEnumUse>> = null;

	/** True once `cachedReflected` has been populated for this uses record. */
	public var cachedReflectedReady(default, null) = false;

	public function setCachedReflected(entries:Null<Array<ReflectedEnumUse>>):Void {
		cachedReflected = entries;
		cachedReflectedReady = true;
	}

	/**
	 * Whether these are a function of the types alone, which a later build may keep: none of the types holds a type variable or an
	 * open structure, which typing settles later.
	 */
	public var settled(default, null) = true;

	function new() {}

	/**
	 * Adds what `type` gives all three registries to `uses`, made when `type` gives anything; for a declaration's types, whose uses
	 * are kept only when settled.
	 */
	public static function add(session:TypingSession, uses:Null<ProgramTypeUses>,
			type:CompilerType):Null<ProgramTypeUses> {
		// Most declared types are bare non-enums, and every kept declaration without uses has its types walked again each build.
		switch type {
			case TInstance(NominalKind.Enum, _, arguments):
				var into = uses ?? new ProgramTypeUses();
				uses = into;
				into.hasReflectedEnums = true;
				if (arguments.length == 0)
					return uses;
			default:
				if (bare(type))
					return uses;
				if ((uses == null || !uses.hasReflectedEnums) && mentionsEnum(type, null)) {
					var into = uses ?? new ProgramTypeUses();
					uses = into;
					into.hasReflectedEnums = true;
				}
		}
		if (Monomorphs.contains(type) || session.monomorphs.mentionsOpen(type)) {
			var into = uses ?? new ProgramTypeUses();
			uses = into;
			into.settled = false;
		}
		uses = addStructures(session, uses, reached(type));
		uses = addEnums(session, uses, type, null);
		// Owners are explored once per type.
		return addOwners(session, uses, type, null);
	}

	static function mentionsEnum(type:CompilerType, seen:Null<Array<Array<AnonymousField>>>):Bool
		return switch type {
			case TInstance(NominalKind.Enum, _, _): true;
			case TInstance(_, _, arguments):
				for (argument in arguments)
					if (mentionsEnum(argument, seen))
						return true;
				false;
			case TAbstract(_, arguments, representation):
				for (argument in arguments)
					if (mentionsEnum(argument, seen))
						return true;
				mentionsEnum(representation, seen);
			case TNullable(element), TArray(element), TIterator(element):
				mentionsEnum(element, seen);
			case TMap(key, value):
				mentionsEnum(key, seen) || mentionsEnum(value, seen);
			case TFunction(arguments, result, _):
				for (argument in arguments)
					if (mentionsEnum(argument, seen))
						return true;
				mentionsEnum(result, seen);
			case TAnonymous(_, fields):
				var visited = seen == null ? [] : seen;
				if (visited.indexOf(fields) >= 0)
					return false;
				visited.push(fields);
				var found = false;
				for (field in fields)
					if (mentionsEnum(field.type, visited)) {
						found = true;
						break;
					}
				visited.pop();
				found;
			default: false;
		};

	/** Whether `type` holds nothing a registry takes: no structure, type argument, container or function, nor a type variable. */
	static function bare(type:CompilerType):Bool
		return switch type {
			case TInstance(_, _, arguments): arguments.length == 0;
			case TInt | TInt64 | TBool | TFloat | TString | TBytes | THlBytes | TDynamic | TNativeAbstract(_)
				| TNativeScalar(_) | TNever
				| TRange | TVoid | TTypeParameter(_, _) | TNull: true;
			default: false;
		};

	/** An empty uses record, for a declaration group that produced no uses (`TypedProgramAssembler.registerAliasTypes`). */
	public static function empty():ProgramTypeUses
		return new ProgramTypeUses();

	/** What `type`'s structures give the program, or null for nothing. */
	public static function structuresOf(session:TypingSession, type:CompilerType):Null<ProgramTypeUses>
		return addStructures(session, null, reached(type));

	/** The enum specializations `type` reaches, or null for none. */
	public static function enumsOf(session:TypingSession, type:CompilerType):Null<ProgramTypeUses>
		return addEnums(session, null, type, null);

	/** Marks the uses as made of `source`. */
	public function madeOf(source:Any):ProgramTypeUses {
		this.source = source;
		return this;
	}

	/** Whether these uses name no structure, enum, owner or deferred type variable. */
	public inline function isEmpty():Bool
		return structures == null && enumNames == null && owners == null && waitingStructures == null
			&& waitingEnums == null;

	/** `--check-reuse`: whether `other`, made afresh of the same source, names what these do, in the same order. */
	public static function same(left:Null<ProgramTypeUses>, right:Null<ProgramTypeUses>):Bool {
		var leftEmpty = left == null || left.isEmpty(), rightEmpty = right == null || right.isEmpty();
		if (leftEmpty || rightEmpty)
			return leftEmpty == rightEmpty;
		var knownLeft:ProgramTypeUses = cast left, knownRight:ProgramTypeUses = cast right;
		return sameNames([for (structure in knownLeft.structures ?? []) structure.name],
			[for (structure in knownRight.structures ?? []) structure.name])
			&& sameNames(knownLeft.enumNames ?? [], knownRight.enumNames ?? [])
			&& sameNames([for (type in knownLeft.owners ?? []) compiler.semantic.SemanticSignature.type(type)],
			[for (type in knownRight.owners ?? []) compiler.semantic.SemanticSignature.type(type)]);
	}

	static function sameNames(left:Array<String>, right:Array<String>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	/**
	 * Registers all of the uses with `session`; `origin` is what a map's owner is recorded as a runtime dependency of. Settled uses
	 * ask again for the owners they resolved to while what owners are decided from is as it was then
	 * (`TypingSession.ownerDecisionsVersion`); with `check` (`--check-reuse`) they decide them again, which must give the same.
	 * Uses no one registers again (`again` false) keep no owners.
	 */
	public function register(session:TypingSession, origin:Null<String>, check:Bool, again:Bool = true):Void {
		if (isEmpty())
			return;
		registerStructures(session);
		registerEnums(session);
		var owners = this.owners;
		if (owners == null)
			return;
		var version = settled && again ? session.ownerDecisionsVersion() : -1, kept = resolved;
		if (kept != null && (version < 0 || kept.version != version))
			kept = null;
		if (kept != null && !check) {
			kept.askAgain(session, origin);
			return;
		}
		var made = version < 0 ? null : new ResolvedOwners(version),
			aliases = made == null ? null : made.aliases;
		for (type in owners)
			switch type {
				case TMap(key, value):
					var owner = session.mapOwner(key, value);
					if (owner != null) {
						if (origin != null)
							session.runtimeDependencyTracker.record(origin, owner);
						var specialized = session.representation.specializedMapOwner(owner, key, value, aliases);
						if (made != null)
							made.add(owner, specialized);
					}
				default:
					var specialized = session.representation.genericOwner(type, aliases);
					if (made != null && specialized != null)
						made.add(null, specialized);
			}
		if (kept != null && made != null && !kept.same(made))
			throw new compiler.core.InternalError('--check-reuse: the owners kept for the types of "${origin ?? "the natives"}" '
				+ 'are not those they resolve to');
		if (made != null)
			resolved = made;
	}

	/** Gives the program each of the structures it does not have yet. */
	public function registerStructures(session:TypingSession):Void {
		var structures = this.structures, waiting = waitingStructures;
		if (structures != null)
			for (structure in structures)
				addStructure(session, structure.name, structure.fields);
		if (waiting != null) {
			var expectedOutput = session.output;
			for (type in waiting)
				session.monomorphs.whenKnown(type, () -> {
					if (session.output != expectedOutput || expectedOutput.closed)
						throw new compiler.core.InternalError("Deferred structure registration ran after its typing unit ended");
					var settled = structuresOf(session, session.monomorphs.settled(type));
					if (settled != null)
						settled.registerStructures(session);
				});
		}
	}

	/** Gives the program structure `name`, unless it has it. */
	public static function addStructure(session:TypingSession, name:String, fields:Array<AnonymousField>):Void
		if (!session.anonymousTypes.exists(name)) {
			session.anonymousTypes.set(name, fields);
			session.noteAddedAnonymousType(name, fields);
		}

	/**
	 * Asks for each of the enum specializations, recording those of a body for its unit: a unit typed by a build that does not
	 * lower it names them before it has IR to name them in (`ModuleUnit.enumSpecializations`).
	 */
	public function registerEnums(session:TypingSession):Void {
		var names = enumNames, types = enumTypes, waiting = waitingEnums;
		if (names != null && types != null)
			for (index in 0...names.length) {
				var name = names[index];
				session.discoverEnum(name, types[index]);
				if (session.inBody() && name.indexOf(compiler.types.typing.enums.EnumRuntimeType.SEPARATOR) >= 0)
					session.output.records.recordEnumSpecialization(session.currentContext.name, name);
			}
		if (waiting != null) {
			var expectedOutput = session.output;
			for (type in waiting)
				session.monomorphs.whenKnown(type, () -> {
					if (session.output != expectedOutput || expectedOutput.closed)
						throw new compiler.core.InternalError("Deferred enum registration ran after its typing unit ended");
					var settled = enumsOf(session, session.monomorphs.settled(type));
					if (settled != null)
						settled.registerEnums(session);
				});
		}
	}

	/** `type` with a type variable already filled replaced by its type, so a structure is registered under its final name. */
	static function reached(type:CompilerType):CompilerType
		return Monomorphs.contains(type) && !Monomorphs.containsUnbound(type) ? Monomorphs.resolve(type) : type;

	static function addStructures(session:TypingSession, uses:Null<ProgramTypeUses>,
			type:CompilerType):Null<ProgramTypeUses>
		return switch type {
			// An open literal structure is registered when it is closed, under its final name (`MonomorphFrames`).
			case TAnonymous(name, _) if (Monomorphs.isOpenStructureName(name)): uses;
			// A structure that mentions a type variable is named after its fields once they are known (`Monomorphs.resolve`).
			case TAnonymous(_, _) if (Monomorphs.containsUnbound(type)):
				var into = uses ?? new ProgramTypeUses();
				uses = into;
				into.waitingStructures = pushed(into.waitingStructures, type);
				uses;
			case TAnonymous(name, fields):
				var into = uses ?? new ProgramTypeUses();
				uses = into;
				if (into.addStructureUse(name, fields))
					for (field in fields)
						uses = addStructures(session, uses, field.type);
				uses;
			case TNullable(element), TArray(element), TIterator(element): addStructures(session, uses, element);
			case TKeyPath(root, value, _):
				var into = uses ?? new ProgramTypeUses();
				uses = into;
				into.addStructureUse(compiler.types.KeyPathType.descriptorName(root, value),
					compiler.types.KeyPathType.fields(root, value));
				addStructures(session, addStructures(session, uses, root), value);
			case TMap(key, value): addStructures(session, addStructures(session, uses, key), value);
			case TFunction(arguments, result, _):
				for (argument in arguments)
					uses = addStructures(session, uses, argument);
				addStructures(session, uses, result);
			case TInstance(_, _, arguments):
				for (argument in arguments)
					uses = addStructures(session, uses, argument);
				uses;
			default: uses;
		};

	function addStructureUse(name:String, fields:Array<AnonymousField>):Bool {
		var names = structureNames;
		if (names == null) {
			names = [];
			structureNames = names;
		}
		if (names.exists(name))
			return false;
		names.set(name, true);
		structures = pushed(structures, {name: name, fields: fields});
		return true;
	}

	static function addEnums(session:TypingSession, uses:Null<ProgramTypeUses>, type:CompilerType,
			seen:Null<Array<Array<AnonymousField>>>):Null<ProgramTypeUses>
		return switch type {
			case TInstance(NominalKind.Enum, _, arguments) if (arguments.length > 0):
				// An argument a type variable or an open literal structure still holds open is known when the body is typed (`Some(null)`,
				// `None`, `Some({a: 1})`).
				if (Monomorphs.containsUnbound(type) || session.monomorphs.mentionsOpen(type)) {
					var into = uses ?? new ProgramTypeUses();
					uses = into;
					into.waitingEnums = pushed(into.waitingEnums, type);
				} else {
					var resolved = Monomorphs.resolve(type);
					if (!session.representation.containsTypeParameter(resolved, [])) {
						var enumName = EnumRuntimeType.name(resolved);
						if (enumName == null)
							throw new InternalError("Expected enum runtime type name");
						var into = uses ?? new ProgramTypeUses();
						uses = into;
						into.enumNames = pushed(into.enumNames, enumName);
						into.enumTypes = pushed(into.enumTypes, resolved);
					}
				}
				uses;
			// Arguments contribute to identity, not necessarily storage. The instantiated payloads are discovered when the
			// specialization's declaration is registered.
			case TInstance(_, _, _): uses;
			case TAbstract(_, _, representation): addEnums(session, uses, representation, seen);
			case TNullable(element), TArray(element), TIterator(element): addEnums(session, uses, element, seen);
			case TMap(key, value),
				TKeyPath(key, value, _): addEnums(session, addEnums(session, uses, key, seen), value, seen);
			case TFunction(arguments, result, _):
				for (argument in arguments)
					uses = addEnums(session, uses, argument, seen);
				addEnums(session, uses, result, seen);
			case TAnonymous(_, fields):
				var within = seen == null ? [] : seen;
				if (within.indexOf(fields) < 0) {
					within.push(fields);
					for (field in fields)
						uses = addEnums(session, uses, field.type, within);
					within.pop();
				}
				uses;
			default: uses;
		};

	static function addOwners(session:TypingSession, uses:Null<ProgramTypeUses>, type:CompilerType,
			explored:Null<Array<Array<AnonymousField>>>):Null<ProgramTypeUses>
		return switch type {
			case TInstance(kind, _, arguments):
				if (kind == NominalKind.Class && arguments.length > 0) {
					var into = uses ?? new ProgramTypeUses();
					uses = into;
					into.owners = pushed(into.owners, type);
				}
				for (argument in arguments)
					uses = addOwners(session, uses, argument, explored);
				uses;
			case TAbstract(_, arguments, representation):
				for (argument in arguments)
					uses = addOwners(session, uses, argument, explored);
				addOwners(session, uses, representation, explored);
			case TNullable(inner), TArray(inner), TIterator(inner): addOwners(session, uses, inner, explored);
			case TMap(key, value):
				var into = uses ?? new ProgramTypeUses();
				uses = into;
				into.owners = pushed(into.owners, type);
				addOwners(session, addOwners(session, uses, key, explored), value, explored);
			case TKeyPath(root, value, _): addOwners(session, addOwners(session, uses, root, explored), value,
				explored);
			case TFunction(arguments, result, _):
				for (argument in arguments)
					uses = addOwners(session, uses, argument, explored);
				addOwners(session, uses, result, explored);
			case TAnonymous(_, fields):
				var seen = explored == null ? [] : explored;
				if (seen.indexOf(fields) < 0) {
					seen.push(fields);
					for (field in fields)
						uses = addOwners(session, uses, field.type, seen);
				}
				uses;
			default: uses;
		};

	/**
	 * Adds each map `type` holds to `uses`' owners, for the types of a function's body: a map the body holds without operating on
	 * it (a null, a local it only passes on, an omitted optional argument) still lowers to the class it is an instance of.
	 */
	public static function addBodyMaps(session:TypingSession, uses:Null<ProgramTypeUses>,
			type:CompilerType):Null<ProgramTypeUses>
		return addMaps(session, uses, type, null);

	static function addMaps(session:TypingSession, uses:Null<ProgramTypeUses>, type:CompilerType,
			explored:Null<Array<Array<AnonymousField>>>):Null<ProgramTypeUses>
		return switch type {
			case TMap(key, value):
				var into = uses ?? new ProgramTypeUses();
				into.owners = pushed(into.owners, type);
				if (Monomorphs.contains(type) || session.monomorphs.mentionsOpen(type))
					into.settled = false;
				addMaps(session, addMaps(session, into, key, explored), value, explored);
			case TMonomorph(cell) if (cell.bound != null): addMaps(session, uses, cell.bound, explored);
			case TInstance(_, _, arguments):
				for (argument in arguments)
					uses = addMaps(session, uses, argument, explored);
				uses;
			case TAbstract(_, arguments, representation):
				for (argument in arguments)
					uses = addMaps(session, uses, argument, explored);
				addMaps(session, uses, representation, explored);
			case TNullable(inner), TArray(inner), TIterator(inner): addMaps(session, uses, inner, explored);
			case TKeyPath(root, value, _): addMaps(session, addMaps(session, uses, root, explored), value, explored);
			case TFunction(arguments, result, _):
				for (argument in arguments)
					uses = addMaps(session, uses, argument, explored);
				addMaps(session, uses, result, explored);
			case TAnonymous(_, fields):
				var seen = explored == null ? [] : explored;
				if (seen.indexOf(fields) < 0) {
					seen.push(fields);
					for (field in fields)
						uses = addMaps(session, uses, field.type, seen);
				}
				uses;
			default: uses;
		};

	static function pushed<T>(list:Null<Array<T>>, value:T):Array<T> {
		var result = list == null ? [] : list;
		result.push(value);
		return result;
	}
}

/**
 * What registering a `ProgramTypeUses`' owners asked for (`ProgramTypeUses.register`) while what owners are decided from was at
 * `version` (`TypingSession.ownerDecisionsVersion`): in order, each map's class and each owner, with the signatures it was named
 * by. Asking for them again does what deciding them again at the same version does.
 */
private class ResolvedOwners {
	public final version:Int;

	/** The signatures the owners were named by, all in order (`TypeRepresentation.genericOwner`). */
	public final aliases:Array<String> = [];

	/** Per request, the class a map is an instance of (`TypingSession.mapOwner`); null for a class instance. */
	final classes:Array<Null<String>> = [];

	/** Per request, its owner; null for a map whose class needs none. */
	final owners:Array<Null<GenericOwnerRepresentation>> = [];

	/** Per request, where its signatures end in `aliases`. */
	final aliasEnds:Array<Int> = [];

	/**
	 * The symbols of `aliases` and of each owner's name (none for a request without one): a kept declaration asks again in
	 * every build, and naming a symbol by its text takes the symbol table's lock each time.
	 */
	final aliasSymbols:Array<SymbolId> = [];

	final ownerSymbols:Array<SymbolId> = [];

	public function new(version:Int)
		this.version = version;

	/** Adds a request that asked for `owner` (a map's of `mapClass`), named by the signatures `aliases` got since the last. */
	public function add(mapClass:Null<String>, owner:Null<GenericOwnerRepresentation>):Void {
		classes.push(mapClass);
		owners.push(owner);
		ownerSymbols.push(owner == null ? SymbolId.NONE : SymbolTable.intern(owner.name));
		for (index in aliasSymbols.length...aliases.length)
			aliasSymbols.push(SymbolTable.intern(aliases[index]));
		aliasEnds.push(aliases.length);
	}

	/** Asks `session` again for each owner, and records each map's class as a runtime dependency of `origin`, in order. */
	public function askAgain(session:TypingSession, origin:Null<String>):Void {
		var from = 0;
		for (index in 0...owners.length) {
			var mapClass = classes[index], owner = owners[index], to = aliasEnds[index];
			if (mapClass != null && origin != null)
				session.runtimeDependencyTracker.record(origin, mapClass);
			if (owner != null)
				session.representation.askAgain(owner, ownerSymbols[index], aliases, aliasSymbols, from, to);
			from = to;
		}
	}

	/** `--check-reuse`: whether `other`, resolved afresh from the same uses, asks for what these do, in the same order. */
	public function same(other:ResolvedOwners):Bool {
		if (other.owners.length != owners.length || other.aliases.length != aliases.length)
			return false;
		for (index in 0...owners.length) {
			var owner = owners[index], otherOwner = other.owners[index];
			if (classes[index] != other.classes[index] || aliasEnds[index] != other.aliasEnds[index]
				|| (owner == null ? otherOwner != null : otherOwner == null || owner.name != otherOwner.name))
				return false;
		}
		for (index in 0...aliases.length)
			if (aliases[index] != other.aliases[index])
				return false;
		return true;
	}
}
