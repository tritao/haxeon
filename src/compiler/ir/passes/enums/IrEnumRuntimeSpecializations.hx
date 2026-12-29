package compiler.ir.passes.enums;

import compiler.ir.IrDeclarationEquality;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch.IrValueMarks;
import compiler.ir.IrTypeIds;
import compiler.ir.IrTypeTools;

import compiler.core.InternalError;
import compiler.ir.Ir;

/** Select concrete runtime descriptors from current and cached IR, never from an erased template. */
class IrEnumRuntimeSpecializations {
	/** The enum `type` names, each added to `names` once; `materialize` filters to specializations (`declaration != null`). */
	static function mentions(type:IrType, names:Array<String>):Void
		switch type {
			case Enum(nameSym), EnumTag(nameSym): var name = nameSym.name();
				if (names.indexOf(name) < 0)
					names.push(name);
			case Array(element), Iterator(element), Nullable(element):
				mentions(element, names);
			case Function(arguments, result):
				for (argument in arguments)
					mentions(argument, names);
				mentions(result, names);
			default:
		}

	/** The summary of the enums each function names, read at the stage `site` (`materialize`). */
	public static function mentionsAt(site:String):compiler.ir.reuse.IrContributionSummary.IrSummaryKey<String>
		return new compiler.ir.reuse.IrContributionSummary.IrSummaryKey<String>("enum-mentions:" + site,
			compiler.ir.reuse.IrSummaryItems.texts());

	/**
	 * The specialized enums `functions` name in their signatures, values and type values: in a session, the summary `mentions` of
	 * what each names (`IrContributionSummary`), read again only of a function that changed; else read now.
	 */
	static function mentionsOf(functions:Array<IrFunction>,
			mentions:compiler.ir.reuse.IrContributionSummary.IrSummaryKey<String>,
			stageMemos:Null<compiler.ir.reuse.IrStageMemos>,
			?run:compiler.ir.pipeline.IrFunctionPass.IrStageRun):Array<String> {
		// Each thread that reads marks the types it has seen in marks of its own.
		function reader():(IrFunction) -> std.collections.ReadonlyArray<String> {
			var marks = new IrValueMarks();
			return fn -> {
				marks.clear();
				return readMentions(fn, marks);
			};
		}
		if (stageMemos == null)
			return compiler.ir.pipeline.IrColdReads.all(functions, reader, (fn, read) -> read(fn));
		return mentions.of(stageMemos)
			.collect(stageMemos.database, functions, reader(), name -> name, stageMemos.checks, "enum specializations",
			run, stageMemos, reader);
	}

