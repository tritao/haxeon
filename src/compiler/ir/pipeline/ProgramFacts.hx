package compiler.ir.pipeline;

import compiler.core.InternalError;
import compiler.core.StdlibNames;
import compiler.ir.model.Ir.IrType;
import compiler.types.TypedAst.TypedClass;
import compiler.types.TypedAst.TypedEnum;
import compiler.types.TypedAst.TypedInterface;
import compiler.types.TypedAst.TypedProgram;

/**
 * What the IR generator and the IR passes know about the whole typed program, derived from it once per build: enum layouts, which
 * classes are value classes, class bases, generic owners, equatable and observable hierarchies and interface contracts. Immutable
 * once built; `difference` compares two by their parts, and `inputState` renders all of it as one text, which `--check-reuse` holds
 * the comparison to.
 */
class ProgramFacts {
	public var enumConstructorCounts:Map<String, Int> = [];
	public var enumEquatableTypes:Map<String, Bool> = [];
	public var enumPayloadTypes:Map<String, Bool> = [];

	/**
	 * For each enum with a payload of type `Void`, whether each payload of each constructor is one: a `Void` payload has no
	 * storage, so the IR enum leaves it out (`IrProgramAssembler.enumsFrom`) and reading it gives the unit value.
	 */
	public var enumVoidPayloads:Map<String, Array<Array<Bool>>> = [];
	public var valueClasses:Map<String, Bool> = [];
	public var classBases:Map<String, String> = [];
	public var genericOwnerAliases:Map<String, String> = [];

	public var typedInterfaceContracts:Map<String, TypedInterface> = [];
	public var genericClasses:Map<String, Bool> = [];
	public var genericOwnerOrigins:Map<String, String> = [];
	public var equatableTypes:Map<String, Bool> = [];
	public var observableClasses:Map<String, Bool> = [];
	public var observableStateOwners:Map<String, String> = [];
	public var observableFieldBits:Map<String, Map<String, Int>> = [];

	/** The classes added. The facts keep no declaration: a declaration holds its methods' typed bodies, which die with typing. */
	final addedClasses:Map<String, Bool> = [];

	/**
	 * The names of each added class's own observable fields (physical, not static, not `@:unobservable`), in declaration
	 * order, for its subclasses' field bits; a class with none has no entry.
	 */
	final ownObservedFields:Map<String, Array<String>> = [];

	final interfaceBases:Map<String, Array<String>> = [];

	/** The native ABI the program's C types take their widths from (`HxiAbi.forTarget`); "" for none. */
	public var nativeAbiTarget = "";

	/** Derived on every build, like the binding it replaces; keeping it on the identity of the typed program is the compiler-architecture M4 item. */
	public static function of(typed:TypedProgram):ProgramFacts {
		var facts = new ProgramFacts();
		for (enumDecl in typed.enums)
			facts.addEnum(enumDecl);
		for (interfaceDecl in typed.interfaces)
			facts.addInterface(interfaceDecl);
		var byName = [for (classDecl in typed.classes) classDecl.name => classDecl];
		function add(classDecl:TypedClass):Void {
			if (facts.addedClasses.exists(classDecl.name))
				return;
			var base = classDecl.base == null ? null : byName.get(classDecl.base);
			if (base != null)
				add(base);
			facts.addClass(classDecl);
		}
		for (classDecl in typed.classes)
			add(classDecl);
		facts.genericOwnerAliases = typed.genericOwnerAliases;
		facts.nativeAbiTarget = typed.nativeAbiTarget;
		return facts;
	}

	/** The specialized owner `genericOwnerAliases` names for `type`. */
	public function genericOwnerAlias(type:compiler.types.Type.CompilerType):Null<String>
		return genericOwnerAliases.get(compiler.semantic.SemanticSignature.type(type));

	/** No classes, enums or interfaces: for code that lowers types or runs a pass on a program built by hand. */
	public static function empty():ProgramFacts
		return new ProgramFacts();

	function new() {}

