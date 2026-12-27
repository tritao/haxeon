package compiler.backend.wasm;

import compiler.core.InternalError;
import haxe.io.Bytes;
import haxe.io.BytesOutput;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmCatchClause;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.WasmTypes.WasmRefType;
import compiler.backend.wasm.WasmTypes.WasmHeapType;
import compiler.backend.wasm.WasmTypes.WasmStorageType;
import compiler.backend.wasm.WasmTypes.WasmFieldType;
import compiler.backend.wasm.WasmTypes.WasmCompositeType;
import compiler.backend.wasm.WasmTypes.WasmSubtype;
import compiler.backend.wasm.WasmTypes.WasmTypeGroup;
import compiler.backend.wasm.WasmTypes.WasmTypeEquality;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmModule.WasmGlobal;
import compiler.backend.wasm.WasmModule.WasmExport;
import compiler.backend.wasm.WasmModule.WasmDataSegment;
import compiler.backend.wasm.WasmModule.WasmCustomSection;
import compiler.backend.wasm.incremental.WasmUnitCache;

/** Encodes the small Wasm module model into standard WebAssembly binary format. */
@:allow(compiler.backend.wasm.incremental.WasmUnitCache)
class WasmEncoder {
	/** Export name of the module's exception tag. */
	public static inline final EXCEPTION_TAG_EXPORT = "__haxeon_exception";

	public static function encode(module:WasmModule):Bytes {
		WasmValidator.validate(module);
		for (imported in module.imports)
			module.importTypeIndex(imported.type);
		for (fn in module.functions)
			module.typeIndex(fn.type);
		var output = new BytesOutput();
		for (byte in [0, 97, 115, 109, 1, 0, 0, 0])
			output.writeByte(byte);
		writeSection(output, 1, encodeTypes(module.types));
		if (module.imports.length > 0 || module.importMemory)
			writeSection(output, 2, encodeImports(module));
		writeSection(output, 3, encodeFunctionTypes(module));
		if (module.tableMin != null)
			writeSection(output, 4, encodeTable(module.tableMin));
		if (module.memoryMin != null && !module.importMemory)
			writeSection(output, 5, encodeMemory(module.memoryMin));
		if (module.exceptionTagType != null)
			writeSection(output, 13, encodeTags(module.exceptionTagType));
		if (module.globals.length > 0)
			writeSection(output, 6, encodeGlobals(module.globals));
		var exports = module.exports.copy();
		if (module.exportMemory)
			exports.push({name: "memory", functionIndex: -1});
		if (module.exportTable)
			exports.push({name: "table", functionIndex: -2});
		// The host throws haxeon.wasm.HostError with the guest's own tag, so Haxe catches it (haxeon-host.js).
		if (module.exceptionTagType != null)
			exports.push({name: EXCEPTION_TAG_EXPORT, functionIndex: -3});
		if (exports.length > 0)
			writeSection(output, 7, encodeExports(exports, module.exportMemory, module.exportTable));
		if (module.start != null)
			writeSection(output, 8, encodeStart(module.start));
		if (module.tableMin != null && module.tableElements.length > 0)
			writeSection(output, 9, encodeElements(module.tableElements));
		// Instructions that name a data segment require the data count section before the code.
		if (Lambda.exists(module.data, segment -> segment.passive == true))
			writeSection(output, 12, encodeDataCount(module.data.length));
		writeSection(output, 10, encodeCode(module));
		if (module.data.length > 0)
			writeSection(output, 11, encodeData(module.data));
		if (module.customName != null)
			writeSection(output, 0, encodeName(module.customName, module));
		for (section in module.customSections)
			writeSection(output, 0, encodeCustom(section));
		return output.getBytes();
	}

	static function encodeCustom(section:WasmCustomSection):Bytes {
		var body = new BytesOutput();
		writeString(body, section.name);
		body.writeBytes(section.bytes, 0, section.bytes.length);
		return body.getBytes();
	}

