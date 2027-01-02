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
			case IconName.Select: decode("M5 3L19 11L12 13L9 20L5 3");
			case IconName.Line: decode("O5 19 2O19 5 2M6.4 17.6L17.6 6.4");
			case IconName.Rectangle: decode("M4 6L20 6L20 18L4 18L4 6");
			case IconName.Circle: decode("O12 12 8O12 12 1");
			case IconName.Arc: decode("M5 17C5 9.82 10.82 4 18 4M18 17L18 17.2");
			case IconName.Ellipse: decode("M3 12C3 8.13 7.03 5 12 5C16.97 5 21 8.13 21 12C21 15.87 16.97 19 12 19C7.03 19 3 15.87 3 12");
			case IconName.Slot: decode("M7 7L17 7C19.76 7 22 9.24 22 12C22 14.76 19.76 17 17 17L7 17C4.24 17 2 14.76 2 12C2 9.24 4.24 7 7 7");
			case IconName.Polygon: decode("M12 3L19.8 7.5L19.8 16.5L12 21L4.2 16.5L4.2 7.5L12 3");
			case IconName.Spline: decode("M4 18C4 10 12 14 12 12C12 10 20 14 20 6O4 18 1.5O20 6 1.5");
			case IconName.Conic: decode("M4 19C8 5 16 5 20 19M12 5L12 12");
			case IconName.Point: decode("O12 12 2.5M12 4L12 7M12 17L12 20M4 12L7 12M17 12L20 12");
			case IconName.Guide: decode("M4 12L7 12M10.5 12L13.5 12M17 12L20 12M12 4L12 7M12 17L12 20");
			case IconName.Project: decode("M4 5L20 5M4 19L20 19M12 8L12 16M8 12L12 16L16 12");
			case IconName.Move: decode("M12 3L12 21M3 12L21 12M9 6L12 3L15 6M9 18L12 21L15 18M6 9L3 12L6 15M18 9L21 12L18 15");
			case IconName.RemoveContour: decode("M4 6L20 6L20 18L4 18L4 6M9 9L15 15M15 9L9 15");
			case IconName.Trim: decode("M3 12L9 12M14 7L19 17M19 7L14 17");
			case IconName.Extend: decode("M4 12L15 12M11 8L15 12L11 16M20 5L20 19");
			case IconName.Split: decode("M3 12L9 12M15 12L21 12O12 12 2");
			case IconName.Fillet: decode("M5 19L5 12C5 8.13 8.13 5 12 5L19 5");
			case IconName.Chamfer: decode("M5 19L5 11L11 5L19 5");
			case IconName.Mirror: decode("M12 3L12 6M12 10L12 14M12 18L12 21M4 7L9 12L4 17L4 7M20 7L15 12L20 17L20 7");
			case IconName.Offset: decode("M4 19L4 12C4 7.58 7.58 4 12 4L19 4M10 19L10 14C10 11.79 11.79 10 14 10L19 10");
			case IconName.Pattern: decode("M3 9L7 9L7 15L3 15L3 9M10 9L14 9L14 15L10 15L10 9M17 9L21 9L21 15L17 15L17 9");
			case IconName.CircularPattern: decode("O12 4.5 2O19.5 12 2O12 19.5 2O4.5 12 2");
			case IconName.Blend: decode("M3 17L7 17C11 17 13 7 17 7L21 7M3 11L6 11M18 13L21 13");
			case IconName.Dimension: decode("M4 5L4 19M20 5L20 19M4 12L20 12M8 9L4 12L8 15M16 9L20 12L16 15");
			case IconName.Coincident: decode("O12 12 4M4 12L8 12M16 12L20 12M12 4L12 8M12 16L12 20");
			case IconName.Horizontal: decode("M4 12L20 12M4 9L4 15M20 9L20 15");
			case IconName.Vertical: decode("M12 4L12 20M9 4L15 4M9 20L15 20");
			case IconName.AutoConstrain: decode("M4 20L15 9M15 3L15 7M13 5L17 5M19 11L19 15M17 13L21 13");
			case IconName.Parallel: decode("M6 19L12 5M12 19L18 5");
			case IconName.Perpendicular: decode("M4 19L20 19M12 5L12 19M12 14L17 14L17 19");
			case IconName.Tangent: decode("M3 6L21 6O12 13 6");
			case IconName.Equal: decode("M5 9L19 9M5 15L19 15");
			case IconName.Collinear: decode("M4 20L9.5 14.5M14.5 9.5L20 4");
			case IconName.Concentric: decode("O12 12 9O12 12 4");
			case IconName.Midpoint: decode("M3 15L21 15O12 15 2.5M12 5L12 10");
			case IconName.Symmetric: decode("M12 4L12 20O6 12 2O18 12 2");
			case IconName.Fix: decode("M7 11L7 8C7 5.24 9.24 3 12 3C14.76 3 17 5.24 17 8L17 11M5 11L19 11L19 20L5 20L5 11");
			case IconName.Construction: decode("M4 20L7.5 16.5M10.25 13.75L13.75 10.25M16.5 7.5L20 4");
			case IconName.Slice: decode("M5 7L19 7L19 11M5 13L5 17L19 17M2 12L22 12");
			case IconName.Extrude: decode("M4 17L12 21L20 17L12 13L4 17M4 17L4 12M20 17L20 12M12 13L12 4M8.5 7.5L12 4L15.5 7.5");
			case IconName.Pocket: decode("M4 13L4 17L12 21L20 17L20 13M12 13L12 4M8.5 9.5L12 13L15.5 9.5");
			case IconName.Hole: decode("M4 9C4 6.79 7.58 5 12 5C16.42 5 20 6.79 20 9C20 11.21 16.42 13 12 13C7.58 13 4 11.21 4 9M4 9L4 16C4 18.21 7.58 20 12 20C16.42 20 20 18.21 20 16L20 9");
			case IconName.Plane: decode("M3 14L10 6L21 10L14 18L3 14");
			case IconName.Revolve: decode("M12 3L12 21M7 7C4.5 8.5 4.5 15.5 7 17M17 7C19.5 8.5 19.5 15.5 17 17M17 7L14 7M17 7L16.5 10");
			case IconName.Boolean: decode("M4 4L14 4L14 14L4 14L4 4M10 10L20 10L20 20L10 20L10 10");
			case IconName.Sweep: decode("M5 19C5 11 11 5 19 5M9 19C9 13 13 9 19 9M5 19L9 19M19 5L19 9");
			case IconName.Loft: decode("M5 17L12 20L19 17L12 14L5 17M8 6L12 8L16 6L12 4L8 6M5 17L8 6M19 17L16 6");
			case IconName.Shell: decode("M4 4L20 4L20 20L4 20L4 4M8 8L16 8L16 16L8 16L8 8");
			case IconName.Draft: decode("M6 4L18 4L21 20L3 20L6 4");
			case IconName.Edit: decode("M4 20L8 19L19 8L16 5L5 16L4 20M14 7L17 10");
			case IconName.Eye: decode("M2 12C4.5 7 8 5 12 5C16 5 19.5 7 22 12C19.5 17 16 19 12 19C8 19 4.5 17 2 12O12 12 3");
			case IconName.EyeOff: decode("M2 12C4.5 7 8 5 12 5C16 5 19.5 7 22 12C19.5 17 16 19 12 19C8 19 4.5 17 2 12M4 4L20 20");
			case IconName.Paste: decode("M9 4L15 4L15 7L9 7L9 4M9 5.5L6 5.5L6 20L18 20L18 5.5L15 5.5");
			case IconName.Drawing: decode("M5 3L19 3L19 21L5 21L5 3M9 7L15 7M9 11L15 11M12 15L19 15M12 15L12 21");
			case IconName.SheetMetal: decode("M4 5L10 5L10 15L20 15L20 19L6 19L6 9L4 9");
			case IconName.Export: decode("M12 15L12 3M8 7L12 3L16 7M4 14L4 20L20 20L20 14");
		};
	}

	static function settings():Path {
		var path = PathScratch.begin();
		for (index in 0...32) {
			var angle = -Float.PI / 2 + index * Float.PI / 16;
			var radius = index % 4 == 0 || index % 4 == 3 ? 8 : 10;
			var x = 12 + angle.cos() * radius, y = 12 + angle.sin() * radius;
			if (index == 0) path.moveTo(x, y);
			else path.lineTo(x, y);
		}
		path.close();
		circle(path, 12.0, 12.0, 3.0);
		return PathScratch.finish();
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
		var path = PathScratch.begin();
		var cursor = TextCursor(spec);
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
		return PathScratch.finish();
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
