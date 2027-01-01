"""The calls the Haxe compiler inlined into the functions of an AOT build (docs/adr/0026, decision 4), for haxeon_gdb.py and
haxeon_lldb.py.

The C compiler knows nothing of them: their code is the caller's C. image.c records them in `hlc_inline_table`, in the
section `hlc_inline` (`__hlc_inline` in Mach-O), by C function, Haxe file and line, and the C column of the code, which tells
apart two copies of one line in a function (compiler.backend.c.CInlineTable has the layout). It is read from the executable,
so a stripped release build has it too.
"""

import bisect
import itertools
import struct
import zlib

SECTIONS = ("hlc_inline", "__hlc_inline")
MAGIC = 0x4E495848
HEADER = 16


def normalized(path):
    path = path.replace("\\", "/")
    while path.startswith("./"):
        path = path[2:]
    return path


def same_file(written, full):
    """Whether `full`, a debugger's absolute path, is the file a `#line` directive `written` names."""
    written, full = normalized(written), normalized(full)
    return full == written or full.endswith("/" + written)


class Table:
    """The table in the bytes `data` of the section; raises ValueError when they are not one."""

    def __init__(self, data):
        if len(data) < HEADER:
            raise ValueError("no inline table")
        magic, version, packed, size = struct.unpack_from("<4i", data, 0)
        if magic != MAGIC or version != 2 or not 0 <= packed <= len(data) - HEADER:
            raise ValueError("not an inline table of version 2")
        raw = zlib.decompress(bytes(data[HEADER:HEADER + packed]))
        if len(raw) != size:
            raise ValueError("a damaged inline table")
        at = 0

        def numbers(count):
            """The next `count` zigzag LEB128 numbers."""
            nonlocal at
            out = [0] * count
            for index in range(count):
                byte = raw[at]
                at += 1
                value = byte
                if byte & 0x80:
                    value, shift = byte & 0x7F, 7
                    while byte & 0x80:
                        byte = raw[at]
                        at += 1
                        value |= (byte & 0x7F) << shift
                        shift += 7
                out[index] = (value >> 1) ^ -(value & 1)
            return out

        function_count, file_count, frame_count, row_count = numbers(4)
        functions = numbers(3 * function_count)
        files = numbers(file_count)
        names, call_files, call_lines, backs = (numbers(frame_count) for _ in range(4))
        lines = list(itertools.accumulate(numbers(row_count)))
        columns, row_files = numbers(row_count), numbers(row_count)
        frames = list(itertools.accumulate(numbers(row_count)))
        self.strings = raw[at:]
        self.files = [self.text(offset) for offset in files]
        parents = [index - back if back else -1 for index, back in enumerate(backs)]
        self.frames = list(zip(names, call_files, call_lines, parents))
        self.rows = list(zip(lines, columns, row_files, frames))
        # By C name: the function's rows, from the first to the one before the next function's.
        self.functions = {}
        for index in range(function_count):
            end = functions[3 * index + 5] if index + 1 < function_count else row_count
            self.functions[self.text(functions[3 * index + 1])] = (functions[3 * index + 2], end)
        self.lines = {}

    def text(self, offset):
        if offset < 0:
            return None
        return self.strings[offset:self.strings.index(b"\0", offset)].decode("utf-8", "replace")

    def _rows(self, function, path, line):
        """`(column, frame)` of the inlined code of `function` at `path`:`line`, by column."""
        span = self.functions.get(function)
        if span is None:
            return []
        lines = self.lines.get(function)
        if lines is None:
            lines = self.lines[function] = {}
            for row in range(*span):
                row_line, column, file, frame = self.rows[row]
                lines.setdefault(row_line, []).append((column, file, frame))
        return sorted((column, frame) for column, file, frame in lines.get(line, []) if same_file(self.files[file], path))

    def needs_column(self, function, path, line):
        """Whether the C column of the code of `function` at `path`:`line` says which calls it was reached through."""
        return any(column > 0 for column, _ in self._rows(function, path, line))

    def expand(self, function, path, line, column=None):
        """The inlined frames of the code of C function `function` at `path`:`line`:`column`: None when it is the function's
        own, else `(frames, call)`, `frames` being `(name, path, line)` of each inlined function from the innermost, and
        `call` the `(path, line)` the function itself is at. A path is None for a call of no place in source."""
        frame = -1
        for start, each in self._rows(function, path, line):
            if start <= (column or 0):
                frame = each
        if frame < 0:
            return None
        frames, location, depth = [], (path, line), 0
        while 0 <= frame < len(self.frames) and depth < 64:
            name, file, call_line, parent = self.frames[frame]
            frames.append((self.text(name), location[0], location[1]))
            location = (self.text(file), call_line)
            frame, depth = parent, depth + 1
        return frames, location


