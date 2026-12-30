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


def members(scope):
    """Visit only live generate branches and use CIRCT's generate names."""
    for sym in scope:
        if isinstance(sym, sv.GenerateBlockArraySymbol):
            for block in sym.entries:
                if not block.isUninstantiated:
                    yield from members(block)
        elif isinstance(sym, sv.GenerateBlockSymbol):
            if not sym.isUninstantiated:
                yield from members(sym)
        elif isinstance(sym, sv.InstanceArraySymbol):
            yield from members(sym.elements)
        else:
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
        self.units = {}
        self.notices = {}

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

    def error(self, node, message):
        loc = node.location if hasattr(node, "location") else node.sourceRange.start
        pos = self.position(loc)
        raise Unsupported("{source}:{line}:{column}: ".format(**pos) + message)

    def visit(self, instance, name):
        if name in self.units:
            return self.units[name]
        moore = self.req["modules"][name]
        syms = list(members(instance.body))
        mod = Module(self, instance, name, syms, moore)
        self.units[name] = mod
        by_name = {port.name: port for port in instance.body.portList}
        if len(moore["ports"]) != len(by_name):
            self.error(instance.definition, "Slang and Moore disagree on the module interface")
        for port in moore["ports"]:
            p = by_name.get(port["name"])
            if p is None or p.type.bitWidth != port["width"] or p.direction.name.lower() != port["direction"]:
                self.error(instance.definition, "Slang and Moore disagree on port " + port["name"])
            mod.port(p, port)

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
        return {"metadata": metadata, "modules": result}


if __name__ == "__main__":
    try:
        json.dump(Translation(json.load(sys.stdin)).translate(), sys.stdout, separators=(",", ":"))
    except Unsupported as error:
        sys.exit(str(error))
