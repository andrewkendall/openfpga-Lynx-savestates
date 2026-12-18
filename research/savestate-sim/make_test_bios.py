#!/usr/bin/env python3
"""Builds a 512-byte test "boot ROM" for the save-state simulation.

This is NOT the Atari Lynx boot ROM. It is a small original 65C02 program, written only to
give the simulated core a busy, deterministic machine state to save and restore:
  * Mikey timers 0/2 run the video timing; timer 2 (VBL) raises an IRQ whose handler counts frames
  * timer 1 runs freely at a different prescale
  * display DMA is enabled and reads the frame buffer at $C000
  * the main loop steps a 16-bit LFSR and writes it into a ring at $1000-$5FFF, reads the next
    cartridge byte (RCART0) into a ring at $6000-$AFFF, counts its iterations ($0A-$0C), drives
    the Suzy multiplier and rewrites two palette registers

The image is mapped at $FE00-$FFFF; the vectors live in its last six bytes. The core starts
the CPU at $FF80, where a JMP leads to the program.
Output: one hex byte per line (for $readmemh).
"""
import sys

ORG = 0xFE00

# opcode table: (mnemonic, mode) -> opcode
OPS = {
    ("SEI", "imp"): 0x78, ("CLD", "imp"): 0xD8, ("CLI", "imp"): 0x58, ("CLC", "imp"): 0x18,
    ("TXS", "imp"): 0x9A, ("PHA", "imp"): 0x48, ("PLA", "imp"): 0x68, ("RTI", "imp"): 0x40,
    ("NOP", "imp"): 0xEA, ("INY", "imp"): 0xC8,
    ("LDA", "imm"): 0xA9, ("LDA", "zp"): 0xA5, ("LDA", "abs"): 0xAD, ("LDA", "izy"): 0xB1,
    ("LDX", "imm"): 0xA2, ("LDY", "imm"): 0xA0,
    ("STA", "zp"): 0x85, ("STA", "abs"): 0x8D, ("STA", "izy"): 0x91,
    ("EOR", "imm"): 0x49, ("CMP", "imm"): 0xC9, ("ADC", "imm"): 0x69,
    ("LSR", "zp"): 0x46, ("ROR", "zp"): 0x66, ("INC", "zp"): 0xE6,
    ("BCC", "rel"): 0x90, ("BNE", "rel"): 0xD0,
    ("JMP", "abs"): 0x4C,
}
SIZE = {"imp": 1, "imm": 2, "zp": 2, "izy": 2, "rel": 2, "abs": 3}

PROGRAM = """
reset:
    SEI
    CLD
    LDX #$FF
    TXS
    LDA #$9E
    STA $FD00      ; TIM0BKUP  (HBL)
    LDA #$18
    STA $FD01      ; TIM0CTLA  reload + count
    LDA #$68
    STA $FD08      ; TIM2BKUP  (VBL)
    LDA #$9F
    STA $FD09      ; TIM2CTLA  irq + reload + count + linked
    LDA #$37
    STA $FD04      ; TIM1BKUP
    LDA #$1B
    STA $FD05      ; TIM1CTLA  reload + count + clock 3
    LDA #$29
    STA $FD93      ; PBKUP
    LDA #$00
    STA $FD94      ; DISPADR low
    LDA #$C0
    STA $FD95      ; DISPADR high
    LDA #$0D
    STA $FD92      ; DISPCTL   dma on, colour, 4 bit
    LDA #$E1
    STA $00        ; LFSR low
    LDA #$AC
    STA $01        ; LFSR high
    LDA #$00
    STA $02        ; pointer low
    LDA #$10
    STA $03        ; pointer high ($1000)
    LDA #$00
    STA $04
    STA $05
    STA $10        ; frame counter low
    STA $11        ; frame counter high
    STA $08        ; cartridge log pointer low
    STA $0A        ; iteration counter
    STA $0B
    STA $0C
    LDA #$60
    STA $09        ; cartridge log pointer high ($6000)
    LDA $FCB2      ; first RCART0 read: the byte at power-on was never fetched
    CLI
loop:
    LSR $01
    ROR $00
    BCC noxor
    LDA $01
    EOR #$B4
    STA $01
noxor:
    LDA $00
    LDY #$00
    STA ($02),Y
    INC $02
    BNE nowrap
    INC $03
    LDA $03
    CMP #$60
    BNE nowrap
    LDA #$10
    STA $03        ; LFSR ring $1000-$5FFF
nowrap:
    LDA $FCB2      ; RCART0: next cartridge byte
    STA ($08),Y    ; Y is still 0
    INC $08
    BNE cartok
    INC $09
    LDA $09
    CMP #$B0
    BNE cartok
    LDA #$60
    STA $09        ; cartridge ring $6000-$AFFF
cartok:
    INC $0A        ; iteration counter
    BNE counted
    INC $0B
    BNE counted
    INC $0C
counted:
    LDA $00
    STA $FC52      ; MATHD
    LDA $01
    STA $FC53      ; MATHC
    LDA $04
    STA $FC54      ; MATHB
    LDA $05
    STA $FC55      ; MATHA (starts multiply)
    INC $05
    LDA $FC60      ; MATHH
    STA $06
    LDA $FC61      ; MATHG
    STA $07
    LDA $00
    STA $FDA3      ; GREEN3
    LDA $01
    STA $FDB7      ; BLUERED7
    JMP loop
irq:
    PHA
    INC $10
    BNE irqdone
    INC $11
irqdone:
    LDA #$FF
    STA $FD80      ; INTRST: clear all timer interrupts
    PLA
    RTI
"""


