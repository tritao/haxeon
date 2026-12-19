package std;

import std.text.StringBuilder;

#if wasm
/**
	A stack taken, named already: the host names a Wasm stack when it takes it (`hostFrames`), and the guest cannot keep
	the host's unnamed stack.
**/
@:noCompletion typedef StackFrames = Array<String>;
#else

/**
	A stack taken and not yet named: naming a frame resolves its symbol, most of what a stack costs, so `Exception` takes
	one each time it is made and names it only when its stack is read.
**/
@:noCompletion typedef StackFrames = hl.Bytes;
#end

/** One frame of a captured call stack. */
struct StackFrame implements Equatable {
	/** The declaring class or module path, or null when the frame has no class. */
	public final className:Null<String> = null;

	/** The method or function name, or null when only a raw symbol is known. */
	public final method:Null<String> = null;

	/** The source file path, or null when unavailable (for example on Wasm). */
	public final file:Null<String> = null;

	/** The 1-based source line, or null when unavailable. */
	public final line:Null<Int> = null;

	/** The 1-based source column, or null when unavailable. */
	public final column:Null<Int> = null;

	/** The raw symbol name when the frame could not be decomposed into a method. */
	public final symbol:Null<String> = null;

	/** Formats this frame as a readable call-stack entry (without a leading `Called from `). */
	public function toString():String {
		var out = new StringBuilder();
		if (method != null) {
			out.append(className == null ? "<unknown>" : className);
			out.append(".");
			out.append(method);
			if (file != null && line != null) {
				out.append(" (");
				out.append(file);
				out.append(" line ");
				out.append('$line');
				if (column != null) {
					out.append(" column ");
					out.append('$column');
				}
				out.append(")");
			}
			return out.toString();
		}
		if (file != null && line != null) {
			out.append(file);
			out.append(" line ");
			out.append('$line');
			if (column != null) {
				out.append(" column ");
				out.append('$column');
			}
			return out.toString();
		}
		if (symbol != null) {
			out.append("module ");
			out.append(symbol);
			return out.toString();
		}
		return "<unknown>";
	}
}

