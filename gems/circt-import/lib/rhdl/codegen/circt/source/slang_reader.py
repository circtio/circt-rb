"""Pair Slang elaboration with the Moore hierarchy, before any HW lowering."""
import importlib.metadata
import json
import os
import re
import shlex
import sys

try:
    if importlib.metadata.version("pyslang") != "10.0.0":
        raise ImportError
    import pyslang as sv
except (ImportError, importlib.metadata.PackageNotFoundError):
    sys.exit("Source import requires pyslang==10.0.0. Set CIRCT_SLANG_PYTHON to the matching interpreter.")

from source_module import Module, Unsupported


def check_generate(symbol, unit):
    # The elaborated AST retains the selected blocks, not their predicates.
    # Inspect only the controlling syntax, never an inactive branch body.
    def check(node):
        if isinstance(node, (sv.IdentifierNameSyntax, sv.ScopedNameSyntax)):
            # Resolve the entire name. Visiting the last component of a
            # package-qualified name alone could select a different symbol.
            target = symbol.parentScope.lookupName(str(node).strip())
            if isinstance(target, (sv.ParameterSymbol, sv.EnumValueSymbol, sv.SubroutineSymbol)):
                unit.check_constant(target)
            return sv.VisitAction.Skip
        if not isinstance(node, sv.Token):
            return
        value = node.value
        if (isinstance(value, sv.SVInt) and value.hasUnknown
                or isinstance(value, sv.logic_t) and value.isUnknown
                or node.kind == sv.TokenKind.SystemIdentifier and node.rawText == "$isunknown"):
            unit.error(node, "Four-state X/Z in generate selection")

    node = symbol.syntax
    if isinstance(node, sv.LoopGenerateSyntax):
        for expr in (node.initialExpr, node.stopExpr, node.iterationExpr):
            expr.visit(check)
    elif node:
        parent = node.parent
        if isinstance(parent, (sv.ElseClauseSyntax, sv.CaseItemSyntax)):
            parent = parent.parent
        if isinstance(parent, (sv.IfGenerateSyntax, sv.CaseGenerateSyntax)):
            parent.condition.visit(check)
        if isinstance(parent, sv.CaseGenerateSyntax):
            for item in parent.items:
                if isinstance(item, sv.StandardCaseItemSyntax):
                    for expr in item.expressions:
                        if isinstance(expr, sv.ExpressionSyntax):
                            expr.visit(check)


def members(scope, unit, blocks=()):
    """Visit only live generate branches and use CIRCT's generate names."""
    if isinstance(scope, sv.GenerateBlockSymbol):
        blocks = (*blocks, unit.position(scope.location))
    for sym in scope:
        if isinstance(sym, (sv.GenerateBlockSymbol, sv.GenerateBlockArraySymbol)):
            check_generate(sym, unit)
        if isinstance(sym, sv.GenerateBlockArraySymbol):
            for block in sym.entries:
                if not block.isUninstantiated:
                    yield from members(block, unit, blocks)
        elif isinstance(sym, sv.GenerateBlockSymbol):
            if not sym.isUninstantiated:
                yield from members(sym, unit, blocks)
        elif isinstance(sym, sv.InstanceArraySymbol):
            yield from members(sym.elements, unit, blocks)
        else:
            if blocks and isinstance(sym, sv.ProceduralBlockSymbol):
                unit.process_blocks[sym] = blocks
            yield sym


