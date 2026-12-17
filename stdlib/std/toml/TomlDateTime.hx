package std.toml;

import std.toml.Toml;

/** Which of TOML's four date and time types a `TomlDateTime` is. */
enum TomlDateTimeKind {
	/** `1979-05-27T07:32:00Z`, `1979-05-27 00:32:00.999-07:00`: an instant. */
	OffsetDateTime;

	/** `1979-05-27T07:32:00`: a date and time in no particular zone. */
	LocalDateTime;

	/** `1979-05-27`. */
	LocalDate;

	/** `07:32:00.5`. */
	LocalTime;
}

/**
 * A TOML date or time, kept as the text the document wrote (validated, never normalized), so it prints back unchanged.
 * Converting it to a `std.time.DateTime` is the reader's choice, as a local date or time has no instant.
 */
struct TomlDateTime {
	/** Which of the four types it is. */
	public final kind:TomlDateTimeKind;

	/** The text the document wrote. */
	public final text:String;

	/** A date or time of `kind` written as `text`, which the caller has already found valid for it. */
	internal function new(kind:TomlDateTimeKind, text:String) {
		this.kind = kind;
		this.text = text;
	}

	/**
	 * The date or time `text` is, as a TOML value writes it (`1979-05-27`, `07:32:00`, `1979-05-27T07:32:00Z`). The
	 * `Err` says where it stops being one.
	 */
	public static function parse(text:String):Result<TomlDateTime, TomlError>
		return Toml.parseDateTime(text);

	/** The text the document wrote. */
	public function toString():String
		return text;
}
