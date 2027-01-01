"""Decodes Haxeon runtime values from the memory of a stopped AOT process (docs/adr/0026, decision 5).

The debugger adapters (haxeon_gdb.py, haxeon_lldb.py) share this file: they give it a `Memory` (reading bytes and naming
addresses) and render what it describes. It reads only what the C debug information cannot say, which is what the runtime's
own type records hold: the `hl_type` every object starts with names its kind, class, fields, enum constructors and
parameters. It never calls into the debugged process, so it works in a core dump too.

The layouts are those of vendor/hashlink/src/hl.h and native/runtime; a change there changes this file
(tests/integration/test-aot-debug-printers.sh checks them against a real program). Every read is bounded, and memory that is
not what it should be (NULL, uninitialized, corrupted) raises `Invalid` or `Unreadable`, which the adapters turn into the
debugger's raw view.
"""

import struct

# hl_type_kind (hl.h)
(HVOID, HUI8, HUI16, HI32, HI64, HF32, HF64, HBOOL, HBYTES, HDYN, HFUN, HOBJ, HARRAY, HTYPE, HREF, HVIRTUAL, HDYNOBJ,
 HABSTRACT, HENUM, HNULL, HMETHOD, HSTRUCT, HPACKED, HGUID) = range(24)
HENUMTAG = 24
HLAST = 25

HL_VALUE_SIGNED = 1
HL_VALUE_UNSIGNED = 2
DYNOBJ_INDEX_MASK = (1 << 17) - 1

MAX_STRING_BYTES = 1024  # bytes of a String read into its summary, unless the debugger limits it further
MAX_BYTES_PREVIEW = 32  # bytes of a Bytes shown
MAX_CHILDREN = 256  # elements, fields or entries offered as children
MAX_INLINE = 8  # elements shown inside a summary
MAX_DEPTH = 3  # nesting of summaries inside summaries
MAX_NAME_UNITS = 512  # UTF-16 units of a type, field or constructor name
MAX_COUNT = 1 << 28  # a size or count above this is taken as corruption


class Unreadable(Exception):
    """Memory that cannot be read."""


class Invalid(Exception):
    """Memory that reads but is not the value it was taken for."""


class Memory:
    """What an adapter supplies."""

    pointer_size = 8
    max_string = MAX_STRING_BYTES

    def read(self, address, size):
        """`size` bytes at `address`; raises Unreadable."""
        raise NotImplementedError

    def symbol(self, name):
        """The address of the data symbol `name`, or None."""
        return None

    def function_name(self, address):
        """The name of the function at `address`, or None."""
        return None

    # Typed reads (little-endian, as every target Haxeon compiles ahead of time for is).

    def _unpack(self, code, address):
        return struct.unpack("<" + code, self.read(address, struct.calcsize(code)))[0]

    def u8(self, address):
        return self._unpack("B", address)

    def i32(self, address):
        return self._unpack("i", address)

    def u32(self, address):
        return self._unpack("I", address)

    def i64(self, address):
        return self._unpack("q", address)

    def f32(self, address):
        return self._unpack("f", address)

    def f64(self, address):
        return self._unpack("d", address)

    def ptr(self, address):
        return self._unpack("Q" if self.pointer_size == 8 else "I", address)


class Child:
    """One element of a value: `name`, and either the `address` of its storage, typed by `ctype`, or a fixed `text`.

    `ctype` is one of 'i8', 'u8', 'i16', 'u16', 'i32', 'u32', 'i64', 'u64', 'f32', 'f64', 'bool', 'object' (a pointer to a
    value that starts with its `hl_type`), 'pointer' (another pointer) and 'type' (an `hl_type *`).
    """

    __slots__ = ("name", "address", "ctype", "text")

    def __init__(self, name, address=None, ctype="object", text=None):
        self.name = name
        self.address = address
        self.ctype = ctype
        self.text = text


