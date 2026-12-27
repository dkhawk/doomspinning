# Doom / Doom II on Apple Silicon macOS (Woof! 16.0.0)

This project contains a native Apple Silicon (`arm64`) source build of **Woof! 16.0.0**, compiled with SDL3, OpenAL Soft, FluidSynth (with bundled `TimGM6mb.sf2` General MIDI soundfont), libsndfile, and libxmp.

## Directory Layout

- `engine/` — Installed native `arm64` binaries (`engine/bin/woof`, `engine/bin/woof-setup`) and data (`engine/share/woof/woof.pk3`, `soundfonts/TimGM6mb.sf2`).
- `wads/` — Official `DOOM2.WAD`, `DOOM.WAD`, and the 20 official Master Levels PWADs in `wads/masterlevels/`.
- `woof/` — Cloned upstream Woof! 16.0.0 source code and CMake build directory (`woof/build`).
- `play-doom2.sh`, `play-doom.sh`, `play.sh` — Convenience launchers.

## Quick Start

1. Copy your official WAD files into `wads/`:
   ```bash
   cp /path/to/DOOM2.WAD ./wads/
   cp /path/to/DOOM.WAD ./wads/
   ```
   *(Filenames are matched case-insensitively.)*

2. Launch the game:
   ```bash
   ./play-doom2.sh        # Doom II
   ./play-doom.sh         # Doom / Ultimate Doom
   ./play.sh              # Interactive picker (Doom II, Doom, or Woof! Setup)
   ```

   Extra Woof! command-line arguments are passed straight through, for example:
   ```bash
   ./play-doom2.sh -file wads/masterlevels/ATTACK.WAD
   ./play-doom2.sh -warp 01 -skill 4
   ```

## Bluetooth Game Controller Setup (macOS)

Woof! 16.0.0 uses **SDL3** with native modern gamepad support enabled out of the box (`joy_enable = true`):

1. **Pair your controller** in macOS **System Settings → Bluetooth** (Xbox Wireless, PlayStation DualSense / DualShock 4, Nintendo Switch Pro, 8BitDo in XInput/Switch/PS mode, etc.).
2. **Turn the controller on before launching**, or connect it while in-game—SDL3 supports hot-plugging and automatically detects controller type for on-screen button prompts.
3. **Default twin-stick controls**:
   - **Left Stick**: Move forward/back & strafe
   - **Right Stick**: Turn left/right (and look up/down if vertical aiming is enabled)
   - **Confirm / Cancel**: Auto-matched to your controller platform (A/B on Xbox, Cross/Circle on PlayStation, etc.)
4. **Customize in-game**:
   - Open **Options → Setup → Gamepad** to live-tune stick layout (`Default`, `Southpaw`, `Legacy`, `Flick Stick`), inner/outer deadzones, turn speed, response curves, trigger deadzone, rumble, and gyro aiming (supported on DualSense/DualShock 4/Switch Pro).
   - Open **Options → Setup → Key Bindings** to remap any button (fire, use/open doors, weapon wheel/switching, automap, quicksave, etc.).

Config files and savegames are stored automatically in macOS's standard Woof! preferences directory (`~/Library/Application Support/Woof`).

### ASUS Gamepad (Nexus Player / TV500BG) Note

On macOS, Apple's GameController (MFi) framework exposes the ASUS Gamepad's analog triggers as digital 0%/100% buttons, which bypasses Woof!'s trigger deadzone and causes hair-trigger misfires. The launcher scripts (`play-doom2.sh` and `play-doom.sh`) automatically set:
- `SDL_JOYSTICK_MFI=0` so SDL3 reads true analog triggers via macOS IOKit HID.
- `SDL_GAMECONTROLLERCONFIG` with the ASUS Gamepad (`0x0B05:0x4500`) mapping.

To tune how far you must pull the trigger to fire, adjust these patched settings in `~/Library/Application Support/woof/woof.cfg` (or via `./calibrate.sh`):
- `joy_trigger_light_deadzone` (range `0`–`90`, currently **`40`**): **Light squeeze** stage (`0` = off). Fires a **single shot** on chaingun & plasma rifle (instead of full auto), or **1 barrel** on the super shotgun (saving the 2nd barrel for the next squeeze, skipping reload until both barrels are fired).
- `joy_trigger_deadzone` (range `0`–`95`, currently **`75`**): **Full squeeze** stage. Fires **full auto** on chaingun & plasma rifle, or **both barrels** on the super shotgun.
- `joy_trigger_hysteresis` (range `0`–`25`, currently **`5`**): Release band below each threshold to prevent flutter/double-firing.

Launch the visual calibrator with:
```bash
./calibrate.sh
```
The calibrator displays live sticks (inner/outer deadzones & drift), triggers (press/release hysteresis & fire counts), mapped buttons, and raw HID activity. Press `M` to run the guided mapping wizard, `S` to save `controller-calibration.cfg` (automatically loaded by `play-doom2.sh` and `play-doom.sh`), or `W` to also sync compatible deadzones into `woof.cfg`.

## Rebuilding From Source

If you want to rebuild Woof! later:

```bash
cmake -S woof -B woof/build \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_PREFIX_PATH="/opt/homebrew/opt/openal-soft;/opt/homebrew" \
  -DCMAKE_INSTALL_PREFIX="$PWD/engine"
cmake --build woof/build --parallel
cmake --install woof/build
```

## Bike Mode (Garmin Speed Sensor 2)

Native macOS CoreBluetooth integration lets a **Garmin Speed Sensor 2** (BLE CSC `0x1816` / `0x2A5B`) drive gameplay in Woof! via local UDP (`127.0.0.1:47291`):

- `./bike-calibrate.sh` — Native AppKit UI to calibrate **Easy / Faster / Aggressive / Sprint** RPM levels (saves `bike-calibration.cfg` and syncs `bike_rpm_tier1..4` to `woof.cfg`).
- `./bike-sensor.sh` — Headless CoreBluetooth → UDP RPM bridge (auto-started and cleaned up by `./play-doom2.sh` and `./play-doom.sh`).
- In-game **Play Mode** picker lets you choose **Regular Doom**, **Bike Mode**, or **Bike Settings**. Press **`X`** (gamepad) or **`B`** (keyboard) to cycle pedaling modes (`MOVE` → `HEAL` → `ARMOR` → `AMMO`).

## Reproducing Custom Woof! Patches

Our custom commits against `woof_16.0.0` are exported in `patches/`:

```bash
git clone --branch woof_16.0.0 https://github.com/fabiangreffrath/woof.git woof
git -C woof checkout -b local/woof-16.0.0
git -C woof am ../patches/*.patch
```

Then build and install using the CMake commands above.

