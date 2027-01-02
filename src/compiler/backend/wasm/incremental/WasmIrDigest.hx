package compiler.backend.wasm.incremental;

import compiler.core.WideDigest;
import compiler.ir.Ir.IrClassIdState;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.IrBody;
import compiler.ir.IrFunction.IrFunctionKind;
import compiler.ir.IrFunction.IrValueArraySlotOperation;
import compiler.ir.IrPosition;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIds;
import compiler.query.StoredBackendUnits;

/**
 * Zero-allocation streaming digests of IR program tables and IR function bodies directly into `WideDigest`.
 * Replaces temporary `CanonicalIrCodec.encodeTables(program)` and `IrBodyCodec.encode(fn)` byte allocations
 * in `WasmUnitCache` and `WasmBuildManifest` while hashing the exact same semantic structure.
 */
class WasmIrDigest {
	/** Streams `program`'s entry point, declaration tables, and class ids directly into `d` without allocating temporary buffers. */
	public static function digestProgramTables(program:IrProgram, d:WideDigest):Void {
		d.string(program.entryPoint);
		digestWalkTables(program, d);
		digestClassIds(program.classIds, d);
	}

	/** Computes a 128-bit streaming digest of `body` using caller-owned `d`. */
	public static function bodyFingerprint(body:IrBody, d:WideDigest):BackendUnitFingerprint {
		d.reset();
		digestBody(body, d);
		d.finish();
		return StoredBackendUnits.fingerprintOf(d);
	}

	/** Streams every field of `body` (header, kind, arguments, blocks, rows, aux payloads, positions, bindings) into `d` with zero allocations. */
	public static function digestBody(body:IrBody, d:WideDigest):Void {
		d.string(body.name);
		digestIrType(d, IrTypeIds.type(body.result));
		d.bool(body.inlineHint);
		d.int(body.retention);
		d.int(body.nonNullMask);
		digestFunctionKind(d, body.kind);
		var argCount = body.argumentCount();
		d.int(argCount);
		for (i in 0...argCount) {
			var v = body.argument(i);
			d.int(v);
			digestIrType(d, body.valueType(v));
			d.string(body.valueName(v));
		}
		var blockCount = body.blockCount();
		d.int(blockCount);
		for (block in 0...blockCount) {
			d.int(body.blockId(block));
			var row = body.firstRow(block);
			while (row >= 0) {
				var op = body.opcode(row);
				d.int(op);
				var out = body.output(row);
				d.int(out);
				if (out.exists()) {
					digestIrType(d, body.valueType(out));
					d.string(body.valueName(out));
				}
				var opCount = body.operandCount(row);
				d.int(opCount);
				for (o in 0...opCount)
					d.int(body.operand(row, o));
				switch op.aux() {
					case Plain:
						d.int(body.aux(row));
					case FloatIndex:
						var bits = runtime.FloatBits.toInt64(body.float(row));
						d.int(bits.high);
						d.int(bits.low);
					case StringIndex:
						d.string(body.string(row));
					case TypeId:
						digestIrType(d, IrTypeIds.type(body.aux(row)));
					case SymbolId:
						digestIrSymbol(d, body.symbol(row));
					case SymbolFlag:
						var raw = body.aux(row);
						digestIrSymbol(d, IrSymbol.at(raw >> 1));
						d.int(raw & 1);
					case IntRun:
						var len = body.runLength(row);
						d.int(len);
						for (i in 0...len)
							d.int(body.auxInt(row, i));
					case SymbolRun:
						var len = body.runLength(row);
						d.int(len);
						digestIrSymbol(d, IrSymbol.at(body.auxInt(row, 0)));
						for (i in 1...len)
							d.int(body.auxInt(row, i));
					case SymbolPair:
						digestIrSymbol(d, IrSymbol.at(body.auxInt(row, 0)));
						digestIrSymbol(d, IrSymbol.at(body.auxInt(row, 1)));
				}
				digestPosition(d, body.position(row));
				row = body.nextRow(row);
			}
			d.int(-1);
		}
		var bindingCount = body.bindingCount();
		d.int(bindingCount);
		for (i in 0...bindingCount) {
			d.string(body.bindingIdentity(i));
			d.string(body.bindingName(i));
			var v = body.bindingValue(i);
			d.int(v);
			digestIrType(d, body.valueType(v));
			if (body.isInlineBinding(i)) {
				d.int(1);
				digestPosition(d, body.inlineBindingMarker(i));
			} else {
				d.int(0);
				digestAnchor(d, body.bindingAnchor(i));
				d.int(body.bindingScopeStart(i));
			}
			d.int(body.bindingScopeEnd(i));
		}
	}

