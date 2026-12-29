package haxeon.platform.event;

import haxeon.platform.BindingError;
import haxeon.platform.resource.Resource;
import haxeon.platform.system.ClipboardImage;
import nativekit.ffi.NativeKit;

/** Validates and decodes byte-oriented NativeKit event payloads. */
internal class EventBytes {
	public static function requireSize(data:std.bytes.Bytes, size:Int):Void
		if (data.length != size) throw BindingError.invalidData("EventBytes.requireSize",
			"NativeKit event payload has an invalid size");

	public static function requireMinimumSize(data:std.bytes.Bytes, size:Int):Void
		if (size < 0 || data.length < size) throw BindingError.invalidData("EventBytes.requireMinimumSize",
			"NativeKit event payload is truncated");

	public static function readU32(data:std.bytes.Bytes, offset:Int):Int {
		if (offset < 0 || offset > data.length - 4)
			throw BindingError.invalidData("EventBytes.readU32", "NativeKit event payload has a truncated integer");
		return data.get(offset) | data.get(offset + 1) << 8 | data.get(offset + 2) << 16 | data.get(offset + 3) << 24;
	}

	public static function decodeClipboardFiles(data:std.bytes.Bytes, expectedCount:Int):Array<String>
		return decodePackedStrings(data, expectedCount, 8);

	public static function decodeClipboardImage(data:std.bytes.Bytes):Null<ClipboardImage> {
		if (data.length == 0) return null;
		requireMinimumSize(data, 16);
		var width = readU32(data, 0),
			height = readU32(data, 4),
			offset = readU32(data, 8),
			size = readU32(data, 12);
		if (width <= 0 || height <= 0 || offset < 16 || size <= 0 || offset > data.length - size
			|| size != width * height * 4) {
			throw BindingError.invalidData("EventBytes.decodeClipboardImage",
				"NativeKit clipboard image payload has an invalid header");
		}
		return ClipboardImage(width, height, data.sub(offset, size));
	}

	public static function decodeDropItems(data:std.bytes.Bytes, expectedCount:Int):Array<String>
		return decodePackedStrings(data, expectedCount, 16);

	public static function decodeResourceList(data:std.bytes.Bytes, listOffset:Int):{
		accepted:Bool,
		items:Array<Resource>
	} {
		if (listOffset < 0 || listOffset > data.length - 16) {
			throw BindingError.invalidData("EventBytes.decodeResourceList",
				"NativeKit resource payload has an invalid list offset");
		}
		var accepted = readU32(data, listOffset) != 0;
		var count = readU32(data, listOffset + 4),
			items = readU32(data, listOffset + 8),
			strings = readU32(data, listOffset + 12);
		if (items < listOffset + 16 || strings < items || strings > data.length
			|| count > ((strings - items) / 16).toInt()) {
			throw BindingError.invalidData("EventBytes.decodeResourceList",
				"NativeKit resource payload has an invalid table");
		}
		var values:Array<Resource> = [];
		for (index in 0...count) {
			var base = items + index * 16;
			var uri = readOptionalString(data, readU32(data, base + 4), strings);
			if (uri == null || uri.isEmpty()) {
				throw BindingError.invalidData("EventBytes.decodeResourceList",
					"NativeKit resource payload has an invalid URI");
			}
			values.push(Resource(uri,
				readOptionalString(data, readU32(data, base + 8), strings),
				readOptionalString(data, readU32(data, base + 12), strings),
				NativeKit.__hxi_flags_from_native_nk_resource_flags(readU32(data, base))));
		}
		return {accepted: accepted, items: values};
	}

	public static function readOptionalString(data:std.bytes.Bytes, offset:Int, minimum:Int):Null<String> {
		if (offset == 0) return null;
		return requireString(data, offset, minimum);
	}

	public static function readUtf8Slice(data:std.bytes.Bytes, offset:Int, length:Int, minimum:Int):Null<String> {
		if (length == 0) {
			if (offset != 0) {
				throw BindingError.invalidData("EventBytes.readUtf8Slice",
					"NativeKit event payload has an invalid empty string offset");
			}
			return null;
		}
		if (offset < minimum || length < 0 || offset > data.length - length) {
			throw BindingError.invalidData("EventBytes.readUtf8Slice",
				"NativeKit event payload has an invalid string range");
		}
		var cursor = offset, end = offset + length;
		while (cursor < end) {
			var first = data.get(cursor++);
			if (first < 0x80) continue;
			if (first >= 0xc2 && first <= 0xdf) {
				continuation(data, cursor, end);
				cursor++;
			} else if (first >= 0xe0 && first <= 0xef) {
				continuation(data, cursor, end);
				continuation(data, cursor + 1, end);
				var second = data.get(cursor);
				if ((first == 0xe0 && second < 0xa0) || (first == 0xed && second >= 0xa0)) invalidUtf8();
				cursor += 2;
			} else if (first >= 0xf0 && first <= 0xf4) {
				continuation(data, cursor, end);
				continuation(data, cursor + 1, end);
				continuation(data, cursor + 2, end);
				var second = data.get(cursor);
				if ((first == 0xf0 && second < 0x90) || (first == 0xf4 && second >= 0x90)) invalidUtf8();
				cursor += 3;
			} else {
				invalidUtf8();
			}
		}
		return data.getString(offset, length);
	}

	static function continuation(data:std.bytes.Bytes, offset:Int, end:Int):Void
		if (offset >= end || data.get(offset) < 0x80 || data.get(offset) > 0xbf) invalidUtf8();

	@:noReturn
	static function invalidUtf8():Void
		throw BindingError.invalidData("EventBytes.invalidUtf8", "NativeKit event payload contains invalid UTF-8");

	static function decodePackedStrings(data:std.bytes.Bytes, expectedCount:Int, headerSize:Int):Array<String> {
		requireMinimumSize(data, headerSize);
		var count = readU32(data, headerSize == 8 ? 0 : 8);
		var strings = readU32(data, headerSize == 8 ? 4 : 12);
		if (count != expectedCount || strings < headerSize || strings > data.length) {
			throw BindingError.invalidData("EventBytes.decodePackedStrings",
				"NativeKit packed event payload has an invalid header");
		}
		var values:Array<String> = [], cursor = strings;
		for (_ in 0...count) {
			var end = cursor;
			while (end < data.length && data.get(end) != 0) end++;
			if (end >= data.length) {
				throw BindingError.invalidData("EventBytes.decodePackedStrings",
					"NativeKit event payload has an unterminated string");
			}
			values.push(data.getString(cursor, end - cursor));
			cursor = end + 1;
		}
		return values;
	}

	static function requireString(data:std.bytes.Bytes, offset:Int, minimum:Int):String {
		if (offset < minimum || offset >= data.length) {
			throw BindingError.invalidData("EventBytes.requireString",
				"NativeKit event payload has an invalid string offset");
		}
		var end = offset;
		while (end < data.length && data.get(end) != 0) end++;
		if (end >= data.length) {
			throw BindingError.invalidData("EventBytes.requireString",
				"NativeKit event payload has an unterminated string");
		}
		return data.getString(offset, end - offset);
	}
}