	static function encodeTypes(types:Array<WasmTypeGroup>):Bytes {
		var body = new BytesOutput();
		writeU32(body, types.length);
		for (group in types)
			switch group {
				case Single(type):
					writeSubtype(body, type);
				case RecGroup(groupTypes):
					body.writeByte(0x4e);
					writeU32(body, groupTypes.length);
					for (type in groupTypes)
						writeSubtype(body, type);
			}
		return body.getBytes();
	}

	static function writeSubtype(output:BytesOutput, type:WasmSubtype):Void {
		if (!type.finalType || type.supertypes.length != 0) {
			output.writeByte(type.finalType ? 0x4f : 0x50);
			writeU32(output, type.supertypes.length);
			for (supertype in type.supertypes)
				writeU32(output, supertype);
		}
		writeCompositeType(output, type.composite);
	}

	static function writeCompositeType(output:BytesOutput, type:WasmCompositeType):Void {
		switch type {
			case Func(functionType):
				output.writeByte(0x60);
				writeTypes(output, functionType.parameters);
				writeTypes(output, functionType.results);
			case Struct(fields):
				output.writeByte(0x5f);
				writeU32(output, fields.length);
				for (field in fields)
					writeFieldType(output, field);
			case Array(field):
				output.writeByte(0x5e);
				writeFieldType(output, field);
		}
	}

	static function writeFieldType(output:BytesOutput, field:WasmFieldType):Void {
		writeStorageType(output, field.type);
		output.writeByte(field.mutable ? 1 : 0);
	}

	static function writeStorageType(output:BytesOutput, type:WasmStorageType):Void {
		switch type {
			case Value(value):
				writeValueType(output, value);
			case I8:
				output.writeByte(0x78);
			case I16:
				output.writeByte(0x77);
		}
	}

	static function encodeFunctionTypes(module:WasmModule):Bytes {
		var body = new BytesOutput();
		writeU32(body, module.functions.length);
		for (fn in module.functions)
			writeU32(body, module.typeIndex(fn.type));
		return body.getBytes();
	}

	static function encodeImports(module:WasmModule):Bytes {
		var body = new BytesOutput();
		writeU32(body, module.imports.length + (module.importMemory ? 1 : 0));
		for (imported in module.imports) {
			writeString(body, imported.module);
			writeString(body, imported.name);
			body.writeByte(0);
			writeU32(body, module.importTypeIndex(imported.type));
		}
		if (module.importMemory) {
			writeString(body, "env");
			writeString(body, "memory");
			body.writeByte(2);
			body.writeByte(module.sharedMemory ? 3 : 0);
			writeU32(body, module.memoryMin == null ? 0 : module.memoryMin);
			if (module.sharedMemory) {
				if (module.memoryMax == null)
					throw new InternalError("Shared memory requires a maximum");
				writeU32(body, module.memoryMax);
			}
		}
		return body.getBytes();
	}

	static function encodeGlobals(globals:Array<WasmGlobal>):Bytes {
		var body = new BytesOutput();
		writeU32(body, globals.length);
		for (global in globals) {
			writeValueType(body, global.type);
			body.writeByte(global.mutable ? 1 : 0);
			writeInstructions(body, global.init);
			body.writeByte(0x0b);
		}
		return body.getBytes();
	}

	static function encodeMemory(minimum:Int):Bytes {
		var body = new BytesOutput();
		writeU32(body, 1);
		body.writeByte(0);
		writeU32(body, minimum);
		return body.getBytes();
	}

	static function encodeTable(minimum:Int):Bytes {
		var body = new BytesOutput();
		writeU32(body, 1);
		body.writeByte(0x70);
		body.writeByte(0);
		writeU32(body, minimum);
		return body.getBytes();
	}

	static function encodeElements(elements:Array<Int>):Bytes {
		var body = new BytesOutput();
		writeU32(body, 1);
		body.writeByte(0);
		body.writeByte(0x41);
		writeS32(body, 0);
		body.writeByte(0x0b);
		writeU32(body, elements.length);
		for (element in elements)
			writeU32(body, element);
		return body.getBytes();
	}

