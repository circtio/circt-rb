"""Slang statements to prioritized data flow with explicit register boundaries."""
import pyslang as sv

from source_expr import Expressions


class Processes(Expressions):
    def __init__(self):
        super().__init__()
        self.begin()
        self.call_stack = set()

    def begin(self):
        self.reads = {}
        self.pending = {}
        self.assigned = {}
        self.guard = self.literal(1, 1)
        self.local_vars = set()
        self.clock = None
        self.initializing = False
        self.induction = set()
        # Unlike assigned (intersection over paths), written includes
        # every bit this process might drive, even on only one path.
        self.written = {}
        self.partial_targets = set()
        self.split_targets = set()
        self.projections = {}
        self.forwarding = {}

    def rhs(self, target, expr):
        target = self.whole_target(target)
        size = self.bits(target.symbol) if isinstance(target, sv.NamedValueExpression) else target.type.bitWidth
        return self.assignment_value(expr, size)

    def assignment_value(self, expr, size):
        value = self.expr(expr, size if self.parameters else None)
        return self.resized(value, size, expr.type.isSigned)

    def packed_target(self, target):
        """Add enclosing packed offsets without spilling into the next lane."""
        index = self.select(target)
        base = target.value
        while isinstance(base, (sv.ElementSelectExpression, sv.RangeSelectExpression)):
            if base.value.type.isUnpackedArray:
                self.fail(target, "Partial writes to unpacked array elements are unsupported")
            outer = self.select(base)
            total = base.value.type.bitWidth
            bits = max(self.width(index), self.width(outer), total.bit_length())
            index = self.resized(index, bits)
            outer = self.resized(outer, bits)
            fits = self.binary("ule", 1, index, self.literal(base.type.bitWidth - target.type.bitWidth, bits))
            valid = self.binary("ule", 1, outer, self.literal(total - base.type.bitWidth, bits))
            index = self.mux(self.binary("&", 1, fits, valid), self.binary("+", bits, outer, index),
                             self.literal(total, bits))
            base = base.value
        if not isinstance(base, sv.NamedValueExpression):
            self.fail(target, "Expected a named packed assignment target")
        return self.name(base.symbol), index

    def pieces(self, target, value, blocking=False):
        target = self.whole_target(target)
        if isinstance(target, sv.ConcatenationExpression):
            low = 0
            for item in reversed(target.operands):
                width = item.type.bitWidth
                yield from self.pieces(item, self.part(value, low, width), blocking)
                low += width
        elif isinstance(target, sv.NamedValueExpression):
            name = self.name(target.symbol)
            yield name, 0, self.widths[name], value
        elif isinstance(target, (sv.ElementSelectExpression, sv.RangeSelectExpression)):
            if target.value.type.isUnpackedArray:
                if not isinstance(target.value, sv.NamedValueExpression):
                    self.fail(target, "Nested unpacked array assignment")
                name = self.name(target.value.symbol)
                index = self.expr(target.selector)
                if name in self.memories:
                    self.memory_write(target, name, index, value, blocking)
                    return
                offset = self.number(index)
                if offset is None:
                    self.fail(target, "Variable write to a split array")
                item = self.arrays[name][offset]
                yield item, 0, self.widths[item], value
            else:
                name, index = self.packed_target(target)
                low = self.number(index)
                yield name, low if low is not None else ("dynamic", index), target.type.bitWidth, value
        else:
            self.fail(target, "Unsupported assignment target " + target.kind.name)

    def memory_write(self, target, name, index, value, blocking):
        if self.initializing:
            offset = self.number(index)
            word = self.number(value)
            depth, _ = self.memories[name]
            if offset is None or offset >= depth or word is None:
                self.fail(target, "Expected constant memory initialization")
            self.memory_initial.setdefault(name, [0] * depth)[offset] = word
            return
        if not self.clock:
            self.fail(target, "Memory updates require a clock")
        bits = self.memories[name][1]
        wires = []
        for port, data in (("en", self.guard), ("addr", index), ("data", self.resized(value, bits))):
            node = self.nodes[data]
            if node[0] == "signal":
                wire = node[2]
            else:
                wire = self.bridge(f"{name}_write_{port}", self.width(data))
                self.comb[wire] = data
            wires.append(wire)
        self.writes.append((name, self.clock, *wires))
        if blocking:
            self.forwarding.setdefault(name, []).append(wires)

    def insert(self, name, prior, low, width, value):
        bits = self.width(prior)
        if isinstance(low, tuple):
            index = low[1]
            ones = self.literal((1 << width) - 1, bits)
            mask = self.binary("<<", bits, ones, index)
            kept = self.binary("&", bits, prior, self.negate(mask))
            new = self.binary("<<", bits, self.resized(value, bits), index)
            return self.binary("|", bits, kept, new)
        parts = []
        # Keep references to state and word defaults shared. Expanding
        # each write through older ones can unfold an entire CAM per bit.
        select = self.project if name in self.split_targets else self.part
        if low + width < bits:
            parts.append(select(prior, low + width, bits - low - width))
        parts.append(value)
        if low:
            parts.append(select(prior, 0, low))
        return self.cat(parts)

    def assign(self, expr):
        if isinstance(expr, sv.UnaryExpression) and expr.op.name in (
                "Preincrement", "Postincrement", "Predecrement", "Postdecrement"):
            target = expr.operand
            previous = self.expr(target)
            # Use the word's symbolic width, not its first elaboration.
            width = self.width(previous)
            op = "+" if "increment" in expr.op.name else "-"
            value = self.binary(op, width, previous, self.literal(1, width))
            dest = self.reads
        elif isinstance(expr, sv.AssignmentExpression):
            if expr.timingControl or expr.isCompound:
                self.fail(expr, "Delayed or compound assignment")
            target = expr.left
            value = self.rhs(target, expr.right)
            dest = self.pending if expr.isNonBlocking else self.reads
        else:
            self.fail(expr, "Expected an assignment")
        for name, low, width, fragment in self.pieces(target, value, blocking=dest is self.reads):
            bits = self.widths[name]
            if low == 0 and width == bits:
                self.assigned[name] = -1
                self.written[name] = -1
            else:
                self.partial_targets.add(name)
                if isinstance(low, tuple):
                    self.written[name] = -1
                else:
                    mask = ((1 << width) - 1) << low
                    self.written[name] = self.written.get(name, 0) | mask
                    self.assigned[name] = self.assigned.get(name, 0) | mask
                old = dest.get(name)
                if old is None:
                    external = (self.clock and name not in self.local_vars) or name in self.split_targets
                    old = self.ref(name) if external else self.literal(0, bits)
                fragment = self.insert(name, old, low, width, fragment)
            dest[name] = fragment

    def fork(self, test, yes, no):
        flag = self.number(test)
        if flag is not None:
            return yes() if flag else no()
        state = self.enter_alternative(test, yes)
        no()
        self.merge_alternative(*state)

    def enter_alternative(self, test, yes):
        """Evaluate the true branch and set up the false branch."""
        old = self.reads, self.pending, self.assigned
        guard = self.guard

        def branch(condition):
            self.reads, self.pending, self.assigned = (part.copy() for part in old)
            self.guard = self.binary("&", 1, guard, condition)

        branch(test)
        yes()
        taken = self.reads, self.pending, self.assigned
        branch(self.negate(test))
        return test, old, taken, guard

    def merge_alternative(self, test, old, taken, guard):
        other = self.reads, self.pending, self.assigned
        self.guard = guard
        self.reads, self.pending, self.assigned = old
        for result, t, f in zip(old[:2], taken[:2], other[:2]):
            for name in dict.fromkeys([*t, *f]):
                if t.get(name) == f.get(name):
                    result[name] = t[name]
                else:
                    default = self.ref(name)
                    result[name] = self.mux(test, t.get(name, default), f.get(name, default))
        for name, mask in taken[2].items():
            self.assigned[name] = mask & other[2].get(name, 0)

    def case_match(self, selector, expr, mode):
        """Only ignore wildcard positions in constant case items.

        A selector still goes through the ordinary two-state expression
        reader. X/Z in data, arithmetic and four-state tests stay errors.
        """
        if mode == "Normal":
            return self.binary("==", 1, selector, self.expr(expr))
        ctx = sv.ASTContext(self.instance.body, sv.LookupLocation.max)
        constant = expr.eval(sv.EvalContext(ctx))
        if not constant or not constant.hasUnknown():
            return self.binary("==", 1, selector, self.expr(expr))

        def label(part):
            if isinstance(part, sv.NamedValueExpression):
                self.unit.require_two_state(part)
            elif isinstance(part, sv.ConversionExpression) and part.isImplicit:
                return
            elif not isinstance(part, (sv.IntegerLiteral, sv.UnbasedUnsizedIntegerLiteral,
                                       sv.ConcatenationExpression)):
                self.fail(part, "Expected a literal wildcard pattern")

        expr.visit(label)
        bits = expr.type.bitWidth
        pattern = constant.value
        if (not isinstance(pattern, sv.SVInt) or bits != self.width(selector) or self.parameters
                or (mode == "WildcardJustZ" and pattern.countXs())):
            self.fail(expr, "Expected a fixed-width wildcard pattern without casez X bits")
        mask = data = 0
        for i in range(bits):
            if not pattern[i].isUnknown:
                mask |= 1 << i
                data |= int(pattern[i]) << i
        if not mask:
            return self.literal(1, 1)
        masked = self.binary("&", bits, selector, self.literal(mask, bits))
        return self.binary("==", 1, masked, self.literal(data, bits))

    def case(self, stmt, selector):
        mode = stmt.condition.name
        if mode not in ("Normal", "WildcardXOrZ", "WildcardJustZ"):
            self.fail(stmt, "Unsupported case condition " + mode)
        # Evaluate each arm under the unmatched guard, then join inside out.
        # This preserves first-match priority, including overlapping wildcard
        # patterns, without recursing through large generated lookup tables.
        alternatives = []
        for index, item in enumerate(stmt.items):
            if mode == "Normal" and index == len(stmt.items) - 1 and stmt.defaultCase is None:
                values = {self.number(self.expr(e)) for group in stmt.items for e in group.expressions}
                if None not in values and len(values) == 1 << stmt.expr.type.bitWidth:
                    self.statement(item.stmt)
                    break
            match = self.literal(0, 1)
            for expr in item.expressions:
                match = self.binary("|", 1, match, self.case_match(selector, expr, mode))
            flag = self.number(match)
            if flag is None:
                alternatives.append(self.enter_alternative(match, lambda: self.statement(item.stmt)))
            elif flag:
                self.statement(item.stmt)
                break
        else:
            self.statement(stmt.defaultCase)
        for state in reversed(alternatives):
            self.merge_alternative(*state)

    def declare_local(self, sym):
        name = self.name(sym)
        self.local_vars.add(name)
        self.widths[name] = self.bits(sym)
        if sym.initializer:
            self.reads[name] = self.assignment_value(sym.initializer, self.widths[name])

    def statement(self, stmt):
        if stmt is None or stmt.kind.name == "Empty":
            return
        kind = stmt.kind.name
        if kind == "List":
            for child in stmt.list:
                self.statement(child)
        elif kind == "Block":
            self.statement(stmt.body)
        elif kind == "ExpressionStatement":
            self.assign(stmt.expr)
        elif kind == "Conditional":
            self.fork(self.condition(stmt.conditions), lambda: self.statement(stmt.ifTrue),
                      lambda: self.statement(stmt.ifFalse))
        elif kind == "VariableDeclaration":
            sym = stmt.symbol
            # A static block initializer runs once, not on each activation.
            if not self.initializing and sym.initializer and sym.lifetime == sv.VariableLifetime.Static:
                self.fail(sym, "Static block initializer on " + sym.name + ". Move the declaration to module scope")
            self.declare_local(sym)
        elif kind == "Case":
            self.case(stmt, self.expr(stmt.expr))
        elif kind == "ForLoop":
            for sym in stmt.loopVars:
                self.declare_local(sym)
            for init in stmt.initializers:
                self.assign(init)
                if isinstance(init, sv.AssignmentExpression) and isinstance(init.left, sv.NamedValueExpression):
                    self.induction.add(self.name(init.left.symbol))
            for _ in range(65536):
                step = self.number(self.expr(stmt.stopExpr))
                if step is None:
                    self.fail(stmt, "Loop bounds must be constant during elaboration")
                if not step:
                    return
                self.statement(stmt.body)
                for update in stmt.steps:
                    self.assign(update)
            self.fail(stmt, "Loop did not terminate in 65536 iterations")
        else:
            self.fail(stmt, "Unsupported statement " + kind)

    def function(self, expr):
        func = expr.subroutine
        if func in self.call_stack:
            self.fail(expr, "Recursive function call")
        args = [self.expr(arg) for arg in expr.arguments]
        self.call_stack.add(func)
        old = self.reads, self.pending, self.assigned, self.local_vars, self.clock
        self.reads, self.pending, self.assigned, self.local_vars, self.clock = self.reads.copy(), {}, {}, set(), None
        result = self.name(next(x for x in func if x.name == func.name))
        self.widths[result] = func.returnType.bitWidth
        self.local_vars.add(result)
        self.reads[result] = self.literal(0, self.widths[result])
        for param, value in zip(func.arguments, args):
            if param.direction.name != "In":
                self.fail(param, "Function with an output or reference argument")
            self.declare_local(param)
            self.reads[self.name(param)] = value
        self.statement(func.body)
        if self.pending or not self.complete(result):
            self.fail(expr, "Function must assign every result bit on every path")
        value = self.reads[result]
        self.reads, self.pending, self.assigned, self.local_vars, self.clock = old
        self.call_stack.remove(func)
        return value

    def complete(self, name):
        mask = self.assigned.get(name, 0)
        return mask == -1 or (isinstance(self.widths[name], int) and mask == (1 << self.widths[name]) - 1)

    def reset_value(self, value):
        node = self.nodes[value]
        if node[0] == "literal":
            # A literal can have a symbolic width. Keep '1 as -1 so every
            # bit is set even for a new, wider parameterization.
            return node[3] if len(node) == 4 else node[2]
        if node[0] == "repeat":
            _, width, part, count = node
            unit = self.number(part)
            if unit is not None:
                if isinstance(count, int):
                    return unit * (((1 << width) - 1) // ((1 << self.width(part)) - 1))
                if self.width(part) == 1:
                    return -unit
        return None

    def reset_test(self, value, reset, low):
        # An unsized zero in "if (rst_n == 0)" may widen the input to
        # 32 bits. Asynchronous reset extraction must still use the pin.
        node = self.nodes[value]
        if node[0] == "~":
            return self.reset_test(node[2], reset, not low)
        if node[0] in ("resize", "signed_resize"):
            return self.reset_test(node[2], reset, low)
        if node[0] in ("==", "!="):
            for signal, constant in ((node[2], node[3]), (node[3], node[2])):
                level = self.number(constant)
                if level in (0, 1):
                    sense = low ^ (node[0] == "!=") ^ (level == 0)
                    return self.reset_test(signal, reset, sense)
        return not low and value == self.ref(reset)

    def reset_first(self, stmt, event):
        # Event lists have no priority. The guard identifies which of
        # the two signal edges asserts reset, including the ternary form.
        if isinstance(stmt, sv.ConditionalStatement):
            guard = self.condition(stmt.conditions)
        elif isinstance(stmt, sv.ExpressionStatement) and isinstance(stmt.expr, sv.AssignmentExpression):
            rhs = stmt.expr.right
            while isinstance(rhs, sv.ConversionExpression) and rhs.isImplicit:
                rhs = rhs.operand
            if not isinstance(rhs, sv.ConditionalExpression):
                return False
            guard = self.condition(rhs.conditions)
        else:
            return False
        return self.reset_test(guard, self.name(event.expr.symbol), event.edge.name.lower() == "negedge")

    def match_process(self, sym, procs):
        pos = self.unit.position(sym.location)
        for i, process in enumerate(procs):
            if any(self.unit.matches(pos, origin) for origin in process["origins"]):
                return procs.pop(i)
        if sym in self.unit.process_blocks:
            for i, process in enumerate(procs):
                if self.unit.generated_process(sym, process):
                    return procs.pop(i)
        self.fail(sym, "Missing typed Moore process at this location")

    def sensitivity(self, events):
        """Track signals and fixed selections that can trigger this procedure."""
        pins = {}
        for event in events:
            expr = event.expr
            if event.iffCondition:
                self.fail(expr, "Conditional event in a sensitivity list")
            if isinstance(expr, sv.NamedValueExpression):
                pins[self.name(expr.symbol)] = -1
                continue
            if (isinstance(expr, (sv.ElementSelectExpression, sv.RangeSelectExpression))
                    and not expr.value.type.isUnpackedArray and not self.parameters):
                name, index = self.packed_target(expr)
                offset = self.number(index)
                if offset is not None and 0 <= offset <= self.widths[name] - expr.type.bitWidth:
                    pins[name] = pins.get(name, 0) | (((1 << expr.type.bitWidth) - 1) << offset)
                    continue
            self.fail(expr, "Expected a signal or fixed slice in the sensitivity list")
        return pins

    def check_sensitivity(self, sym, pins, values):
        # Follow the final expressions, not the LHS or overwritten values.
        # This includes guarded reads, blocking temporaries and inlined functions.
        reads = self.signal_reads(values, {}, memories=True)
        for name, bits in reads.items():
            if bits < 0 and isinstance(self.widths.get(name), int):
                bits = (1 << self.widths[name]) - 1
            if bits & ~pins.get(name, 0):
                self.fail(sym, "Incomplete sensitivity list for " + name)

    def combinational_slices(self, name, value, sym):
        # Each generate iteration can own separate lanes of a packed
        # value. Join them through the same overlap and missing-bit checks
        # as continuous assignments. A conditional write still needs a
        # default for every bit that the process may touch.
        mask = self.assigned.get(name, 0)
        if not mask or mask != self.written.get(name):
            self.fail(sym, "Inferred latch on " + name)
        while mask:
            low = (mask & -mask).bit_length() - 1
            run = mask >> low
            width = (run ^ (run + 1)).bit_length() - 1
            part = self.project(value, low, width)
            self.fragments.setdefault(name, []).append((low, width, part, sym))
            yield part
            mask ^= ((1 << width) - 1) << low

    def process(self, sym, procs):
        self.begin()
        stmt = sym.body
        if sym.procedureKind.name == "Initial":
            while isinstance(stmt, sv.BlockStatement):
                stmt = stmt.body
            if stmt.kind.name == "Empty" or (stmt.kind.name == "List" and not stmt.list):
                return
            self.match_process(sym, procs)
            self.initializing = True
            self.statement(stmt)
            if self.pending:
                self.fail(sym, "A static initializer cannot schedule a non-blocking update")
            for name, expr in self.reads.items():
                if name in self.local_vars:
                    continue
                value = self.reset_value(expr)
                if value is None:
                    self.fail(sym, "Initial register value must be constant")
                self.initial[name] = value
            self.begin()
            return
        proc = self.match_process(sym, procs)
        events = []
        if isinstance(stmt, sv.TimedStatement):
            control = stmt.timing
            if isinstance(control, sv.EventListControl):
                events = control.events
            elif isinstance(control, sv.SignalEventControl):
                events = [control]
            elif not isinstance(control, sv.ImplicitEventControl):
                self.fail(sym, "Unsupported event control")
            stmt = stmt.stmt
        explicit_hold = proc["kind"] == "always_latch"
        if not events and not explicit_hold and proc["kind"] != "always_comb":
            self.fail(sym, "Expected always_comb, always_latch or a clocked process")
        edges = [e["edge"] for e in proc["events"]]
        if edges != ["any_change" if e.edge.name == "None_" else e.edge.name.lower() for e in events]:
            self.fail(sym, "Slang and Moore disagree on clock edges")
        sensitivity = None
        if events and set(edges) == {"any_change"}:
            sensitivity = self.sensitivity(events)
            events = []
        for event in events:
            if event.iffCondition or not isinstance(event.expr, sv.NamedValueExpression):
                self.fail(sym, "Clock or reset must be a signal")
        if events:
            if len(events) > 2 or any(edge not in ("posedge", "negedge") for edge in edges):
                self.fail(sym, "Expected a clock edge and optional asynchronous reset")
            if len(events) == 2:
                while isinstance(stmt, sv.BlockStatement):
                    stmt = stmt.body
                if self.reset_first(stmt, events[0]):
                    events = [events[1], events[0]]
                    edges.reverse()
            self.clock = self.name(events[0].expr.symbol)
            if edges[0] == "negedge":
                if self.clock not in self.inverted:
                    inverted = self.bridge(f"{self.clock}_n", 1)
                    self.comb[inverted] = self.negate(self.ref(self.clock))
                    self.inverted[self.clock] = inverted
                self.clock = self.inverted[self.clock]
        seq = {"clock": self.clock}
        if len(events) == 2:
            reset = self.name(events[1].expr.symbol)
            low = edges[1] == "negedge"
            expected = self.negate(self.ref(reset)) if low else self.ref(reset)
            if isinstance(stmt, sv.ConditionalStatement) and self.reset_test(self.condition(stmt.conditions), reset, low):
                self.statement(stmt.ifTrue)
                if self.pending.keys() & self.reads.keys():
                    self.fail(sym, "Mixed blocking and non-blocking assignments during asynchronous reset")
                reset_updates = {**self.reads, **self.pending}
                values = {name: self.reset_value(value) for name, value in reset_updates.items()}
                if None in values.values():
                    self.fail(sym, "Asynchronous reset values must be constant")
                # The data path starts from the pre-edge state, not from the
                # temporary values assigned in the alternative reset branch.
                self.reads, self.pending, self.assigned = {}, {}, {}
                self.guard = self.negate(expected)
                stmt = stmt.ifFalse
            elif isinstance(stmt, sv.ExpressionStatement) and isinstance(stmt.expr, sv.AssignmentExpression):
                self.assign(stmt.expr)
                values = {}
                for name, value in self.pending.items():
                    node = self.nodes[value]
                    if node[0] != "mux" or not self.reset_test(node[2], reset, low) or self.reset_value(node[3]) is None:
                        self.fail(sym, "Expected a ternary asynchronous reset assignment")
                    values[name] = self.reset_value(node[3])
                    self.pending[name] = node[4]
                stmt = None
            else:
                self.fail(sym, "Asynchronous reset condition must match the sensitivity list")
            seq.update(reset=reset, reset_active_low=low, reset_values=values)
        self.statement(stmt)
        if not self.clock and not explicit_hold:
            # Ownership is known only after unrolling loops and merging
            # branches. Re-evaluate partial drivers with the other lanes
            # visible, leaving ordinary whole-word expressions intact.
            split = {n for n in self.partial_targets - self.local_vars if not self.complete(n)}
            if split:
                self.begin()
                self.split_targets = split
                self.statement(stmt)
        if self.pending.keys() & self.reads.keys():
            self.fail(sym, "Mixed blocking and non-blocking assignments to a signal")
        updates = {**self.reads, **self.pending}
        # After constant specialization a register can be writable only
        # during reset. Preserve its hold path and the asynchronous edge.
        for name in seq.get("reset_values", {}):
            updates.setdefault(name, self.ref(name))
        for name in self.induction:
            updates.pop(name, None)
        for name in sorted(self.local_vars - self.induction):
            # A static block variable may be read on a path before being
            # overwritten. Preserve its state in a clocked block.
            if self.clock and name in updates and self.number(updates[name]) is None and not self.complete(name):
                self.wire(name, self.widths[name])
            else:
                updates.pop(name, None)
        pieces = []
        for name in list(updates):
            self.positions[name] = self.unit.position(sym.location)
            if not self.clock and not explicit_hold and not self.complete(name):
                pieces.extend(self.combinational_slices(name, updates.pop(name), sym))
            else:
                self.driver(name, sym)
        if not self.clock:
            for name in updates:
                if not self.complete(name):
                    # fork() supplies an unchanged reference on the closed
                    # path. A masked write would require bit-wise storage.
                    if name in self.partial_targets:
                        self.fail(sym, "Partial write to transparent latch " + name)
                    if name in self.initial:
                        self.fail(sym, "Initial value on transparent latch " + name)
                    self.latches.add(name)
            if sensitivity is not None:
                self.check_sensitivity(sym, sensitivity, pieces + list(updates.values()))
            self.comb.update(updates)
        elif updates:
            if "reset" in seq:
                for name in updates:
                    if name not in seq["reset_values"]:
                        updates[name] = self.mux(expected, self.ref(name), updates[name])
            seq["assignments"] = updates
            self.sequential.append(seq)
        self.begin()
