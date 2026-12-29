package haxe;

import std.StackTrace;
import std.StackTrace.StackFrame;
import std.text.StringBuilder;

/** One portable call-stack entry. */
enum StackItem {
	/** A frame of native code. */
	CFunction;

	/** A frame named only by its symbol, `module`, which names no method. */
	Module(module:String);

	/** A frame at `line` (and `column`) of `file`, in `item`: the method or function the code is in, when known. */
	FilePos(item:Null<StackItem>, file:String, line:Int, ?column:Int);

	/** The method `method` of the class `className`; null for a module-level function. */
	Method(className:Null<String>, method:String);

	/** A local function, the `index`th of its method. */
	LocalFunction(?index:Int);
}

/**
	A call-stack snapshot, innermost frame first, as on Haxe's HashLink target: a `std.StackTrace` whose frames are each a
	`FilePos(Method(className, method), file, line)`, or a `Module(symbol)` for a frame whose symbol does not name a method.
	As in Haxe, it is an abstract over its items: `stack[i]`, `stack.length`, and an `Array<StackItem>` where a stack is
	expected.
 **/
@:arrayAccess
abstract CallStack(Array<StackItem>) from Array<StackItem> {
	/** The number of frames. */
	public var length(get, never):Int;

	inline function get_length():Int
		return this.length;

	/**
		The frames calling the function that calls this one (Haxe's `CallStack.callStack()`), without the program's entry.
		This function's own frame, the stack's first, is left out; it must stay a frame of its own, which its loop sees to:
		the inliner splices only straight-line bodies, and inlined, the caller's frame would read this file's position.
	 **/
	public static function callStack():Array<StackItem> {
		var trace = StackTrace.callStack();
		return [for (index in 1...trace.length) itemOf(trace[index])];
	}

	/** `trace` as Haxe has a stack. */
	@:noCompletion public static function ofTrace(trace:StackTrace):CallStack
		return [for (frame in trace) itemOf(frame)];

	static function itemOf(frame:StackFrame):StackItem {
		var method = frame.method, file = frame.file, line = frame.line;
		if (method == null)
			return Module(frame.symbol ?? "");
		var item = Method(frame.className, method);
		return file == null || line == null ? item : FilePos(item, file, line, frame.column);
	}

	/** The frames of the last exception thrown, from the throw outwards. */
	public static function exceptionStack(?fullStack:Bool = false):Array<StackItem>
		return ofTrace(StackTrace.exceptionStack()).asArray();

	/** `\nCalled from <item>` for each item, as Haxe prints a stack. */
	public static function toString(stack:CallStack):String {
		var buffer = new StringBuilder();
		for (item in stack.asArray()) {
			buffer.append("\nCalled from ");
			itemToString(buffer, item);
		}
		return buffer.toString();
	}

	static function itemToString(buffer:StringBuilder, item:StackItem):Void {
		switch item {
			case CFunction:
				buffer.append("a C function");
			case Module(module):
				buffer.append("module ");
				buffer.append(module);
			case FilePos(inner, file, line, column):
				if (inner != null) {
					itemToString(buffer, inner);
					buffer.append(" (");
				}
				buffer.append(file);
				buffer.append(" line ");
				buffer.append('$line');
				if (column != null) {
					buffer.append(" column ");
					buffer.append('$column');
				}
				if (inner != null)
					buffer.append(")");
			case Method(className, method):
				buffer.append(className == null ? "<unknown>" : className);
				buffer.append(".");
				buffer.append(method);
			case LocalFunction(index):
				buffer.append("local function #");
				buffer.append('$index');
		}
	}

	/** The stack's items, the array it is. */
	public function asArray():Array<StackItem>
		return this;

	/** The items, innermost frame first. */
	public function iterator():Iterator<StackItem>
		return this.iterator();

	/** A copy of the stack, with its own array of items. */
	public function copy():CallStack
		return this.copy();

	/**
		This stack without its frames from the first run it shares with `stack` on: what a chained exception's stack adds to
		the stack of the exception before it (Haxe's `CallStack.subtract`).
	 **/
	@:noCompletion public function subtract(stack:CallStack):CallStack {
		var startIndex = -1,
			i = -1,
			items = this,
			other = stack.asArray();
		while (++i < items.length) {
			for (j in 0...other.length) {
				if (equalItems(items[i], other[j])) {
					if (startIndex < 0)
						startIndex = i;
					++i;
					if (i >= items.length)
						break;
				} else
					startIndex = -1;
			}
			if (startIndex >= 0)
				break;
		}
		return startIndex >= 0 ? items.slice(0, startIndex) : items;
	}

	static function equalItems(left:Null<StackItem>, right:Null<StackItem>):Bool {
		if (left == null || right == null)
			return left == null && right == null;
		return switch [left, right] {
			case [CFunction, CFunction]: true;
			case [Module(a), Module(b)]: a == b;
			case [FilePos(itemA, fileA, lineA, columnA), FilePos(itemB, fileB, lineB, columnB)]:
				fileA == fileB && lineA == lineB && columnA == columnB && equalItems(itemA, itemB);
			case [Method(classA, methodA), Method(classB, methodB)]: classA == classB && methodA == methodB;
			case [LocalFunction(a), LocalFunction(b)]: a == b;
			default: false;
		};
	}
}
