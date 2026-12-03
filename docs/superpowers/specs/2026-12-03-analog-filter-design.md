# Auto-calibrated analog filtering (replaces "sensitivity")

Date: 2026-12-03. Firmware 3.5.0, app next release.

## Why

The `sensitivity` setting (1-10) does not do what its name says:

- The firmware sends the latest single raw ADC sample when it differs from the last sent
  value by more than a fixed 2 counts. There is no smoothing (the "EMA" comment is stale).
- Sensitivity only sets a minimum gap of 1-11 main-loop passes between sends. The loop is
  not paced, so that is roughly 0.2-2 ms: no practical effect.
- The forced resend every 200 passes sends a raw noisy sample every few tens of ms, so
  jitter passes the dead zone anyway.

A user cannot pick a good value, and no value is good. The noise of an input is
measurable, so the app measures it during calibration and chooses the filter.

## Overview

1. **Firmware**: a real filter per analog input (ADC pot and MT6701), with two parameters,
   `hysteresis` and `smoothing`. A side channel streams unfiltered samples on request.
2. **App**: calibration gains a hands-off "noise check" step. The app replays the captured
   samples through a bit-exact copy of the firmware filter at ten strength levels and keeps
   the lightest level that stays silent, plus a margin. The result is stored on the input
   and sent with the configuration.
3. `sensitivity` is removed from UI, database, MCP surface and wire format.

Shared contract: `reference_filter.py` is the reference implementation of the filter core
and of the level selection. `filter_vectors.json` (app) and `filter_vectors.h` (firmware)
are generated from it. Both implementations must reproduce every vector exactly.

## Firmware filter

Per analog input, three stages.

### 1. Sampler (time based)

- Each `scan()` reads one raw sample.
- ADC inputs only: median of the last 3 raw samples (removes single-sample wiper spikes).
  MT6701 has no median (digital sensor; failed reads are already handled).
- Samples are averaged into blocks of `TICK_MS = 4` ms (by `millis()`): when at least 4 ms
  passed since the block started and it holds at least one sample, the block closes and
  produces one **tick value**: the rounded integer average, in native counts (0-1023 ADC,
  0-16383 MT6701). For the MT6701 the average is circular: sum the shortest signed
  distances to the block's first sample, then add the rounded mean back modulo 16384.
- Do not assume 1023 as the ADC maximum anywhere in the filter (use the value range of
  `uint16_t`).

### 2. Filter core (tick based, deterministic)

Exactly `FilterCore` in `reference_filter.py`. Integer maths, Q8 state (`int32_t`).

```
params: H = hysteresis (1..64 counts), S = smoothing (0..6), M = modulus (0 linear, 16384 MT6701)
consts: FAST_SHIFT = 2, SETTLE_TICKS = 38, KEEPALIVE_TICKS = 500
state:  fast, y (Q8), last_sent (counts), ticks, primed

update(x):                       # x = tick value
  xq = x << 8
  first call: fast = y = xq; last_sent = x; ticks = 0; send x
  fast += shr(wrap(xq - fast), min(FAST_SHIFT, S))
  e = wrap(fast - y)
  if |e| >= H << 8:  y = fast            # real movement: follow at once
  else:              y += shr(e, S)      # at rest: smooth heavily
  ticks = min(ticks + 1, 65535)
  dq = |wrap(y - (last_sent << 8))|
  fine = max(1, H / 2)
  if dq >= H << 8  or  (dq >= fine << 8 and ticks >= SETTLE_TICKS):
      last_sent = (y + 128) >> 8 (mod M); ticks = 0; send last_sent
  else if ticks >= KEEPALIVE_TICKS:
      ticks = 0; send last_sent          # repeats the value, never a new one
```

`shr(d, n)` shifts the magnitude and keeps the sign. `wrap` is the shortest signed distance
modulo `M << 8` for circular sensors and the identity otherwise; `fast` and `y` are kept in
`[0, M << 8)` for circular sensors.

Behaviour: movement is followed with about 16 ms of lag; at rest the output is frozen until
the smoothed value has really moved; a small adjustment inside the hysteresis band lands
after about 150 ms; resolution at rest is `fine` counts.

### 3. Raw stream

While the raw stream of an input is on, every tick value is also sent as `RawSample`. The
normal filtered `InputValue` reporting is unchanged and continues in parallel. The stream
turns itself off 5 s after the last `SetRawStream` enable, so a crashed host cannot leave
it on.

