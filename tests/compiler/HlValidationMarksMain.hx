import compiler.Frontend;
import compiler.backend.hl.HlCode.HlDebugSection;
import compiler.backend.hl.HlValidationMarks;
import compiler.backend.hl.HlValidator;
import compiler.backend.hl.HlWriter;
import compiler.backend.hl.lower.HlLower;
import runtime.ValueText;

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
		println("PASS: validation marks the functions it checked");

		// The snapshot section is compared with its model only when the compile checks its reuse (both come from the same model otherwise).
		var content = std.bytes.Bytes.ofString("class A {}"),
			hash:Int = cast 0x811C9DC5;
		for (index in 0...content.length)
			hash = (hash ^ content.get(index)) * 16777619;
		var tampered = HlLower.lower(Frontend.compile("function main():Int return 1;"));
		tampered.sourceSnapshots = [{sourceHash: hash, paths: ["A.hx"], content: content}];
		tampered.debugSections.push(HlDebugSection.of(HlWriter.SOURCE_SNAPSHOTS, 1, 0,
			std.bytes.Bytes.ofString("not the model")));
		HlValidator.validate(tampered, null, false);
		var caught = false;
		try
			HlValidator.validate(tampered, null, true)
		catch (error:Dynamic)
			caught = ValueText.of(error).contains("does not match its model");
		expect(caught, "a snapshot section that differs from its model must be reported when checking");
		println("PASS: the snapshot section is checked against its model when checking");

		// Marks keep a checked snapshot by its hash and content object: the same object is not hashed again, another one is, and a
		// compile that checks its reuse hashes it again. The content is changed in place, so only a hash would notice.
		var text = std.bytes.Bytes.ofString("class B {}"),
			kept = HlLower.lower(Frontend.compile("function main():Int return 1;")),
			keptMarks = new HlValidationMarks();
		kept.sourceSnapshots = [{sourceHash: hashOf(text), paths: ["B.hx"], content: text}];
		kept.debugSections.push(HlDebugSection.lazy(HlWriter.SOURCE_SNAPSHOTS, 1, 0,
			() -> HlWriter.encodeSourceSnapshots(kept.sourceSnapshots)));
		HlValidator.validate(kept, keptMarks);
		text.set(0, "k".code);
		HlValidator.validate(kept, keptMarks);
		expect(invalidSnapshot(() -> HlValidator.validate(kept, keptMarks, true)),
			"a compile that checks its reuse must hash a marked snapshot again");
		var other = std.bytes.Bytes.ofString("klass B {}");
		kept.sourceSnapshots = [{
			sourceHash: hashOf(std.bytes.Bytes.ofString("class B {}")),
			paths: ["B.hx"],
			content: other
		}];
		expect(invalidSnapshot(() -> HlValidator.validate(kept, keptMarks)),
			"another content object under a marked hash must be hashed");
		println("PASS: a marked snapshot is hashed again only for another content object or when checking");
	}

	static function hashOf(bytes:std.bytes.Bytes):Int {
		var hash:Int = cast 0x811C9DC5;
		for (index in 0...bytes.length)
			hash = (hash ^ bytes.get(index)) * 16777619;
		return hash;
	}

	static function invalidSnapshot(validate:Void->Void):Bool {
		try
			validate()
		catch (error:Dynamic)
			return ValueText.of(error).contains("Invalid source snapshot");
		return false;
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
