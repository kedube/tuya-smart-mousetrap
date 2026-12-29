// OpenBeken autoexec.bat - Neo Coolcam electric mouse trap, PCB NAS-MA02W6-V1 (BK7231N)
//
// The BK7231N is only a Wi-Fi bridge. The trap's controller powers it up when it has
// something to report, sends datapoints over UART (TuyaMCU low-power protocol v0, 9600 baud),
// and cuts power again when it's done. tmSensor runs the handshake: wait for MQTT -> tell the
// controller "cloud connected" -> receive datapoints -> publish -> ACK.
// The "-1 = not reported yet" channel start values are set in early.bat.

startDriver TuyaMCU
startDriver tmSensor
tuyaMcu_setBaudRate 9600

// Names below are the ones the stock Tuya app shows (checked with the stock firmware, MCU 1.0.8).
// dp101 bool -> ch1: "Mouse killed". The controller sends No (0) every time it's switched on
//                    and Yes (1) when the trap kills. It has no separate "armed" signal: a
//                    fresh No means the trap was just switched on.
// dp102 enum -> ch2: "Battery life", shown in Home Assistant as "Battery" to match its other
//                    battery entities. 0/1/2/3 = 100/75/50/25 %. New cells send 0 on every
//                    battery wake (the Tuya app shows that as 100 %). On the USB-UART adapter
//                    it sends 3 (25 %), so ignore the value there.
// dp103 bool -> ch3: "Low voltage". 1 = replace the batteries. Controller firmware 1.0.8 has no
//                    code to send it, so it's worked out from the battery reading (below).
linkTuyaMCUOutputToChannel 101 bool 1
// args: [dpId] [type] [channel] [obkFlags] [mult] [inverse] [delta]; value = (raw + delta) * mult,
// so (raw - 4) * -25 turns 0 into 100 % and 3 into 25 %. obkFlags 1 stops OpenBeken sending
// the converted value back: without it, every wake told the controller "set dp102 to 100"
// (seen with a logic analyzer). The flag also puts dp102 in OpenBeken's answer to a "cached
// values?" request (0x10), which this controller hasn't sent in any capture.
linkTuyaMCUOutputToChannel 102 enum 2 1 -25 0 -4
linkTuyaMCUOutputToChannel 103 bool 3

// Channel types decide what Home Assistant discovery creates, and the labels become the entity
// names. ReadOnlyEnum makes HA show "No" / "Yes" for Mouse killed instead of Off / On.
setChannelType 1 ReadOnlyEnum
SetChannelEnum 1 0:No 1:Yes
SetChannelLabel 1 "Mouse killed"
setChannelType 2 BatteryLevelPercent
SetChannelLabel 2 Battery
setChannelType 3 OpenClosed_Inv
SetChannelLabel 3 "Low voltage"
// Low voltage from the battery reading: Off at 50 % or more, On at 25 %. That step starts early, at
// about 1.38 V per cell, but it's the lowest one, so the trap sends no battery warning after it.
// "if $CH3<0" skips this if the trap sent its own Low voltage value in this wake, in case
// another controller version does.
addChangeHandler Channel2 >= 50 if $CH3<0 then setChannel 3 0
addChangeHandler Channel2 == 25 if $CH3<0 then setChannel 3 1
// ch4: "Armed", worked out here because the trap has no armed datapoint of its own.
// Yes when it reports "Mouse killed: No" (it does that every time it's switched on),
// No when it reports a kill. Change handlers fire when Mouse killed changes to that value;
// early.bat starts both channels at -1 so the first report of each wake always counts.
setChannelType 4 ReadOnlyEnum
SetChannelEnum 4 0:No 1:Yes
SetChannelLabel 4 "Armed"
addChangeHandler Channel1 == 0 setChannel 4 1
addChangeHandler Channel1 == 1 setChannel 4 0

// Retain every publish, so Home Assistant keeps the last state while the trap is powered off
SetFlag 7 1
// Let TuyaMCU-linked channels be included in publishes
SetFlag 19 1
// Publish the chip's own state (RSSI, uptime, temperature, SSID, IP, build) on each wake.
// Home Assistant discovery only creates those sensors while this (or flag 2) is on. The
// broadcast re-sends the channels last, about 20 s in, which is usually after the trap has
// cut power; if it gets that far, a value the trap never sent goes out as -1 (shown as unknown).
SetFlag 10 1
// No repeating broadcast every minute
SetFlag 2 0
// Leave the availability topic out of discovery, so entities keep their last value instead of
// going "unavailable" whenever the trap sleeps. Re-run HA discovery after changing this.
SetFlag 35 1
// Fast connect: join Wi-Fi and MQTT immediately at boot. Takes effect from the next boot once
// saved, so do the first boot after uploading on adapter power. Use with a static IP.
SetFlag 37 1

// If MQTT can't be reached, the controller keeps the Wi-Fi chip on until the batteries are flat. After
// an hour, tell it "connected to cloud" (0x02 04) anyway, so it can switch the chip off. A kill
// during an outage longer than that isn't reported to Home Assistant. In normal use the trap is
// off long before this runs. To change the time, set 3600 to the seconds you want.
// Keep this above the first waitFor: after a kill the script never gets past it.
addRepeatingEventUID 3600 -1 11 tuyaMcu_sendCmd 2 04

// Firmware-update questions. When it's switched on, the controller asks "Wi-Fi firmware update?" (0x0A)
// and, once that's answered, "controller firmware update?" (0x0C). "No update" (0x01) lets it
// power off. Stock firmware answers "checking" (0x00) first, then "no update" about 4.5 s later
// if Tuya's servers haven't offered one. With these delayed
// answers (and controller firmware 1.0.8) battery life arrives on every wake; with instant
// answers on 1.0.7 it never did.
// Keep this at the end of the file: waitFor pauses the script until the question arrives.
waitFor TuyaMCUParsed 10
delay_s 3
// Stay awake for 4 minutes after the trap is switched on, so OpenBeken can be updated over Wi-Fi.
// "Checking" (0x00) makes the controller wait 60 s after the last message, instead of 6 s,
// before it cuts power. ("Upgrading", 0x02, does too, but lights the LED solid green.)
// Repeating it every 10 s keeps restarting that clock. The controller
// only asks 0x0A once per switch-on, so a kill report doesn't stay awake longer.
// To change the time, set delay_s to the seconds you want and the 23 to a tenth of that, minus 1.
tuyaMcu_sendCmd 10 00
addRepeatingEventUID 10 23 10 tuyaMcu_sendCmd 10 00
delay_s 240
cancelRepeatingEvent 10
tuyaMcu_sendCmd 10 01
waitFor TuyaMCUParsed 12
delay_s 2
tuyaMcu_sendCmd 12 01
// Blink the green light until the controller cuts power, about 6 s later, to show the 4 minutes are up.
// This has to come last: another answer to 0x0A turns the light off again.
delay_s 1
tuyaMcu_sendCmd 7 00
