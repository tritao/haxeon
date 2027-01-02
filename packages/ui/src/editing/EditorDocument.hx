package haxeon.ui.editing;

import haxeon.ui.core.Command.Undoable;
import haxeon.ui.editing.EditHistory;

/** Document-owned history and savepoint state for editor applications. */
class EditorDocument implements Observable implements Undoable {
	/** A stable identifier for the document. */
	public final id:String;

	/** Its undo history. */
	public final history:EditHistory;
	var savedStateToken:Int;
	var externallyDirty:Bool;

	/** A clean document `id`, with `history` or a new unlimited one. Throws when `id` is empty. */
	public function new(id:String, ?history:EditHistory) {
		if (id == null || id.isEmpty())
			throw Exception("Editor documents require a stable ID");
		this.id = id;
		this.history = history ?? EditHistory();
		savedStateToken = this.history.persistentStateToken;
		externallyDirty = false;
	}

	/** The history's revision. */
	public var revision:Int {
		inline get return history.revision;
	}

	/** Whether it has changes since it was last saved. */
	public var isDirty:Bool {
		inline get return externallyDirty || history.persistentStateToken != savedStateToken;
	}

	/** Whether there is an edit to undo. */
	public var canUndo:Bool {
		inline get return history.canUndo;
	}

	/** Whether there is an edit to redo. */
	public var canRedo:Bool {
		inline get return history.canRedo;
	}

	/** Whether there is an edit to undo (`Undoable`). */
	public function hasUndo():Bool
		return canUndo;

	/** Whether there is an edit to redo (`Undoable`). */
	public function hasRedo():Bool
		return canRedo;

	/** Applies `operation` and records it in the history. */
	public function apply(operation:EditOperation, ?coalesceKey:String):Bool
		return history.apply(operation, coalesceKey);

	/** Records an `operation` the caller has already applied. */
	public function record(operation:EditOperation, ?coalesceKey:String):Bool
		return history.record(operation, coalesceKey);

	/** Opens a transaction collecting several edits into one entry. */
	public function begin(label:String, ?coalesceKey:String):EditTransaction
		return history.begin(label, coalesceKey);

	/** Undoes the latest edit. */
	public function undo():Bool
		return history.undo();

	/** Redoes the latest undone edit. */
	public function redo():Bool
		return history.redo();

	/** Declares that an external model mutation must be included in the next save. */
	public function markExternallyDirty():Void
		externallyDirty = true;

	/** Marks the current document state as persisted. */
	public function markSaved():Void {
		history.breakCoalescing();
		savedStateToken = history.persistentStateToken;
		externallyDirty = false;
	}

	/** Drops the history; the document stays as dirty as it was. */
	public function clearHistory():Void
		history.clear();
}
