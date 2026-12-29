package compiler.types.typing;

import compiler.core.StdlibNames;
import compiler.semantic.GeneratedNames;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstFunction;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedFunction;

/**
 * Which members of a generic owner's specialization a program reaches (docs/design/DEMAND_TYPING.md, "Specialization
 * members"). An owner specialization of a class that nothing extends and that implements no interface types and keeps only
 * the members its program reaches: its constructor, its `toString` (which converting any value to text can call), its
 * dynamic methods, its property accessors and its `@:keep` members always, and any other member when typed code reaches it,
 * as a note (`ReachedBodies.reachesOf`) says:
 *
 * - `Owner.member`, a call of the member or the member taken as a value, and `Class.member`, a call of the method on an
 *   instance of the generic class (a method call names the method's declaration): every specialization keeps it;
 * - `MAP_OPERATION` and an operation, an operation on a map (`TCollectionCall`), which lowering makes a call of the map's
 *   owner (`IrMapLowering`): every map owner keeps the members that answer it;
 * - `FIELD_READ` and a name, a read of that field of a `Dynamic` value, or of a `Dynamic` value as a structure with that
 *   field: every such owner keeps the member of that name;
 * - `REFLECTION`, a read of a field whose name is a value (`Reflect.field`) or of a `Dynamic` value as an interface, which
 *   can reach any method: every such owner keeps all of its members. The runtime's own reflection (`runtime.DynamicAccess`)
 *   reads for its callers, which carry the note (`readsForCallers`).
 *
 * The typer types the members the notes of the code it typed ask for, and those the last build's program asked for
 * (`ProgramUnitsMark.memberDemands`); the program's units (`ProgramUnits`) keep, each build, the members its code reaches, so a
 * member no code reaches any longer leaves the program as a fresh build would not have typed it.
 */
class SpecializationMembers {
	/** The prefix of the note of an operation on a map: `$map-op:copy`. */
	public static inline final MAP_OPERATION = "$map-op:";

	/** The prefix of the note of a read of a field of a `Dynamic` value by its name: `$demand:field:copy`. */
	public static inline final FIELD_READ = "$demand:field:";

	/** The note of a read of a field whose name is a value. */
	public static inline final REFLECTION = "$demand:reflect";

	/** The members of a map owner that lowering calls for every map it makes, reads, writes or walks (`IrMapLowering`). */
	static final MAP_ROOTS:Map<String, Bool> = [
		"new" => true,
		"get" => true,
		"set" => true,
		"reserve" => true,
		"size" => true,
		"walkRecord" => true,
		"walkEnd" => true,
		"walkNext" => true,
		"walkKey" => true,
		"walkValue" => true
	];

	/** The natives and functions that read a field of an object, their first argument, by its name, their second. */
	static final BY_NAME_READS:Map<String, Bool> = [
		"runtime.DynamicAccess.field" => true,
		"__reflect_field" => true,
		"__reflect_object_field" => true,
		"runtime.DynamicAccess.nativeField" => true,
		"runtime.DynamicAccess.objectField" => true,
		"Reflect.field" => true
	];

	/** Whether `note` is one of those this class reads: a map operation or a read by name. */
	public static inline function isDemandNote(note:String):Bool
		return StringTools.startsWith(note, "$map-op:") || StringTools.startsWith(note, "$demand:");

	/** Whether `origin`, a generic owner's declaration, is a map's owner, whose members map operations reach. */
	public static inline function isMapOwner(origin:String):Bool
		return origin == StdlibNames.HASH_MAP || origin == StdlibNames.OBJECT_MAP;

	/** Whether member `member` of `declaration`'s specializations waits for code to reach it: an instance method not `alwaysTyped`. */
	public static function waits(declaration:AstClass, member:String):Bool {
		var method = instanceMethod(declaration, member);
		return method != null && !alwaysTyped(declaration, method);
	}

	/** The instance method `member` of `declaration`, or null. */
	public static function instanceMethod(declaration:AstClass, member:String):Null<AstFunction> {
		for (method in declaration.methods)
			if (method.name == member && !method.isStatic)
				return method;
		return null;
	}

