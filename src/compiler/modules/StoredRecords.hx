package compiler.modules;

import compiler.core.EmbeddedText.EmbeddedInput;
import compiler.core.InternalError;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;
import std.wire.MessagePack;
import std.wire.WireError;

/**
 * The parts of a module's stored record (`StoredModules`) that need nothing of the record around them, as `@:wire` schemas:
 * each is written as one run of MessagePack bytes, which a reader can step over without decoding (`QueryStoreReader.skipBytes`).
 * The other parts name files and types through their module record (`ModuleRecordWriter`), or share their strings through the
 * store's name table, which these bytes cannot: the source anchors, whose keys it mostly holds already, would be stored twice.
 *
 * A change to a schema needs no version: a store is read only by the compiler build that wrote it (`CompilerSession.storeIdentity`).
 */
class StoredRecords {
	public static function writeParse(output:QueryStoreWriter, record:StoredParseRecord):Void
		output.bytes(MessagePack.encode(record));

	public static function readParse(input:QueryStoreReader):StoredParseRecord {
		var decoded:Result<StoredParseRecord, WireError> = MessagePack.decode(input.bytes());
		return switch decoded {
			case Ok(record): record;
			case Err(error): throw new InternalError('invalid parse record in a module record: $error');
		};
	}
}

/** What parsing a module told the session beyond its outline (`StoredParse`). */
@:wire typedef StoredParseRecord = {
	@:id(1) final conditionalDefines:Array<String>;
	@:id(2) final embeddedInputs:Array<EmbeddedInput>;
	@:id(3) final suppressions:Null<StoredSuppressionRecord>;
}

/** The declarations of a module that say `@:noWarning`, as parallel columns (`WarningSuppressions`). */
@:wire typedef StoredSuppressionRecord = {
	@:id(1) final starts:Array<Int>;
	@:id(2) final ends:Array<Int>;
	@:id(3) final names:Array<Null<Array<String>>>;
}
