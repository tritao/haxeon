package compiler.semantic;

import compiler.core.QualifiedName;
import compiler.modules.ModuleState;

/**
 * What a unit is. The typer types a program in units, each with a record of what it read, and names each by a text key: a declared
 * function by its own name, everything else by a name made here or by the generator of its kind (`GeneratedNames`, `LambdaName`,
 * the shared helpers' generators). A kept build holds units by name alone, so what one is has to be told from its name; `of` is
 * the one place that does.
 *
 * What a unit's kind decides is stated by a `switch` over every kind, with no `default`, so a new kind does not compile until each
 * of them answers for it:
 *
 * - who holds it: `module`;
 * - whether the program still has it: `exists`;
 * - whether it is in the program whatever asks for it: `ProgramUnits.root`;
 * - what a change of its module's declarations means for it, one that only moves it among them: `ProgramUnits.lostRoot`;
 * - what it is made from: `TypingSession.beginReads`.
 */
enum abstract UnitKind(Int) {
	/** A function or method the sources declare, or one derived from their declarations under a declared name. */
	var Function = 0;

	/** A class's constructor, `<Class>.new`. The class's instance field initializers run in it, and are units of their own. */
	var Constructor = 1;

	/** The initializer of a field, `<Class>.__init.<field>`. The type of a field without an annotation is typed in it too. */
	var Initializer = 2;

	/** The value of an inline field, typed once for all the code that reads it. */
	var InlineConstant = 3;

	/**
	 * What the typer makes of a class apart from its bodies, `<Class>.__declaration`: its fields with their types, its dynamic
	 * methods, its base and interfaces, and the checks of them. Its field initializers are units of their own, which it reads.
	 */
	var Declaration = 4;

	/** A generic function's specialization. */
	var Specialization = 5;

	/** A generic owner's specialization: the class itself, not its members. */
	var OwnerSpecialization = 6;

	/** A method or constructor of a specialized owner. The initializer of one of its fields is an `Initializer`. */
	var OwnerMember = 7;

	/** A helper made for a type, which every unit that asks for it shares (`ProviderOperations.sharedAcrossModules`). */
	var SharedHelper = 8;

	/** A function made for one unit, which goes with it: a lambda, an adapter, a dispatch entry. */
	var Made = 9;

	static inline final INITIALIZER = ".__init.";
	static inline final CONSTRUCTOR = ".new";
	static inline final DECLARATION = ".__declaration";
	static inline final INLINE_CONSTANT = "$inline:";

	/** The names shared helpers are made under, one per generator. `ModuleFunctionEdges.check` holds every shared helper to one of these. */
	static final sharedPrefixes = [
		compiler.types.typing.generators.ValueEqualityGenerator.PREFIX,
		compiler.types.typing.enums.EnumEqualityGenerator.EQUALS_PREFIX,
		compiler.types.typing.enums.EnumEqualityGenerator.REFLECTIVE_PREFIX,
		compiler.types.typing.enums.EnumEqualityGenerator.PARAMETERS_PREFIX,
		compiler.types.typing.enums.EnumEqualityGenerator.CREATE_PREFIX,
		compiler.types.typing.TypeReflection.CREATE_PREFIX,
		compiler.types.typing.TypeReflection.CREATE_EMPTY_PREFIX,
		compiler.types.typing.enums.EnumTextGenerator.PREFIX,
		compiler.types.typing.generators.HashGenerator.HASH_PREFIX,
		compiler.types.typing.generators.CompareGenerator.COMPARE_PREFIX,
		compiler.types.typing.enums.EnumConformanceMethods.PREFIX,
		compiler.types.typing.generators.FlagsGenerator.PREFIX,
		compiler.types.typing.enums.RawEnumGenerator.PREFIX,
		compiler.types.typing.generators.WireCodecGenerator.WIRE_PREFIX,
		compiler.types.typing.generators.WireCodecGenerator.JSON_PREFIX,
		compiler.types.typing.generators.WireCodecGenerator.PLAIN_JSON_PREFIX,
		compiler.types.typing.generators.WireCodecGenerator.TOML_PREFIX,
		compiler.types.typing.generators.WireCodecGenerator.SCHEMA_PREFIX,
		compiler.types.typing.generators.TypeInfoGenerator.PREFIX,
		compiler.types.typing.keypaths.KeyPathTyping.LITERAL_PREFIX
	];