	static function encodeExports(exports:Array<WasmExport>, exportMemory:Bool, exportTable:Bool):Bytes {
		var body = new BytesOutput();
		writeU32(body, exports.length);
		for (entry in exports) {
			writeString(body, entry.name);
			if (exportMemory && entry.functionIndex == -1) {
				body.writeByte(0x02);
				writeU32(body, 0);
			} else if (exportTable && entry.functionIndex == -2) {
				body.writeByte(0x01);
				writeU32(body, 0);
			} else if (entry.functionIndex == -3) {
				body.writeByte(0x04);
				writeU32(body, 0);
			} else {
				body.writeByte(0x00);
				writeU32(body, entry.functionIndex);
			}
		}
		return body.getBytes();
	}

	static function encodeStart(functionIndex:Int):Bytes {
		var body = new BytesOutput();
		writeU32(body, functionIndex);
		return body.getBytes();
	}

	static inline final PARALLEL_MIN_FUNCTIONS = 32;

	static function encodeCode(module:WasmModule):Bytes {
		var body = new BytesOutput();
		var functions = module.functions;
		var count = functions.length;
		writeU32(body, count);
		var threads = count >= PARALLEL_MIN_FUNCTIONS ? compiler.ir.pipeline.IrFunctionStages.irThreads() : 1;
		if (threads <= 1) {
			for (fn in functions) {
				var bytes = encodeFunctionBody(fn);
				writeU32(body, bytes.length);
				body.writeBytes(bytes, 0, bytes.length);
			}
		} else {
			var encoded:Array<Null<Bytes>> = [for (_ in 0...count) null];
			compiler.core.Parallel.forEachWith(count, threads, () -> 0, (index, _) -> {
				encoded[index] = encodeFunctionBody(functions[index]);
			}, 16);
			for (index in 0...count) {
				var bytes = encoded[index];
				if (bytes == null)
					throw new InternalError('Missing encoded Wasm function body at index $index');
				writeU32(body, bytes.length);
				body.writeBytes(bytes, 0, bytes.length);
			}
		}
		return body.getBytes();
	}

	/** The code-section payload for one function, excluding its length prefix. */
	public static function encodeFunctionBody(fn:WasmFunction):Bytes {
		if (fn.encodedBody != null) return fn.encodedBody;
		var body = new BytesOutput();
		var conversionLocal = -1;
		var locals = fn.locals;
		for (instruction in fn.body)
			if (instruction == I32FromF64 || instruction == I64FromF64) {
				conversionLocal = fn.type.parameters.length + locals.length;
				locals = locals.concat([{type: F64}]);
				break;
			}
		writeLocals(body, locals);
		writeInstructions(body, fn.body, conversionLocal);
		body.writeByte(0x0b);
		return body.getBytes();
	}

	static function encodeData(data:Array<WasmDataSegment>):Bytes {
		var hasPassive = Lambda.exists(data, segment -> segment.passive == true);
		var segments = hasPassive ? data : coalesceActiveData(data);
		var body = new BytesOutput();
		writeU32(body, segments.length);
		for (segment in segments) writeDataSegment(body, segment);
		return body.getBytes();
	}

	/** Merges adjacent active data segments (including tiny <= 8-byte alignment gaps) to cut framing overhead. */
	static function coalesceActiveData(data:Array<WasmDataSegment>):Array<WasmDataSegment> {
		if (data.length <= 1) return data;
		var merged:Array<WasmDataSegment> = [];
		var index = 0;
		while (index < data.length) {
			var first = data[index];
			var end = first.offset + first.bytes.length;
			var last = index;
			while (last + 1 < data.length) {
				var next = data[last + 1];
				var gap = next.offset - end;
				if (gap < 0 || gap > 8) break;
				end = next.offset + next.bytes.length;
				last++;
			}
			if (last == index) {
				merged.push(first);
			} else {
				var combined = Bytes.alloc(end - first.offset);
				for (i in index...(last + 1)) {
					var seg = data[i];
					combined.blit(seg.offset - first.offset, seg.bytes, 0, seg.bytes.length);
				}
				merged.push({offset: first.offset, bytes: combined});
			}
			index = last + 1;
		}
		return merged;
	}

