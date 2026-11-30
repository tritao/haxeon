/*
 * Copyright (C)2005-2019 Haxe Foundation
 *
 * Permission is hereby granted, free of charge, to any person obtaining a
 * copy of this software and associated documentation files (the "Software"),
 * to deal in the Software without restriction, including without limitation
 * the rights to use, copy, modify, merge, publish, distribute, sublicense,
 * and/or sell copies of the Software, and to permit persons to whom the
 * Software is furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in
 * all copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
 * FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS
 * IN THE SOFTWARE.
 */

import std.text.StringBuilder;

/**
 * Haxe's string buffer, over `std.text.StringBuilder`: the same buffer under Haxe's method names, each call inlined into
 * the builder's.
 */
abstract StringBuf(StringBuilder) {
	/**
	 * How many code units the buffer holds, as `String.length` counts them: UTF-16 units on HashLink, UTF-8 bytes on
	 * Wasm.
	 */
	public var length(get, never):Int;

	/** An empty buffer. */
	public inline function new()
		this = new StringBuilder();

	inline function get_length():Int
		return this.length;

	/** Appends `x`, as `Std.string` gives it. */
	public inline function add<T>(x:T):Void
		this.append(Std.string(x));

	/** Appends the character whose code is `c`. */
	public inline function addChar(c:Int):Void
		this.appendChar(c);

	/** Appends `len` characters of `s` from `pos`, or the rest of `s` without `len`, as `substr` takes them. */
	public inline function addSub(s:String, pos:Int, ?len:Int):Void
		this.append(len == null ? s.substr(pos) : s.substr(pos, len));

	/** What the buffer holds, as a string. The buffer is unchanged and can be appended to. */
	public inline function toString():String
		return this.toString();
}