	/**
	 * Everything the IR passes read from this class, as one comparable text: the facts `addEnum`, `addInterface` and
	 * `addClass` derive from the typed program, and the target flags. The state a build produces while generating (generated
	 * objects, flat and inline value objects, serials) is not an input and is not part of it.
	 */
	public function inputState(profile:TargetProfile):String {
		var out = new StringBuf();
		function section(label:String, keys:Array<String>, render:String->String):Void {
			keys.sort(Reflect.compare);
			out.add(label + "{");
			for (key in keys)
				out.add(key.length + ":" + key + "=" + render(key) + ",");
			out.add("}\n");
		}
		function flag(value:Null<Bool>):String {
			if (value == null)
				throw new InternalError("Missing Boolean fact while computing pipeline inputs");
			return value ? "1" : "0";
		}
		function text(value:Null<String>):String
			return value == null ? "-" : value.length + ":" + value;
		section("enumConstructorCounts", [for (key in enumConstructorCounts.keys()) key],
			key -> Std.string(enumConstructorCounts.get(key)));
		section("enumEquatableTypes", [for (key in enumEquatableTypes.keys()) key],
			key -> flag(enumEquatableTypes.get(key)));
		section("enumPayloadTypes", [for (key in enumPayloadTypes.keys()) key], key -> flag(enumPayloadTypes.get(key)));
		section("enumVoidPayloads", [for (key in enumVoidPayloads.keys()) key],
			key -> voidPayloadsText(enumVoidPayloads.get(key)));
		section("valueClasses", [for (key in valueClasses.keys()) key], key -> flag(valueClasses.get(key)));
		section("classBases", [for (key in classBases.keys()) key], key -> text(classBases.get(key)));
		section("genericOwnerAliases", [for (key in genericOwnerAliases.keys()) key],
			key -> text(genericOwnerAliases.get(key)));
		section("genericClasses", [for (key in genericClasses.keys()) key], key -> flag(genericClasses.get(key)));
		section("genericOwnerOrigins", [for (key in genericOwnerOrigins.keys()) key],
			key -> text(genericOwnerOrigins.get(key)));
		section("equatableTypes", [for (key in equatableTypes.keys()) key], key -> flag(equatableTypes.get(key)));
		section("observableClasses", [for (key in observableClasses.keys()) key],
			key -> flag(observableClasses.get(key)));
		section("observableStateOwners", [for (key in observableStateOwners.keys()) key],
			key -> text(observableStateOwners.get(key)));
		section("observableFieldBits", [for (key in observableFieldBits.keys()) key], key -> {
			var bits = observableFieldBits.get(key);
			if (bits == null)
				throw new InternalError('Missing Observable field facts for "$key"');
			var names = [for (name in bits.keys()) name];
			names.sort(Reflect.compare);
			[for (name in names) name + ":" + bits.get(name)].join(";");
		});
		section("typedInterfaceContracts", [for (key in typedInterfaceContracts.keys()) key],
			key -> Std.string(typedInterfaceContracts.get(key)));
		out.add("nativeAbiTarget{" + nativeAbiTarget + "}");
		out.add("target{" + profile.key() + "}");
		return out.toString();
	}

	/**
	 * The first part of `inputState` that reads otherwise in `other`, by its label, or null when every part reads the same: the
	 * pipeline's root compares the facts so, without rendering them, and `--check-reuse` holds the answer to the texts.
	 */
	public function difference(other:ProgramFacts):Null<String> {
		if (other == this)
			return null;
		if (nativeAbiTarget != other.nativeAbiTarget)
			return "nativeAbiTarget";
		if (!sameCounts(enumConstructorCounts, other.enumConstructorCounts))
			return "enumConstructorCounts";
		if (!sameFlags(enumEquatableTypes, other.enumEquatableTypes))
			return "enumEquatableTypes";
		if (!sameFlags(enumPayloadTypes, other.enumPayloadTypes))
			return "enumPayloadTypes";
		if (!sameVoidPayloads(enumVoidPayloads, other.enumVoidPayloads))
			return "enumVoidPayloads";
		if (!sameFlags(valueClasses, other.valueClasses))
			return "valueClasses";
		if (!sameTexts(classBases, other.classBases))
			return "classBases";
		if (!sameTexts(genericOwnerAliases, other.genericOwnerAliases))
			return "genericOwnerAliases";
		if (!sameFlags(genericClasses, other.genericClasses))
			return "genericClasses";
		if (!sameTexts(genericOwnerOrigins, other.genericOwnerOrigins))
			return "genericOwnerOrigins";
		if (!sameFlags(equatableTypes, other.equatableTypes))
			return "equatableTypes";
		if (!sameFlags(observableClasses, other.observableClasses))
			return "observableClasses";
		if (!sameTexts(observableStateOwners, other.observableStateOwners))
			return "observableStateOwners";
		if (!sameFieldBits(observableFieldBits, other.observableFieldBits))
			return "observableFieldBits";
		if (!sameContracts(typedInterfaceContracts, other.typedInterfaceContracts))
			return "typedInterfaceContracts";
		return null;
	}