	/** Segment bytes excluding the data vector count and section framing. */
	public static function encodedDataSegmentLength(segment:WasmDataSegment):Int {
		var body = new BytesOutput();
		writeDataSegment(body, segment);
		return body.getBytes().length;
	}

	static function writeDataSegment(body:BytesOutput, segment:WasmDataSegment):Void {
		if (segment.passive == true)
			body.writeByte(1);
		else {
			body.writeByte(0);
			body.writeByte(0x41);
			writeS32(body, segment.offset);
			body.writeByte(0x0b);
		}
		writeU32(body, segment.bytes.length);
		body.writeBytes(segment.bytes, 0, segment.bytes.length);
	}

	static function encodeDataCount(count:Int):Bytes {
		var body = new BytesOutput();
		writeU32(body, count);
		return body.getBytes();
	}

	static function encodeTags(typeIndex:Int):Bytes {
		var body = new BytesOutput();
		writeU32(body, 1);
		body.writeByte(0);
		writeU32(body, typeIndex);
		return body.getBytes();
	}

	static function encodeName(name:String, module:WasmModule):Bytes {
		var body = new BytesOutput();
		writeString(body, "name");
		var subsection = new BytesOutput();
		subsection.writeByte(1);
		var names = new BytesOutput();
		writeU32(names, module.functionCount());
		for (index in 0...module.imports.length) {
			writeU32(names, index);
			writeString(names, module.imports[index].name);
		}
		for (index in 0...module.functions.length) {
			writeU32(names, module.imports.length + index);
			writeString(names, module.functions[index].name);
		}
		var nameBytes = names.getBytes();
		writeU32(subsection, nameBytes.length);
		subsection.writeBytes(nameBytes, 0, nameBytes.length);
		var subsectionBytes = subsection.getBytes();
		body.writeBytes(subsectionBytes, 0, subsectionBytes.length);
		return body.getBytes();
	}

	static function writeSection(output:BytesOutput, id:Int, payload:Bytes):Void {
		output.writeByte(id);
		writeU32(output, payload.length);
		output.writeBytes(payload, 0, payload.length);
	}

	static function writeLocals(output:BytesOutput, locals:Array<WasmLocal>):Void {
		var groups:Array<{type:WasmValueType, count:Int}> = [];
		for (local in locals) {
			if (groups.length > 0 && WasmTypeEquality.valueTypes(groups[groups.length - 1].type, local.type))
				groups[groups.length - 1].count++;
			else
				groups.push({type: local.type, count: 1});
		}
		writeU32(output, groups.length);
		for (group in groups) {
			writeU32(output, group.count);
			writeValueType(output, group.type);
		}
	}

	static function writeTypes(output:BytesOutput, types:Array<WasmValueType>):Void {
		writeU32(output, types.length);
		for (type in types)
			writeValueType(output, type);
	}

