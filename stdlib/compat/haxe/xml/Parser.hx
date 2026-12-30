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
 * FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
 * DEALINGS IN THE SOFTWARE.
 */

package haxe.xml;

import std.text.StringBuilder;

private enum abstract S(Int) {
	var IGNORE_SPACES;
	var BEGIN;
	var BEGIN_NODE;
	var TAG_NAME;
	var BODY;
	var ATTRIB_NAME;
	var EQUALS;
	var ATTVAL_BEGIN;
	var ATTRIB_VAL;
	var CHILDS;
	var CLOSE;
	var WAIT_END;
	var WAIT_END_RET;
	var PCDATA;
	var HEADER;
	var COMMENT;
	var DOCTYPE;
	var CDATA;
	var ESCAPE;
}

/** Why `Parser.parse` rejected a document, and where. */
class XmlParserException extends Exception {
	/**
		the line number at which the XML parsing error occurred
	 **/
	public var lineNumber:Int;

	/**
		the UTF-8 byte position in the reported line at which the parsing error occurred
	 **/
	public var positionAtLine:Int;

	/**
		the UTF-8 byte position in the XML string at which the parsing error occurred
	 **/
	public var position:Int;

	/**
		the invalid XML string
	 **/
	public var xml:String;

	/** The error `message` at `position` in `xml`, from which the line and its character are counted. */
	public function new(message:String, xml:String, position:Int) {
		super(message);
		this.xml = xml;
		this.position = position;
		lineNumber = 1;
		positionAtLine = 0;

		for (i in 0...position) {
			var c = StringTools.fastCodeAt(xml, i);
			if (c == '\n'.code) {
				lineNumber++;
				positionAtLine = 0;
			} else {
				if (c != '\r'.code)
					positionAtLine++;
			}
		}
	}

	/** The message and where it occurred, as `haxe.xml.XmlParserException: message at line L char C`. */
	override public function toString():String {
		// Haxeon has no `Type` reflection API; the class name is spelled out.
		return "haxe.xml.XmlParserException: " + message + " at line " + lineNumber + " char " + positionAtLine;
	}
}

/** The XML reader `Xml.parse` uses. */
@:nullSafety(Off)
class Parser {
	static var escapes:Map<String, String> = {var h = new Map<String, String>();
	h.set("lt", "<");
	h.set("gt", ">");
	h.set("amp", "&");
	h.set("quot", '"');
	h.set("apos", "'");
	h;
	}

	/**
		Parses the String into an XML Document. Set strict parsing to true in order to enable a strict check of XML attributes and entities.

		@throws haxe.xml.XmlParserException
	 **/
	static public function parse(str:String, strict = false):Xml {
		var doc = Xml.createDocument();
		doParse(str, strict, 0, doc);
		return doc;
	}

