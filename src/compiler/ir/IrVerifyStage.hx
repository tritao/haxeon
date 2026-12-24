package compiler.ir;

import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.ir.IrDeclarationEquality;
import compiler.ir.IrFunction;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrVerifier.IrVerifyProgram;
import compiler.ir.codec.CanonicalIrCodec;
import compiler.ir.codec.DigestOutput;
import compiler.ir.codec.IrTypeCodec;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.reuse.IrFactReader;

/**
 * Verification of the final IR as a per-function stage on the session's database (`IrFunctionStages.run`): the check of a function
 * is a memo whose reads are the facts it read of the program (`IrVerifyProgram`'s tables), so a build verifies again only the
 * functions it made and those that read a table entry whose answer changed. The program-level checks (`prepare`) are kept while
 * the declarations are the same, and take only the functions that joined, left or changed their signatures
 * (`IrVerifyAnswers.reusedPrepare`). A function's check rewrites nothing: the stage gives each function back.
 *
 * A fact's value is a number that changes when its answer does, compared part by part with the answer it was last worked out from
 * (`IrVerifyAnswers`), never by its text.
 */
class IrVerifyStage extends IrFunctionPass {
	final program:IrProgram;
	final checkBodies:Bool;

	/** The session's answers, or null in a compile that keeps none: its facts are never compared. */
	final answers:Null<IrVerifyAnswers>;

	final checkReuse:Bool;

	var checked:Null<IrVerifyProgram> = null;
	var reading = false;

	/** In a session's run, the positions that changed since the run the kept program holds the functions of (`prepareRun`). */
	var changedSince:Null<haxe.ds.ReadOnlyArray<Int>> = null;

	public function new(program:IrProgram, answers:Null<IrVerifyAnswers>, checkBodies:Bool, checkReuse:Bool = false) {
		this.program = program;
		this.answers = answers;
		this.checkBodies = checkBodies;
		this.checkReuse = checkReuse;
	}

	override public function parallel():Bool
		return answers == null;

	override public function parallelMemoized():Bool
		return true;

	override public function parallelSummarize():Bool
		return true;

	override public function readsFactValues():Bool
		return false;

	override public function prepareParallel():Void
		prepared().prepareParallel();

	override public function usesParallelIndex():Bool
		return false;

	override public function makesRequests():Bool
		return false;

	/** What the program-level checks read of `fn` (`IrVerifier.functionFlags`): a function with none is not read by them. */
	override public function summarize(fn:IrFunction):Int
		return IrVerifier.functionFlags(fn);

