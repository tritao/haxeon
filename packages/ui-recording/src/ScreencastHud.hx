package haxeon.ui.recording;

import std.bytes.Bytes;

private struct RasterTarget {
	public final canvas:Bytes;
	public final width:Int;
	public final height:Int;
}

private struct RoundedRect {
	public final x:Int;
	public final y:Int;
	public final w:Int;
	public final h:Int;
	public final r:Int;
}

private struct RgbaColor {
	public final r:Int;
	public final g:Int;
	public final b:Int;
	public final alpha:Float;
}

/**
 * Software RGBA rasterizer for a Screencast Keys HUD pill drawn directly onto video frames
 * during keyboard shortcuts and text typing. Uses a self-contained 5x7 ASCII bitmap font so rendering is
 * deterministic and independent of host fonts across headless GPU runs.
 */
class ScreencastHud {
	/** Width of one bitmap glyph cell in unscaled pixels. */
	public static inline final GLYPH_W:Int = 5;

	/** Height of one bitmap glyph cell in unscaled pixels. */
	public static inline final GLYPH_H:Int = 7;

	/** Maximum sanitized text length rendered inside the pill before ellipsis truncation. */
	public static inline final MAX_TEXT_CHARS:Int = 40;

	/** Computes the pill width and height in pixels for `kind` and `rawText` at `pixelScale`. */
	public static function measure(pixelScale:Float, kind:String, rawText:String):{width:Int, height:Int} {
		final text = truncate(asciiSanitize(rawText), MAX_TEXT_CHARS);
		if (text == "") return {width: 0, height: 0};
		final scale = Math.max(1.0, Math.round(3.0 * pixelScale)).toInt();
		final charStep = (GLYPH_W + 1) * scale;
		final glyphH = GLYPH_H * scale;
		final dotRadius = Math.max(2.0, Math.round(3.0 * pixelScale)).toInt();
		final dotGap = Math.round(8.0 * pixelScale);
		final badgeText = kind == "type" ? "TYPE " : "";
		final fullBytes = Bytes.ofString(badgeText + text);
		final textW = fullBytes.length * charStep - scale;
		final padX = Math.round(14.0 * pixelScale);
		final padY = Math.round(8.0 * pixelScale);
		return {
			width: padX * 2 + dotRadius * 2 + dotGap + textW,
			height: padY * 2 + glyphH
		};
	}

	/** Draws a centered pill near the bottom quiet zone above the status bar onto a tightly packed RGBA8 buffer. */
	public static function draw(canvas:Bytes, width:Int, height:Int, pixelScale:Float, kind:String,
			rawText:String):Void {
		final text = truncate(asciiSanitize(rawText), MAX_TEXT_CHARS);
		if (text == "") return;

		final scale = Math.max(1.0, Math.round(3.0 * pixelScale)).toInt();
		final charStep = (GLYPH_W + 1) * scale;
		final glyphH = GLYPH_H * scale;
		final dotRadius = Math.max(2.0, Math.round(3.0 * pixelScale)).toInt();
		final dotGap = Math.round(8.0 * pixelScale);
		final badgeText = kind == "type" ? "TYPE " : "";
		final fullText = badgeText + text;
		final fullBytes = Bytes.ofString(fullText);
		final textW = fullBytes.length * charStep - scale;
		final padX = Math.round(14.0 * pixelScale);
		final padY = Math.round(8.0 * pixelScale);
		final pillW = padX * 2 + dotRadius * 2 + dotGap + textW;
		final pillH = padY * 2 + glyphH;
		final radius = Math.floor(pillH * 0.45);
		final bottomMargin = Math.round(112.0 * pixelScale);

		final x0 = Math.floor((width - pillW) * 0.5);
		final y0 = height - bottomMargin - pillH;
		if (y0 < 4 || x0 < 4 || x0 + pillW >= width - 4) return;

		final target = RasterTarget(canvas, width, height);
		final pill = RoundedRect(x0, y0, pillW, pillH, radius);
		final shadow = RoundedRect(x0, y0 + Math.round(2.0 * pixelScale), pillW, pillH, radius);

		// Subtle drop shadow + dark translucent pill fill + crisp hairline border.
		fillRoundedRect(target, shadow, RgbaColor(0, 0, 0, 0.32));
		fillRoundedRect(target, pill, RgbaColor(16, 20, 28, 0.90));
		strokeRoundedRect(target, pill,
			RgbaColor(kind == "type" ? 52 : 96, kind == "type" ? 211 : 165, kind == "type" ? 153 : 250, 0.72),
			Math.max(1.0, pixelScale));

		// Accent dot inside left edge (green for typing, blue for shortcuts).
		final dotCx = x0 + padX + dotRadius;
		final dotCy = y0 + (pillH >> 1);
		final dotColor = RgbaColor(kind == "type" ? 34 : 59, kind == "type" ? 197 : 130,
			kind == "type" ? 94 : 246, 0.98);
		fillCircle(target, dotCx, dotCy, dotRadius, dotColor);

		// Draw muted prefix ("TYPE ") + crisp white text.
		final textX = dotCx + dotRadius + dotGap;
		final textY = y0 + padY;
		final badgeByteLen = badgeText.byteLength();
		final prefixColor = RgbaColor(148, 163, 184, 1.0);
		final bodyColor = RgbaColor(248, 250, 252, 1.0);
		for (i in 0...fullBytes.length) {
			final color = i < badgeByteLen ? prefixColor : bodyColor;
			drawGlyph(target, fullBytes.get(i), textX + i * charStep, textY, scale, color);
		}
	}

