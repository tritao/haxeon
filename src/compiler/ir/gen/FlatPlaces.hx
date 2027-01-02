package compiler.ir.gen;

import compiler.core.InternalError;
import compiler.ir.Ir.IrObjectFieldNativeLayout;
import runtime.NumberText;

/** Layout of one optional flat field (`Null<S>`) inside a flat struct with no native layout. */
typedef FlatOptionalPlace = {
	final offset:Int;
	final size:Int;
	final valueOffset:Int;

	/** Non-null when `S` is a scalar; null when `S` is a nested flat struct whose leaves live under `path`. */
	final scalar:Null<IrObjectFieldNativeLayout>;
}

/**
 * Where the scalars and optional fields of a flat struct with no native layout lie, a generic struct or one that holds one
 * or an optional flat field. The typer works them out (`FlatLayouts`) and writes them in a `RawPtr.ref` place
 * (`RawMemoryCalls.scalarPlaces`), as the struct's object says nothing of memory.
 */
class FlatPlaces {
	final scalars:Map<String, IrObjectFieldNativeLayout>;
	final optionals:Map<String, FlatOptionalPlace>;

	function new(scalars:Map<String, IrObjectFieldNativeLayout>, optionals:Map<String, FlatOptionalPlace>) {
		this.scalars = scalars;
		this.optionals = optionals;
	}

	public static function parse(text:String):FlatPlaces {
		var scalars:Map<String, IrObjectFieldNativeLayout> = [],
			optionals:Map<String, FlatOptionalPlace> = [];
		if (text != "")
			for (entry in text.split(";")) {
				var parts = entry.split(":");
				if (parts.length == 5 && parts[4] == "O") {
					var offset = NumberText.parseIntPrefix(parts[1]),
						size = NumberText.parseIntPrefix(parts[2]),
						valueOffset = NumberText.parseIntPrefix(parts[3]);
					if (offset == null || size == null || valueOffset == null)
						throw new InternalError('Invalid flat optional place "$entry"');
					optionals.set(parts[0], {
						offset: offset,
						size: size,
						valueOffset: valueOffset,
						scalar: null
					});
				} else if (parts.length == 7 && parts[6] == "OS") {
					var offset = NumberText.parseIntPrefix(parts[1]),
						size = NumberText.parseIntPrefix(parts[2]),
						valueOffset = NumberText.parseIntPrefix(parts[3]),
						innerSize = NumberText.parseIntPrefix(parts[4]);
					if (offset == null || size == null || valueOffset == null || innerSize == null)
						throw new InternalError('Invalid flat optional scalar place "$entry"');
					optionals.set(parts[0], {
						offset: offset,
						size: size,
						valueOffset: valueOffset,
						scalar: {
							offset: offset + valueOffset,
							size: innerSize,
							alignment: innerSize,
							signed: parts[5] == "1",
							inlineRecord: false
						}
					});
				} else {
					var offset = NumberText.parseIntPrefix(parts[1]),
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
			}
		return new FlatPlaces(scalars, optionals);
	}

	/** The optional layout at `path`, or null when `path` is not an optional flat field. */
	public function optional(path:Array<String>):Null<FlatOptionalPlace>
		return optionals.get(path.join("."));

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