	static function digestWalkTables(program:IrProgram, d:WideDigest):Void {
		d.int(program.natives.length);
		for (native in program.natives) {
			d.string(native.name);
			d.string(native.library);
			d.string(native.symbol);
			digestIrTypes(d, native.arguments);
			digestIrType(d, native.result);
			var deps = native.generatedFunctionDependencies;
			d.int(deps == null ? 0 : deps.length);
			if (deps != null)
				for (dep in deps)
					d.string(dep);
		}
		d.int(program.cNatives.length);
		for (native in program.cNatives) {
			d.string(native.name);
			d.string(native.library);
			d.string(native.symbol);
			d.string(native.signature);
			d.string(native.pointerOwnership);
			digestOptionalString(d, native.pointerRelease);
			digestOptionalString(d, native.pointerLength);
			d.bool(native.pointerNullable);
			d.bool(native.blocking);
			d.int(native.pointerSize ?? 0);
			var fixed = native.fixedResult;
			d.bool(fixed != null);
			if (fixed != null) {
				d.int(fixed.size);
				d.int(fixed.alignment);
				d.bool(fixed.pointerFree);
			}
			digestIrTypes(d, native.arguments);
			d.int(native.argumentModes.length);
			for (mode in native.argumentModes)
				switch mode {
					case Value:
						d.int(0);
					case BytesInput(lengthArgument):
						d.int(1);
						d.int(lengthArgument);
					case BytesOutput(lengthArgument):
						d.int(2);
						d.int(lengthArgument);
					case Output:
						d.int(3);
					case InputOutput:
						d.int(4);
					case BytesInputOutput(lengthArgument):
						d.int(5);
						d.int(lengthArgument);
					case BytesSize:
						d.int(6);
					case FixedOutput(size, alignment, pointerFree):
						d.int(7);
						d.int(size);
						d.int(alignment);
						d.bool(pointerFree);
					case FixedInputOutput(size, alignment, pointerFree):
						d.int(8);
						d.int(size);
						d.int(alignment);
						d.bool(pointerFree);
					case FixedInput(size, alignment, pointerFree):
						d.int(9);
						d.int(size);
						d.int(alignment);
						d.bool(pointerFree);
					case FixedValue(size, alignment, pointerFree):
						d.int(10);
						d.int(size);
						d.int(alignment);
						d.bool(pointerFree);
				}
			digestIrType(d, native.result);
		}
		d.int(program.objects.length);
		for (object in program.objects) {
			d.string(object.name);
			d.bool(object.isValue);
			digestOptionalString(d, object.base);
			d.int(object.interfaces.length);
			for (iface in object.interfaces)
				d.string(iface);
			var objectLayout = object.nativeLayout;
			d.bool(objectLayout != null);
			if (objectLayout != null) {
				d.string(objectLayout.target);
				d.int(objectLayout.size);
				d.int(objectLayout.alignment);
			}
			d.int(object.fields.length);
			for (field in object.fields) {
				d.string(field.name);
				digestIrType(d, field.type);
				var fieldLayout = field.nativeLayout;
				d.bool(fieldLayout != null);
				if (fieldLayout != null) {
					d.int(fieldLayout.offset);
					d.int(fieldLayout.size);
					d.int(fieldLayout.alignment);
					d.bool(fieldLayout.signed);
					d.bool(fieldLayout.inlineRecord);
				}
				d.bool(field.nonNull == true);
			}
			d.int(object.methods.length);
			for (method in object.methods) {
				d.string(method.name);
				d.string(method.functionName.name);
			}
			digestOptionalString(d, object.boxedValue);
			digestOptionalString(d, object.inlineEnum);
			digestOptionalString(d, object.optionalComponents);
			var nullableResult = object.nullableResult;
			d.bool(nullableResult != null);
			if (nullableResult != null)
				digestIrType(d, nullableResult);
			var optionalFields = object.optionalFields;
			d.int(optionalFields == null ? 0 : optionalFields.length);
			if (optionalFields != null)
				for (field in optionalFields)
					d.string(field);
		}
		d.int(program.interfaces.length);
		for (iface in program.interfaces) {
			d.string(iface.name);
			d.int(iface.bases.length);
			for (base in iface.bases)
				d.string(base);
			d.int(iface.methods.length);
			for (method in iface.methods) {
				d.string(method.name);
				digestIrTypes(d, method.arguments);
				digestIrType(d, method.result);
			}
		}
		d.int(program.enums.length);
		for (enumDecl in program.enums) {
			d.string(enumDecl.name);
			d.bool(enumDecl.isRecursive == true);
			digestOptionalString(d, enumDecl.inlineStorage);
			digestOptionalString(d, enumDecl.declaration);
			d.int(enumDecl.cases.length);
			for (ctor in enumDecl.cases) {
				d.string(ctor.name);
				digestIrTypes(d, ctor.params);
			}
		}
		d.int(program.staticFields.length);
		for (field in program.staticFields) {
			d.string(field.name);
			digestIrType(d, field.type);
			d.bool(field.nonNull == true);
		}
	}

