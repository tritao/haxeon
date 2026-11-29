package compiler.ir.passes.enums;

import compiler.core.InternalError;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOperands;
import compiler.ir.passes.scalars.IrScalarWordBits;

/** Nominal I32 storage is available only when the entire enum has no payload. */
@:access(compiler.ir.model.IrBuilder)
@:nullSafety(Strict)
class IrEnumTagStorage {
	/** What the names of the tag adapters start with (`adapterNames`). */
	static inline final ADAPTER_PREFIX = "$enum-tag-";

	public static function eligible(declaration:IrEnum):Bool {
		for (constructor in declaration.cases)
			if (constructor.params.length != 0)
				return false;
		return true;
	}

	/** Assign opaque linkage while preserving adapters declared before new enum specializations appeared. */
	public static function adapterNames(program:IrProgram):Map<String, {box:String, unbox:String}> {
		var names = [for (entry in program.enums) if (eligible(entry)) entry.name];
		names.sort(Reflect.compare);
		var occupied:Map<String, Bool> = [],
			boxes:Map<String, String> = [],
			unboxes:Map<String, String> = [];
		for (fn in program.functions) {
			// Every name `free` gives starts with the prefix, so only those can be taken (`adapterNamed`).
			if (StringTools.startsWith(fn.name, ADAPTER_PREFIX))
				occupied.set(fn.name, true);
			switch fn.kind {
				case EnumTagAdapter(EnumTag(type), true):
					boxes.set(type, fn.name);
				case EnumTagAdapter(EnumTag(type), false):
					unboxes.set(type, fn.name);
				default:
			}
		}
		var result:Map<String, {box:String, unbox:String}> = [];
		for (name in names) {
			var box = boxes.get(name), unbox = unboxes.get(name);
			if (box == null)
				box = free(occupied, ADAPTER_PREFIX + "box:" + name);
			if (unbox == null)
				unbox = free(occupied, ADAPTER_PREFIX + "unbox:" + name);
			result.set(name, {box: box, unbox: unbox});
		}
		return result;
	}

	/** Whether `fn` bears on `adapterNames`: it has a name an adapter could take, or is an adapter. */
	public static function adapterNamed(fn:IrFunction):Bool
		return StringTools.startsWith(fn.name, ADAPTER_PREFIX) || switch fn.kind {
			case EnumTagAdapter(EnumTag(_), _): true;
			default: false;
		};

	/**
	 * `base`, the adapter's name by its enum, unless a function has it; then the first free `base_N`. Named by the enum, not by its
	 * place among the eligible ones, so one enum more renames no other adapter, and the code of their callers stays the same.
	 */
	static function free(occupied:Map<String, Bool>, base:String):String {
		var name = base, suffix = 0;
		while (occupied.exists(name))
			name = base + "_" + suffix++;
		occupied.set(name, true);
		return name;
	}

	/** Request the checked boundary when a later helper introduces a tag escape. */
	public static function request(program:IrProgram, name:String):{box:String, unbox:String} {
		var symbols = adapterNames(program).get(name);
		if (symbols == null)
			throw new InternalError('Unknown enum tag adapter type "$name"');
		var box = symbols.box, unbox = symbols.unbox;
		var foundBox = false, foundUnbox = false;
		for (fn in program.functions)
			switch fn.kind {
				case EnumTagAdapter(EnumTag(actual), true) if (actual == name):
					box = fn.name;
					foundBox = true;
				case EnumTagAdapter(EnumTag(actual), false) if (actual == name):
					unbox = fn.name;
					foundUnbox = true;
				default:
			}
		if (!foundBox || !foundUnbox) {
			var declaration = Lambda.find(program.enums, entry -> entry.name == name);
			if (declaration == null)
				throw new InternalError('Unknown tag-stored enum "$name"');
			for (fn in adapters(declaration, box, unbox))
				switch fn.kind {
					case EnumTagAdapter(_, true) if (!foundBox):
						program.functions.push(fn);
					case EnumTagAdapter(_, false) if (!foundUnbox):
						program.functions.push(fn);
					default:
				}
		}
		if (!Lambda.exists(program.natives, native -> native.name == "__std_is_exact_type"))
			program.natives.push({
				name: "__std_is_exact_type",
				library: "haxeon_runtime",
				symbol: "__std_is_exact_type",
				arguments: [Dyn, TypeRef],
				result: Bool
			});
		return {box: box, unbox: unbox};
	}