	static function sameCounts(a:Map<String, Int>, b:Map<String, Int>):Bool {
		if (a == b)
			return true;
		var count = 0;
		for (key => value in a) {
			if (b.get(key) != value)
				return false;
			count++;
		}
		return sizeOf(b) == count;
	}

	static function sameFlags(a:Map<String, Bool>, b:Map<String, Bool>):Bool {
		if (a == b)
			return true;
		var count = 0;
		for (key => value in a) {
			if (b.get(key) != value)
				return false;
			count++;
		}
		return sizeOf(b) == count;
	}

	static function sameTexts(a:Map<String, String>, b:Map<String, String>):Bool {
		if (a == b)
			return true;
		var count = 0;
		for (key => value in a) {
			if (b.get(key) != value)
				return false;
			count++;
		}
		return sizeOf(b) == count;
	}

	static function sameVoidPayloads(a:Map<String, Array<Array<Bool>>>, b:Map<String, Array<Array<Bool>>>):Bool {
		var count = 0;
		for (key => value in a) {
			var other = b.get(key);
			if (other == null || voidPayloadsText(value) != voidPayloadsText(other))
				return false;
			count++;
		}
		return sizeOf(b) == count;
	}

	static function sameFieldBits(a:Map<String, Map<String, Int>>, b:Map<String, Map<String, Int>>):Bool {
		var count = 0;
		for (key => value in a) {
			var other = b.get(key);
			if (other == null || !sameCounts(value, other))
				return false;
			count++;
		}
		return sizeOf(b) == count;
	}

	/** A contract is the typed program's, the same object while its module is kept; one made again compares as it renders. */
	static function sameContracts(a:Map<String, TypedInterface>, b:Map<String, TypedInterface>):Bool {
		var count = 0;
		for (key => value in a) {
			var other = b.get(key);
			if (other == null || other != value && Std.string(other) != Std.string(value))
				return false;
			count++;
		}
		return sizeOf(b) == count;
	}

	static function sizeOf<T>(map:Map<String, T>):Int {
		var count = 0;
		for (_ in map)
			count++;
		return count;
	}

	/** Adds the facts of enum `enumDecl`: its layout, which compiler-generated key adapters and enum lowering read. */
	public function addEnum(enumDecl:TypedEnum):Void {
		if (enumConstructorCounts.exists(enumDecl.name))
			throw new InternalError('Enum "${enumDecl.name}" already has its facts');
		for (constructor in enumDecl.cases)
			if (constructor.params.length > 0)
				enumPayloadTypes.set(enumDecl.name, true);
		if (Lambda.exists(enumDecl.cases, constructor -> Lambda.exists(constructor.params, isVoid)))
			enumVoidPayloads.set(enumDecl.name, [
				for (constructor in enumDecl.cases)
					[for (param in constructor.params) isVoid(param)]
			]);
		if (enumDecl.equatable == true)
			enumEquatableTypes.set(enumDecl.name, true);
		enumConstructorCounts.set(enumDecl.name, enumDecl.cases.length);
	}

	static function isVoid(type:compiler.types.Type.CompilerType):Bool
		return type.match(TVoid);

	/** `enumVoidPayloads` of one enum as text: per constructor, a 1 for each `Void` payload and a 0 for each other. */
	static function voidPayloadsText(constructors:Array<Array<Bool>>):String {
		var parts:Array<String> = [];
		for (payloads in constructors)
			parts.push([for (unit in payloads) unit ? "1" : "0"].join(""));
		return parts.join(".");
	}

	/** Adds interface `interfaceDecl`: its contract, and the bases a class implementing it reaches through it. */
	public function addInterface(interfaceDecl:TypedInterface):Void {
		if (typedInterfaceContracts.exists(interfaceDecl.name))
			throw new InternalError('Interface "${interfaceDecl.name}" already has its facts');
		interfaceBases.set(interfaceDecl.name, interfaceDecl.bases);
		typedInterfaceContracts.set(interfaceDecl.name, interfaceDecl);
	}

