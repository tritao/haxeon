package compiler.ir.reuse;

import compiler.core.Symbol.SymbolMap;
import compiler.ir.IrFunction;
import compiler.ir.analysis.IrEdges;
import compiler.ir.reuse.IrContributionKey.IrContributionLookup;
import compiler.ir.reuse.IrResultCodec.IrStepCodec;
import compiler.ir.reuse.IrWalkMemo.IrMethodDependency;
import compiler.ir.reuse.IrWalkMemo.IrProviderDependency;

/**
 * A whole-program step, declared once by the step that runs it: its kind's name, when two summaries of a function read the same,
 * and, for a step whose memo is kept with the store, how it is written (`IrStepCodec`, or `withValues` when its summaries already
 * live in a persisted `IrContributionKey`). The session registers every step (`IrMemoDeclarations`); the step reads its memo
 * through `of`.
 */
class IrStepKey<S, R> implements IrStepDeclaration {
	final kindName:String;
	final same:(S, S) -> Bool;
	final codec:Null<IrStepCodec<S, R>>;
	final lookupFactory:Null<(SymbolMap<compiler.query.QueryKind.QueryKindBase>) -> IrSummaryLookup<S>>;
	final resultCodec:Null<IrResultCodec<R>>;

	/** The summaries that give the step nothing (`IrWalkMemo.inertWhen`), or null. */
	final inert:Null<(S) -> Bool>;
	final providers:IrProviderDependency;
	final methods:IrMethodDependency;
	final inertMethod:Null<(compiler.ir.Ir.IrProgram, compiler.ir.Ir.IrObject, IrFunction) -> Bool>;

	public function new(kindName:String, @:escaping same:(S, S) -> Bool, ?codec:IrStepCodec<S, R>,
			?lookupFactory:(SymbolMap<compiler.query.QueryKind.QueryKindBase>) -> IrSummaryLookup<S>,
			?resultCodec:IrResultCodec<R>, ?inert:(S) -> Bool, providers:IrProviderDependency = ReadsProviders,
			methods:IrMethodDependency = ReadsMethods,
			@:escaping ?inertMethod:(compiler.ir.Ir.IrProgram, compiler.ir.Ir.IrObject, IrFunction) -> Bool) {
		this.kindName = kindName;
		this.same = same;
		this.codec = codec;
		this.lookupFactory = lookupFactory;
		this.resultCodec = resultCodec;
		this.inert = inert;
		this.providers = providers;
		this.methods = methods;
		this.inertMethod = inertMethod;
	}

	/**
	 * A step whose per-function summaries are already persisted under `values`, persisting only its memo and result; `inert`, when
	 * given, tells the summaries that give it nothing (`IrWalkMemo.inertWhen`).
	 */
	public static function withValues<S, R>(kindName:String, @:escaping same:(S, S) -> Bool,
			values:IrContributionLookup, resultCodec:IrResultCodec<R>, ?inert:(S) -> Bool,
			providers:IrProviderDependency = ReadsProviders, methods:IrMethodDependency = ReadsMethods,
			@:escaping ?inertMethod:(compiler.ir.Ir.IrProgram, compiler.ir.Ir.IrObject,
		IrFunction) -> Bool):IrStepKey<S, R>
		return new IrStepKey<S, R>(kindName, same, null,
			contributions -> cast values.lookupIn(contributions), resultCodec, inert, providers, methods,
			inertMethod);

	public function name():String
		return kindName;

	public function registerStep(database:compiler.query.QueryDatabase, table:compiler.ir.codec.IrFunctionTable,
			edgeLists:IrFunctionValues<IrEdges>,
			contributions:SymbolMap<compiler.query.QueryKind.QueryKindBase>):IrWalkMemo<Dynamic, Dynamic> {
		var made = database.register(new IrWalkMemo<S, R>(kindName, same), Decides),
			stored = codec,
			res = resultCodec,
			quiet = inert;
		if (quiet != null)
			made.inertWhen(quiet, providers, methods, inertMethod);
		if (stored != null)
			made.persistAs(table, stored.writeSummary, stored.readSummary, stored.writeResult, stored.readResult);
		else if (res != null) {
			var factory = lookupFactory,
				lookup:Null<(IrFunction) -> Null<S>> = factory == null ? null : factory(contributions);
			made.persistResultAs(table, lookup, res.writeResult, res.readResult);
		}
		return cast made;
	}

	/** The session's memo of this step. */
	public inline function of(memos:IrStageMemos):IrWalkMemo<S, R>
		return cast memos.contribution(kindName);
}

/** A declared step (`IrStepKey`, `IrWalkKey`), as the session registers it. */
interface IrStepDeclaration {
	function name():String;
	function registerStep(database:compiler.query.QueryDatabase, table:compiler.ir.codec.IrFunctionTable,
			edgeLists:IrFunctionValues<IrEdges>,
			contributions:SymbolMap<compiler.query.QueryKind.QueryKindBase>):IrWalkMemo<Dynamic, Dynamic>;
}

/** A step's lazy lookup of a function's summary among the persisted contributions. */
typedef IrSummaryLookup<S> = IrFunction -> Null<S>;

/**
 * A whole-program walk that follows each function's edges (`IrEdges`) or signatures alone, declared once by the step that
 * runs it. Persisted through `IrWalkMemo.persistResultAs` using the session's persisted `edgeLists` (ADR 0025 decision 9).
 */
class IrWalkKey<R> implements IrStepDeclaration {
	final kindName:String;
	final resultCodec:IrResultCodec<R>;
	final usesEdges:Bool;
	final inert:Null<(IrEdges) -> Bool>;

	public function new(kindName:String, resultCodec:IrResultCodec<R>, usesEdges:Bool = true,
			?inert:(IrEdges) -> Bool) {
		this.kindName = kindName;
		this.resultCodec = resultCodec;
		this.usesEdges = usesEdges;
		this.inert = inert;
	}

	public function name():String
		return kindName;

	public function registerStep(database:compiler.query.QueryDatabase, table:compiler.ir.codec.IrFunctionTable,
			edgeLists:IrFunctionValues<IrEdges>,
			contributions:SymbolMap<compiler.query.QueryKind.QueryKindBase>):IrWalkMemo<Dynamic, Dynamic> {
		var made =
			database.register(new IrWalkMemo<IrEdges, R>(kindName,
			IrEdges.same), Decides),
			quiet = inert;
		if (quiet != null)
			made.inertWhen(quiet);
		made.persistResultAs(table, usesEdges ? edgeLists.of : null, resultCodec.writeResult,
			resultCodec.readResult);
		return cast made;
	}

	/** The session's memo of this walk. */
	public inline function of(memos:IrStageMemos):IrWalkMemo<IrEdges, R>
		return cast memos.contribution(kindName);
}