	static function writeInstructions(output:BytesOutput, instructions:Array<WasmInstruction>,
			conversionLocal:Int = -1):Void {
		for (instruction in instructions)
			switch instruction {
				case Unreachable:
					output.writeByte(0x00);
				case Nop:
					output.writeByte(0x01);
				case Block(result):
					output.writeByte(0x02);
					writeBlockType(output, result);
				case Loop(result):
					output.writeByte(0x03);
					writeBlockType(output, result);
				case Try(result):
					output.writeByte(0x06);
					writeBlockType(output, result);
				case TryTable(result, catches):
					output.writeByte(0x1f);
					writeBlockType(output, result);
					writeU32(output, catches.length);
					for (clause in catches)
						switch clause {
							case Tag(tag, label):
								output.writeByte(0x00);
								writeU32(output, tag);
								writeU32(output, label);
							case CatchAll(label):
								output.writeByte(0x02);
								writeU32(output, label);
						}
				case If(result):
					output.writeByte(0x04);
					writeBlockType(output, result);
				case Else:
					output.writeByte(0x05);
				case Catch(tag):
					output.writeByte(0x07);
					writeU32(output, tag);
				case End:
					output.writeByte(0x0b);
				case Br(depth):
					output.writeByte(0x0c);
					writeU32(output, depth);
				case BrIf(depth):
					output.writeByte(0x0d);
					writeU32(output, depth);
				case BrTable(targets, defaultDepth):
					output.writeByte(0x0e);
					writeU32(output, targets.length);
					for (target in targets)
						writeU32(output, target);
					writeU32(output, defaultDepth);
				case Return:
					output.writeByte(0x0f);
				case Throw(tag):
					output.writeByte(0x08);
					writeU32(output, tag);
				case Call(index):
					output.writeByte(0x10);
					writeU32(output, index);
				case CallIndirect(typeIndex):
					output.writeByte(0x11);
					writeU32(output, typeIndex);
					output.writeByte(0);
				case MemoryCopy:
					output.writeByte(0xfc);
					writeU32(output, 10);
					writeU32(output, 0);
					writeU32(output, 0);
				case MemoryInit(dataIndex):
					output.writeByte(0xfc);
					writeU32(output, 8);
					writeU32(output, dataIndex);
					writeU32(output, 0);
				case DataDrop(dataIndex):
					output.writeByte(0xfc);
					writeU32(output, 9);
					writeU32(output, dataIndex);
				case MemoryFill:
					output.writeByte(0xfc);
					writeU32(output, 11);
					writeU32(output, 0);
				case MemorySize:
					output.writeByte(0x3f);
					output.writeByte(0);
				case MemoryGrow:
					output.writeByte(0x40);
					output.writeByte(0);
				case Drop:
					output.writeByte(0x1a);
				case LocalGet(index):
					output.writeByte(0x20);
					writeU32(output, index);
				case LocalSet(index):
					output.writeByte(0x21);
					writeU32(output, index);
				case LocalTee(index):
					output.writeByte(0x22);
					writeU32(output, index);
				case GlobalGet(index):
					output.writeByte(0x23);
					writeU32(output, index);
				case GlobalSet(index):
					output.writeByte(0x24);
					writeU32(output, index);
				case I32Load(offset):
					output.writeByte(0x28);
					writeU32(output, 2);
					writeU32(output, offset);
				case I32Load8S(offset):
					output.writeByte(0x2c);
					writeU32(output, 0);
					writeU32(output, offset);
				case I32Load8U(offset):
					output.writeByte(0x2d);
					writeU32(output, 0);
					writeU32(output, offset);
				case I32Load16S(offset):
					output.writeByte(0x2e);
					writeU32(output, 1);
					writeU32(output, offset);
				case I32Load16U(offset):
					output.writeByte(0x2f);
					writeU32(output, 1);
					writeU32(output, offset);
				case I32Store(offset):
					output.writeByte(0x36);
					writeU32(output, 2);
					writeU32(output, offset);
				case I32Store8(offset):
					output.writeByte(0x3a);
					writeU32(output, 0);
					writeU32(output, offset);
				case I32Store16(offset):
					output.writeByte(0x3b);
					writeU32(output, 1);
					writeU32(output, offset);
				case I64Load(offset):
					output.writeByte(0x29);
					writeU32(output, 3);
					writeU32(output, offset);
				case I64Store(offset):
					output.writeByte(0x37);
					writeU32(output, 3);
					writeU32(output, offset);
				case F32Load(offset):
					output.writeByte(0x2a);
					writeU32(output, 2);
					writeU32(output, offset);
				case F32Store(offset):
					output.writeByte(0x38);
					writeU32(output, 2);
					writeU32(output, offset);
				case F64Load(offset):
					output.writeByte(0x2b);
					writeU32(output, 3);
					writeU32(output, offset);
				case F64Store(offset):
					output.writeByte(0x39);
					writeU32(output, 3);
					writeU32(output, offset);
				case I32Const(value):
					output.writeByte(0x41);
					writeS32(output, value);
				case I64Const(value):
					output.writeByte(0x42);
					writeS64(output, value);
				case F32Const(value):
					output.writeByte(0x43);
					writeF32(output, value);
				case F64Const(value):
					output.writeByte(0x44);
					writeF64(output, value);
				case I32Add:
					output.writeByte(0x6a);
				case I32Sub:
					output.writeByte(0x6b);
				case I32Mul:
					output.writeByte(0x6c);
				case I32DivS:
					output.writeByte(0x6d);
				case I32RemS:
					output.writeByte(0x6f);
				case I32DivU:
					output.writeByte(0x6e);
				case I32RemU:
					output.writeByte(0x70);
				case I32LtU:
					output.writeByte(0x49);
				case I32LeU:
					output.writeByte(0x4d);
				case I64DivU:
					output.writeByte(0x80);
				case I64RemU:
					output.writeByte(0x82);
				case I64LeU:
					output.writeByte(0x58);
				case F64ConvertI32U:
					output.writeByte(0xb8);
				case F64ConvertI64U:
					output.writeByte(0xba);
				case I32And:
					output.writeByte(0x71);
				case I32Xor:
					output.writeByte(0x73);
				case I32Or:
					output.writeByte(0x72);
				case I32Shl:
					output.writeByte(0x74);
				case I32ShrS:
					output.writeByte(0x75);
				case I32ShrU:
					output.writeByte(0x76);
				case I32Eqz:
					output.writeByte(0x45);
				case I32Eq:
					output.writeByte(0x46);
				case I32LtS:
					output.writeByte(0x48);
				case I32LeS:
					output.writeByte(0x4c);
				case I64Add:
					output.writeByte(0x7c);
				case I64Sub:
					output.writeByte(0x7d);
				case I64Mul:
					output.writeByte(0x7e);
				case I64DivS:
					output.writeByte(0x7f);
				case I64RemS:
					output.writeByte(0x81);
				case I64And:
					output.writeByte(0x83);
				case I64Xor:
					output.writeByte(0x85);
				case I64Or:
					output.writeByte(0x84);
				case I64Shl:
					output.writeByte(0x86);
				case I64ShrS:
					output.writeByte(0x87);
				case I64ShrU:
					output.writeByte(0x88);
				case I64Eqz:
					output.writeByte(0x50);
				case I64Eq:
					output.writeByte(0x51);
				case I64LtS:
					output.writeByte(0x53);
				case I64LtU:
					output.writeByte(0x54);
				case I64LeS:
					output.writeByte(0x57);
				case F32Add:
					output.writeByte(0x92);
				case F32Sub:
					output.writeByte(0x93);
				case F32Mul:
					output.writeByte(0x94);
				case F32Div:
					output.writeByte(0x95);
				case F64Add:
					output.writeByte(0xa0);
				case F64Sub:
					output.writeByte(0xa1);
				case F64Mul:
					output.writeByte(0xa2);
				case F64Div:
					output.writeByte(0xa3);
				case F64Ceil:
					output.writeByte(0x9b);
				case F64Floor:
					output.writeByte(0x9c);
				case F64Sqrt:
					output.writeByte(0x9f);
				case F64Abs:
					output.writeByte(0x99);
				case F64Min:
					output.writeByte(0xa4);
				case F64Max:
					output.writeByte(0xa5);
				case F32Eq:
					output.writeByte(0x5b);
				case F32Lt:
					output.writeByte(0x5d);
				case F32Le:
					output.writeByte(0x5f);
				case F64Eq:
					output.writeByte(0x61);
				case F64Lt:
					output.writeByte(0x63);
				case F64Le:
					output.writeByte(0x65);
				case F64ConvertI32S:
					output.writeByte(0xb7);
				case F64ConvertI64S:
					output.writeByte(0xb9);
				case I64ExtendI32S:
					output.writeByte(0xac);
				case I64ExtendI32U:
					output.writeByte(0xad);
				case F64PromoteF32:
					output.writeByte(0xbb);
				case F32DemoteF64:
					output.writeByte(0xb6);
				case I32WrapI64:
					output.writeByte(0xa7);
				case I32FromF64, I64FromF64:
					writeSignedTruncation(output, conversionLocal, instruction == I64FromF64);
				case I32ReinterpretF32:
					output.writeByte(0xbc);
				case F32ReinterpretI32:
					output.writeByte(0xbe);
				case I64ReinterpretF64:
					output.writeByte(0xbd);
				case F64ReinterpretI64:
					output.writeByte(0xbf);
				case RefNull(heapType):
					output.writeByte(0xd0);
					writeHeapType(output, heapType);
				case RefIsNull:
					output.writeByte(0xd1);
				case RefEq:
					output.writeByte(0xd3);
				case RefTest(type):
					output.writeByte(0xfb);
					writeU32(output, type.nullable ? 21 : 20);
					writeHeapType(output, type.heap);
				case RefCast(type):
					output.writeByte(0xfb);
					writeU32(output, type.nullable ? 23 : 22);
					writeHeapType(output, type.heap);
				case StructNew(typeIndex):
					writeGcOpcode(output, 0, typeIndex);
				case StructNewDefault(typeIndex):
					writeGcOpcode(output, 1, typeIndex);
				case StructGet(typeIndex, fieldIndex):
					writeGcOpcode(output, 2, typeIndex);
					writeU32(output, fieldIndex);
				case StructGetSigned(typeIndex, fieldIndex):
					writeGcOpcode(output, 3, typeIndex);
					writeU32(output, fieldIndex);
				case StructGetUnsigned(typeIndex, fieldIndex):
					writeGcOpcode(output, 4, typeIndex);
					writeU32(output, fieldIndex);
				case StructSet(typeIndex, fieldIndex):
					writeGcOpcode(output, 5, typeIndex);
					writeU32(output, fieldIndex);
				case ArrayNew(typeIndex):
					writeGcOpcode(output, 6, typeIndex);
				case ArrayNewDefault(typeIndex):
					writeGcOpcode(output, 7, typeIndex);
				case ArrayNewData(typeIndex, dataIndex):
					writeGcOpcode(output, 9, typeIndex);
					writeU32(output, dataIndex);
				case ArrayGet(typeIndex):
					writeGcOpcode(output, 11, typeIndex);
				case ArrayGetSigned(typeIndex):
					writeGcOpcode(output, 12, typeIndex);
				case ArrayGetUnsigned(typeIndex):
					writeGcOpcode(output, 13, typeIndex);
				case ArraySet(typeIndex):
					writeGcOpcode(output, 14, typeIndex);
				case ArrayLen:
					output.writeByte(0xfb);
					writeU32(output, 15);
				case ArrayCopy(destinationTypeIndex, sourceTypeIndex):
					output.writeByte(0xfb);
					writeU32(output, 17);
					writeU32(output, destinationTypeIndex);
					writeU32(output, sourceTypeIndex);
				case ArrayFill(typeIndex):
					writeGcOpcode(output, 16, typeIndex);
			}
	}