## Protocol changes (firmware 3.5.0)

| Type | ID | Direction | Layout |
|------|----|-----------|--------|
| SetRawStream | 20 | Host to device | `[type=20][pin:u8][enable:u8]`, exactly 3 bytes. `enable` 1 turns the stream on or renews it, 0 turns it off. Ignored when `pin` is not an analog or MT6701 input. |
| RawSample | 21 | Device to host | `[type=21][pin:u8][value:i16 LE]`, one per tick (about 250/s) while the stream is on. |

Configure payloads:

- Analog (type 0): `[pin][hysteresis][smoothing]`, 3 bytes. The legacy 2-byte payload
  `[pin][sensitivity]` is still accepted: the byte is ignored and the defaults apply.
- MT6701 (type 8): `[i2c_address][pin][hysteresis][smoothing]`, 4 bytes. The legacy 3-byte
  payload is still accepted the same way.
- `hysteresis` must be 1..64 and `smoothing` 0..6, else `ConfigurationError`.
- Defaults (legacy payloads, converted EEPROM): hysteresis 3, smoothing 5.

EEPROM format 6: analog record `[pin][hysteresis][smoothing]`, MT6701 record
`[i2c_address][pin][hysteresis][smoothing]`. A format 5 image is **converted in place** on
boot (sensitivity bytes dropped, defaults used, config_id kept) and rewritten as format 6,
so a controller keeps working after the firmware update without re-applying. Older formats
are invalidated as today.

`InputValue` for analog inputs keeps its layout. The keep-alive is now 2 s by tick count
and repeats the last sent value. Ticks stretch when the main loop is slower than 4 ms, so
the keep-alive is also bounded at 2.5 s of wall-clock time. The EEPROM magic is written
last, so an interrupted store reads as no configuration.

## App

### Data model

- `device_inputs`: drop `sensitivity`. Add `filter_hysteresis :integer` and
  `filter_smoothing :integer`, both nullable. `nil` means "not measured": the defaults
  (level 4: hysteresis 3, smoothing 5) are used.
- `device_input_calibrations`: add `noise_sigma :float` (robust sigma of the still capture
  in counts, 2 places), `noise_peak_to_peak :integer`, `filter_level :integer` (1..10) and
  `filter_saturated :boolean` (even level 10 was not silent). All nullable / false.
- Existing inputs migrate to `nil` filter values. Existing calibrations stay valid.
- `Hardware.config_fingerprint/4` uses the effective hysteresis and smoothing instead of
  sensitivity. Every existing device shows "apply needed" once after the update; accepted.

### Filter module

`Trenino.Hardware.AnalogFilter` (pure functions):

- `ladder/0`, `default/0`, `params_for_level/1`, `level_for/2`.
- `run/3`: the filter core, bit-exact with `reference_filter.py` (`filter_vectors.json`
  `cases`).
- `chatter/3` and `choose_level/1`: exactly as in the reference (`levels` in the vectors).
  The capture is replayed twice and only value changes in the second pass count; the
  result is `MARGIN_LEVELS = 2` above the lightest silent level, capped at 10.

Ladder `(hysteresis, smoothing)` for levels 1..10:
`(1,2) (2,3) (2,4) (3,5) (4,5) (6,5) (8,6) (12,6) (16,6) (24,6)`.
Labels: 1-4 "Light", 5-7 "Medium", 8-10 "Heavy".

Measured against synthetic Gaussian noise with a 2 s capture, the chosen level gives about
zero value changes per minute at rest for sigma up to 12 counts. A clean pot (flicker
between two codes) lands on level 3: 1 count resolution at rest.

### Serial

- New messages `SetRawStream` (20) and `RawSample` (21). Raw samples are broadcast on their
  own PubSub topic per port (`{:raw_sample, port, pin, value}`), never as
  `:input_value_updated`, so lever controllers and LiveViews do not see 250 messages/s.
- `Configure` encodes hysteresis and smoothing. For firmware older than 3.5.0 the
  configuration manager sends the legacy payloads with sensitivity 5.
- `Hardware.analog_filter_firmware_version/0` returns `"3.5.0"`.

### Calibration session

With firmware 3.5.0 or newer the session turns the raw stream on (renewed every 2 s, turned
off in `terminate`) and takes **all** its samples from `RawSample`:

