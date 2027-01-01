#!/usr/bin/env python3
"""The debugger scripts of tools/debug without a debugger: haxeon_values decodes values built in mock memory, haxeon_lldb.py
formats mock SBValues over the same memory, and haxeon.natvis is well-formed. Run by test-aot-debug-printers.sh, which then
checks haxeon_gdb.py against a real program."""

import os
import py_compile
import struct
import sys
import tempfile
import types
import unittest
import xml.etree.ElementTree as ET

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
TOOLS = os.path.join(ROOT, "tools", "debug")
sys.path.insert(0, TOOLS)
sys.dont_write_bytecode = True


# ---- A fake `lldb` module, with what haxeon_lldb.py uses -------------------------------------------------------------

class FakeError:
    def __init__(self):
        self.ok = True

    def Success(self):
        return self.ok


fake_lldb = types.ModuleType("lldb")
fake_lldb.SBError = FakeError
fake_lldb.LLDB_INVALID_ADDRESS = 2 ** 64 - 1
for _name in ("Void", "Char", "SignedChar", "UnsignedChar", "Short", "UnsignedShort", "Int", "UnsignedInt", "LongLong",
              "UnsignedLongLong", "Float", "Double", "Bool"):
    setattr(fake_lldb, "eBasicType" + _name, _name)
try:
    import lldb as real_lldb  # noqa: F401
except ImportError:
    real_lldb = None
sys.modules["lldb"] = fake_lldb

import haxeon_lldb  # noqa: E402
import haxeon_values as values  # noqa: E402


# ---- Mock memory laid out as hl.h (64-bit) ----------------------------------------------------------------------------

class Heap(values.Memory):
    BASE = 0x100000

    def __init__(self):
        self.data = bytearray()
        self.symbols = {}
        self.functions = {}
        self.int_type = self.type(values.HI32)
        self.string_type = self.class_type("String", [])
        self.bytes_type = self.type(values.HABSTRACT, self.uchars("bytes"))
        self.symbols["hx_bytes_type"] = self.bytes_type

    def alloc(self, data):
        while len(self.data) % 8:
            self.data.append(0)
        address = self.BASE + len(self.data)
        self.data += data
        return address

    def read(self, address, size):
        offset = address - self.BASE
        if offset < 0 or offset + size > len(self.data):
            raise values.Unreadable("outside the mock heap")
        return bytes(self.data[offset:offset + size])

    def symbol(self, name):
        return self.symbols.get(name)

    def function_name(self, address):
        return self.functions.get(address)

    def patch(self, address, data):
        offset = address - self.BASE
        self.data[offset:offset + len(data)] = data

    def uchars(self, text):
        return self.alloc((text + "\0").encode("utf-16-le"))

    def type(self, kind, union=0):
        return self.alloc(struct.pack("<iiQQQQ", kind, 0, union, 0, 0, 0))

    def class_type(self, name, fields, parent=0):
        """`fields` are (name, type, offset)."""
        entries = b"".join(struct.pack("<QQq", self.uchars(field), field_type, 0) for field, field_type, _ in fields)
        offsets = [offset for _, _, offset in fields]
        inherited = []
        walk = parent
        while walk:
            obj = struct.unpack("<Q", self.read(walk + 8, 8))[0]
            inherited = list(self.offsets.get(walk, [])) + inherited
            walk = struct.unpack("<Q", self.read(obj + 24, 8))[0]
        offsets = inherited + offsets
        indexes = self.alloc(struct.pack("<%di" % len(offsets), *offsets) or b"\0\0\0\0")
        # hl_runtime_obj: t, nfields, four ints, three bytes, methods, fields_indexes.
        runtime = self.alloc(struct.pack("<QiiiiiBBBxQQ", 0, len(offsets), 0, 0, 0, 0, 0, 0, 0, 0, indexes))
        obj = self.alloc(struct.pack("<iiiiQQQQQQQQ", len(fields), 0, 0, 0, self.uchars(name), parent,
                                     self.alloc(entries or b"\0" * 8), 0, 0, 0, 0, runtime))
        address = self.type(values.HOBJ, obj)
        self.offsets = getattr(self, "offsets", {})
        self.offsets[address] = offsets[len(inherited):]
        return address

    def string(self, text):
        data = text.encode("utf-8")
        return self.alloc(struct.pack("<QQii", self.string_type, self.alloc(data + b"\0"), len(data), 0))

    def array(self, element_type, code, items):
        storage = self.alloc(struct.pack("<Q" + code * len(items), 0, *items))
        array_type = self.type(values.HARRAY)
        return self.alloc(struct.pack("<QQiiQ", array_type, element_type, len(items), len(items), storage))

    def box(self, box_type, code, value):
        return self.alloc(struct.pack("<Q" + code, box_type, value))

    def enum(self, name, constructors, index, payload):
        """`constructors` are (name, [(type, struct code)]); the payload follows the header in order, 8 bytes each."""
        constructs = b""
        for constructor, params in constructors:
            types_at = self.alloc(b"".join(struct.pack("<Q", t) for t, _ in params) or b"\0" * 8)
            offsets_at = self.alloc(b"".join(struct.pack("<i", 16 + 8 * i) for i in range(len(params))) or b"\0" * 4)
            constructs += struct.pack("<QiiQii Q".replace(" ", ""), self.uchars(constructor), len(params), 0, types_at,
                                      0, 0, offsets_at)
        tenum = self.alloc(struct.pack("<QiiQQ", self.uchars(name), len(constructors), 0, self.alloc(constructs), 0))
        enum_type = self.type(values.HENUM, tenum)
        data = struct.pack("<QiI", enum_type, index, 0)
        for (_, code), value in zip(constructors[index][1], payload):
            data += struct.pack("<" + code, value).ljust(8, b"\0")
        return self.alloc(data)

    def bytes(self, data):
        return self.alloc(struct.pack("<QQiiQ", self.bytes_type, self.alloc(data), len(data), 0, 0))