	/**
	 * `prepare`, told what changed since the stage's last run: the kept program holds that run's functions when it was prepared
	 * for it, so it takes the functions that changed alone (`IrVerifyFunctions.planChanged`).
	 */
	override public function prepareRun(functions:Array<IrFunction>, summaries:Array<Int>,
			names:compiler.ir.pipeline.IrFunctionIndex, run:compiler.ir.pipeline.IrFunctionPass.IrStageRun):Void {
		var keptAnswers = answers;
		changedSince = keptAnswers != null && run.since != 0
			&& keptAnswers.preparedRun == run.since ? run.changed : null;
		prepare(functions, summaries, names);
		changedSince = null;
		if (keptAnswers != null)
			keptAnswers.preparedRun = run.number;
	}

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>,
			names:compiler.ir.pipeline.IrFunctionIndex):Void {
		var keptAnswers = answers;
		if (keptAnswers == null) {
			checked = IrVerifier.prepare(program, checkBodies, summaries, names, true);
			return;
		}
		var kept = keptAnswers.reusedPrepare(program, functions, names, checkBodies, changedSince);
		if (kept != null && !checkReuse) {
			checked = kept;
			reading = false;
			return;
		}
		var result = IrVerifier.prepare(program, checkBodies, summaries, names);
		// Checking reuse, the program kept across the edit must be the one prepared afresh, which is the one used.
		if (kept != null) {
			var difference = kept.differenceFrom(result);
			if (difference != null)
				throw new InternalError('--check-reuse: the verifier\'s prepared program, kept across the edit, '
					+ 'differs from a fresh one in $difference');
			keptAnswers.comparedPrepare();
		}
		checked = result;
		keptAnswers.keepPrepare(program, checkBodies, result);
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		var program = prepared();
		// A compile that keeps no session reads the tables without recording: nothing checks its facts again.
		if (answers != null && reader.isRecording()) {
			compiler.ir.IrVerifier.IrVerifyTable.threadReader.value = reader;
			try {
				var enumChecks = program.inlineEnums;
				if (enumChecks != null) {
					reader.read(IrVerifyProgram.INLINE_ENUMS, "");
					enumChecks.check(fn);
				}
				program.verify(fn);
			} catch (error) {
				releaseThreadReader();
				throw error;
			}
			releaseThreadReader();
			return fn;
		}
		if (answers != null && !reading) {
			program.readThrough(reader);
			reading = true;
		}
		var enumChecks = program.inlineEnums;
		if (enumChecks != null) {
			if (reading)
				reader.read(IrVerifyProgram.INLINE_ENUMS, "");
			enumChecks.check(fn);
		}
		program.verify(fn);
		return fn;
	}

	override public function keepsPlaces():Bool
		return true;

	override public function finish(functions:Array<IrFunction>):Array<IrFunction>
		return functions;

	override public function fact(kind:Int, key:String):Int
		return 0;

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageMemos.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool {
		var sameT = stage.sameTables(program);
		var sameF = stage.sameFlag(checkBodies);
		var sameC = stage.sameExtra(program.classIds);
		return !summariesChanged && !signaturesChanged && sameT && sameF && sameC;
	}

	override public function factOf(id:Int, kind:Int, key:String, known:Bool, last:Int):Int {
		var kept = answers;
		if (kept == null)
			return 0;
		var program = prepared();
		if (kind == IrVerifyProgram.SIGNATURES) {
			var fn = program.functionAt(kept.functionKey(id, key));
			if (fn != null)
				return kept.settleFunction(id, fn, known, last);
		}
		return kept.settle(id, kind, program, key, known, last);
	}

	/** Empties this thread's reader slot after a check: the slot is empty between checks. */
	static function releaseThreadReader():Void
		compiler.ir.IrVerifier.IrVerifyTable.threadReader.value = null;

	function prepared():IrVerifyProgram {
		var known = checked;
		if (known == null)
			throw new InternalError("the verifier checks a function before the program");
		return known;
	}
}

/**
 * The answers verification's facts were last worked out from, by fact (`IrStageFacts`), kept by the session (`IrStageMemos.verifier`):
 * a fact keeps its value while its answer is the same part by part, and takes another when it is not. Each table's answers are a
 * column of their own type; a fact's kind never changes, so its place in its column is kept by id. A query store holds the facts as
 * the prints of their answers (`IrFactPrints`): a fact loaded from one, of which this process has no answer, compares the print of the
 * answer it gets with the one stored.
 */
class IrVerifyAnswers implements compiler.ir.reuse.IrStageFacts.IrFactPrints {
	/** The verifier's space of the session's facts (`IrStageFacts.run`), the stage's name. */
	public static inline final SPACE = "verifier";

