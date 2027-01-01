"""GDB pretty-printers and inline frames for Haxeon AOT builds (tools/debug/README.md).

    gdb -ex "source path/to/haxeon_gdb.py" ./program

Sourcing it again replaces the printers. `print /r value` shows the raw C value.

`bt` shows the calls the Haxe compiler inlined as frames (haxeon_inline.py), each before the frame of the function its code
is in and numbered as that one; `bt -no-filters` leaves them out.
"""

import os
import sys

import gdb
import gdb.printing
from gdb.FrameDecorator import FrameDecorator

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
# The scripts may sit in an installed SDK, where nothing is to be written.
_write_bytecode, sys.dont_write_bytecode = sys.dont_write_bytecode, True
import haxeon_inline  # noqa: E402
import haxeon_values  # noqa: E402

sys.dont_write_bytecode = _write_bytecode

PRINTER_NAME = "haxeon"


class GdbMemory(haxeon_values.Memory):
    def __init__(self):
        self.pointer_size = gdb.lookup_type("char").pointer().sizeof
        self.inferior = gdb.selected_inferior()
        self.symbols = {}
        # `set print elements` bounds how much of a String is shown.
        elements = gdb.parameter("print elements")
        if elements:
            self.max_string = min(elements, haxeon_values.MAX_STRING_BYTES)

    def read(self, address, size):
        try:
            return bytes(self.inferior.read_memory(address, size))
        except (gdb.error, OverflowError, ValueError) as error:
            raise haxeon_values.Unreadable(str(error))

    def symbol(self, name):
        if name not in self.symbols:
            try:
                value = gdb.parse_and_eval("&'%s'" % name)
                self.symbols[name] = int(value.cast(gdb.lookup_type("char").pointer()))
            except gdb.error:
                self.symbols[name] = None
        return self.symbols[name]

    def function_name(self, address):
        try:
            block = gdb.block_for_pc(address)
            while block is not None and block.function is None:
                block = block.superblock
            if block is not None:
                return block.function.name
            info = gdb.execute("info symbol 0x%x" % address, to_string=True)
            if not info.startswith("No symbol"):
                return info.split(" ", 1)[0]
        except (gdb.error, RuntimeError):
            pass
        return None


SCALARS = {"i8": "signed char", "u8": "unsigned char", "i16": "short", "u16": "unsigned short", "i32": "int",
           "u32": "unsigned int", "i64": "long long", "u64": "unsigned long long", "f32": "float", "f64": "double",
           "bool": "_Bool"}


def child_type(ctype):
    if ctype in SCALARS:
        try:
            return gdb.lookup_type(SCALARS[ctype])
        except gdb.error:
            return gdb.lookup_type("unsigned char")
    void = gdb.lookup_type("void").pointer()
    if ctype == "pointer":
        return void
    try:
        return gdb.lookup_type("vdynamic" if ctype == "object" else "hl_type").pointer()
    except gdb.error:
        return void


def printable(text):
    """`text` as GDB's character sets can write it: escaped where they cannot (`LC_ALL=C`), which GDB would raise on."""
    for charset in (gdb.host_charset(), gdb.target_charset()):
        try:
            text.encode(charset)
        except (UnicodeEncodeError, LookupError):
            return text.encode("ascii", "backslashreplace").decode("ascii")
    return text


def child_value(child):
    if child.text is not None:
        return printable(child.text)
    return gdb.Value(child.address).cast(child_type(child.ctype).pointer()).dereference()


class Printer:
    def __init__(self, value):
        self.value = value

    def to_string(self):
        return printable(self.value.summary)


class ChildrenPrinter(Printer):
    def children(self):
        try:
            for child in self.value.children():
                yield (printable(child.name), child_value(child))
        except (haxeon_values.Invalid, haxeon_values.Unreadable, gdb.error) as error:
            yield ("error", "<%s>" % error)

    def display_hint(self):
        return "array" if self.value.is_sequence else None


def pointee_name(value_type):
    """The name of what a pointer type points to, or None when it is no pointer."""
    value_type = value_type.strip_typedefs()
    if value_type.code != gdb.TYPE_CODE_PTR:
        return None
    target = value_type.target().unqualified()
    names = []
    # The typedef's name (`vstring` is an anonymous struct) and the struct's tag.
    for candidate in (target, target.strip_typedefs()):
        name = candidate.name or getattr(candidate, "tag", None)
        if name:
            names.append(name)
    for name in names:
        if name in haxeon_values.STRING_TYPES or name in haxeon_values.BYTES_TYPES or \
                name in haxeon_values.VALUE_TYPES or name in ("void", "hl_type") or name.startswith("hlc_obj_"):
            return name
    return None