class Decoding(unittest.TestCase):
    def setUp(self):
        self.heap = Heap()
        self.decoder = values.Decoder(self.heap)

    def describe(self, type_name, address):
        return values.describe_pointer(self.decoder, type_name, address)

    def summary(self, type_name, address):
        return self.describe(type_name, address).summary

    def children(self, value):
        return [(c.name, self.decoder.render(c, 1)) for c in value.children()]

    def test_string(self):
        self.assertEqual(self.summary("hlc_obj_String", self.heap.string('h\u00e9 "\n\U0001F600')),
                         '"h\u00e9 \\"\\n\U0001F600"')
        self.assertEqual(self.summary("vstring", self.heap.string("")), '""')
        self.assertEqual(self.summary("hlc_obj_String", 0), "null")

    def test_long_string_is_bounded_at_a_character(self):
        self.heap.max_string = 5
        self.assertEqual(self.summary("hlc_obj_String", self.heap.string("abcd\u00e9f")), '"abcd"... (7 bytes)')

    def test_bytes(self):
        address = self.heap.bytes(b"AB\0\xff")
        for type_name in ("hx_bytes", "void"):
            self.assertEqual(self.summary(type_name, address), "Bytes(length=4) 41 42 00 ff |AB..|")
        self.assertIsNone(self.describe("void", self.heap.string("not bytes")))

    def test_array(self):
        value = self.describe("varray", self.heap.array(self.heap.int_type, "i", [1, -2, 3]))
        self.assertEqual(value.summary, "Array<Int>(length=3)")
        self.assertTrue(value.is_sequence)
        self.assertEqual(self.children(value), [("[0]", "1"), ("[1]", "-2"), ("[2]", "3")])
        strings = self.heap.array(self.heap.string_type, "Q", [self.heap.string("a"), 0])
        self.assertEqual(self.children(self.describe("varray", strings)), [("[0]", '"a"'), ("[1]", "null")])

    def test_enum(self):
        float_type = self.heap.type(values.HF64)
        constructors = [("Empty", []), ("Circle", [(float_type, "d"), (self.heap.string_type, "Q")])]
        name = self.heap.string("c")
        self.assertEqual(self.summary("venum", self.heap.enum("Shape", constructors, 0, [])), "Shape.Empty")
        circle = self.describe("venum", self.heap.enum("Shape", constructors, 1, [2.5, name]))
        self.assertEqual(circle.summary, 'Shape.Circle(2.5, "c")')
        self.assertEqual(self.children(circle), [("[0]", "2.5"), ("[1]", '"c"')])

    def test_boxes(self):
        heap = self.heap
        for kind, code, value, text in ((values.HI32, "i", -7, "-7"), (values.HI64, "q", 1 << 40, str(1 << 40)),
                                        (values.HF32, "f", 1.5, "1.5"), (values.HF64, "d", 3.25, "3.25"),
                                        (values.HBOOL, "?", True, "true")):
            self.assertEqual(self.summary("vdynamic", heap.box(heap.type(kind), code, value)), text)
        self.assertEqual(self.summary("vdynamic", heap.string("boxed")), '"boxed"')
        self.assertEqual(self.summary("vdynamic", 0), "null")

    def test_object_joins_nullable_fields(self):
        bool_type = self.heap.type(values.HBOOL)
        heap = self.heap
        fields = [("$inline:1:a:present", bool_type, 8), ("$inline:1:a:value", heap.int_type, 12),
                  ("$inline:1:b:present", bool_type, 9), ("$inline:1:b:value", heap.int_type, 16)]
        item_type = heap.class_type("Item", fields)
        address = heap.alloc(struct.pack("<QBB2xiii", item_type, 1, 0, 42, 0, 0))
        self.assertEqual(self.children(self.describe("hlc_obj_Item", address)), [("a", "42"), ("b", "null")])

    def test_inherited_fields(self):
        heap = self.heap
        base = heap.class_type("Base", [("id", heap.int_type, 8)])
        derived = heap.class_type("Derived", [("extra", heap.int_type, 12)], base)
        address = heap.alloc(struct.pack("<Qii", derived, 5, 9))
        value = self.describe("hlc_obj_Base", address)
        self.assertEqual(value.summary, "Derived")
        self.assertEqual(self.children(value), [("id", "5"), ("extra", "9")])

    def test_closure(self):
        heap = self.heap
        heap.functions[0x4000] = "hx_add"
        closure_type = heap.type(values.HFUN)
        bound = heap.box(heap.int_type, "i", 10)
        address = heap.alloc(struct.pack("<QQiiQ", closure_type, 0x4000, 1, 0, bound))
        self.assertEqual(self.summary("vclosure", address), "closure hx_add bound=10")

    def test_garbage_is_left_to_the_debugger(self):
        heap = self.heap
        junk = heap.alloc(struct.pack("<QQQ", 0xdeadbeef, 7, 7))
        broken = heap.alloc(struct.pack("<QQiiQ", heap.type(values.HARRAY), heap.int_type, 9, 2, 0))
        for type_name in ("hlc_obj_String", "varray", "venum", "vdynamic", "vclosure", "hx_bytes", "void", "hlc_obj_X"):
            for address in (0x10, junk):
                self.assertIsNone(self.describe(type_name, address), type_name)
        self.assertIsNone(self.describe("varray", broken))
        self.assertIsNone(self.describe("int", junk))


