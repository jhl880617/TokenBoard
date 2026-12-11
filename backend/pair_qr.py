"""Pure-Python zero-dependency ISO/IEC 18004 QR Code encoder (Version 1-15, Byte mode, ECC Level L) and terminal renderer."""

from __future__ import annotations

import struct
from pathlib import Path
from typing import Iterable
import zlib

# ISO/IEC 18004 Table 9 - Error correction characteristics for Level L, Versions 1..15:
# version -> (ec_codewords_per_block, g1_blocks, g1_data_codewords, g2_blocks, g2_data_codewords)
VERSION_SPECS: dict[int, tuple[int, int, int, int, int]] = {
    1: (7, 1, 19, 0, 0),
    2: (10, 1, 34, 0, 0),
    3: (15, 1, 55, 0, 0),
    4: (20, 1, 80, 0, 0),
    5: (26, 1, 108, 0, 0),
    6: (18, 2, 68, 0, 0),
    7: (20, 2, 78, 0, 0),
    8: (24, 2, 97, 0, 0),
    9: (30, 2, 116, 0, 0),
    10: (18, 2, 68, 2, 69),
    11: (20, 4, 81, 0, 0),
    12: (24, 2, 92, 2, 93),
    13: (26, 4, 107, 0, 0),
    14: (30, 3, 115, 1, 116),
    15: (22, 5, 87, 1, 88),
}

# ISO/IEC 18004 Annex E - Alignment pattern center coordinates for Versions 1..15.
ALIGNMENT_CENTERS: dict[int, tuple[int, ...]] = {
    1: (),
    2: (6, 18),
    3: (6, 22),
    4: (6, 26),
    5: (6, 30),
    6: (6, 34),
    7: (6, 22, 38),
    8: (6, 24, 42),
    9: (6, 26, 46),
    10: (6, 28, 50),
    11: (6, 30, 54),
    12: (6, 32, 58),
    13: (6, 34, 62),
    14: (6, 26, 46, 66),
    15: (6, 26, 48, 70),
}

# GF(256) lookup tables with primitive polynomial x^8 + x^4 + x^3 + x^2 + 1 (0x11D).
_GF_EXP = [0] * 512
_GF_LOG = [0] * 256
_x = 1
for _i in range(255):
    _GF_EXP[_i] = _x
    _GF_LOG[_x] = _i
    _x <<= 1
    if _x & 0x100:
        _x ^= 0x11D
for _i in range(255, 512):
    _GF_EXP[_i] = _GF_EXP[_i - 255]

_RS_GEN_CACHE: dict[int, list[int]] = {}


def _gf_mul(a: int, b: int) -> int:
    if a == 0 or b == 0:
        return 0
    return _GF_EXP[_GF_LOG[a] + _GF_LOG[b]]


def _rs_generator(degree: int) -> list[int]:
    cached = _RS_GEN_CACHE.get(degree)
    if cached is not None:
        return cached
    poly = [1]
    for i in range(degree):
        root = _GF_EXP[i]
        nxt = [0] * (len(poly) + 1)
        for j, coef in enumerate(poly):
            nxt[j] ^= coef
            nxt[j + 1] ^= _gf_mul(coef, root)
        poly = nxt
    _RS_GEN_CACHE[degree] = poly
    return poly


def _rs_remainder(data: list[int], ec_count: int) -> list[int]:
    gen = _rs_generator(ec_count)
    buf = list(data) + [0] * ec_count
    for i in range(len(data)):
        factor = buf[i]
        if factor == 0:
            continue
        for j in range(1, len(gen)):
            buf[i + j] ^= _gf_mul(gen[j], factor)
    return buf[len(data) :]


def _select_version(byte_len: int) -> int:
    for version in range(1, 16):
        _, g1_b, g1_d, g2_b, g2_d = VERSION_SPECS[version]
        capacity_bytes = g1_b * g1_d + g2_b * g2_d
        count_bits = 8 if version <= 9 else 16
        # Mode (4 bits) + Char count + Data (8 * byte_len) + up to 4-bit terminator padding fits capacity.
        needed_bits = 4 + count_bits + byte_len * 8
        if needed_bits <= capacity_bytes * 8:
            return version
    raise ValueError(f"配对载荷过长（{byte_len} 字节），超出 QR V15 L 最大容量（520 字节）。")