class HaxeonPrinters(gdb.printing.PrettyPrinter):
    def __init__(self):
        super().__init__(PRINTER_NAME)

    def __call__(self, value):
        # A lookup must never raise: GDB would print the error in place of every value.
        try:
            name = pointee_name(value.type)
            if name is None or value.is_optimized_out:
                return None
            decoder = haxeon_values.Decoder(GdbMemory())
            described = haxeon_values.describe_pointer(decoder, name, int(value))
            if described is None:
                return None
            if described.count:
                return ChildrenPrinter(described)
            return Printer(described)
        except Exception:  # noqa: BLE001
            return None


class Image:
    """The inline table of the program debugged, and what reading its columns needs."""

    images = {}

    def __init__(self, path):
        self.sections = haxeon_inline.elf_sections(path)
        self.table = None
        self.columns = None
        for name in haxeon_inline.SECTIONS:
            if name in self.sections:
                self.table = haxeon_inline.Table(self.sections[name][1])

    @classmethod
    def current(cls):
        path = gdb.current_progspace().filename
        if not path:
            return None
        key = (path, os.path.getmtime(path))
        if key not in cls.images:
            cls.images[key] = Image(path)
        return cls.images[key]

    def column(self, frame):
        """The C column of the code `frame` is at, or None: where the C compiler inlined the frame below into it, the column of
        that call is not known here."""
        newer = frame.newer()
        if newer is not None and newer.type() == gdb.INLINE_FRAME:
            return None
        physical = newer
        while physical is not None and physical.type() == gdb.INLINE_FRAME:
            physical = physical.newer()
        # An older frame is at the call before its return address.
        pc = frame.pc() - (1 if physical is not None else 0)
        if self.columns is None:
            self.columns = haxeon_inline.Columns(self.sections.get(".debug_line", (0, b""))[1])
        # Where the program was loaded, from where its `.text` is.
        for line in gdb.execute("info files", to_string=True).splitlines():
            words = line.split()
            if len(words) == 5 and words[4] == ".text" and words[1] == "-":
                return self.columns.column(pc - int(words[0], 16) + self.sections[".text"][0])
        return None


class InlinedFrame(FrameDecorator):
    """A call the Haxe compiler inlined into a frame's function: its name, file and line, without variables."""

    def __init__(self, base, name, path, line):
        super().__init__(base)
        self.frame_name, self.path, self.frame_line = name, path, line

    def function(self):
        return self.frame_name

    def address(self):
        return None

    def filename(self):
        return self.path

    def line(self):
        return self.frame_line if self.path else None

    def frame_args(self):
        return []

    def frame_locals(self):
        return []

    def elided(self):
        return None


class CallingFrame(FrameDecorator):
    """The frame of a function with inlined calls, at the line of the outermost of them."""

    def __init__(self, base, path, line):
        super().__init__(base)
        self.path, self.frame_line = path, line

    def filename(self):
        return self.path or super().filename()

    def line(self):
        return self.frame_line if self.path else super().line()


def expand(decorator):
    """The frames of `decorator`'s frame: the inlined calls its code is in, then itself."""
    # A filter must never raise: GDB would stop the backtrace there.
    try:
        frame = decorator.inferior_frame()
        image = Image.current()
        where = frame.find_sal()
        if image is None or image.table is None or where.symtab is None or not frame.name():
            return [decorator]
        name, path, line = frame.name(), where.symtab.fullname(), where.line
        column = image.column(frame) if image.table.needs_column(name, path, line) else None
        found = image.table.expand(name, path, line, column)
        if found is None:
            return [decorator]
        inlined, call = found
        return [InlinedFrame(decorator, *each) for each in inlined] + [CallingFrame(decorator, *call)]
    except Exception:  # noqa: BLE001
        return [decorator]


class HaxeonFrameFilter:
    name = "haxeon-inline"
    priority = 100
    enabled = True

    def filter(self, frames):
        for decorator in frames:
            yield from expand(decorator)


def register():
    gdb.printing.register_pretty_printer(gdb, HaxeonPrinters(), replace=True)
    gdb.frame_filters[HaxeonFrameFilter.name] = HaxeonFrameFilter()


register()