	static function asciiSanitize(input:String):String {
		final trimmed = input.trim();
		if (trimmed == "") return "";
		final chars:Array<String> = [];
		for (code in trimmed.codePoints()) {
			if (code >= 32 && code <= 126) chars.push(String.fromCharCode(code));
			else if (code == 0x2190) chars.push("Left");
			else if (code == 0x2192) chars.push("Right");
			else if (code == 0x2191) chars.push("Up");
			else if (code == 0x2193) chars.push("Down");
			else if (code == 0x00D7) chars.push("x");
			else if (code == 0x00B7) chars.push("-");
			else chars.push("?");
		}
		return chars.join("");
	}

	static function truncate(text:String, maxLen:Int):String {
		final bytes = Bytes.ofString(text);
		if (bytes.length <= maxLen) return text;
		return bytes.sub(0, maxLen - 3).toString() + "...";
	}

	static function fillRoundedRect(target:RasterTarget, rect:RoundedRect, color:RgbaColor):Void {
		final x1 = rect.x + rect.w;
		final y1 = rect.y + rect.h;
		final rr = Math.min(rect.r, Math.min(rect.w, rect.h) * 0.5);
		for (y in rect.y...y1) {
			if (y < 0 || y >= target.height) continue;
			for (x in rect.x...x1) {
				if (x < 0 || x >= target.width) continue;
				final d = roundedRectSdf(x + 0.5 - rect.x, y + 0.5 - rect.y, rect.w, rect.h, rr);
				if (d <= 0.5) {
					final cov = d <= -0.5 ? 1.0 : (0.5 - d);
					blendPixel(target, x, y, color, color.alpha * cov);
				}
			}
		}
	}

	static function strokeRoundedRect(target:RasterTarget, rect:RoundedRect, color:RgbaColor,
			thickness:Float):Void {
		final x1 = rect.x + rect.w;
		final y1 = rect.y + rect.h;
		final rr = Math.min(rect.r, Math.min(rect.w, rect.h) * 0.5);
		for (y in rect.y...y1) {
			if (y < 0 || y >= target.height) continue;
			for (x in rect.x...x1) {
				if (x < 0 || x >= target.width) continue;
				final d = Math.abs(roundedRectSdf(x + 0.5 - rect.x, y + 0.5 - rect.y, rect.w, rect.h, rr)
					+ thickness * 0.5);
				if (d <= thickness) {
					final cov = 1.0 - d / thickness;
					blendPixel(target, x, y, color, color.alpha * cov);
				}
			}
		}
	}

	static inline function roundedRectSdf(px:Float, py:Float, w:Float, h:Float, r:Float):Float {
		final hw = w * 0.5;
		final hh = h * 0.5;
		final qx = Math.abs(px - hw) - (hw - r);
		final qy = Math.abs(py - hh) - (hh - r);
		final ox = qx > 0.0 ? qx : 0.0;
		final oy = qy > 0.0 ? qy : 0.0;
		final inside = Math.min(Math.max(qx, qy), 0.0);
		return Math.sqrt(ox * ox + oy * oy) + inside - r;
	}