def _build_codewords(payload: bytes) -> tuple[int, list[int]]:
    version = _select_version(len(payload))
    ec_per_block, g1_b, g1_d, g2_b, g2_d = VERSION_SPECS[version]
    total_data_bytes = g1_b * g1_d + g2_b * g2_d
    count_bits = 8 if version <= 9 else 16

    bits: list[int] = []

    def push_bits(val: int, width: int) -> None:
        for shift in range(width - 1, -1, -1):
            bits.append((val >> shift) & 1)

    push_bits(0b0100, 4)  # Byte mode
    push_bits(len(payload), count_bits)
    for b in payload:
        push_bits(b, 8)

    max_bits = total_data_bytes * 8
    terminator = min(4, max_bits - len(bits))
    bits.extend([0] * terminator)
    while len(bits) % 8 != 0:
        bits.append(0)

    data_codewords: list[int] = []
    for idx in range(0, len(bits), 8):
        byte_val = 0
        for off in range(8):
            byte_val = (byte_val << 1) | bits[idx + off]
        data_codewords.append(byte_val)

    pad_bytes = (0xEC, 0x11)
    pad_idx = 0
    while len(data_codewords) < total_data_bytes:
        data_codewords.append(pad_bytes[pad_idx & 1])
        pad_idx += 1

    blocks: list[list[int]] = []
    ec_blocks: list[list[int]] = []
    cursor = 0
    for count, size in ((g1_b, g1_d), (g2_b, g2_d)):
        for _ in range(count):
            blk = data_codewords[cursor : cursor + size]
            cursor += size
            blocks.append(blk)
            ec_blocks.append(_rs_remainder(blk, ec_per_block))

    interleaved: list[int] = []
    max_data_len = max(len(b) for b in blocks)
    for i in range(max_data_len):
        for b in blocks:
            if i < len(b):
                interleaved.append(b[i])
    for i in range(ec_per_block):
        for ec in ec_blocks:
            interleaved.append(ec[i])
    return version, interleaved


def _place_function_patterns(version: int) -> tuple[list[list[bool]], list[list[bool]]]:
    n = 17 + 4 * version
    modules = [[False] * n for _ in range(n)]
    reserved = [[False] * n for _ in range(n)]

    def set_fn(r: int, c: int, dark: bool) -> None:
        modules[r][c] = dark
        reserved[r][c] = True

    def place_finder(top: int, left: int) -> None:
        for dr in range(-1, 8):
            for dc in range(-1, 8):
                r, c = top + dr, left + dc
                if not (0 <= r < n and 0 <= c < n):
                    continue
                if dr in (-1, 7) or dc in (-1, 7):
                    set_fn(r, c, False)
                else:
                    on_outer = dr in (0, 6) or dc in (0, 6)
                    in_center = 2 <= dr <= 4 and 2 <= dc <= 4
                    set_fn(r, c, on_outer or in_center)

    place_finder(0, 0)
    place_finder(0, n - 7)
    place_finder(n - 7, 0)

    # Alignment patterns (skip corners occupied by finders).
    centers = ALIGNMENT_CENTERS[version]
    for cr in centers:
        for cc in centers:
            if (cr <= 8 and cc <= 8) or (cr <= 8 and cc >= n - 9) or (cr >= n - 9 and cc <= 8):
                continue
            for dr in range(-2, 3):
                for dc in range(-2, 3):
                    dark = abs(dr) == 2 or abs(dc) == 2 or (dr == 0 and dc == 0)
                    set_fn(cr + dr, cc + dc, dark)

    # Timing patterns along row 6 and column 6.
    for idx in range(8, n - 8):
        dark = (idx % 2) == 0
        if not reserved[6][idx]:
            set_fn(6, idx, dark)
        if not reserved[idx][6]:
            set_fn(idx, 6, dark)

    # Dark module fixed at (4 * version + 9, 8).
    set_fn(4 * version + 9, 8, True)

    # Reserve format information areas (will be written after masking).
    for i in range(9):
        if i != 6:
            reserved[8][i] = True
            reserved[i][8] = True
    for i in range(n - 8, n):
        reserved[8][i] = True
    for i in range(n - 7, n):
        reserved[i][8] = True

    # Version information blocks for version >= 7 (18-bit BCH(0x1F25)).
    if version >= 7:
        val = version << 12
        for shift in range(5, -1, -1):
            if val & (1 << (shift + 12)):
                val ^= 0x1F25 << shift
        vbits = (version << 12) | val
        for i in range(18):
            dark = bool((vbits >> i) & 1)
            a = n - 11 + (i % 3)
            b = i // 3
            set_fn(b, a, dark)
            set_fn(a, b, dark)

    return modules, reserved


