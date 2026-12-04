package compiler.ir.passes.objects;

import compiler.core.StdlibNames;
import compiler.ir.model.Ir.IrStaticField;
import compiler.ir.model.Ir.IrValue;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.pipeline.StaticInitializationOrder.IrStaticReferences;
import compiler.types.TypeDescriptorContents;

/**
 * Type descriptors (docs/design/TYPE_VALUES.md): `TypeDescriptor(declaration)` is the declaration's one runtime descriptor, a
 * `Class<T>` or `Enum<T>` value. Until descriptors are provider rows, each is a static field named here, set by one boot
 * function that runs before any other initializer, and each backend lowers the instruction to a read of that field. Which
 * descriptors a program has is read from its functions, with the bases of their classes, whose descriptors a class's names;
 * what each holds is read from its declaration (`TypeDescriptorContents`). So a warm build has the ones a fresh build has.
 */
class IrTypeDescriptors {
	/** The boot function that makes the program's descriptors, before any static initializer can read one. */
	public static inline final INITIALIZER = "__init$type-descriptors";

	static inline final FIELD_PREFIX = "$of:";

	/** What separates the names of a list the descriptor holds as one string: no name contains it. */
	static inline final SEPARATOR = ",";

	/** The static field that holds `declaration`'s descriptor; the dots of its path would read as an owner, so they are colons. */
	public static function global(declaration:String):String
		return StdlibNames.TYPE_DESCRIPTOR + "." + FIELD_PREFIX + declaration.split(".").join(":");

	/** The descriptors `functions` read and the bases they name, sorted by declaration. */
	public static function described(functions:Array<IrFunction>, contentsOf:String->TypeDescriptorContents,
			?references:IrFunction->IrStaticReferences):Array<TypeDescriptorContents> {
		var referencesOf = references ?? IrStaticReferences.of,
			seen:Map<String, Bool> = [],
			result:Array<TypeDescriptorContents> = [];
		function add(declaration:String):Void
			while (declaration != null && !seen.exists(declaration)) {
				seen.set(declaration, true);
				var contents = contentsOf(declaration);
				result.push(contents);
				declaration = contents.base;
			}
		for (fn in functions) {
			var made = referencesOf(fn);
			for (index in 0...made.kinds.length)
				if (made.kinds[index] == IrStaticReferences.DESCRIBED)
					add(made.names[index]);
		}
		result.sort((left, right) -> Reflect.compare(left.name, right.name));
		return result;
	}

	/** The static fields of the descriptors. */
	public static function staticFields(descriptors:Array<TypeDescriptorContents>):Array<IrStaticField>
		return [
			for (descriptor in descriptors)
				{name: global(descriptor.name), type: Obj(StdlibNames.TYPE_DESCRIPTOR)}
		];

	/**
	 * The boot function that makes the descriptors. It sets their fields directly: no program constructs a descriptor, so the
	 * class's constructor need not exist. A list is one string, split when a program asks for it.
	 */
	public static function initializer(descriptors:Array<TypeDescriptorContents>):IrFunction {
		var builder = new IrBuilder(), made:Map<String, IrValue> = [];
		for (descriptor in descriptors) {
			var value = builder.newObject(StdlibNames.TYPE_DESCRIPTOR);
			builder.fieldSet(value, "name", builder.constString(descriptor.name));
			builder.fieldSet(value, "ownInstanceFieldList",
				builder.constString(descriptor.ownInstanceFields.join(SEPARATOR)));
			builder.fieldSet(value, "classFieldList", builder.constString(descriptor.classFields.join(SEPARATOR)));
			builder.fieldSet(value, "caseList", builder.constString(descriptor.cases.join(SEPARATOR)));
			builder.globalSet(global(descriptor.name), value);
			made.set(descriptor.name, value);
		}
		for (descriptor in descriptors)
			if (descriptor.base != null)
				builder.fieldSet(made.get(descriptor.name), "base", made.get(descriptor.base));
		builder.returnValue(builder.constVoid());
		return new IrFunction(INITIALIZER, [], Void, builder.blocks, Ordinary);
	}
}