	static function writeSignedTruncation(output:BytesOutput, local:Int, wide:Bool):Void {
		if (local < 0) throw new InternalError("Signed float truncation requires a function local");
		var limit = wide ? 9223372036854775808.0 : 2147483648.0;
		// Negative overflow already saturates to the desired minimum. The ordered comparison also rejects NaN.
		writeInstructions(output, [LocalTee(local), F64Const(-limit), LocalGet(local), F64Const(limit), F64Lt]);
		output.writeByte(0x1b); // select
		output.writeByte(0xfc);
		writeU32(output, wide ? 6 : 2);
	}

	static function writeGcOpcode(output:BytesOutput, subopcode:Int, typeIndex:Int):Void {
		output.writeByte(0xfb);
		writeU32(output, subopcode);
		writeU32(output, typeIndex);
	}

	static function writeBlockType(output:BytesOutput, type:Null<WasmValueType>):Void {
		if (type == null)
			output.writeByte(0x40);
		else
			writeValueType(output, type);
	}

	static function writeValueType(output:BytesOutput, type:WasmValueType):Void {
		switch type {
			case I32:
				output.writeByte(0x7f);
			case I64:
				output.writeByte(0x7e);
			case F32:
				output.writeByte(0x7d);
			case F64:
				output.writeByte(0x7c);
			case Ref(refType):
				writeRefType(output, refType);
		}
	}