	final signatures = new IrVerifyAnswerColumn<IrVerifier.IrSignature>(IrVerifier.sameSignature, printSignature);
	final objects = new IrVerifyAnswerColumn<IrObject>(IrDeclarationEquality.sameObject,
		(answer, output) -> CanonicalIrCodec.writeObjectEntry(output, answer));
	final shapes = new IrVerifyAnswerColumn<IrObject>(compiler.ir.Ir.IrObjectTools.sameBesideFields,
		(answer, output) -> CanonicalIrCodec.writeObjectBesideFields(output, answer));
	final fields = new IrVerifyAnswerColumn<compiler.ir.Ir.IrObjectField>(IrDeclarationEquality.sameField,
		(answer, output) -> CanonicalIrCodec.writeObjectField(output, answer));
	final interfaces = new IrVerifyAnswerColumn<IrInterface>(IrDeclarationEquality.sameInterface,
		(answer, output) -> CanonicalIrCodec.writeInterfaceEntry(output, answer));
	final enums = new IrVerifyAnswerColumn<IrEnum>(IrDeclarationEquality.sameEnum,
		(answer, output) -> CanonicalIrCodec.writeEnumEntry(output, answer));
	final globals = new IrVerifyAnswerColumn<IrType>(IrTypeIdentity.same,
		(answer, output) -> IrTypeCodec.writeType(output, answer, 0));
	final flags = new IrVerifyAnswerColumn<Bool>((last, now) -> last == now,
		(answer, output) -> output.writeByte(answer ? 1 : 0));
	final texts = new IrVerifyAnswerColumn<String>((last, now) -> last == now, (answer, output) -> output.text(answer));
	final numbers = new IrVerifyAnswerColumn<Int>((last, now) -> last == now,
		(answer, output) -> output.writeInt32(answer));

	/** By fact, its place in its kind's column plus one, once it has one. */
	final places:Array<Int> = [];

	/** By fact, whether its column holds its answer, which may be null. */
	final answered:Array<Bool> = [];

	/**
	 * By fact, the function a signature fact answered when it was one, in place of its answer: a function handed on unchanged is the
	 * same object, so its fact keeps without reading its signature.
	 */
	final functions:Array<Null<IrFunction>> = [];

	/** By fact, the number of the name a signature fact reads (`IrSymbol.functionKey`) plus one, once the name has one. */
	final keys:Array<Int> = [];

	final facts:compiler.ir.reuse.IrStageFacts;

	/**
	 * The last build's prepared program and the declarations it was prepared from, kept across edits that leave them the same:
	 * taken by the next build (`reusedPrepare`), so a program that failed to update is never kept.
	 */
	var prepareCache:Null<{
		final entryPoint:String;
		final checkBodies:Bool;
		final classIds:IrClassIdState;
		final objectsIn:Array<IrObject>;
		final interfacesIn:Array<IrInterface>;
		final enumsIn:Array<IrEnum>;
		final staticsIn:Array<IrStaticField>;
		final nativesIn:Array<IrNative>;
		final cNativesIn:Array<IrCNative>;
		final verified:IrVerifyProgram;
	}> = null;

	/**
	 * The run (`IrStageRun.number`) the kept program was last prepared or updated for, whose functions it holds: a run told what
	 * changed since that one updates it from those alone.
	 */
	public var preparedRun = 0;

	/** The builds that prepared the program in full while keeping answers (`keepPrepare`). */
	public var fullPrepares(default, null) = 0;

	/** Of `keptPrepares`, the builds that updated it from the functions that changed alone (`IrStageRun.changed`). */
	public var changedPrepares(default, null) = 0;

	/** The builds that took the prepared program kept from the build before. */
	public var keptPrepares(default, null) = 0;

	/** The functions that joined and that left the program kept by the last build that took it (`IrVerifyProgram.update`). */
	public var joinedLast(default, null) = 0;

	public var leftLast(default, null) = 0;

	/** The kept programs compared with a fresh one, checking reuse. */
	public var comparedPrepares(default, null) = 0;

	public function new(facts:compiler.ir.reuse.IrStageFacts) {
		this.facts = facts;
		facts.printWith(SPACE, this);
	}

