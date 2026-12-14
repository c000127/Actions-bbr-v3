#!/usr/bin/env python3
"""Apply the isolated aggressive BBRv3 profile to a XanMod source file.

Fail closed if upstream changes any of the expected BBRv3 constructs; a build
must not publish a kernel with only some of the intended changes applied.
"""

import argparse
from pathlib import Path
import re
import sys


def replace_once(source: str, pattern: str, replacement: str, label: str) -> str:
    result, count = re.subn(pattern, replacement, source, flags=re.MULTILINE)
    if count != 1:
        raise ValueError(f"{label}: expected one matching BBRv3 definition, found {count}")
    return result


def apply_profile(source: str) -> str:
    if not re.search(r"(?m)^#define\s+BBR_VERSION\s+3\s*$", source):
        raise ValueError("BBR_VERSION 3 was not found")
    if not re.search(r"(?m)^#define[ \t]+BBR_SCALE[ \t]+8(?:[ \t]*/\*[^\n]*\*/)?[ \t]*$", source):
        raise ValueError("unsupported BBR fixed-point scale")
    gain_bits = re.search(r"\bpacing_gain\s*:\s*(\d+)", source)
    if not gain_bits or (277 * (1 << 8) // 100 + 1) >= (1 << int(gain_bits.group(1))):
        raise ValueError("2.77x startup gain does not fit in the pacing_gain field")
    if not re.search(r"if\s*\(\s*bbr_param\(sk,\s*full_loss_cnt\)\s*&&", source):
        raise ValueError("cannot verify that a zero full_loss_cnt disables the STARTUP loss exit")
    cruise_matches = re.findall(r"(?m)^(\s*)BBR_UNIT\s*,\s*/\* CRUISE:[^\n]*\*/", source)
    if len(cruise_matches) != 1:
        raise ValueError(f"cruise pacing gain: expected one matching BBRv3 definition, found {len(cruise_matches)}")
    startup_matches = re.findall(
        r"(?m)^static const int bbr_startup_pacing_gain\s*=\s*BBR_UNIT\s*\*\s*277\s*/\s*100\s*\+\s*1\s*;",
        source,
    )
    if len(startup_matches) != 1:
        raise ValueError(f"startup pacing gain: expected one matching BBRv3 definition, found {len(startup_matches)}")

    # Zero-bloat evening-peak BBRv3 profile (v2):
    # Keep STARTUP=2.77x and PROBE_BW CRUISE=1.00x so clean international hops
    # experience zero standing queue bloat, while tuning loss tolerance and
    # recovery parameters so 5-15% evening-peak non-congestion loss does not
    # collapse inflight_hi.
    source = replace_once(
        source,
        r"^static const u32 bbr_beta\s*=\s*BBR_UNIT\s*\*\s*30\s*/\s*100\s*;[^\n]*",
        "static const u32 bbr_beta = BBR_UNIT * 15 / 100; /* aggressive v2: gentler 15% loss cut */",
        "loss backoff beta",
    )
    source = replace_once(
        source,
        r"^static const u32 bbr_loss_thresh\s*=\s*BBR_UNIT\s*\*\s*2\s*/\s*100\s*;[^\n]*",
        "static const u32 bbr_loss_thresh = BBR_UNIT * 25 / 100; /* aggressive v2: 25% loss thresh */",
        "loss threshold",
    )
    source = replace_once(
        source,
        r"^static const bool bbr_loss_probe_recovery\s*=\s*true\s*;[^\n]*",
        "static const bool bbr_loss_probe_recovery = false; /* aggressive v2: ignore single-TLP cut */",
        "TLP loss probe recovery",
    )
    source = replace_once(
        source,
        r"^static const u32 bbr_full_loss_cnt\s*=\s*6\s*;[^\n]*",
        "static const u32 bbr_full_loss_cnt = 0; /* aggressive v2: disable loss-triggered STARTUP exit */",
        "STARTUP loss exit",
    )
    source = replace_once(
        source,
        r"^static const u32 bbr_inflight_headroom\s*=\s*BBR_UNIT\s*\*\s*15\s*/\s*100\s*;[^\n]*",
        "static const u32 bbr_inflight_headroom = BBR_UNIT * 10 / 100; /* aggressive v2: 10% headroom */",
        "inflight headroom",
    )
    source = replace_once(
        source,
        r"^static const u32 bbr_bw_probe_max_rounds\s*=\s*63\s*;[^\n]*",
        "static const u32 bbr_bw_probe_max_rounds = 32; /* aggressive v2: 2x faster post-loss reprobe */",
        "bw probe max rounds",
    )
    source = replace_once(
        source,
        r"^static const u32 bbr_bw_probe_base_us\s*=\s*2\s*\*\s*USEC_PER_SEC\s*;[^\n]*",
        "static const u32 bbr_bw_probe_base_us = 1 * USEC_PER_SEC; /* aggressive v2: 1s base probe wait */",
        "bw probe base wait",
    )
    source = replace_once(
        source,
        r"^(#define\s+BBR_VERSION\s+3\s*)$",
        r"\1\n/* BBRV3_AGGRESSIVE_PROFILE: v2 zero-bloat cruise 1.0x, loss 25%, beta 15%, headroom 10%, probe 1s/32r, tlp_recovery=false */",
        "profile marker",
    )
    return source


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="path to net/ipv4/tcp_bbr.c")
    args = parser.parse_args()
    try:
        original = args.source.read_text(encoding="utf-8")
        updated = apply_profile(original)
        args.source.write_text(updated, encoding="utf-8")
    except (OSError, UnicodeError, ValueError) as exc:
        print(f"Aggressive BBRv3 profile was not applied: {exc}", file=sys.stderr)
        return 1
    print(f"Applied aggressive BBRv3 profile to {args.source}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
