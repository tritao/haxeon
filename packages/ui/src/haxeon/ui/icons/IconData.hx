package haxeon.ui.icons;

import haxeon.ui.Path;
import std.text.TextCursor;

/** Generated 24×24 vector paths derived from the vendored Lucide SVG assets. */
class IconData {
	/** The path of icon `name`, on a 24 by 24 grid, stroked rather than filled. */
	public static function build(name:IconName):Path {
		return switch name {
			case IconName.Settings: settings();
			case IconName.ArrowUp: decode("M12 19L12 5M5 12L12 5L19 12");
			case IconName.ArrowDown: decode("M12 5L12 19M5 12L12 19L19 12");
			case IconName.ArrowLeft: decode("M19 12L5 12M12 5L5 12L12 19");
			case IconName.ArrowRight: decode("M5 12L19 12M12 5L19 12L12 19");
			case IconName.NewFolder: decode("M20 11L20 7L10 7L8 4L3 4L3 20L12 20M15 17L23 17M19 13L19 21");
			case IconName.CollapseAll: decode("M8 3L21 3L21 16M3 8L16 8L16 21L3 21L3 8M6 14L13 14");
			case IconName.WindowMinimize: decode("M5 12L19 12");
			case IconName.WindowMaximize: decode("M5 5L19 5L19 19L5 19L5 5");
			case IconName.WindowRestore: decode("M8 8L8 4L20 4L20 16L16 16M4 8L16 8L16 20L4 20L4 8");
			case IconName.Check: decode("M4 12L9 17L20 6");
			case IconName.Remote: decode("M15 3L21 9L15 15M9 9L3 15L9 21");
			case IconName.Bell: decode("M18 8C18 4.69 15.31 2 12 2C8.69 2 6 4.69 6 8C6 15 3 15 3 17L21 17C21 15 18 15 18 8M10 21C11 22.33 13 22.33 14 21");
			case IconName.AlertTriangle: decode("M12 3L22 21L2 21L12 3M12 9L12 14M12 17L12 17.2");
			case IconName.ErrorCircle: decode("O12 12 10M8 8L16 16M16 8L8 16");
			case IconName.InfoCircle: decode("O12 12 10M12 11L12 17M12 7L12 7.2");
			case IconName.Search: decode("M21 21L16.66 16.66O11 11 8");
			case IconName.Close: decode("M18 6L6 18M6 6L18 18");
			case IconName.Sun: decode("O12 12 4M12 2L12 4M12 20L12 22M4.93 4.93L6.34 6.34M17.66 17.66L19.07 19.07M2 12L4 12M20 12L22 12M4.93 19.07L6.34 17.66M17.66 6.34L19.07 4.93");
			case IconName.Moon: decode("M21 12.79C18.7 14.05 15.9 13.95 13.72 12.35C11.54 10.75 10.45 8.14 10.9 5.55C11.08 4.5 11.45 3.5 12 2.62C7.15 2.8 3.25 6.78 3.25 11.68C3.25 16.7 7.32 20.77 12.34 20.77C16 20.77 19.3 18.57 20.72 15.2C21.05 14.42 21.15 13.6 21 12.79");
			case IconName.Inspect: decode("M9 3L5 3L5 7M15 3L19 3L19 7M9 21L5 21L5 17M15 21L19 21L19 17M12 8L12 16M8 12L16 12");
			case IconName.Hierarchy: decode("M12 4L12 9M5 9L19 9M5 9L5 13M12 9L12 13M19 9L19 13M2 13L8 13L8 19L2 19L2 13M9 13L15 13L15 19L9 19L9 13M16 13L22 13L22 19L16 19L16 13");
			case IconName.Building: decode("M3 21L3 8L12 3L21 8L21 21M2 21L22 21M8 21L8 12L16 12L16 21M6 9L6 10M12 7L12 9M18 9L18 10");
			case IconName.Grid: decode("M3 3L10 3L10 10L3 10L3 3M14 3L21 3L21 10L14 10L14 3M3 14L10 14L10 21L3 21L3 14M14 14L21 14L21 21L14 21L14 14");
			case IconName.Cube: decode("M12 3L21 8L21 17L12 22L3 17L3 8L12 3M3 8L12 13L21 8M12 13L12 22M12 3L12 13");
			case IconName.Sliders: decode("M4 6L20 6M4 12L20 12M4 18L20 18M9 3L9 9M15 9L15 15M7 15L7 21");
			case IconName.Radar: decode("M12 12L19 5M12 12L21 12M12 12L12 3M5.64 5.64C2.13 9.15 2.13 14.85 5.64 18.36M18.36 5.64C21.87 9.15 21.87 14.85 18.36 18.36M8.46 8.46C6.51 10.41 6.51 13.59 8.46 15.54M12 12L12 12.1");
			case IconName.Terminal: decode("M3 4L21 4L21 20L3 20L3 4M7 9L10 12L7 15M12 15L17 15");
			case IconName.Activity: decode("M3 12L7 12L10 5L14 19L17 12L21 12");
			case IconName.Magnet: decode("M4 4L4 13C4 18 7.5 21 12 21C16.5 21 20 18 20 13L20 4L15 4L15 13C15 15 13.8 16 12 16C10.2 16 9 15 9 13L9 4L4 4M4 8L9 8M15 8L20 8");
			case IconName.Play: decode("M7 4L19 12L7 20L7 4");
			case IconName.Pause: decode("M8 5L8 19M16 5L16 19");
			case IconName.StepForward: decode("M6 4L16 12L6 20L6 4M19 5L19 19");
			case IconName.Reset: decode("M4 5L4 10L9 10M4 10C6 6 9 4 13 4C18 4 21 8 21 12C21 17 17 20 12 20C9 20 6 18 5 15");
			case IconName.Stop: decode("M6 6L18 6L18 18L6 18L6 6");
			case IconName.ChevronDown: decode("M6 9L12 15L18 9");
			case IconName.ChevronRight: decode("M9 6L15 12L9 18");
			case IconName.ChevronUp: decode("M6 15L12 9L18 15");
			case IconName.Plus: decode("M12 5L12 19M5 12L19 12");
			case IconName.Copy: decode("M8 8L19 8L19 19L8 19L8 8M5 15L5 5L15 5");
			case IconName.Trash: decode("M4 7L20 7M9 7L9 4L15 4L15 7M6 7L7 20L17 20L18 7M10 10L10 17M14 10L14 17");
			case IconName.NewFile: decode("M13 3L5 3L5 21L19 21L19 9L13 3L13 9L19 9M12 13L12 19M9 16L15 16");
			case IconName.FolderClosed: decode("M3 7L3 5L10 5L12 7L21 7L21 20L3 20L3 7");
			case IconName.FolderOpen: decode("M3 7L3 5L10 5L12 7L21 7L21 10M3 11L22 11L19 20L5 20L3 11");
			case IconName.Save: decode("M4 3L18 3L21 6L21 21L3 21L3 3L4 3M7 3L7 9L17 9L17 3M7 21L7 14L17 14L17 21");
			case IconName.Undo: decode("M9 7L4 12L9 17M4 12L14 12C18 12 20 14 20 18");
			case IconName.Redo: decode("M15 7L20 12L15 17M20 12L10 12C6 12 4 14 4 18");
			case IconName.MoreVertical: decode("O12 5 1O12 12 1O12 19 1");
		};
	}

