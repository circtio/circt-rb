"""Typed, interned expressions shared by procedural and continuous assignments."""
import operator
import re

import pyslang as sv


def sign_cast(expr):
    return (isinstance(expr, sv.CallExpression) and expr.isSystemCall
            and expr.subroutineName in ("$signed", "$unsigned"))


def unparenthesized(syntax):
    while isinstance(syntax, sv.ParenthesizedExpressionSyntax):
        syntax = syntax.expression
    return syntax


def cast_width(expr, parameters):
    """Recognize size casts whose width survives a different elaboration."""
    syntax = unparenthesized(expr.syntax)
    casts = (sv.CastExpressionSyntax, sv.SignedCastExpressionSyntax)
    if not isinstance(syntax, casts):
        return None
    sign_only = isinstance(syntax, sv.SignedCastExpressionSyntax)
    # Slang may discard the inner size in W'(8'(a + a)) when W <= 8.
    # The missing truncation could matter after a parameter override.
    inner = unparenthesized(syntax.inner if sign_only else syntax.right)
    if isinstance(inner, casts) and inner != unparenthesized(expr.operand.syntax):
        return None
    if sign_only:
        return expr.type.bitWidth  # No size to recover. The operand determines it.
    size = unparenthesized(syntax.left)
    if isinstance(size, sv.IdentifierNameSyntax) and size.identifier.valueText in parameters:
        return size.identifier.valueText
    if size.kind.name in ("IntegerLiteralExpression", "IntegerVectorExpression"):
        return expr.type.bitWidth
    if isinstance(size, sv.IntegerTypeSyntax) and not size.dimensions:
        return expr.type.bitWidth
    return None


class Unsupported(ValueError):
    pass


BINARY = {
    "BinaryAnd": "&", "BinaryOr": "|", "BinaryXor": "^", "BinaryXnor": "xnor",
    "Add": "+", "Subtract": "-", "Multiply": "*", "Divide": "/", "Mod": "%",
    "LogicalShiftLeft": "<<", "LogicalShiftRight": ">>", "ArithmeticShiftLeft": "<<",
    "ArithmeticShiftRight": ">>", "Equality": "==", "Inequality": "!=",
    "LessThan": "<", "LessThanEqual": "ule", "GreaterThan": ">", "GreaterThanEqual": "uge",
    "CaseEquality": "==", "CaseInequality": "!=",
}
COMPARISONS = {
    "Equality", "Inequality", "CaseEquality", "CaseInequality", "LessThan", "LessThanEqual",
    "GreaterThan", "GreaterThanEqual",
}
SIGNED = {
    "ArithmeticShiftRight": "shrs", "Divide": "divs", "Mod": "mods",
    "LessThan": "slt", "LessThanEqual": "sle", "GreaterThan": "sgt", "GreaterThanEqual": "sge",
}
FOLD = {
    "+": operator.add, "-": operator.sub, "*": operator.mul, "&": operator.and_, "|": operator.or_,
    "^": operator.xor, "<": operator.lt, ">": operator.gt, "ule": operator.le, "uge": operator.ge,
    "==": operator.eq, "!=": operator.ne, ">>": operator.rshift, "<<": operator.lshift,
}
REDUCE = {
    "BitwiseAnd": "and", "BitwiseOr": "or", "BitwiseXor": "xor",
    "BitwiseNand": "and", "BitwiseNor": "or", "BitwiseXnor": "xor",
}