# ---- The columns of an ELF executable's line table, which GDB's Python API does not give ------------------------------

def elf_sections(path):
    """`{name: (address, bytes)}` of the sections of the ELF executable at `path`, those the scripts read, decompressed."""
    wanted = (".text", ".debug_line") + SECTIONS
    with open(path, "rb") as file:
        header = file.read(64)
        if len(header) < 52 or header[:4] != b"\x7fELF" or header[5] != 1:
            return {}
        wide = header[4] == 2
        if wide:
            offset = struct.unpack_from("<Q", header, 40)[0]
            size, count, names = struct.unpack_from("<HHH", header, 58)
        else:
            offset = struct.unpack_from("<I", header, 32)[0]
            size, count, names = struct.unpack_from("<HHH", header, 46)
        file.seek(offset)
        table = file.read(size * count)
        entries = []
        for index in range(count):
            if wide:
                name, _, flags, address, at, length = struct.unpack_from("<IIQQQQ", table, index * size)
            else:
                name, _, flags, address, at, length = struct.unpack_from("<IIIIII", table, index * size)
            entries.append((name, flags, address, at, length))
        file.seek(entries[names][3])
        strings = file.read(entries[names][4])
        sections = {}
        for name, flags, address, at, length in entries:
            text = strings[name:strings.index(b"\0", name)].decode("ascii", "replace")
            if text not in wanted:
                continue
            if text == ".text":
                sections[text] = (address, b"")
                continue
            file.seek(at)
            data = file.read(length)
            if flags & 0x800:  # SHF_COMPRESSED: an Elf_Chdr, then zlib
                if struct.unpack_from("<I", data, 0)[0] != 1:
                    continue
                data = zlib.decompress(data[24 if wide else 12:])
            sections[text] = (address, data)
    return sections


def _uleb(data, at):
    value = shift = 0
    while True:
        byte = data[at]
        at += 1
        value |= (byte & 0x7F) << shift
        shift += 7
        if not byte & 0x80:
            return value, at


class Columns:
    """The C column of each address of a `.debug_line` section (DWARF 2 to 5)."""

    def __init__(self, data):
        rows = []
        at = 0
        while at + 4 <= len(data):
            offset_size = 4
            length = int.from_bytes(data[at:at + 4], "little")
            at += 4
            if length == 0xFFFFFFFF:
                length = int.from_bytes(data[at:at + 8], "little")
                at, offset_size = at + 8, 8
            end = at + length
            if end > len(data) or length < 2:
                break
            self._unit(data, at, end, offset_size, rows)
            at = end
        # At one address a sequence's end goes before the next one's start; of the other rows, the last is the address's.
        rows.sort(key=lambda row: (row[0], row[1] is not None))
        self.addresses = [row[0] for row in rows]
        self.columns = [row[1] for row in rows]

    def _unit(self, data, at, end, offset_size, rows):
        version = int.from_bytes(data[at:at + 2], "little")
        at += 2
        address_size = 8
        if version >= 5:
            address_size = data[at]
            at += 2
        header_length = int.from_bytes(data[at:at + offset_size], "little")
        at += offset_size
        program = at + header_length
        min_instruction = data[at]
        at += 2 if version >= 4 else 1  # maximum operations per instruction
        at += 1  # default_is_stmt
        at += 1  # line_base
        line_range = data[at]
        opcode_base = data[at + 1]
        lengths = data[at + 2:at + 1 + opcode_base]
        at = program
        address, column = 0, 0
        while at < end:
            op = data[at]
            at += 1
            if op >= opcode_base:
                address += (op - opcode_base) // line_range * min_instruction
                rows.append((address, column))
            elif op == 0:
                size, at = _uleb(data, at)
                if size:
                    sub = data[at]
                    if sub == 1:
                        rows.append((address, None))
                        address, column = 0, 0
                    elif sub == 2:
                        address = int.from_bytes(data[at + 1:at + 1 + address_size], "little")
                at += size
            elif op == 1:
                rows.append((address, column))
            elif op == 2:
                value, at = _uleb(data, at)
                address += value * min_instruction
            elif op == 5:
                column, at = _uleb(data, at)
            elif op == 8:
                address += (255 - opcode_base) // line_range * min_instruction
            elif op == 9:
                address += int.from_bytes(data[at:at + 2], "little")
                at += 2
            else:
                for _ in range(lengths[op - 1]):
                    _, at = _uleb(data, at)

    def column(self, address):
        """The column of the code at `address`, or None."""
        index = bisect.bisect_right(self.addresses, address) - 1
        return self.columns[index] if index >= 0 else None