	/**
	 * The last build's prepared program, holding `functions` (`IrVerifyProgram.update`), when the declarations it was prepared from
	 * are the same part by part: the functions that joined, left or changed their signatures are all it prepares. Null when there
	 * is none or it cannot be updated, when it is let go: a program prepared in full is kept in its place (`keepPrepare`).
	 */
	public function reusedPrepare(program:IrProgram, functions:Array<IrFunction>,
			names:compiler.ir.pipeline.IrFunctionIndex, checkBodies:Bool,
			?changed:haxe.ds.ReadOnlyArray<Int>):Null<IrVerifyProgram> {
		var cache = prepareCache;
		prepareCache = null;
		if (cache == null
			|| cache.entryPoint != program.entryPoint
			|| cache.checkBodies != checkBodies
			|| cache.classIds != program.classIds
			|| !IrDeclarationEquality.sameObjects(cache.objectsIn, program.objects)
			|| !IrDeclarationEquality.sameInterfaces(cache.interfacesIn, program.interfaces)
			|| !IrDeclarationEquality.sameEnums(cache.enumsIn, program.enums)
			|| !IrDeclarationEquality.sameStaticFields(cache.staticsIn, program.staticFields)
			|| !IrDeclarationEquality.sameNatives(cache.nativesIn, program.natives)
			|| !IrDeclarationEquality.sameCNatives(cache.cNativesIn, program.cNatives))
			return null;
		var edit = cache.verified.update(program, functions, names, changed);
		if (edit == null)
			return null;
		prepareCache = cache;
		keptPrepares++;
		if (cache.verified.updatedByChanges)
			changedPrepares++;
		joinedLast = edit.joined.length;
		leftLast = edit.left.length;
		return cache.verified;
	}

	/** The last build's program as its verification prepared it, whose tables no reader records now; null when none is kept. */
	public function preparedProgram():Null<IrVerifyProgram> {
		var kept = prepareCache?.verified;
		if (kept != null)
			kept.readThrough(null);
		return kept;
	}

	/** Keeps `verified`, this build's program prepared in full, for the next build. */
	public function keepPrepare(program:IrProgram, checkBodies:Bool, verified:IrVerifyProgram):Void {
		fullPrepares++;
		prepareCache = {
			entryPoint: program.entryPoint,
			checkBodies: checkBodies,
			classIds: program.classIds,
			objectsIn: program.objects.copy(),
			interfacesIn: program.interfaces.copy(),
			enumsIn: program.enums.copy(),
			staticsIn: program.staticFields.copy(),
			nativesIn: program.natives.copy(),
			cNativesIn: program.cNatives.copy(),
			verified: verified
		};
	}

	/** Counts a kept program found the same as a fresh one, checking reuse. */
	public function comparedPrepare():Void
		comparedPrepares++;

	/** The number of `name`, which signature fact `id` reads, or -1 while no function was keyed by it. */
	public function functionKey(id:Int, name:String):Int {
		if (id < keys.length && keys[id] != 0)
			return keys[id] - 1;
		var symbol = compiler.ir.IrSymbol.known(name), key = symbol == null ? -1 : symbol.givenFunctionKey();
		if (key >= 0) {
			while (keys.length <= id)
				keys.push(0);
			keys[id] = key + 1;
		}
		return key;
	}

	/**
	 * The value of fact `id`, of `kind`, reading `key` of `program`: `last`, its value, when it is `known` and its answer was the
	 * same, else another; for a fact loaded from a store, of which there is no answer yet, the same when the answer prints the same.
	 */
	public function settle(id:Int, kind:Int, program:IrVerifyProgram, key:String, known:Bool, last:Int):Int {
		var loaded = known && !holds(id);
		while (answered.length <= id)
			answered.push(false);
		answered[id] = true;
		var same = switch kind {
			case IrVerifyProgram.SIGNATURES: signatures.settle(placeIn(signatures, id), takeSignature(id),
				program.signature(key));
			case IrVerifyProgram.OBJECTS: objects.settle(placeIn(objects, id), null, program.object(key));
			case IrVerifyProgram.OBJECT_SHAPES: shapes.settle(placeIn(shapes, id), null, program.object(key));
			case IrVerifyProgram.OBJECT_FIELDS: fields.settle(placeIn(fields, id), null, program.objectField(key));
			case IrVerifyProgram.INTERFACES: interfaces.settle(placeIn(interfaces, id), null,
				program.interfaceAnswer(key));
			case IrVerifyProgram.ENUMS: enums.settle(placeIn(enums, id), null, program.enumAnswer(key));
			case IrVerifyProgram.GLOBALS: globals.settle(placeIn(globals, id), null, program.global(key));
			case IrVerifyProgram.CLOSURE_CASTS | IrVerifyProgram.INLINE_ENUMS: texts.settle(placeIn(texts, id), null,
				program.text(kind, key));
			case IrVerifyProgram.CLASS_IDS: numbers.settle(placeIn(numbers, id), null, program.classId(key));
			case _: flags.settle(placeIn(flags, id), null, program.flag(kind, key));
		};
		return loaded ? facts.settlePrinted(this, id, kind, last) : known && same ? last : last + 1;
	}

