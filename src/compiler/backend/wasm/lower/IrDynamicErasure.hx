package compiler.backend.wasm.lower;

import compiler.ir.model.Ir;
import compiler.ir.model.IrBodyBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrTypeIds;
import compiler.ir.model.IrTypeTools;
import compiler.ir.model.IrValueId;

/**
 * Rewrites a program so that no type mentions `Nullable` or `SharedRef`: each becomes `Dyn`, its representation on Wasm (a
 * boxed value, a shared reference held as any reference is). The Wasm backends and C header emitter still receive the erased
 * program. Shared IR retains nullable struct payload types so a future inline-storage lowering can use them before erasure,
 * and shared references until the target lowering has sent their arrays' accesses through the natives of any storage
 * (`IrTargetLowering`). Unaffected functions keep their identity for caches.
 */
class IrDynamicErasure {
	public static function run(program:IrProgram):IrProgram {
		if (!mentionsErased(program))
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
						name: field.name, type: IrTypeTools.erase(field.type),
						nativeLayout: field.nativeLayout
					}],
				methods: object.methods,
				boxedValue: object.boxedValue,
				inlineEnum: object.inlineEnum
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
				declaration: entry.declaration,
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

	/** Whether any type anywhere in the program is or contains a nullable or a shared reference (`IrTypeTools.erases`). */
	public static function mentionsErased(program:IrProgram):Bool {
		for (fn in program.functions)
			if (functionMentionsErased(fn))
				return true;
		for (object in program.objects)
			for (field in object.fields)
				if (IrTypeTools.erases(IrTypeTools.valueType(field.type)))
					return true;
		for (native in program.natives) {
			if (IrTypeTools.erases(native.result))
				return true;
			for (argument in native.arguments)
				if (IrTypeTools.erases(argument))
					return true;
		}
		for (native in program.cNatives) {
			if (IrTypeTools.erases(native.result))
				return true;
			for (argument in native.arguments)
				if (IrTypeTools.erases(argument))
					return true;
		}
		for (entry in program.interfaces) {
			for (method in entry.methods) {
				if (IrTypeTools.erases(method.result))
					return true;
				for (argument in method.arguments)
					if (IrTypeTools.erases(argument))
						return true;
			}
		}
		for (entry in program.enums)
			for (enumCase in entry.cases)
				for (type in enumCase.params)
					if (IrTypeTools.erases(type))
						return true;
		for (field in program.staticFields)
			if (IrTypeTools.erases(IrTypeTools.valueType(field.type)))
				return true;
		return false;
	}

	static function functionMentionsErased(fn:IrFunction):Bool {
		var body = fn.encodedBody();
		if (IrTypeTools.erases(IrTypeIds.type(body.result)))
			return true;
		for (index in 0...body.valueLimit()) {
			var value = IrValueId.of(index);
			if (body.hasValue(value) && IrTypeTools.erases(body.valueType(value)))
				return true;
		}
		for (row in body.rows())
			if (body.opcode(row) == IrOpcode.TypeValue && IrTypeTools.erases(body.typeOperand(row)))
				return true;
		return false;
	}

	/** `fn` with every type of its body erased (`IrTypeTools.erase`), on a copy; `fn` itself when it has no type to erase. */
	static function eraseFunction(fn:IrFunction, builder:IrBodyBuilder):IrFunction {
		if (!functionMentionsErased(fn))
			return fn;
		var body = fn.encodedBody().thaw(builder), erased:Map<Int, Int> = [];
		// Type ids are shared by every body, so each type is erased once.
		function erase(typeId:Int):Int {
			var known = erased.get(typeId);
			if (known != null)
				return known;
			var type = IrTypeIds.type(typeId),
				result = IrTypeTools.erases(type) ? IrTypeIds.id(IrTypeTools.erase(type)) : typeId;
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