/**
	A call-stack snapshot, innermost frame first.

	Use `StackTrace.callStack()` to capture the current call stack, `StackTrace.exceptionStack()` to capture the frames
	of the last thrown exception, and `StackTrace.format(trace)` to render a stack trace as text.
**/
@:arrayAccess
abstract StackTrace(Array<StackFrame>) from Array<StackFrame> {
	/** The number of frames in this stack trace. */
	public var length(get, never):Int;

	inline function get_length():Int
		return this.length;

	/**
		The frames calling the function that calls this one, without the program's entry frame.
		This function's own frame, the stack's first, is left out; it must stay a frame of its own, which its loop sees to:
		the inliner splices only straight-line bodies, and inlined, the caller's frame would read this file's position.
	**/
	public static function callStack():StackTrace {
		var symbols = nativeCallStack();
		return [for (index in 1...symbols.length - ENTRY_FRAMES) parseFrame(symbols[index])];
	}

	/** The frames of the last exception thrown, from the throw outwards. */
	public static function exceptionStack():StackTrace
		return parseFrames(nativeExceptionStack(), 0);

	/** Formats `trace` as `\nCalled from <frame>` lines, matching `Exception.details()`. */
	public static function format(trace:StackTrace):String {
		var out = new StringBuilder();
		for (frame in trace.frames()) {
			out.append("\nCalled from ");
			out.append(frame.toString());
		}
		return out.toString();
	}

	/** Formats `trace` as `\nCalled from <frame>` lines. Alias for `format`. */
	public static inline function toString(trace:StackTrace):String
		return format(trace);

	/** The frames of this stack trace as an array, innermost frame first. */
	public function frames():Array<StackFrame>
		return this;

	/** Iterates the frames of this stack trace, innermost frame first. */
	public function iterator():Iterator<StackFrame>
		return this.iterator();

	/** Returns a shallow copy of this stack trace. */
	public function copy():StackTrace
		return this.copy();

	/**
		Returns this stack trace without its frames from the first run it shares with `other` onwards: what a chained
		exception's stack adds to the stack of the exception before it.
	**/
	public function subtract(other:StackTrace):StackTrace {
		var startIndex = -1,
			i = -1,
			items = this,
			right = other.frames();
		while (++i < items.length) {
			for (j in 0...right.length) {
				if (items[i] == right[j]) {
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

	/**
		The frames calling an exception's constructor, from the frames `Exception`'s constructor took (`takeFrames`).
	**/
	@:noCompletion public static function constructorStack(taken:StackFrames):StackTrace {
		var symbols = stackFrameSymbols(taken),
			start = symbols.length;
		for (index in 0...symbols.length)
			if (symbols[index] == "std.Exception.new" || symbols[index].startsWith("std.Exception.new(")) {
				start = index + 1;
				break;
			}
		while (start < symbols.length - ENTRY_FRAMES && isConstructor(symbols[start]))
			start++;
		return parseFrames(symbols, start);
	}

	/** The frames of the last throw, or else the frames now on the stack, taken for an exception to name later. */
	@:noCompletion public static function takeFrames(fromThrow:Bool):StackFrames
		return fromThrow ? exceptionStackFrames() : callStackFrames();

	/** The frames of a throw, from frames `takeFrames(true)` took. */
	@:noCompletion public static function thrownStack(taken:StackFrames):StackTrace
		return parseFrames(stackFrameSymbols(taken), 0);

	/** Whether `symbol` is a constructor's frame: HashLink's `Class.new(file:line)`, or a Wasm host's `Class.new`. */
	static function isConstructor(symbol:String):Bool {
		var found = symbol.find(".new(");
		return (found != null && found != symbol.startIndex()) || symbol.endsWith(".new");
	}

	static function parseFrames(symbols:Array<String>, start:Int):Array<StackFrame>
		return [for (index in start...symbols.length - ENTRY_FRAMES) parseFrame(symbols[index])];

	static function parseFrame(symbol:String):StackFrame {
		var open = symbol.findLast("(");
		if (open != null && symbol.endsWith(")")) {
			var name = symbol.slice(symbol.startIndex(), open);
			var location = symbol.slice(symbol.indexAfter(open), symbol.indexBefore(symbol.endIndex()));
			var colon = location.findLast(":");
			var dot = name.findLast(".");
			if (colon != null && dot != null) {
				var file = location.slice(location.startIndex(), colon);
				var lineText = location.slice(location.indexAfter(colon));
				switch Int.parse(lineText) {
					case Ok(line):
						var className = name.slice(name.startIndex(), dot);
						var method = name.slice(name.indexAfter(dot));
						if (!className.isEmpty() && !method.isEmpty())
							return new StackFrame(className, method, file, line, null, null);
					case Err(_):
				}
			}
		}
		#if wasm
		var dot = symbol.findLast(".");
		if (dot != null && symbol.find("(") == null) {
			var className = symbol.slice(symbol.startIndex(), dot);
			var method = symbol.slice(symbol.indexAfter(dot));
			if (!className.isEmpty() && !method.isEmpty())
				return new StackFrame(className, method, null, null, null, null);
		}
		#end
		return new StackFrame(null, null, null, null, null, symbol);
	}

	#if wasm
	/** A Wasm stack ends at the export the host called: no frame of the program's entry follows it. */
	@:noCompletion public static inline final ENTRY_FRAMES = 0;

	/** The frames of the last exception thrown, as raw symbol strings. */
	@:noCompletion public static function nativeExceptionStack():Array<String>
		return hostFrames();

	/** The frames currently on the call stack, as raw symbol strings. */
	@:noCompletion public static function nativeCallStack():Array<String>
		return hostFrames();

	static function callStackFrames():StackFrames
		return hostFrames();

	static function exceptionStackFrames():StackFrames
		return hostFrames();

	/** The symbols of frames `takeFrames` took, as `nativeCallStack` names them. */
	@:noCompletion public static function stackFrameSymbols(frames:StackFrames):Array<String>
		return frames;

	/**
		The frames now on the stack, innermost first, each named by the host from the module's name section
		(`Class.method`), starting at the function that asked for them, as HashLink's natives start: empty unless the
		module was compiled with `--wasm-host-stacks` (`CompileOptions.wasmHostStacks`).
	**/
	static function hostFrames():Array<String> {
		var length = hostStackCapture();
		if (length == 0)
			return [];
		var bytes = std.bytes.Bytes.alloc(length);
		for (index in 0...length)
			bytes.set(index, hostStackByte(index));
		var symbols = bytes.toString().split("\n"), start = 0;
		while (start < symbols.length && isCaptureFrame(symbols[start]))
			start++;
		return [for (index in start...symbols.length) if (!isGeneratedFrame(symbols[index])) symbols[index]];
	}

	/**
		Whether `symbol` names a function the compiler made, with no source of its own (`__haxeon_invoke_0`,
		`$checked-dynamic-cast:...`): HashLink's stacks show none.
	**/
	static function isGeneratedFrame(symbol:String):Bool
		return symbol.startsWith("__haxeon_") || symbol.startsWith("$");

	/** Whether `symbol` is a frame of the capture itself, which the stack leaves out. */
	static function isCaptureFrame(symbol:String):Bool
		return switch symbol {
			case "std.StackTrace.hostFrames", "std.StackTrace.nativeCallStack", "std.StackTrace.nativeExceptionStack",
				"std.StackTrace.callStackFrames", "std.StackTrace.exceptionStackFrames", "std.StackTrace.takeFrames",
				"haxe.CallStack.hostFrames", "haxe.CallStack.nativeCallStack", "haxe.CallStack.nativeExceptionStack",
				"haxe.CallStack.callStackFrames", "haxe.CallStack.exceptionStackFrames", "haxe.CallStack.takeFrames":
				true;
			default: false;
		};

	/** Takes the stack and gives its names' UTF-8 length, one frame a line; 0 without host stacks. */
	@:pure @:hlNative("haxeon_host", "stack_capture")
	static extern function hostStackCapture():Int;

	/** Byte `index` of the stack `hostStackCapture` took last. */
	@:pure @:hlNative("haxeon_host", "stack_byte")
	static extern function hostStackByte(index:Int):Int;
	#else
	/** HashLink's stacks end with a frame of the program's entry, which a stack leaves out. */
	@:noCompletion public static inline final ENTRY_FRAMES = 1;

	/** The frames of the last exception thrown, as raw symbol strings. */
	@:noCompletion @:pure @:hlNative("haxeon_runtime", "__exception_stack")
	public static extern function nativeExceptionStack():Array<String>;

	/** The frames currently on the call stack, as raw symbol strings. */
	@:noCompletion @:pure @:hlNative("haxeon_runtime", "__call_stack")
	public static extern function nativeCallStack():Array<String>;

	/** The frames now on the stack, innermost first, unnamed. */
	@:pure @:hlNative("haxeon_runtime", "__call_stack_frames")
	static extern function callStackFrames():StackFrames;

	/** The frames of the last throw, unnamed. */
	@:pure @:hlNative("haxeon_runtime", "__exception_stack_frames")
	static extern function exceptionStackFrames():StackFrames;

	/** The symbols of frames `callStackFrames` or `exceptionStackFrames` took, as `nativeCallStack` names them. */
	@:noCompletion @:pure @:hlNative("haxeon_runtime", "__stack_frame_symbols")
	public static extern function stackFrameSymbols(frames:StackFrames):Array<String>;
	#end
}
