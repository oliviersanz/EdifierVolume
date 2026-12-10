# Edifier S3000MKII Bluetooth protocol

Notes from observing S3000MKII speakers from macOS. This is not official Edifier documentation.

## Transport

The speakers expose two control channels:

| Channel | Details | Result |
|---|---|---|
| Classic Bluetooth, SPP | RFCOMM channel 1, UUID `EDF00000-EDFE-DFED-FEDF-EDFEDFEDFEDF`, name "SPP Dev" | did not answer any of the frames tried |
| **Bluetooth LE (GATT)** | see below | **used by the app** |

Bluetooth LE details:

- **Advertised name**: `EDIFIER BLE` (not always present in the advertisement).
- **Advertised service**: `7F00` (16-bit UUID).
- **Manufacturer data**: `E0 07`, followed by the speakers' classic Bluetooth address.
- **Service**: `48097F01-1A48-11E9-AB14-D663BD873D93`.
  - `48090002-1A48-11E9-AB14-D663BD873D93`: command writes, with response.
  - `48090001-1A48-11E9-AB14-D663BD873D93`: replies, as notifications.
- A second service, `FFF0` (`FFF1` notify, `FFF2` write), also exists but is not used.

You don't need to pair the speakers or switch them to their Bluetooth input: control also works on the wired inputs. Only one control connection is accepted at a time.

## Frame format

```
request: AA EC <cmd> 00 <len> <data…> <sum>
reply:   BB EC <cmd> 00 <len> <data…> <sum>
```

- `<len>`: number of data bytes.
- `<sum>`: sum of all preceding bytes, keeping only the low byte (`& 0xFF`).
- **S3000MKII specific**: data bytes are XORed with `0xA5`, in both directions. The sum is computed over the bytes as transmitted. The MR3 / MR5 / M60 models documented elsewhere don't apply this mask.

## Commands used

| Command | Request | Reply (decoded data) |
|---|---|---|
| Model name | `AA EC C9 00 00 5F` | ASCII text `EDIFIER S3000MKII` |
| Read volume | `AA EC 66 00 00 FC` | `[max, current]`, max = 50 (`0x32`) |
| Set volume | `AA EC 67 00 01 <level ^ A5> <sum>` | `[01]` = accepted |

### Captured examples

Reading the volume (level 3):

```
→ AA EC 66 00 00 FC
← BB EC 66 00 02 97 A6 4C
```

`97 ^ A5 = 32` (50, the maximum) and `A6 ^ A5 = 03` (level 3).

Setting the volume to 5:

```
→ AA EC 67 00 01 A0 9E
← BB EC 67 00 01 A4 B3
```

`05 ^ A5 = A0`; the reply `A4 ^ A5 = 01` means the command was accepted.

Model name:

```
→ AA EC C9 00 00 5F
← BB EC C9 00 11 E0 E1 EC E3 EC E0 F7 85 F6 96 95 95 95 E8 EE EC EC 52
```

Decoded: `EDIFIER S3000MKII`.

## Not observed

- The speakers don't send a notification on their own when the volume is changed with the remote. That's why the app reads the volume at the start of each series of key presses.
- Other commands (input, equalizer, standby…) were not explored. Be careful: on other models, some codes turn the device off or reset it.
