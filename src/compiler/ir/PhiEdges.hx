package compiler.ir;

import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch.IrValueMarks;
import compiler.ir.IrPosition;
import compiler.ir.IrValueId;

/**
 * Gives each branch-to-phi edge a block for its parallel copies without mutating cached SSA (`splitBody`), with tables kept
 * from one body to the next.
 */
@:nullSafety(Strict)
class PhiEdges {
	/** The blocks with phis, by id. */
	final phiBlocks = new IrValueMarks();

	/** Each edge block made: the block the edge leaves, the one it enters, and its id, in the order they were made. */
	final edgeFrom:Array<Int> = [];

	final edgeTo:Array<Int> = [];
	final edgeIds:Array<Int> = [];

	/** The provenance each edge block's jump takes: its branch's. */
	final edgePositions:Array<IrPosition> = [];

	/** The id the next edge block takes. */
	var nextId = 0;

	public function new() {}

	/**
	 * `body` with an edge block for each branch or switch edge into a block with phis, as `split` does: the same body when it has
	 * none, else a copy (made with `builder`) whose edge blocks follow its own, numbered from past its largest block id.
	 */
	public function splitBody(body:IrBody, builder:IrBodyBuilder):IrBody {
		phiBlocks.clear();
		nextId = 0;
		for (block in 0...body.blockCount()) {
			var id = body.blockId(block);
			if (id >= nextId)
				nextId = id + 1;
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Phi) {
					phiBlocks.add(id);
					break;
				}
				row = body.nextRow(row);
			}
		}
		var splits = false;
		for (block in 0...body.blockCount()) {
			var terminator = body.terminatorRow(block);
			if (terminator < 0)
				continue;
			var opcode = body.opcode(terminator);
			if (opcode == IrOpcode.Branch || opcode == IrOpcode.Switch)
				for (index in 0...body.successorCount(terminator))
					if (phiBlocks.has(body.successor(terminator, index)))
						splits = true;
			if (splits)
				break;
		}
		if (!splits)
			return body;
		var result = body.thaw(builder);
		// Redirecting the first edge overwrites a target before its new block is appended.
		result.prepareForAppend();
		edgeFrom.truncate(0);
		edgeTo.truncate(0);
		edgeIds.truncate(0);
		edgePositions.truncate(0);
		for (block in 0...result.blockCount()) {
			var terminator = result.terminatorRow(block);
			if (terminator < 0)
				continue;
			var from = result.blockId(block), provenance = result.position(terminator);
			switch result.opcode(terminator) {
				case IrOpcode.Branch:
					for (index in 0...2) {
						var target = result.auxInt(terminator, index);
						if (phiBlocks.has(target))
							result.setAuxInt(terminator, index, edgeBlock(from, target, provenance));
					}
				case IrOpcode.Switch:
					// The targets, then the default, as `split` redirects them.
					var count = result.auxInt(terminator, 1);
					for (index in 0...count) {
						var target = result.auxInt(terminator, 2 + index);
						if (phiBlocks.has(target))
							result.setAuxInt(terminator, 2 + index, edgeBlock(from, target, provenance));
					}
					var otherwise = result.auxInt(terminator, 0);
					if (phiBlocks.has(otherwise))
						result.setAuxInt(terminator, 0, edgeBlock(from, otherwise, provenance));
				default:
			}
		}
		for (block in 0...result.blockCount()) {
			var to = result.blockId(block), row = result.firstRow(block);
			while (row >= 0) {
				if (result.opcode(row) == IrOpcode.Phi)
					for (input in 0...result.operandCount(row)) {
						var edge = edgeOf(result.auxInt(row, input), to);
						if (edge >= 0)
							result.setAuxInt(row, input, edge);
					}
				row = result.nextRow(row);
			}
		}
		for (index in 0...edgeIds.length) {
			var at = result.blockCount();
			result.addBlock(at, edgeIds[index]);
			result.beginRow();
			result.linkAfter(at, -1,
				result.endRow(IrOpcode.Jump, IrValueId.of(-1), edgeTo[index], edgePositions[index]));
		}
		return result;
	}

	/** The edge block from `from` to `to`, made when there is none yet. */
	function edgeBlock(from:Int, to:Int, provenance:IrPosition):Int {
		var known = edgeOf(from, to);
		if (known >= 0)
			return known;
		var id = nextId++;
		edgeFrom.push(from);
		edgeTo.push(to);
		edgeIds.push(id);
		edgePositions.push(provenance);
		return id;
	}

	function edgeOf(from:Int, to:Int):Int {
		for (index in 0...edgeIds.length)
			if (edgeFrom[index] == from && edgeTo[index] == to)
				return edgeIds[index];
		return -1;
	}

	/** Lets go of the provenances of the body last split. */
	public function release():Void
		edgePositions.truncate(0);
}
