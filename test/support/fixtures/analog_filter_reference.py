"""Reference implementation of the Trenino analog filter core (firmware 3.5.0).

The firmware (src/analog_filter.*) and the app (Trenino.Hardware.AnalogFilter)
must produce exactly the same output as FilterCore for the same input ticks.
Run this file to regenerate filter_vectors.json and filter_vectors.h.
"""
import json
import random

SETTLE_TICKS = 38       # ~150 ms at 4 ms per tick
KEEPALIVE_TICKS = 500   # ~2 s
# (hysteresis, smoothing) per level 1..10. Lives in the app only.
LADDER = [(1, 2), (2, 3), (2, 4), (3, 5), (4, 5), (6, 5), (8, 6), (12, 6), (16, 6), (24, 6)]
DEFAULT_LEVEL = 4
FAST_SHIFT = 2        # the fast stage averages about 4 ticks
MARGIN_LEVELS = 2     # the app applies this many levels above the lightest silent one


class FilterCore:
    """Two smoothers and a hysteresis gate, all in integer maths.

    fast: light smoothing (shift min(FAST_SHIFT, smoothing)) that follows the lever.
    y:    the output. Follows `fast` slowly (shift `smoothing`) while they are closer than
          `hysteresis` counts, and jumps to `fast` once they are not (real movement).
    A value is sent when y is `hysteresis` counts from the last sent value, or when it is
    `fine` = max(1, hysteresis // 2) counts away and nothing was sent for SETTLE_TICKS.
    After KEEPALIVE_TICKS without sending, the last sent value is repeated.
    """

    def __init__(self, hysteresis, smoothing, modulus=0):
        assert 1 <= hysteresis <= 64 and 0 <= smoothing <= 6
        self.h, self.s, self.m = hysteresis, smoothing, modulus
        self.primed = False
        self.fast = 0       # Q8
        self.y = 0          # Q8
        self.last_sent = 0  # counts
        self.ticks = 0

    def _wrap(self, d):
        """Shortest signed distance in Q8 for circular sensors."""
        if not self.m:
            return d
        mq = self.m << 8
        d %= mq
        return d - mq if d >= mq // 2 else d

    def _norm(self, v):
        return v % (self.m << 8) if self.m else v

    @staticmethod
    def _shr(d, shift):
        """Shift the magnitude, keep the sign (so +d and -d move the same distance)."""
        return (d >> shift) if d >= 0 else -((-d) >> shift)

    def update(self, x):
        """Feed one tick value (integer counts). Returns the value to send, or None."""
        xq = x << 8
        if not self.primed:
            self.primed, self.fast, self.y, self.last_sent, self.ticks = True, xq, xq, x, 0
            return x
        self.fast = self._norm(self.fast + self._shr(self._wrap(xq - self.fast), min(FAST_SHIFT, self.s)))
        e = self._wrap(self.fast - self.y)
        if abs(e) >= (self.h << 8):
            self.y = self.fast
        else:
            self.y = self._norm(self.y + self._shr(e, self.s))
        self.ticks = min(self.ticks + 1, 65535)
        dq = abs(self._wrap(self.y - (self.last_sent << 8)))
        fine = max(1, self.h // 2)
        if dq >= (self.h << 8) or (dq >= (fine << 8) and self.ticks >= SETTLE_TICKS):
            v = (self.y + 128) >> 8
            if self.m:
                v %= self.m
            self.last_sent, self.ticks = v, 0
            return v
        if self.ticks >= KEEPALIVE_TICKS:
            # The keep-alive repeats the last sent value, so a resting input never changes.
            self.ticks = 0
            return self.last_sent
        return None


def run(h, s, m, xs):
    f = FilterCore(h, s, m)
    out = []
    for i, x in enumerate(xs):
        v = f.update(x)
        if v is not None:
            out.append([i, v])
    return out


def median(xs):
    s = sorted(xs)
    n = len(s)
    return s[n // 2] if n % 2 else (s[n // 2 - 1] + s[n // 2]) // 2


def chatter(h, s, xs):
    """Value changes sent while replaying a still capture.

    The capture is played twice and only the second pass counts, so the filter starts
    settled and the whole capture is judged. A keep-alive that repeats the value is not
    chatter."""
    f = FilterCore(h, s, 0)
    last = None
    n = 0
    for i, x in enumerate(list(xs) + list(xs)):
        v = f.update(x)
        if v is not None:
            if i >= len(xs) and v != last:
                n += 1
            last = v
    return n


def choose_level(xs):
    """App-side selection. xs must be linear (unwrap circular captures first).
    Returns (level, saturated): MARGIN_LEVELS above the lightest level that is silent on
    the capture; saturated when even the heaviest level is not silent."""
    for level, (h, s) in enumerate(LADDER, start=1):
        if chatter(h, s, xs) == 0:
            return min(level + MARGIN_LEVELS, len(LADDER)), False
    return len(LADDER), True


def _cases():
    rnd = random.Random(20261203)
    cases = []

    def add(name, h, s, m, xs):
        cases.append({"name": name, "hysteresis": h, "smoothing": s, "modulus": m,
                      "input": xs, "output": run(h, s, m, xs)})

    add("constant_keepalive", 3, 3, 0, [512] * 1100)
    add("boundary_flip", 2, 1, 0, [511 + (i % 2) for i in range(600)])
    add("boundary_flip_random", 2, 2, 0, [511 + rnd.randint(0, 1) for _ in range(600)])
    for h, s in [(1, 2), (2, 4), (4, 5), (8, 6), (24, 6)]:
        add(f"noise_sigma2_h{h}_s{s}", h, s, 0,
            [max(0, min(1023, round(rnd.gauss(500, 2)))) for _ in range(700)])
    add("step_snap", 4, 3, 0, [100] * 50 + [800] * 100 + [100] * 100)
    add("small_step_settles", 6, 4, 0, [300] * 60 + [304] * 200)
    add("small_step_below_fine", 6, 4, 0, [300] * 60 + [302] * 200)
    add("slow_ramp", 4, 3, 0, [i // 4 for i in range(1200)])
    add("fast_ramp_noisy", 5, 4, 0,
        [max(0, min(1023, round(i * 3 + rnd.gauss(0, 1.5)))) for i in range(340)])
    add("ramp_down_to_zero", 3, 3, 0, [max(0, 400 - i * 2) for i in range(300)] )
    add("spike", 3, 3, 0, [500] * 100 + [560] + [500] * 100)
    add("no_smoothing", 2, 0, 0, [200, 201, 200, 202, 204, 204, 203, 210, 210] * 20)
    add("circular_wrap_up", 3, 3, 16384,
        [(16300 + i * 2) % 16384 for i in range(200)] + [(16300 + 400) % 16384] * 100)
    add("circular_wrap_down", 4, 3, 16384,
        [(60 - i * 3) % 16384 for i in range(150)] + [(60 - 450) % 16384] * 100)
    add("circular_noise_at_zero", 3, 3, 16384,
        [round(rnd.gauss(0, 1.2)) % 16384 for _ in range(700)])
    add("circular_keepalive_at_zero", 2, 2, 16384, [0, 16383] * 300)
    return cases


def _levels():
    rnd = random.Random(7)
    out = []
    for name, sigma in [("clean", 0.0), ("sigma_0_3", 0.3), ("sigma_0_6", 0.6), ("sigma_1", 1.0),
                        ("sigma_2", 2.0), ("sigma_4", 4.0), ("sigma_8", 8.0), ("sigma_40", 40.0)]:
        xs = [max(0, min(1023, round(rnd.gauss(511.5, sigma)))) for _ in range(500)]
        level, saturated = choose_level(xs)
        out.append({"name": name, "input": xs, "level": level, "saturated": saturated})
    return out


if __name__ == "__main__":
    cases, levels = _cases(), _levels()
    doc = {"settle_ticks": SETTLE_TICKS, "keepalive_ticks": KEEPALIVE_TICKS,
           "ladder": LADDER, "default_level": DEFAULT_LEVEL, "fast_shift": FAST_SHIFT, "margin_levels": MARGIN_LEVELS, "cases": cases, "levels": levels}
    with open("filter_vectors.json", "w") as f:
        json.dump(doc, f, separators=(",", ":"))
    with open("filter_vectors.h", "w") as f:
        f.write("// Generated by reference_filter.py. Do not edit.\n#pragma once\n#include <stdint.h>\n\n")
        f.write("struct FilterVectorOut { uint16_t tick; uint16_t value; };\n")
        f.write("struct FilterVector { const char* name; uint8_t hysteresis; uint8_t smoothing; uint16_t modulus;\n"
                "    const uint16_t* input; uint16_t input_len; const FilterVectorOut* output; uint16_t output_len; };\n\n")
        for i, c in enumerate(cases):
            f.write(f"static const uint16_t fv_in_{i}[] = {{{','.join(map(str, c['input']))}}};\n")
            outs = ",".join(f"{{{t},{v}}}" for t, v in c["output"])
            f.write(f"static const FilterVectorOut fv_out_{i}[] = {{{outs}}};\n")
        f.write("\nstatic const FilterVector FILTER_VECTORS[] = {\n")
        for i, c in enumerate(cases):
            f.write(f'    {{"{c["name"]}", {c["hysteresis"]}, {c["smoothing"]}, {c["modulus"]}, '
                    f'fv_in_{i}, {len(c["input"])}, fv_out_{i}, {len(c["output"])}}},\n')
        f.write("};\nstatic const uint16_t FILTER_VECTOR_COUNT = sizeof(FILTER_VECTORS) / sizeof(FILTER_VECTORS[0]);\n")
    for c in cases:
        print(f'{c["name"]:28s} emits={len(c["output"]):4d} first={c["output"][:6]}')
    for l in levels:
        print(l["name"], "level", l["level"], "saturated", l["saturated"])
