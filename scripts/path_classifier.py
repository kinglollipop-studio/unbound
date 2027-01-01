"""Classify portable paths using caller-supplied TSV policy.

Exact rows are include, omit, replace, or add, followed by a path. Only
include-pattern and omit-pattern can match a filename family: one wildcard in
a literal directory, with a suffix containing a dot and, for includes, a
literal prefix. An except row names a pattern and an exact, different decision.
No default action applies to unclassified paths.
"""

from collections.abc import Callable, Iterable, Mapping, Set
from dataclasses import dataclass
import unicodedata


class PathPolicyError(ValueError):
    """The policy or path inventory cannot be used safely."""


def safe_path(path: str) -> str:
    """Validate an exact, relative portable path without normalizing it."""
    parts = path.split("/")
    if any(
        not part or part in (".", "..") or part.casefold() == ".git"
        or part[-1:] in (".", " ")
        or any(ch in "\\*?[]:" or unicodedata.category(ch).startswith("C") for ch in part)
        for part in parts
    ):
        raise PathPolicyError(f"not an exact portable file path: {path!r}")
    return path


@dataclass(frozen=True)
class _PathPattern:
    action: str
    directory: str
    prefix: str
    suffix: str

    def matches(self, name: str) -> bool:
        directory, _, filename = name.rpartition("/")
        return (directory == self.directory
                and len(filename) >= len(self.prefix) + len(self.suffix)
                and filename.startswith(self.prefix) and filename.endswith(self.suffix))

    def overlaps(self, other: "_PathPattern") -> bool:
        # Compatible starts and ends can always be joined with a long enough gap.
        return (self.directory == other.directory
                and (self.prefix.startswith(other.prefix) or other.prefix.startswith(self.prefix))
                and (self.suffix.endswith(other.suffix) or other.suffix.endswith(self.suffix)))


def _resolve_rules(text: str, tracked: set[str], source: str) -> dict[str, set[str]]:
    rules = {key: set() for key in ("include", "omit", "replace", "add")}
    exact = {}
    patterns = {}
    exceptions = {}
    for number, line in enumerate(text.splitlines(), 1):
        if not line or line.startswith("#"):
            continue
        fields = line.split("\t")
        location = f"{source}:{number}"
        if len(fields) == 3 and fields[0] == "except":
            _, pattern, name = fields
            safe_path(name)
            if name in exceptions:
                raise PathPolicyError(f"{location}: duplicate exception: {name!r}")
            exceptions[name] = (pattern, location)
            continue
        if len(fields) != 2:
            raise PathPolicyError(f"{location}: expected a path decision, pattern or exception")
        action, name = fields
        if action in rules:
            safe_path(name)
            if name in exact:
                raise PathPolicyError(f"{location}: duplicate classification: {name!r}")
            exact[name] = action
            rules[action].add(name)
        elif action in ("include-pattern", "omit-pattern"):
            directory, _, filename = name.rpartition("/")
            prefix, star, suffix = filename.partition("*")
            if not (
                directory and star and name.count("*") == 1 and "." in suffix
                and (prefix or action == "omit-pattern")
            ):
                raise PathPolicyError(f"{location}: invalid pattern: {name!r}")
            try:
                safe_path(name.replace("*", "x"))
            except PathPolicyError as error:
                raise PathPolicyError(f"{location}: invalid pattern: {name!r}") from error
            pattern = _PathPattern(action.removesuffix("-pattern"), directory, prefix, suffix)
            for prior_name, prior_pattern in patterns.items():
                if pattern.overlaps(prior_pattern):
                    raise PathPolicyError(f"{location}: overlapping patterns: {prior_name!r}, {name!r}")
            patterns[name] = pattern
        else:
            raise PathPolicyError(f"{location}: unknown policy action: {action!r}")
    for name, (pattern_name, location) in exceptions.items():
        if exact.get(name) not in ("include", "omit", "replace"):
            raise PathPolicyError(f"{location}: exception requires an exact tracked-path decision: {name!r}")
        pattern = patterns.get(pattern_name)
        if pattern is None or not pattern.matches(name):
            raise PathPolicyError(f"{location}: exception must name a matching pattern: {name!r}")
        if pattern.action == exact[name]:
            raise PathPolicyError(f"{location}: exception does not change the pattern decision: {name!r}")
    for pattern_name, pattern in patterns.items():
        for name in exact:
            if pattern.matches(name) and name not in exceptions:
                raise PathPolicyError(
                    f"exact path and pattern overlap; declare an explicit exception: {name!r}, {pattern_name!r}"
                )
        rules[pattern.action].update(name for name in tracked if name not in exact and pattern.matches(name))
    return rules


def classify(
    text: str,
    tracked_paths: Iterable[str],
    *,
    source: str = "policy",
    extra_checks: Callable[[Mapping[str, frozenset[str]]], Iterable[tuple[str, Set[str]]]] | None = None,
) -> dict[str, frozenset[str]]:
    """Return decisions only if every tracked and policy path reconciles.

    Consumers can add diagnostics against the provisional decisions; those
    diagnostics join the path errors rather than creating a second path gate.
    """
    tracked = {safe_path(name) for name in tracked_paths}
    resolved = _resolve_rules(text, tracked, source)
    rules = {action: frozenset(names) for action, names in resolved.items()}
    classified = rules["include"] | rules["omit"] | rules["replace"]
    groups: list[tuple[str, Set[str]]] = [
        ("unclassified Git paths", tracked - classified - rules["add"]),
        ("classification no longer in Git", classified - tracked),
        ("overlay-only path now tracked in Git", rules["add"] & tracked),
    ]
    if extra_checks is not None:
        groups.extend(extra_checks(dict(rules)))
    errors = [
        heading + ":\n" + "\n".join("  " + repr(name) for name in sorted(names))
        for heading, names in groups if names
    ]
    if errors:
        raise PathPolicyError("\n".join(errors))
    return rules
