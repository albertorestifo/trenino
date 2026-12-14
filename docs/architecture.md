# Architecture Overview

Trenino is built with Elixir and Phoenix LiveView, providing real-time hardware-to-simulator communication with a responsive web interface.

## System Components

```
┌─────────────────────────────────────────────────────────────────────────┐
│                             Trenino                                     │
│                                                                         │
│  ┌──────────────┐    ┌──────────────┐    ┌──────────────────────────┐  │
│  │   Hardware   │    │   Phoenix    │    │     Train Sim World      │  │
│  │   Devices    │◄──►│   LiveView   │◄──►│    External Interface    │  │
│  │  (USB/UART)  │    │     UI       │    │         API              │  │
│  └──────────────┘    └──────────────┘    └──────────────────────────┘  │
│         │                   │                        │                  │
│         ▼                   ▼                        ▼                  │
│  ┌──────────────┐    ┌──────────────┐    ┌──────────────────────────┐  │
│  │    Serial    │    │    Ecto      │    │       Simulator          │  │
│  │  Connection  │    │   SQLite     │    │       Connection         │  │
│  │   GenServer  │    │  Database    │    │        GenServer         │  │
│  └──────────────┘    └──────────────┘    └──────────────────────────┘  │
│                                                                         │
└─────────────────────────────────────────────────────────────────────────┘
```

## Core Domains

### Hardware Domain (`lib/trenino/hardware/`)

Manages physical device connections, input calibration, and I2C peripherals.

- **Device** - Configuration schema with unique `config_id`
- **Input** - Pin definitions (analog/digital) with calibrated filter values
- **AnalogFilter** - Bit-exact copy of the firmware 3.5.0 analog filter; replays a still
  capture to choose the filter level during calibration
- **I2cModule** - Schema for I2C-attached display modules (HT16K33 chip) with polymorphic params
- **HT16K33** - Segment encoder and display driver for HT16K33 LED displays
- **ConfigurationManager** - GenServer broadcasting input value changes
- **InputFaults** - Tracks inputs disabled for the session by a wiring fault (reported by
  firmware 3.6.0, or a calibrated lever stuck past its calibrated range)

### Firmware Domain (`lib/trenino/firmware/`)

Manages firmware releases, device definitions, and firmware uploads.

- **DeviceRegistry** - GenServer maintaining ETS cache of available devices
  - Loads device list from firmware release manifests (release.json)
  - Merges dynamic device data with static hardware configurations
  - Provides fast lookups for device configuration (MCU, programmer, baud rate)
  - Falls back to hardcoded devices if no manifest available
- **FirmwareRelease** - GitHub release metadata with optional manifest
- **FirmwareFile** - Individual firmware binaries per device environment
- **Downloader** - Fetches releases and triggers registry reload
- **Uploader** - Flashes firmware to devices using avrdude, reporting progress parsed by **ProgressParser**
- **UploadManager** - Runs uploads, several at once for boards that can update in parallel
- **BoardDetection** - Works out a connected controller's board from the board id its
  firmware reports (3.6.0) or its USB vendor and product id
- **MasterBuild** - Firmware built from the latest trenino_firmware master, flashed from the
  Firmware page in dev mode only (`Trenino.DevMode`, on when compiled with `MIX_ENV=dev`)
- **DeviceUpdate** - Whether a connected controller is outdated for a release and which
  firmware file fits its board (Your Devices, Update all)

### Train Domain (`lib/trenino/train/`)

Handles train configurations and input-to-lever mappings.

- **Train** - Train configuration with one or more equivalent identifier prefixes
- **TrainIdentifier** - Globally unique prefix owned by exactly one train profile
- **Element** - Cab elements (levers, buttons)
- **LeverConfig** - API endpoints and notch definitions
- **LeverInputBinding** - Maps hardware inputs to levers
- **LeverMapper** - Converts hardware values to simulator values
- **LeverController** - GenServer that sends values to simulator
- **Detection** - GenServer polling simulator for active train with two-layer defense (ObjectClass + ProviderName fallback)
- **Script** - Lua scripts for train automation with configurable triggers
- **ScriptEngine** - Sandboxed Lua execution environment with Trenino API bindings (`api`, `output`, `display`, `schedule`, `state`)
- **ScriptRunner** - GenServer managing script lifecycle and execution
- **DisplayBinding** - Maps a simulator endpoint to an I2C display module with a format string
- **DisplayFormatter** - Evaluates format strings (`{value}`, `{value:.Nf}`) against runtime values
- **DisplayController** - GenServer that polls simulator subscriptions and writes formatted values to I2C displays

### Simulator Domain (`lib/trenino/simulator/`)

Communicates with Train Sim World's External Interface API.

- **Client** - HTTP client for TSW API
- **Connection** - GenServer managing connection health
- **AutoConfig** - Windows auto-detection of API key from `CommAPIKey.txt`

