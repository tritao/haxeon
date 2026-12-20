package haxeon.ui.core;

import haxeon.ui.core.UiEvent;

/** A normalized key/modifier chord used by application commands. */
struct Shortcut implements Hashable {
	/** The key; never a modifier key alone. */
	public final key:UiKey;

	/** The modifier keys held with it: Shift, Control, Alt and Super, without the lock states. */
	public final modifiers:UiModifier;

	/** The chord `key` with `modifiers`, lock states dropped. Throws when `key` is `Unknown`. */
	public function new(key:UiKey, modifiers:UiModifier = UiModifier.empty()) {
		if (key.rawValue <= 0)
			throw Exception("Shortcuts require a known key");
		this.key = key;
		this.modifiers = normalizeModifiers(modifiers);
	}

	/** Ignores lock-state bits; command chords are physical modifier chords. */
	public static function normalizeModifiers(modifiers:UiModifier):UiModifier
		return modifiers & (UiModifier.Shift | UiModifier.Control | UiModifier.Alt | UiModifier.Super);

	/** Whether pressing `key` with `modifiers` is this chord, whatever the lock keys' states. */
	public function matches(key:UiKey, modifiers:UiModifier):Bool
		return this.key == key && this.modifiers == normalizeModifiers(modifiers);

	/** Whether `other` is the same chord. */
	public function equals(other:Shortcut):Bool
		return key == other.key && modifiers == other.modifiers;

	/** A hash agreeing with `equals`. */
	public function hash():Int
		return key.rawValue * 31 + modifiers.rawValue;

	/** The chord's key code and modifier bits, for debugging; `label` is the readable form. */
	public function toString():String
		return 'Shortcut(${key.rawValue}, ${modifiers.rawValue})';

	/** Text for people, such as "Ctrl+Shift+S". */
	public function label():String {
		var parts = modifierNames(false);
		parts.push(keyName(key, false));
		return parts.join("+");
	}

	/** Stable text for settings files, such as "ctrl+shift+s"; parse() reads it back. */
	public function serialize():String {
		var parts = modifierNames(true);
		parts.push(keyName(key, true));
		return parts.join("+");
	}

	/** Reads serialize() output; null when the text names no key or an unknown modifier. */
	public static function parse(text:String):Null<Shortcut> {
		if (text == null || text.isEmpty())
			return null;
		var parts = text.toLowerCase().split("+");
		var modifiers = UiModifier.empty();
		for (index in 0...parts.length - 1)
			switch (parts[index]) {
				case "ctrl": modifiers |= UiModifier.Control;
				case "shift": modifiers |= UiModifier.Shift;
				case "alt": modifiers |= UiModifier.Alt;
				case "super": modifiers |= UiModifier.Super;
				default: return null;
			}
		var key = UiKey.fromRaw(keyFor(parts[parts.length - 1]));
		return key == null || key == UiKey.Unknown || isModifierKey(key) ? null : Shortcut(key, modifiers);
	}

	/** Shift, Control, Alt and Super on either side: pressed alone they are not a shortcut. */
	public static function isModifierKey(key:UiKey):Bool
		return key.rawValue >= 340 && key.rawValue <= 347;

	function modifierNames(stable:Bool):Array<String> {
		var modifiers = this.modifiers;
		var parts:Array<String> = [];
		if (modifiers.contains(UiModifier.Control))
			parts.push(stable ? "ctrl" : "Ctrl");
		if (modifiers.contains(UiModifier.Shift))
			parts.push(stable ? "shift" : "Shift");
		if (modifiers.contains(UiModifier.Alt))
			parts.push(stable ? "alt" : "Alt");
		if (modifiers.contains(UiModifier.Super))
			parts.push(stable ? "super" : "Super");
		return parts;
	}

	/** Names a key; letters and digits are themselves, other keys use NAMED_KEYS or "key<code>". */
	public static function keyName(key:UiKey, stable:Bool = false):String {
		return codeName(key.rawValue, stable);
	}

	static function codeName(key:Int, stable:Bool):String {
		if ((key >= "A".code && key <= "Z".code) || (key >= "0".code && key <= "9".code)) {
			var character = String.fromCharCode(key);
			return stable ? character.toLowerCase() : character;
		}
		if (key >= 290 && key <= 314)
			return (stable ? "f" : "F") + '${key - 289}';
		for (named in NAMED_KEYS)
			if (named.key.rawValue == key)
				return stable ? named.name : named.label;
		return "key" + key;
	}

	static function keyFor(name:String):Int {
		if (name.codePointCount() == 1) {
			var upper = name.toUpperCase();
			var code = upper.codePointAt(upper.startIndex());
			if ((code >= "A".code && code <= "Z".code) || (code >= "0".code && code <= "9".code))
				return code;
		}
		if (name.startsWith("f")) {
			var digits = name.removePrefix("f");
			switch Int.parse(digits) {
				case Ok(number) if (number >= 1 && number <= 25 && '$number' == digits): return 289 + number;
				case _:
			}
		}
		for (named in NAMED_KEYS)
			if (named.name == name)
				return named.key.rawValue;
		if (name.startsWith("key")) {
			var digits = name.removePrefix("key");
			switch Int.parse(digits) {
				case Ok(code) if (code > 0 && '$code' == digits): return code;
				case _:
			}
		}
		return 0;
	}

	/** The stable name and the label of each key other than letters, digits and F-keys. */
	static final NAMED_KEYS:Array<NamedKey> = [
		NamedKey(UiKey.Space, "space", "Space"),
		NamedKey(UiKey.Apostrophe, "apostrophe", "'"),
		NamedKey(UiKey.Comma, "comma", ","),
		NamedKey(UiKey.Minus, "minus", "-"),
		NamedKey(UiKey.Period, "period", "."),
		NamedKey(UiKey.Slash, "slash", "/"),
		NamedKey(UiKey.Semicolon, "semicolon", ";"),
		NamedKey(UiKey.Equal, "equal", "="),
		NamedKey(UiKey.LeftBracket, "bracketleft", "["),
		NamedKey(UiKey.Backslash, "backslash", "\\"),
		NamedKey(UiKey.RightBracket, "bracketright", "]"),
		NamedKey(UiKey.GraveAccent, "grave", "`"),
		NamedKey(UiKey.Escape, "escape", "Esc"),
		NamedKey(UiKey.Enter, "enter", "Enter"),
		NamedKey(UiKey.Tab, "tab", "Tab"),
		NamedKey(UiKey.Backspace, "backspace", "Backspace"),
		NamedKey(UiKey.Insert, "insert", "Insert"),
		NamedKey(UiKey.Delete, "delete", "Delete"),
		NamedKey(UiKey.Right, "right", "Right"),
		NamedKey(UiKey.Left, "left", "Left"),
		NamedKey(UiKey.Down, "down", "Down"),
		NamedKey(UiKey.Up, "up", "Up"),
		NamedKey(UiKey.PageUp, "pageup", "Page Up"),
		NamedKey(UiKey.PageDown, "pagedown", "Page Down"),
		NamedKey(UiKey.Home, "home", "Home"),
		NamedKey(UiKey.End, "end", "End")
	];
}

/** A key's stable name, as settings store shortcuts, and its label, as menus and tooltips show them. */
private class NamedKey {
	public final key:UiKey;
	public final name:String;
	public final label:String;

	public function new(key:UiKey, name:String, label:String) {
		this.key = key;
		this.name = name;
		this.label = label;
	}
}
