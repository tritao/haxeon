package compiler.hl.persistence;

import compiler.core.InternalError;
import compiler.hl.HlFunction;
import compiler.hl.incremental.HlLoweredFunction;
import compiler.hl.incremental.HlRequestKeys;
import compiler.hl.incremental.HlSymbolRequest;
import compiler.ir.codec.IrFunctionTable;
import compiler.ir.codec.IrTypeCodec;
import compiler.ir.model.IrTypeIds;
import compiler.query.QueryStore.QueryObjectTable;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;

/**
 * What a query store holds of HashLink lowering (ADR 0025, the step 3 plan's slice 3.4): the lowered functions (`hl-lowered`), each
 * written with its code as lowering made it, the IR function it was made from (`IrFunctionTable`), and its requests with the
 * answers they got. A request is a number of this process (`HlRequestKeys`), so the store holds the requests themselves, each
 * written once however many functions asked it, and a load numbers them again: a loaded function is relocated into the tables of
 * the build that takes it as a function lowered by an earlier build of the session is (`HlLink.relocate`).
 *
 * Debug locations name their anchors, which are numbers of this process too: the store holds each anchor's path and key once,
 * as it holds each request once.
 */
class HlLoweredStore extends QueryObjectTable {
	public static inline final NAME = "hl-lowering";

	final keys:HlRequestKeys;
	final functions:IrFunctionTable;

	/** The requests the store holds (`HlRequestKeys`), and the anchors its debug locations name (`SourceAnchor.id`). */
	final requests = new StoreNumbers();

	final anchors = new StoreNumbers();

	public function new(keys:HlRequestKeys, functions:IrFunctionTable) {
		super(NAME);
		this.keys = keys;
		this.functions = functions;
	}

	/** Writes `entry` of `hl-lowered`. */
	public function write(entry:HlLoweredFunction, output:QueryStoreWriter):Void {
		output.text(entry.name);
		output.int(functions.numberOf(entry.source));
		writeFunction(entry.fn, output);
		output.int(entry.keys.length);
		for (key in entry.keys)
			output.int(requests.numberOf(key));
		writeInts(output, entry.answers);
	}

	/** Reads an entry `write` wrote. */
	public function read(input:QueryStoreReader):HlLoweredFunction {
		var name = input.text(), source = functions.loadedAt(input.int()), fn = readFunction(input);
		var keys = [for (_ in 0...input.int()) requests.loadedId(input.int())];
		return new HlLoweredFunction(name, source, fn, keys, readInts(input));
	}

	function save(output:QueryStoreWriter):Void {
		var pending = requests.take(output);
		for (key in pending)
			writeRequest(keys.request(key), output);
		pending = anchors.take(output);
		for (id in pending) {
			var anchor = compiler.core.SourceAnchor.at(id);
			output.text(anchor.path);
			output.text(anchor.key);
		}
	}

	function load(input:QueryStoreReader):Void {
		for (_ in 0...requests.loading(input))
			requests.loaded(keys.keyOf(readRequest(input)));
		for (_ in 0...anchors.loading(input)) {
			var path = input.text(), key = input.text();
			anchors.loaded(compiler.core.SourceAnchor.of(path, key).id);
		}
	}

	function restart():Void {
		requests.restart();
		anchors.restart();
	}

	function finishLoad():Void {
		requests.finishLoad();
		anchors.finishLoad();
	}