	/**
	 * Whether `method` of `declaration` is typed whether or not code reaches it: the constructor, `toString`, a dynamic method
	 * (a field code can assign), a property's accessor, a `@:keep` member, and the members lowering calls on every map.
	 */
	public static function alwaysTyped(declaration:AstClass, method:AstFunction):Bool {
		var name = method.name;
		if (name == "new" || name == "toString" || method.isDynamic == true
			|| compiler.semantic.DemandedBodies.kept(method.metadata))
			return true;
		if (isMapOwner(declaration.name) && MAP_ROOTS.exists(name))
			return true;
		if (StringTools.startsWith(name, "get_") || StringTools.startsWith(name, "set_")) {
			var field = name.removePrefix(name.startsWith("get_") ? "get_" : "set_");
			for (declared in declaration.fields)
				if (declared.name == field && !declared.isStatic)
					return true;
		}
		return false;
	}

	/**
	 * Whether the notes `has` answers ask for member `method` of `owner`, a specialization of `declaration` whose members are on
	 * demand (`DemandDeclarations`).
	 */
	public static function wanted(declaration:AstClass, method:AstFunction, owner:String, has:(String) -> Bool):Bool {
		var name = method.name;
		if (alwaysTyped(declaration, method) || has(REFLECTION) || has(owner + "." + name) || has(FIELD_READ + name)
			|| has(declaration.name + "." + name))
			return true;
		if (isMapOwner(declaration.name))
			for (operation in mapOperations(declaration.name, name))
				if (has(MAP_OPERATION + operation))
					return true;
		return false;
	}

	/**
	 * Gives `note` what function `fn` reaches that concerns the members of specializations of `declarations`
	 * (`DemandDeclarations.concerns`), as typed or as released (`TypedFunction.releasedReaches`); nothing for a general body
	 * (`generalBody`), and no read by name for the runtime's reflection (`readsForCallers`).
	 */
	public static function notesOfFunction(fn:TypedFunction, declarations:DemandDeclarations,
			note:(String) -> Void):Void {
		if (generalBody(fn, declarations))
			return;
		var forCallers = readsForCallers(fn.name);
		function concerning(name:String):Void
			if (declarations.concerns(name) && !(forCallers && name == REFLECTION))
				note(name);
		var released = fn.releasedReaches;
		if (released != null)
			released.follow(concerning, ignore);
		else
			ProgramTyper.ReachedBodies.reachesOfFunction(fn, concerning, ignore);
	}

	/** Gives `note` what field initializer `value` reaches that concerns the members of specializations of `declarations`. */
	public static function notesOfInitializer(value:compiler.types.TypedBody,
			declarations:DemandDeclarations,
			note:(String) -> Void):Void
		value.reaches(name -> if (declarations.concerns(name)) note(name), ignore);

	static function ignore(_:String):Void {}

	/** Specialization `typed` with members `methods`. */
	public static function withMethods(typed:compiler.types.TypedAst.TypedClass,
			methods:Array<TypedFunction>):compiler.types.TypedAst.TypedClass
		return {
			name: typed.name,
			genericParameters: typed.genericParameters,
			specializationOrigin: typed.specializationOrigin,
			specializationArguments: typed.specializationArguments,
			isValue: typed.isValue,
			isFlat: typed.isFlat,
			isPortable: typed.isPortable,
			isNativeValue: typed.isNativeValue,
			isNullSafe: typed.isNullSafe,
			nativeLayouts: typed.nativeLayouts,
			base: typed.base,
			erasedStorage: typed.erasedStorage,
			interfaces: typed.interfaces,
			fields: typed.fields,
			methods: methods,
			span: typed.span
		};

	/**
	 * The map operations (`TCollectionCall`) member `member` of map owner `origin` answers, as lowering calls it for them
	 * (`IrMapLowering.lowerSpecializedMapCall`): `HashMap`'s `keys()` and `values()` give the arrays that `ObjectMap`'s
	 * `keyArray()` and `valueArray()` give.
	 */
	static function mapOperations(origin:String, member:String):Array<String> {
		var hashMap = origin == StdlibNames.HASH_MAP;
		if (member == (hashMap ? "keys" : "keyArray"))
			return ["keys", "keyArray"];
		if (member == (hashMap ? "values" : "valueArray"))
			return ["values", "valueArray", "iterator"];
		return [member];
	}