	static function fillCircle(target:RasterTarget, cx:Int, cy:Int, r:Int, color:RgbaColor):Void {
		for (y in (cy - r - 1)...(cy + r + 2)) {
			if (y < 0 || y >= target.height) continue;
			final dy = y - cy;
			for (x in (cx - r - 1)...(cx + r + 2)) {
				if (x < 0 || x >= target.width) continue;
				final dx = x - cx;
				final dist = Math.sqrt(dx * dx + dy * dy);
				if (dist <= r + 0.5) {
					final cov = dist <= r - 0.5 ? 1.0 : (r + 0.5 - dist);
					blendPixel(target, x, y, color, color.alpha * cov);
				}
			}
		}
	}

	static inline function blendPixel(target:RasterTarget, x:Int, y:Int, color:RgbaColor,
			alpha:Float):Void {
		final o = (y * target.width + x) * 4;
		final inv = 1.0 - alpha;
		target.canvas.set(o, Math.round(target.canvas.get(o) * inv + color.r * alpha));
		target.canvas.set(o + 1, Math.round(target.canvas.get(o + 1) * inv + color.g * alpha));
		target.canvas.set(o + 2, Math.round(target.canvas.get(o + 2) * inv + color.b * alpha));
		target.canvas.set(o + 3, 255);
	}

	static function drawGlyph(target:RasterTarget, code:Int, gx:Int, gy:Int, scale:Int,
			color:RgbaColor):Void {
		final rows = glyphRows(code);
		if (rows == null) return;
		for (row in 0...GLYPH_H) {
			final bits = rows[row];
			if (bits == 0) continue;
			for (col in 0...GLYPH_W) {
				if ((bits & (1 << (GLYPH_W - 1 - col))) == 0) continue;
				final px0 = gx + col * scale;
				final py0 = gy + row * scale;
				for (dy in 0...scale) {
					final y = py0 + dy;
					if (y < 0 || y >= target.height) continue;
					for (dx in 0...scale) {
						final x = px0 + dx;
						if (x < 0 || x >= target.width) continue;
						final o = (y * target.width + x) * 4;
						target.canvas.set(o, color.r);
						target.canvas.set(o + 1, color.g);
						target.canvas.set(o + 2, color.b);
						target.canvas.set(o + 3, 255);
					}
				}
			}
		}
	}

