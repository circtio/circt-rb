"""Module boundaries, source declarations and structural connections."""
import re
from functools import cached_property

import pyslang as sv

from source_control import Processes
from source_expr import Unsupported, cast_width, sign_cast


def identifier(value):
    if not re.fullmatch(r"[a-zA-Z_][a-zA-Z_0-9$]*", value):
        raise Unsupported("Unsupported identifier " + repr(value))
    return value


def numeric(value):
    if not isinstance(value, sv.SVInt) or value.hasUnknown:
        raise Unsupported("Expected an integral two-state parameter")
    return int(value)


class Module(Processes):
    def __init__(self, translation, instance, name, syms, moore):
        super().__init__()
        self.unit = translation
        self.fail = translation.error
        self.instance = instance
        self.module = identifier(name)
        self.symbols = syms
        self.moore = moore
        self.ports = []
        self.bindings = {}
        self.unused = {}
        self.memory_initial = {}
        self.inverted = {}
        self.children = []
        self.wires = {}
        self.arrays = {}
        self.memories = {}
        self.initial = {}
        self.latches = set()
        self.comb = {}
        self.sequential = []
        self.writes = []
        self.instances = []
        self.drivers = {}
        self.fragments = {}
        self.positions = {}
        self.names = {}
        self.reserved = set()
        self.params = [p for p in instance.body.parameters if not p.isLocalParam]
        for symbol in syms:
            if isinstance(symbol, sv.ParameterSymbol):
                self.unit.check_constant(symbol)
        self.values = {p.name: numeric(p.value.value) for p in self.params}
        self.word_parameters = {}
        self.fixed_reason = None
        self.config = None

    def fixed(self, code, node):
        # Record the first failed generator check at its own source span.
        # An unparameterized module requires no explanation.
        loc = node.location if hasattr(node, "location") else node.sourceRange.start
        self.fixed_reason = {"code": code, **self.unit.position(loc)}
        return "fixed"

    def configuration(self):
        # A reusable module must have a source expression for every changing
        # width. Keep generated hierarchies, memories and selected fields fixed.
        if not self.params:
            return "fixed"
        for sym, _, child in self.children:
            if not self.forwards_width(sym, child):
                return self.fixed("child_instance", sym)
        for sym in self.symbols:
            if self.children and isinstance(sym, sv.ProceduralBlockSymbol):
                return self.fixed("child_instance", self.children[0][0])
            if isinstance(sym, (sv.GenerateBlockSymbol, sv.GenerateBlockArraySymbol)):
                return self.fixed("generate", sym)
            if isinstance(sym, sv.SubroutineSymbol):
                return self.fixed("subroutine", sym)
        defaults = {}
        for p in self.params:
            if not p.syntax or not p.syntax.initializer:
                return self.fixed("missing_default", p)
            text = str(p.syntax.initializer.expr).strip().replace("_", "")
            if not re.fullmatch(r"\d+", text):
                return self.fixed("nondecimal_default", p)
            defaults[identifier(p.name)] = int(text)
        # The same width rules apply to module declarations and block
        # temporaries, which Slang visits only inside procedural statements.
        words = {}

        def dimension_issue(sym):
            if sym.type.isUnpackedArray:
                return "unpacked_array"
            dims = self.dimensions(sym)
            if dims is None:
                return "named_type"
            if not dims or re.fullmatch(r"\[\d+:\d+\]", dims):
                return None
            param = re.fullmatch(r"\[(\w+)-1:0\]", dims)
            if not param or param[1] not in defaults:
                return "derived_dimension"
            words[sym] = param[1]
            return None

        for sym in self.symbols:
            if isinstance(sym, (sv.VariableSymbol, sv.NetSymbol)):
                issue = dimension_issue(sym)
                if issue:
                    return self.fixed(issue, sym)
        if not words:
            return self.fixed("no_width_parameter", self.params[0])
        unsafe = []

        def case_width(part):
            # Slang sizes the selector and every item together. Both the
            # value of '1 and exhaustiveness can change on a wider word.
            # Only inspect the comparisons. Branches can assign sized data.
            if isinstance(part, sv.NamedValueExpression) and (part.symbol in words or part.symbol in self.params):
                unsafe.append(("case_width", part))
            elif (isinstance(part, sv.ConversionExpression) and not part.isImplicit
                  and isinstance(cast_width(part, defaults), str)):
                unsafe.append(("case_width", part))

        def check(node):
            if unsafe or isinstance(node, sv.InstanceSymbol):
                return sv.VisitAction.Skip
            if isinstance(node, sv.VariableDeclStatement):
                issue = dimension_issue(node.symbol)
                if issue:
                    unsafe.append((issue, node.symbol))
            if isinstance(node, sv.CaseStatement):
                node.expr.visit(case_width)
                for item in node.items:
                    for expr in item.expressions:
                        expr.visit(case_width)
            if isinstance(node, sv.ElementSelectExpression):
                unsafe.append(("bit_select", node))
            if isinstance(node, sv.ForLoopStatement):
                unsafe.append(("loop", node))
            if isinstance(node, (sv.GenerateBlockSymbol, sv.GenerateBlockArraySymbol)):
                unsafe.append(("generate", node))
            if isinstance(node, sv.CallExpression) and not sign_cast(node):
                unsafe.append(("function_call", node))
            if (isinstance(node, sv.ConversionExpression) and not node.isImplicit
                    and cast_width(node, defaults) is None):
                unsafe.append(("derived_cast_width", node))
            if isinstance(node, sv.RangeSelectExpression) and not self.whole_vector(node):
                unsafe.append(("part_select", node))
            if isinstance(node, sv.ReplicationExpression):
                if not (isinstance(node.count, sv.NamedValueExpression)
                        and node.count.symbol in self.params and node.concat.type.bitWidth == 1):
                    unsafe.append(("replication", node))
            if isinstance(node, sv.ConcatenationExpression):
                def sized_part(part):
                    if isinstance(part, sv.NamedValueExpression) and part.symbol in words:
                        unsafe.append(("variable_width_concat", part))
                node.visit(sized_part)
            if isinstance(node, sv.ParameterSymbol) and node.isLocalParam:
                unsafe.append(("local_parameter", node))

        self.instance.body.visit(check)
        if unsafe:
            return self.fixed(*unsafe[0])
        # Ruby parameters do not truncate. A packed type (including a
        # typedef) or a narrow integer can change WIDTH=9 into WIDTH=1.
        for p in self.params:
            syntax = p.declaredType.typeSyntax
            if isinstance(syntax, sv.ImplicitTypeSyntax) and not syntax.dimensions:
                # A decimal default can inherit a different width or sign
                # from an override. These affect arithmetic on the value.
                signed = syntax.signing.kind != sv.TokenKind.UnsignedKeyword
                if (p.type.bitWidth != 32 or p.type.isSigned != signed) and p.name in self.data_parameters:
                    return self.fixed("typed_parameter", p)
                continue
            if not (p.type.isPredefinedInteger and p.type.bitWidth >= 32):
                return self.fixed("typed_parameter", p)
        self.original_defaults = defaults
        # Standalone use of any imported specialization must reproduce
        # its effective interface. Retain the declarations in provenance.
        self.word_parameters = words
        self.parameters = self.values.copy()
        return "reusable"

    @cached_property
    def data_parameters(self):
        """Find parameters whose types affect data, including forwarded uses."""
        used = set()

        def read(node):
            if isinstance(node, sv.InstanceSymbol):
                return sv.VisitAction.Skip
            if isinstance(node, sv.ReplicationExpression) and isinstance(node.count, sv.NamedValueExpression):
                node.concat.visit(read)
                return sv.VisitAction.Skip
            if self.whole_vector(node):
                node.value.visit(read)
                return sv.VisitAction.Skip
            if isinstance(node, sv.NamedValueExpression) and node.symbol in self.params:
                used.add(node.symbol.name)

        self.instance.body.visit(read)
        for instance, _, child in self.children:
            for conn in instance.portConnections:
                if conn.expression is not None:
                    conn.expression.visit(read)
            for p in instance.body.parameters:
                if p.isOverridden and p.initializer is not None and p.name in child.data_parameters:
                    p.initializer.visit(read)
        return used

    def forwards_width(self, sym, child):
        # Use the actual at this site, not the first instance of a shared
        # Moore specialization. Slang resolves named and positional arguments.
        if (child.config != "reusable" or child.children or sym.arrayPath
                or sym.definition == self.instance.definition or len(self.params) != 1 or len(child.params) != 1):
            return False
        parent = self.params[0]
        formal = next(p for p in sym.body.parameters if not p.isLocalParam)
        actual = formal.initializer
        if (not formal.isOverridden or not isinstance(actual, sv.NamedValueExpression) or actual.symbol != parent
                or any(str(p.declaredType.typeSyntax).strip() for p in (parent, formal))):
            return False

        # Equal widths at one elaboration do not prove equal width formulas.
        # Permit only scalar controls and complete, identically sized words.
        word = False
        for conn in sym.portConnections:
            port = conn.port
            expr = conn.expression
            if port.direction.name == "Out":
                if not isinstance(expr, sv.AssignmentExpression) or not isinstance(expr.right, sv.EmptyArgumentExpression):
                    return False
                expr = expr.left
            if self.whole_vector(expr):
                expr = expr.value
            if (not isinstance(expr, sv.NamedValueExpression) or expr.symbol not in self.symbols
                    or not isinstance(expr.symbol, (sv.VariableSymbol, sv.NetSymbol))
                    or expr.type.bitWidth != port.type.bitWidth or expr.type.isSigned != port.type.isSigned):
                return False
            dims = self.dimensions(expr.symbol), child.dimensions(port.internalSymbol)
            if dims == (f"[{parent.name}-1:0]", f"[{formal.name}-1:0]"):
                word = True
            elif dims != ("", "") or port.type.bitWidth != 1:
                return False
        return word

    def dimensions(self, sym):
        # A local alias can carry the parameter even when the variable
        # declaration has no packed dimensions of its own. Do not bind a
        # package parameter by spelling, or drop dimensions on the alias.
        decl = sym.declaredType
        while isinstance(decl.typeSyntax, sv.NamedTypeSyntax):
            alias = decl.type
            if not isinstance(alias, sv.TypeAliasType) or alias not in self.symbols:
                return None
            decl = alias.targetType
        syntax = decl.typeSyntax
        # type(expr) and other indirect types can hide a changing width
        # even when there are no packed dimensions at the use site.
        if not isinstance(syntax, (sv.ImplicitTypeSyntax, sv.IntegerTypeSyntax)):
            return None
        return re.sub(r"\s+", "", str(syntax.dimensions))

    def whole_vector(self, expr):
        if not isinstance(expr, sv.RangeSelectExpression) or expr.selectionKind.name != "Simple":
            return False
        if not isinstance(expr.value, sv.NamedValueExpression):
            return False
        dims = self.dimensions(expr.value.symbol)
        selection = re.sub(r"\s+", "", f"[{expr.left.syntax}:{expr.right.syntax}]")
        return dims == selection and re.fullmatch(r"\[\w+-1:0\]", dims) is not None

    def whole_target(self, expr):
        return expr.value if self.parameters and self.whole_vector(expr) else expr

    def bits(self, sym):
        return self.word_parameters.get(sym, sym.type.bitWidth)

    def name(self, sym):
        if sym not in self.names:
            prefix = self.instance.hierarchicalPath + "."
            full = sym.hierarchicalPath
            if not full.startswith(prefix):
                self.fail(sym, "Unsupported cross-module reference " + full)
            name = re.sub(r"\[(\d+)\]", r"_\1", full[len(prefix):]).replace(".", "_")
            identifier(name)
            if name in self.reserved:
                self.fail(sym, "Two source declarations share the target name " + name)
            self.names[sym] = name
            self.reserved.add(name)
        return self.names[sym]

    def port(self, sym, port):
        if port["direction"] not in ("in", "out") or not sym.internalSymbol:
            self.fail(sym, "Only named input and output ports are supported")
        name = self.name(sym.internalSymbol)
        if name != sym.name:
            self.fail(sym, "Port aliases require an explicit connection")
        width = self.bits(sym.internalSymbol)
        self.widths[name] = width
        self.ports.append((port["direction"], name, width, sym.type.isSigned))

    def wire(self, name, width):
        self.widths[name] = width
        self.wires[name] = width

    def bridge(self, base, bits):
        name = base
        serial = 1
        while name in self.reserved:
            serial += 1
            name = f"{base}_{serial}"
        self.reserved.add(name)
        self.wire(name, bits)
        return name

    def indexed_writes(self):
        # A small array can be a bank of wires connecting child instances.
        # Only a procedural write through an index needs a memory write port.
        result = set()
        induction = set()

        def visit(node):
            if isinstance(node, sv.ForLoopStatement):
                induction.update(node.loopVars)
                for init in node.initializers:
                    if isinstance(init, sv.AssignmentExpression) and isinstance(init.left, sv.NamedValueExpression):
                        induction.add(init.left.symbol)
            if not isinstance(node, sv.AssignmentExpression) or not isinstance(node.left, sv.ElementSelectExpression):
                return
            target = node.left
            if (not isinstance(target.value, sv.NamedValueExpression) or not target.value.type.isUnpackedArray
                    or target.selector.constant is not None):
                return

            # Loop counters become constants on unrolling. Leaving these
            # banks split preserves per-word assignment order, e.g. LRU ways.
            def variable(expr):
                if (isinstance(expr, sv.NamedValueExpression) and expr.symbol not in induction and
                        not isinstance(expr.symbol, (sv.ParameterSymbol, sv.EnumValueSymbol))):
                    result.add(target.value.symbol)
            target.selector.visit(variable)

        if any(isinstance(sym, sv.VariableSymbol) and sym.type.isUnpackedArray and sym.type.fixedRange.width <= 8
               for sym in self.symbols):
            for sym in self.symbols:
                if isinstance(sym, sv.ProceduralBlockSymbol):
                    induction.clear()
                    sym.body.visit(visit)
        return result

    def declare(self, sym, indexed_writes):
        name = self.name(sym)
        if sym.type.isUnpackedArray:
            bounds = sym.type.fixedRange
            if min(bounds.left, bounds.right) != 0 or not sym.type.elementType.isIntegral:
                self.fail(sym, "Expected a zero-based array of integral words")
            width = sym.type.elementType.bitWidth
            if bounds.width <= 8 and sym not in indexed_writes:
                self.arrays[name] = [self.bridge(f"{name}_{i}", width) for i in range(bounds.width)]
            else:
                self.memories[name] = (bounds.width, width)
        elif name not in self.widths:
            if not sym.type.isIntegral:
                self.fail(sym, "Non-integral type " + str(sym.type))
            self.wire(name, self.bits(sym))

    def array_read(self, expr):
        name = self.name(expr.value.symbol)
        index = self.expr(expr.selector)
        if name in self.memories:
            depth, bits = self.memories[name]
            value = self.add("read", bits, name, index)
            # A blocking write is visible to later statements in this
            # process on the same edge. The memory ports still commit once
            # per edge, under the original guard and in declaration order.
            for en, addr, data in self.forwarding.get(name, ()):
                address = self.ref(addr)
                span = max(self.width(index), self.width(address))
                read, written = self.resized(index, span), self.resized(address, span)
                match = self.binary("==", 1, read, written)
                if depth < 1 << span:
                    valid = self.binary("ule", 1, written, self.literal(depth - 1, span))
                    match = self.binary("&", 1, match, valid)
                hit = self.binary("&", 1, self.ref(en), match)
                value = self.mux(hit, self.ref(data), value)
            return value
        items = self.arrays[name]
        selector = self.number(index)
        if selector is not None:
            return self.ref(items[selector])
        value = self.ref(items[0])
        for i, item in enumerate(items[1:], 1):
            test = self.binary("==", 1, index, self.literal(i, self.width(index)))
            value = self.mux(test, self.ref(item), value)
        return value

    def bind(self, sym, ident, child):
        ident = identifier(ident.replace(".", "_"))
        links = []
        for connection in sym.portConnections:
            port = connection.port
            expr = connection.expression
            incoming = port.direction.name == "In"
            bits = port.type.bitWidth
            if expr is None and not incoming:
                continue
            if incoming:
                if expr is None:
                    key = f"{sym.definition.name}.{port.name}"
                    level = self.unit.req.get("bindings", {}).get(key)
                    if level is None:
                        self.fail(sym, f"Open input {ident}.{port.name} needs an explicit two-state binding for {key}")
                    if not 0 <= level < (1 << bits):
                        self.fail(sym, f"Binding {key} does not fit in {bits} bits")
                    self.bindings[f"{ident}.{port.name}"] = level
                    value = self.literal(level, bits)
                else:
                    value = self.expr(expr)
                if self.nodes[value][0] == "signal":
                    wire = self.nodes[value][2]
                else:
                    wire = self.bridge(f"{ident}_{port.name}", bits)
                    self.comb[wire] = self.resized(value, bits, port.type.isSigned)
            else:
                if not isinstance(expr, sv.AssignmentExpression):
                    self.fail(expr, "Expected an assignable output port connection")
                target = self.whole_target(expr.left)
                if isinstance(target, sv.NamedValueExpression) and target.type.bitWidth == bits:
                    wire = self.name(target.symbol)
                    self.driver(wire, expr)
                else:
                    wire = self.bridge(f"{ident}_{port.name}", bits)
                    self.driver(wire, expr)
                    value = self.resized(self.ref(wire), target.type.bitWidth, port.type.isSigned)
                    self.continuous(target, value)
            links.append(("in" if incoming else "out", port.name, wire))
        overrides = child.values if child.parameters else {}
        if self.parameters:
            overrides = {child.params[0].name: self.params[0].name}
        self.instances.append((ident, child.module, overrides, links))

    def driver(self, name, node):
        if name in self.drivers:
            self.fail(node, "Multiple drivers for " + name)
        self.drivers[name] = node

    def continuous(self, target, value):
        for name, low, width, fragment in self.pieces(target, value):
            bits = self.widths[name]
            if low == 0 and width == bits:
                self.driver(name, target)
                self.comb[name] = fragment
            else:
                self.fragments.setdefault(name, []).append((low, width, fragment, target))
            self.positions[name] = self.unit.position(target.sourceRange.start)

    def consumed(self):
        """Find actual read bits before joining net fragments left open in RTL."""
        masks = {p: -1 for direction, p, *_ in self.ports if direction == "out"}
        masks.update({wire: -1 for _, _, _, links in self.instances for d, _, wire in links if d == "in"})
        roots = list(self.comb.values())
        for seq in self.sequential:
            roots.extend(seq["assignments"].values())
            masks[seq["clock"]] = -1
            if "reset" in seq:
                masks[seq["reset"]] = -1
        for _, *pins in self.writes:
            masks.update({pin: -1 for pin in pins})
        roots.extend(value for entries in self.fragments.values() for _, _, value, _ in entries)
        return self.signal_reads(roots, masks)

    def signal_reads(self, roots, masks, memories=False):
        visited = set()
        while roots:
            key = roots.pop()
            if key in visited:
                continue
            visited.add(key)
            op, width, *args = self.nodes[key]
            if op == "signal":
                masks[args[0]] = -1
            elif op == "part" and self.nodes[args[0]][0] == "signal":
                name = self.nodes[args[0]][2]
                masks[name] = masks.get(name, 0) | (((1 << width) - 1) << args[1])
            elif op in ("part", "repeat"):
                roots.append(args[0])
            elif op == "read":
                if memories:
                    masks[args[0]] = -1
                roots.append(args[1])
            elif op not in ("literal", "parameter"):
                roots.extend(args)
        return masks

    def connect_fragments(self):
        masks = self.consumed()
        parts = {}
        split = set()
        for name, entries in self.fragments.items():
            values = []
            expected = 0
            for offset, width, value, target in sorted(entries, key=lambda item: item[0]):
                if offset < expected:
                    self.fail(target, f"Overlapping assignments to {name} at bit {offset}")
                if offset > expected:
                    values.insert(0, self.unused_range(masks, name, expected, offset, target))
                # A later bit can depend on the value assigned to an
                # earlier bit. A single RHS reading the reassembled bus
                # would introduce a spurious combinational cycle in FIRRTL.
                if self.nodes[value][0] not in ("signal", "literal"):
                    part = self.bridge(f"{name}_{offset + width - 1}_{offset}", width)
                    self.comb[part] = value
                    split.add(part)
                    value = self.ref(part)
                parts.setdefault(name, []).append((offset, width, value))
                values.insert(0, value)
                expected = offset + width
            if expected != self.widths[name]:
                values.insert(0, self.unused_range(masks, name, expected, self.widths[name], target))
            self.driver(name, target)
            self.comb[name] = self.cat(values)
        if parts:
            self.route_slices(parts)
            self.route_masked_bits(split)
        self.check_sources(masks)

    def route_concats(self):
        # A single continuous assignment can also assemble unrelated
        # lanes. A downstream port reading a slice must not depend on
        # every lane of the packed word (e.g. a serial scan chain).
        slices = {}
        for i, node in enumerate(self.nodes):
            if node[0] != "part":
                continue
            _, width, source, low = node
            parent = self.nodes[source]
            if parent[0] == "signal" and parent[2] in self.comb:
                value = self.comb[parent[2]]
                if self.nodes[value][0] == "cat":
                    slices.setdefault(parent[2], []).append((i, low, width))
        if not slices:
            return

        # Keep named wires in the editable source unless the packed
        # dependency can lead back to the same wire. Conservatively
        # consider unregistered child outputs dependent on their inputs.
        edges = {}
        for (_, _, child), (_, _, _, links) in zip(self.children, self.instances):
            registers = {name for seq in child.sequential for name in seq["assignments"]}
            inputs = {wire for d, _, wire in links if d == "in"}
            edges.update({wire: inputs for d, pin, wire in links if d == "out" and pin not in registers})
        self.projections.clear()
        for name, entries in slices.items():
            if self.has_feedback(name, edges):
                for i, low, width in entries:
                    self.nodes[i] = self.nodes[self.project(self.comb[name], low, width)]

    def has_feedback(self, name, edges):
        seen, pending = set(), [name]
        while pending:
            wire = pending.pop()
            if wire in seen:
                continue
            seen.add(wire)
            if wire not in edges and wire in self.comb:
                edges[wire] = self.signal_reads([self.comb[wire]], {}).keys()
            inputs = edges.get(wire, ())
            if name in inputs:
                return True
            pending.extend(inputs)
        return False

    def route_slices(self, parts):
        # Replace a selection with the overlapping pieces. Preserve the
        # original node index so all consumers share the same edit.
        for i in range(len(self.nodes)):
            node = self.nodes[i]
            if node[0] != "part":
                continue
            _, width, operand, low = node
            parent = self.nodes[operand]
            if parent[0] != "signal" or parent[2] not in parts:
                continue
            items = []
            for start, size, data in parts[parent[2]]:
                left, right = max(start, low), min(start + size, low + width)
                if left < right:
                    items.insert(0, self.part(data, left - start, right - left))
            if items and sum(self.width(item) for item in items) == width:
                self.nodes[i] = self.nodes[self.cat(items)]

    def route_masked_bits(self, split):
        # A slice can span multiple independently selected lanes. Push
        # sub-slices back through the bitwise mask, preserving independence
        # even when an input bit is driven by a different output lane.
        for i in range(len(self.nodes)):
            node = self.nodes[i]
            if node[0] != "part":
                continue
            _, width, source, offset = node
            parent = self.nodes[source]
            if parent[0] == "signal" and parent[2] in split:
                value = self.comb[parent[2]]
                self.nodes[i] = self.nodes[self.project(value, offset, width)]

    def project(self, value, offset, width):
        if width == self.width(value):
            return value
        # Successive guarded assignments often share both arms of a mux.
        # Traverse their DAG once per slice, not once per control path.
        key = value, offset, width
        if key not in self.projections:
            self.projections[key] = self.project_slice(value, offset, width)
        return self.projections[key]

    def project_slice(self, value, offset, width):
        op, bits, *args = self.nodes[value]
        if op == "mux" and self.split_targets:
            return self.mux(args[0], self.project(args[1], offset, width), self.project(args[2], offset, width))
        if op in ("&", "^", "|", "~"):
            return self.add(op, width, *(self.project(arg, offset, width) for arg in args))
        if op == "repeat" and self.width(args[0]) == 1:
            return args[0] if width == 1 else self.add("repeat", width, args[0], width)
        if op == "cat":
            items = []
            start = 0
            for arg in reversed(args):
                stop = start + self.width(arg)
                left, right = max(start, offset), min(stop, offset + width)
                if left < right:
                    items.insert(0, self.project(arg, left - start, right - left))
                start = stop
            return self.cat(items)
        return self.part(value, offset, width)

    def check_sources(self, masks):
        inputs = {port for direction, port, *_ in self.ports if direction == "in"}
        missing = masks.keys() - self.drivers.keys() - inputs - self.comb.keys()
        for name in sorted(missing):
            key = f"{self.instance.definition.name}.{name}"
            value = self.unit.req.get("bindings", {}).get(key)
            if value is None:
                self.fail(self.instance.definition, "Undriven signal " + key)
            bits = self.widths[name]
            if not 0 <= value < (1 << self.values.get(bits, bits)):
                self.fail(self.instance.definition, "Binding does not fit " + key)
            self.bindings[name] = value
            self.comb[name] = self.literal(value, bits)

    def unused_range(self, masks, name, start, stop, node):
        if (masks.get(name, 0) >> start) & ((1 << (stop - start)) - 1):
            self.fail(node, f"Undriven bits of {name}[{stop - 1}:{start}] are read")
        self.unused.setdefault(name, []).append([stop - 1, start])
        return self.literal(0, stop - start)

    def translate(self):
        procs = list(self.moore["processes"])
        indexed_writes = self.indexed_writes()
        for sym in self.symbols:
            if isinstance(sym, (sv.NetSymbol, sv.ContinuousAssignSymbol)) and sym.delay:
                self.fail(sym.delay, "Propagation delays are unsupported in cycle simulation")
            if isinstance(sym, sv.PrimitiveInstanceSymbol):
                self.fail(sym, "Primitive instance requires an explicit RTL model")
            if isinstance(sym, (sv.VariableSymbol, sv.NetSymbol)):
                self.declare(sym, indexed_writes)
        for sym in self.symbols:
            if isinstance(sym, sv.ContinuousAssignSymbol):
                a = sym.assignment
                self.continuous(a.left, self.rhs(a.left, a.right))
            elif isinstance(sym, sv.NetSymbol) and sym.initializer:
                name = self.name(sym)
                self.driver(name, sym)
                self.comb[name] = self.assignment_value(sym.initializer, self.widths[name])
                self.positions[name] = self.unit.position(sym.location)
            elif isinstance(sym, (sv.PortSymbol, sv.VariableSymbol)) and sym.initializer:
                # Slang records an ANSI output initializer on the port
                # instead of its internal variable. Input defaults belong
                # to the connection and cannot initialize register state.
                if isinstance(sym, sv.PortSymbol) and sym.direction.name != "Out":
                    continue
                variable = sym.internalSymbol if isinstance(sym, sv.PortSymbol) else sym
                if not isinstance(variable, sv.VariableSymbol):
                    self.fail(sym, "Only variable outputs can have an initial value")
                name = self.name(variable)
                bits = self.widths[name]
                literal = self.expr(sym.initializer, bits if isinstance(bits, str) else None)
                value = self.reset_value(literal)
                if value is None:
                    self.fail(sym, "Initial value must be constant")
                self.initial[name] = value
            elif isinstance(sym, sv.ProceduralBlockSymbol):
                self.process(sym, procs)
        if procs:
            self.fail(self.instance.definition, "Unmatched Moore process")
        for sym, ident, child in self.children:
            self.bind(sym, ident, child)
        # Initial blocks can follow the clocked processes in source order.
        for seq in self.sequential:
            seq["initial_values"] = {key: self.initial[key] for key in seq["assignments"] if key in self.initial}
        self.connect_fragments()
        position = self.unit.position(self.instance.definition.location)
        startup = sorted(self.latches | {name for seq in self.sequential for name in seq["assignments"]
                                          if name not in self.initial})
        metadata = {**position, "definition": self.instance.definition.name, "configuration": self.config,
                    **({"fixed_reason": self.fixed_reason} if self.fixed_reason else {}),
                    **({"declared_defaults": self.original_defaults} if self.parameters else {}),
                    "parameters": self.values, "startup_unknown": startup, "locations": self.positions,
                    "instances": {n: mod for n, mod, _, _ in self.instances},
                    **({"level_sensitive": sorted(self.latches)} if self.latches else {}),
                    **({"bindings": self.bindings} if self.bindings else {}),
                    **({"unused_bits": self.unused} if self.unused else {}),
                    "signed_ports": [n for _, n, _, signed in self.ports if signed]}
        return ({"name": self.module, "position": position, "configuration": self.config,
                 "constants": self.constants, "parameters": self.parameters, "ports": self.ports, "wires": self.wires, "nodes": self.nodes,
                 "instances": self.instances, "memories": self.memories, "writes": self.writes,
                 "memory_initial": self.memory_initial, "sequential": self.sequential, "behavior": self.comb}, metadata)