	/** The value of signature fact `id`, whose answer is the function `fn`, as `settle`'s. */
	public function settleFunction(id:Int, fn:IrFunction, known:Bool, last:Int):Int {
		while (functions.length <= id)
			functions.push(null);
		var held = functions[id];
		if (known && held == fn)
			return last;
		var had = holds(id),
			place = placeIn(signatures, id),
			before = held != null ? IrVerifier.signatureOf(held) : signatures.take(place);
		functions[id] = fn;
		if (id < answered.length)
			answered[id] = false;
		if (known && !had)
			return facts.settlePrinted(this, id, IrVerifyProgram.SIGNATURES, last);
		return known && before != null
			&& IrVerifier.sameSignature(before, IrVerifier.signatureOf(fn)) ? last : last + 1;
	}

	/** Whether this process has the answer of fact `id`, as a function or in its column. */
	function holds(id:Int):Bool
		return id < functions.length && functions[id] != null || id < answered.length && answered[id];

	public function printOf(id:Int, kind:Int, output:DigestOutput):Bool {
		var fn = id < functions.length ? functions[id] : null;
		if (fn != null) {
			output.writeByte(1);
			printSignature(IrVerifier.signatureOf(fn), output);
			return true;
		}
		if (id >= answered.length || !answered[id] || id >= places.length || places[id] == 0)
			return false;
		var place = places[id] - 1;
		switch kind {
			case IrVerifyProgram.SIGNATURES: signatures.printAt(place, output);
			case IrVerifyProgram.OBJECTS: objects.printAt(place, output);
			case IrVerifyProgram.OBJECT_SHAPES: shapes.printAt(place, output);
			case IrVerifyProgram.OBJECT_FIELDS: fields.printAt(place, output);
			case IrVerifyProgram.INTERFACES: interfaces.printAt(place, output);
			case IrVerifyProgram.ENUMS: enums.printAt(place, output);
			case IrVerifyProgram.GLOBALS: globals.printAt(place, output);
			case IrVerifyProgram.CLOSURE_CASTS | IrVerifyProgram.INLINE_ENUMS: texts.printAt(place, output);
			case IrVerifyProgram.CLASS_IDS: numbers.printAt(place, output);
			case _: flags.printAt(place, output);
		}
		return true;
	}

	/** The stage sweeps fact ids independently of the verifier's per-kind answer columns. */
	public function dropAnswer(id:Int, kind:Int):Void {
		if (id < keys.length)
			keys[id] = 0;
		if (id < functions.length)
			functions[id] = null;
		if (id < answered.length)
			answered[id] = false;
		if (id >= places.length || places[id] == 0)
			return;
		var place = places[id] - 1;
		places[id] = 0;
		switch kind {
			case IrVerifyProgram.SIGNATURES: signatures.release(place);
			case IrVerifyProgram.OBJECTS: objects.release(place);
			case IrVerifyProgram.OBJECT_SHAPES: shapes.release(place);
			case IrVerifyProgram.OBJECT_FIELDS: fields.release(place);
			case IrVerifyProgram.INTERFACES: interfaces.release(place);
			case IrVerifyProgram.ENUMS: enums.release(place);
			case IrVerifyProgram.GLOBALS: globals.release(place);
			case IrVerifyProgram.CLOSURE_CASTS | IrVerifyProgram.INLINE_ENUMS: texts.release(place);
			case IrVerifyProgram.CLASS_IDS: numbers.release(place);
			case _: flags.release(place);
		}
	}