	static function writeRefType(output:BytesOutput, type:WasmRefType):Void {
		if (type.nullable) {
			switch type.heap {
				case Any, Eq, I31, Struct, Array, Func, Extern, None, NoExtern, NoFunc, Exn, NoExn:
					writeHeapType(output, type.heap);
				default:
					output.writeByte(0x63);
					writeHeapType(output, type.heap);
			}
		} else {
			output.writeByte(0x64);
			writeHeapType(output, type.heap);
		}
	}

	static function writeHeapType(output:BytesOutput, type:WasmHeapType):Void {
		switch type {
			case Any:
				output.writeByte(0x6e);
			case Eq:
				output.writeByte(0x6d);
			case I31:
				output.writeByte(0x6c);
			case Struct:
				output.writeByte(0x6b);
			case Array:
				output.writeByte(0x6a);
			case Func:
				output.writeByte(0x70);
			case Extern:
				output.writeByte(0x6f);
			case None:
				output.writeByte(0x71);
			case NoExtern:
				output.writeByte(0x72);
			case NoFunc:
				output.writeByte(0x73);
			case Exn:
				output.writeByte(0x69);
			case NoExn:
				output.writeByte(0x74);
			case Type(index):
				writeS32(output, index);
		}
	}

	static function writeString(output:BytesOutput, value:String):Void {
		var bytes = Bytes.ofString(value);
		writeU32(output, bytes.length);
		output.writeBytes(bytes, 0, bytes.length);
	}

