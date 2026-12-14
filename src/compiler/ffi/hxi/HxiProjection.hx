package compiler.ffi.hxi;

import compiler.ffi.HaxeProjectionModel;
import compiler.ffi.hxi.HxiAbi.HxiAbi;
import compiler.ffi.hxi.HxiModel.HxiDeclaration;
import compiler.ffi.hxi.HxiModel.HxiInterface;
import compiler.ffi.hxi.HxiProjectedModule;
import compiler.ffi.hxi.HxiProjectionProfile;
import compiler.ir.Ir.IrCNative;

/** Public entry points for HXI projection planning and emission. */
@:nullSafety(Strict)
class HxiProjection {
	public static function validateProfile(path:String, model:HxiInterface, ?omitted:Map<String, Bool>,
			?visibleDeclarations:Map<String, HxiDeclaration>,
			profile:HxiProjectionProfile):Void
		HxiProjectionProfileValidator.validate(path, model, omitted, visibleDeclarations, profile);

	public static function plan(path:String, model:HxiInterface, ?omitted:Map<String, Bool>,
			?visibleDeclarations:Map<String, HxiDeclaration>,
			?providedAbi:HxiAbi, ?profile:HxiProjectionProfile):HaxeProjectionModel
		return HxiProjectionPlanner.plan(path, model, omitted, visibleDeclarations, providedAbi, profile);

	public static function cNatives(model:HxiInterface, ?omitted:Map<String, Bool>,
			?visibleDeclarations:Map<String, HxiDeclaration>, ?providedAbi:HxiAbi,
			?profile:HxiProjectionProfile):Array<IrCNative>
		return HxiHaxeEmitter.cNatives(model, omitted, visibleDeclarations, providedAbi, profile);

	public static function source(model:HxiInterface, ?omitted:Map<String, Bool>,
			?visibleDeclarations:Map<String, HxiDeclaration>, ?providedAbi:HxiAbi,
			?profile:HxiProjectionProfile):String {
		if (model.library == null)
			return "";
		var path = model.name + ".hxmap",
			planned = HxiProjectionPlanner.plan(path, model, omitted, visibleDeclarations, providedAbi, profile);
		var generated = HxiHaxeEmitter.emitModules(planned);
		return generated.length == 0 ? "" : generated[0].source;
	}

	/** Emit the projection as one or more Haxe modules according to its profile. */
	public static function modules(model:HxiInterface, ?omitted:Map<String, Bool>,
			?visibleDeclarations:Map<String, HxiDeclaration>, ?providedAbi:HxiAbi,
			?profile:HxiProjectionProfile):Array<HxiProjectedModule> {
		if (model.library == null)
			return [];
		var path = model.name + ".hxmap",
			planned = HxiProjectionPlanner.plan(path, model, omitted, visibleDeclarations, providedAbi, profile);
		return HxiHaxeEmitter.emitModules(planned);
	}
}