	static function digestClassIds(state:IrClassIdState, d:WideDigest):Void {
		var names = [for (name in state.ids.keys()) name];
		std.Comparison.sort(names);
		d.int(names.length);
		for (name in names) {
			d.string(name);
			d.int(state.ids.get(name) ?? 0);
		}
		d.int(state.next);
		d.bool(state.ofProgram);
	}

	static inline function digestIrSymbol(d:WideDigest, sym:IrSymbol):Void {
		d.string(sym.name);
		d.int(sym.flags);
	}

	static inline function digestAnchor(d:WideDigest, anchorId:Int):Void {
		var entry = compiler.core.SourceAnchor.at(anchorId);
		d.string(entry.path);
		d.string(entry.key);
	}

	static function digestPosition(d:WideDigest, pos:IrPosition):Void {
		var located = pos.located(), inlined = pos.isInlined();
		d.int((located ? 1 : 0) | (pos.generatedText() ? 2 : 0) | (pos.isGenerated() ? 4 : 0) | (inlined ? 8 : 0));
		var reason = pos.generatedReasonSymbol();
		if (reason >= 0)
			d.string(IrSymbol.at(reason).name);
		if (located) {
			digestAnchor(d, pos.anchor());
			d.int(pos.start());
			d.int(pos.end());
			d.int(pos.line());
			d.int(pos.column());
			d.int(pos.endLine());
			d.int(pos.endColumn());
		}
		if (inlined) {
			d.string(IrSymbol.at(pos.inlinedFunction()).name);
			digestPosition(d, pos.inlinedAt());
		}
	}

	static function digestFunctionKind(d:WideDigest, kind:IrFunctionKind):Void {
		switch kind {
			case Ordinary:
				d.int(0);
			case ClosureAdapter(source, target):
				d.int(1);
				digestIrType(d, source);
				digestIrType(d, target);
			case ClosureCast(target):
				d.int(2);
				digestIrType(d, target);
			case ClosureVarargs(target):
				d.int(3);
				digestIrType(d, target);
			case GenericSpecialization(generic):
				d.int(4);
				d.string(generic);
			case SourceLambda:
				d.int(5);
			case IterationAdapter:
				d.int(6);
			case GeneratedHelper:
				d.int(7);
			case OptionalScalar(original, declaration):
				d.int(8);
				d.string(original);
				digestFunctionKind(d, declaration);
			case NullableScalarArguments(scalarAbi):
				d.int(9);
				d.bool(scalarAbi);
			case WasmClosureRestore:
				d.int(10);
			case ScalarArguments(original, declaration):
				d.int(11);
				d.string(original);
				digestFunctionKind(d, declaration);
			case ValueArraySlot(namespace, element, operation):
				d.int(12);
				d.int(namespace);
				digestIrType(d, element);
				digestSlotOperation(d, operation);
			case EnumEquality(reflective):
				d.int(13);
				d.bool(reflective);
			case EnumDynamicUnbox(type):
				d.int(14);
				digestIrType(d, type);
			case EnumTagAdapter(type, box):
				d.int(15);
				digestIrType(d, type);
				d.bool(box);
			case Provider(subject, operation):
				d.int(16);
				digestIrType(d, subject);
				d.string(operation);
			case DefaultArgumentsEntry:
				d.int(17);
			case ScalarClosure(type, role):
				d.int(18);
				digestIrType(d, type);
				d.int(switch role {
					case SignatureCheck: 0;
					case Erase: 1;
					case Restore: 2;
					case ErasedCall: 3;
					case RestoredCall: 4;
				});
			case ValueLaneRuntime(role):
				d.int(19);
				d.int(switch role {
					case CapacityFor: 0;
					case Reserve: 1;
					case PrepareWrite: 2;
					case ClearElement: 3;
					case ClearRange: 4;
					case Move: 5;
					case Resize: 6;
					case Insert: 7;
					case RemoveAt: 8;
					case Copy: 9;
					case Slice: 10;
					case Concat: 11;
					case Splice: 12;
					case Reverse: 13;
				});
			case EnumDynamicBox(type, view):
				d.int(20);
				digestIrType(d, type);
				d.bool(view);
			case EnumDynamicTest(type, exact):
				d.int(21);
				digestIrType(d, type);
				d.bool(exact);
			case EnumDynamicEquality(reflective):
				d.int(22);
				d.bool(reflective);
			case InlineEnumCase(type, role):
				d.int(23);
				digestIrType(d, type);
				switch role {
					case Construct(constructor):
						d.int(0);
						d.int(constructor);
					case Field(constructor, field):
						d.int(1);
						d.int(constructor);
						d.int(field);
					case NullValue:
						d.int(2);
					case Index:
						d.int(3);
					case IsNull:
						d.int(4);
				}
			case OptionalField(owner, field, path, role):
				d.int(24);
				digestIrType(d, owner);
				d.string(field);
				d.int(path.length);
				for (step in path)
					d.string(step);
				switch role {
					case FieldRead:
						d.int(0);
					case FieldWrite:
						d.int(1);
					case PlaceRead(unwrapped):
						d.int(2);
						d.bool(unwrapped);
					case PlaceWrite:
						d.int(3);
					case PlaceMethod(method):
						d.int(4);
						d.string(method);
				}
			case NullableScalar(scalar, role):
				d.int(25);
				digestIrType(d, scalar);
				switch role {
					case Require:
						d.int(0);
					case Equal:
						d.int(1);
					case Make:
						d.int(2);
					case Payload:
						d.int(3);
					case Normalize(size, signed):
						d.int(4);
						d.int(size);
						d.bool(signed);
				}
			case FreshArguments(original):
				d.int(26);
				d.string(original);
		}
	}