	/** The note of `operation` on a value of type `receiver`, or null when the receiver is no map. */
	public static function mapOperationNote(receiver:CompilerType, operation:String):Null<String>
		return isMap(receiver) ? MAP_OPERATION + operation : null;

	static function isMap(type:CompilerType):Bool
		return switch type {
			case TMap(_, _): true;
			case TNullable(element): isMap(element);
			case TAbstract(_, _, representation): isMap(representation);
			case TMonomorph(cell):
				var bound = cell.bound;
				bound != null && isMap(bound);
			default: false;
		};

	/**
	 * The demand note of a call of `name` with `fieldName` its second argument when that is a literal: a read of that field by
	 * name, or of a field whose name is a value; null for any other call.
	 */
	public static function callNote(name:String, fieldName:Null<String>):Null<String>
		return !BY_NAME_READS.exists(name) ? null : fieldName != null ? FIELD_READ + fieldName : REFLECTION;

	/** Whether a call of `name` can be a read by name (`callNote`), whose second argument the walk then looks at. */
	public static inline function readsByNameCall(name:String):Bool
		return BY_NAME_READS.exists(name);

	/**
	 * Whether function `name` is the runtime's reflection or `Reflect.field`, whose reads by name are their callers' (the
	 * lowering of a field of a `Dynamic` value, `Reflect`): each caller notes the name it passes (`callNote`).
	 */
	public static inline function readsForCallers(name:String):Bool
		return StringTools.startsWith(name, "runtime.DynamicAccess.") || BY_NAME_READS.exists(name);

	/**
	 * Whether `fn` is an instance member of a `@:generic` class of `declarations` as declared, typed to check it, which never
	 * runs: only its specializations do, and only their notes ask for members. Another generic class keeps its erased class,
	 * whose bodies run for the arguments it shares.
	 */
	public static function generalBody(fn:TypedFunction, declarations:DemandDeclarations):Bool {
		var owner = fn.owner;
		if (fn.isStatic || fn.physicalOwner != null || owner == null)
			return false;
		var declaration = declarations.get(owner);
		return declaration != null && compiler.semantic.GenericSpecializationPolicy.isGeneric(declaration);
	}

	/** The note of a read of field `name` of a value of type `receiver`, or null when it is no read by name. */
	public static inline function fieldNote(receiver:CompilerType, name:String):Null<String>
		return readsByName(receiver) ? FIELD_READ + name : null;

	/** Whether a read of a field of a value of type `receiver` is a read by name: of a `Dynamic` value. */
	public static function readsByName(receiver:CompilerType):Bool
		return switch receiver {
			case TDynamic: true;
			case TNullable(element): readsByName(element);
			case TMonomorph(cell):
				var bound = cell.bound;
				bound != null && readsByName(bound);
			default: false;
		};

	/**
	 * Notes the fields a cast of a value of type `from` to `to` lets code read by name: a `Dynamic` value as a structure, its
	 * fields, or as an interface, any (`REFLECTION`); a reader finds them by name when the object is not of the structure's own
	 * record (`IrStructureAccess`, `IrInterfaceDispatch`).
	 */
	public static function castNotes(from:CompilerType, to:CompilerType, note:(String) -> Void):Void {
		if (!readsByName(from))
			return;
		switch unwrap(to) {
			case TAnonymous(_, fields):
				for (field in fields)
					note(FIELD_READ + field.name);
			case TInstance(NominalKind.Interface, _, _):
				note(REFLECTION);
			default:
		}
	}

	static function unwrap(type:CompilerType):CompilerType
		return switch type {
			case TNullable(element): unwrap(element);
			case TMonomorph(cell):
				var bound = cell.bound;
				bound == null ? type : unwrap(bound);
			default: type;
		};
}

/**
 * The members of one build's owner specializations that wait for code to reach them (`SpecializationMembers`), for the program's
 * units (`ProgramUnits`) and their prune: such a member is the program's while its specialization, as the typer left it, has it,
 * and the program's units ask for it (`dropUnasked`).
 */
class MemberDemands {
	/** The classes whose specializations keep only the members their program reaches. */
	public final declarations:DemandDeclarations;

