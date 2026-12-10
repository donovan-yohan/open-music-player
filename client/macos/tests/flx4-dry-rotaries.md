# DDJ-FLX4 dry rotary input (macOS signed Queue)

Source: AlphaTheta/Pioneer DJ, [DDJ-FLX4 List of MIDI messages E1](https://downloads.support.alphatheta.com/software_info/dj-controllers/DDJ-FLX4/DDJ-FLX4_MIDI_message_List_E1.pdf), version 1.0, p. 2, Mixer figures 3-4 and 3-5. These are ordinary **Rotate** rows (no Shift or mode condition). The separate Smart CFX pushbutton and Beat FX section do not select or modify these bindings.

| Existing signed strip control | Deck A status / CC | Deck B status / CC | Ignored LSB CC (A / B) |
| --- | --- | --- | --- |
| Filter sweep (CFX) | `B6 17` | `B6 18` | `37` / `38` |
| EQ High | `B0 07` | `B1 07` | `27` / `27` |
| EQ Mid | `B0 0B` | `B1 0B` | `2B` / `2B` |
| EQ Low | `B0 0F` | `B1 0F` | `2F` / `2F` |

Hex bytes. Independently corroborated by the [Mixxx DDJ-FLX4 preset](https://github.com/mixxxdj/mixxx/blob/0fffd3d0d07b755c34c1730f7b87afadd8f2be19/res/controllers/Pioneer-DDJ-FLX4.midi.xml): QuickEffectRack `super1` for each strip; EqualizerRack `parameter3`, `parameter2`, `parameter1` respectively. E1 PDF SHA-256: `e03ac376ebaa2d461c1a2c832c3c182e3579c893a1531944ebac1b5ce620388f`.

Use the seven-bit MSB independently. `00`, `40`, `7F` map to low end, exact software neutral, high end; interpolate linearly on each side. Filter spans −1 to +1 and the existing dry EQ spans −6 to +6 dB. These are software ranges, not measured mechanical detents or advertised hardware gain. No stem or FX command is inferred.

The standalone `flx4-dry-rotaries` mode in `signed_queue_dispatch_regressions.swift` uses synthetic timestamped packet memory, a substituted input port and the actual no-HAL renderer. The saved-playlist physical mixer route test separately projects offers at the Flutter channel boundary. Neither test establishes USB, acoustic output or physical latency.
