"""Exercise the actual executable with no desktop or user configuration access."""
if not __debug__:
    raise SystemExit("This test requires Python assertions; disable optimization")

import json
import os
from pathlib import Path
import subprocess
import sys

app, fixture, version = sys.argv[1:]
app = str(Path(app).resolve())
root = Path(fixture).resolve().parent.parent
env = {"PATH": os.defpath, "NO_COLOR": "1"}
count = 0


def run(args, code=0, config=False):
    global count
    child_env = dict(env)
    if config:
        child_env["XDG_CONFIG_HOME"] = str(root)
    result = subprocess.run(
        [app, *args], env=child_env, cwd=root, capture_output=True,
        text=True, timeout=5, check=False,
    )
    assert result.returncode == code, (args, result)
    if code:
        assert not result.stdout, (args, result.stdout)
    count += 1
    return result


def candidates(*args, config=False):
    result = run(["__cli_complete_v1", *args], config=config)
    values = [line.split("\t", 1)[0] for line in result.stdout.splitlines()]
    assert len(values) == len(set(values)), values
    return values


help_text = run(["--help"]).stdout
assert "--profile" in help_text and "--cwd" in help_text and "--hold" in help_text
assert "howl-app <COMMAND>" in help_text
assert "howl-app [OPTIONS] [-- ARGV...]" in help_text
assert run(["-h"]).stdout == help_text
for args in (["completion", "--help"], ["help", "completion"]):
    child = run(args).stdout
    assert "--profile" not in child and "--cwd" not in child and "--hold" not in child
    assert "SHELL" in child
assert run(["--version"]).stderr == f"Howl {version} (Zig Wattle app)\n"
assert run(["-V"]).stderr == f"Howl {version} (Zig Wattle app)\n"
for shell in ("bash", "fish", "zsh", "nu", "pwsh"):
    assert "howl-app" in run(["completion", shell]).stdout
for args in (
    ["--bogus"], ["--profile"], ["--cwd"], ["--"], ["--hold"], ["--hold", "--"], ["completion"],
    ["completion", "sh"], ["completion", "fish", "--profile", "local"],
    ["--profile", "local", "completion", "fish"],
    ["--cwd", "/", "completion", "fish"],
    ["completion", "bash", "--cwd", "/"], ["completion", "bash", "--hold"], ["--hold", "completion", "bash"],
    ["completion", "bash", "--", "literal"],
    ["__cli_describe_v1", "extra"], ["__cli_complete_v1"],
    ["--profile", "local", "--profile", "local"],
    ["--cwd", "x" * 16385],
):
    run(args, 2)
for args in (
    ["--profile", "missing"], ["--cwd", ""],
    ["--cwd", "/nonexistent/howl-cli-fixture"], ["--", ""],
    ["--", "/nonexistent/howl-cli-executable"],
):
    assert "Try 'howl-app --help'" in run(args, 2, config=True).stderr
schema = json.loads(run(["__cli_describe_v1"]).stdout)
assert schema["schema"] == "cli-mod/grammar/v1"
parent, child = schema["commands"]
assert {o["name"] for o in parent["options"]} == {"profile", "cwd", "hold"}
assert all(not o["inherited"] for o in parent["options"])
assert child["path"] == ["howl-app", "completion"] and not child["options"]
assert candidates("completion", "--") == ["--help"]
assert "completion" not in candidates("--profile", "local", "comp")
assert candidates("completion", "f") == ["fish"]
assert candidates("--ho") == ["--hold"]
assert candidates("--hold", "comp") == []
assert candidates("--profile", "", config=True) == ["local", "fixture"]
assert candidates("--cwd", "how", config=True) == ["howl/"]
print(f"Howl offline CLI: {count}/{count} executable cases passed")