	static function writeRequest(request:HlSymbolRequest, output:QueryStoreWriter):Void
		switch request {
			case ConstInt(value, index):
				output.int(0);
				output.int(value);
				output.int(index);
			case ConstFloat(value, index):
				output.int(1);
				output.float(value);
				output.int(index);
			case ConstString(value, index):
				output.int(2);
				output.text(value);
				output.int(index);
			case TypeOf(type, index):
				output.int(3);
				output.bytes(IrTypeCodec.encode(IrTypeIds.type(type)));
				output.int(index);
			case RefTo(type, index):
				output.int(4);
				output.bytes(IrTypeCodec.encode(IrTypeIds.type(type)));
				output.int(index);
			case RuntimeHeader(kind, index):
				output.int(5);
				output.int(kind == BytesHeader ? 0 : 1);
				output.int(index);
			case NativeStorage(type, layout, index):
				output.int(6);
				output.bytes(IrTypeCodec.encode(type));
				output.int(layout.size);
				output.int(layout.signed ? 1 : 0);
				writeOptional(output, index);
			case GlobalSlot(name, type, index):
				output.int(7);
				output.text(name);
				output.bytes(IrTypeCodec.encode(type));
				output.int(index);
			case GlobalByName(name, index):
				output.int(8);
				output.text(name);
				output.int(index);
			case StringLiteral(value, index):
				output.int(9);
				output.text(value);
				output.int(index);
			case EnumValue(enumName, constructor, index):
				output.int(10);
				output.text(enumName);
				output.int(constructor);
				output.int(index);
			case FunctionRef(name, index):
				output.int(11);
				output.text(name);
				output.int(index);
			case FieldSlot(owner, name, index):
				output.int(12);
				output.text(owner);
				output.text(name);
				writeOptional(output, index);
			case MethodSlot(typeName, name, index):
				output.int(13);
				output.text(typeName);
				output.text(name);
				output.int(index);
			case InterfaceType(interfaceName, index):
				output.int(14);
				output.text(interfaceName);
				output.int(index);
			case MethodSlotKnown(typeName, name, answer):
				output.int(15);
				output.text(typeName);
				output.text(name);
				output.int(answer);
		}

	static function readRequest(input:QueryStoreReader):HlSymbolRequest
		return switch input.int() {
			case 0:
				var value = input.int(), index = input.int();
				ConstInt(value, index);
			case 1:
				var value = input.float(), index = input.int();
				ConstFloat(value, index);
			case 2:
				var value = input.text(), index = input.int();
				ConstString(value, index);
			case 3:
				var type = IrTypeIds.id(IrTypeCodec.decode(input.bytes())), index = input.int();
				TypeOf(type, index);
			case 4:
				var type = IrTypeIds.id(IrTypeCodec.decode(input.bytes())), index = input.int();
				RefTo(type, index);
			case 5:
				var kind = input.int() == 0 ? BytesHeader : ArrayHeader, index = input.int();
				RuntimeHeader(kind, index);
			case 6:
				var type = IrTypeCodec.decode(input.bytes()),
					size = input.int(),
					signed = input.int() != 0,
					index = readOptional(input);
				NativeStorage(type, {size: size, signed: signed}, index);
			case 7:
				var name = input.text(), type = IrTypeCodec.decode(input.bytes()), index = input.int();
				GlobalSlot(name, type, index);
			case 8:
				var name = input.text(), index = input.int();
				GlobalByName(name, index);
			case 9:
				var value = input.text(), index = input.int();
				StringLiteral(value, index);
			case 10:
				var enumName = input.text(), constructor = input.int(), index = input.int();
				EnumValue(enumName, constructor, index);
			case 11:
				var name = input.text(), index = input.int();
				FunctionRef(name, index);
			case 12:
				var owner = input.text(), name = input.text(), index = readOptional(input);
				FieldSlot(owner, name, index);
			case 13:
				var typeName = input.text(), name = input.text(), index = input.int();
				MethodSlot(typeName, name, index);
			case 14:
				var interfaceName = input.text(), index = input.int();
				InterfaceType(interfaceName, index);
			case 15:
				var typeName = input.text(), name = input.text(), answer = input.int();
				MethodSlotKnown(typeName, name, answer);
			case other: throw new InternalError('invalid request kind $other in query store');
		};

