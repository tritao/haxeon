package compiler.ir.passes.scalars;

import compiler.core.InternalError;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrObjectTable;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPassScratch;
import compiler.ir.model.IrProgramIndex;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.ir.passes.values.IrValuePhiScalarization;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;

/**
 * Fused pre-inliner value-object scalarization stage combining:
 * 1. `IrValuePhiScalarization` (splitting value phis into scalar snapshots), and
 * 2. `IrScalarReplacement` (eliminating non-escaping value allocations and in-place field construction).
 *
 * Running both under a single `IrFunctionStages.programStage` boundary means `IrStageMemos` freezes and retains
 * at most one output `IrBody` per function instead of two, and functions rewritten by phi scalarization are
 * immediately scalar-replaced in place on the same thawed `IrBody`.
 */
@:nullSafety(Strict)
class IrValueScalarReplacement extends IrFunctionPass {
	public static inline final STAGE = "value-scalar-replacement";

	static inline final FACT_VALUE_OBJECT = 0;
	static inline final FACT_PHI_DECLARATIONS = 1;
	static inline final FACT_SR_DECLARATIONS = 2;

	static inline final HAS_OBJECT_PHI = 1;
	static inline final HAS_OBJECT_VALUE_INIT = 2;

	final objectsMap:Map<String, IrObject>;
	final table:IrObjectTable;
	final layouts:IrInlineValueLayout;
	final packets:Map<String, Bool>;
	final phiDeclarations:() -> Int;
	final srDeclarations:() -> Int;
	final hashLink:Bool;
	final scratch:IrPassScratch;
	final memos:Null<IrStageMemos>;
	final program:IrProgram;

	public function new(program:IrProgram, scalarObjects:Null<IrObjectTable>, hashLink:Bool, scratch:IrPassScratch,
			memos:Null<IrStageMemos>) {
		this.program = program;
		this.objectsMap = IrProgramIndex.of(program).objectsByName();
		this.table = scalarObjects != null ? scalarObjects : IrObjectTable.of(objectsMap);
		this.layouts = new IrInlineValueLayout(table);
		var packetMap:Map<String, Bool> = [];
		for (declaration in program.enums) {
			var storage = declaration.inlineStorage;
			if (storage != null)
				packetMap.set(storage, true);
		}
		this.packets = packetMap;
		if (memos == null) {
			this.phiDeclarations = () -> 0;
		} else {
			var facts = memos.stageFacts;
			this.phiDeclarations = () -> facts.intern(IrInlineValueLayout.valueDeclarations(program.objects)
				+ "\npackets "
				+ [for (declaration in program.enums) declaration.inlineStorage].join(","));
		}
		this.srDeclarations = IrInlineValueLayout.declarationsFact(program.objects, memos);
		this.hashLink = hashLink;
		this.scratch = scratch;
		this.memos = memos;
	}

	static inline function objectName(type:IrType):Null<String>
		return switch type {
			case Obj(name): name;
			default: null;
		};

	override public function parallelMemoized():Bool
		return true;

	override public function readsFactValues():Bool
		return false;

	override public function parallel():Bool
		return memos == null;

	override public function parallelSummarize():Bool
		return true;

	override public function hasSummary():Bool
		return true;

	override public function hasPrepare():Bool
		return false;

	override public function usesParallelIndex():Bool
		return false;

	override public function makesRequests():Bool
		return false;

	override public function appendsOnly():Bool
		return true;

	override public function skipsEmptySummary():Bool
		return true;

