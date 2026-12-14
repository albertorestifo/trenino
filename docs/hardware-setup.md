# Hardware Setup Guide

This guide covers connecting and configuring physical hardware devices with trenino.

## Firmware

The easiest way to install firmware is directly from the Trenino app — no separate tools needed:

1. Plug in your Arduino via USB
2. In Trenino, open **Install firmware** from the devices menu in the header, or from
   **Settings** → **Controller Firmware**
3. Click **Upload to Device** on a release, pick the serial port and click **Start Upload**

The app downloads the firmware release and flashes it in one step. Trenino fills in the
board when it can tell it: controllers with firmware 3.6.0 report their board, and the USB
id tells a Leonardo, Micro, SparkFun Pro Micro, Uno or Mega apart. Otherwise it asks for
the device type.

To update controllers that already run Trenino firmware, use **Your Devices** on the
firmware page: each connected controller is listed with its board and version and updates
in one click, and **Update all** updates every outdated controller whose board is known.

If you prefer to flash manually, see the [trenino_firmware repository](https://github.com/albertorestifo/trenino_firmware).

## Supported Hardware

trenino communicates with microcontroller-based devices via USB serial running the trenino_firmware firmware.

### Compatible Microcontrollers

The following Arduino boards are tested and supported with one-click firmware flashing from the app:

| Board | MCU | Analog Inputs | Digital I/O |
|---|---|---|---|
| Arduino Nano | ATmega328P | 8 | 14 |
| Arduino Nano (New Bootloader) | ATmega328P | 8 | 14 |
| SparkFun Pro Micro | ATmega32U4 | 12 | 18 |
| Arduino Uno | ATmega328P | 6 | 14 |
| Arduino Leonardo | ATmega32U4 | 12 | 20 |
| Arduino Micro | ATmega32U4 | 12 | 20 |
| Arduino Mega 2560 | ATmega2560 | 16 | 54 |

Other microcontrollers with USB serial and ADC inputs may work if you flash the firmware manually, but are not officially supported.

### Input Types

| Type | Description | Use Case |
|------|-------------|----------|
| Analog | 10-bit ADC (0-1023) | Potentiometers, throttle levers |
| Analog, MT6701 sensor | 14-bit magnetic angle over I2C (0-16383 per turn), firmware 3.4.0 | Levers with a magnet on the shaft |
| Digital | On/Off state | Buttons, momentary switches, toggle switches |
| Matrix | Grid of digital inputs via row/column GPIO pins | Button matrices, arcade panels |

## Creating a Device Configuration

1. Navigate to **Configurations** in the sidebar
2. Click **New Configuration**
3. Enter a descriptive name (e.g., "Throttle Panel", "Reverser Controller")
4. Save the configuration

Each configuration receives a unique `config_id` that links it to physical hardware.

## Adding Input Pins

For each physical input on your device:

1. Open your configuration
2. Click **Add Input**
3. Configure:
   - **Name** - A friendly label shown in train configuration selectors (e.g., "Throttle Lever", "Horn Button")
   - **Pin Number** - The ADC pin on your microcontroller
   - **Input Type** - Analog or Digital
4. Save the input

### Filtering

With controller firmware **3.5.0** or newer, the controller filters every analog input:
movement is followed at once, and at rest the value stays still instead of flickering
between neighbouring readings. How strongly it filters is not a setting: calibration
measures the input's noise and chooses the lightest filtering that keeps it still (see
[Noise check](#noise-check)).

The **Filtering** column of the inputs table shows the result: **Light**, **Medium** or
**Heavy** with the measured noise (for example "Light · noise ±1"). **Default** means the
input was not calibrated with firmware 3.5.0 yet; it uses a light default filter until
then. Older firmware does not filter.

## Connecting Your Device

### Automatic Discovery

trenino checks for new devices every 2 seconds, so a board connects a few seconds after it is plugged in. Connected devices appear in the devices menu in the header.

If a port fails to connect, how soon trenino tries it again depends on why it failed:

- The port could not be opened (unplugged or still settling) or a connected board was
  lost: after 1, 2, 5 and 10 seconds, then every 30 seconds.
- The port opened but the board did not answer the handshake: after 5 seconds, then
  waiting longer after each further failure, up to once a minute. Opening a port resets
  most Arduino boards, so this keeps trenino from repeatedly resetting a board that does
  not run Trenino firmware.

A port that opens but fails the handshake three times in a row is no longer retried and
shows as "Not a Trenino device" in the devices menu, so a device such as a 3D printer is
not reset again and again. Click **Connect** next to it to try again.

A failed port that is unplugged is forgotten, so plugging it in again starts fresh.

Each port connects on its own, so a slow or unresponsive port does not hold up the others.
Pro Micro, Leonardo and Micro boards connect in about a quarter of a second, an Uno after
1.5 seconds, and other boards after 3 seconds while they restart. A connected
controller that stops sending anything (firmware sends a heartbeat after 2 quiet seconds) is
treated as lost after about 6 seconds and reconnected.

With firmware 3.7.0 or later, a controller reports the state of its switches and levers
when it connects, so a switch that was already on is known before you move it. It also
reports a serial number, shown after its firmware version in the devices menu. The menu
warns when two connected controllers run the same configuration.

### Disconnecting

Click **Disconnect** in the devices menu to release a controller. It stays disconnected
until you click **Connect**.

### Manual Scan

Click **Scan** in the devices menu to immediately discover connected devices.

### Device Status

| Status | Meaning |
|--------|---------|
| Connected | Device online and communicating |
| Disconnected | You disconnected it; click **Connect** to reconnect |
| Not a Trenino device | The port never answered the handshake and is no longer retried |
| Unconfigured | No configuration applied |

## Applying Configuration to Device

Once your device is connected and configuration is ready:

1. Open the configuration
2. Click **Apply to Device**
3. Select the target device from the dropdown
4. The configuration is sent to the device

The device stores the `config_id` and begins streaming input values.

## Magnetic Angle Sensors (MT6701)

An analog input can be read by an MT6701 magnetic angle sensor over I2C instead of an
analog pin. It reports the magnet's angle at 14 bits (about 0.02° per count), and needs
controller firmware **3.4.0** or newer. The SimRail gate-lever sensor board in the
`train-lever` repository is built around it.

### Wiring and addresses

- Connect the sensor board's I2C connector to the controller's 5V, GND, SDA and SCL.
- Every MT6701 answers at **0x06** from the factory.
- Two sensors can share one cable. Before plugging the second board into the chain,
  set it to **0x46** with the MT6701 setup sketch (`addr46`, then `burn`). The sketch is in
  the train-lever repository, at
  [`docs/electronics/simrail-gate-lever-sensor/firmware/mt6701_setup`](https://github.com/albertorestifo/train-lever/tree/main/docs/electronics/simrail-gate-lever-sensor/firmware/mt6701_setup).
  The chip has no address pin, so this is the only way to tell two of them apart.
- I2C displays (HT16K33, 0x70-0x77) can share the same bus.

### Adding the input

1. Click **Add input** and keep **Analog** as the type.
2. Pick **MT6701 magnetic sensor (I2C)** as the sensor.
3. Pick the address. The form picks the first one this configuration doesn't use yet.
   If the connected controller's firmware is too old, the form says so.
4. Apply the configuration.

The inputs list shows the sensor as `I2C 0x06` and its live angle. With two sensors,
move one lever and watch which angle changes.

If a sensor doesn't answer, its row shows **Not responding**: right after Apply when the
controller reports it missing, or when no reading has arrived for 5 seconds. The
controller keeps retrying, so the badge clears by itself once the cable or address is
fixed.

### Calibrating

Calibration works as for other levers, with two differences:

- The first step shows the live angle. Move the lever end to end before pressing Start:
  the angle should change smoothly. If it stays still or jumps, check the magnet and the
  gap.
- With firmware 3.4.x, holding a position needs one fresh reading, not a run of samples:
  a magnetic sensor at rest only sends every 2 seconds. With firmware 3.5.0 the noise
  check and the holds work as for other inputs.

The sensor's 0°/360° point can be anywhere in the lever's travel: Trenino follows the
lever round the circle, so there is no need to align the magnet. A calibration fails if
the lever turned the magnet less than 5° (the magnet slips on the shaft) or more than
330° (the two ends can't be told apart). Changing an input's sensor or address clears
its calibration.

## I2C Display Modules

I2C display modules let you show live simulator data — speed, brake pressure, gear position — on physical LED displays attached to your Arduino. Trenino supports **HT16K33**-based displays, which are common on 7-segment and 14-segment Adafruit backpacks.

### Wiring

Connect the display to your Arduino via I2C:

| Display Pin | Arduino Nano/Uno | Arduino Mega |
|-------------|-----------------|--------------|
| SDA | A4 | 20 (SDA) |
| SCL | A5 | 21 (SCL) |
| VCC | 5V | 5V |
| GND | GND | GND |

Most HT16K33 boards have solder jumpers to set the I2C address (default `0x70`; jumpers change the lower bits to give addresses `0x70`–`0x77`).

### Adding an I2C Module to a Configuration

1. Open your device configuration (**Configurations** → select your config)
2. Open the **Displays** section and click **Add display**
3. Configure:
   - **Name** — optional friendly label (e.g., "Speed Display")
   - **I2C Address** — enter as decimal (`112`) or hex (`0x70`)
   - **Display Type** — `14-segment` (alphanumeric, default) or `7-segment` (numeric only)
   - **Advanced display settings: Brightness** — 0–100% slider (maps to hardware levels 0–15)
   - **Digits** — number of digits on the display: `4` or `8`
   - **Orientation** — re-orients the output for physically rotated or mirrored mounts: `Normal`, `Rotated 180°`, `Flipped horizontal`, or `Flipped vertical`. Applied in software, so it works with every binding and Lua `display.set`
   - **Minimum value** — clamp values below this number to the chosen minimum before display (default `0`). Leave it blank to allow negative values without a lower limit. Useful when the simulator endpoint can return negative values — for example, a reverser reads -1.0 to 1.0, so setting minimum value to `0` prevents negative numbers appearing on the display
   - **Right-align** — align text to the right of the display (useful for numbers; enabled by default)
   - **Decimal point** — enable if your display has a dot segment between digits
4. Click **Add display** (or **Save** when editing)

Each device can have multiple I2C modules as long as each uses a distinct address.
A configuration can contain only displays; adding a dummy input is unnecessary.

### Testing a Display

After saving, click **Test** next to the module in the I2C Modules table. This runs a brief display test sequence to confirm the wiring is correct.

### Binding Simulator Data to a Display

Once a module is configured, set up a **display binding** in your train configuration to show live values. See [Train Configuration — Display Bindings](train-configuration.md#display-bindings) for details.

## Calibrating Inputs

Calibration maps raw values to the normalized 0.0-1.0 range. For magnetic angle sensors,
see [Calibrating](#calibrating) under Magnetic Angle Sensors.

### Starting Calibration

1. Find the input in your configuration
2. Click **Calibrate**
3. The calibration wizard opens

### Calibration Steps

**Noise check** (firmware 3.5.0 or newer)<a id="noise-check"></a>
- Take your hand off the lever. If it stays where you leave it, leave it near the middle
- The controller streams unfiltered readings for 2 seconds and Trenino measures the noise
- If the lever moved or was touched during the check, it is measured again (up to three
  times; then the check accepts what it measured)
- If no data arrives, the wizard says so: apply the configuration to the controller and
  check its cable
- The wizard moves on to the next step by itself

With older firmware there is no noise check, and the wizard says that updating the
firmware enables automatic filtering.

**Step 1: Minimum Position**
- Move your input to its minimum position (e.g., throttle fully closed)
- Hold steady while samples are collected
- Click **Next** when complete

**Step 2: Full Sweep**
- Slowly move input through its entire range
- Move from minimum to maximum and back
- The system detects the full travel range
- Click **Next** when complete

**Step 3: Maximum Position**
- Move your input to its maximum position (e.g., throttle fully open)
- Hold steady while samples are collected
- Click **Finish** to save calibration

With firmware 3.5.0 each end is where the lever rested during the last half second
before you pressed Next, moved inward by the filter's resolution at rest so the
filtered value can still reach 0% and 100%.

### Calibration Results

After a calibration with the noise check, the wizard shows the chosen filtering, for
example "Light · noise ±1". Heavy filtering adds a hint to check the wiring: a loose
ground, a long unshielded cable or a potentiometer above 10 kΩ. If even the heaviest
filtering cannot keep the input still, the wizard says so.

When the filtering changed and the controller is connected, Trenino applies the
configuration right away so the controller uses it. If that can't happen, the page asks
you to apply the configuration as usual.

## Troubleshooting

### Device Not Appearing

1. Check USB cable connection
2. Verify device has correct firmware
3. Check device is not claimed by another application
4. Try a different USB port

### Input Disabled: Wiring Fault

Trenino disables an input for the session when its wiring looks faulty, so a loose wire
does not drive a lever on its own. A banner on every page names the input and its
controller and links to it.

- A calibrated lever whose GND or 5V wire comes off reads past the end of its calibrated
  range. Trenino holds those values back, and if they stay there it disables the input and
  puts the lever back where it was. This works with every firmware, for levers whose
  calibration stops short of the ends of the range.
- With controller firmware 3.6.0, the controller also reports an analog input whose signal
  wire is off, and an angle sensor that stops answering.

On the configuration page the input says what is wrong and what to check (signal, GND or
5V wire, or the angle sensor's cable). For a disconnected signal wire or sensor, click
**Re-enable** once the signal looks right again.

### Erratic Input Values

1. Update the controller firmware to 3.5.0 or newer and re-run calibration: the noise
   check chooses the filtering
2. If the Filtering column says **Heavy**, check for loose connections, a loose ground or
   a long unshielded cable
3. Add hardware filtering (a capacitor) if needed

### Configuration Won't Apply

1. Ensure device is connected
2. Check device isn't locked by another configuration
3. Verify firmware supports the protocol version (3.3.0 for gauges, 3.4.0 for magnetic
   sensors)

### Magnetic Sensor Not Responding

1. Check the 4-wire cable (5V, GND, SDA, SCL) and that SDA and SCL aren't swapped
2. With two sensors, check that the second board was set to 0x46 with the setup sketch,
   and that the input uses that address
3. Run the setup sketch's live readout to check the sensor on its own

## Hardware Protocol Reference

For firmware developers implementing the trenino protocol:

### Message Format

Messages are framed using COBS encoding over UART. A partial frame longer than 256 bytes
is dropped.

### Message Types

| Type | Name | Direction | Description |
|------|------|-----------|-------------|
| 0x00 | IdentityRequest | App → Device | Request device identity |
| 0x01 | IdentityResponse | Device → App | Device signature (config_id) |
| 0x02 | Configure | App → Device | Send input config and I2C module definitions |
| 0x03 | ConfigurationStored | Device → App | Configuration acknowledged |
| 0x04 | ConfigurationError | Device → App | Configuration rejected |
| 0x05 | InputValue | Device → App | Real-time input reading |
| 0x06 | Heartbeat | Both | Keep-alive ping/pong |
| 0x07 | SetOutput | App → Device | Set a digital output pin on/off |
| 0x0D | WriteSegments | App → Device | Write segment bytes to an I2C display |
| 0x0E | SetModuleBrightness | App → Device | Set I2C display brightness (0–15) |
| 0x0F | ModuleError | Device → App | I2C module error report |
| 0x12 | SetGaugePosition | App → Device | Move an X27 gauge (firmware 3.3.0) |
| 0x13 | ZeroGauge | App → Device | Re-zero an X27 gauge (firmware 3.3.0) |
| 0x14 | SetRawStream | App → Device | Turn an analog input's raw sample stream on or off (firmware 3.5.0) |
| 0x15 | RawSample | Device → App | One unfiltered 4 ms tick value while the raw stream is on |
| 0x16 | InputFault | Device → App | An input went faulty or works again (firmware 3.6.0) |

### Identity (0x00 / 0x01)

The request is `[0x00][request_id u32]`, optionally followed by a flags byte; firmware
ignores flag bits it does not know:

- Bit 0: append the board id to the response (firmware 3.6.0).
- Bit 1: send every input's current state after the response (firmware 3.7.0).
- Bit 2: append the board id and the device serial (firmware 3.7.0).

The response is 12 bytes, 13 when the board is reported, or 17 when the serial is
reported:

```
Byte 0: Message type (0x01)
Bytes 1-4: request_id (uint32, little-endian)
Bytes 5-7: Firmware version (major, minor, patch)
Bytes 8-11: config_id (uint32, little-endian)
Byte 12: Board id (optional; 0 = unknown)
Bytes 13-16: Device serial (optional; uint32, little-endian, made once per board)
```

### Input Fault Message (0x16)

```
Byte 0: Message type (0x16)
Byte 1: Pin number (as reported in InputValue)
Byte 2: Code (0 = works again, 1 = open signal wire, 2 = I2C sensor not responding)
```

While an input is faulty the device sends no InputValue or RawSample for it. It sends an
InputFault when the state changes, and again for every faulty input after each
IdentityRequest.

### Input Value Message (0x05)

```
Byte 0: Message type (0x05)
Bytes 1-4: config_id (int32, little-endian)
Byte 5: Pin number
Bytes 6-7: Value (int16, little-endian, 0-1023 for analog)
```