	final typedClasses:Array<compiler.types.TypedAst.TypedClass>;
	final owners:Map<String, Bool>;
	final checkReuse:Bool;

	/** The members the current owners whose members wait have, made when first asked. */
	var listed:Null<Map<String, Bool>> = null;

	/** The members the prune took out of their specializations (`dropUnasked`). */
	final dropped:Map<String, Bool> = [];

	/**
	 * `classes`, the program's declared classes, `typedClasses`, its typed ones, and `owners`, its current owner specializations;
	 * none of whose members wait with `everyMember` (`TypingRequest.everyMember`).
	 */
	public function new(classes:Array<AstClass>, typedClasses:Array<compiler.types.TypedAst.TypedClass>,
			owners:Map<String, Bool>,
			everyMember:Bool, checkReuse:Bool, ?cachedDeclarations:DemandDeclarations) {
		this.checkReuse = checkReuse;
		declarations = everyMember ? DemandDeclarations.NONE : (cachedDeclarations ?? new DemandDeclarations(classes));
		this.typedClasses = typedClasses;
		this.owners = owners;
	}

	/** The demanded owner-specialization classes currently in `typedClasses`, in order. */
	public function demandedClasses():Array<compiler.types.TypedAst.TypedClass> {
		var list:Array<compiler.types.TypedAst.TypedClass> = [];
		for (typed in typedClasses) {
			var origin = typed.specializationOrigin;
			if (origin != null && declarations.has(origin) && owners.exists(typed.name))
				list.push(typed);
		}
		return list;
	}

	/** Whether unit `name` is a member of a current owner that waits for code to reach it (not `alwaysTyped`). */
	public function waits(name:String, ?fn:TypedFunction):Bool {
		// A typed specialization already names both the receiver and the declared method. Only bare unit
		// names (including notes from a previous build) and generated helpers need the spelling decoded.
		if (fn != null && fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Specialization) {
			var receiver = fn.physicalOwner, origin = fn.origin;
			if (receiver != null && origin != null) {
				var waiting = owners.exists(receiver) && declarations.waits(origin);
				if (checkReuse && waiting != waitsByName(name))
					throw new compiler.core.InternalError('--check-reuse: member demand differs for $name from $origin');
				return waiting;
			}
		}
		return GeneratedNames.inOwnerSpecialization(name) && waitsByName(name);
	}

	function waitsByName(name:String):Bool {
		// In bytes: a body edit asks this of every unit, and `splitOnceLast` would add a record and a second owner string.
		var bytes = name.utf8Bytes(), split = bytes.lastIndexOf(">.");
		if (split < 0)
			return false;
		var declaration = declarationOf(bytes.take(split + 1));
		return declaration != null && SpecializationMembers.waits(declaration, bytes.drop(split + 2));
	}

	/** Whether unit `name` is the program's as far as the members of owner specializations go: no member that waits, or one its specialization has. */
	public function stays(name:String, ?fn:TypedFunction):Bool
		return !waits(name, fn) || (members().exists(name) && !dropped.exists(name));

	/**
	 * Takes out of the specializations of `typedClasses` whose members wait the members the program's units do not ask for
	 * (`unitNotes`, by unit, `ProgramUnitsMark.unitNotes`), by what its other units reach and what the members asked for reach
	 * in turn; gives each specialization it changed with its index.
	 */
	public function dropUnasked(unitNotes:Map<String, Array<String>>):Array<{
		index:Int,
		typed:compiler.types.TypedAst.TypedClass
	}> {
		var demanded:Array<Int> = [];
		for (index in 0...typedClasses.length) {
			var typed = typedClasses[index], origin = typed.specializationOrigin;
			if (origin != null && declarations.has(origin) && owners.exists(typed.name))
				demanded.push(index);
		}
		if (demanded.length == 0)
			return [];
		var asked:Map<String, Bool> = [], wanted:Map<String, Bool> = [];
		for (unit => notes in unitNotes)
			if (!waits(unit))
				for (note in notes)
					asked.set(note, true);
		var has = (note:String) -> asked.exists(note), found = true;
		while (found) {
			found = false;
			for (index in demanded) {
				var typed = typedClasses[index], declaration = declarationOf(typed.name);
				if (declaration == null)
					continue;
				for (fn in typed.methods) {
					if (wanted.exists(fn.name))
						continue;
					var method = SpecializationMembers.instanceMethod(declaration,
						fn.name.utf8Bytes().drop(typed.name.byteLength() + 1));
					if (method == null || SpecializationMembers.wanted(declaration, method, typed.name, has)) {
						wanted.set(fn.name, true);
						var notes = unitNotes.get(fn.name);
						if (notes != null)
							for (note in notes)
								asked.set(note, true);
						found = true;
					}
				}
			}
		}
		var changed = [];
		for (index in demanded) {
			var typed = typedClasses[index], methods = [for (fn in typed.methods) if (wanted.exists(fn.name)) fn];
			if (methods.length == typed.methods.length)
				continue;
			for (fn in typed.methods)
				if (!wanted.exists(fn.name))
					dropped.set(fn.name, true);
			changed.push({index: index, typed: SpecializationMembers.withMethods(typed, methods)});
		}
		return changed;
	}