### MCP Domain (`lib/trenino/mcp/`)

Model Context Protocol server for AI-powered configuration.

- **Server** - MCP server implementation with SSE transport at `/mcp/sse`
- **ToolRegistry** - Registry of available MCP tools organized by category
- **Tools** - 43 tools across 11 modules, plus 19 more in 5 modules that are only listed while their beta feature is on (see `Trenino.Beta`):
  - **SimulatorTools** - Browse endpoints, read/write simulator values
  - **TrainTools** - List trains and get configurations
  - **ElementTools** - Manage train buttons, levers and selectors
  - **LeverTools** - List simulator levers, link, calibrate and bind levers, open the Lever Setup Wizard
  - **DeviceTools** - List devices, inputs, outputs, and I2C modules; CRUD for I2C modules
  - **DetectionTools** - Interactive hardware input detection (prompts the user via a UI modal)
  - **OutputBindingTools** - CRUD operations for output bindings
  - **ButtonBindingTools** - CRUD operations for button bindings
  - **SequenceTools** - CRUD operations for command sequences
  - **ScriptTools** - CRUD operations for Lua scripts
  - **DisplayBindingTools** - CRUD operations for display bindings
  - **SelectorTools** (beta: selectors) - Get, configure, split evenly and delete selectors
  - **GaugeTools**, **GaugeBindingTools**, **GaugeRuntimeTools**, **DialCalibrationTools** (beta: gauges) - Hardware gauges, their bindings, runtime state and dial calibration

### Serial Domain (`lib/trenino/serial/`)

Low-level USB/UART communication with hardware devices.

- **Connection** - GenServer managing device connections
- **PortWorker** - One process per port (under `Trenino.Serial.PortSupervisor`) that opens
  it, runs discovery and receives frames, so a slow port does not block the others
- **Discovery** - Auto-discovers connected devices
- **DeviceIdentity** - Tells connected devices apart (device serial, shared configurations)
- **Protocol** - Binary message encoding/decoding

## Data Flow

### Hardware Input to Simulator

```
┌────────────┐     ┌────────────┐     ┌────────────┐     ┌────────────┐
│  Physical  │     │   Serial   │     │   Lever    │     │ Simulator  │
│   Input    │────►│  Protocol  │────►│ Controller │────►│    API     │
│ (0-1023)   │     │ InputValue │     │  Mapping   │     │  (0.0-1.0) │
└────────────┘     └────────────┘     └────────────┘     └────────────┘
                         │                  │
                         ▼                  ▼
                   ┌────────────┐     ┌────────────┐
                   │Calibration │     │   Notch    │
                   │   Data     │     │   Config   │
                   └────────────┘     └────────────┘
```

1. **Raw Input** - Hardware sends 16-bit ADC value (0-1023)
2. **Normalization** - Calibration data converts to 0.0-1.0
3. **Notch Mapping** - LeverMapper finds notch and interpolates
4. **API Call** - LeverController sends the latest value to the simulator


### Train Detection Flow

```
┌────────────┐     ┌────────────┐     ┌────────────┐
│ Simulator  │     │ Detection  │     │   Train    │
│    API     │────►│  GenServer │────►│  Context   │
│ /Formation │     │ (15s poll) │     │  Lookup    │
└────────────┘     └────────────┘     └────────────┘
                         │
                         ▼
                   ┌────────────┐
                   │  PubSub    │
                   │ Broadcast  │
                   └────────────┘
```

## GenServer Supervision Tree

```
Application
├── Trenino.Repo (Ecto)
├── TreninoWeb.Endpoint (Phoenix)
├── Trenino.Firmware.DeviceRegistry (device definitions cache)
├── Trenino.Serial.Connection (device management)
├── Trenino.Simulator.Connection (API health)
├── Trenino.Train.Detection (train polling with two-layer defense)
├── Trenino.Train.LeverController (hardware value → simulator mapping)
├── Trenino.Train.ButtonController (button input to simulator)
├── Trenino.Train.SelectorController (potentiometer positions to actions)
├── Trenino.Train.OutputController (LED/output bindings)
├── Trenino.Train.DisplayController (I2C display bindings, 200ms poll)
├── Trenino.Train.ScriptRunner (Lua script execution)
├── Trenino.Hardware.ConfigurationManager (input broadcasts)
└── Calibration Supervisors
    ├── Trenino.Hardware.Calibration.SessionSupervisor
    └── Trenino.Train.Calibration.SessionSupervisor
```

## Database Schema