def _place_data(modules: list[list[bool]], reserved: list[list[bool]], codewords: list[int]) -> None:
    n = len(modules)
    bit_stream: list[bool] = []
    for cw in codewords:
        for shift in range(7, -1, -1):
            bit_stream.append(bool((cw >> shift) & 1))

    bit_idx = 0
    total_bits = len(bit_stream)
    upward = True
    col = n - 1
    while col > 0:
        if col == 6:
            col -= 1
        row_range: Iterable[int] = range(n - 1, -1, -1) if upward else range(0, n)
        for r in row_range:
            for dc in (0, -1):
                c = col + dc
                if not reserved[r][c]:
                    modules[r][c] = bit_stream[bit_idx] if bit_idx < total_bits else False
                    bit_idx += 1
        upward = not upward
        col -= 2


def _mask_condition(mask_id: int, r: int, c: int) -> bool:
    if mask_id == 0:
        return (r + c) % 2 == 0
    if mask_id == 1:
        return r % 2 == 0
    if mask_id == 2:
        return c % 3 == 0
    if mask_id == 3:
        return (r + c) % 3 == 0
    if mask_id == 4:
        return (r // 2 + c // 3) % 2 == 0
    if mask_id == 5:
        return ((r * c) % 2 + (r * c) % 3) == 0
    if mask_id == 6:
        return ((r * c) % 2 + (r * c) % 3) % 2 == 0
    return ((r + c) % 2 + (r * c) % 3) % 2 == 0


def _write_format(modules: list[list[bool]], mask_id: int) -> None:
    n = len(modules)
    # Level L indicator = 0b01
    fmt = (0b01 << 3) | mask_id
    val = fmt << 10
    for shift in range(4, -1, -1):
        if val & (1 << (shift + 10)):
            val ^= 0x537 << shift
    bits = ((fmt << 10) | val) ^ 0x5412

    for i in range(15):
        dark = bool((bits >> i) & 1)
        # First copy: bits 0..5 go down col 8 rows 0..5, bit 6 at (7,8), bit 7 at (8,8), bit 8 at (8,7), bits 9..14 at (8, 14-i).
        if i < 6:
            modules[i][8] = dark
        elif i == 6:
            modules[7][8] = dark
        elif i == 7:
            modules[8][8] = dark
        elif i == 8:
            modules[8][7] = dark
        else:
            modules[8][14 - i] = dark

        # Second copy: bits 0..7 along row 8 cols n-1..n-8, bits 8..14 up col 8 rows n-7..n-1.
        if i < 8:
            modules[8][n - 1 - i] = dark
        else:
            modules[n - 15 + i][8] = dark


def _penalty_score(modules: list[list[bool]]) -> int:
    n = len(modules)
    score = 0

    # Rule 1: 5+ consecutive same-color modules horizontally & vertically.
    for r in range(n):
        run = 1
        prev = modules[r][0]
        for c in range(1, n):
            cur = modules[r][c]
            if cur == prev:
                run += 1
            else:
                if run >= 5:
                    score += 3 + (run - 5)
                prev = cur
                run = 1
        if run >= 5:
            score += 3 + (run - 5)

    for c in range(n):
        run = 1
        prev = modules[0][c]
        for r in range(1, n):
            cur = modules[r][c]
            if cur == prev:
                run += 1
            else:
                if run >= 5:
                    score += 3 + (run - 5)
                prev = cur
                run = 1
        if run >= 5:
            score += 3 + (run - 5)

    # Rule 2: 2x2 blocks of same color.
    for r in range(n - 1):
        row_a = modules[r]
        row_b = modules[r + 1]
        for c in range(n - 1):
            v = row_a[c]
            if row_a[c + 1] == v and row_b[c] == v and row_b[c + 1] == v:
                score += 3

    # Rule 3: finder-like 1:1:3:1:1 patterns (with 4 light modules on either side).
    p1 = (True, False, True, True, True, False, True, False, False, False, False)
    p2 = (False, False, False, False, True, False, True, True, True, False, True)
    for r in range(n):
        row = modules[r]
        for c in range(n - 10):
            seg = tuple(row[c : c + 11])
            if seg == p1 or seg == p2:
                score += 40
    for c in range(n):
        col = [modules[r][c] for r in range(n)]
        for r in range(n - 10):
            seg = tuple(col[r : r + 11])
            if seg == p1 or seg == p2:
                score += 40

    # Rule 4: dark ratio deviation from 50%.
    dark_count = sum(1 for row in modules for cell in row if cell)
    pct = (dark_count * 100) // (n * n)
    prev5 = abs(pct - (pct % 5) - 50) // 5
    next5 = abs(pct + (5 - (pct % 5)) - 50) // 5
    score += min(prev5, next5) * 10
    return score


def encode_matrix(text: str) -> list[list[bool]]:
    """Encodes UTF-8 `text` as an ISO/IEC 18004 QR boolean matrix (True = dark)."""
    payload = text.encode("utf-8")
    version, codewords = _build_codewords(payload)
    base_modules, reserved = _place_function_patterns(version)
    _place_data(base_modules, reserved, codewords)

    n = len(base_modules)
    best_matrix: list[list[bool]] | None = None
    best_score = 10**9

    for mask_id in range(8):
        candidate = [
            [
                (not base_modules[r][c] if (not reserved[r][c] and _mask_condition(mask_id, r, c)) else base_modules[r][c])
                for c in range(n)
            ]
            for r in range(n)
        ]
        _write_format(candidate, mask_id)
        score = _penalty_score(candidate)
        if score < best_score:
            best_score = score
            best_matrix = candidate

    assert best_matrix is not None
    return best_matrix


def render_terminal(text: str, ansi: bool = True, border: int = 2) -> str:
    """Renders `text` into a high-contrast compact half-block terminal QR code."""
    matrix = encode_matrix(text)
    n = len(matrix)
    total = n + 2 * border

    def is_dark(r: int, c: int) -> bool:
        mr = r - border
        mc = c - border
        if 0 <= mr < n and 0 <= mc < n:
            return matrix[mr][mc]
        return False

    # Paint black foreground on white background so dark terminal themes stay reliably scannable.
    prefix = "\x1b[47;30m" if ansi else ""
    suffix = "\x1b[0m" if ansi else ""
    lines: list[str] = []
    for r in range(0, total, 2):
        chars: list[str] = []
        for c in range(total):
            top = is_dark(r, c)
            bottom = is_dark(r + 1, c) if r + 1 < total else False
            if top and bottom:
                chars.append("█")
            elif top:
                chars.append("▀")
            elif bottom:
                chars.append("▄")
            else:
                chars.append(" ")
        lines.append(f"  {prefix}{''.join(chars)}{suffix}")
    return "\n".join(lines)


def render_png_bytes(text: str, scale: int = 8, border: int = 4) -> bytes:
    """Renders `text` into a crisp monochrome PNG byte buffer using Python stdlib only."""
    matrix = encode_matrix(text)
    n = len(matrix)
    dim = (n + 2 * border) * scale
    raw_rows = bytearray()
    for py in range(dim):
        mr = py // scale - border
        raw_rows.append(0)  # PNG filter type 0 (None)
        if 0 <= mr < n:
            row_mods = matrix[mr]
            for px in range(dim):
                mc = px // scale - border
                dark = 0 <= mc < n and row_mods[mc]
                raw_rows.append(0x00 if dark else 0xFF)
        else:
            raw_rows.extend(b"\xff" * dim)

    def chunk(tag: bytes, data: bytes) -> bytes:
        body = tag + data
        return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF)

    ihdr = struct.pack(">IIBBBBB", dim, dim, 8, 0, 0, 0, 0)  # 8-bit grayscale
    idat = zlib.compress(bytes(raw_rows), level=6)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")


def write_png(text: str, output_path: Path, scale: int = 8, border: int = 4) -> Path:
    """Writes a standard grayscale QR PNG file natively readable by macOS CoreImage & iOS."""
    output_path.write_bytes(render_png_bytes(text, scale=scale, border=border))
    try:
        output_path.chmod(0o600)
    except OSError:
        pass
    return output_path