def parse(line):
    line = line.split(";", 1)[0].strip()
    if not line:
        return None
    if line.endswith(":"):
        return ("label", line[:-1])
    parts = line.split(None, 1)
    mn = parts[0].upper()
    arg = parts[1].strip() if len(parts) > 1 else ""
    if not arg:
        return ("op", mn, "imp", None)
    if arg.startswith("#$"):
        return ("op", mn, "imm", int(arg[2:], 16))
    if arg.startswith("($") and arg.endswith("),Y"):
        return ("op", mn, "izy", int(arg[2:-3], 16))
    if arg.startswith("$"):
        v = int(arg[1:], 16)
        return ("op", mn, "zp" if len(arg) <= 3 else "abs", v)
    # label operand
    if mn in ("BCC", "BNE"):
        return ("op", mn, "rel", arg)
    return ("op", mn, "abs", arg)


def assemble(src):
    items = [p for p in (parse(l) for l in src.splitlines()) if p]
    labels, pc = {}, ORG
    for it in items:
        if it[0] == "label":
            labels[it[1]] = pc
        else:
            pc += SIZE[it[2]]
    out, pc = [], ORG
    for it in items:
        if it[0] == "label":
            continue
        _, mn, mode, arg = it
        out.append(OPS[(mn, mode)])
        if mode in ("imm", "zp", "izy"):
            out.append(arg & 0xFF)
        elif mode == "abs":
            v = labels[arg] if isinstance(arg, str) else arg
            out += [v & 0xFF, v >> 8]
        elif mode == "rel":
            off = labels[arg] - (pc + 2)
            assert -128 <= off <= 127, f"branch to {arg} out of range"
            out.append(off & 0xFF)
        pc += SIZE[mode]
    return bytes(out), labels


def main():
    code, labels = assemble(PROGRAM)
    image = bytearray([0xEA] * 512)  # NOP fill
    assert len(code) <= 512 - 8, "program too large"
    image[: len(code)] = code
    # fixed trampoline into the main loop at $FFF0, so tests can resume the program there
    image[0x1F0:0x1F3] = bytes([0x4C, labels["loop"] & 0xFF, labels["loop"] >> 8])  # JMP loop
    # this core starts the CPU at $FF80 (the boot ROM entry), not at the reset vector
    image[0x180:0x183] = bytes([0x4C, labels["reset"] & 0xFF, labels["reset"] >> 8])  # JMP reset
    for vec, target in ((0x1FA, "irq"), (0x1FC, "reset"), (0x1FE, "irq")):  # NMI, RESET, IRQ
        image[vec] = labels[target] & 0xFF
        image[vec + 1] = labels[target] >> 8
    out = sys.argv[1] if len(sys.argv) > 1 else "test_bios.hex"
    with open(out, "w") as f:
        f.write("\n".join(f"{b:02x}" for b in image) + "\n")
    print(f"{len(code)} bytes of code, labels: " + ", ".join(f"{k}=${v:04X}" for k, v in labels.items()))


if __name__ == "__main__":
    main()
