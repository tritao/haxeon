package compiler.ir.passes.enums;

import compiler.core.InternalError;
import compiler.ir.model.Ir;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrProviders;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.verify.IrVerifier;

/** The provider an inline-enum request resolves to, checked against the enum's declared storage and the provider's signature. */
@:nullSafety(Strict)
class IrInlineEnumProviders {
	final program:IrProgram;
	var index:Null<IrFunctionIndex> = null;
	var rows:Null<Map<String, String>> = null;
	var functions:Null<Map<String, IrFunction>> = null;
	var declarations:Null<Map<String, IrEnum>> = null;

	public function new(program:IrProgram)
		this.program = program;

	/**
	 * Captures `index` for by-name provider lookup and, when `concurrent` is true, eagerly populates lookup tables
	 * so `provider` is safe to call concurrently from parallel passes.
	 */
	public function prepare(?concurrent:Bool = true, ?index:IrFunctionIndex):Void {
		if (index != null)
			this.index = index;
		if (!concurrent)
			return;
		if (declarations == null)
			declarations = [for (entry in program.enums) entry.name => entry];
		if (rows == null)
			rows = IrProviders.rows(program.functions);
		var knownIndex = this.index;
		if (knownIndex != null)
			knownIndex.materialize();
		else if (functions == null)
			functions = [for (fn in program.functions) fn.name => fn];
	}

	/**
	 * The name of the function that serves an inline-enum box (`box`) or unbox of `type`, for a request with `count` arguments,
	 * the first of type `argument` (null when there is not one), and output `output`.
	 */
	public function provider(box:Bool, type:IrType, count:Int, argument:Null<IrType>, output:IrType):String {
		var request = IrProviders.typedOperation(box ? InlineEnumBox(type) : InlineEnumUnbox(type));
		if (request == null)
			throw new InternalError("Inline enum operation has no provider request");
		var subject = switch type {
			case Enum(name):
				name;
			default:
				throw new InternalError("Inline enum request requires a nominal enum type");
		};
		var known = declarations;
		if (known == null) {
			known = [for (entry in program.enums) entry.name => entry];
			declarations = known;
		}
		var declaration = known.get(subject);
		if (declaration == null || declaration.inlineStorage == null)
			throw new InternalError("Inline enum request requires declared inline storage");
		var storage:IrType = Obj(declaration.inlineStorage);
		if (count != 1 || argument == null)
			throw new InternalError("Inline enum request requires one argument");
		if (box) {
			if (!IrVerifier.sameType(argument, storage) || !IrVerifier.sameType(output, Dyn))
				throw new InternalError("Invalid inline enum box request signature");
		} else if (!IrVerifier.sameType(argument, Dyn) || !IrVerifier.sameType(output, storage))
			throw new InternalError("Invalid inline enum unbox request signature");
		var table = rows;
		if (table == null) {
			table = IrProviders.rows(program.functions);
			rows = table;
		}
		var name = table.get(IrProviders.row(request.subject, request.operation));
		if (name == null)
			throw new InternalError('Missing inline enum provider for ${request.subject} / ${request.operation}');
		var byName = functions;
		var byIndex = index;
		var provider = if (byName != null) byName.get(name) else if (byIndex != null) byIndex.find(name) else {
			byName = [for (fn in program.functions) fn.name => fn];
			functions = byName;
			byName.get(name);
		};
		if (provider == null
			|| provider.arguments.length != 1
			|| !IrVerifier.sameType(argument, provider.arguments[0].type)
			|| !IrVerifier.sameType(output, provider.result))
			throw new InternalError('Invalid inline enum provider signature for $name');
		return name;
	}
}