	function writeFunction(fn:HlFunction, output:QueryStoreWriter):Void {
		output.int(fn.type);
		output.int(fn.functionIndex);
		writeInts(output, fn.registers);
		output.int(fn.opcodes.length);
		for (instruction in fn.opcodes)
			writeInstruction(instruction, output);
		// The locations, each once, then which one each opcode has, in runs: one location serves an opcode run of its position.
		// A location is an interned position: equal locations are one Int.
		var locations = fn.debugLocations,
			distinct = new Map<Int, Int>(),
			order:Array<HlDebugLocation> = [];
		for (location in locations) {
			var key:Int = cast location;
			if (!distinct.exists(key)) {
				distinct.set(key, order.length);
				order.push(location);
			}
		}
		output.int(order.length);
		for (location in order) {
			output.int(anchors.numberOf(location.anchor));
			output.int(location.line);
			output.int(location.column);
			output.int(location.endLine);
			output.int(location.endColumn);
			output.int(location.start);
			output.int(location.end);
			output.int(location.flags);
			output.int(location.generatedText ? 1 : 0);
		}
		var runs:Array<Int> = [], at = 0;
		while (at < locations.length) {
			var location = locations[at], end = at + 1;
			while (end < locations.length && locations[end] == location)
				end++;
			var key:Int = cast location;
			runs.push(distinct.get(key) ?? 0);
			runs.push(end - at);
			at = end;
		}
		writeInts(output, runs);
		output.int(fn.debugAssignments.length);
		for (assignment in fn.debugAssignments) {
			output.int(assignment.name);
			output.int(assignment.position);
			output.int(assignment.scopeEnd);
		}
	}

	function readFunction(input:QueryStoreReader):HlFunction {
		var type = input.int(), functionIndex = input.int(), registers = readInts(input);
		var opcodes = [for (_ in 0...input.int()) readInstruction(input)];
		var order:Array<HlDebugLocation> = [];
		for (_ in 0...input.int()) {
			var anchor = anchors.loadedId(input.int()),
				line = input.int(),
				column = input.int(),
				endLine = input.int(),
				endColumn = input.int(),
				start = input.int(),
				end = input.int(),
				flags = input.int(),
				generatedText = input.int() != 0;
			order.push(HlDebugLocation.of(compiler.ir.model.IrPosition.make(true, anchor, start, end, line, column,
				endLine,
				endColumn, generatedText, flags == 1 ? HlDebugLocation.GENERATED : null)));
		}
		var runs = readInts(input), locations:Array<HlDebugLocation> = [], at = 0;
		while (at + 1 < runs.length) {
			var index = runs[at], count = runs[at + 1];
			if (index < 0 || index >= order.length || count <= 0)
				throw new InternalError("invalid debug locations in query store");
			for (_ in 0...count)
				locations.push(order[index]);
			at += 2;
		}
		var assignments:Array<HlDebugAssignment> = [];
		for (_ in 0...input.int()) {
			var name = input.int(), position = input.int(), scopeEnd = input.int();
			assignments.push({name: name, position: position, scopeEnd: scopeEnd});
		}
		return new HlFunction(type, functionIndex, registers, opcodes, locations, assignments);
	}