class Expressions:
    def __init__(self):
        self.nodes = []
        self.index = {}
        self.widths = {}
        self.parameters = {}
        self.constants = {}
        self.locals = {}
        self.reads = {}

    def add(self, op, width, *args):
        key = (op, width, *args)
        if key not in self.index:
            self.index[key] = len(self.nodes)
            self.nodes.append(key)
        return self.index[key]

    def width(self, value):
        return self.nodes[value][1]

    def ref(self, name):
        return self.add("signal", self.widths[name], name)

    def literal(self, number, width):
        if isinstance(width, int):
            number &= (1 << width) - 1
        return self.add("literal", width, number)

    def number(self, value):
        node = self.nodes[value]
        return node[2] if node[0] == "literal" and isinstance(node[1], int) else None

    def resized(self, value, width, signed=False):
        bits = self.width(value)
        if bits == width:
            return value
        number = self.number(value)
        if number is not None and isinstance(width, int):
            if signed and number >> (bits - 1):
                number -= 1 << bits
            return self.literal(number, width)
        return self.add("signed_resize" if signed else "resize", width, value)

    def binary(self, op, width, left, right):
        a, b = self.number(left), self.number(right)
        if a is not None and b and op in ("/", "%", "divs", "mods"):
            # SystemVerilog divides integers toward zero. Python's //
            # rounds down, and a float would lose precision on wide words.
            if op in ("divs", "mods"):
                sign = 1 << (self.width(left) - 1)
                a, b = (a ^ sign) - sign, (b ^ sign) - sign
            quotient = abs(a) // abs(b)
            if (a < 0) != (b < 0):
                quotient = -quotient
            return self.literal(a - b * quotient if op in ("%", "mods") else quotient, width)
        if a is not None and b is not None and op in ("slt", "sgt", "sle", "sge"):
            sign = 1 << (self.width(left) - 1)
            pred = {"slt": "<", "sgt": ">", "sle": "ule", "sge": "uge"}[op]
            return self.literal(int(FOLD[pred](a ^ sign, b ^ sign)), width)
        if a is not None and b is not None and op in FOLD:
            if op in ("<<", ">>") and b >= self.width(left):
                return self.literal(0, width)
            return self.literal(int(FOLD[op](a, b)), width)
        if op in ("&", "|") and width == 1:
            if a is not None:
                return right if bool(a) == (op == "&") else left
            if b is not None:
                return left if bool(b) == (op == "&") else right
        return self.add(op, width, left, right)

    def negate(self, value):
        op, width, operand, *_ = self.nodes[value]
        if op == "~":
            return operand
        if op == "literal" and isinstance(width, int):
            return self.literal(~operand, width)
        return self.add("~", width, value)

    def truth(self, value):
        if self.width(value) == 1:
            return value
        number = self.number(value)
        return self.literal(int(bool(number)), 1) if number is not None else self.add("or", 1, value)

    def mux(self, test, yes, no):
        flag = self.number(test)
        if yes == no or flag is not None:
            return yes if flag else no
        if self.width(yes) == self.width(no) == 1:
            if self.number(yes) == 1 and self.number(no) == 0:
                return test
            if self.number(yes) == 0 and self.number(no) == 1:
                return self.negate(test)
        return self.add("mux", self.width(yes), test, yes, no)

    def part(self, value, low, width):
        bits = self.width(value)
        if low == 0 and width == bits:
            return value
        if low < 0 or (isinstance(bits, int) and low + width > bits):
            raise Unsupported(f"Out-of-range selection [{low + width - 1}:{low}] of {bits}-bit signal")
        number = self.number(value)
        if number is not None:
            return self.literal(number >> low, width)
        if self.nodes[value][0] == "part":
            _, _, parent, offset = self.nodes[value]
            return self.part(parent, offset + low, width)
        return self.add("part", width, value, low)

    def cat(self, items):
        if len(items) == 1:
            return items[0]
        width = sum(self.width(v) for v in items)
        if all(self.number(v) is not None for v in items):
            result = 0
            for item in items:
                result = (result << self.width(item)) | self.number(item)
            return self.literal(result, width)
        return self.add("cat", width, *items)

    def select(self, expr):
        """Translate one packed dimension to a bit offset in the flat Ruby word."""
        bounds = expr.value.type.fixedRange
        down = bounds.left >= bounds.right
        stride = expr.value.type.bitWidth // bounds.width
        count = expr.type.bitWidth // stride
        adjust = False
        if isinstance(expr, sv.ElementSelectExpression):
            selector = expr.selector
        else:
            kind = expr.selectionKind.name
            # The opposite bound or indexed width is already folded into
            # the result type. It must still obey the two-state contract.
            selector, folded = (expr.right, expr.left) if kind == "Simple" else (expr.left, expr.right)
            folded.visit(self.unit.require_two_state)
            # Keep named bounds in the editable class. Only the low bit is
            # needed for addressing, but both names are part of the source.
            if kind == "Simple" and isinstance(folded, sv.NamedValueExpression):
                self.expr(folded)
            adjust = kind != "Simple" and (kind == "IndexedDown") == down
        index = self.expr(selector)
        bits = max(self.width(index), (bounds.width - count).bit_length())
        if stride > 1:
            # A 2-bit lane number needs 5 bits for its byte offset. Leave
            # room for the base subtraction so invalid indices don't alias.
            bits = max(bits, bounds.right.bit_length()) + 1 + (stride - 1).bit_length()
        index = self.resized(index, bits, selector.type.isSigned)
        if adjust:
            delta = self.literal(count - 1, bits)
            index = self.binary("-" if down else "+", bits, index, delta)
        if not down or bounds.right:
            offset = self.literal(bounds.right, bits)
            a, b = (index, offset) if down else (offset, index)
            index = self.binary("-", bits, a, b)
        if stride > 1:
            index = self.binary("*", bits, index, self.literal(stride, bits))
        return index

    def read_select(self, expr):
        if self.parameters and self.whole_vector(expr):
            return self.expr(expr.value)
        if expr.value.type.isUnpackedArray:
            return self.array_read(expr)
        value = self.expr(expr.value)
        index = self.select(expr)
        low = self.number(index)
        if low is None:
            value = self.binary(">>", self.width(value), value, index)
        elif self.split_targets and self.nodes[value][0] == "cat":
            return self.project(value, low, expr.type.bitWidth)
        return self.part(value, low or 0, expr.type.bitWidth)

    def condition(self, conditions):
        if len(conditions) != 1 or conditions[0].pattern:
            self.fail(conditions[0].expr, "Pattern matching is unsupported")
        return self.truth(self.expr(conditions[0].expr))

    def named_literal(self, sym, width):
        # Preserve module-local encodings, including directly referenced
        # enum items. A folded arithmetic expression has its own value.
        if not isinstance(width, int) or sym.value.hasUnknown():
            return None
        if isinstance(sym, sv.ParameterSymbol) and not sym.isLocalParam:
            return None
        if not re.fullmatch(r"[A-Z][A-Z0-9_]*", sym.name) or sym.name in ("CIRCT", "RHDL", "BEGIN", "END"):
            return None
        if sym.hierarchicalPath != self.instance.hierarchicalPath + "." + sym.name:
            return None
        value = int(sym.value.value) & ((1 << sym.type.bitWidth) - 1)
        if width != sym.type.bitWidth:
            return None
        self.constants[sym.name] = value
        return self.add("literal", width, value, sym.name)

    @staticmethod
    def common_width(*widths):
        """A numeric maximum or a maximum deferred to Ruby elaboration."""
        terms = set()
        for width in widths:
            terms.update(width if isinstance(width, tuple) else [width])
        names = sorted(x for x in terms if isinstance(x, str))
        fixed = max((x for x in terms if isinstance(x, int)), default=1)
        if not names:
            return fixed
        if fixed > 1:
            names.append(fixed)
        return names[0] if len(names) == 1 else tuple(names)

    def natural_width(self, expr):
        # Slang inserted conversions for this one elaboration. Recover the
        # widths that determine the context at a different parameter value.
        if isinstance(expr, sv.ConversionExpression):
            if expr.isImplicit or isinstance(unparenthesized(expr.syntax), sv.SignedCastExpressionSyntax):
                return self.natural_width(expr.operand)
            return cast_width(expr, self.parameters) or expr.type.bitWidth
        if isinstance(expr, sv.NamedValueExpression) and not isinstance(
                expr.symbol, (sv.ParameterSymbol, sv.EnumValueSymbol)):
            return self.bits(expr.symbol)
        if sign_cast(expr):
            return self.natural_width(expr.arguments[0])
        if isinstance(expr, sv.UnbasedUnsizedIntegerLiteral):
            return 1
        if isinstance(expr, sv.BinaryExpression):
            op = expr.op.name
            if op in COMPARISONS or op in ("LogicalAnd", "LogicalOr"):
                return 1
            left = self.natural_width(expr.left)
            return left if "Shift" in op else self.common_width(left, self.natural_width(expr.right))
        if isinstance(expr, sv.ConditionalExpression):
            return self.common_width(self.natural_width(expr.left), self.natural_width(expr.right))
        if isinstance(expr, sv.UnaryExpression) and expr.op.name in ("BitwiseNot", "Plus", "Minus"):
            return self.natural_width(expr.operand)
        if self.whole_vector(expr):
            return self.natural_width(expr.value)
        if isinstance(expr, sv.ReplicationExpression) and isinstance(expr.count, sv.NamedValueExpression):
            return expr.count.symbol.name
        return expr.type.bitWidth

    def expr(self, expr, context=None):
        kind = expr.kind.name
        size = expr.type.bitWidth
        width = context or size
        if self.parameters and kind_of(expr):
            # A wider sibling sizes the whole expression, even inside a
            # narrow assignment. Propagate that context before a nested
            # shift or division can discard high bits. Reductions and
            # shift counts evaluate their operands independently.
            natural = self.natural_width(expr)
            width = natural if context is None else self.common_width(context, natural)
        if kind == "NamedValue":
            sym = expr.symbol
            if sym in self.locals:
                return self.locals[sym]
            # A package may export a constant with the same spelling.
            # Only the actual parameter symbol follows a Ruby override.
            if self.parameters and isinstance(sym, sv.ParameterSymbol) and sym in self.params:
                return self.add("parameter", size, sym.name)
            if isinstance(sym, (sv.ParameterSymbol, sv.EnumValueSymbol)):
                self.unit.require_two_state(expr)
                named = self.named_literal(sym, width)
                return named if named is not None else self.literal(int(sym.value.value), width)
            name = self.name(sym)
            return self.reads[name] if name in self.reads else self.ref(name)
        if kind in ("IntegerLiteral", "UnbasedUnsizedIntegerLiteral"):
            if expr.value.hasUnknown:
                self.fail(expr, "Four-state X/Z literal in synthesizable logic")
            number = int(expr.value)
            return self.literal(-1 if kind == "UnbasedUnsizedIntegerLiteral" and number else number, width)
        if expr.constant is not None and (not self.parameters or kind in (
                "IntegerLiteral", "UnbasedUnsizedIntegerLiteral", "StringLiteral", "NamedValue")):
            expr.visit(self.unit.require_two_state)
            constant = expr.constant.value
            if not isinstance(constant, sv.SVInt) or constant.hasUnknown:
                self.fail(expr, "Four-state X/Z or non-integral constant in synthesizable logic")
            if kind == "UnbasedUnsizedIntegerLiteral" and int(constant):
                return self.literal(-1, width)
            return self.literal(int(constant), width)
        if kind == "Conversion":
            operand = expr.operand
            if self.parameters and not expr.isImplicit:
                bits = cast_width(expr, self.parameters)
                if bits is None:
                    self.fail(expr, "Unsupported parameterized cast width")
                if isinstance(unparenthesized(expr.syntax), sv.SignedCastExpressionSyntax):
                    return self.expr(operand)
                # A size cast supplies its own assignment context. Extend
                # arithmetic before evaluation, then truncate wider results
                # at this boundary, independent of the enclosing expression.
                return self.resized(self.expr(operand, bits), bits, operand.type.isSigned)
            propagate = context if expr.isImplicit and (
                kind_of(operand) or isinstance(operand, sv.ConversionExpression) and operand.isImplicit
            ) else None
            # Assignment converts the sign *after* extending the RHS. A
            # propagated cast in mixed arithmetic instead makes it unsigned
            # before extension. Slang can insert both for one assignment.
            assignment = bool(self.parameters) and expr.conversionKind.name == "Implicit"
            signed = operand.type.isSigned and (expr.type.isSigned or assignment)
            return self.resized(self.expr(operand, propagate), width, signed)
        if kind in ("RangeSelect", "ElementSelect"):
            return self.read_select(expr)
        if kind == "ConditionalOp":
            test = self.condition(expr.conditions)
            sizing = width if self.parameters else context

            def branch(value):
                return self.resized(self.expr(value, sizing), width, value.type.isSigned)

            if self.number(test) is not None:
                return branch(expr.left if self.number(test) else expr.right)
            return self.mux(test, branch(expr.left), branch(expr.right))
        if kind == "BinaryOp":
            return self.binary_expr(expr, width)
        if kind == "UnaryOp":
            op = expr.op.name
            if op in ("BitwiseNot", "Plus", "Minus"):
                # The operand can have matched the output width at import
                # time. A parameter override can require an extension here,
                # before inverting or negating the operand.
                arg = self.expr(expr.operand, width if self.parameters else None)
                arg = self.resized(arg, width, expr.operand.type.isSigned)
            else:
                arg = self.expr(expr.operand)
            if op == "LogicalNot":
                return self.negate(self.truth(arg))
            if op == "BitwiseNot":
                return self.negate(arg)
            if op in REDUCE:
                value = self.add(REDUCE[op], 1, arg)
                return self.negate(value) if op in ("BitwiseNor", "BitwiseNand", "BitwiseXnor") else value
            if op == "Minus":
                return self.binary("-", width, self.literal(0, width), arg)
            if op == "Plus":
                return arg
            self.fail(expr, "Unsupported unary operator " + op)
        if kind == "Concatenation":
            return self.cat([self.expr(item) for item in expr.operands if item.type.bitWidth])
        if kind == "Replication":
            if self.parameters and isinstance(expr.count, sv.NamedValueExpression):
                count = expr.count.symbol.name
                value = self.expr(expr.concat)
                if self.number(value) == 0:
                    return self.literal(0, count)
                return self.add("repeat", count, value, count)
            count = self.number(self.expr(expr.count))
            if count is None or count <= 0:
                self.fail(expr, "Replication requires a constant positive count")
            return self.add("repeat", size, self.expr(expr.concat), count)
        if sign_cast(expr):
            # These casts change signedness only. Slang applies that sign
            # to the consuming operation. Size the argument independently,
            # including truncation of arithmetic inside the cast.
            return self.expr(expr.arguments[0])
        if kind == "Call" and not expr.isSystemCall:
            return self.function(expr)
        self.fail(expr, "Unsupported expression " + kind)

    def binary_expr(self, expr, width):
        op = expr.op.name
        if op in ("LogicalAnd", "LogicalOr"):
            a, b = self.truth(self.expr(expr.left)), self.truth(self.expr(expr.right))
            return self.binary("&" if op == "LogicalAnd" else "|", 1, a, b)
        if op == "Power" and isinstance(width, int):
            base = self.number(self.expr(expr.left))
            exponent = self.number(self.expr(expr.right))
            if base is not None and exponent is not None:
                return self.literal(pow(base, exponent, 1 << width), width)
        if op not in BINARY:
            self.fail(expr, "Unsupported binary operator " + op)
        if op in ("CaseEquality", "CaseInequality"):
            # A comparison with a known bit pattern has ordinary equality
            # semantics over the declared two-state input domain.
            if not any(x.constant is not None and not x.constant.hasUnknown() for x in (expr.left, expr.right)):
                self.fail(expr, "Four-state comparison requires known two-state data")
        operator_name = BINARY[op]
        if expr.left.type.isSigned:
            operator_name = SIGNED.get(op, operator_name)
        sizing = width if self.parameters else None
        if self.parameters and op in COMPARISONS:
            sizing = self.common_width(self.natural_width(expr.left), self.natural_width(expr.right))
            width = 1
        left = self.expr(expr.left, sizing)
        right = self.expr(expr.right, None if "Shift" in op else sizing)
        if sizing:
            left = self.resized(left, sizing, expr.left.type.isSigned)
            if "Shift" not in op:
                right = self.resized(right, sizing, expr.right.type.isSigned)
        if operator_name == "shrs":
            # DSL signed operators use the left operand's width for both
            # inputs. A Verilog shift count is independently sized. Extend
            # the sign before shifting so even a large count survives.
            bits = self.common_width(width, self.width(right))
            if bits != width:
                shifted = self.binary("shrs", bits, self.resized(left, bits, True), right)
                return self.resized(shifted, width)
        return self.binary(operator_name, width, left, right)


def kind_of(expr):
    return expr.kind.name in ("BinaryOp", "UnaryOp", "ConditionalOp")