```
devices                    trains
├── id                     ├── id
├── config_id (unique)     ├── identifiers[]
├── name                   ├── name
├── inputs[]               ├── elements[]
│   ├── pin                │   ├── name
│   ├── type               │   ├── type
│   ├── filter_hysteresis  │   └── lever_config
│   ├── filter_smoothing   │       │
│   └── calibration        │       ├── endpoints
│       ├── min_value      │       ├── notches[]
│       └── max_value      │       │   ├── value
└── i2c_modules[]          │       │   ├── type
    ├── module_chip        │       │   └── input_min/max
    ├── i2c_address        │       └── input_binding
    ├── name               │           └── input_id
    └── params (JSON)      ├── scripts[]
        ├── brightness     │   ├── name
        ├── num_digits     │   ├── content (Lua code)
        ├── display_type   │   ├── triggers
        ├── has_dot        │   └── enabled
        ├── align_right    └── display_bindings[]
        ├── min_value          ├── i2c_module_id (FK)
        └── orientation
                               ├── endpoint
                               ├── format_string
                               └── enabled

firmware_releases          firmware_files
├── id                     ├── id
├── version                ├── release_id (FK)
├── tag_name (unique)      ├── filename
├── release_url            ├── download_url
├── release_notes          ├── file_size
├── published_at           ├── environment (PlatformIO env)
└── manifest_json          └── downloaded_at
```

Train identifiers are stored in the normalized `train_identifiers` table. Each row
belongs to one train, and a global unique index prevents the same exact prefix from
being assigned to multiple profiles.

## Communication Protocols

### Serial Protocol (Device ↔ Trenino)

Binary protocol with message types:

| Type | Name | Direction | Description |
|------|------|-----------|-------------|
| 0x00 | IdentityRequest | App → Device | Request device info |
| 0x01 | IdentityResponse | Device → App | Device signature |
| 0x02 | Configure | App → Device | Send input config and I2C module definitions |
| 0x03 | ConfigurationStored | Device → App | Config acknowledged |
| 0x04 | ConfigurationError | Device → App | Config rejected |
| 0x05 | InputValue | Device → App | Real-time input data |
| 0x06 | Heartbeat | Both | Keep-alive |
| 0x07 | SetOutput | App → Device | Set digital output pin on/off |
| 0x0D | WriteSegments | App → Device | Write segment bytes to an I2C display |
| 0x0E | SetModuleBrightness | App → Device | Set I2C display brightness (0–15) |
| 0x0F | ModuleError | Device → App | I2C module error report |
| 0x12 | SetGaugePosition | App → Device | Move an X27 gauge (firmware 3.3.0) |
| 0x13 | ZeroGauge | App → Device | Re-zero an X27 gauge (firmware 3.3.0) |
| 0x14 | SetRawStream | App → Device | Turn an analog input's raw sample stream on or off (firmware 3.5.0) |
| 0x15 | RawSample | Device → App | One unfiltered 4 ms tick value while the raw stream is on |
| 0x16 | InputFault | Device → App | An input went faulty or works again (firmware 3.6.0) |

With firmware 3.5.0 the Configure payload of an analog input carries its filter
`hysteresis` and `smoothing`; older firmware gets the legacy payload. The IdentityRequest
can ask the firmware to append its board id to the IdentityResponse (firmware 3.6.0), and
its device serial and every input's current state (firmware 3.7.0).

### Simulator API (Trenino ↔ Train Sim World)

HTTP/JSON REST API on port 31270:

| Method | Endpoint | Description |
|--------|----------|-------------|
| GET | `/get/<path>.<endpoint>` | Read a value |
| PATCH | `/set/<path>.<endpoint>?Value=X` | Write a value |
| GET | `/list/<path>` | List controls under a path |
| POST | `/subscription/<path>?Subscription=ID` | Subscribe to endpoint |
| GET | `/subscription?Subscription=ID` | Read subscription values |

Example paths:
- `/get/CurrentDrivableActor/Throttle(Lever).InputValue`
- `/set/CurrentDrivableActor/Throttle(Lever).InputValue?Value=0.5`

See [TSW API Guide](TSW_API_GUIDE.md) for the full reference.

### MCP Protocol (AI Tools ↔ Trenino)

SSE (Server-Sent Events) transport implementing Model Context Protocol:

| Endpoint | Description |
|----------|-------------|
| `/mcp/sse` | SSE endpoint for MCP server |

Supports 43 tools (62 with the beta features on) for AI-powered train configuration. See [MCP Setup Guide](../docs/mcp-setup.md) for details.

## Event Broadcasting (PubSub)

| Topic | Events | Description |
|-------|--------|-------------|
| `device_updates` | Connection changes | Device plugged/unplugged |
| `train:detection` | Train detected | Active train changed |
| `simulator:connection` | Status changes | API connection health |
| `serial:messages:{port}` | Input values | Per-port message stream |
| `hardware:input_values:{port}` | Input value updates | Per-port hardware input stream (used by InputDetectionSession) |
| `hardware:raw_samples:{port}` | `{:raw_sample, port, pin, value}` | Raw analog ticks (about 250/s per input) for the calibration noise check; never sent as input value updates |
| `mcp:detection` | Detection requests/completions | Coordinates MCP detection tools with the UI modal overlay |
