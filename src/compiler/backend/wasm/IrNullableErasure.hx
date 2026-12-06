package compiler.backend.wasm;

import compiler.ir.model.Ir;
import compiler.ir.model.IrBodyBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrTypeIds;
import compiler.ir.model.IrTypeTools;
import compiler.ir.model.IrValueId;

/**
 * Rewrites a program so that no type mentions `Nullable`: each becomes `Dyn`, its current boxed representation. The Wasm
 * backends and C header emitter still receive the erased program. Shared IR retains nullable struct payload types so a
 * future inline-storage lowering can use them before erasure. Unaffected functions keep their identity for caches.
 */
class IrNullableErasure {
	public static function run(program:IrProgram):IrProgram {
		if (!mentionsNullable(program))
			return program;
		var result = new IrProgram(program.entryPoint).keepFacts(program);
		result.natives = [for (native in program.natives) eraseNative(native)];
		result.cNatives = [for (native in program.cNatives) eraseCNative(native)];
		var builder = new IrBodyBuilder();
		result.functions = [for (fn in program.functions) eraseFunction(fn, builder)];
		// Payload-width semantics have already been lowered before a nullable field becomes an opaque Dynamic slot.
		result.objects = [for (object in program.objects)
			{
				name: object.name,
				isValue: object.isValue,
				nativeLayout: object.nativeLayout,
				base: object.base,
				interfaces: object.interfaces,
				fields: [for (field in object.fields)
					{
						name: field.name, type: IrTypeTools.erase(IrTypeTools.valueType(field.type)),
						nativeLayout: field.nativeLayout,
						scalarStorage: field.scalarStorage,
						nullableScalarStorage: null
					}],
				methods: object.methods
			}];
		result.interfaces = [for (entry in program.interfaces)
			{
				name: entry.name,
				bases: entry.bases,
				methods: [for (method in entry.methods)
					{
						name: method.name,
						arguments: [for (argument in method.arguments) IrTypeTools.erase(argument)],
						result: IrTypeTools.erase(method.result)
					}]
			}];
		result.enums = [for (entry in program.enums)
			{
				name: entry.name,
				isRecursive: entry.isRecursive,
				inlineStorage: entry.inlineStorage,
				cases: [for (enumCase in entry.cases)
					{
						name: enumCase.name, params: [for (type in enumCase.params) IrTypeTools.erase(type)]
					}]
			}];
		result.staticFields = [for (field in program.staticFields)
			{
				name: field.name, type: IrTypeTools.erase(IrTypeTools.valueType(field.type))
			}];
		return result;
	}

	/** Whether any type anywhere in the program is or contains a nullable primitive. */
	public static function mentionsNullable(program:IrProgram):Bool {
		for (fn in program.functions)
			if (functionMentionsNullable(fn))
				return true;
		for (object in program.objects)
			for (field in object.fields)
				if (IrTypeTools.containsNullable(IrTypeTools.valueType(field.type)))
					return true;
		for (native in program.natives) {
			if (IrTypeTools.containsNullable(native.result))
				return true;
			for (argument in native.arguments)
				if (IrTypeTools.containsNullable(argument))
					return true;
		}
		for (native in program.cNatives) {
			if (IrTypeTools.containsNullable(native.result))
				return true;
			for (argument in native.arguments)
				if (IrTypeTools.containsNullable(argument))
					return true;
		}
		for (entry in program.interfaces) {
			for (method in entry.methods) {
				if (IrTypeTools.containsNullable(method.result))
					return true;
				for (argument in method.arguments)
					if (IrTypeTools.containsNullable(argument))
						return true;
			}
		}
		for (entry in program.enums)
			for (enumCase in entry.cases)
				for (type in enumCase.params)
					if (IrTypeTools.containsNullable(type))
						return true;
		for (field in program.staticFields)
			if (IrTypeTools.containsNullable(IrTypeTools.valueType(field.type)))
				return true;
		return false;
	}

	static function functionMentionsNullable(fn:IrFunction):Bool {
		var body = fn.encodedBody();
		if (IrTypeTools.containsNullable(IrTypeIds.type(body.result)))
			return true;
		for (index in 0...body.valueLimit()) {
			var value = IrValueId.of(index);
			if (body.hasValue(value) && IrTypeTools.containsNullable(body.valueType(value)))
				return true;
		}
		for (row in body.rows())
			if (body.opcode(row) == IrOpcode.TypeValue && IrTypeTools.containsNullable(body.typeOperand(row)))
				return true;
		return false;
	}

	/** `fn` with every type of its body erased (`IrTypeTools.erase`), on a copy; `fn` itself when it has no nullable type. */
	static function eraseFunction(fn:IrFunction, builder:IrBodyBuilder):IrFunction {
		if (!functionMentionsNullable(fn))
			return fn;
		var body = fn.encodedBody().thaw(builder), erased:Map<Int, Int> = [];
		// Type ids are shared by every body, so each type is erased once.
		function erase(typeId:Int):Int {
			var known = erased.get(typeId);
			if (known != null)
				return known;
			var type = IrTypeIds.type(typeId),
				result = IrTypeTools.containsNullable(type) ? IrTypeIds.id(IrTypeTools.erase(type)) : typeId;
			erased.set(typeId, result);
			return result;
		}
		for (index in 0...body.valueLimit()) {
			var value = IrValueId.of(index);
			if (body.hasValue(value)) {
				var typeId = body.valueTypeId(value), replaced = erase(typeId);
				if (replaced != typeId)
					body.setValueType(value, replaced);
			}
		}
		for (row in body.rows())
			if (body.opcode(row) == IrOpcode.TypeValue) {
				var typeId = body.aux(row), replaced = erase(typeId);
				if (replaced != typeId)
					body.setAux(row, replaced);
			}
		var result = erase(body.result);
		if (result != body.result)
			body.setResult(result);
		return IrFunction.ofOwnedBody(body);
	}

	static function eraseNative(native:IrNative):IrNative
		return {
			name: native.name,
			library: native.library,
			symbol: native.symbol,
			arguments: [for (argument in native.arguments) IrTypeTools.erase(argument)],
			result: IrTypeTools.erase(native.result),
			generatedFunctionDependencies: native.generatedFunctionDependencies
		};

	static function eraseCNative(native:IrCNative):IrCNative
		return {
			name: native.name,
			library: native.library,
			symbol: native.symbol,
			signature: native.signature,
			pointerOwnership: native.pointerOwnership,
			pointerRelease: native.pointerRelease,
			pointerLength: native.pointerLength,
			pointerNullable: native.pointerNullable,
			pointerSize: native.pointerSize,
			fixedResult: native.fixedResult,
			arguments: [for (argument in native.arguments) IrTypeTools.erase(argument)],
			argumentModes: native.argumentModes,
			result: IrTypeTools.erase(native.result),
			blocking: native.blocking
		};
}