class Value:
    """A described value: `summary` is its one-line text; `children(limit)` its elements; `is_sequence` whether they are
    the elements of an array, whose names a debugger need not show."""

    def __init__(self, summary, children=None, count=0, is_sequence=False):
        self.summary = summary
        self._children = children
        self.count = count if children is not None else 0
        self.is_sequence = is_sequence

    def children(self, limit=MAX_CHILDREN):
        if self._children is None:
            return
        for index in range(min(self.count, limit)):
            yield self._children(index)


def align(offset, size):
    return (offset + size - 1) // size * size


def quote(data, truncated=False, total=None):
    """The Haxe literal of UTF-8 `data`."""
    text = data.decode("utf-8", "replace")
    out = []
    for char in text:
        if char in '"\\':
            out.append("\\" + char)
        elif char == "\n":
            out.append("\\n")
        elif char == "\r":
            out.append("\\r")
        elif char == "\t":
            out.append("\\t")
        elif ord(char) < 32 or 127 <= ord(char) < 160:
            out.append("\\x%02x" % ord(char))
        else:
            out.append(char)
    literal = '"' + "".join(out) + '"'
    if truncated:
        literal += "... (%d bytes)" % total
    return literal


def display_class_name(name):
    """A runtime class name as Haxe writes it: a generic instance is named by its owner and arguments."""
    for prefix in ("$generic:$owner:", "$generic:"):
        if name.startswith(prefix):
            base, args = name[len(prefix):], ""
            if "<" in base:
                base, args = base.split("<", 1)
                args = "<" + args
            base = base.split("[", 1)[0]
            return base.rsplit(".", 1)[-1] + args
    if name.startswith("$anon"):
        return "Anonymous"
    return name


def slot_path(name):
    """(path, part) of a slot of a field stored flat (IrInlineValueLayout.slotName), `$inline:LEN:field[:LEN:field]:value`
    or `:present`; None for any other name. LEN counts UTF-8 bytes."""
    head = b"$inline:"
    data = name.encode("utf-8")
    if not data.startswith(head):
        return None
    position, path = len(head), []
    while True:
        colon = data.find(b":", position)
        if colon < 0 or not data[position:colon].isdigit():
            return None
        end = colon + 1 + int(data[position:colon])
        path.append(data[colon + 1:end].decode("utf-8", "replace"))
        rest = data[end:]
        if rest in (b":value", b":present"):
            return tuple(path), rest[1:].decode()
        if not rest.startswith(b":"):
            return None
        position = end + 1


def is_hash_map(name):
    return name.startswith("$generic:$owner:std.collections.HashMap[")


