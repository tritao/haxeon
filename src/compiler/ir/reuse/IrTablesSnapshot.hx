package compiler.ir.reuse;

import compiler.ir.Ir;
import compiler.ir.IrDeclarationEquality;

/**
 * Snapshot of the six IR declaration tables (`objects`, `enums`, `interfaces`, `staticFields`, `natives`, `cNatives`)
 * kept across builds in `IrStageMemos` for O(N_tables) `ProgramChange.tablesUnchanged` detection without re-copying
 * unchanged tables.
 */
class IrTablesSnapshot {
	var objects:Null<Array<IrObject>> = null;
	var enums:Null<Array<IrEnum>> = null;
	var interfaces:Null<Array<IrInterface>> = null;
	var statics:Null<Array<IrStaticField>> = null;
	var natives:Null<Array<IrNative>> = null;
	var cNatives:Null<Array<IrCNative>> = null;

	public function new() {}

	/**
	 * Compares the current tables against this snapshot and, unless `checks` (`--check-reuse`) is set, selectively
	 * refreshes only the tables that changed. Returns `true` iff `!checks` and every table matched the previous build.
	 */
	public function sync(nextObjects:Array<IrObject>, nextEnums:Array<IrEnum>, nextInterfaces:Array<IrInterface>,
			nextStatics:Array<IrStaticField>, nextNatives:Array<IrNative>, nextCNatives:Array<IrCNative>,
			checks:Bool):Bool {
		if (checks)
			return false;
		var prevObj = objects,
			prevEnum = enums,
			prevIface = interfaces,
			prevStat = statics,
			prevNat = natives,
			prevCNat = cNatives;
		var sameObj = prevObj != null && IrDeclarationEquality.sameObjects(prevObj, nextObjects);
		var sameEnum = prevEnum != null && IrDeclarationEquality.sameEnums(prevEnum, nextEnums);
		var sameIface = prevIface != null && IrDeclarationEquality.sameInterfaces(prevIface, nextInterfaces);
		var sameStat = prevStat != null && IrDeclarationEquality.sameStaticFields(prevStat, nextStatics);
		var sameNat = prevNat != null && IrDeclarationEquality.sameNatives(prevNat, nextNatives);
		var sameCNat = prevCNat != null && IrDeclarationEquality.sameCNatives(prevCNat, nextCNatives);
		if (!sameObj)
			objects = nextObjects.copy();
		if (!sameEnum)
			enums = nextEnums.copy();
		if (!sameIface)
			interfaces = nextInterfaces.copy();
		if (!sameStat)
			statics = nextStatics.copy();
		if (!sameNat)
			natives = nextNatives.copy();
		if (!sameCNat)
			cNatives = nextCNatives.copy();
		return sameObj && sameEnum && sameIface && sameStat && sameNat && sameCNat;
	}

	/** Clears every retained table reference on rollback or session reset. */
	public function clear():Void {
		objects = null;
		enums = null;
		interfaces = null;
		statics = null;
		natives = null;
		cNatives = null;
	}

	/** Estimated pointer-table bytes retained by this snapshot (`IrStageMemos.auxiliaryTablesBytes`). */
	public function retainedBytes():Int
		return (objects == null ? 0 : objects.length * 8)
			+ (enums == null ? 0 : enums.length * 8)
			+ (interfaces == null ? 0 : interfaces.length * 8)
			+ (statics == null ? 0 : statics.length * 8)
			+ (natives == null ? 0 : natives.length * 8)
			+ (cNatives == null ? 0 : cNatives.length * 8);
}