	/** The signature of the function signature fact `id` last answered, which its answers no longer hold, or null. */
	function takeSignature(id:Int):Null<IrVerifier.IrSignature> {
		if (id >= functions.length)
			return null;
		var held = functions[id];
		if (held == null)
			return null;
		functions[id] = null;
		return IrVerifier.signatureOf(held);
	}

	/** The place of fact `id` in `column`, its kind's. */
	function placeIn<V>(column:IrVerifyAnswerColumn<V>, id:Int):Int {
		while (places.length <= id)
			places.push(0);
		if (places[id] == 0)
			places[id] = column.add() + 1;
		return places[id] - 1;
	}

	/** Lets go of every answer, for a compile that keeps no session. */
	public function clear():Void {
		signatures.clear();
		objects.clear();
		shapes.clear();
		fields.clear();
		interfaces.clear();
		enums.clear();
		globals.clear();
		flags.clear();
		texts.clear();
		numbers.clear();
		places.truncate(0);
		answered.truncate(0);
		functions.truncate(0);
		keys.truncate(0);
		prepareCache = null;
	}

	static function printSignature(signature:IrVerifier.IrSignature, output:DigestOutput):Void {
		output.writeInt32(signature.arguments.length);
		for (argument in signature.arguments)
			IrTypeCodec.writeType(output, argument, 0);
		IrTypeCodec.writeType(output, signature.result, 0);
		output.text(kindPrint(signature.kind));
	}

	public static function kindPrint(kind:IrFunctionKind):String
		return switch kind {
			case Ordinary: "ordinary";
			case SourceLambda: "lambda";
			case IterationAdapter: "iteration";
			case DefaultArgumentsEntry: "default-arguments";
			case GeneratedHelper: "helper";
			case ScalarArguments(original, declaration):
				"scalar-arguments " + parts([original, kindPrint(declaration)]);
			case FreshArguments(original): "fresh-arguments " + original;
			case NullableScalarArguments(scalarAbi): scalarAbi
				? "nullable-scalar-arguments scalar-abi" : "nullable-scalar-arguments";
			case WasmClosureRestore: "closure-restore";
			case GenericSpecialization(generic): "generic " + generic;
			case Provider(subject, operation): "provider " + parts([IrTypeIdentity.text(subject), operation]);
			case OptionalScalar(original, declaration): "optional " + parts([original, kindPrint(declaration)]);
			case EnumEquality(reflective): "equality " + reflective;
			case EnumDynamicUnbox(type): "unbox " + IrTypeIdentity.text(type);
			case EnumTagAdapter(type, box): "tag " + box + " " + IrTypeIdentity.text(type);
			case EnumDynamicBox(type, view): (view ? "view " : "box ") + IrTypeIdentity.text(type);
			case EnumDynamicTest(type, exact): (exact ? "test-exact " : "test ") + IrTypeIdentity.text(type);
			case EnumDynamicEquality(reflective): "dynamic-equality " + reflective;
			case InlineEnumCase(type, role): "inline-case " + IrFunction.inlineEnumCaseDetail(role) + " "
				+ IrTypeIdentity.text(type);
			case OptionalField(owner, field, path, role): "optional-field " + IrFunction.optionalFieldDetail(field,
				path, role)
				+ " " + IrTypeIdentity.text(owner);
			case NullableScalar(scalar, role): "nullable-scalar " + IrFunction.nullableScalarDetail(role) + " "
				+ IrTypeIdentity.text(scalar);
			case ClosureAdapter(source, target): "adapter " + parts([
				IrTypeIdentity.text(source),
				IrTypeIdentity.text(target)
			]);
			case ClosureCast(target): "cast " + IrTypeIdentity.text(target);
			case ClosureVarargs(target): "varargs " + IrTypeIdentity.text(target);
			case ScalarClosure(type,
				role): "scalar-closure " + scalarClosureRolePrint(role) + " " + IrTypeIdentity.text(type);
			case ValueLaneRuntime(role): "value-lane " + valueLaneRolePrint(role);
			case ValueArraySlot(namespace, element, operation):
				"slot " + namespace + " " + parts([IrTypeIdentity.text(element), switch operation {
					case Read(slot, path, carrier): "read " + slot + " " + carrier + " " + parts(path);
					case Write(slot, path, carrier): "write " + slot + " " + carrier + " " + parts(path);
					case Check(path, includeSelf): "check " + includeSelf + " " + parts(path);
					case OptionalWrite(path, type): "optional " + parts(path.concat([IrTypeIdentity.text(type)]));
					case RequireScalar(type): "scalar " + IrTypeIdentity.text(type);
				}]);
		};