# ---- haxeon_lldb over mock SBValues ---------------------------------------------------------------------------------

class Type:
    def __init__(self, name, pointee=None):
        self.name, self.pointee = name, pointee

    def GetCanonicalType(self):
        return self

    def IsPointerType(self):
        return self.pointee is not None

    def GetPointeeType(self):
        return self.pointee

    def GetName(self):
        return self.name

    def GetPointerType(self):
        return Type(self.name + " *", self)

    def GetArrayType(self, size):
        return Type("%s[%d]" % (self.name, size))

    def IsValid(self):
        return True


class Symbol:
    def __init__(self, address):
        self.address = address

    def GetSymbol(self):
        return self

    def GetStartAddress(self):
        return self

    def GetLoadAddress(self, target):
        return self.address


class Invalid:
    def IsValid(self):
        return False


class Resolved:
    def GetFunction(self):
        return Invalid()

    def GetSymbol(self):
        return Invalid()


class Target:
    def __init__(self, heap):
        self.heap = heap

    def GetProcess(self):
        return self

    def GetAddressByteSize(self):
        return 8

    def GetByteOrder(self):
        return "little"

    def ReadMemory(self, address, size, error):
        try:
            return self.heap.read(address, size)
        except values.Unreadable:
            error.ok = False
            return None

    def FindSymbols(self, name):
        return [Symbol(self.heap.symbols[name])] if name in self.heap.symbols else []

    def ResolveLoadAddress(self, address):
        return Resolved()

    def GetBasicType(self, basic):
        return Type(basic)

    def FindFirstType(self, name):
        return Type(name)