class Decoder:
    def __init__(self, memory):
        self.memory = memory
        self.p = memory.pointer_size

    # ---- hl_type -------------------------------------------------------------------------------------------------

    def kind(self, type_address):
        """The kind of the `hl_type` at `type_address`, checked."""
        if type_address == 0 or type_address % self.p != 0:
            raise Invalid("not a type")
        kind = self.memory.i32(type_address)
        if not 0 <= kind < HLAST:
            raise Invalid("not a type")
        return kind

    def type_data(self, type_address):
        """The union of `hl_type`: obj, tenum, virt, tparam, abs_name or value_kind."""
        return self.memory.ptr(type_address + 8)

    def name(self, address):
        """A NUL-terminated UTF-16 name (`uchar`, also wchar_t on Windows)."""
        if address == 0:
            return ""
        units = bytearray()
        for index in range(MAX_NAME_UNITS):
            unit = self.memory.read(address + index * 2, 2)
            if unit == b"\0\0":
                break
            units += unit
        return units.decode("utf-16-le", "replace")

    def count(self, value):
        if not 0 <= value < MAX_COUNT:
            raise Invalid("implausible count %d" % value)
        return value

    def obj_name(self, type_address):
        return self.name(self.memory.ptr(self.type_data(type_address) + align(12, self.p)))

    def enum_name(self, type_address):
        return self.name(self.memory.ptr(self.type_data(type_address)))

    def type_name(self, type_address, depth=0):
        """The Haxe name of a type."""
        try:
            kind = self.kind(type_address)
            simple = {HVOID: "Void", HUI8: "UInt8", HUI16: "UInt16", HI32: "Int", HI64: "Int64", HF32: "Single",
                      HF64: "Float", HBOOL: "Bool", HBYTES: "hl.Bytes", HDYN: "Dynamic", HFUN: "Function",
                      HMETHOD: "Method", HARRAY: "Array", HTYPE: "Type", HREF: "Ref", HDYNOBJ: "DynamicObject",
                      HGUID: "GUID", HENUMTAG: "EnumTag"}
            if kind in (HOBJ, HSTRUCT):
                return display_class_name(self.obj_name(type_address))
            if kind == HENUM:
                return self.enum_name(type_address) or "Enum"
            if kind == HNULL and depth < MAX_DEPTH:
                return "Null<%s>" % self.type_name(self.type_data(type_address), depth + 1)
            if kind == HVIRTUAL:
                return "Anonymous"
            if kind == HABSTRACT:
                return self.name(self.type_data(type_address)) or "Abstract"
            return simple.get(kind, "kind%d" % kind)
        except (Invalid, Unreadable):
            return "?"

    def is_bytes_type(self, type_address):
        if type_address == 0:
            return False
        if type_address == self.memory.symbol("hx_bytes_type"):
            return True
        # Without the symbol (a release build drops its symbol table): the runtime's abstract by its name.
        return self.kind(type_address) == HABSTRACT and self.name(self.type_data(type_address)) == "bytes"

    # ---- field and element storage ---------------------------------------------------------------------------------

    def scalar_layout(self, type_address):
        """(ctype, size) of a value of this type held inline in a field, element or enum parameter."""
        kind = self.kind(type_address)
        if kind in (HUI8, HUI16, HI32, HI64):
            size = {HUI8: 1, HUI16: 2, HI32: 4, HI64: 8}[kind]
            flavor = self.memory.i32(type_address + 8)
            signed = flavor != HL_VALUE_UNSIGNED if kind in (HI32, HI64) else flavor == HL_VALUE_SIGNED
            return ("%s%d" % ("i" if signed else "u", size * 8), size)
        if kind == HF32:
            return ("f32", 4)
        if kind == HF64:
            return ("f64", 8)
        if kind == HBOOL:
            return ("bool", 1)
        if kind == HTYPE:
            return ("type", self.p)
        if kind in (HOBJ, HDYN, HFUN, HARRAY, HVIRTUAL, HDYNOBJ, HENUM, HNULL):
            return ("object", self.p)
        if kind in (HBYTES, HREF, HABSTRACT, HSTRUCT, HMETHOD):
            return ("pointer", self.p)
        raise Invalid("no storage for kind %d" % kind)

    def render(self, child, depth):
        """A child as it reads inside a summary."""
        try:
            if child.text is not None:
                return child.text
            address, ctype = child.address, child.ctype
            if ctype == "object" or ctype == "pointer":
                return self.pointer_summary(self.memory.ptr(address), depth + 1, opaque_ok=ctype == "pointer")
            if ctype == "type":
                return self.type_name(self.memory.ptr(address))
            if ctype == "bool":
                return "true" if self.memory.u8(address) else "false"
            if ctype in ("f32", "f64"):
                return repr_float(self.memory.f32(address) if ctype == "f32" else self.memory.f64(address))
            code = {"i8": "b", "u8": "B", "i16": "h", "u16": "H", "i32": "i", "u32": "I", "i64": "q", "u64": "Q"}[ctype]
            return str(self.memory._unpack(code, address))
        except (Invalid, Unreadable):
            return "<unreadable>"

    def pointer_summary(self, address, depth=0, opaque_ok=True):
        if address == 0:
            return "null"
        if depth > MAX_DEPTH:
            return "..."
        try:
            return self.describe(address, depth).summary
        except (Invalid, Unreadable):
            if opaque_ok:
                return "0x%x" % address
            return "<invalid 0x%x>" % address

    # ---- values ----------------------------------------------------------------------------------------------------

    def describe(self, address, depth=0):
        """The value at `address`, a pointer to something that starts with its `hl_type` (or to a `hx_bytes`)."""
        if address == 0:
            return Value("null")
        type_address = self.memory.ptr(address)
        kind = self.kind(type_address)
        if kind in (HOBJ, HSTRUCT):
            return self.obj(address, type_address, depth)
        if kind == HENUM:
            return self.enum(address, type_address, depth)
        if kind == HARRAY:
            return self.array(address, type_address, depth)
        if kind == HFUN or kind == HMETHOD:
            return self.closure(address, depth)
        if kind == HVIRTUAL:
            return self.virtual(address, type_address, depth)
        if kind == HDYNOBJ:
            return self.dynobj(address, depth)
        if kind == HABSTRACT:
            if self.is_bytes_type(type_address):
                return self.bytes(address)
            # A boxed abstract: the box holds the native pointer.
            return Value("%s @0x%x" % (self.type_name(type_address), self.memory.ptr(address + 8)))
        return self.box(address, type_address, kind, depth)

    def box(self, address, type_address, kind, depth):
        """A `vdynamic` box of a primitive: its value in `v`."""
        value = address + 8
        if kind == HNULL:
            type_address = self.type_data(type_address)
            kind = self.kind(type_address)
        if kind in (HUI8, HUI16, HI32, HI64, HF32, HF64, HBOOL):
            ctype, _ = self.scalar_layout(type_address)
            return Value(self.render(Child("", value, ctype), depth))
        if kind == HBYTES:
            return Value("hl.Bytes @0x%x" % self.memory.ptr(value))
        if kind == HTYPE:
            return Value("Type " + self.type_name(self.memory.ptr(value)))
        if kind == HREF:
            return Value("Ref @0x%x" % self.memory.ptr(value))
        raise Invalid("not a boxed value")

    def string(self, address):
        """A String, which a generated `hlc_obj_String` and the runtime's `vstring` lay out alike: UTF-8 and its length."""
        if address == 0:
            return Value("null")
        data = self.memory.ptr(address + self.p)
        length = self.count(self.memory.i32(address + 2 * self.p))
        if length == 0:
            return Value('""')
        shown = min(length, self.memory.max_string)
        text = self.memory.read(data, shown)
        if shown < length:
            # Do not end inside a character.
            while text and text[-1] & 0xC0 == 0x80:
                text = text[:-1]
            if text and text[-1] >= 0xC0:
                text = text[:-1]
        return Value(quote(text, shown < length, length))

    def bytes(self, address):
        """A `hx_bytes`: its header word, data and length."""
        if address == 0:
            return Value("null")
        if not self.is_bytes_type(self.memory.ptr(address)):
            raise Invalid("not Bytes")
        data = self.memory.ptr(address + self.p)
        length = self.count(self.memory.i32(address + 2 * self.p))
        summary = "Bytes(length=%d)" % length
        if length:
            head = self.memory.read(data, min(length, MAX_BYTES_PREVIEW))
            summary += " %s |%s|%s" % (
                " ".join("%02x" % b for b in head),
                "".join(chr(b) if 32 <= b < 127 else "." for b in head),
                "..." if length > len(head) else "")

        def child(index):
            return Child("[%d]" % index, data + index, "u8")

        return Value(summary, child, length, True)

    def array(self, address, type_address, depth):
        if type_address == self.memory.symbol("hx_value_array_type") or type_address == self.memory.symbol(
                "hx_value_array_forward_type"):
            return self.value_array(address, type_address)
        element_type = self.memory.ptr(address + self.p)
        size = self.count(self.memory.i32(address + 2 * self.p))
        capacity = self.count(self.memory.i32(address + 2 * self.p + 4))
        data = self.memory.ptr(address + 2 * self.p + 8)
        if self.kind(type_address) != HARRAY or size > capacity:
            raise Invalid("not an array")
        ctype, stride = self.scalar_layout(element_type)
        # hl_aptr: the elements follow the storage block's type word.
        first = data + self.p

        def child(index):
            return Child("[%d]" % index, first + index * stride, ctype)

        name = "Array<%s>" % self.type_name(element_type)
        if size:
            self.memory.read(first, 1)
        if depth > 0:
            shown = [self.render(child(i), depth) for i in range(min(size, MAX_INLINE))]
            if size > MAX_INLINE:
                shown.append("...")
            return Value("[%s]" % ", ".join(shown), child, size, True)
        return Value("%s(length=%d)" % (name, size), child, size, True)

    def value_array(self, address, type_address):
        """An array of unboxed structs (native/runtime/value_arrays.c): its length; the element layout is not recorded."""
        if type_address == self.memory.symbol("hx_value_array_forward_type"):
            address = self.memory.ptr(address + 2 * self.p + 8)
        size = self.count(self.memory.i32(address + 2 * self.p))
        return Value("Array<struct>(length=%d)" % size)

    def closure(self, address, depth):
        function = self.memory.ptr(address + self.p)
        has_value = self.memory.i32(address + 2 * self.p)
        name = self.memory.function_name(function) or "0x%x" % function
        summary = "closure %s" % name
        children = [Child("function", text=name)]
        # hasValue 1: `value` is the bound first argument. 2 is a wrapper of another closure (hl_wrapper_call).
        if has_value == 1:
            bound = address + (24 if self.p == 8 else 12)
            summary += " bound=%s" % self.pointer_summary(self.memory.ptr(bound), depth + 1)
            children.append(Child("bound", bound))
        return Value(summary, lambda i: children[i], len(children))

    def obj(self, address, type_address, depth):
        class_name = self.obj_name(type_address)
        if class_name == "String":
            return self.string(address)
        if is_hash_map(class_name):
            return self.hash_map(address, type_address, depth)
        shown = display_class_name(class_name)
        if shown.startswith("$lambda-env:"):
            shown = "Captures"
        fields = self.source_fields(self.obj_fields(address, type_address))

        def child(index):
            name, field_type, field_address = fields[index]
            if field_type is None:
                return Child(name, text="null")
            ctype, _ = self.scalar_layout(field_type)
            return Child(name, field_address, ctype)

        summary = shown
        if depth > 0:
            parts = []
            for index in range(min(len(fields), MAX_INLINE)):
                parts.append("%s: %s" % (fields[index][0], self.render(child(index), depth)))
            if len(fields) > MAX_INLINE:
                parts.append("...")
            summary = "%s {%s}" % (shown, ", ".join(parts))
        return Value(summary, child, len(fields))

    def source_fields(self, fields):
        """`obj_fields` as the source declares them: a `Null<Int>` field or a value class stored flat is a presence flag and
        value slots, which read as one field that is null or has its value (dotted names inside a value class)."""
        slots = [slot_path(name) for name, _, _ in fields]
        absent = {slot[0] for slot, (_, _, at) in zip(slots, fields)
                  if slot is not None and slot[1] == "present" and not self.memory.u8(at)}
        result, nulls = [], set()
        for slot, field in zip(slots, fields):
            if slot is None:
                result.append(field)
                continue
            path, part = slot
            missing = next((path[:n] for n in range(1, len(path) + 1) if path[:n] in absent), None)
            if missing is not None:
                if missing not in nulls:
                    nulls.add(missing)
                    result.append((".".join(missing), None, 0))
            elif part == "value":
                result.append((".".join(path), field[1], field[2]))
        return result

    def obj_fields(self, address, type_address):
        """(name, type, address) of every field, inherited first: names from `hl_type_obj`, offsets from the runtime's
        `hl_runtime_obj.fields_indexes`, both indexed by the absolute field index."""
        p = self.p
        chain = []
        walk = type_address
        while walk:
            if len(chain) > 64:
                raise Invalid("class chain too long")
            obj = self.type_data(walk)
            chain.append(obj)
            walk = self.memory.ptr(obj + align(12, p) + p)
        names = []
        for obj in reversed(chain):
            nfields = self.count(self.memory.i32(obj))
            fields = self.memory.ptr(obj + align(12, p) + 2 * p)
            stride = align(2 * p + 4, p)
            for index in range(min(nfields, MAX_CHILDREN)):
                entry = fields + index * stride
                names.append((self.name(self.memory.ptr(entry)), self.memory.ptr(entry + p)))
        # hl_type_obj.rt follows fields, proto, bindings, global_value and m.
        runtime = self.memory.ptr(self.type_data(type_address) + align(12, p) + 7 * p)
        if runtime == 0:
            raise Invalid("type not initialized")
        total = self.count(self.memory.i32(runtime + p))
        # t, five ints, pad_size, largest_field, hasPtr, then methods and fields_indexes.
        indexes = self.memory.ptr(runtime + align(p + 23, p) + p)
        result = []
        for index, (name, field_type) in enumerate(names[:total]):
            if self.kind(field_type) == HVOID:
                continue
            result.append((name, field_type, address + self.count(self.memory.i32(indexes + index * 4))))
        return result

    def hash_map(self, address, type_address, depth):
        """std.collections.HashMap: parallel key and value arrays; live entries by the table's hashes, or by `mask`."""
        fields = {name: field_address for name, _, field_address in self.obj_fields(address, type_address)}
        try:
            keys = self.memory.ptr(fields["keySlots"])
            values = self.memory.ptr(fields["valueSlots"])
            table = self.memory.ptr(fields["table"])
            mask = self.memory.i32(fields["mask"])
            count = self.count(self.memory.i32(fields["count"]))
        except KeyError:
            raise Invalid("unknown HashMap layout")
        label = display_class_name(self.obj_name(type_address))
        live = []
        value_name = "_"
        if keys and values and count:
            key_array = self.describe(keys, 1)
            value_array = self.describe(values, 1)
            buckets = self.describe(table, 1) if table else None
            for index in range(min(key_array.count, MAX_COUNT)):
                if len(live) >= min(count, MAX_CHILDREN):
                    break
                if buckets is None:
                    alive = mask & (1 << index)
                else:
                    slot = mask + 1 + index
                    alive = slot < buckets.count and self.memory.i32(buckets._children(slot).address) != 0
                if alive:
                    value = value_array._children(index) if index < value_array.count else Child("", text="<struct>")
                    live.append((key_array._children(index), value))
            # A reference value's specialization is shared (runtime.SharedReference): name it by a value it holds.
            for _, value in live:
                if value.address is not None and value.ctype == "object" and self.memory.ptr(value.address):
                    value_name = self.type_name(self.memory.ptr(self.memory.ptr(value.address)))
                    break
        label = label.replace("abstract:runtime.SharedReference<>", value_name)

        def child(index):
            key, value = live[index]
            return Child("[%s]" % self.render(key, depth), value.address, value.ctype, value.text)

        summary = "%s(size=%d)" % (label, count)
        if depth > 0:
            parts = ["%s => %s" % (self.render(k, depth), self.render(v, depth)) for k, v in live[:MAX_INLINE]]
            if count > len(parts):
                parts.append("...")
            summary = "[%s]" % ", ".join(parts)
        return Value(summary, child, len(live))

    def enum(self, address, type_address, depth):
        p = self.p
        tenum = self.type_data(type_address)
        name = self.name(self.memory.ptr(tenum))
        nconstructs = self.count(self.memory.i32(tenum + p))
        index = self.memory.i32(address + p)
        if not 0 <= index < nconstructs:
            raise Invalid("constructor index out of range")
        offsets_at = align(3 * p + 5, p)
        construct = self.memory.ptr(tenum + 2 * p) + index * (offsets_at + p)
        constructor = self.name(self.memory.ptr(construct))
        nparams = self.count(self.memory.i32(construct + p))
        params = self.memory.ptr(construct + 2 * p)
        offsets = self.memory.ptr(construct + offsets_at)

        def child(i):
            ctype, _ = self.scalar_layout(self.memory.ptr(params + i * p))
            return Child("[%d]" % i, address + self.count(self.memory.i32(offsets + i * 4)), ctype)

        summary = "%s.%s" % (name, constructor)
        if nparams:
            if depth >= MAX_DEPTH:
                summary += "(...)"
            else:
                shown = [self.render(child(i), depth) for i in range(min(nparams, MAX_INLINE))]
                if nparams > MAX_INLINE:
                    shown.append("...")
                summary += "(%s)" % ", ".join(shown)
        return Value(summary, child if nparams else None, nparams, True)

    def virtual(self, address, type_address, depth):
        """An anonymous structure: either a view of an object (`value`) or its own field slots."""
        p = self.p
        wrapped = self.memory.ptr(address + p)
        if wrapped:
            return self.describe(wrapped, depth)
        virt = self.type_data(type_address)
        fields = self.memory.ptr(virt)
        nfields = self.count(self.memory.i32(virt + p))
        stride = align(2 * p + 4, p)
        slots = address + 3 * p

        def child(index):
            name = self.name(self.memory.ptr(fields + index * stride))
            slot = self.memory.ptr(slots + index * p)
            if slot == 0:
                return Child(name, text="null")
            ctype, _ = self.scalar_layout(self.memory.ptr(fields + index * stride + p))
            return Child(name, slot, ctype)

        return Value(self._record(child, nfields, depth), child, nfields)

    def dynobj(self, address, depth):
        """A dynamic object: its fields are known by the hash of their names."""
        p = self.p
        lookup = self.memory.ptr(address + p)
        raw_data = self.memory.ptr(address + 2 * p)
        values = self.memory.ptr(address + 3 * p)
        nfields = self.count(self.memory.i32(address + 4 * p))

        def child(index):
            entry = lookup + index * (p + 8)
            field_type = self.memory.ptr(entry)
            name = "#%x" % self.memory.u32(entry + p)
            slot = self.memory.i32(entry + p + 4) & DYNOBJ_INDEX_MASK
            ctype, _ = self.scalar_layout(field_type)
            pointer = ctype in ("object", "pointer", "type")
            return Child(name, values + slot * p if pointer else raw_data + slot, ctype)

        return Value(self._record(child, nfields, depth), child, nfields)

    def _record(self, child, nfields, depth):
        if depth == 0:
            return "Anonymous(%d fields)" % nfields
        parts = []
        for index in range(min(nfields, MAX_INLINE)):
            field = child(index)
            parts.append("%s: %s" % (field.name, self.render(field, depth)))
        if nfields > MAX_INLINE:
            parts.append("...")
        return "{%s}" % ", ".join(parts)