	static function doParse(str:String, strict:Bool, p:Int, parent:Xml):Int {
		var xml:Xml = null;
		var state = S.BEGIN;
		var next = S.BEGIN;
		var aname:String = null;
		var start = 0;
		var nsubs = 0;
		var nbrackets = 0;
		var buf = new StringBuilder();
		// need extra state because next is in use
		var escapeNext = S.BEGIN;
		var attrValQuote = -1;
		inline function addChild(xml:Xml) {
			parent.addChild(xml);
			nsubs++;
		}
		while (p < str.byteLength()) {
			var c = StringTools.unsafeCodeAt(str, p);
			switch (state) {
				case S.IGNORE_SPACES:
					switch (c) {
						case '\n'.code, '\r'.code, '\t'.code, ' '.code:
						default:
							state = next;
							continue;
					}
				case S.BEGIN:
					switch (c) {
						case '<'.code:
							state = S.IGNORE_SPACES;
							next = S.BEGIN_NODE;
						default:
							start = p;
							state = S.PCDATA;
							continue;
					}
				case S.PCDATA:
					if (c == '<'.code) {
						buf.append(part(str, start, p));
						var child = Xml.createPCData(buf.toString());
						buf = new StringBuilder();
						addChild(child);
						state = S.IGNORE_SPACES;
						next = S.BEGIN_NODE;
					} else if (c == '&'.code) {
						buf.append(part(str, start, p));
						state = S.ESCAPE;
						escapeNext = S.PCDATA;
						start = p + 1;
					}
				case S.CDATA:
					if (c == ']'.code && StringTools.fastCodeAt(str, p + 1) == ']'.code
						&& StringTools.fastCodeAt(str, p + 2) == '>'.code) {
						var child = Xml.createCData(part(str, start, p));
						addChild(child);
						p += 2;
						state = S.BEGIN;
					}
				case S.BEGIN_NODE:
					switch (c) {
						case '!'.code:
							if (StringTools.fastCodeAt(str, p + 1) == '['.code) {
								p += 2;
								if (!hasUpper(str, p, "CDATA["))
									throw new XmlParserException("Expected <![CDATA[", str, p);
								p += 5;
								state = S.CDATA;
								start = p + 1;
							} else if (StringTools.fastCodeAt(str, p + 1) == 'D'.code
								|| StringTools.fastCodeAt(str, p + 1) == 'd'.code) {
								if (!hasUpper(str, p + 2, "OCTYPE"))
									throw new XmlParserException("Expected <!DOCTYPE", str, p);
								p += 8;
								state = S.DOCTYPE;
								start = p + 1;
							} else if (StringTools.fastCodeAt(str, p + 1) != '-'.code || StringTools.fastCodeAt(str,
								p + 2) != '-'.code) throw new XmlParserException("Expected <!--",
								str, p);
							else {
								p += 2;
								state = S.COMMENT;
								start = p + 1;
							}
						case '?'.code:
							state = S.HEADER;
							start = p;
						case '/'.code:
							if (parent == null)
								throw new XmlParserException("Expected node name", str, p);
							start = p + 1;
							state = S.IGNORE_SPACES;
							next = S.CLOSE;
						default:
							state = S.TAG_NAME;
							start = p;
							continue;
					}
				case S.TAG_NAME:
					if (!isValidChar(c)) {
						if (p == start)
							throw new XmlParserException("Expected node name", str, p);
						xml = Xml.createElement(part(str, start, p));
						addChild(xml);
						state = S.IGNORE_SPACES;
						next = S.BODY;
						continue;
					}
				case S.BODY:
					switch (c) {
						case '/'.code:
							state = S.WAIT_END;
						case '>'.code:
							state = S.CHILDS;
						default:
							state = S.ATTRIB_NAME;
							start = p;
							continue;
					}
				case S.ATTRIB_NAME:
					if (!isValidChar(c)) {
						var tmp:String;
						if (start == p)
							throw new XmlParserException("Expected attribute name", str, p);
						tmp = part(str, start, p);
						aname = tmp;
						if (xml.exists(aname))
							throw new XmlParserException("Duplicate attribute [" + aname + "]", str, p);
						state = S.IGNORE_SPACES;
						next = S.EQUALS;
						continue;
					}
				case S.EQUALS:
					switch (c) {
						case '='.code:
							state = S.IGNORE_SPACES;
							next = S.ATTVAL_BEGIN;
						default:
							throw new XmlParserException("Expected =", str, p);
					}
				case S.ATTVAL_BEGIN:
					switch (c) {
						case '"'.code | '\''.code:
							buf = new StringBuilder();
							state = S.ATTRIB_VAL;
							start = p + 1;
							attrValQuote = c;
						default:
							throw new XmlParserException("Expected \"", str, p);
					}
				case S.ATTRIB_VAL:
					switch (c) {
						case '&'.code:
							buf.append(part(str, start, p));
							state = S.ESCAPE;
							escapeNext = S.ATTRIB_VAL;
							start = p + 1;
						case '>'.code | '<'.code if (strict):
							// HTML allows these in attributes values
							throw new XmlParserException("Invalid unescaped " + String.fromCharCode(c)
								+ " in attribute value", str, p);
						case _ if (c == attrValQuote):
							buf.append(part(str, start, p));
							var val = buf.toString();
							buf = new StringBuilder();
							xml.set(aname, val);
							state = S.IGNORE_SPACES;
							next = S.BODY;
					}
				case S.CHILDS:
					p = doParse(str, strict, p, xml);
					start = p;
					state = S.BEGIN;
				case S.WAIT_END:
					switch (c) {
						case '>'.code:
							state = S.BEGIN;
						default:
							throw new XmlParserException("Expected >", str, p);
					}
				case S.WAIT_END_RET:
					switch (c) {
						case '>'.code:
							if (nsubs == 0)
								parent.addChild(Xml.createPCData(""));
							return p;
						default:
							throw new XmlParserException("Expected >", str, p);
					}
				case S.CLOSE:
					if (!isValidChar(c)) {
						if (start == p)
							throw new XmlParserException("Expected node name", str, p);

						var v = part(str, start, p);
						if (parent == null || parent.nodeType != Element) {
							throw new XmlParserException('Unexpected </$v>, tag is not open', str, p);
						}
						if (v != parent.nodeName)
							throw new XmlParserException("Expected </" + parent.nodeName + ">", str, p);

						state = S.IGNORE_SPACES;
						next = S.WAIT_END_RET;
						continue;
					}
				case S.COMMENT:
					if (c == '-'.code && StringTools.fastCodeAt(str, p + 1) == '-'.code
						&& StringTools.fastCodeAt(str, p + 2) == '>'.code) {
						addChild(Xml.createComment(part(str, start, p)));
						p += 2;
						state = S.BEGIN;
					}
				case S.DOCTYPE:
					if (c == '['.code)
						nbrackets++;
					else if (c == ']'.code)
						nbrackets--;
					else if (c == '>'.code && nbrackets == 0) {
						addChild(Xml.createDocType(part(str, start, p)));
						state = S.BEGIN;
					}
				case S.HEADER:
					if (c == '?'.code && StringTools.fastCodeAt(str, p + 1) == '>'.code) {
						p++;
						var str = part(str, start + 1, p - 1);
						addChild(Xml.createProcessingInstruction(str));
						state = S.BEGIN;
					}
				case S.ESCAPE:
					if (c == ';'.code) {
						var s = part(str, start, p);
						if (StringTools.fastCodeAt(s, 0) == '#'.code) {
							var c = StringTools.fastCodeAt(s, 1) == 'x'.code
								? Std.parseInt("0" + s.utf8Bytes().drop(1)) : Std.parseInt(s.utf8Bytes().drop(1));
							if (c != null)
								buf.appendChar(c);
							else if (strict)
								throw new XmlParserException("Invalid character reference: " + s, str, p);
							else
								buf.append('&$s;');
						} else if (!escapes.exists(s)) {
							if (strict)
								throw new XmlParserException("Undefined entity: " + s, str, p);
							buf.append('&$s;');
						} else {
							buf.append(Std.string(escapes.get(s)));
						}
						start = p + 1;
						state = escapeNext;
					} else if (!isValidChar(c) && c != "#".code) {
						if (strict)
							throw new XmlParserException("Invalid character in entity: "
								+ String.fromCharCode(str.utf8Bytes().codePointAt(p)), str,
								p);
						buf.appendChar("&".code);
						buf.append(part(str, start, p));
						p--;
						start = p + 1;
						state = escapeNext;
					}
			}
			++p;
		}

		if (state == S.BEGIN) {
			start = p;
			state = S.PCDATA;
		}

		if (state == S.PCDATA) {
			if (parent.nodeType == Element) {
				throw new XmlParserException("Unclosed node <" + parent.nodeName + ">", str, p);
			}
			if (p != start || nsubs == 0) {
				buf.append(part(str, start, p));
				addChild(Xml.createPCData(buf.toString()));
			}
			return p;
		}

		if (!strict && state == S.ESCAPE && escapeNext == S.PCDATA) {
			buf.appendChar("&".code);
			buf.append(part(str, start, p));
			addChild(Xml.createPCData(buf.toString()));
			return p;
		}

		throw new XmlParserException("Unexpected end", str, p);
	}

	/** The text of `str` between the byte positions `from` and `to`, empty when `to` is not after `from`. */
	static inline function part(str:String, from:Int, to:Int):String
		return to > from ? str.utf8Bytes().slice(from, to) : "";

	/** Whether the ASCII `literal`, in upper case, is at byte `from` of `str` in either case. */
	static function hasUpper(str:String, from:Int, literal:String):Bool {
		for (index in 0...literal.byteLength()) {
			var code = StringTools.fastCodeAt(str, from + index);
			if (code >= 'a'.code && code <= 'z'.code)
				code -= 32;
			if (code != literal.utf8Bytes().get(index))
				return false;
		}
		return true;
	}

	static inline function isValidChar(c:Int):Bool {
		return (c >= 'a'.code && c <= 'z'.code) || (c >= 'A'.code && c <= 'Z'.code) || (c >= '0'.code && c <= '9'.code)
			|| c == ':'.code || c == '.'.code
			|| c == '_'.code || c == '-'.code;
	}
}
