"""Run one Power DI audit suite with LuaJIT, without a game session or save files."""

import argparse
import json
import os
from pathlib import Path

from lupa.luajit21 import LuaRuntime, lua_type


ROOT = Path(__file__).resolve().parents[2]
DEFAULT_DARKTIDE = "/mnt/c/Staging/Darktide-Source-Code"


def as_json_value(value):
    if lua_type(value) != "table":
        return value
    keys = list(value.keys())
    if keys and all(type(key) is int and 1 <= key <= len(keys) for key in keys):
        return [as_json_value(value[i]) for i in range(1, len(keys) + 1)]
    return {str(key): as_json_value(value[key]) for key in keys}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("suite", choices=("capture", "storage", "generation", "ui"))
    args = parser.parse_args()
    darktide = Path(os.environ.get("DARKTIDE_SOURCE", DEFAULT_DARKTIDE)).resolve()
    os.chdir(ROOT)

    # Dataset template hashes encode string.dump output, not just UTF-8 text.
    lua = LuaRuntime(unpack_returned_tuples=True, encoding="latin-1")
    lua.globals().PDI_ROOT = os.fsencode(ROOT / "scripts/mods/Power_DI")
    lua.globals().DARKTIDE_SOURCE = os.fsencode(darktide)
    lua.globals().cjson = lua.table(
        encode=lambda value: json.dumps(as_json_value(value), sort_keys=True)
    )
    lua.execute(f'assert(loadfile("tests/audit/{args.suite}.lua"))()')
    print(f"{args.suite}: passed", flush=True)


if __name__ == "__main__":
    main()
