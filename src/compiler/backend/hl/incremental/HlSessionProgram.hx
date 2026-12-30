package compiler.backend.hl.incremental;

import compiler.ir.Ir.IrProgram;

/**
 * A plain build's trimmed program (`HlPlainBuild.trim`) with its session's caches. The backend that assembles it for another to lower
 * again (the C backend) makes its own assembler, which takes the caches from here (`HlModuleAssembler.assemble`): a body edit of a
 * warm session then lowers the functions it changed to HashLink again, not every function of the program.
 */
class HlSessionProgram extends IrProgram {
	public final queries:HlFunctionQueries;

	/** `program` with the caches `queries`; the two share their declaration tables. */
	public function new(program:IrProgram, queries:HlFunctionQueries) {
		super(program.entryPoint);
		this.queries = queries;
		natives = program.natives;
		cNatives = program.cNatives;
		functions = program.functions;
		objects = program.objects;
		interfaces = program.interfaces;
		enums = program.enums;
		staticFields = program.staticFields;
		keepFacts(program);
	}
}
