package compiler.ir.passes.enums;

import compiler.core.InternalError;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrTypeTools;
import compiler.ir.passes.scalars.IrScalarWordBits;

/** Nominal I32 storage is available only when the entire enum has no payload. */
@:nullSafety(Strict)
class IrEnumTagStorage {
	/** What the names of the tag adapters start with: reserved for them, so a call names its adapter by the enum alone. */
	static inline final ADAPTER_PREFIX = "$enum-tag-";

	static inline final BOX_PREFIX = ADAPTER_PREFIX + "box:";
	static inline final UNBOX_PREFIX = ADAPTER_PREFIX + "unbox:";

	public static function eligible(declaration:IrEnum):Bool {
		for (constructor in declaration.cases)
			if (constructor.params.length != 0)
				return false;
		return true;
	}

	/**
	 * The adapter that boxes a tag of the enum `name` as its nominal enum. Named by the enum, not by its place among the eligible
	 * ones, so one enum more renames no other adapter, and a producer calls it directly before it exists (`IrBodyTagEscapes` adds it).
	 */
	public static inline function boxName(name:String):String
		return BOX_PREFIX + name;

	/** The adapter that unboxes a `Dyn` to a tag of the enum `name` (`boxName`). */
	public static inline function unboxName(name:String):String
		return UNBOX_PREFIX + name;

	/** The tag-stored enum whose adapter `name` is, or null when `name` names none. */
	public static function adaptedBy(name:String):Null<String> {
		if (!StringTools.startsWith(name, ADAPTER_PREFIX))
			return null;
		if (StringTools.startsWith(name, BOX_PREFIX))
			return name.substr(BOX_PREFIX.length);
		if (StringTools.startsWith(name, UNBOX_PREFIX))
			return name.substr(UNBOX_PREFIX.length);
		return null;
	}

	/**
	 * The adapters' names of every eligible enum of `program`. A function that has one without being that adapter is an internal
	 * error: the prefix is the adapters'.
	 */
	public static function adapterNames(program:IrProgram):Map<String, {box:String, unbox:String}> {
		var names = [for (entry in program.enums) if (eligible(entry)) entry.name];
		if (names.length == 0)
			return [];
		for (fn in program.functions)
			if (StringTools.startsWith(fn.name, ADAPTER_PREFIX)) {
				var adapted = adaptedBy(fn.name), box = StringTools.startsWith(fn.name, BOX_PREFIX);
				switch fn.kind {
					case EnumTagAdapter(EnumTag(type), boxes) if (type == adapted && boxes == box):
					default:
						throw new InternalError('Function "${fn.name}" has the name of an enum tag adapter but is not one');
				}
			}
		var result:Map<String, {box:String, unbox:String}> = [];
		for (name in names)
			result.set(name, {box: boxName(name), unbox: unboxName(name)});
		return result;
	}

	/** Whether `fn` bears on `adapterNames`: it has a name an adapter could take, or is an adapter. */
	public static function adapterNamed(fn:IrFunction):Bool
		return StringTools.startsWith(fn.name, ADAPTER_PREFIX) || switch fn.kind {
			case EnumTagAdapter(EnumTag(_), _): true;
			default: false;
		};

	/** Adds the adapters of the tag-stored enum `name` that `program` lacks, for a helper that calls them. */
	public static function request(program:IrProgram, name:String):{box:String, unbox:String} {
		var symbols = adapterNames(program).get(name);
		if (symbols == null)
			throw new InternalError('Unknown enum tag adapter type "$name"');
		var box = symbols.box, unbox = symbols.unbox;
		var foundBox = false, foundUnbox = false;
		for (fn in program.functions)
			if (fn.name == box)
				foundBox = true;
			else if (fn.name == unbox)
				foundUnbox = true;
		if (!foundBox || !foundUnbox) {
			var declaration = Lambda.find(program.enums, entry -> entry.name == name);
			if (declaration == null)
				throw new InternalError('Unknown tag-stored enum "$name"');
			if (!foundBox)
				program.functions.push(boxAdapter(declaration, box));
			if (!foundUnbox)
				program.functions.push(unboxAdapter(declaration, unbox));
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

	/**
	 * What the adapters of `declaration` are made of besides their names: its case count. Only the adapters materialize the nominal
	 * boxed carrier at an escape (`boxAdapter`, `unboxAdapter`).
	 */
	public static function adapterInput(declaration:IrEnum):String
		return Std.string(declaration.cases.length);

	/** The adapter `boxName` that boxes a tag of `declaration` as its nominal enum, null for the absent tag. */
	public static function boxAdapter(declaration:IrEnum, boxName:String):IrFunction {
		var name = adapted(declaration),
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
			box.returnValue(box.toDyn(box.makeEnum(name, index, [])));
			box.select(next);
		}
		box.throwValue(box.toDyn(box.constString("Invalid enum tag")));
		return box.finish(boxName, Dyn, EnumTagAdapter(storage, true));
	}

	/** The adapter `unboxName` that unboxes a Dynamic holding `declaration`'s enum (or null) to its tag. */
	public static function unboxAdapter(declaration:IrEnum, unboxName:String):IrFunction {
		var name = adapted(declaration),
			storage:IrType = EnumTag(name),
			unbox = new IrBuilder(),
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
		var checked = unbox.safeCast(input, Enum(name)), index = unbox.enumIndex(checked);
		unbox.returnValue(unbox.call(IrScalarWordBits.UNPACK, [unbox.add(index, unbox.constInt(1))], storage));
		return unbox.finish(unboxName, storage, EnumTagAdapter(storage, false));
	}

	static function adapted(declaration:IrEnum):String {
		if (!eligible(declaration))
			throw new InternalError('Cannot tag-store enum "${declaration.name}" with payloads');
		return declaration.name;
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
				check(IrTypeTools.valueType(field.type));
		for (field in program.staticFields)
			check(IrTypeTools.valueType(field.type));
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
		for (argument in fn.arguments)
			checkType(argument.type, isTag);
		checkType(fn.result, isTag);
		var body = fn.encodedBody();
		for (row in body.rows()) {
			var opcode = body.opcode(row), output = body.output(row);
			if (opcode.isTerminator())
				continue;
			if (output.exists())
				checkType(body.valueType(output), isTag);
			for (index in 0...body.operandCount(row))
				checkType(body.valueType(body.operand(row, index)), isTag);
			switch opcode {
				case IrOpcode.TypeValue:
					checkType(body.typeOperand(row), isTag);
				case IrOpcode.ToDyn:
					switch body.valueType(body.operand(row, 0)) {
						case EnumTag(_): throw new InternalError("IR enum tag Dynamic escape requires a box adapter");
						default:
					}
				case IrOpcode.SafeCast:
					switch body.valueType(output) {
						case EnumTag(_): throw new InternalError("IR enum tag Dynamic cast requires an unbox adapter");
						default:
					}
				default:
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
