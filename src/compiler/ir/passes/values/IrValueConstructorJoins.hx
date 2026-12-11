package compiler.ir.passes.values;

import compiler.ir.model.Ir;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrObjectTable;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPassScratch;
import compiler.ir.model.IrProgramIndex;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;

/**
 * Fused pre-scalar-arguments per-function stage combining:
 * 1. `IrValueConstructors` (bounded value constructor & struct accessor expansion), and
 * 2. `IrValuePhiScalarization` (scalar-argument-joins: value phi scalarization before scalar call ABI selection).
 *
 * Extends `IrValueConstructors` directly so `IrFunctionPass.functionValue` facts record on the active stage pass,
 * while running both transforms under a single `IrFunctionStages.programStage` boundary so `IrStageMemos` freezes
 * and retains at most one output `IrBody` per function instead of two.
 */
@:nullSafety(Strict)
class IrValueConstructorJoins extends IrValueConstructors {
	public static inline final STAGE = "value-constructor-joins";

	static inline final FACT_CONSTRUCTOR = 0;
	static inline final FACT_VALUE_OBJECT = 1;
	static inline final FACT_PHI_DECLARATIONS = 2;

	static inline final CALLS_CONSTRUCTOR = 1;
	static inline final HAS_OBJECT_PHI = 2;

	final scalarizeJoins:Bool;
	final objectsMap:Map<String, IrObject>;
	final table:IrObjectTable;
	final layouts:IrInlineValueLayout;
	final packets:Map<String, Bool>;
	final phiDeclarations:() -> Int;

	public function new(program:IrProgram, scratch:IrPassScratch, memos:Null<IrStageMemos>, scalarizeJoins:Bool) {
		super(program, scratch, memos);
		this.scalarizeJoins = scalarizeJoins;
		this.objectsMap = IrProgramIndex.of(program).objectsByName();
		this.table = IrObjectTable.of(objectsMap);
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
	}

	static inline function objectName(type:IrType):Null<String>
		return switch type {
			case Obj(name): name;
			default: null;
		};

	override public function parallel():Bool
		return stageMemos == null;

	override public function parallelSummarize():Bool
		return true;

	override public function summarize(fn:IrFunction):Int {
		var mayCall = fn.mayContain(IrOpcode.MethodCall) || fn.mayContain(IrOpcode.Call);
		var mayPhi = scalarizeJoins && fn.mayContain(IrOpcode.Phi);
		if (!mayCall && !mayPhi)
			return 0;
		var target = (mayCall ? CALLS_CONSTRUCTOR : 0) | (mayPhi ? HAS_OBJECT_PHI : 0);
		var bits = 0;
		var body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var op = body.opcode(row);
				if (mayCall && (bits & CALLS_CONSTRUCTOR) == 0) {
					if (op == IrOpcode.MethodCall
						|| (op == IrOpcode.Call && StringTools.endsWith(body.symbol(row).name, ".new")))
						bits |= CALLS_CONSTRUCTOR;
				}
				if (mayPhi && (bits & HAS_OBJECT_PHI) == 0 && op == IrOpcode.Phi) {
					if (objectName(body.valueType(body.output(row))) != null)
						bits |= HAS_OBJECT_PHI;
				}
				if (bits == target)
					return bits;
				row = body.nextRow(row);
			}
		}
		return bits;
	}

	override public function fact(kind:Int, key:String):Int
		return switch kind {
			case FACT_CONSTRUCTOR:
				super.fact(0, key);
			case FACT_VALUE_OBJECT:
				var object = table.get(key);
				object != null && object.isValue ? 1 : 0;
			case FACT_PHI_DECLARATIONS:
				phiDeclarations();
			default:
				0;
		};

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		if (summary == 0)
			return fn;
		var source = fn.encodedBody();
		var currentBody = source;
		var edited:Null<IrBody> = null;
		var mutated = false;

		// 1. Bounded value constructor and struct accessor expansion.
		if ((summary & CALLS_CONSTRUCTOR) != 0) {
			var expanded = expandBody(source, reader, FACT_CONSTRUCTOR);
			if (expanded != source) {
				edited = expanded;
				currentBody = expanded;
				mutated = true;
			}
		}

		// 2. Scalar-argument value phi scalarization (runs on the same thawed body if constructors expanded it).
		if (scalarizeJoins && (mutated || (summary & HAS_OBJECT_PHI) != 0) && currentBody.mayContain(IrOpcode.Phi)) {
			var found = false;
			for (block in 0...currentBody.blockCount()) {
				var row = currentBody.firstRow(block);
				while (row >= 0 && !found) {
					if (currentBody.opcode(row) == IrOpcode.Phi) {
						var name = objectName(currentBody.valueType(currentBody.output(row)));
						if (name != null && reader.read(FACT_VALUE_OBJECT, name) == 1)
							found = true;
					}
					row = currentBody.nextRow(row);
				}
				if (found)
					break;
			}
			if (found) {
				reader.read(FACT_PHI_DECLARATIONS, "");
				var s = parallel() || reader.isRecording() ? IrPassScratch.worker() : scratch;
				if (edited == null) {
					var thawed = currentBody.forEditing(s.bodyBuilder);
					var before = thawed.edits;
					var result = IrValuePhiScalarization.runBody(thawed, objectsMap, table, layouts, packets, s);
					if (result != thawed || thawed.edits != before) {
						edited = result;
						currentBody = result;
						mutated = true;
					}
				} else {
					var before = edited.edits;
					var result = IrValuePhiScalarization.runBody(edited, objectsMap, table, layouts, packets, s);
					if (result != edited || edited.edits != before) {
						edited = result;
						currentBody = result;
						mutated = true;
					}
				}
			}
		}

		if (!mutated || edited == null)
			return fn;
		return IrFunction.ofOwnedBody(edited);
	}
}