	/** Reads each type `marks` does not hold once, in encounter order; `marks` is cleared between functions. */
	static function readMentions(fn:IrFunction, marks:IrValueMarks):std.collections.ReadonlyArray<String> {
		var names:Array<String> = [], body = fn.encodedBody();
		inline function visitId(id:Int):Void {
			if (marks.add(id))
				mentions(IrTypeIds.type(id), names);
		}
		for (index in 0...body.argumentCount())
			visitId(body.valueTypeId(body.argument(index)));
		visitId(body.result);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var output = body.output(row);
				if (output.exists())
					visitId(body.valueTypeId(output));
				if (body.opcode(row) == IrOpcode.TypeValue)
					visitId(body.aux(row));
				row = body.nextRow(row);
			}
		}
		return names;
	}

	public static function materialize(enums:Array<IrEnum>, functions:Array<IrFunction>, objects:Array<IrObject>,
			staticFields:Array<IrStaticField>, natives:Array<IrNative>, interfaces:Array<IrInterface>,
			cNatives:Array<IrCNative>, mentions:compiler.ir.reuse.IrContributionSummary.IrSummaryKey<String>,
			?stageMemos:compiler.ir.reuse.IrStageMemos,
			?run:compiler.ir.pipeline.IrFunctionPass.IrStageRun):Array<IrEnum> {
		var asked = mentionsOf(functions, mentions, stageMemos, run);
		var memos = stageMemos,
			site = memos == null ? 0 : memos.warmSite(mentions.name()),
			cached = memos != null ? memos.enumRuntimeSpecCaches.active(memos.checks, site) : null;
		if (cached != null
			&& memos != null
			&& sameEnumArray(cached.enumsIn, enums)
			&& sameStrings(cached.mentions, asked)
			&& IrDeclarationEquality.sameObjects(cached.objectsIn, objects)
			&& IrDeclarationEquality.sameStaticFields(cached.staticsIn, staticFields)
			&& IrDeclarationEquality.sameNatives(cached.nativesIn, natives)
			&& IrDeclarationEquality.sameInterfaces(cached.interfacesIn, interfaces)
			&& IrDeclarationEquality.sameCNatives(cached.cNativesIn, cNatives))
			return cached.result;
		var declarations:Map<String, IrEnum> = [for (item in enums) item.name => item],
			required:Map<String, Bool> = [],
			pending:Array<String> = [];
		function require(name:String):Void {
			var decl = declarations.get(name);
			if (decl != null && decl.declaration == null)
				return;
			if (!required.exists(name)) {
				required.set(name, true);
				pending.push(name);
			}
		}
		function visit(type:IrType):Void switch type {
			case Enum(nameSym), EnumTag(nameSym): var name = nameSym.name();
				require(name);
			case Array(element), Iterator(element), Nullable(element): visit(element);
			case Function(arguments, result): for (argument in arguments) visit(argument);
				visit(result);
			default:
		}
		for (name in asked)
			require(name);
		for (declaration in enums) if (declaration.declaration == null)
			for (constructor in declaration.cases) for (parameter in constructor.params) visit(parameter);
		for (object in objects) for (field in object.fields) visit(IrTypeTools.valueType(field.type));
		for (contract in interfaces) for (method in contract.methods) {
			for (argument in method.arguments) visit(argument);
			visit(method.result);
		}
		for (field in staticFields) visit(IrTypeTools.valueType(field.type));
		for (native in natives) {
			for (argument in native.arguments) visit(argument);
			visit(native.result);
		}
		for (native in cNatives) {
			for (argument in native.arguments) visit(argument);
			visit(native.result);
		}
		var index = 0;
		while (index < pending.length) {
			var name = pending[index++], declaration = declarations.get(name);
			if (declaration == null) throw new InternalError('Missing concrete enum declaration "$name"');
			for (constructor in declaration.cases) for (parameter in constructor.params) visit(parameter);
		}
		var result = [for (declaration in enums) if (declaration.declaration == null
			|| required.exists(declaration.name)) declaration];
		if (cached != null && sameEnumArray(cached.result, result))
			result = cached.result;
		if (stageMemos != null && !stageMemos.checks)
			stageMemos.enumRuntimeSpecCaches.setAt(site, {
				enumsIn: enums.copy(),
				mentions: asked,
				objectsIn: objects.copy(),
				staticsIn: staticFields.copy(),
				nativesIn: natives.copy(),
				interfacesIn: interfaces.copy(),
				cNativesIn: cNatives.copy(),
				result: result
			});
		return result;
	}

	/** Returns whether `left` and `right` mention the exact same specialized enum names. */
	public static function sameFunctionMentions(left:IrFunction, right:IrFunction, marks:IrValueMarks):Bool {
		marks.clear();
		var leftMentions = readMentions(left, marks);
		marks.clear();
		var rightMentions = readMentions(right, marks);
		if (leftMentions.length != rightMentions.length)
			return false;
		for (index in 0...leftMentions.length)
			if (leftMentions[index] != rightMentions[index])
				return false;
		return true;
	}

	public static function sameEnumArray(left:Array<IrEnum>, right:Array<IrEnum>):Bool {
		if (left == right)
			return true;
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	static function sameStrings(left:Array<String>, right:Array<String>):Bool {
		if (left == right)
			return true;
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}
}
