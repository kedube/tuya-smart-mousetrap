# Neo Coolcam mouse trap (NAS-MA02W6-V1) → OpenBeken → Home Assistant

<p align="center">
  <img src="Images/smart-mousetrap.png" width="400" alt="The Neo Coolcam electric mouse trap: a dark grey plastic box with a carry handle on top and an entrance tunnel at the front">
</p>

Replace the Tuya cloud firmware on the trap's BK7231N Wi-Fi chip with
[OpenBeken](https://github.com/openshwprojects/OpenBK7231T_App), and report whether the trap is
**armed**, when it **kills**, and its **battery level** to Home Assistant over MQTT, with no cloud.

This guide was written on board **NAS-MA02W6-V1**. The older **NAS-MA01W6-V3** also works, but you
have to [remove a resistor while flashing](#older-board-nas-ma01w6-v3-remove-a-resistor-first).
The version is printed along the top edge of the board.

```sh
git clone https://github.com/kedube/tuya-smart-mousetrap.git
cd tuya-smart-mousetrap
```

| File | What it's for |
| --- | --- |
| `openbeken/early.bat`, `openbeken/autoexec.bat` | OpenBeken's startup scripts for the trap (Step 2) |
| `homeassistant/mousetrap.yaml` | Optional Home Assistant package: alerts, a *last seen* sensor and icons (Step 3) |
| `update-trap.sh` | Sends a changed `autoexec.bat` to the trap while it runs on batteries |
| `capture-trap-log.sh` | Saves OpenBeken's log during the trap's short wake-ups |
| `watch-trap-wakes.sh` | Logs each time the trap wakes, with the time since the last wake |
| `mcu-tool.py` | Asks the trap's controller for its firmware version, and shows what a controller update would send. It can't read or write the controller's firmware. |
| `trap.conf.example` | Template for `trap.conf`, which holds your trap's IP address for the scripts |
| `Images/` | Photos of the trap and its board, the wiring diagram, and a Home Assistant screenshot |

The scripts need `bash` and `curl` (`capture-trap-log.sh` also uses `perl`), so they run on macOS
and Linux (on Windows, use WSL).

## How this trap works

A dump of the original firmware and the board photos show that the BK7231N does **not** run the
trap. There are two chips:

| Part | Role |
| --- | --- |
| **U4**, a separate 8-bit MCU, probably an FMD FT61E0A5 (programming header P1: GND/TCK/TCD/3.3V) | Runs the trap: high-voltage generator, catch detection, battery measurement, LED. Controls power to the Wi-Fi chip. |
| **U1**, a BK7231N (UART header P3) | Wi-Fi bridge only. It is powered on when the MCU has something to report, receives the data over UART, sends it to the cloud, and is then switched off. |

![The trap's board, with P3 (the header you flash through) on the right edge, U1 (BK7231N), U4 (the trap's controller) and P1 (the controller's header, not used)](Images/board-annotated.jpg)

*The board with the case open. P3, where you connect for flashing, is on the right edge next to
the battery connector. Full-size photos: [board](Images/board.jpeg), [P3](Images/p3-header.jpeg),
[BK7231N](Images/bk7231n.jpeg).*

The two chips talk **TuyaMCU low-power protocol v0 at 9600 baud**. Evidence for this:
the dump's Tuya config has `baud_cfg: 9600`, and a logic analyzer on P3 shows the frames
(`55 AA 00 …`). The MCU identifies itself as `{"p":"6j6pmks80ftdhg9p","v":"1.0.7","m":1}`:
Tuya product ID `6j6pmks80ftdhg9p`, firmware 1.0.7 (1.0.8 after an update from the Tuya app).
On the NAS-MA01W sibling model, the captured frames were `55AA 00 05 …`, which is protocol version 0, command 0x05.

The datapoint schema stored in the dump (key `e1ms15fc`):

| dpID | Type | Meaning |
| --- | --- | --- |
| 101 | bool, read-only | **Mouse killed** (Tuya app name), shown in HA as *No* / *Yes*. The trap sends No every time it's switched on and Yes when it kills. It has no separate armed signal: a fresh No means it was just switched on. |
| 102 | enum 0–3, read-only | **Battery life** (Tuya app name), shown in HA as *Battery*. 0 = 100 % (new cells send 0; the Tuya app shows 100 %), 1 = 75 %, 2 = 50 %, 3 = 25 %. With MCU firmware 1.0.8 it came with every switch-on report in testing with OpenBeken; 1.0.7 didn't send it (see [Recommended: update the MCU first](#recommended-update-the-mcu-first)). It isn't sent on a button-press wake. On the USB-UART adapter it sends 3 (25 %), so ignore it there. |
| 103 | bool, read-only | **Low voltage** (Tuya app name). 1 = replace the batteries. MCU firmware 1.0.8 has no code to send it, so `autoexec.bat` sets it from the battery reading: Off at 50 % or more, On at 25 %. If another MCU version sends its own value, that wins. |

Home Assistant also gets **Armed** (Yes / No). `autoexec.bat` works it out from Mouse killed,
because the trap has no armed datapoint: Yes when it reports "Mouse killed: No" at switch-on, No after a kill.
It can't show the trap being switched off: the switch cuts power to both chips without a report
(checked with a logic analyzer on P3), so Armed stays Yes until the trap next reports.

The original firmware on the Wi-Fi chip is Tuya's generic low-power firmware
(`bk7231n_lowpower_common_ty`, version 2.1.14). It has nothing specific to a mouse trap in it: the
shocks, catch detection, battery steps and LED are all in the MCU.

**What this means for the firmware:** you only replace the BK7231N firmware, and you keep the
MCU. OpenBeken already supports this protocol through its `tmSensor` driver, so no custom C code
is needed. A logic analyzer on P3 shows each report going the same way with the stock firmware
and with OpenBeken:

| Step | From | What's sent |
| --- | --- | --- |
| 1 | Wi-Fi chip | "Product info?" (`0x01`), 1–2 s after power-on |
| 2 | MCU | Product ID and firmware version |
| 3 | Wi-Fi chip | Network status (`0x02`): `03` connected to router, then `04` connected to cloud |
| 4 | MCU | "Wi-Fi firmware update?" (`0x0A`), then the datapoints (`0x05`) |
| 5 | Wi-Fi chip | An ACK for each datapoint, then "no update" (`01`) to `0x0A` |
| 6 | MCU | "MCU firmware update?" (`0x0C`); the Wi-Fi chip answers `01` |
| 7 | MCU | Switches the Wi-Fi chip off about 6 s later |

The `tmSensor` driver does steps 1, 3 and the ACKs. OpenBeken doesn't know `0x0A` or `0x0C`, so
`autoexec.bat` answers them. By its code, the stock firmware answers `00` ("checking for an update")
first, then `01` about 4.5 s later if Tuya's servers haven't offered one. A report takes about 20 s.

When the trap is switched on, `autoexec.bat` first answers `0x0A` with `00` for 4 minutes, which keeps
the Wi-Fi chip powered so you can update OpenBeken. The MCU waits for "connected to cloud": when Wi-Fi
failed, it kept the chip powered for the whole minute that was recorded. A short press of the pairing
button wakes the chip for steps 1–3 only.

The Tuya app updates the MCU over the same connection (see
[How the MCU is updated](#how-the-mcu-is-updated)).

**Why MQTT rather than ESPHome:** the Wi-Fi chip is only awake for a short time per report.
MQTT *retained* messages let Home Assistant keep the last state while the trap is off.
ESPHome's `tuya` component doesn't implement this low-power handshake, and it connects more slowly.

### About the LED

The trap's LED is driven by the MCU, not the BK7231N. This has to be the case, because the
BK7231N is unpowered between reports and can't keep an LED blinking. Flashing OpenBeken doesn't
change the MCU, so **the LED keeps its stock behaviour**, apart from one blink that `autoexec.bat` adds:
about 4 minutes after you switch the trap on, the light blinks green for about 6 seconds, just before
the Wi-Fi chip goes off. It doesn't do this after reporting a kill. If you also want a signal inside the
house, add a light-flash action to the "caught" automation in Home Assistant.

You can control the **green** light from the OpenBeken console, but only while the Wi-Fi chip is
powered. The MCU turns it off when it goes to sleep.

| Command | Green light |
| --- | --- |
| `tuyaMcu_sendCmd 7 01` | On |
| `tuyaMcu_sendCmd 7 00` | Fast blink |
| `tuyaMcu_sendCmd 10 04` | Off. The MCU then cuts power about 6 s later, unless it gets another message. |

> [!WARNING]
> Don't try other command numbers. `tuyaMcu_sendCmd 13` makes the MCU restart into its firmware
> updater straight away.

No command controls the **red** light. After a catch, the MCU's 1.0.8 code blinks it for only 10
seconds at a time, and the gaps between blinks grow:

| Blink | Time after the trap goes offline | Gap since the last blink |
| --- | --- | --- |
| 1st | 1 min | |
| 2nd | 7 min | 5½ min |
| 3rd | 18 min | 11 min |
| 4th | 34 min | 17 min |
| 5th | 56 min | 22 min |
| 6th | 1 h 24 min | 27 min |
| 7th and later | 1 h 57 min, then every 33 min | 33 min |

**Don't rely on it to spot a catch.** If you check the trap a few hours later and watch for a full
minute, you have only about a 1 in 30 chance of seeing it blink. To see it, leave the trap switched on
and film the light for 35 minutes. Switching the trap off clears the reminder. It also doesn't start
while the trap is still online, for example because it can't reach your MQTT broker.

These times come from running the MCU's code in an emulator and are approximate. The blink hasn't been
seen on a real trap running OpenBeken yet. The stock Wi-Fi firmware has no message that changes the
schedule, so it should be the same there.

### What the MCU's code shows

These come from reading the MCU's 1.0.8 update and running it in an emulator. It matches the
switch-on reports recorded from a real trap, but the points below haven't all been checked on one.

- **A catch is reported about 2 minutes after it starts.** The trap shocks for 60 seconds, checks,
  shocks in bursts for another 60 seconds, checks again, and only then reports.
- **An escape isn't reported.** If the mouse is gone at either check, the trap re-arms.
- **A catch isn't reported if the trap hasn't connected since it was switched on.** After you switch
  it on, check that *last seen* updates in Home Assistant.
- **The Wi-Fi chip stays on until a report gets through.** The MCU waits for "connected to cloud",
  which OpenBeken only sends once MQTT is connected. So that a broker outage doesn't run the batteries
  flat, `autoexec.bat` sends it anyway after an hour. A kill during a longer outage isn't
  reported to Home Assistant.
- **The Wi-Fi chip's power-off timer** restarts with every message the MCU gets:

  | State | Power is cut after |
  | --- | --- |
  | Connected to cloud | 6 s |
  | Connected to cloud, and `0x0A` answered with "checking" (`00`) | 60 s |
  | Wi-Fi not connected, or connected to the router only | 30 s |
  | No network status yet, or pairing | 2 min |

  The last two only apply when there's no report waiting.
- **It checks its batteries about once a minute**, but only turns Wi-Fi on if the level has dropped a
  step. There is no regular check-in.
- **The battery steps are high:** 100 % is about 5.9 V or more for the whole pack, 75 % about 5.7 V,
  50 % about 5.5 V, and 25 % anything lower. With four cells, 25 % starts at about 1.38 V each.
  The level only goes down until you switch the trap off and on. 25 % is the last battery report the
  trap sends, so there's no further warning before the batteries run out.
- **Holding the pairing button for 3 seconds** resets the Wi-Fi settings.

### How the MCU is updated

This is what the stock Wi-Fi firmware does when Tuya's servers offer an MCU update. It comes from
reading that firmware's code. OpenBeken and `mcu-tool.py` don't do this.

| Step | From | What's sent |
| --- | --- | --- |
| 1 | Wi-Fi chip | `0x0C` with `02`: an update is starting |
| 2 | Wi-Fi chip | `0x0D` with the file size (4 bytes, high byte first). The MCU restarts into its updater. |
| 3 | MCU | An `0x0D` reply that sets the block size: `00` or empty = 256 bytes, `01` = 512, `02` = 1024. The trap this guide was written on used 256. |
| 4 | Wi-Fi chip | `0x0E` with the block's offset (4 bytes) and its data, for each block. It waits up to 5 s for each reply. |
| 5 | Wi-Fi chip | A last `0x0E` with only the total size |
| 6 | Wi-Fi chip | "Product info?" (`0x01`) every 2 s until the MCU answers, then `0x0C` with `03` (done) or `04` (failed) |

> [!CAUTION]
> Don't try this on a trap you want to keep. The published 1.0.8 update file contains the trap's program
> but not the updater, there's no command to read the MCU's firmware, and what the updater checks
> isn't known. If an update goes wrong, or you erase the MCU through P1, there's no known way to
> restore it.

`./mcu-tool.py plan <file>` prints these messages for an update file without sending anything.
`./mcu-tool.py info <port>` asks the MCU for its product ID and firmware version; run
`./mcu-tool.py --help` for the wiring. `info` hasn't been tried on a real trap yet.

## ⚠️ Safety

This is an **electric** trap. The HV section (transformer, RS1M diodes, and the wires to the
kill plates) produces thousands of volts.

- **Remove all batteries** before you open the case, solder, or flash. Wait a minute for the
  capacitors to drain.
- Never touch the plates or HV wiring while batteries are installed.
- Flash and configure with the board powered **only** from your USB-UART adapter's 3.3 V.
  Never use 5 V.

## Step 1: Back up the original firmware, then flash OpenBeken

This repo doesn't include the trap's original firmware, and you shouldn't share yours. It's
Tuya's firmware, and every copy also holds that trap's Tuya keys and the Wi-Fi name and password
it was last paired with. Back up your own before you flash: it's the only way back to the stock
firmware and the Tuya app.

### What you need

- A **#1 Phillips** screwdriver, to open the case.
- A USB-UART adapter that runs at **3.3 V**, and four jumper wires.
- A **1×10, 1.27 mm to 2.54 mm pitch adapter** (optional, but it makes this much easier). P3's
  holes are 1.27 mm apart, too close for ordinary jumper wires. The adapter's 1.27 mm pins go into
  P3's holes, and its 2.54 mm pins take the jumper wires, so you don't need to solder. Without one,
  solder thin wires to the four holes you need instead.
- For the older NAS-MA01W6-V3 board, a **soldering iron** and tweezers, to remove one small
  resistor and put it back.
- A flashing tool (below). The commands in this guide use tyutool's command-line version on macOS.
- OpenBeken: the plain `OpenBK7231N_QIO_<version>.bin` from
  [OpenBeken releases](https://github.com/openshwprojects/OpenBK7231T_App/releases), not an
  `_ALT_`, `_UA_` or `_tuyaMCU` build. It's a full image, written at `0x0`. This guide was tested
  with 1.18.313.

Any of these tools can back up and flash the BK7231N:

| Tool | Runs on | Notes |
| --- | --- | --- |
| [tyutool](https://github.com/tuya/tyutool/releases) | macOS, Windows, Linux | Tuya's own tool. Download `tyutool-cli_…` for the commands below, or `tyutool-gui_…` for a GUI. |
| [BK7231GUIFlashTool](https://github.com/openshwprojects/BK7231GUIFlashTool/releases) | Windows | From the OpenBeken project. **Do backup and flash new** does both in one go, and it can extract the Tuya config (datapoints and pins) from a backup. |
| [ltchiptool](https://github.com/libretiny-eu/ltchiptool) | Windows, macOS, Linux | GUI and command line. Backup: `ltchiptool flash read bk7231n original_firmware.bin` |
| [bk7231tools](https://github.com/tuya-cloudcutter/bk7231tools) | Windows, macOS, Linux (Python: `pip install 'bk7231tools[cli]'`) | Backup: `bk7231tools read_flash -d <port> -s 0 -l 0x200000 original_firmware.bin`. It can also show what's inside a backup (see below). |

Put the tool in `Tools/` and the firmware files in `Firmware/`. This repo's `.gitignore` keeps both
folders (and `logs/` and `trap.conf`) out of git, so a backup doesn't get committed by accident.

### Recommended: update the MCU first

The MCU can only be updated from the Tuya app, which needs the stock firmware, so do it before
you flash. The trap this guide was written on shipped with MCU firmware 1.0.7, which didn't send
the battery level; 1.0.8 does. Pair the trap in the Tuya or Smart Life app and install the update
it offers. The Wi-Fi chip is off most of the time, so when the app waits for the trap, press the
pairing button once to wake it. Then back up.

### Open the case

To reach the board, take the top section of the trap apart. Its six #1 Phillips screws are on the
underside of that section, where the batteries go. Take out all the batteries first (see Safety),
then remove the six screws. The cover then just comes off.

### Wire up the adapter

With the batteries still out, find P3. It's on the right edge of the board, next to the
battery connector: a column of **10 open holes**, with a column of filled pads and the labels to
their left. The pitch adapter goes in the 10 holes; the labels tell you which row is which.

> [!WARNING]
> The board prints the **GND** and **CSN** labels one row low, because capacitor C12 is in the
> way. GND is the 9th row, just below 3V3. The bottom row, beside the printed "GND", is CSN.

<img src="Images/p3-annotated.jpg" width="380" alt="Close-up of P3. The pitch adapter goes in the right-hand column of 10 holes. Rows from the top: CEN, RXD, TXD, TCK, TMS, TDI, TDO, 3V3, GND, CSN. The printed GND label sits one row low, beside CSN. The RXD, TXD, 3V3 and GND holes are circled.">

Push the pitch adapter's 1.27 mm pins into the 10 holes, with pin 1 in the CEN row at the top.
Its pins then follow the rows in order (1 CEN, 2 RXD, 3 TXD, 4 TCK, 5 TMS, 6 TDI, 7 TDO, 8 3V3,
9 GND, 10 CSN), and four wires go to the USB-UART adapter:

![Wiring diagram: the 1×10 pitch adapter in P3's 10 holes, and four wires to the USB-UART adapter: TX to RXD (pin 2), RX to TXD (pin 3), 3.3 V to 3V3 (pin 8) and GND to GND (pin 9). 5 V is not used.](Images/uart-wiring.svg)

| USB-UART adapter (3.3 V) | P3 row | Pitch adapter pin |
| --- | --- | --- |
| TX | RXD | 2 |
| RX | TXD | 3 |
| 3.3 V | 3V3 | 8 |
| GND | GND (9th row, not the printed "GND" label) | 9 |

Leave the other pins unconnected, including CEN (pin 1). If the tool can't sync, briefly touch
**CEN** to GND as it starts, to reset the chip into the bootloader. The MCU shares the UART lines. If a read or
write fails partway, retry at a lower baud rate, for example `-b 115200`.

### Older board (NAS-MA01W6-V3): remove a resistor first

Skip this if your board says NAS-MA02W6-V1.

P3 is the same on the NAS-MA01W6-V3, including the GND and CSN labels printed one row low, so the
wiring above doesn't change. But with the resistor marked below in place,
[an owner of this version](https://github.com/kedube/tuya-smart-mousetrap/issues/1) couldn't read
the Wi-Fi chip, write to it, or see it restart when CEN was touched to GND. With it removed,
flashing worked, and they have since flashed a second trap the same way.

![The NAS-MA01W6-V3 board, dated 2024.11.25. A red box and arrow mark the resistor to remove: the leftmost of the row of five small parts between the LED (D2) and U4.](Images/board-ma01w6-v3.jpg)

*Photo: [MagneS](https://github.com/MagneS).*

It's **R4**, the leftmost of the five small parts in a row between the LED (D2) and U4. Its label is
printed sideways at the right-hand end of the row. The "R24" right beside it belongs to a different
part.

1. With the batteries out and the adapter unplugged, desolder the resistor and keep it safe. It's
   tiny and easy to lose.
2. Back up and flash as described below. The backup needs the resistor out too.
3. Unplug the adapter and solder the resistor back before you go on to Step 2. The trap worked
   normally once it was back in place.

The owner found that the MCU, which shares the UART lines, was holding the Wi-Fi chip's RXD line at
3.3 V all the time. That would stop the adapter's signal from getting through. Removing R4 probably
disconnects the MCU from that line, but nobody has traced the connection on the board.

### Back up the original firmware

Read the whole 2 MB flash:

```sh
cd Tools
./tyutool_cli list-ports
./tyutool_cli read -d bk7231n -p /dev/cu.usbserial-XXXX -s 0x0 -l 0x200000 \
    -f ../Firmware/original_firmware.bin
```

Check the backup before you flash anything:

1. It should be exactly 2,097,152 bytes (`ls -l ../Firmware/original_firmware.bin`).
2. Read it a second time and compare the two. They should be identical:
   ```sh
   ./tyutool_cli read -d bk7231n -p /dev/cu.usbserial-XXXX -s 0x0 -l 0x200000 \
       -f ../Firmware/check.bin
   cmp ../Firmware/original_firmware.bin ../Firmware/check.bin && echo "Backup OK"
   rm ../Firmware/check.bin
   ```
3. Copy it somewhere safe outside this folder. Keep it private: don't commit it, upload it, or
   attach it to a forum post.

*Optional:* to see what's inside, run
`bk7231tools dissect_dump -e --storage -O ../Firmware/dump ../Firmware/original_firmware.bin`.
It extracts the trap's Tuya settings to `original_firmware_storage.json`, which is where the
datapoint table (key `e1ms15fc`) and `baud_cfg` above came from. If someone asks for your trap's
config, share just the datapoint list. The rest of the extracted files are as private as the
backup.

### Flash OpenBeken

Use the same wiring, and the file name of the version you downloaded:

```sh
./tyutool_cli write -d bk7231n -p /dev/cu.usbserial-XXXX -s 0x0 \
    -f ../Firmware/OpenBK7231N_QIO_1.18.313.bin
```

## Step 2: Configure OpenBeken

Keep the board on adapter power. On adapter power the MCU can't switch the BK7231N off, so it
stays awake while you set it up.

1. Join the Wi-Fi access point **`OpenBK7231N_XXXXXXXX`** and open <http://192.168.4.1>.
2. **Config → Configure WiFi & Web**: enter your SSID and password, then save. The device reboots
   onto your network. Find its IP address in your router.
3. **Config → Configure MQTT**: enter your Home Assistant IP, port `1883`, and a Home Assistant user
   and password, and set **Client Topic** to `Mouse_Trap_1`. Under **Config → Configure Names**,
   set the short name to `Mouse_Trap_1` too. `homeassistant/mousetrap.yaml` expects both: the short
   name sets the entity IDs, and the topic feeds the *last seen* sensor. For a second trap, use
   `Mouse_Trap_2` and a copy of the YAML with those names.
   The user can't be named `homeassistant` or `addons`, because the Mosquitto add-on reserves them.
4. **Config → Configure IP** *(required)*: set a static IP. On batteries the trap only powers
   the Wi-Fi chip briefly, which isn't enough time for DHCP plus OpenBeken's default
   connect delays. Also reserve that address for the trap's MAC in your router, so it isn't handed to
   another device while the trap sleeps. `autoexec.bat` turns on fast connect (Flag 37) for the
   same reason.
5. **Web App → Filesystem**: create two files — `early.bat` (paste in `openbeken/early.bat`)
   and `autoexec.bat` (paste in `openbeken/autoexec.bat`) — save both, and reboot.
6. **Config → Home Assistant Configuration → Start Home Assistant Discovery**. Do this *after*
   the reboot, because discovery only publishes channels that `autoexec.bat` has already set up.
   Repeat it whenever you change channel types or labels.
7. For the helper scripts, save the trap's IP in `trap.conf`:
   ```sh
   cp trap.conf.example trap.conf    # then set TRAP_IP to the trap's IP
   ```
   Or give the IP each time, for example `./update-trap.sh 192.168.1.50`.
8. Changing `autoexec.bat` once the trap is on batteries: run `./update-trap.sh` and switch the trap
   off and on. It waits for the trap to wake, uploads the file, and prints the values the trap reports.
9. Updating OpenBeken later: the Wi-Fi chip stays awake for about 4 minutes after you switch the
   trap on, which leaves time for an over-the-air (OTA) update on batteries. Download
   `OpenBK7231N_<version>.rbl` first, use good batteries, switch the trap off and on, and start the
   update from the Web App within 2 minutes. It took about 30 seconds in testing. Leave the trap on
   until OpenBeken is back with the new version, then switch it off and on once more. The green blink
   just before the Wi-Fi chip goes off means the time is up. You won't see it after an update,
   because the 4 minutes don't start again when OpenBeken restarts.

## Step 3: Home Assistant

1. **Settings → Add-ons → Mosquitto broker**: install and start it. Create a Home Assistant user
   for the trap. **Settings → Devices & services** will then offer the MQTT integration.
   Configure it.
2. Once OpenBeken's discovery has run (Step 2.6), the **Mouse_Trap_1** device under the MQTT
   integration shows **Armed** (Yes / No), **Mouse killed** (No / Yes), **Battery** (%), and
   **Low voltage**, plus the chip's own sensors (temperature, RSSI, uptime, build, SSID, IP). They
   stay *Unknown* until the trap first reports on batteries.

   <img src="Images/home-assistant.png" width="720" alt="Home Assistant's page for the Mouse_Trap_1 device. Sensors: Armed Yes, Battery 100%, Low voltage Off, Mouse killed No. Diagnostic: build, IP, RSSI, SSID, temperature and uptime. An Activity log lists the latest reports.">

   *The Mouse_Trap_1 device after the trap has reported, with the icons that
   `homeassistant/mousetrap.yaml` sets. The IP address and Wi-Fi name are hidden.*
3. *Optional:* `homeassistant/mousetrap.yaml` adds a *last seen* sensor, phone alerts for a kill
   and for low voltage, and icons. Replace `notify.notify` in it with your phone's notify service
   (and the names, if you didn't use `Mouse_Trap_1`), copy it to `/config/packages/`, add this to
   `configuration.yaml`, and restart:
   ```yaml
   homeassistant:
     packages: !include_dir_named packages
   ```
   You can also build the same alerts in **Settings → Automations** instead.
4. *Optional:* for a dashboard, the [Rodent Trap Card](https://github.com/kedube/ha-rodent-traps)
   shows the trap's state, battery and *last seen* on a tile with an animated NEO Coolcam
   illustration. Install it through HACS, add the card and pick the **Mouse_Trap_1** device. If
   the tile shows a snap trap instead, set `style: neocam` on the trap.

## Step 4: Test

1. Disconnect the adapter, put the cover back on with its six screws, insert the batteries, and
   switch the trap on.
2. In **Settings → Devices & services → MQTT → Configure**, listen to `Mouse_Trap_1/#`.
3. Within about 10 seconds you should see `connected` = `online`, `1/get` = `0` (*Mouse killed: No*),
   `4/get` = `1` (*Armed: Yes*) and `2/get` = `100` (*Battery*), then `offline` a minute or two after the trap cuts power (about 4 minutes after you switched it on).
   `./update-trap.sh` and `./capture-trap-log.sh` show the same values from the trap's side.
4. After a catch, *Mouse killed* changes to *Yes*, and the optional YAML sends an alert.
5. The *last seen* sensor shows when the trap last woke.
6. The trap wakes when it's switched on and to report a kill. Don't count on it checking in by
   itself: the trap this guide was written on didn't wake once in 33 hours of watching. According to
   its code, it otherwise only wakes the Wi-Fi chip when the battery level drops a step (see
   [What the MCU's code shows](#what-the-mcus-code-shows)). So Battery and Armed only update when the trap wakes, and an old *last seen*
   time is normal: Home Assistant can't tell a quiet trap from one with dead batteries. Switch it
   off and on when you check it to get a fresh reading. One short press of the pairing button
   also wakes it, which updates *last seen* but sends no new values (a long press is the Wi-Fi
   reset instead). To see how yours behaves,
   `./watch-trap-wakes.sh` logs each wake with the time since the previous one. Leave it running
   for a day or two, with the computer plugged in.

## Troubleshooting

| Symptom | Fix |
| --- | --- |
| The flashing tool can't connect to the chip | Check that TX and RX are crossed and that GND is on the 9th row, then touch CEN to GND as the tool starts. On a NAS-MA01W6-V3 board, [remove the resistor first](#older-board-nas-ma01w6-v3-remove-a-resistor-first). |
| `connected` goes online but no `/1/get` etc. | The handshake isn't completing. Power the board from the adapter (batteries out), open the OpenBeken log, and look for TuyaMCU packets. If the MCU only replies to the standard protocol, try removing `startDriver tmSensor` and adding `tuyaMcu_batteryPoweredMode`. |
| The board keeps rebooting, or drops off Wi-Fi, on adapter power | The adapter's 3.3 V pin can't supply enough current once Wi-Fi is running. Use an adapter with a stronger 3.3 V regulator, or power 3V3 from a separate 3.3 V supply with its GND joined to the adapter's GND. |
| No MQTT messages at all on batteries | The trap cuts power before MQTT connects. Check that Flag 37 is ticked under **Config → Configure Flags** (it's saved only after a boot on adapter power) and that a static IP is set. If it's still too slow, move the Wi-Fi access point closer. Avoid Flag 51 (enhanced fast connect): it saves the router's channel, and if the router changes channel, it only recovers after three quick reboots, which the trap doesn't do on its own. |
| Values arrive only some of the time | The MCU cuts power just after the data arrives. Add `tuyaMcu_setBatteryAckDelay 2` after `startDriver tmSensor` in `autoexec.bat`. |
| Battery shows 25 % (and Low voltage is On) | Expected on the USB-UART adapter, where the trap sends 3. On batteries, new cells send 0, which `autoexec.bat` turns into 100 %. If new cells show 25 % on batteries, the trap isn't running this `autoexec.bat` yet: run `./update-trap.sh`. Rechargeable cells will probably always show 25 %, because their voltage is lower. |
| A catch never showed up in Home Assistant | The trap may not have connected since it was switched on, or the mouse got away before the second check (see [What the MCU's code shows](#what-the-mcus-code-shows)). Switch the trap off and on, and check that *last seen* updates. |
| The trap stays online long after a report, or the batteries run down fast | It probably can't reach your MQTT broker, so the MCU keeps the Wi-Fi chip on, for up to about an hour with this `autoexec.bat`. Check that the broker is running and the MQTT settings are right. About 4 minutes online after switching on is normal. |
| Temperature, RSSI, uptime, build, SSID or IP sensors missing | OpenBeken's discovery only creates them while Flag 10 (or 2) is on. `autoexec.bat` sets Flag 10; run discovery again after it has booted (or run `./update-trap.sh`, which sets it before discovery). |
| An old entity is still listed after you change a channel's type | Its discovery message is still retained on the broker. In **Settings → Devices & services → MQTT → Configure**, publish an empty message with **Retain** on to its discovery topic (`homeassistant/<type>/<unique id>/config`, listed under **MQTT INFO** on the device page). Home Assistant then removes it. |
| Entities show *Unavailable* while the trap sleeps | Discovery ran before `autoexec.bat` was in place. Reboot so it runs, then run **Start Home Assistant Discovery** again. |

### Watching the two chips with a logic analyzer

If reports go missing and the OpenBeken log doesn't say why, a logic analyzer on P3 shows what
the MCU and the Wi-Fi chip say to each other. It also catches wakes that never reach Wi-Fi.
You need an 8-channel USB logic analyzer (about $10–15) and
[Saleae Logic 2](https://www.saleae.com/pages/downloads) or
[PulseView](https://sigrok.org/wiki/Downloads). If PulseView lists analog channels your analyzer
doesn't have, it's recording its built-in demo device instead.

| Analyzer | P3 row | Shows |
| --- | --- | --- |
| Channel 0 | 1: CEN | The chip's enable line |
| Channel 1 | 8: 3V3 | Power |
| Channel 2 | 2: RXD | What the MCU sends |
| Channel 3 | 3: TXD | What the Wi-Fi chip sends |
| GND | 9: GND (the 9th row, not the printed "GND" label) | |

The trap runs on its batteries for this, so:
- Connect the wires with the batteries out, and disconnect the USB-UART adapter.
- Route the wires out and close the case if you can. Don't touch the board while the batteries
  are in, and keep your hands out of the kill chamber.
- The analyzer connects the trap's ground to your computer's ground, which can give a shock from
  the plates an easier path.

Record at 1 MHz, and add a UART (Async Serial) analyzer at 9600 baud, 8N1, on channels 2 and 3
with hex output. Each frame starts `55 AA 00`, followed by the command byte. A normal report
follows the table in [How this trap works](#how-this-trap-works) and takes about 20 s. Between
reports, channels 2 and 3 dip low for about 1 ms every 50 ms; that's normal, and the stock
firmware does the same.

## Restoring stock firmware

Write your backup (Step 1) back with the same wiring, or with the tool you backed up with. On a
NAS-MA01W6-V3 board, expect to remove the resistor again while you do it.

```sh
cd Tools
./tyutool_cli write -d bk7231n -p /dev/cu.usbserial-XXXX -s 0x0 -f ../Firmware/original_firmware.bin
```

The trap comes back with the Tuya firmware, keys and Wi-Fi settings it had when you backed it up.

## Sources

- [Solved: Neo Coolcam NAS-MA01W mousetrap with OpenBeken](https://www.elektroda.com/rtvforum/topic4117457.html)
- [Blakadder NAS-MA01W template (dpIDs, battery mapping)](https://templates.blakadder.com/neo_coolcam_NAS-MA01W.html)
- [OpenBeken drivers (`tmSensor`)](https://github.com/openshwprojects/OpenBK7231T_App/blob/main/docs/drivers.md) and [commands](https://github.com/openshwprojects/OpenBK7231T_App/blob/main/docs/commands.md)

## License

This project is licensed under the [GNU General Public License v3.0](LICENSE). OpenBeken, the
flashing tools and Tuya's firmware are separate projects under their own terms, and none of them
is included here.
