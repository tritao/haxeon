package compiler.ir.passes.objects;

import compiler.core.StdlibNames;
import compiler.ir.model.Ir.IrStaticField;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.pipeline.StaticInitializationOrder.IrStaticReferences;

/**
 * Type descriptors (docs/design/TYPE_VALUES.md): `TypeDescriptor(declaration)` is the declaration's one runtime descriptor, a
 * `Class<T>` or `Enum<T>` value. Until descriptors are provider rows, each is a static field named here, set by one boot
 * function that runs before any other initializer, and each backend lowers the instruction to a read of that field. Which
 * descriptors a program has is read from its functions, so a warm build has the ones a fresh build has.
 */
class IrTypeDescriptors {
	/** The boot function that makes the program's descriptors, before any static initializer can read one. */
	public static inline final INITIALIZER = "__init$type-descriptors";

	static inline final FIELD_PREFIX = "$of:";

	/** The static field that holds `declaration`'s descriptor; the dots of its path would read as an owner, so they are colons. */
	public static function global(declaration:String):String
		return StdlibNames.TYPE_DESCRIPTOR + "." + FIELD_PREFIX + declaration.split(".").join(":");

	/** The declarations whose descriptors `functions` read, sorted, from what each references. */
	public static function declarations(functions:Array<IrFunction>,
			?references:IrFunction->IrStaticReferences):Array<String> {
		var referencesOf = references ?? IrStaticReferences.of,
			seen:Map<String, Bool> = [],
			result:Array<String> = [];
		for (fn in functions) {
			var made = referencesOf(fn);
			for (index in 0...made.kinds.length)
				if (made.kinds[index] == IrStaticReferences.DESCRIBED && !seen.exists(made.names[index])) {
					seen.set(made.names[index], true);
					result.push(made.names[index]);
				}
		}
		result.sort(Reflect.compare);
		return result;
	}

	/** The static fields of `declarations`' descriptors. */
	public static function staticFields(declarations:Array<String>):Array<IrStaticField>
		return [
			for (declaration in declarations)
				{name: global(declaration), type: Obj(StdlibNames.TYPE_DESCRIPTOR)}
		];

	/**
	 * The boot function that makes `declarations`' descriptors. It sets each one's name directly: no program constructs a
	 * descriptor, so the class's constructor need not exist.
	 */
	public static function initializer(declarations:Array<String>):IrFunction {
		var builder = new IrBuilder();
		for (declaration in declarations) {
			var descriptor = builder.newObject(StdlibNames.TYPE_DESCRIPTOR);
			builder.fieldSet(descriptor, "name", builder.constString(declaration));
			builder.globalSet(global(declaration), descriptor);
		}
		builder.returnValue(builder.constVoid());
		return new IrFunction(INITIALIZER, [], Void, builder.blocks, Ordinary);
	}
}