	public static function of(unit:String):UnitKind {
		if (GeneratedNames.isOwnerSpecialization(unit))
			return OwnerSpecialization;
		var member = GeneratedNames.inOwnerSpecialization(unit);
		if (!member && StringTools.startsWith(unit, "$"))
			return StringTools.startsWith(unit, INLINE_CONSTANT) ? InlineConstant
				: GeneratedNames.isSpecialization(unit) ? Specialization : sharedHelper(unit) ? SharedHelper : Made;
		var marker = unit.findLast(INITIALIZER);
		if (marker != null && marker != unit.startIndex())
			return Initializer;
		if (StringTools.endsWith(unit, DECLARATION))
			return Declaration;
		return member ? OwnerMember : StringTools.endsWith(unit, CONSTRUCTOR) ? Constructor : Function;
	}

	/** Whether function `name` is a shared helper, by its name: a call may name one in a module not read yet. */
	public static function sharedHelper(name:String):Bool {
		if (!StringTools.startsWith(name, "$"))
			return false;
		for (prefix in sharedPrefixes)
			if (StringTools.startsWith(name, prefix))
				return true;
		return compiler.types.typing.enums.EnumInterfaceAdapter.constructor(name);
	}

	/** The unit that types the initializer of field `field` of `className`. */
	public static inline function initializer(className:String, field:String):String
		return className + INITIALIZER + field;

	/** The class whose field initializer `unit` is, or null for a unit of another kind. */
	public static function initializedClass(unit:String):Null<String> {
		var split = of(unit) == Initializer ? unit.splitOnceLast(INITIALIZER) : null;
		return split == null ? null : split.before;
	}

	/** The field whose initializer `unit` is, `<Class>.<field>`, or null for a unit of another kind. A field's name holds no dot. */
	public static function initializedField(unit:String):Null<String> {
		var split = of(unit) == Initializer ? unit.splitOnceLast(INITIALIZER) : null;
		return split == null ? null : split.before + "." + split.after;
	}

	/** The unit that types the value of the inline field `field`, `<Class>.<field>`. */
	public static inline function inlineConstant(field:String):String
		return INLINE_CONSTANT + field;

	/** The inline field whose value `unit` is, `<Class>.<field>`, or null for a unit of another kind. */
	public static function constantField(unit:String):Null<String>
		return StringTools.startsWith(unit, INLINE_CONSTANT) ? unit.removePrefix(INLINE_CONSTANT) : null;

	/** The unit that types the declaration of `className`. */
	public static inline function declaration(className:String):String
		return className + DECLARATION;

	/** The class whose declaration `unit` types, or null for a unit of another kind. */
	public static function declaredClass(unit:String):Null<String>
		return StringTools.endsWith(unit, DECLARATION) ? unit.removeSuffix(DECLARATION) : null;

	/** The class whose constructor `unit` is, a specialized one's too, or null for a unit of another kind. */
	public static function constructedClass(unit:String):Null<String>
		return StringTools.endsWith(unit, CONSTRUCTOR) ? unit.removeSuffix(CONSTRUCTOR) : null;

	/**
	 * The module that holds `unit`, told by its declaration: `owners` maps each declared function to its module, and a class's
	 * constructor stands for the class. Null for a unit no declaration holds, which its typed function tells of.
	 */
	public static function module(unit:String, owners:Map<String, String>):Null<String>
		return switch of(unit) {
			case Function, Constructor, OwnerMember, Specialization, SharedHelper, Made: owners.get(unit);
			case Initializer: owners.get(initializedClass(unit) + CONSTRUCTOR);
			case InlineConstant: owners.get(QualifiedName.parentOrEmpty(constantField(unit) ?? "") + CONSTRUCTOR);
			case Declaration, OwnerSpecialization: null;
		};

	/** Whether the program still has `unit`, whose record `state` holds. */
	public static function exists(unit:String, owners:Map<String, String>, state:ModuleState):Bool
		return switch of(unit) {
			case Function, Constructor, OwnerMember, Specialization, SharedHelper, Made:
				owners.exists(unit) || state.units.hasTyped(unit);
			// The class has it: one that loses the field has a changed declaration, which types its initializers again.
			case Initializer, InlineConstant: module(unit, owners) != null;
			// It stays while the program asks for it; its record goes with its methods.
			case OwnerSpecialization: true;
			case Declaration: false;
		};
}
