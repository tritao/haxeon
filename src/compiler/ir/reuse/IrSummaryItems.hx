package compiler.ir.reuse;

/**
 * How a summary's items are written to a store and read back (`IrContributionSummary.persist`), each beside its text, which is its
 * identity: types through the segment's identities (`IrFunctionTable.typeIndex`).
 */
class IrSummaryItems<T> {
	public final write:(T, compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreWriter) -> Void;
	public final read:(compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreReader, String) -> T;

	public function new(@:escaping write:(T, compiler.ir.codec.IrFunctionTable,
		compiler.query.QueryStore.QueryStoreWriter) -> Void,
			@:escaping read:(compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreReader,
		String) -> T) {
		this.write = write;
		this.read = read;
	}

	/** Items that are their text. */
	public static function texts():IrSummaryItems<String>
		return new IrSummaryItems<String>((_, _, _) -> {}, (_, _, text) -> text);

	/** Items that are type ids (`IrTypeIds`). */
	public static function typeIds():IrSummaryItems<Int>
		return new IrSummaryItems<Int>((id, table,
			output) -> output.int(table.typeIndex(compiler.ir.IrTypeIds.type(id))),
			(table, input, _) -> compiler.ir.IrTypeIds.id(table.typeAt(input.int())));

	/** Writes type ids (`IrTypeIds`) through the segment's identities. */
	public static function writeTypeIds(ids:Array<Int>, table:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.count(ids.length);
		for (id in ids)
			output.int(table.typeIndex(compiler.ir.IrTypeIds.type(id)));
	}

	public static function readTypeIds(table:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):Array<Int>
		return [for (_ in 0...input.count()) compiler.ir.IrTypeIds.id(table.typeAt(input.int()))];

	/** Writes `types` through the segment's identities. */
	public static function writeTypes(types:Array<compiler.ir.Ir.IrType>, table:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.int(types.length);
		for (type in types)
			output.int(table.typeIndex(type));
	}

	public static function readTypes(table:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):Array<compiler.ir.Ir.IrType>
		return [for (_ in 0...input.count()) table.typeAt(input.int())];
}
