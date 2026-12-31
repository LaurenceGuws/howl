"""Check the paired workspace/app manifests, optionally staging the release pair."""
from pathlib import Path
import re
import sys

WATTLE = "https://github.com/LaurenceGuws/wattle/releases/download"
CHILDREN = {
    ".": {"wattle_text"},
    "howl-app": {"wattle_text", "wattle_ui", "wattle_window", "wattle_platform", "wattle_unicode"},
}


def require(condition, message):
    if not condition:
        sys.exit(f"release manifests: {message}")


def manifest(path):
    front, marker, rest = path.read_text().partition("    .dependencies = .{\n")
    body, end, tail = rest.partition("    },\n")
    require(marker and end, f"{path}: expected a multiline dependency map")
    deps = {}
    for line in body.splitlines():
        dep = re.fullmatch(r'        \.(\w+) = \.\{ (.+) \},', line)
        require(dep and dep[1] not in deps, f"{path}: invalid or duplicate dependency")
        deps[dep[1]] = dep[2]
    return front + tail, deps


def validate(root, stage):
    text = []
    for directory, children in CHILDREN.items():
        folder = root / directory
        dev_file = folder / "build.zig.zon"
        rel_file = folder / "build.release.zon"
        dev_shape, dev = manifest(dev_file)
        rel_shape, release = manifest(rel_file)
        require(dev_shape == rel_shape and dev.keys() == release.keys(),
                f"{directory}: release may only change dependency sources")
        require({k for k in dev if k.startswith("wattle")} == children,
                f"{directory}: use only the Wattle child dependencies")
        up = "../" if directory == "." else "../../"
        for name, source in release.items():
            if name in children:
                package = name.replace("_", "-")
                require(dev[name] == f'.path = "{up}wattle/{package}"',
                        f"{directory}: {name} must come from the local Wattle checkout in dev")
                pin = re.fullmatch(r'\.url = "([^"]+)", \.hash = "([^"]+)"', source)
                require(pin, f"{directory}: {name} must be a URL/hash pin")
                url = re.fullmatch(rf'{re.escape(WATTLE)}/{package}-v([0-9A-Za-z.+-]+)/{package}-\1\.tar\.gz', pin[1])
                require(url and re.fullmatch(rf'{name}-{re.escape(url[1])}-[A-Za-z0-9_-]+', pin[2]),
                        f"{directory}: {name} release URL and Zig hash must identify the same package version")
            elif name in {"cli_mod", "process_mod", "debug_mod"}:
                package = name.replace("_", "-")
                expected = source if name == "debug_mod" else f'.path = "../../{package}"'
                require(dev[name] == expected, f"{directory}: {name} dev dependency must match its ownership")
                require(re.fullmatch(rf'\.url = "git\+https://github\.com/LaurenceGuws/{package}\.git#[0-9a-f]{{40}}", '
                                     rf'\.hash = "{name}-[0-9A-Za-z._+-]+"', source),
                        f"{directory}: {name} needs an exact commit and hash")
            else:
                local = re.fullmatch(r'\.path = "([^"]+)"', source)
                require(local and not Path(local[1]).is_absolute() and source == dev[name],
                        f"{directory}: {name} must preserve its internal path")
                child = (folder / local[1]).resolve()
                require(child.is_relative_to(root) and (child / "build.zig.zon").is_file(),
                        f"{directory}: {name} escapes the workspace or is missing")
        text.append(release["wattle_text"])
    require(text[0] == text[1], "root and app must pin the same Wattle Text archive")
    if stage:
        for directory in CHILDREN:
            folder = root / directory
            (folder / "build.release.zon").replace(folder / "build.zig.zon")


if __name__ == "__main__":
    require(len(sys.argv) == 2 or len(sys.argv) == 3 and sys.argv[2] == "--stage",
            "usage: release-manifests.py WORKSPACE [--stage]")
    validate(Path(sys.argv[1]).resolve(), len(sys.argv) == 3)
