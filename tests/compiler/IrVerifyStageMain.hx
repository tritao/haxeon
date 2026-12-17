import compiler.core.Symbol.SymbolTable;
import compiler.core.InternalError;
import compiler.ir.codec.IrFunctionStateEquality;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPosition;
import compiler.ir.IrTypeIds;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.reuse.IrStageMemos;
import compiler.ir.IrVerifyStage;
import compiler.query.ComputedQueryKind;
import compiler.query.QueryDatabase;

/**
 * Verification that reuses an earlier build's check of a function is as strict as checking it again (`IrVerifyStage`). `f` calls
 * `g(1)`; the same `f` object is checked when `g` takes an integer, must be checked again, and rejected, when `g` takes a Bool, is
 * checked once more when `g` takes an integer again, is held when only an unrelated function appears, and when `g` is replaced by an
 * equal function, which is checked itself. A function whose code holds an enum tag is checked against that enum's entry: a build
 * that holds it reads none of its code, and one where the enum takes a payload checks it again and rejects it.
 */
class IrVerifyStageMain {
	static final database = new QueryDatabase();

	static final memos = new IrStageMemos(database,
		database.register(new ComputedQueryKind<IrFunction>("ir-generation", IrFunctionStateEquality.same)),
		database.registerTable(new compiler.ir.codec.IrFunctionTable()),
		compiler.ir.pipeline.IrPipeline.memoDeclarations());

	static function callee(argument:IrType, name:String = "g"):IrFunction {
		var builder = new IrBuilder();
		builder.argument("x", argument);
		builder.returnValue(builder.constVoid());
		return builder.finish(name, Void, Ordinary);
	}

	static function caller():IrFunction {
		var builder = new IrBuilder();
		builder.call("g", [builder.constInt(1)], Void);
		builder.returnValue(builder.constInt(0));
		return builder.finish("f", I32, Ordinary);
	}

	/** A function whose argument and code hold a tag of the payload-free enum `Mode`. */
	static function tagged():IrFunction {
		var builder = new IrBuilder();
		builder.argument("mode", EnumTag(SymbolTable.intern("Mode")));
		builder.rowsIn(builder.currentBlock()).plain(IrOpcode.TypeValue, builder.freshValue("v", TypeRef),
			IrTypeIds.id(EnumTag(SymbolTable.intern("Mode"))), IrPosition.generated("test"));
		builder.returnValue(builder.constInt(0));
		return builder.finish("t", I32, Ordinary);
	}

	static function mode(payload:Array<IrType>):IrEnum
		return {name: "Mode", cases: [{name: "On", params: payload}, {name: "Off", params: []}]};

	/** One build's verification of `functions`, in the session; the names of the functions it checked, not held. */
	static function verify(functions:Array<IrFunction>, ?enums:Array<IrEnum>):Array<String> {
		var program = new IrProgram("f");
		program.functions = functions.copy();
		program.enums = enums ?? [];
		database.newRevision(false);
		IrFunctionStages.run("verifier", new IrVerifyStage(program, memos.verifyAnswers, false), program.functions,
			memos);
		var kind = memos.stage("verifier").functions;
		return [
			for (fn in functions)
				if (kind.computedIn(kind.slotOf(fn.symbol.functionKey())) == database.revision) fn.name
		];
	}

	static function expect(condition:Bool, message:String):Void
		if (!condition)
			throw message;

	static function main():Void {
		var f = caller(), g = callee(I32);
		expect(verify([f, g]).join(",") == "f,g", "the first verification checks every function");
		expect(verify([f, g]).length == 0, "an unchanged program is not checked again");
		var rejected = false;
		try
			verify([f, callee(Bool)])
		catch (error:InternalError)
			rejected = error.message.indexOf("f") >= 0;
		expect(rejected, "a function checked against another signature of its callee was not checked again");
		// A signature that changed and changed back is another value of its fact: what read it is checked once more.
		expect(verify([f, g]).join(",") == "f",
			"a function that read a signature which changed and changed back was not checked again");
		expect(verify([f, g, callee(I32, "h")]).join(",") == "h",
			"an unrelated function made the others be checked again");
		g = callee(I32);
		expect(verify([f, g]).join(",") == "g",
			"a callee replaced by an equal one made its caller be checked again");
		var t = tagged(), h = callee(I32, "h");
		expect(verify([f, g, t], [mode([])]).join(",") == "t", "a new function holding an enum tag was not checked");
		t.census = 0;
		expect(verify([f, g, t, h], [mode([])]).join(",") == "h",
			"an unrelated function made a tag's reader be checked again");
		expect(t.census & IrFunction.CENSUS_READ == 0, "a build read the code of a function whose check it held");
		rejected = false;
		try
			verify([f, g, t, h], [mode([I32])])
		catch (error:InternalError)
			rejected = error.message.indexOf("payload-free") >= 0;
		expect(rejected, "a function holding a tag of an enum that took a payload was not checked again");
		Sys.println("PASS: function verification is reused only while the function and everything it read are unchanged");
	}
}