	static function writeInstruction(instruction:HlInstruction, output:QueryStoreWriter):Void
		switch instruction {
			case Move(destination, source):
				output.int(0);
				output.int(destination);
				output.int(source);
			case LoadInt(destination, constant):
				output.int(1);
				output.int(destination);
				output.int(constant);
			case LoadFloat(destination, constant):
				output.int(2);
				output.int(destination);
				output.int(constant);
			case LoadString(destination, constant):
				output.int(3);
				output.int(destination);
				output.int(constant);
			case LoadBool(destination, value):
				output.int(4);
				output.int(destination);
				output.int(value ? 1 : 0);
			case LoadNull(destination):
				output.int(5);
				output.int(destination);
			case LoadType(destination, type):
				output.int(6);
				output.int(destination);
				output.int(type);
			case ToDyn(destination, source):
				output.int(7);
				output.int(destination);
				output.int(source);
			case GetType(destination, source):
				output.int(8);
				output.int(destination);
				output.int(source);
			case ToSFloat(destination, source):
				output.int(9);
				output.int(destination);
				output.int(source);
			case ToInt(destination, source):
				output.int(10);
				output.int(destination);
				output.int(source);
			case SafeCast(destination, source):
				output.int(11);
				output.int(destination);
				output.int(source);
			case UnsafeCast(destination, source):
				output.int(12);
				output.int(destination);
				output.int(source);
			case Ref(destination, source):
				output.int(13);
				output.int(destination);
				output.int(source);
			case StackArea(destination, size):
				output.int(14);
				output.int(destination);
				output.int(size);
			case Unref(destination, reference):
				output.int(15);
				output.int(destination);
				output.int(reference);
			case Setref(reference, source):
				output.int(16);
				output.int(reference);
				output.int(source);
			case RefOffset(destination, reference, index):
				output.int(17);
				output.int(destination);
				output.int(reference);
				output.int(index);
			case Trap(destination, target, preserveExceptionStack):
				output.int(18);
				output.int(destination);
				output.int(target);
				output.int(preserveExceptionStack ? 1 : 0);
			case EndTrap(destination, preserveExceptionStack):
				output.int(19);
				output.int(destination);
				output.int(preserveExceptionStack ? 1 : 0);
			case GlobalGet(destination, global):
				output.int(20);
				output.int(destination);
				output.int(global);
			case GlobalSet(global, source):
				output.int(21);
				output.int(global);
				output.int(source);
			case Add(destination, left, right):
				output.int(22);
				output.int(destination);
				output.int(left);
				output.int(right);
			case Sub(destination, left, right):
				output.int(23);
				output.int(destination);
				output.int(left);
				output.int(right);
			case Mul(destination, left, right):
				output.int(24);
				output.int(destination);
				output.int(left);
				output.int(right);
			case Div(destination, left, right):
				output.int(25);
				output.int(destination);
				output.int(left);
				output.int(right);
			case Mod(destination, left, right):
				output.int(26);
				output.int(destination);
				output.int(left);
				output.int(right);
			case BitAnd(destination, left, right):
				output.int(27);
				output.int(destination);
				output.int(left);
				output.int(right);
			case BitXor(destination, left, right):
				output.int(28);
				output.int(destination);
				output.int(left);
				output.int(right);
			case BitOr(destination, left, right):
				output.int(29);
				output.int(destination);
				output.int(left);
				output.int(right);
			case ShiftLeft(destination, left, right):
				output.int(30);
				output.int(destination);
				output.int(left);
				output.int(right);
			case ShiftRight(destination, left, right):
				output.int(31);
				output.int(destination);
				output.int(left);
				output.int(right);
			case UnsignedShiftRight(destination, left, right):
				output.int(32);
				output.int(destination);
				output.int(left);
				output.int(right);
			case UnsignedDiv(destination, left, right):
				output.int(33);
				output.int(destination);
				output.int(left);
				output.int(right);
			case UnsignedMod(destination, left, right):
				output.int(34);
				output.int(destination);
				output.int(left);
				output.int(right);
			case ToUFloat(destination, source):
				output.int(35);
				output.int(destination);
				output.int(source);
			case Call0(destination, functionIndex):
				output.int(36);
				output.int(destination);
				output.int(functionIndex);
			case Call1(destination, functionIndex, argument):
				output.int(37);
				output.int(destination);
				output.int(functionIndex);
				output.int(argument);
			case Call2(destination, functionIndex, argument1, argument2):
				output.int(38);
				output.int(destination);
				output.int(functionIndex);
				output.int(argument1);
				output.int(argument2);
			case CallN(destination, functionIndex, arguments):
				output.int(39);
				output.int(destination);
				output.int(functionIndex);
				writeInts(output, arguments);
			case StaticClosure(destination, functionIndex):
				output.int(40);
				output.int(destination);
				output.int(functionIndex);
			case InstanceClosure(destination, functionIndex, receiver):
				output.int(41);
				output.int(destination);
				output.int(functionIndex);
				output.int(receiver);
			case CallClosure(destination, closure, arguments):
				output.int(42);
				output.int(destination);
				output.int(closure);
				writeInts(output, arguments);
			case NullCheck(register):
				output.int(43);
				output.int(register);
			case ToVirtual(destination, source):
				output.int(44);
				output.int(destination);
				output.int(source);
			case CallMethod(destination, method, arguments):
				output.int(45);
				output.int(destination);
				output.int(method);
				writeInts(output, arguments);
			case New(destination, type, extra):
				output.int(46);
				output.int(destination);
				output.int(type);
				output.int(extra);
			case FieldGet(destination, object, field):
				output.int(47);
				output.int(destination);
				output.int(object);
				output.int(field);
			case FieldSet(object, field, source):
				output.int(48);
				output.int(object);
				output.int(field);
				output.int(source);
			case ArrayGet(destination, array, index):
				output.int(49);
				output.int(destination);
				output.int(array);
				output.int(index);
			case ArraySet(array, index, source):
				output.int(50);
				output.int(array);
				output.int(index);
				output.int(source);
			case GetI8(destination, pointer, offset):
				output.int(51);
				output.int(destination);
				output.int(pointer);
				output.int(offset);
			case GetI16(destination, pointer, offset):
				output.int(52);
				output.int(destination);
				output.int(pointer);
				output.int(offset);
			case GetMem(destination, pointer, offset):
				output.int(53);
				output.int(destination);
				output.int(pointer);
				output.int(offset);
			case SetI8(pointer, offset, source):
				output.int(54);
				output.int(pointer);
				output.int(offset);
				output.int(source);
			case SetI16(pointer, offset, source):
				output.int(55);
				output.int(pointer);
				output.int(offset);
				output.int(source);
			case SetMem(pointer, offset, source):
				output.int(56);
				output.int(pointer);
				output.int(offset);
				output.int(source);
			case ArraySize(destination, array):
				output.int(57);
				output.int(destination);
				output.int(array);
			case RefData(destination, array):
				output.int(58);
				output.int(destination);
				output.int(array);
			case MakeEnum(destination, constructor, arguments):
				output.int(59);
				output.int(destination);
				output.int(constructor);
				writeInts(output, arguments);
			case EnumIndex(destination, value):
				output.int(60);
				output.int(destination);
				output.int(value);
			case EnumField(destination, value, constructor, field):
				output.int(61);
				output.int(destination);
				output.int(value);
				output.int(constructor);
				output.int(field);
			case JumpSignedLessOrEqual(left, right, target):
				output.int(62);
				output.int(left);
				output.int(right);
				output.int(target);
			case JumpSignedLess(left, right, target):
				output.int(63);
				output.int(left);
				output.int(right);
				output.int(target);
			case JumpUnsignedLess(left, right, target):
				output.int(64);
				output.int(left);
				output.int(right);
				output.int(target);
			case JumpNull(value, target):
				output.int(65);
				output.int(value);
				output.int(target);
			case JumpEqual(left, right, target):
				output.int(66);
				output.int(left);
				output.int(right);
				output.int(target);
			case JumpTrue(condition, target):
				output.int(67);
				output.int(condition);
				output.int(target);
			case JumpFalse(condition, target):
				output.int(68);
				output.int(condition);
				output.int(target);
			case JumpSignedGreaterOrEqual(left, right, target):
				output.int(69);
				output.int(left);
				output.int(right);
				output.int(target);
			case JumpUnsignedGreaterOrEqual(left, right, target):
				output.int(70);
				output.int(left);
				output.int(right);
				output.int(target);
			case JumpSignedGreater(left, right, target):
				output.int(71);
				output.int(left);
				output.int(right);
				output.int(target);
			case JumpNotNull(value, target):
				output.int(72);
				output.int(value);
				output.int(target);
			case JumpNotEqual(left, right, target):
				output.int(73);
				output.int(left);
				output.int(right);
				output.int(target);
			case JumpNotLess(left, right, target):
				output.int(74);
				output.int(left);
				output.int(right);
				output.int(target);
			case JumpNotGreaterOrEqual(left, right, target):
				output.int(75);
				output.int(left);
				output.int(right);
				output.int(target);
			case Jump(target):
				output.int(76);
				output.int(target);
			case Switch(value, targets):
				output.int(77);
				output.int(value);
				writeInts(output, targets);
			case Label(id):
				output.int(78);
				output.int(id);
			case Return(register):
				output.int(79);
				output.int(register);
			case Throw(register):
				output.int(80);
				output.int(register);
			case Rethrow(register):
				output.int(81);
				output.int(register);
			case GetTID(destination, source):
				output.int(82);
				output.int(destination);
				output.int(source);
		}