class Translation:
    def __init__(self, request):
        self.req = request
        self.driver = sv.Driver()
        self.driver.addStandardArgs()
        args = ["slang", "--top", request["top"], *request["options"], request["path"]]
        if not (self.driver.parseCommandLine(shlex.join(args)) and self.driver.processOptions()
                and self.driver.parseAllSources()):
            raise Unsupported("Slang could not read the translation unit")
        self.sm = self.driver.sourceManager
        self.compilation = self.driver.createCompilation()
        root = self.compilation.getRoot()
        self.driver.reportCompilation(self.compilation, True)
        if any(d.isError() for d in self.compilation.getAllDiagnostics()):
            self.driver.reportDiagnostics(True)
            raise Unsupported("Slang elaboration failed")
        self.top, = root.topInstances
        # Slang retains a top parameter's declared initializer even when
        # -G supplied the value. The Ruby caller only accepts integer -G.
        overrides = {opt[2:].partition("=")[0] for opt in request["options"] if opt.startswith("-G")}
        self.checked_constants = {p for p in self.top.body.parameters if p.name in overrides}
        self.units = {}
        self.notices = {}
        self.process_blocks = {}

    def notice(self, location):
        """Keep leading attribution, including files with a timescale preamble."""
        buf = self.sm.getFullyExpandedLoc(location).buffer
        key = str(self.sm.getFullPath(buf))
        if key not in self.notices:
            text = self.sm.getSourceText(buf)
            header = re.match(r"(?:\s*(?:\x60timescale[^\n]*|//[^\n]*|/\*[\s\S]*?\*/))*", text).group()
            lines = []
            for line in header.splitlines():
                if line.lstrip().startswith("\x60timescale"):
                    continue
                lines.append(line.rstrip())
                if "Copyright Header End" in line:
                    break
            header = "\n".join(lines).strip()
            if not re.search(r"copyright|\(c\)|license|SPDX-", header, re.IGNORECASE):
                header = ""
            self.notices[key] = header
        return self.notices[key]

    def position(self, location):
        loc = self.sm.getFullyExpandedLoc(location)
        path = os.path.relpath(self.sm.getFullPath(loc.buffer), self.req["root"])
        return {"source": path, "line": self.sm.getLineNumber(loc), "column": self.sm.getColumnNumber(loc)}

    def matches(self, pos, origin):
        # Both readers run in the same directory. Disambiguate source spans
        # from includes even when their line and column numbers coincide.
        return (origin["line"] == pos["line"] and origin["column"] in (0, pos["column"])
                and os.path.relpath(origin["file"], self.req["root"]) == pos["source"])

    def generated_process(self, sym, process):
        # Moore can put the generate block's location on every procedure
        # in that block. Disambiguate them with a clock or assignment from
        # inside this particular Slang syntax span in the same source file.
        if not any(self.matches(b, o) for b in self.process_blocks[sym] for o in process["origins"]):
            return False
        span = sym.syntax.sourceRange
        first, last = self.position(span.start), self.position(span.end)
        if first["source"] != last["source"]:
            return False
        for item in process["events"] or process["writes"]:
            for origin in item["origins"]:
                if os.path.relpath(origin["file"], self.req["root"]) != first["source"]:
                    continue
                point = origin["line"], origin["column"]
                if (first["line"], first["column"]) <= point < (last["line"], last["column"]):
                    return True
        return False

    def error(self, node, message):
        loc = node.location if hasattr(node, "location") else node.sourceRange.start
        pos = self.position(loc)
        raise Unsupported("{source}:{line}:{column}: ".format(**pos) + message)

    def check_constant(self, symbol):
        # A known value can hide a four-state operation in its definition.
        if symbol not in self.checked_constants:
            self.checked_constants.add(symbol)
            definition = symbol.body if isinstance(symbol, sv.SubroutineSymbol) else symbol.initializer
            if definition is not None:
                definition.visit(self.require_two_state)

    def require_two_state(self, node):
        # Slang can fold e.g. (1'bx === 1'bx) to a perfectly known one.
        # Inspect the operands as well as the result before accepting it.
        if isinstance(node, (sv.IntegerLiteral, sv.UnbasedUnsizedIntegerLiteral)) and node.value.hasUnknown:
            self.error(node, "Four-state X/Z literal in synthesizable logic")
        if isinstance(node, sv.NamedValueExpression) and isinstance(node.symbol, (sv.ParameterSymbol, sv.EnumValueSymbol)):
            self.check_constant(node.symbol)
            if node.symbol.value.hasUnknown():
                self.error(node, "Four-state X/Z parameter")
        if isinstance(node, sv.CallExpression):
            if not node.isSystemCall:
                self.check_constant(node.subroutine)
            elif node.subroutineName == "$isunknown":
                self.error(node, "Four-state X/Z test in synthesizable logic")

    def visit(self, instance, name):
        if name in self.units:
            # Distinct actual expressions may specialize to the same value.
            # Moore can also share one module across equal values whose
            # inherited types give different arithmetic in the source.
            mod = self.units[name]
            types = {p.name: p.type for p in mod.params}
            for param in instance.body.parameters:
                self.check_constant(param)
                old = types.get(param.name)
                if old is None:
                    continue
                changed = old.bitWidth != param.type.bitWidth or old.isSigned != param.type.isSigned
                if changed and param.name in mod.data_parameters:
                    self.error(instance, f"Conflicting types for {name}.{param.name} in a shared Moore module. "
                               "Use an explicitly typed parameter.")
            return mod
        moore = self.req["modules"][name]
        syms = list(members(instance.body, self))
        mod = Module(self, instance, name, syms, moore)
        self.units[name] = mod
        by_name = {port.name: port for port in instance.body.portList}
        if len(moore["ports"]) != len(by_name):
            self.error(instance.definition, "Slang and Moore disagree on the module interface")
        for port in moore["ports"]:
            p = by_name.get(port["name"])
            if p is None or p.type.bitWidth != port["width"] or p.direction.name.lower() != port["direction"]:
                self.error(instance.definition, "Slang and Moore disagree on port " + port["name"])

        children = {i["name"]: i for i in moore["instances"]}
        for sym in syms:
            if not isinstance(sym, sv.InstanceSymbol):
                continue
            path = sym.hierarchicalPath[len(instance.hierarchicalPath) + 1:]
            ident = re.sub(r"\[(\d+)\]", r"_\1", path)
            entry = children.pop(ident, None)
            if not entry:
                self.error(sym, "No Moore instance for " + path)
            mod.children.append((sym, ident, self.visit(sym, entry["module"])))
        if children:
            self.error(instance.definition, "Missing Slang instance " + next(iter(children)))
        # Decide whether a wrapper can be resized only after checking its
        # children, before recording symbolic widths on its own ports.
        mod.config = mod.configuration()
        for port in moore["ports"]:
            mod.port(by_name[port["name"]], port)
        return mod

    def translate(self):
        self.visit(self.top, self.req["top"])
        metadata = {"top": self.req["top"], "frontend": "verilog", "dialect": "moore",
                    "slang": "10.0.0", "semantics": "two-state", "modules": {}}
        result = {}
        for name, mod in reversed(self.units.items()):
            result[name], metadata["modules"][name] = mod.translate()
            result[name]["notice"] = self.notice(mod.instance.definition.location)
            result[name]["definition"] = mod.instance.definition.name
        # Shared children can precede a parent in discovery order.
        # Resolve packed feedback only once all register ports are known.
        for mod in self.units.values():
            mod.route_concats()
        return {"metadata": metadata, "modules": result}


if __name__ == "__main__":
    try:
        json.dump(Translation(json.load(sys.stdin)).translate(), sys.stdout, separators=(",", ":"))
    except Unsupported as error:
        sys.exit(str(error))
