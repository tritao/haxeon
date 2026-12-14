package compiler.ffi.hxi;

import compiler.ffi.hxi.HxiAbi.HxiAbi;
import compiler.ffi.hxi.HxiModel.HxiDeclaration;
import compiler.ffi.hxi.HxiModel.HxiInterface;
import compiler.ffi.NativeCallPlan.NativeCallPlan;
import compiler.ffi.NativeCallPlan.NativeDispatch;
import compiler.ffi.NativeCallPlan;

typedef HxiFunctionAbi = NativeCallPlan;

/** Lowers a normalized HXI function into its complete target-specific native signature. */
@:nullSafety(Strict)
class HxiNativeSignature {
	public static function lower(model:HxiInterface, abi:HxiAbi, ?visibleDeclarations:Map<String, HxiDeclaration>,
			?dispatches:Map<String, NativeDispatch>):Array<HxiFunctionAbi> {
		var semantics = HxiSemantics.normalize(model, abi, visibleDeclarations),
			declarations:Map<String, HxiDeclaration> = [];
		for (declaration in model.declarations)
			switch declaration {
				case Function(name, _, _, _, _, _, _, _):
					declarations.set(name, declaration);
				case _:
			}
		var result:Array<HxiFunctionAbi> = [];
		for (semantic in semantics.functions) {
			switch declarations.get(semantic.name) {
				case Function(name, parameters, returnType, symbol, blocking, callConvention, resultPolicy, _):
					result.push({
						name: name,
						symbol: symbol == null ? name : symbol,
						library: model.library,
						arguments: [for (parameter in parameters) abi.classify(parameter.type)],
						result: abi.classify(returnType, true),
						blocking: blocking,
						callConvention: callConvention,
						resultPolicy: resultPolicy,
						semantics: semantic,
						dispatch: dispatches == null
							|| dispatches.get(name) == null ? DirectSymbol : dispatches.get(name)
					});
				case _:
			}
		}
		return result;
	}
}