	static function readInstruction(input:QueryStoreReader):HlInstruction
		return switch input.int() {
			case 0:
				var destination = input.int(), source = input.int();
				Move(destination, source);
			case 1:
				var destination = input.int(), constant = input.int();
				LoadInt(destination, constant);
			case 2:
				var destination = input.int(), constant = input.int();
				LoadFloat(destination, constant);
			case 3:
				var destination = input.int(), constant = input.int();
				LoadString(destination, constant);
			case 4:
				var destination = input.int(), value = input.int() != 0;
				LoadBool(destination, value);
			case 5:
				var destination = input.int();
				LoadNull(destination);
			case 6:
				var destination = input.int(), type = input.int();
				LoadType(destination, type);
			case 7:
				var destination = input.int(), source = input.int();
				ToDyn(destination, source);
			case 8:
				var destination = input.int(), source = input.int();
				GetType(destination, source);
			case 9:
				var destination = input.int(), source = input.int();
				ToSFloat(destination, source);
			case 10:
				var destination = input.int(), source = input.int();
				ToInt(destination, source);
			case 11:
				var destination = input.int(), source = input.int();
				SafeCast(destination, source);
			case 12:
				var destination = input.int(), source = input.int();
				UnsafeCast(destination, source);
			case 13:
				var destination = input.int(), source = input.int();
				Ref(destination, source);
			case 14:
				var destination = input.int(), size = input.int();
				StackArea(destination, size);
			case 15:
				var destination = input.int(), reference = input.int();
				Unref(destination, reference);
			case 16:
				var reference = input.int(), source = input.int();
				Setref(reference, source);
			case 17:
				var destination = input.int(), reference = input.int(), index = input.int();
				RefOffset(destination, reference, index);
			case 18:
				var destination = input.int(), target = input.int(), preserveExceptionStack = input.int() != 0;
				Trap(destination, target, preserveExceptionStack);
			case 19:
				var destination = input.int(), preserveExceptionStack = input.int() != 0;
				EndTrap(destination, preserveExceptionStack);
			case 20:
				var destination = input.int(), global = input.int();
				GlobalGet(destination, global);
			case 21:
				var global = input.int(), source = input.int();
				GlobalSet(global, source);
			case 22:
				var destination = input.int(), left = input.int(), right = input.int();
				Add(destination, left, right);
			case 23:
				var destination = input.int(), left = input.int(), right = input.int();
				Sub(destination, left, right);
			case 24:
				var destination = input.int(), left = input.int(), right = input.int();
				Mul(destination, left, right);
			case 25:
				var destination = input.int(), left = input.int(), right = input.int();
				Div(destination, left, right);
			case 26:
				var destination = input.int(), left = input.int(), right = input.int();
				Mod(destination, left, right);
			case 27:
				var destination = input.int(), left = input.int(), right = input.int();
				BitAnd(destination, left, right);
			case 28:
				var destination = input.int(), left = input.int(), right = input.int();
				BitXor(destination, left, right);
			case 29:
				var destination = input.int(), left = input.int(), right = input.int();
				BitOr(destination, left, right);
			case 30:
				var destination = input.int(), left = input.int(), right = input.int();
				ShiftLeft(destination, left, right);
			case 31:
				var destination = input.int(), left = input.int(), right = input.int();
				ShiftRight(destination, left, right);
			case 32:
				var destination = input.int(), left = input.int(), right = input.int();
				UnsignedShiftRight(destination, left, right);
			case 33:
				var destination = input.int(), left = input.int(), right = input.int();
				UnsignedDiv(destination, left, right);
			case 34:
				var destination = input.int(), left = input.int(), right = input.int();
				UnsignedMod(destination, left, right);
			case 35:
				var destination = input.int(), source = input.int();
				ToUFloat(destination, source);
			case 36:
				var destination = input.int(), functionIndex = input.int();
				Call0(destination, functionIndex);
			case 37:
				var destination = input.int(), functionIndex = input.int(), argument = input.int();
				Call1(destination, functionIndex, argument);
			case 38:
				var destination = input.int(),
					functionIndex = input.int(),
					argument1 = input.int(),
					argument2 = input.int();
				Call2(destination, functionIndex, argument1, argument2);
			case 39:
				var destination = input.int(), functionIndex = input.int(), arguments = readInts(input);
				CallN(destination, functionIndex, arguments);
			case 40:
				var destination = input.int(), functionIndex = input.int();
				StaticClosure(destination, functionIndex);
			case 41:
				var destination = input.int(), functionIndex = input.int(), receiver = input.int();
				InstanceClosure(destination, functionIndex, receiver);
			case 42:
				var destination = input.int(), closure = input.int(), arguments = readInts(input);
				CallClosure(destination, closure, arguments);
			case 43:
				var register = input.int();
				NullCheck(register);
			case 44:
				var destination = input.int(), source = input.int();
				ToVirtual(destination, source);
			case 45:
				var destination = input.int(), method = input.int(), arguments = readInts(input);
				CallMethod(destination, method, arguments);
			case 46:
				var destination = input.int(), type = input.int(), extra = input.int();
				New(destination, type, extra);
			case 47:
				var destination = input.int(), object = input.int(), field = input.int();
				FieldGet(destination, object, field);
			case 48:
				var object = input.int(), field = input.int(), source = input.int();
				FieldSet(object, field, source);
			case 49:
				var destination = input.int(), array = input.int(), index = input.int();
				ArrayGet(destination, array, index);
			case 50:
				var array = input.int(), index = input.int(), source = input.int();
				ArraySet(array, index, source);
			case 51:
				var destination = input.int(), pointer = input.int(), offset = input.int();
				GetI8(destination, pointer, offset);
			case 52:
				var destination = input.int(), pointer = input.int(), offset = input.int();
				GetI16(destination, pointer, offset);
			case 53:
				var destination = input.int(), pointer = input.int(), offset = input.int();
				GetMem(destination, pointer, offset);
			case 54:
				var pointer = input.int(), offset = input.int(), source = input.int();
				SetI8(pointer, offset, source);
			case 55:
				var pointer = input.int(), offset = input.int(), source = input.int();
				SetI16(pointer, offset, source);
			case 56:
				var pointer = input.int(), offset = input.int(), source = input.int();
				SetMem(pointer, offset, source);
			case 57:
				var destination = input.int(), array = input.int();
				ArraySize(destination, array);
			case 58:
				var destination = input.int(), array = input.int();
				RefData(destination, array);
			case 59:
				var destination = input.int(), constructor = input.int(), arguments = readInts(input);
				MakeEnum(destination, constructor, arguments);
			case 60:
				var destination = input.int(), value = input.int();
				EnumIndex(destination, value);
			case 61:
				var destination = input.int(), value = input.int(), constructor = input.int(), field = input.int();
				EnumField(destination, value, constructor, field);
			case 62:
				var left = input.int(), right = input.int(), target = input.int();
				JumpSignedLessOrEqual(left, right, target);
			case 63:
				var left = input.int(), right = input.int(), target = input.int();
				JumpSignedLess(left, right, target);
			case 64:
				var left = input.int(), right = input.int(), target = input.int();
				JumpUnsignedLess(left, right, target);
			case 65:
				var value = input.int(), target = input.int();
				JumpNull(value, target);
			case 66:
				var left = input.int(), right = input.int(), target = input.int();
				JumpEqual(left, right, target);
			case 67:
				var condition = input.int(), target = input.int();
				JumpTrue(condition, target);
			case 68:
				var condition = input.int(), target = input.int();
				JumpFalse(condition, target);
			case 69:
				var left = input.int(), right = input.int(), target = input.int();
				JumpSignedGreaterOrEqual(left, right, target);
			case 70:
				var left = input.int(), right = input.int(), target = input.int();
				JumpUnsignedGreaterOrEqual(left, right, target);
			case 71:
				var left = input.int(), right = input.int(), target = input.int();
				JumpSignedGreater(left, right, target);
			case 72:
				var value = input.int(), target = input.int();
				JumpNotNull(value, target);
			case 73:
				var left = input.int(), right = input.int(), target = input.int();
				JumpNotEqual(left, right, target);
			case 74:
				var left = input.int(), right = input.int(), target = input.int();
				JumpNotLess(left, right, target);
			case 75:
				var left = input.int(), right = input.int(), target = input.int();
				JumpNotGreaterOrEqual(left, right, target);
			case 76:
				var target = input.int();
				Jump(target);
			case 77:
				var value = input.int(), targets = readInts(input);
				Switch(value, targets);
			case 78:
				var id = input.int();
				Label(id);
			case 79:
				var register = input.int();
				Return(register);
			case 80:
				var register = input.int();
				Throw(register);
			case 81:
				var register = input.int();
				Rethrow(register);
			case 82:
				var destination = input.int(), source = input.int();
				GetTID(destination, source);
			case other: throw new InternalError('invalid HashLink instruction $other in query store');
		};