class SBValue:
    def __init__(self, target, value_type, address=0, name="", data=None):
        self.target, self.type, self.address, self.name, self.data = target, value_type, address, name, data

    def GetNonSyntheticValue(self):
        return self

    def GetType(self):
        return self.type

    def GetTarget(self):
        return self.target

    def GetValueAsUnsigned(self, default):
        return self.address

    def GetNumChildren(self):
        return 1

    def GetChildAtIndex(self, index):
        return "raw child"

    def GetIndexOfChildWithName(self, name):
        return -1

    def CreateValueFromAddress(self, name, address, value_type):
        return SBValue(self.target, value_type, address, name)

    def CreateValueFromData(self, name, data, value_type):
        return SBValue(self.target, value_type, 0, name, data)


class FakeData:
    @staticmethod
    def CreateDataFromCString(order, size, text):
        data = FakeData()
        data.text = text
        return data

    def GetByteSize(self):
        return len(self.text) + 1


fake_lldb.SBData = FakeData


class Lldb(unittest.TestCase):
    def setUp(self):
        self.heap = Heap()
        self.target = Target(self.heap)

    def value(self, type_name, address):
        return SBValue(self.target, Type(type_name).GetPointerType(), address)

    def test_summaries(self):
        self.assertEqual(haxeon_lldb.summary(self.value("hlc_obj_String", self.heap.string("hi")), {}), '"hi"')
        self.assertEqual(haxeon_lldb.summary(self.value("struct varray", 0), {}), "null")
        self.assertEqual(haxeon_lldb.summary(self.value("void", self.heap.bytes(b"x")), {}),
                         "Bytes(length=1) 78 |x|")
        self.assertEqual(haxeon_lldb.summary(self.value("varray", 0x10), {}), "")

    def test_children(self):
        address = self.heap.array(self.heap.int_type, "i", [4, 5])
        provider = haxeon_lldb.SyntheticProvider(self.value("varray", address), {})
        provider.update()
        self.assertEqual(provider.num_children(), 2)
        self.assertEqual(provider.get_child_index("[1]"), 1)
        child = provider.get_child_at_index(1)
        self.assertEqual((child.name, child.type.name), ("[1]", "Int"))
        self.assertEqual(self.heap.i32(child.address), 5)
        self.assertIsNone(provider.get_child_at_index(2))

    def test_children_of_garbage_are_the_raw_ones(self):
        provider = haxeon_lldb.SyntheticProvider(self.value("varray", 0x10), {})
        provider.update()
        self.assertEqual(provider.num_children(), 1)
        self.assertEqual(provider.get_child_at_index(0), "raw child")

    def test_module_registers(self):
        commands = []
        debugger = types.SimpleNamespace(HandleCommand=commands.append)
        getattr(haxeon_lldb, "__lldb_init_module")(debugger, {})
        self.assertTrue(any("summary add" in c for c in commands))
        self.assertTrue(any("synthetic add" in c for c in commands))
        import re
        for name in ("vstring *", "hlc_obj_String *", "hx_bytes *", "void *", "varray *", "venum *", "vdynamic *",
                     "vclosure *"):
            self.assertRegex(name, haxeon_lldb.TYPE_PATTERN)
        self.assertIsNone(re.match(haxeon_lldb.TYPE_PATTERN, "int *"))


class Files(unittest.TestCase):
    def test_scripts_compile(self):
        with tempfile.TemporaryDirectory() as scratch:
            for name in ("haxeon_values", "haxeon_gdb", "haxeon_lldb"):
                py_compile.compile(os.path.join(TOOLS, name + ".py"), os.path.join(scratch, name + ".pyc"), doraise=True)

    def test_natvis(self):
        root = ET.parse(os.path.join(TOOLS, "haxeon.natvis")).getroot()
        namespace = "{http://schemas.microsoft.com/vstudio/debugger/natvis/2010}"
        self.assertEqual(root.tag, namespace + "AutoVisualizer")
        names = {element.get("Name") for element in root.iter() if element.tag in
                 (namespace + "Type", namespace + "AlternativeType")}
        for name in ("vstring", "hx_bytes", "varray", "vdynamic", "venum", "vclosure", "hlc_obj_String"):
            self.assertIn(name, names)


if __name__ == "__main__":
    unittest.main()
