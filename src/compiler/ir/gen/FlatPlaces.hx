package compiler.ir.gen;

import compiler.core.InternalError;
import compiler.ir.Ir.IrObjectFieldNativeLayout;
import runtime.NumberText;

/**
 * Where the scalars of a flat struct with no native layout lie, a generic struct or one that holds one. The typer works them out
 * (`FlatLayouts`) and writes them in a `RawPtr.ref` place (`RawMemoryCalls.scalarPlaces`), as the struct's object says nothing of
 * memory.
 */
class FlatPlaces {
	final scalars:Map<String, IrObjectFieldNativeLayout>;

	function new(scalars:Map<String, IrObjectFieldNativeLayout>)
		this.scalars = scalars;

	public static function parse(text:String):FlatPlaces {
		var scalars:Map<String, IrObjectFieldNativeLayout> = [];
		if (text != "")
			for (entry in text.split(";")) {
				var parts = entry.split(":"),
					offset = NumberText.parseIntPrefix(parts[1]),
					size = NumberText.parseIntPrefix(parts[2]);
				if (parts.length != 4 || offset == null || size == null)
					throw new InternalError('Invalid flat scalar place "$entry"');
				scalars.set(parts[0], {
					offset: offset,
					size: size,
					alignment: size,
					signed: parts[3] == "1",
					inlineRecord: false
				});
			}
		return new FlatPlaces(scalars);
	}

	/** The scalar at `path`, its offset from the whole value, or a nested value, whose own scalars hold their offsets. */
	public function layout(path:Array<String>):IrObjectFieldNativeLayout
		return scalars.get(path.join(".")) ?? {
			offset: 0,
			size: 0,
			alignment: 1,
			signed: false,
			inlineRecord: true
		};
}
