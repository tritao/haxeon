"""LLDB summaries and synthetic children for Haxeon AOT builds (tools/debug/README.md).

    command script import path/to/haxeon_lldb.py

Importing it again replaces them. `frame variable -R value` shows the raw C value.
"""

import os
import sys

import lldb

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
# The scripts may sit in an installed SDK, where nothing is to be written.
_write_bytecode, sys.dont_write_bytecode = sys.dont_write_bytecode, True
import haxeon_values  # noqa: E402

sys.dont_write_bytecode = _write_bytecode

CATEGORY = "haxeon"

# The C pointer types the formatters take, as LLDB names them.
TYPE_PATTERN = (r"^(const )?(struct )?(vstring|hlc_obj_[A-Za-z0-9_$]+|hx_bytes|varray|venum|_venum|vdynamic|vclosure|"
                r"_vclosure|vvirtual|_vvirtual|vdynobj|hl_type|void) ?\*$")


class LldbMemory(haxeon_values.Memory):
    def __init__(self, target):
        self.target = target
        self.process = target.GetProcess()
        self.pointer_size = target.GetAddressByteSize()

    def read(self, address, size):
        if size == 0:
            return b""
        error = lldb.SBError()
        data = self.process.ReadMemory(address, size, error)
        if not error.Success() or data is None or len(data) != size:
            raise haxeon_values.Unreadable("cannot read %d bytes at 0x%x" % (size, address))
        return bytes(data)

    def symbol(self, name):
        for context in self.target.FindSymbols(name):
            address = context.GetSymbol().GetStartAddress().GetLoadAddress(self.target)
            if address != lldb.LLDB_INVALID_ADDRESS:
                return address
        return None

    def function_name(self, address):
        resolved = self.target.ResolveLoadAddress(address)
        function = resolved.GetFunction()
        if function.IsValid():
            return function.GetName()
        symbol = resolved.GetSymbol()
        return symbol.GetName() if symbol.IsValid() else None


def pointee_name(value_type):
    """The name of what a pointer type points to, or None when it is no pointer."""
    canonical = value_type.GetCanonicalType()
    if not canonical.IsPointerType():
        return None
    names = []
    # The typedef's name (`vstring` is an anonymous struct) and the struct's tag.
    for pointee in (value_type.GetPointeeType(), canonical.GetPointeeType()):
        name = pointee.GetName() or ""
        for prefix in ("const ", "struct "):
            if name.startswith(prefix):
                name = name[len(prefix):]
        names.append(name)
    for name in names:
        if name in haxeon_values.STRING_TYPES or name in haxeon_values.BYTES_TYPES or \
                name in haxeon_values.VALUE_TYPES or name in ("void", "hl_type") or name.startswith("hlc_obj_"):
            return name
    return None


def describe(valobj):
    """The `haxeon_values.Value` of an SBValue, or None to leave it to LLDB."""
    raw = valobj.GetNonSyntheticValue()
    name = pointee_name(raw.GetType())
    if name is None:
        return None
    decoder = haxeon_values.Decoder(LldbMemory(raw.GetTarget()))
    return haxeon_values.describe_pointer(decoder, name, raw.GetValueAsUnsigned(0))


def summary(valobj, internal_dict):
    # A formatter must never raise: LLDB would print the traceback in place of the value.
    try:
        value = describe(valobj)
        return "" if value is None else value.summary
    except Exception:  # noqa: BLE001
        return ""


BASIC_TYPES = {"i8": "eBasicTypeSignedChar", "u8": "eBasicTypeUnsignedChar", "i16": "eBasicTypeShort",
               "u16": "eBasicTypeUnsignedShort", "i32": "eBasicTypeInt", "u32": "eBasicTypeUnsignedInt",
               "i64": "eBasicTypeLongLong", "u64": "eBasicTypeUnsignedLongLong", "f32": "eBasicTypeFloat",
               "f64": "eBasicTypeDouble", "bool": "eBasicTypeBool"}


def child_type(target, ctype):
    if ctype in BASIC_TYPES:
        return target.GetBasicType(getattr(lldb, BASIC_TYPES[ctype]))
    if ctype in ("object", "type"):
        found = target.FindFirstType("vdynamic" if ctype == "object" else "hl_type")
        if found.IsValid():
            return found.GetPointerType()
    return target.GetBasicType(lldb.eBasicTypeVoid).GetPointerType()


class SyntheticProvider:
    """The elements, fields, entries or enum parameters of a value; the raw C members for anything else."""

    def __init__(self, valobj, internal_dict):
        self.valobj = valobj
        self.children = None

    def update(self):
        self.children = None
        try:
            value = describe(self.valobj)
            if value is not None and value.count:
                self.children = list(value.children())
        except Exception:  # noqa: BLE001
            self.children = None
        return False

    def has_children(self):
        return self.num_children() > 0

    def num_children(self):
        if self.children is None:
            return self.valobj.GetNumChildren()
        return len(self.children)

    def get_child_index(self, name):
        if self.children is None:
            return self.valobj.GetIndexOfChildWithName(name)
        for index, child in enumerate(self.children):
            if child.name == name:
                return index
        return -1

    def get_child_at_index(self, index):
        if self.children is None:
            return self.valobj.GetChildAtIndex(index)
        if not 0 <= index < len(self.children):
            return None
        try:
            return self.create(self.children[index])
        except Exception:  # noqa: BLE001
            return None

    def create(self, child):
        target = self.valobj.GetTarget()
        if child.text is None:
            return self.valobj.CreateValueFromAddress(child.name, child.address, child_type(target, child.ctype))
        # A value with no storage of its own: its text, as a C string.
        data = lldb.SBData.CreateDataFromCString(target.GetByteOrder(), target.GetAddressByteSize(), child.text)
        array = target.GetBasicType(lldb.eBasicTypeChar).GetArrayType(data.GetByteSize())
        return self.valobj.CreateValueFromData(child.name, data, array)


def __lldb_init_module(debugger, internal_dict):
    module = __name__
    debugger.HandleCommand('type summary add -w %s -x "%s" -F %s.summary' % (CATEGORY, TYPE_PATTERN, module))
    debugger.HandleCommand('type synthetic add -w %s -x "%s" -l %s.SyntheticProvider'
                           % (CATEGORY, TYPE_PATTERN, module))
    debugger.HandleCommand("type category enable %s" % CATEGORY)
