package compiler.ir.passes.enums;

import compiler.ir.model.IrDeclarationEquality;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrTypeIds;
import compiler.ir.model.IrTypeTools;

import compiler.core.InternalError;
import compiler.ir.model.Ir;
import compiler.types.typing.enums.EnumRuntimeType;

/** Select concrete runtime descriptors from current and cached IR, never from an erased template. */
@:nullSafety(Strict)
class IrEnumRuntimeSpecializations {
	/** The specialized enum `type` names (one whose declaration is another), each added to `names` once. */
	static function mentions(type:IrType, names:Array<String>):Void
		switch type {
			case Enum(name), EnumTag(name):
				if (EnumRuntimeType.declaration(name) != name && names.indexOf(name) < 0)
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
	public static function mentionsAt(site:String):compiler.ir.reuse.IrStageMemos.IrSummaryKey<String>
		return new compiler.ir.reuse.IrStageMemos.IrSummaryKey<String>("enum-mentions:" + site,
			compiler.ir.reuse.IrStageMemos.IrSummaryItems.texts());

	/**
	 * The specialized enums `functions` name in their signatures, values and type values: in a session, the summary `mentions` of
	 * what each names (`IrContributionSummary`), read again only of a function that changed; else read now.
	 */
	static function mentionsOf(functions:Array<IrFunction>,
			mentions:compiler.ir.reuse.IrStageMemos.IrSummaryKey<String>,
			stageMemos:Null<compiler.ir.reuse.IrStageMemos>):Array<String> {
		var marks:Array<Int> = [];
		if (stageMemos == null)
			return [for (fn in functions) for (name in readMentions(fn, marks, 1)) name];
		var summary = mentions.of(stageMemos);
		var reads = 0;
		return summary.collect(stageMemos.database, functions, fn -> readMentions(fn, marks, ++reads), name -> name,
			stageMemos.checks,
			"enum specializations");
	}

	/**
	 * What `fn` names (`mentionsOf`), in the order it names them. Each type is read once.
	 * `marks` holds, by type id, the number of the read that last visited the type, and `read` is this read's: a type visited
	 * under the same number is not visited again. A caller that keeps no contribution gives every read one number, and reads only
	 * what the union so far lacks; one that keeps each function's gives each its own, sharing the marks instead of making them.
	 */
	static function readMentions(fn:IrFunction, marks:Array<Int>, read:Int):haxe.ds.ReadOnlyArray<String> {
		var names:Array<String> = [], body = fn.encodedBody();
		inline function visitId(id:Int):Void {
			if (id >= marks.length)
				marks.resize(id + 1 + (id >> 1));
			if (marks[id] != read) {
				marks[id] = read;
				mentions(IrTypeIds.type(id), names);
			}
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
		if (names.length == 0)
			return [];
		return names;
	}

	public static function materialize(enums:Array<IrEnum>, functions:Array<IrFunction>, objects:Array<IrObject>,
			staticFields:Array<IrStaticField>, natives:Array<IrNative>, interfaces:Array<IrInterface>,
			cNatives:Array<IrCNative>, mentions:compiler.ir.reuse.IrStageMemos.IrSummaryKey<String>,
			?stageMemos:compiler.ir.reuse.IrStageMemos):Array<IrEnum> {
		var asked = mentionsOf(functions, mentions, stageMemos);
		var memos = stageMemos,
			cacheKey = mentions.name(),
			cached = memos != null && !memos.checks ? memos.enumRuntimeSpecCaches.get(cacheKey) : null;
		if (cached != null
			&& memos != null
			&& cached.rollbacks == memos.database.rollbacks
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
		function require(name:String):Void
			if (!required.exists(name)) {
				required.set(name, true);
				pending.push(name);
			}
		function visit(type:IrType):Void switch type {
			case Enum(name), EnumTag(name):
				if (EnumRuntimeType.declaration(name) != name)
					require(name);
			case Array(element), Iterator(element), Nullable(element): visit(element);
			case Function(arguments, result): for (argument in arguments) visit(argument);
				visit(result);
			default:
		}
		for (name in asked)
			require(name);
		for (declaration in enums) if (EnumRuntimeType.declaration(declaration.name) == declaration.name)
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
		var result = [for (declaration in enums) if (EnumRuntimeType.declaration(declaration.name) == declaration.name
			|| required.exists(declaration.name)) declaration];
		if (cached != null && sameEnumArray(cached.result, result))
			result = cached.result;
		if (stageMemos != null && !stageMemos.checks)
			stageMemos.enumRuntimeSpecCaches.set(cacheKey, {
				rollbacks: stageMemos.database.rollbacks,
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
	public static function sameFunctionMentions(left:IrFunction, right:IrFunction):Bool {
		var marks:Array<Int> = [];
		var leftMentions = readMentions(left, marks, 1),
			rightMentions = readMentions(right, marks, 2);
		if (leftMentions.length != rightMentions.length)
			return false;
		for (index in 0...leftMentions.length)
			if (leftMentions[index] != rightMentions[index])
				return false;
		return true;
	}

	static function sameEnumArray(left:Array<IrEnum>, right:Array<IrEnum>):Bool {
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