	override public function summarize(fn:IrFunction):Int {
		var mayPhi = fn.mayContain(IrOpcode.Phi);
		var mayInit = fn.mayContain(IrOpcode.ValueInit);
		if (!mayPhi && !mayInit)
			return 0;
		var target = (mayPhi ? HAS_OBJECT_PHI : 0) | (mayInit ? HAS_OBJECT_VALUE_INIT : 0);
		var bits = 0;
		var body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var op = body.opcode(row);
				if (mayPhi && (bits & HAS_OBJECT_PHI) == 0 && op == IrOpcode.Phi) {
					if (objectName(body.valueType(body.output(row))) != null)
						bits |= HAS_OBJECT_PHI;
				} else if (mayInit && (bits & HAS_OBJECT_VALUE_INIT) == 0 && op == IrOpcode.ValueInit) {
					if (objectName(body.valueType(body.output(row))) != null)
						bits |= HAS_OBJECT_VALUE_INIT;
				}
				if (bits == target)
					return bits;
				row = body.nextRow(row);
			}
		}
		return bits;
	}

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {}

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageMemos.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool
		return stage.sameTables(program);

	override public function fact(kind:Int, key:String):Int
		return switch kind {
			case FACT_VALUE_OBJECT:
				var object = table.get(key);
				object != null && object.isValue ? 1 : 0;
			case FACT_PHI_DECLARATIONS:
				phiDeclarations();
			case FACT_SR_DECLARATIONS:
				srDeclarations();
			default:
				0;
		};

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		if (summary == 0)
			return fn;
		var currentBody = fn.encodedBody();
		var edited:Null<IrBody> = null;
		var mutated = false;
		var localScratch:Null<IrPassScratch> = null;

		// 1. Value phi scalarization.
		if ((summary & HAS_OBJECT_PHI) != 0 && currentBody.mayContain(IrOpcode.Phi)) {
			var foundPhi = false;
			for (block in 0...currentBody.blockCount()) {
				var row = currentBody.firstRow(block);
				while (row >= 0 && !foundPhi) {
					if (currentBody.opcode(row) == IrOpcode.Phi) {
						var name = objectName(currentBody.valueType(currentBody.output(row)));
						if (name != null) {
							reader.read(FACT_VALUE_OBJECT, name);
							var object = table.get(name);
							if (object != null && object.isValue)
								foundPhi = true;
						}
					}
					row = currentBody.nextRow(row);
				}
				if (foundPhi)
					break;
			}
			if (foundPhi) {
				reader.read(FACT_PHI_DECLARATIONS, "");
				var s = parallel() || reader.isRecording() ? IrPassScratch.worker() : scratch;
				localScratch = s;
				var thawed = currentBody.forEditing(s.bodyBuilder);
				var before = thawed.edits;
				var result = IrValuePhiScalarization.runBody(thawed, objectsMap, table, layouts, packets, s);
				if (result != thawed || thawed.edits != before) {
					edited = result;
					currentBody = result;
					mutated = true;
				}
			}
		}

		// 2. Scalar replacement (runs on the same thawed body if phi scalarization edited it).
		if ((mutated || (summary & HAS_OBJECT_VALUE_INIT) != 0) && currentBody.mayContain(IrOpcode.ValueInit)) {
			var foundInit = false;
			for (block in 0...currentBody.blockCount()) {
				var row = currentBody.firstRow(block);
				while (row >= 0 && !foundInit) {
					if (currentBody.opcode(row) == IrOpcode.ValueInit) {
						var name = objectName(currentBody.valueType(currentBody.output(row)));
						if (name != null) {
							reader.read(FACT_VALUE_OBJECT, name);
							var object = table.get(name);
							if (object != null && object.isValue)
								foundInit = true;
						}
					}
					row = currentBody.nextRow(row);
				}
				if (foundInit)
					break;
			}
			if (foundInit) {
				reader.read(FACT_SR_DECLARATIONS, "");
				var s:IrPassScratch = localScratch != null
					? localScratch : (parallel() || reader.isRecording() ? IrPassScratch.worker() : scratch);
				if (edited == null) {
					var thawed = currentBody.forEditing(s.bodyBuilder);
					var before = thawed.edits;
					if (IrScalarReplacement.runBody(thawed, table, s, false, hashLink) && thawed.edits != before) {
						edited = thawed;
						currentBody = thawed;
						mutated = true;
					}
				} else {
					var before = edited.edits;
					if (IrScalarReplacement.runBody(edited, table, s, false, hashLink) && edited.edits != before)
						mutated = true;
				}
			}
		}

		if (!mutated || edited == null)
			return fn;
		return IrFunction.ofOwnedBody(edited);
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void
		throw new InternalError("Value scalar replacement asks for no helper");

	override public function finish(functions:Array<IrFunction>):Array<IrFunction>
		return functions;
}