	static function settings():Path {
		var path = new PathBuilder();
		for (index in 0...32) {
			var angle = -Float.PI / 2 + index * Float.PI / 16;
			var radius = index % 4 == 0 || index % 4 == 3 ? 8 : 10;
			var x = 12 + angle.cos() * radius, y = 12 + angle.sin() * radius;
			if (index == 0) path.moveTo(x, y);
			else path.lineTo(x, y);
		}
		path.close();
		circle(path, 12.0, 12.0, 3.0);
		return path.build();
	}

	static function circle(path:PathBuilder, cx:Float, cy:Float, r:Float):Void {
		var k = r * 0.55228475;
		path.moveTo(cx + r, cy)
			.cubicTo(cx + r, cy + k, cx + k, cy + r, cx, cy + r)
			.cubicTo(cx - k, cy + r, cx - r, cy + k, cx - r, cy)
			.cubicTo(cx - r, cy - k, cx - k, cy - r, cx, cy - r)
			.cubicTo(cx + k, cy - r, cx + r, cy - k, cx + r, cy);
	}

	static function decode(spec:String):Path {
		var path = new PathBuilder();
		var cursor = new TextCursor(spec);
		while (!cursor.atEnd()) {
			var op = cursor.advance();
			if (op == 77) {
				// 'M'
				var x = readNum(cursor), y = readNum(cursor);
				path.moveTo(x, y);
			} else if (op == 76) {
				// 'L'
				var x = readNum(cursor), y = readNum(cursor);
				path.lineTo(x, y);
			} else if (op == 67) {
				// 'C'
				var x1 = readNum(cursor), y1 = readNum(cursor);
				var x2 = readNum(cursor), y2 = readNum(cursor);
				var x = readNum(cursor), y = readNum(cursor);
				path.cubicTo(x1, y1, x2, y2, x, y);
			} else if (op == 79) {
				// 'O' (circle: cx cy r)
				var cx = readNum(cursor), cy = readNum(cursor), r = readNum(cursor);
				circle(path, cx, cy, r);
			}
		}
		return path.build();
	}

	static function readNum(cursor:TextCursor):Float {
		cursor.skipWhile(c -> c == 32);
		var value = 0.0;
		var frac = 0.0;
		var div = 1.0;
		var inFrac = false;
		while (!cursor.atEnd()) {
			var c = cursor.peek();
			if (c >= 48 && c <= 57) {
				cursor.advance();
				var digit = c - 48;
				if (inFrac) {
					div *= 10.0;
					frac += digit / div;
				} else {
					value = value * 10.0 + digit;
				}
			} else if (c == 46 && !inFrac) {
				cursor.advance();
				inFrac = true;
			} else {
				break;
			}
		}
		return value + frac;
	}
}