	static function writeInts(output:QueryStoreWriter, values:Array<Int>):Void {
		output.int(values.length);
		output.ints(values, 0, values.length);
	}

	static function readInts(input:QueryStoreReader):Array<Int>
		return [for (_ in 0...input.int()) input.int()];

	static function writeOptional(output:QueryStoreWriter, value:Null<Int>):Void {
		output.int(value == null ? 0 : 1);
		output.int(value ?? 0);
	}

	static function readOptional(input:QueryStoreReader):Null<Int> {
		var present = input.int() != 0, value = input.int();
		return present ? value : null;
	}
}

/**
 * Numbers of the store for ids of this process (requests, anchors), each written once per store: a segment writes those numbered
 * since the one before (`take`), and a load gives each number the id this process has for what it names (`loaded`).
 */
private class StoreNumbers {
	/** By id, its number in the store, or -1. Kept until the store is written whole: an id met again is not written again. */
	final numbers:Array<Int> = [];

	var next = 0;

	/** The ids numbered since the last segment. */
	var pending:Array<Int> = [];

	/** While loading, the id of each number. */
	var ids:Array<Int> = [];

	public function new() {}

	public function numberOf(id:Int):Int {
		while (numbers.length <= id)
			numbers.push(-1);
		var known = numbers[id];
		if (known >= 0)
			return known;
		var number = next++;
		numbers[id] = number;
		pending.push(id);
		return number;
	}

	public function loadedId(number:Int):Int {
		if (number < 0 || number >= ids.length)
			throw new InternalError('invalid number $number in query store');
		return ids[number];
	}

	/** Writes where the segment's numbers start and how many there are, and returns their ids, which the caller writes. */
	public function take(output:QueryStoreWriter):Array<Int> {
		var taken = pending;
		output.int(next - taken.length);
		output.int(taken.length);
		pending = [];
		return taken;
	}

	/** Reads what `take` wrote: how many ids the segment holds, which the caller reads and gives `loaded` in order. */
	public function loading(input:QueryStoreReader):Int {
		var first = input.int(), count = input.int();
		if (first != ids.length || count < 0)
			throw new InternalError("the numbers of a query store segment do not follow the segment before");
		return count;
	}

	public function loaded(id:Int):Void {
		while (numbers.length <= id)
			numbers.push(-1);
		numbers[id] = ids.length;
		ids.push(id);
		next = ids.length;
	}

	public function restart():Void {
		for (index in 0...numbers.length)
			numbers[index] = -1;
		next = 0;
		pending = [];
	}

	public function finishLoad():Void
		ids = [];
}