def repr_float(value):
    if value != value:
        return "NaN"
    if value in (float("inf"), float("-inf")):
        return "inf" if value > 0 else "-inf"
    return repr(value)


# The C types of the values the adapters print, by the name of the pointed-to type.
STRING_TYPES = ("vstring", "hlc_obj_String")
BYTES_TYPES = ("hx_bytes",)
VALUE_TYPES = ("varray", "venum", "_venum", "vdynamic", "vclosure", "_vclosure", "vvirtual", "_vvirtual", "vdynobj",
               "vobj")


def describe_pointer(decoder, type_name, address):
    """The Value of a C pointer to `type_name` holding `address`, or None to leave it to the debugger."""
    if type_name == "hl_type":
        return Value("type " + decoder.type_name(address)) if address else None
    if address == 0:
        if type_name in STRING_TYPES or type_name in BYTES_TYPES or type_name in VALUE_TYPES or type_name.startswith(
                "hlc_obj_"):
            return Value("null")
        return None
    try:
        if type_name in STRING_TYPES:
            # Check the header: an uninitialized or miscast pointer is not a String.
            type_address = decoder.memory.ptr(address)
            if decoder.kind(type_address) != HOBJ or decoder.obj_name(type_address) != "String":
                return None
            return decoder.string(address)
        if type_name in BYTES_TYPES:
            return decoder.bytes(address)
        if type_name == "void":
            # Generated code holds an abstract, such as Bytes, as `void *`.
            if not decoder.is_bytes_type(decoder.memory.ptr(address)):
                return None
            return decoder.bytes(address)
        if type_name in VALUE_TYPES or type_name.startswith("hlc_obj_"):
            return decoder.describe(address)
    except (Invalid, Unreadable):
        return None
    return None