	function members():Map<String, Bool> {
		var known = listed;
		if (known == null) {
			known = [];
			for (typed in typedClasses) {
				var origin = typed.specializationOrigin;
				if (origin != null && declarations.has(origin) && owners.exists(typed.name))
					for (fn in typed.methods)
						known.set(fn.name, true);
			}
			listed = known;
		}
		return known;
	}

	function declarationOf(owner:String):Null<AstClass> {
		if (!owners.exists(owner))
			return null;
		var origin = GeneratedNames.ownerSpecializationDeclaration(owner);
		return origin == null ? null : declarations.get(origin);
	}
}

/**
 * The classes whose specializations keep only the members their program reaches (`SpecializationMembers`): generic, neither
 * extern nor abstract, kept whole by no `@:keep`, with no base and no interface, and that no class extends. Every member of a
 * class with a base, an interface or a subclass can be reached by dispatch.
 */
class DemandDeclarations {
	/** None, for a build that types every member (`TypingRequest.everyMember`). */
	public static final NONE = new DemandDeclarations([]);

	final byName:Map<String, AstClass> = [];

	/** Each declared instance method by `Class.member`. Presence means a call concerns it, the value says whether it waits. */
	final memberNames:Map<String, Bool> = [];

	/** Those of `classes`, the program's declared classes. */
	public function new(classes:Array<AstClass>) {
		var extended:Map<String, Bool> = [];
		for (declaration in classes)
			switch declaration.base {
				case NamedType(base), AppliedType(base, _):
					extended.set(base, true);
				default:
			}
		for (declaration in classes)
			if (declaration.typeParameters.length > 0 && declaration.isExtern != true && declaration.isAbstract != true
				&& declaration.base == null && declaration.interfaces.length == 0
				&& !compiler.semantic.DemandedBodies.kept(declaration.metadata) && !extended.exists(declaration.name)) {
				byName.set(declaration.name, declaration);
				for (method in declaration.methods)
					if (!method.isStatic)
						memberNames.set(declaration.name + "." + method.name,
							!SpecializationMembers.alwaysTyped(declaration, method));
			}
	}

	public inline function waits(origin:String):Bool
		return memberNames.get(origin) ?? false;

	/** Whether class `name` is one of them. */
	public inline function has(name:String):Bool
		return byName.exists(name);

	/** Class `name`, when it is one of them. */
	public inline function get(name:String):Null<AstClass>
		return byName.get(name);

	/**
	 * Whether note `note` concerns their specializations' members: a demand note (`SpecializationMembers.isDemandNote`), a member of
	 * an owner specialization (`Owner.member`) or a method of one of them (`Class.member`).
	 */
	public function concerns(note:String):Bool
		return SpecializationMembers.isDemandNote(note) || memberNames.exists(note)
			|| (GeneratedNames.inOwnerSpecialization(note) && lastMemberAfterOwner(note));

	/** Whether the last `>.` of `note` comes after its start: an owner is before it. */
	static inline function lastMemberAfterOwner(note:String):Bool
		return note.utf8Bytes().lastIndexOf(">.") > 0;
}