	static function writeU32(output:BytesOutput, value:Int):Void {
		var current = value;
		do {
			var byte = current & 0x7f;
			current = current >>> 7;
			if (current != 0)
				byte |= 0x80;
			output.writeByte(byte);
		} while (current != 0);
	}

	static function writeS32(output:BytesOutput, value:Int):Void {
		var current = value, more = true;
		while (more) {
			var byte = current & 0x7f;
			current = current >> 7;
			var sign = (byte & 0x40) != 0;
			more = !((current == 0 && !sign) || (current == -1 && sign));
			if (more)
				byte |= 0x80;
			output.writeByte(byte);
		}
	}

	/** `value` as a signed LEB128, seven bits a byte from the lowest, until the rest is the sign of the last byte written. */
	static function writeS64(output:BytesOutput, value:haxe.Int64):Void {
		var zero = haxe.Int64.ofInt(0), minusOne = haxe.Int64.ofInt(-1);
		while (true) {
			var byte = haxe.Int64.toInt(value) & 0x7f;
			value = haxe.Int64.shr(value, 7);
			var last = (haxe.Int64.compare(value, zero) == 0 && byte & 0x40 == 0)
				|| (haxe.Int64.compare(value, minusOne) == 0 && byte & 0x40 != 0);
			output.writeByte(last ? byte : byte | 0x80);
			if (last)
				return;
		}
	}

	static function writeF32(output:BytesOutput, value:Float):Void {
		var bytes = Bytes.alloc(4);
		bytes.setFloat(0, value);
		output.writeBytes(bytes, 0, 4);
	}

	static function writeF64(output:BytesOutput, value:Float):Void {
		var bytes = Bytes.alloc(8);
		bytes.setDouble(0, value);
		output.writeBytes(bytes, 0, 8);
	}
}