	/**
	 * Adds the facts of class `classDecl`: whether it is a value class (see `isHeaderlessValueClass`), what it extends (see
	 * `isUpcast`), and what it inherits: equality, observability and its observable fields' bits. Its interfaces and its base, when
	 * the program has it, are added first; a base the program does not have adds nothing.
	 */
	public function addClass(classDecl:TypedClass):Void {
		var name = classDecl.name;
		if (addedClasses.exists(name))
			throw new InternalError('Class "$name" already has its facts');
		addedClasses.set(name, true);
		var own = [
			for (field in classDecl.fields)
				if (!field.isStatic && IrProgramAssembler.hasPhysicalStorage(field)
				&& !hasUnobservableMetadata(field.metadata))
				field.name
		];
		if (own.length > 0)
			ownObservedFields.set(name, own);
		if (classDecl.specializationOrigin != null)
			genericOwnerOrigins.set(name, classDecl.specializationOrigin);
		if (classDecl.genericParameters != null && classDecl.genericParameters.length > 0)
			genericClasses.set(name, true);
		if (classDecl.isValue)
			valueClasses.set(name, true);
		var base = classDecl.base;
		if (base != null)
			classBases.set(name, base);
		if (base != null && equatableTypes.exists(base) || Lambda.exists(classDecl.interfaces,
			interfaceName -> extendsInterface(interfaceName, false, [])))
			equatableTypes.set(name, true);
		var baseObservable = base != null && observableClasses.exists(base);
		if (!baseObservable && !Lambda.exists(classDecl.interfaces,
			interfaceName -> extendsInterface(interfaceName, true, [])))
			return;
		observableClasses.set(name, true);
		var fields = observedFields(name), byName:Map<String, Int> = [];
		for (index in 0...fields.length)
			byName.set(fields[index], index);
		observableFieldBits.set(name, byName);
		observableStateOwners.set(name, baseObservable ? observableStateOwners.get(base) : name);
	}

	/** Whether interface `name` is `Observable` (`observable`) or one of the equality interfaces, or extends one. */
	function extendsInterface(name:String, observable:Bool, visiting:Map<String, Bool>):Bool {
		if (observable ? name == StdlibNames.OBSERVABLE : name == StdlibNames.EQUATABLE || name == StdlibNames.HASHABLE
			|| name == StdlibNames.COMPARABLE)
			return true;
		if (visiting.exists(name))
			return false;
		visiting.set(name, true);
		var bases = interfaceBases.get(name);
		if (bases != null)
			for (base in bases)
				if (extendsInterface(base, observable, visiting))
					return true;
		return false;
	}

	/** The names of the observable fields of class `name` and its bases, bases' first, in declaration order. */
	function observedFields(name:String):Array<String> {
		if (!addedClasses.exists(name))
			return [];
		var base = classBases.get(name),
			result = base == null ? [] : observedFields(base),
			own = ownObservedFields.get(name);
		if (own != null)
			for (field in own)
				result.push(field);
		return result;
	}

	public function genericOwnerOrigin(name:String):String {
		var origin = genericOwnerOrigins.get(name);
		return origin == null ? name : origin;
	}

	function hasUnobservableMetadata(metadata:Array<compiler.syntax.Ast.AstMetadata>):Bool {
		for (entry in metadata)
			if (entry.name == "unobservable")
				return true;
		return false;
	}

	/** The object field carrying this observable hierarchy's shared dependency source. */
	public function observableStateOwner(className:String):Null<String>
		return observableStateOwners.get(className);

	public function observableNamedFieldBit(className:String, fieldName:String):Null<Int> {
		var fields = observableFieldBits.get(className);
		return fields == null ? null : fields.get(fieldName);
	}

	/** Field reservation for an object's concrete Observable class. */
	public function observableClassFieldCount(className:String):Null<Int> {
		var fields = observableFieldBits.get(className);
		if (fields == null)
			return null;
		var count = 0;
		for (bit in fields)
			if (bit >= count)
				count = bit + 1;
		return count < 1 ? 1 : count;
	}
}
