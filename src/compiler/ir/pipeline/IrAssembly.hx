package compiler.ir.pipeline;

import compiler.ir.analysis.IrTypeAwareWalk.IrWalkResult;
import compiler.ir.gen.IrGenerator;
import compiler.ir.model.Ir.IrCNative;
import compiler.ir.model.Ir.IrEnum;
import compiler.ir.model.Ir.IrInterface;
import compiler.ir.model.Ir.IrNative;
import compiler.ir.model.Ir.IrObject;
import compiler.ir.model.Ir.IrProgram;
import compiler.ir.model.Ir.IrStaticField;
import compiler.ir.model.IrFunction;

/**
 * The program `IrProgramAssembler.assemble` builds while the stages of `IrPipeline.assembly` run: the functions and the tables, and
 * what one stage leaves for a later one, null until the stage that makes it has run. The last stages turn it into `program`.
 */
@:nullSafety(Strict)
class IrAssembly {
	public final generator:IrGenerator;
	public var functions:Array<IrFunction>;
	public var natives:Array<IrNative>;
	public var objects:Array<IrObject>;
	public var interfaces:Array<IrInterface>;
	public var enums:Array<IrEnum>;
	public var staticFields:Array<IrStaticField>;
	public var cNatives:Array<IrCNative>;
	public var reflectableObjects:Array<String>;

	/** The walk from the entry of a build that is not live: the natives reached code calls and, in a pruned build, the Dynamic dispatch of enums and structs. */
	public var dispatchWalk:Null<IrWalkResult> = null;

	/**
	 * The interface boxes the reached conversions of value types made after `dispatchWalk` (`IrValueInterfaceBoxes`): created as
	 * the walk's classes are, which it could not see.
	 */
	public final interfaceBoxes:Map<String, Bool> = [];

	/** The functions `dispatchWalk` does not reach, in a pruned build. */
	public var unreached:Null<Map<String, Bool>> = null;

	/** The input of the enum Dynamic dispatch. */
	public var reflectionInput:Null<IrProgram> = null;

	/** The natives reached code calls (the walk's, then the prune's); null in a live HashLink build, which walks nothing. */
	public var reachedNatives:Null<compiler.core.Symbol.SymbolMap<Bool>> = null;

	/** Where the functions a stage generated start, for the stage after it that rewrites only those. */
	public var generatedStart:Int = 0;

	/** The program with its enum storage chosen, for the inline enum lowering. */
	public var enumInput:Null<IrProgram> = null;

	/** Lookups the assembly stages share over the tables as they stand (`IrProgramIndex.ofAssembly`). */
	public var index:Null<compiler.ir.model.IrProgramIndex> = null;

	/** The finished program. */
	public var program:Null<IrProgram> = null;

	public function new(generator:IrGenerator, functions:Array<IrFunction>, natives:Array<IrNative>,
			objects:Array<IrObject>, interfaces:Array<IrInterface>, enums:Array<IrEnum>,
			staticFields:Array<IrStaticField>, cNatives:Array<IrCNative>,
			reflectableObjects:Array<String>) {
		this.generator = generator;
		this.functions = functions;
		this.natives = natives;
		this.objects = objects;
		this.interfaces = interfaces;
		this.enums = enums;
		this.staticFields = staticFields;
		this.cNatives = cNatives;
		this.reflectableObjects = reflectableObjects;
	}
}