	// Standard compact 5x7 bitmap font (each Int is a 5-bit row, MSB on the left).
	static function glyphRows(code:Int):Null<Array<Int>> return switch code {
		case 32: null; // ' '
		case 33: [0x04, 0x04, 0x04, 0x04, 0x04, 0x00, 0x04]; // '!'
		case 34: [0x0A, 0x0A, 0x0A, 0x00, 0x00, 0x00, 0x00]; // '"'
		case 35: [0x0A, 0x0A, 0x1F, 0x0A, 0x1F, 0x0A, 0x0A]; // '#'
		case 36: [0x04, 0x0F, 0x14, 0x0E, 0x05, 0x1E, 0x04]; // '$'
		case 37: [0x18, 0x19, 0x02, 0x04, 0x08, 0x13, 0x03]; // '%'
		case 38: [0x0C, 0x12, 0x14, 0x08, 0x15, 0x12, 0x0D]; // '&'
		case 39: [0x04, 0x04, 0x08, 0x00, 0x00, 0x00, 0x00]; // '\''
		case 40: [0x02, 0x04, 0x08, 0x08, 0x08, 0x04, 0x02]; // '('
		case 41: [0x08, 0x04, 0x02, 0x02, 0x02, 0x04, 0x08]; // ')'
		case 42: [0x00, 0x04, 0x15, 0x0E, 0x15, 0x04, 0x00]; // '*'
		case 43: [0x00, 0x04, 0x04, 0x1F, 0x04, 0x04, 0x00]; // '+'
		case 44: [0x00, 0x00, 0x00, 0x00, 0x04, 0x04, 0x08]; // ','
		case 45: [0x00, 0x00, 0x00, 0x1F, 0x00, 0x00, 0x00]; // '-'
		case 46: [0x00, 0x00, 0x00, 0x00, 0x00, 0x0C, 0x0C]; // '.'
		case 47: [0x00, 0x01, 0x02, 0x04, 0x08, 0x10, 0x00]; // '/'
		case 48: [0x0E, 0x11, 0x13, 0x15, 0x19, 0x11, 0x0E]; // '0'
		case 49: [0x04, 0x0C, 0x04, 0x04, 0x04, 0x04, 0x0E]; // '1'
		case 50: [0x0E, 0x11, 0x01, 0x02, 0x04, 0x08, 0x1F]; // '2'
		case 51: [0x1F, 0x02, 0x04, 0x02, 0x01, 0x11, 0x0E]; // '3'
		case 52: [0x02, 0x06, 0x0A, 0x12, 0x1F, 0x02, 0x02]; // '4'
		case 53: [0x1F, 0x10, 0x1E, 0x01, 0x01, 0x11, 0x0E]; // '5'
		case 54: [0x06, 0x08, 0x10, 0x1E, 0x11, 0x11, 0x0E]; // '6'
		case 55: [0x1F, 0x01, 0x02, 0x04, 0x08, 0x08, 0x08]; // '7'
		case 56: [0x0E, 0x11, 0x11, 0x0E, 0x11, 0x11, 0x0E]; // '8'
		case 57: [0x0E, 0x11, 0x11, 0x0F, 0x01, 0x02, 0x0C]; // '9'
		case 58: [0x00, 0x0C, 0x0C, 0x00, 0x0C, 0x0C, 0x00]; // ':'
		case 59: [0x00, 0x0C, 0x0C, 0x00, 0x0C, 0x04, 0x08]; // ';'
		case 60: [0x02, 0x04, 0x08, 0x10, 0x08, 0x04, 0x02]; // '<'
		case 61: [0x00, 0x00, 0x1F, 0x00, 0x1F, 0x00, 0x00]; // '='
		case 62: [0x08, 0x04, 0x02, 0x01, 0x02, 0x04, 0x08]; // '>'
		case 63: [0x0E, 0x11, 0x01, 0x02, 0x04, 0x00, 0x04]; // '?'
		case 64: [0x0E, 0x11, 0x01, 0x0D, 0x15, 0x15, 0x0E]; // '@'
		case 65: [0x0E, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11]; // 'A'
		case 66: [0x1E, 0x11, 0x11, 0x1E, 0x11, 0x11, 0x1E]; // 'B'
		case 67: [0x0E, 0x11, 0x10, 0x10, 0x10, 0x11, 0x0E]; // 'C'
		case 68: [0x1C, 0x12, 0x11, 0x11, 0x11, 0x12, 0x1C]; // 'D'
		case 69: [0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x1F]; // 'E'
		case 70: [0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x10]; // 'F'
		case 71: [0x0E, 0x11, 0x10, 0x17, 0x11, 0x11, 0x0F]; // 'G'
		case 72: [0x11, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11]; // 'H'
		case 73: [0x0E, 0x04, 0x04, 0x04, 0x04, 0x04, 0x0E]; // 'I'
		case 74: [0x07, 0x02, 0x02, 0x02, 0x02, 0x12, 0x0C]; // 'J'
		case 75: [0x11, 0x12, 0x14, 0x18, 0x14, 0x12, 0x11]; // 'K'
		case 76: [0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x1F]; // 'L'
		case 77: [0x11, 0x1B, 0x15, 0x15, 0x11, 0x11, 0x11]; // 'M'
		case 78: [0x11, 0x11, 0x19, 0x15, 0x13, 0x11, 0x11]; // 'N'
		case 79: [0x0E, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E]; // 'O'
		case 80: [0x1E, 0x11, 0x11, 0x1E, 0x10, 0x10, 0x10]; // 'P'
		case 81: [0x0E, 0x11, 0x11, 0x11, 0x15, 0x12, 0x0D]; // 'Q'
		case 82: [0x1E, 0x11, 0x11, 0x1E, 0x14, 0x12, 0x11]; // 'R'
		case 83: [0x0F, 0x10, 0x10, 0x0E, 0x01, 0x01, 0x1E]; // 'S'
		case 84: [0x1F, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04]; // 'T'
		case 85: [0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E]; // 'U'
		case 86: [0x11, 0x11, 0x11, 0x11, 0x11, 0x0A, 0x04]; // 'V'
		case 87: [0x11, 0x11, 0x11, 0x15, 0x15, 0x1B, 0x11]; // 'W'
		case 88: [0x11, 0x11, 0x0A, 0x04, 0x0A, 0x11, 0x11]; // 'X'
		case 89: [0x11, 0x11, 0x11, 0x0A, 0x04, 0x04, 0x04]; // 'Y'
		case 90: [0x1F, 0x01, 0x02, 0x04, 0x08, 0x10, 0x1F]; // 'Z'
		case 91: [0x0E, 0x08, 0x08, 0x08, 0x08, 0x08, 0x0E]; // '['
		case 92: [0x00, 0x10, 0x08, 0x04, 0x02, 0x01, 0x00]; // '\\'
		case 93: [0x0E, 0x02, 0x02, 0x02, 0x02, 0x02, 0x0E]; // ']'
		case 94: [0x04, 0x0A, 0x11, 0x00, 0x00, 0x00, 0x00]; // '^'
		case 95: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x1F]; // '_'
		case 97: [0x00, 0x00, 0x0E, 0x01, 0x0F, 0x11, 0x0F]; // 'a'
		case 98: [0x10, 0x10, 0x16, 0x19, 0x11, 0x11, 0x1E]; // 'b'
		case 99: [0x00, 0x00, 0x0E, 0x10, 0x10, 0x11, 0x0E]; // 'c'
		case 100: [0x01, 0x01, 0x0D, 0x13, 0x11, 0x11, 0x0F]; // 'd'
		case 101: [0x00, 0x00, 0x0E, 0x11, 0x1F, 0x10, 0x0E]; // 'e'
		case 102: [0x06, 0x09, 0x08, 0x1C, 0x08, 0x08, 0x08]; // 'f'
		case 103: [0x00, 0x0F, 0x11, 0x11, 0x0F, 0x01, 0x0E]; // 'g'
		case 104: [0x10, 0x10, 0x16, 0x19, 0x11, 0x11, 0x11]; // 'h'
		case 105: [0x04, 0x00, 0x0C, 0x04, 0x04, 0x04, 0x0E]; // 'i'
		case 106: [0x02, 0x00, 0x06, 0x02, 0x02, 0x12, 0x0C]; // 'j'
		case 107: [0x10, 0x10, 0x12, 0x14, 0x18, 0x14, 0x12]; // 'k'
		case 108: [0x0C, 0x04, 0x04, 0x04, 0x04, 0x04, 0x0E]; // 'l'
		case 109: [0x00, 0x00, 0x1A, 0x15, 0x15, 0x11, 0x11]; // 'm'
		case 110: [0x00, 0x00, 0x16, 0x19, 0x11, 0x11, 0x11]; // 'n'
		case 111: [0x00, 0x00, 0x0E, 0x11, 0x11, 0x11, 0x0E]; // 'o'
		case 112: [0x00, 0x00, 0x1E, 0x11, 0x1E, 0x10, 0x10]; // 'p'
		case 113: [0x00, 0x00, 0x0D, 0x13, 0x0F, 0x01, 0x01]; // 'q'
		case 114: [0x00, 0x00, 0x16, 0x19, 0x10, 0x10, 0x10]; // 'r'
		case 115: [0x00, 0x00, 0x0E, 0x10, 0x0E, 0x01, 0x1E]; // 's'
		case 116: [0x08, 0x08, 0x1C, 0x08, 0x08, 0x09, 0x06]; // 't'
		case 117: [0x00, 0x00, 0x11, 0x11, 0x11, 0x13, 0x0D]; // 'u'
		case 118: [0x00, 0x00, 0x11, 0x11, 0x11, 0x0A, 0x04]; // 'v'
		case 119: [0x00, 0x00, 0x11, 0x11, 0x15, 0x15, 0x0A]; // 'w'
		case 120: [0x00, 0x00, 0x11, 0x0A, 0x04, 0x0A, 0x11]; // 'x'
		case 121: [0x00, 0x00, 0x11, 0x11, 0x0F, 0x01, 0x0E]; // 'y'
		case 122: [0x00, 0x00, 0x1F, 0x02, 0x04, 0x08, 0x1F]; // 'z'
		case 123: [0x02, 0x04, 0x04, 0x08, 0x04, 0x04, 0x02]; // '{'
		case 124: [0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04]; // '|'
		case 125: [0x08, 0x04, 0x04, 0x02, 0x04, 0x04, 0x08]; // '}'
		case 126: [0x00, 0x00, 0x08, 0x15, 0x02, 0x00, 0x00]; // '~'
		default: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00];
	};
}
