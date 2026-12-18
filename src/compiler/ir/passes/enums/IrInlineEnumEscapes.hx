package compiler.ir.passes.enums;

import compiler.core.InternalError;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Provides.ProviderOperations;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrTypeTools;
import compiler.ir.IrVerifier;

/** Materialize the nominal boxed enum only at a genuine Dynamic/reflection/native boundary. */
class IrInlineEnumEscapes {
	/** The provider that boxes the inline storage of the enum `name` as its nominal enum, which a boundary calls directly. */
	public static function boxName(name:String):String
		return BOX_PREFIX + name;

	/** The provider that unboxes a `Dyn` holding the enum `name` to its inline storage. */
	public static function unboxName(name:String):String
		return UNBOX_PREFIX + name;

	/** What a box provider's name starts with (`boxName`), which `IrCallRequest.InlineEnumBoundary` decodes once per symbol. */
	public static inline final BOX_PREFIX = IrInlineEnumCaseAccess.HELPER_PREFIX + "box:";

	/** What an unbox provider's name starts with (`unboxName`). */
	public static inline final UNBOX_PREFIX = IrInlineEnumCaseAccess.HELPER_PREFIX + "unbox:";

	/**
	 * The box and unbox adapters of each enum `enums` store inline, by name; each made through `derive` when given (a session's
	 * `IrFunctionStages.derived`), with the enum it adapts, which makes it only when what it reads of that enum changed.
	 */
	public static function functions(enums:Array<IrEnum>, objects:IrObjectTable, planner:IrInlineEnumLayout,
			?derive:(name:String, enumName:String, make:() -> IrFunction) -> IrFunction):Array<IrFunction> {
		var declarations = [for (declaration in enums) declaration.name => declaration], result:Array<IrFunction> = [];
		var names = [for (declaration in enums) if (declaration.inlineStorage != null) declaration.name];
		names.sort(Reflect.compare);
		var made = derive ?? (_, _, make) -> make();
		function converted(builder:IrBuilder, value:IrValue, logical:IrType, toStorage:Bool):IrValue {
			var nested = switch logical {
				case Enum(nameSym), Nullable(Enum(nameSym)): var name = nameSym.name();
					declarations.get(name);
				default: null;
			};
			var nestedStorage = nested == null ? null : nested.inlineStorage;
			if (nested != null && nestedStorage != null) {
				if (toStorage) return builder.call(unboxName(nested.name), [builder.toDyn(value)],
					Obj(SymbolTable.intern(nestedStorage)));
				return builder.safeCast(builder.call(boxName(nested.name), [value], Dyn), logical);
			}
			if (!IrVerifier.sameType(value.type, logical))
				throw new InternalError('Missing inline enum escape conversion from ${value.type} to $logical');
			return value;
		}
		for (name in names) {
			var found = declarations.get(name), shape = planner.shape(name);
			if (found == null)
				throw new InternalError('Invalid enum escape storage for "$name"');
			var declaration:IrEnum = found, storageName = found.inlineStorage;
			if (shape == null || storageName == null || shape.valueObject.name != storageName)
				throw new InternalError('Invalid enum escape storage for "$name"');
			IrInlineEnumStorage.validate(declaration, objects);
			var storage:IrType = Obj(SymbolTable.intern(storageName)),
				access = new IrInlineEnumCaseAccess(shape, objects);
			result.push(made(boxName(name), name, () -> {
				var box = new IrBuilder(),
					value = box.argument("value", storage),
					tag = box.fieldGet(value, "tag", I32);
				var nil = box.createBlock(), present = box.createBlock();
				box.branch(box.equal(tag, box.constInt(0)), nil, present);
				box.select(nil);
				box.returnValue(box.constNull(Dyn));
				box.select(present);
				for (constructor in 0...declaration.cases.length) {
					var boxCase = box.createBlock(), boxNext = box.createBlock();
					box.branch(box.equal(tag, box.constInt(constructor + 1)), boxCase, boxNext);
					box.select(boxCase);
					var boxArguments:Array<IrValue> = [];
					for (field in 0...declaration.cases[constructor].params.length)
						boxArguments.push(converted(box, access.field(box, value, constructor, field),
							IrTypeTools.valueType(declaration.cases[constructor].params[field]), false));
					box.returnValue(box.toDyn(box.makeEnum(name, constructor, boxArguments)));
					box.select(boxNext);
				}
				box.throwValue(box.toDyn(box.constString("Invalid inline enum tag")));
				box.finish(boxName(name), Dyn, Provider(Enum(SymbolTable.intern(name)),
					ProviderOperations.detailed(ProviderOperation.InlineEnumHelper, "box")));
			}));
			result.push(made(unboxName(name), name, () -> {
				var unbox = new IrBuilder(),
					input = unbox.argument("value", Dyn),
					absent = unbox.createBlock(),
					populated = unbox.createBlock();
				unbox.branch(unbox.equal(input, unbox.constNull(Dyn)), absent, populated);
				unbox.select(absent);
				unbox.returnValue(access.nullValue(unbox));
				unbox.select(populated);
				var checked = unbox.safeCast(input, Enum(SymbolTable.intern(name))), index = unbox.enumIndex(checked);
				for (constructor in 0...declaration.cases.length) {
					var unboxCase = unbox.createBlock(), unboxNext = unbox.createBlock();
					unbox.branch(unbox.equal(index, unbox.constInt(constructor)), unboxCase, unboxNext);
					unbox.select(unboxCase);
					var unboxArguments:Array<IrValue> = [];
					for (field in 0...declaration.cases[constructor].params.length) {
						var logical = IrTypeTools.valueType(declaration.cases[constructor].params[field]),
							parameter = unbox.enumField(checked, constructor, field, logical);
						unboxArguments.push(converted(unbox, parameter, logical, true));
					}
					unbox.returnValue(access.construct(unbox, constructor, unboxArguments));
					unbox.select(unboxNext);
				}
				unbox.throwValue(unbox.toDyn(unbox.constString("Invalid enum case index")));
				unbox.finish(unboxName(name), storage, Provider(Enum(SymbolTable.intern(name)),
					ProviderOperations.detailed(ProviderOperation.InlineEnumHelper, "unbox")));
			}));
		}
		return result;
	}
}