1. `:ready`
2. `:measuring_noise` (new). Collect 500 ticks (2 s). Unwrap circular captures first.
   - Moved? The step sigma is `1.4826 * median(|x[i+1] - x[i]|) / sqrt(2)` (a move in
     the middle of the capture barely changes it); if the medians of the first and last
     100 ticks differ by more than `max(3, 3 * step sigma)` counts, the lever moved.
   - Disturbed? With `sigma = max(1.4826 * MAD of the capture, step sigma)`, the capture
     is disturbed when its peak-to-peak spread exceeds `max(6, 8 * sigma)` counts: a bump
     that returned, or a single spike. Gaussian noise spans about 6 sigma in 500 ticks.
   - A moved or disturbed capture is discarded and captured again (`noise_attempt`
     counter in the public state; the UI says "The lever moved or was touched, measuring
     again"). After 3 rejected captures the next one is accepted as it is, so a truly
     spiky input ends up heavily filtered with the wiring warning instead of looping.
   - Else `choose_level/1`, keep sigma, peak-to-peak, level, saturated, and advance by
     itself to `:collecting_min`.
3. `:collecting_min`, `:sweeping`, `:collecting_max` as today, but a hold is valid with
   125 raw samples (the whole 500 ms median window; no "3 distinct values" rule), and
   each end is the median of the last 125 samples before Next. An ADC hold whose spread
   exceeds half the range sits on the 1023/0 wrap: its median is taken on values
   unwrapped around its first sample, and the travel then does not cross the wrap (that
   end becomes 0 or 1023, on the side of the other end). Otherwise rollover comes from
   the sweep as today; without rollover the direction comes from the two ends
   (`max end < min end` is inverted), not from the sweep. Circular inputs and older
   firmware keep their direction logic.
4. On save: calibration fields as today plus the noise fields; the ends are pulled inward
   by `fine = max(1, hysteresis / 2)` counts so both ends stay reachable through the
   filter; the input's `filter_hysteresis` / `filter_smoothing` are updated in the same
   transaction.

Session broadcasts are throttled to one per 50 ms while raw samples arrive; in `:ready`
only a reading that changed by more than 2 counts is broadcast. With no raw sample for
3 s in `:ready`, `:measuring_noise` or a hold step the public state says `stalled` (cleared
when samples resume) and the wizard says "No data from the controller. Apply the
configuration to the controller and check its cable."

The session belongs to the LiveView that started it (`owner`): it stops when that process
exits. One session runs per input; starting another stops the old one first and waits for
it to end, so its "stream off" cannot follow the new "stream on" (the new session also
renews the stream 250 ms after starting). Public states carry `session: pid` and results
are `{:calibration_result, session_pid, result}`, so a page ignores events of a session it
did not start. A session replaced this way reports `{:error, :superseded}`.

With older firmware the session behaves exactly as today (no noise step, samples from
`InputValue`, no filter values saved) and the wizard says that updating the controller
firmware enables automatic filtering.

### UI

- Remove the Sensitivity field from the add-input modal and the Sensitivity column and its
  inline editor from the inputs table.
- New read-only "Filtering" column: "Light", "Medium" or "Heavy" with the measured noise
  (for example "Light · noise ±1"), or "Default" with a hint to calibrate when not measured.
- Wizard step "Noise check": "Take your hand off the lever. If it stays where you leave it,
  leave it near the middle." Progress for the 2 s capture; "The lever moved or was
  touched, measuring again" on a retry. The result step shows the chosen filtering. Level 8 or higher adds
  "This input is noisy. Check its wiring: a loose ground, a long unshielded cable or a
  potentiometer above 10 kΩ."; saturated adds that the noise cannot be filtered out fully.
- After a successful calibration whose filter values changed, the configuration is applied
  to the controller automatically (existing apply path), when the controller is connected
  and runs firmware 3.5.0 or newer. If that fails, the normal "apply needed" state shows.

### Docs

`docs/hardware-setup.md`, `docs/architecture.md` and `CHANGELOG.md` in the app;
`docs/PROTOCOL.md`, `docs/ARCHITECTURE.md` and `CLAUDE.md` in the firmware.

## Not in scope

- Detecting dead spots or dropouts from the sweep (possible later with the raw stream).
- Updating filter values on a running controller without a full apply (would avoid the
  gauge re-zero after calibration).
