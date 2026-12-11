import compiler.Frontend;
import compiler.backend.hl.HlCode.HlDebugSection;
import compiler.backend.hl.HlValidationMarks;
import compiler.backend.hl.HlValidator;
import compiler.backend.hl.HlWriter;
import compiler.backend.hl.lower.HlLower;

/** The validator marks the functions it checked when it keeps marks, and checks a snapshot section against its model. */
class HlValidationMarksMain {
	static function main():Void {
		var code =
			HlLower.lower(Frontend.compile("function add(a:Int, b:Int):Int return a + b; function main():Int return add(40, 2);")),
			marks = new HlValidationMarks();
		var unmarked = HlLower.lower(Frontend.compile("function main():Int return 1;"));
		HlValidator.validate(unmarked);
		for (fn in unmarked.functions)
			expect(!fn.validated, "a validation that keeps no marks marks nothing");
		HlValidator.validate(code, marks);
		for (fn in code.functions)
			expect(fn.validated, "a validated function is marked");
		Sys.println("PASS: validation marks the functions it checked");

		// The snapshot section is compared with its model only when the compile checks its reuse (both come from the same model otherwise).
		var content = haxe.io.Bytes.ofString("class A {}"),
			hash:Int = cast 0x811C9DC5;
		for (index in 0...content.length)
			hash = (hash ^ content.get(index)) * 16777619;
		var tampered = HlLower.lower(Frontend.compile("function main():Int return 1;"));
		tampered.sourceSnapshots = [{sourceHash: hash, content: content}];
		tampered.debugSections.push(HlDebugSection.of(HlWriter.SOURCE_SNAPSHOTS, 1, 0,
			haxe.io.Bytes.ofString("not the model")));
		HlValidator.validate(tampered, null, false);
		var caught = false;
		try
			HlValidator.validate(tampered, null, true)
		catch (error:Dynamic)
			caught = Std.string(error).indexOf("does not match its model") >= 0;
		expect(caught, "a snapshot section that differs from its model must be reported when checking");
		Sys.println("PASS: the snapshot section is checked against its model when checking");
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
