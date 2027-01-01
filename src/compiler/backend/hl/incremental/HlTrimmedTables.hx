package compiler.backend.hl.incremental;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolId;
import compiler.ir.Ir.IrCNative;
import compiler.ir.Ir.IrEnum;
import compiler.ir.Ir.IrInterface;
import compiler.ir.Ir.IrNative;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrStaticField;
import compiler.ir.IrDeclarationEquality;

/**
 * The declaration tables the last plain build of a session trimmed (`HlPlainBuild.trim`), with everything the trim read to make
 * them: the tables before it, the functions present and what they name. An edit of a body rarely changes any of it, and comparing
 * them (most entries are the same objects as last time) costs far less than following the classes again. The trim is a function of
 * what is compared here alone, so these tables never need dropping when a build fails or is undone.
 */
class HlTrimmedTables {
	/** What the trim read, in lists of its own: a later stage or build may add to the program's. */
	final uses:Array<String>;

	/** The revision of the set `uses` is of (`IrContributionSummary.refresh`), or 0 when it cannot tell it. */
	public var usesRevision:Int;

	final present:Array<SymbolId>;
	final natives:Array<IrNative>;
	final cNatives:Array<IrCNative>;
	final staticFields:Array<IrStaticField>;
	final objects:Array<IrObject>;
	final interfaces:Array<IrInterface>;
	final enums:Array<IrEnum>;

	// What it made.
	var trimmedNatives:Array<IrNative> = [];
	var trimmedStaticFields:Array<IrStaticField> = [];
	var trimmedObjects:Array<IrObject> = [];

	/** Notes what a trim of `program` to `uses` reads, before it runs; `made` then keeps what it gave. */
	public function new(program:IrProgram, uses:Array<String>, usesRevision:Int = 0) {
		this.uses = uses;
		this.usesRevision = usesRevision;
		present = [for (fn in program.functions) fn.symbol.symbolId()];
		natives = program.natives.copy();
		cNatives = program.cNatives.copy();
		staticFields = program.staticFields.copy();
		objects = program.objects.copy();
		interfaces = program.interfaces.copy();
		enums = program.enums.copy();
	}

	/** Keeps the tables `program` has now that it is trimmed. */
	public function made(program:IrProgram):Void {
		trimmedNatives = program.natives.copy();
		trimmedStaticFields = program.staticFields;
		trimmedObjects = program.objects;
	}

	/** Whether trimming `program` to `uses` reads what this trim did. */
	public function holdsFor(program:IrProgram, uses:Array<String>):Bool {
		if (uses.length != this.uses.length)
			return false;
		for (index in 0...uses.length)
			if (uses[index] != this.uses[index])
				return false;
		return readsSame(program);
	}

	/** Whether `program` has the functions and declarations this trim read besides its uses. */
	public function readsSame(program:IrProgram):Bool {
		var functions = program.functions;
		if (functions.length != present.length)
			return false;
		for (index in 0...functions.length)
			if (functions[index].symbol.symbolId() != present[index])
				return false;
		return IrDeclarationEquality.sameObjects(objects, program.objects)
			&& IrDeclarationEquality.sameStaticFields(staticFields, program.staticFields)
			&& IrDeclarationEquality.sameNatives(natives, program.natives)
			&& IrDeclarationEquality.sameCNatives(cNatives, program.cNatives)
			&& IrDeclarationEquality.sameEnums(enums, program.enums)
			&& IrDeclarationEquality.sameInterfaces(interfaces, program.interfaces);
	}

	/** Gives `program` the trimmed tables. */
	public function applyTo(program:IrProgram):Void {
		program.natives = trimmedNatives.copy();
		program.staticFields = trimmedStaticFields;
		program.objects = trimmedObjects;
	}

	/** Under `--check-reuse`: fails unless `program`, trimmed anew, has the tables `applyTo` would have given it. */
	public function verify(program:IrProgram):Void {
		if (!IrDeclarationEquality.sameNatives(trimmedNatives, program.natives)
			|| !IrDeclarationEquality.sameStaticFields(trimmedStaticFields, program.staticFields)
			|| !IrDeclarationEquality.sameObjects(trimmedObjects, program.objects))
			throw new InternalError("--check-reuse: the trimmed declaration tables kept for reuse differ from the program's");
	}
}
