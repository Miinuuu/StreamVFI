#!/usr/bin/env python3
"""Extract 64x16 config_rom and 256x16 func_lut .mem files for RTL $readmemh initialization."""

from __future__ import annotations

import hashlib
import json
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]

XDA_CONFIG_WORDS = 64
XDA_FUNCTION_WORDS = 256
XDA_IMAGE_FORMAT = "xda.u16be.config64.function256.v1"
XDA_CATALOG_FUNCTIONS = (
    "exp",
    "gelu",
    "hardswish",
    "mish",
    "reciprocal",
    "rsqrt",
    "sigmoid",
    "silu",
    "tanh",
)
_XDA_BASE_MASK = 0xFF
_XDA_INTERP_LSB = 9
_XDA_CLAMP = 1 << 12

PROFILES = ("rsqrt_uniform", "exp", "reciprocal", "gelu", "sigmoid")


def _xda_payload_sha256(
    config_words: tuple[int, ...], function_words: tuple[int, ...]
) -> str:
    digest = hashlib.sha256()
    digest.update(XDA_IMAGE_FORMAT.encode("ascii") + b"\0")
    for table_id, words in enumerate((config_words, function_words)):
        digest.update(bytes((table_id,)))
        digest.update(len(words).to_bytes(2, "big"))
        for word in words:
            digest.update(int(word).to_bytes(2, "big"))
    return digest.hexdigest()


def _fp16_times_power_of_two(word: int, shift: int) -> int:
    exponent = (word >> 10) & 0x1F
    if word & 0x8000 or not 1 <= exponent <= 30 or not 1 <= exponent + shift <= 30:
        raise ValueError("Derived XDA word must stay a positive normal FP16 value")
    return word + (shift << 10)


def _derive_rsqrt_uniform(
    config_words: tuple[int, ...], function_words: tuple[int, ...]
) -> tuple[tuple[int, ...], tuple[int, ...]]:
    base15 = config_words[15] & _XDA_BASE_MASK
    base16 = config_words[16] & _XDA_BASE_MASK
    base17 = config_words[17] & _XDA_BASE_MASK
    infinity = config_words[31]

    sources = {
        15: function_words[base15 : base15 + 8],
        16: function_words[base16 : base16 + 8],
    }
    tail = function_words[base17]

    config = [0] * XDA_CONFIG_WORDS
    function = [0] * XDA_FUNCTION_WORDS
    config[0] = _XDA_CLAMP | (3 << _XDA_INTERP_LSB)
    function[0:8] = function_words[0:32:4]
    for exponent in range(1, 31):
        source = 15 if (exponent % 2 == 1) else 16
        shift = (source - exponent) // 2
        config[exponent] = (3 << _XDA_INTERP_LSB) | (8 * exponent)
        function[8 * exponent : 8 * exponent + 8] = [
            _fp16_times_power_of_two(word, shift) for word in sources[source]
        ]
    function[248] = _fp16_times_power_of_two(tail, (16 - 30) // 2)
    function[249] = function_words[infinity & _XDA_BASE_MASK]
    config[31] = (infinity & ~_XDA_BASE_MASK) | 249
    config[32:] = config_words[32:]
    return tuple(config), tuple(function)


def load_xda_catalog(
    lut_dir: Path,
) -> dict[str, tuple[tuple[int, ...], tuple[int, ...]]]:
    manifest = json.loads((lut_dir / "xda_common_catalog.json").read_text(encoding="utf-8"))
    catalog_text = (lut_dir / "xda_common_catalog.mem").read_text(encoding="ascii")
    if hashlib.sha256(catalog_text.encode("ascii")).hexdigest() != manifest["catalog_sha256"]:
        raise ValueError("XDA catalog SHA-256 mismatch against manifest")

    rows = [int(line, 16) for line in catalog_text.splitlines() if line.strip()]
    if len(rows) != XDA_CONFIG_WORDS + XDA_FUNCTION_WORDS:
        raise ValueError(f"Expected 320 XDA catalog rows, got {len(rows)}")

    tables: dict[str, tuple[tuple[int, ...], tuple[int, ...]]] = {}
    for image_id, name in enumerate(XDA_CATALOG_FUNCTIONS):
        words = tuple((row >> (image_id * 16)) & 0xFFFF for row in rows)
        cfg = words[:XDA_CONFIG_WORDS]
        fn = words[XDA_CONFIG_WORDS:]
        if _xda_payload_sha256(cfg, fn) != manifest["images"][image_id]["sha256"]:
            raise ValueError(f"XDA image digest mismatch for {name!r}")
        tables[name] = (cfg, fn)

    tables["rsqrt_uniform"] = _derive_rsqrt_uniform(*tables["rsqrt"])
    return tables


def main() -> None:
    lut_dir = REPO_ROOT / "hw" / "lut_config"
    mem_dir = lut_dir / "mem"
    mem_dir.mkdir(parents=True, exist_ok=True)
    tables = load_xda_catalog(lut_dir)

    for fn in PROFILES:
        cfg_words, fn_words = tables[fn]
        (mem_dir / f"{fn}_config.mem").write_text(
            "\n".join(f"{w:04X}" for w in cfg_words) + "\n", encoding="ascii"
        )
        (mem_dir / f"{fn}_config_12b.mem").write_text(
            "\n".join(f"{((((w >> 9) & 0xF) << 8) | (w & 0xFF)):03X}" for w in cfg_words) + "\n",
            encoding="ascii",
        )
        (mem_dir / f"{fn}_func.mem").write_text(
            "\n".join(f"{w:04X}" for w in fn_words) + "\n", encoding="ascii"
        )
        (mem_dir / f"{fn}_func_even_128x16.mem").write_text(
            "\n".join(f"{w:04X}" for w in fn_words[0::2]) + "\n", encoding="ascii"
        )
        (mem_dir / f"{fn}_func_odd_128x16.mem").write_text(
            "\n".join(f"{w:04X}" for w in fn_words[1::2]) + "\n", encoding="ascii"
        )

    # Also write packed 4-profile SFU tables (0: rsqrt_uniform, 1: exp, 2: reciprocal, 3: gelu)
    sfu4_cfg = []
    sfu4_cfg12 = []
    sfu4_fn = []
    for fn in ("rsqrt_uniform", "exp", "reciprocal", "gelu"):
        cfg_w, fn_w = tables[fn]
        sfu4_cfg.extend(f"{w:04X}" for w in cfg_w)
        sfu4_cfg12.extend(f"{((((w >> 9) & 0xF) << 8) | (w & 0xFF)):03X}" for w in cfg_w)
        sfu4_fn.extend(f"{w:04X}" for w in fn_w)
    (mem_dir / "sfu4_config_256x16.mem").write_text("\n".join(sfu4_cfg) + "\n", encoding="ascii")
    (mem_dir / "sfu4_config_256x12.mem").write_text("\n".join(sfu4_cfg12) + "\n", encoding="ascii")
    (mem_dir / "sfu4_func_1024x16.mem").write_text("\n".join(sfu4_fn) + "\n", encoding="ascii")
    (mem_dir / "sfu4_func_even_512x16.mem").write_text("\n".join(sfu4_fn[0::2]) + "\n", encoding="ascii")
    (mem_dir / "sfu4_func_odd_512x16.mem").write_text("\n".join(sfu4_fn[1::2]) + "\n", encoding="ascii")
    print(f"Generated {len(PROFILES)*4 + 4} XDA .mem files in {mem_dir}")


if __name__ == "__main__":
    main()