	static function scalarClosureRolePrint(role:IrScalarClosureRole):String
		return switch role {
			case SignatureCheck: "signature-check";
			case Erase: "erase";
			case Restore: "restore";
			case ErasedCall: "erased-call";
			case RestoredCall: "restored-call";
		};

	static function valueLaneRolePrint(role:IrValueLaneRole):String
		return switch role {
			case CapacityFor: "capacity-for";
			case Reserve: "reserve";
			case PrepareWrite: "prepare-write";
			case ClearElement: "clear-element";
			case ClearRange: "clear-range";
			case Move: "move";
			case Resize: "resize";
			case Insert: "insert";
			case RemoveAt: "remove-at";
			case Copy: "copy";
			case Slice: "slice";
			case Concat: "concat";
			case Splice: "splice";
			case Reverse: "reverse";
		};

	static function parts(values:Array<String>):String {
		var text = new StringBuf();
		for (value in values)
			part(text, value);
		return text.toString();
	}

	static inline function part(text:StringBuf, value:String):Void {
		text.add(value.length);
		text.add(":");
		text.add(value);
	}
}

/** One table's kept answers, of its type, by place (`IrVerifyAnswers.placeIn`), with how two of them read the same and print. */
class IrVerifyAnswerColumn<V> {
	final answers:Array<Null<V>> = [];
	final free:Array<Int> = [];
	final same:(V, V) -> Bool;
	final printer:(V, DigestOutput) -> Void;

	public function new(@:escaping same:(V, V) -> Bool, @:escaping printer:(V, DigestOutput) -> Void) {
		this.same = same;
		this.printer = printer;
	}

	/** A new place, with no answer yet. */
	public function add():Int {
		var place = free.pop();
		if (place != null)
			return place;
		answers.push(null);
		return answers.length - 1;
	}

	/** Keeps `now` at `place`, returning whether it is the same as the answer there, or as `taken` in its place. */
	public function settle(place:Int, taken:Null<V>, now:Null<V>):Bool {
		var before = taken != null ? taken : answers[place];
		answers[place] = now;
		return before == null ? now == null : now != null && same(before, now);
	}

	/** Prints the answer at `place`, which may be null, to `output`. */
	public function printAt(place:Int, output:DigestOutput):Void {
		var answer = answers[place];
		output.writeByte(answer == null ? 0 : 1);
		if (answer != null)
			printer(answer, output);
	}

	/** The answer at `place`, which the column no longer holds. */
	public function take(place:Int):Null<V> {
		var answer = answers[place];
		answers[place] = null;
		return answer;
	}

	public function release(place:Int):Void {
		answers[place] = null;
		free.push(place);
	}

	public function clear():Void {
		answers.truncate(0);
		free.truncate(0);
	}
}
