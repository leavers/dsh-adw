"""GObject property lookup from GIR files for inherited Blueprint bindings."""

from __future__ import annotations

import re
import shutil
import subprocess
import xml.etree.ElementTree as ET
from dataclasses import dataclass
from functools import lru_cache
from pathlib import Path

_NS = "{http://www.gtk.org/introspection/core/1.0}"
_TYPE_TAGS = (f"{_NS}class", f"{_NS}interface")
_GIR_NAME = re.compile(
    r"^(?P<namespace>[A-Za-z][A-Za-z0-9]*)-(?P<version>\d+(?:\.\d+)*)$"
)


@dataclass(slots=True, frozen=True)
class GirProperty:
    """One property declared on a GObject class or interface."""

    owner: str
    writable: bool


def _namespace_files(directory: Path) -> dict[str, Path]:
    """Map every namespace to its highest-version GIR file."""
    versions: dict[str, tuple[tuple[int, ...], Path]] = {}
    for path in directory.glob("*.gir"):
        match = _GIR_NAME.match(path.stem)
        if match is None:
            continue
        namespace = match["namespace"]
        version = tuple(int(part) for part in match["version"].split("."))
        if namespace not in versions or version > versions[namespace][0]:
            versions[namespace] = (version, path)
    return {namespace: path for namespace, (_, path) in versions.items()}


@lru_cache(maxsize=1)
def _gir_directory() -> Path | None:
    """Locate the GObject introspection XML directory."""
    pkg_config = shutil.which("pkg-config")
    if pkg_config is not None:
        proc = subprocess.run(
            [pkg_config, "--variable=girdir", "gobject-introspection-1.0"],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode == 0:
            candidate = Path(proc.stdout.strip())
            if candidate.is_dir():
                return candidate
    for candidate in (Path("/usr/share/gir-1.0"), Path("/usr/local/share/gir-1.0")):
        if candidate.is_dir():
            return candidate
    return None


class GirRepository:
    """Lazily parsed GIR namespaces used to resolve inherited properties."""

    def __init__(self, directory: Path) -> None:
        self._files = _namespace_files(directory)
        self._namespaces: dict[str, dict[str, ET.Element]] = {}

    def _namespace(self, namespace: str) -> dict[str, ET.Element]:
        """Return the class and interface elements of one namespace."""
        if (cached := self._namespaces.get(namespace)) is not None:
            return cached
        types: dict[str, ET.Element] = {}
        if (path := self._files.get(namespace)) is not None:
            root = ET.parse(path).getroot()
            element = root.find(f"{_NS}namespace")
            for child in element if element is not None else ():
                if child.tag in _TYPE_TAGS and (name := child.get("name")):
                    types[name] = child
        self._namespaces[namespace] = types
        return types

    def _resolve(self, type_name: str, context: str | None = None) -> str | None:
        """Resolve a GIR type name to `Namespace.Name`.

        GIR parents are either `Namespace.Name` or bare names relative to the
        current namespace; Zig `Parent` types use `adw.ApplicationWindow`.
        """
        if "." in type_name:
            namespace, _, name = type_name.partition(".")
            for candidate in (namespace, namespace[:1].upper() + namespace[1:]):
                if name in self._namespace(candidate):
                    return f"{candidate}.{name}"
            return None
        if context is not None and type_name in self._namespace(context):
            return f"{context}.{type_name}"
        for namespace in sorted(self._files, key=len, reverse=True):
            name = type_name[len(namespace) :]
            if type_name.startswith(namespace) and name in self._namespace(namespace):
                return f"{namespace}.{name}"
        return None

    @staticmethod
    def _declared(element: ET.Element, prop_name: str) -> tuple[str, bool] | None:
        """Find one property and report whether it is writable."""
        for candidate in element.findall(f"{_NS}property"):
            if candidate.get("name") == prop_name:
                return (prop_name, candidate.get("writable") == "1")
        return None

    def _implemented(
        self, element: ET.Element, prop_name: str
    ) -> tuple[str, bool] | None:
        """Find a property declared by an interface the type implements."""
        for interface in element.findall(f"{_NS}implements"):
            name = interface.get("name")
            if name is None or "." not in name:
                continue
            namespace, _, interface_name = name.partition(".")
            found = self._declared(
                self._namespace(namespace).get(interface_name, ET.Element("none")),
                prop_name,
            )
            if found is not None:
                return found
        return None

    def property(self, type_name: str, prop_name: str) -> GirProperty | None:
        """Look up a property along the class hierarchy of `type_name`."""
        current = self._resolve(type_name)
        while current is not None:
            namespace, _, name = current.partition(".")
            element = self._namespace(namespace).get(name)
            if element is None:
                return None
            found = self._declared(element, prop_name)
            if found is None:
                found = self._implemented(element, prop_name)
            if found is not None:
                return GirProperty(owner=current, writable=found[1])
            parent = element.get("parent")
            current = self._resolve(parent, namespace) if parent else None
        return None


@lru_cache(maxsize=1)
def gir_repository() -> GirRepository | None:
    """Return the shared GIR repository, or None when introspection is absent."""
    directory = _gir_directory()
    return GirRepository(directory) if directory is not None else None


def inherited_property(type_name: str | None, prop_name: str) -> GirProperty | None:
    """Look up a property GTK declares on `type_name` or one of its ancestors."""
    if not type_name:
        return None
    repository = gir_repository()
    return repository.property(type_name, prop_name) if repository else None