	static function digestSlotOperation(d:WideDigest, operation:IrValueArraySlotOperation):Void {
		switch operation {
			case Read(slot, path, carrier):
				d.int(0);
				d.int(slot);
				d.int(path.length);
				for (step in path)
					d.string(step);
				d.bool(carrier);
			case Write(slot, path, carrier):
				d.int(1);
				d.int(slot);
				d.int(path.length);
				for (step in path)
					d.string(step);
				d.bool(carrier);
			case Check(path, includeSelf):
				d.int(2);
				d.int(path.length);
				for (step in path)
					d.string(step);
				d.bool(includeSelf);
			case OptionalWrite(path, type):
				d.int(3);
				d.int(path.length);
				for (step in path)
					d.string(step);
				digestIrType(d, type);
			case RequireScalar(type):
				d.int(4);
				digestIrType(d, type);
		}
	}

	static inline function digestOptionalString(d:WideDigest, value:Null<String>):Void {
		d.bool(value != null);
		if (value != null)
			d.string(value);
	}

	static function digestIrTypes(d:WideDigest, types:Array<IrType>):Void {
		d.int(types.length);
		for (type in types)
			digestIrType(d, type);
	}

	static function digestIrType(d:WideDigest, type:IrType):Void {
		switch type {
			case Void:
				d.int(0);
			case I32:
				d.int(1);
			case Bool:
				d.int(2);
			case F64:
				d.int(3);
			case Bytes:
				d.int(4);
			case Dyn:
				d.int(5);
			case TypeRef:
				d.int(6);
			case Array(element):
				d.int(7);
				digestIrType(d, element);
			case Enum(symbol):
				d.int(8);
				d.string(symbol.name());
			case Obj(symbol):
				d.int(9);
				d.string(symbol.name());
			case Abstract(symbol):
				d.int(10);
				d.string(symbol.name());
			case Virtual(symbol):
				d.int(11);
				d.string(symbol.name());
			case Function(arguments, result):
				d.int(12);
				digestIrTypes(d, arguments);
				digestIrType(d, result);
			case I64:
				d.int(13);
			case ManagedBytes:
				d.int(14);
			case Iterator(element):
				d.int(15);
				digestIrType(d, element);
			case RawPtr:
				d.int(16);
			case F32:
				d.int(17);
			case Nullable(element):
				d.int(18);
				digestIrType(d, element);
			case EnumTag(symbol):
				d.int(19);
				d.string(symbol.name());
			case I8:
				d.int(20);
			case U8:
				d.int(21);
			case I16:
				d.int(22);
			case U16:
				d.int(23);
			case U32:
				d.int(24);
			case U64:
				d.int(25);
			case Structure(symbol):
				d.int(26);
				d.string(symbol.name());
			case SharedRef:
				d.int(27);
		}
	}
}