	/** Only these adapters materialize the nominal boxed carrier at an escape. */
	public static function adapters(declaration:IrEnum, boxName:String, unboxName:String):Array<IrFunction> {
		if (!eligible(declaration))
			throw new InternalError('Cannot tag-store enum "${declaration.name}" with payloads');
		var name = declaration.name,
			storage:IrType = EnumTag(name),
			box = new IrBuilder(),
			value = box.argument("value", storage),
			tag = box.call(IrScalarWordBits.PACK, [value], I32),
			absent = box.createBlock(),
			present = box.createBlock();
		box.branch(box.equal(tag, box.constInt(0)), absent, present);
		box.select(absent);
		box.returnValue(box.constNull(Dyn));
		box.select(present);
		for (index in 0...declaration.cases.length) {
			var matched = box.createBlock(), next = box.createBlock();
			box.branch(box.equal(tag, box.constInt(index + 1)), matched, next);
			box.select(matched);
			var boxed = box.temporary(Enum(name));
			box.emit(MakeEnum(boxed, name, index, []));
			box.returnValue(box.toDyn(boxed));
			box.select(next);
		}
		box.throwValue(box.toDyn(box.constString("Invalid enum tag")));
		var unbox = new IrBuilder(),
			input = unbox.argument("value", Dyn),
			nil = unbox.createBlock(),
			populated = unbox.createBlock();
		unbox.branch(unbox.equal(input, unbox.constNull(Dyn)), nil, populated);
		unbox.select(nil);
		unbox.returnValue(unbox.constNull(storage));
		unbox.select(populated);
		var accepted = unbox.createBlock(), rejected = unbox.createBlock();
		unbox.branch(unbox.call("__std_is_exact_type", [input, unbox.typeValue(Enum(name))], Bool), accepted, rejected);
		unbox.select(rejected);
		unbox.throwValue(unbox.toDyn(unbox.constString('Invalid cast to $name')));
		unbox.select(accepted);
		var checked = unbox.safeCast(input, Enum(name)),
			index = unbox.temporary(I32);
		unbox.emit(EnumIndex(index, checked));
		unbox.returnValue(unbox.call(IrScalarWordBits.UNPACK, [unbox.add(index, unbox.constInt(1))], storage));
		return [
			new IrFunction(boxName, box.arguments, Dyn, box.blocks, EnumTagAdapter(storage, true)),
			new IrFunction(unboxName, unbox.arguments, storage, unbox.blocks, EnumTagAdapter(storage, false))
		];
	}

	/**
	 * A physical tag must never reach a backend's primitive Dynamic conversion: the check of what the program declares. Each
	 * function's own types and code are checked with the function (`verifyFunction`), so a build checks only the functions it
	 * verifies again.
	 */
	public static function verify(program:IrProgram):Void {
		var tags = [for (entry in program.enums) if (eligible(entry)) entry.name => true];
		var isTag = (name:String) -> tags.exists(name);
		var check = (type:IrType) -> checkType(type, isTag);
		for (object in program.objects)
			for (field in object.fields)
				check(field.type);
		for (field in program.staticFields)
			check(field.type);
		for (entry in program.enums)
			for (constructor in entry.cases)
				for (parameter in constructor.params)
					check(parameter);
		for (entry in program.interfaces)
			for (method in entry.methods) {
				for (argument in method.arguments)
					check(argument);
				check(method.result);
			}
		for (native in program.natives) {
			for (argument in native.arguments)
				check(argument);
			check(native.result);
		}
		for (native in program.cNatives) {
			for (argument in native.arguments)
				check(argument);
			check(native.result);
		}
	}

	/** `verify` for one function: its signature and every type and Dynamic conversion of its code. `isTag` names the enums with tag storage. */
	public static function verifyFunction(fn:IrFunction, isTag:String->Bool):Void {
		var check = (type:IrType) -> checkType(type, isTag);
		var checkValue = (value:IrValue) -> {
			check(value.type);
			return false;
		};
		for (argument in fn.arguments)
			check(argument.type);
		check(fn.result);
		for (block in fn.blocks) {
			for (located in block.instructions) {
				IrOperands.anyValue(located.value, checkValue);
				switch located.value {
					case TypeValue(_, type):
						check(type);
					case ToDyn(_, value):
						switch value.type {
							case EnumTag(_): throw new InternalError("IR enum tag Dynamic escape requires a box adapter");
							default:
						};
					case SafeCast(output, _):
						switch output.type {
							case EnumTag(_): throw new InternalError("IR enum tag Dynamic cast requires an unbox adapter");
							default:
						};
					default:
				}
			}
		}
	}

	static function checkType(type:IrType, isTag:String->Bool):Void {
		switch type {
			case EnumTag(name):
				if (!isTag(name))
					throw new InternalError('IR tag storage requires a payload-free enum "$name"');
			case Nullable(EnumTag(_)):
				throw new InternalError("IR enum tag nullability must use tag zero");
			case Array(inner), Iterator(inner), Nullable(inner):
				checkType(inner, isTag);
			case Function(arguments, result):
				for (argument in arguments)
					checkType(argument, isTag);
				checkType(result, isTag);
			default:
		}
	}
}
