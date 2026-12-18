#!/usr/bin/env python3
"""Summarise a Quartus compile for the GitHub Actions job summary.

Reads <out>/<rev>.fit.summary and <out>/<rev>.sta.summary, prints a markdown
report to stdout, emits ::warning/::error annotations, and exits non-zero only
when --fail-on-violation is given and either a slack (setup/hold/recovery/
removal/minimum pulse width, any corner) of a gated clock is negative, or the
timing summary could not be read completely (fail closed: no rows parsed, or no
setup and hold results for clk_sys and the bridge clock clk_74a).

Gated clocks are clk_sys (the Lynx and the save-state engine) and clk_74a (the
APF bridge and the state RAM's bridge port). Every other clock is reported, and
a negative slack there is flagged as a warning only.

Usage: quartus_report.py <output_files_dir> <revision> [--fail-on-violation]
No third-party dependencies.
"""
import os
import re
import sys

# Friendly names for the Lynx core clocks (core_top.sv mf_pllbase mp1 outclk_0..3).
CLOCK_NAMES = [
    (r"mf_pllbase_inst\|altera_pll_i\|general\[0\]", "clk_ram (64 MHz)"),
    (r"mf_pllbase_inst\|altera_pll_i\|general\[1\]", "clk_sys (64 MHz)"),
    (r"mf_pllbase_inst\|altera_pll_i\|general\[2\]", "clk_vid (7.11 MHz)"),
    (r"mf_pllbase_inst\|altera_pll_i\|general\[3\]", "clk_vid_90 (7.11 MHz)"),
    (r"audio_pll.*general\[(\d)\]", "audio_pll[\\1]"),
    (r"^clk_74a$", "clk_74a (bridge, 74.25 MHz)"),
    (r"^clk_74b$", "clk_74b"),
    (r"^bridge_spiclk$", "bridge_spiclk"),
]


def is_clk_sys(clk):
    return "mf_pllbase_inst|altera_pll_i|general[1]" in clk and "audio" not in clk


def is_clk_74a(clk):
    return clk == "clk_74a"


def gated(clk):
    return is_clk_sys(clk) or is_clk_74a(clk)


def friendly(clk):
    for pat, name in CLOCK_NAMES:
        m = re.search(pat, clk)
        if m:
            return m.expand(name)
    return clk


def parse_sta(path):
    """Return (rows, incomplete): rows = list of (corner, analysis, clock, slack, tns);
    incomplete = number of recognised result headers without a slack and TNS."""
    rows, cur, incomplete = [], {}, 0
    with open(path, errors="replace") as f:
        for line in f:
            line = line.rstrip("\n")
            m = re.match(r"^Type\s*:\s*(.+?) Model (Setup|Hold|Recovery|Removal|Minimum Pulse Width) '(.*)'\s*$", line)
            if m:
                if cur:
                    incomplete += 1
                cur = {"corner": m.group(1), "an": m.group(2), "clk": m.group(3)}
                continue
            m = re.match(r"^Slack\s*:\s*(-?[\d.]+)", line)
            if m and cur:
                cur["slack"] = float(m.group(1))
                continue
            m = re.match(r"^TNS\s*:\s*(-?[\d.]+)", line)
            if m and cur and "slack" in cur:
                rows.append((cur["corner"], cur["an"], cur["clk"], cur["slack"], float(m.group(1))))
                cur = {}
    if cur:
        incomplete += 1
    return rows, incomplete


def parse_fit(path):
    keep = ("Fitter Status", "Quartus Prime Version", "Device", "Logic utilization",
            "Total registers", "Total block memory bits", "Total RAM Blocks",
            "Total DSP Blocks", "Total PLLs", "Total pins")
    out = []
    with open(path, errors="replace") as f:
        for line in f:
            if ":" in line and line.split(":", 1)[0].strip().startswith(keep):
                k, v = line.split(":", 1)
                out.append((k.strip(), v.strip()))
    return out


def main(argv):
    if len(argv) < 3:
        sys.stderr.write(__doc__)
        return 2
    outdir, rev = argv[1], argv[2]
    fail_on_violation = "--fail-on-violation" in argv[3:]
    fit = os.path.join(outdir, rev + ".fit.summary")
    sta = os.path.join(outdir, rev + ".sta.summary")

    print("## Quartus build report\n")
    if os.path.exists(fit):
        print("### Fitter\n\n| Item | Value |\n|---|---|")
        for k, v in parse_fit(fit):
            print(f"| {k} | {v} |")
        print()
    else:
        print(f"`{fit}` not found (compile probably failed before the fitter).\n")

    if not os.path.exists(sta):
        print(f"`{sta}` not found - no timing data.\n")
        print("::warning::No timing summary found", file=sys.stderr)
        return 1 if fail_on_violation else 0

    rows, incomplete = parse_sta(sta)
    problems = []
    if not rows:
        problems.append("no timing results could be parsed from the timing summary")
    if incomplete:
        problems.append(f"{incomplete} timing result(s) without a slack could not be read")
    for check, label in ((is_clk_sys, "clk_sys"), (is_clk_74a, "clk_74a")):
        for an in ("Setup", "Hold"):
            if not any(an == r[1] and check(r[2]) for r in rows):
                problems.append(f"no {an} result for {label}")
    # Worst slack per (clock, analysis) across all corners.
    worst = {}
    for corner, an, clk, slack, tns in rows:
        key = (clk, an)
        if key not in worst or slack < worst[key][0]:
            worst[key] = (slack, tns, corner)
    clocks = sorted({c for c, _ in worst}, key=friendly)
    analyses = ["Setup", "Hold", "Recovery", "Removal", "Minimum Pulse Width"]

    print("### Timing (worst slack in ns across all corners; TNS in brackets)\n")
    print("| Clock | " + " | ".join(analyses) + " |")
    print("|---|" + "---|" * len(analyses))
    violations = []
    for clk in clocks:
        cells = []
        for an in analyses:
            if (clk, an) in worst:
                s, t, corner = worst[(clk, an)]
                mark = (" **FAIL**" if gated(clk) else " (warn)") if s < 0 else ""
                cells.append(f"{s:+.3f} ({t:.3f}){mark}")
                if s < 0:
                    msg = f"{an} {friendly(clk)} slack {s:+.3f} ns ({corner})"
                    if gated(clk):
                        violations.append(msg)
                    else:
                        print(f"::warning title=Timing (not gated)::{msg}", file=sys.stderr)
            else:
                cells.append("-")
        print(f"| {friendly(clk)} | " + " | ".join(cells) + " |")
    print()
    if violations:
        print("**TIMING NOT MET:**\n")
        for v in violations:
            print(f"- {v}")
            print(f"::warning title=Timing violation::{v}", file=sys.stderr)
        print()
    if problems:
        print("**TIMING NOT VERIFIED:**\n")
        for p in problems:
            print(f"- {p}")
            print(f"::warning title=Timing not verified::{p}", file=sys.stderr)
        print()
    if not violations and not problems:
        print("**All gated timing constraints (clk_sys, clk_74a) met.**\n")
    return 1 if ((violations or problems) and fail_on_violation) else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
