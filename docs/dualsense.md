# DualSense on Mac

USB and Bluetooth offer the same features, including detailed grip effects and selected sounds
through the controller. **Choose USB** for the lowest delay on those two.
Native DualSense support is experimental, off by default and available with the Metal backend.

## USB and Bluetooth support

| Feature | USB | Bluetooth |
|---|---|---|
| Buttons, sticks, triggers and touchpad click | Yes | Yes |
| Grip rumble and trigger vibration | Yes | Yes |
| Adaptive driving triggers and optional speed limiter | Supported game build | Supported game build |
| Map drag and pinch to zoom | Supported game build | Supported game build |
| Light bar | Presets and optional game effects | Presets and optional game effects |
| Audio-based grip effects from the game's stereo haptics track | Experimental | Experimental, 3 kHz and 8-bit |
| Controller speaker for ringing, navigation and scanner audio | Separate speaker trial | Separate speaker trial |
| Live settings in F10 | Yes, with native feedback | Yes, with native feedback |

The driving, map, game effects and audio features depend on the supported Series build and
the corresponding launch options. The table describes support in this branch.

## First setup

1. Pair your DualSense in macOS or connect it with a USB data cable. Start with one controller.
2. In WinMac.app, open **Controls**. Just below **Control layout**, choose **Configure…**
   next to **DualSense**. Turn **Native input** on. Keep **Native feedback**
   enabled under **Advanced**. On supported builds, **Button prompts** defaults to **Follow input**
   so prompts switch between PlayStation, keyboard and Xbox as you play. Explicit choices
   take priority. Xbox layout always keeps Xbox icons.
   While a native DualSense is connected it owns slot 0. Slots 1–3 stay empty to prevent
   duplicate input, so a second Xbox pad will disappear. For multiple gamepads, turn off
   **Native input** and use Wine. Disconnecting the DualSense also returns input to Wine.
3. For driving, enable **Adaptive triggers for driving**. The R2 stop defaults to 20% strength
   at about 70% travel. **Brake resistance** adds an L2 stop for recognized braking effects.
   With **Brake resistance** and **Game effects** on, **Early braking** can prepare L2
   before the game confirms a brake. It also covers quick repeat taps after sustained
   acceleration. If you feel resistance when reversing, turn off **Early braking** or
   [disable just the repeat window](macos.md#optional-brake-resistance-on-l2).
   The [adaptive speed limiter](macos.md#optional-adaptive-speed-limiter) is a separate opt-in
   that changes driving input. The trigger stop alone does not limit speed.
   **F10 → Vehicle resistance** shows **inactive** until the driving feature starts. Your saved
   strength stays available for the next launch with driving triggers enabled.
4. Choose **Done** to return to Controls. After starting the game, press **F10** or click the touchpad and Options together.
   Use **L1/R1** to reach DualSense. Saved choices override the launcher on live rows.
   Select **Default** on a row to follow the launcher again.

## Bluetooth audio

macOS has no sound device for a DualSense on Bluetooth. WinMac sends the same grip and speaker
audio to the pad as controller reports instead, 47 a second. The settings are shared with USB
and keep their names: **USB audio observer**, **USB haptics**, **USB strength**, **USB detail
enhancement** and **Controller speaker** all apply to a wireless pad. **Temporary USB volume** does not.

- Connect one DualSense. Unplug its cable, or macOS uses USB.
- Expect roughly 50 ms or more of delay on grip effects and controller sounds (estimated, not measured).
- Tested on Apple family 9 (one M4, macOS 27.2.1) only: 47 reports a second without write errors, and grip
  effects felt while driving. Other Macs may put the Bluetooth link to sleep between reports, which can
  cause gaps. Use USB there.
- The speaker uses the top of the pad's own range with its +6 dB amplifier, because macOS has no volume
  control for it. Start with **Speaker volume** at 3.
- Nothing is sent after two seconds without grip effects or controller sounds.
- If writes fail, WinMac returns to ordinary vibration and retries after two seconds.

`sh tools/metal/bridge/test-dualsense-bt.sh` checks the reports and resampling offline. Add `--play`
with the game closed to feel left, right and both grips, then hear notes on the pad.

## Wired audio

For grip effects, enable **USB audio observer** in **Advanced** before launching.
This selects **USB playback** with **USB strength** at 10 by default.
Lower **USB strength** in F10 for gentler grip effects.
An existing F10 choice still wins. Select **Default** in F10 to follow the launcher.
**Trace only** measures the signal without playing it. **Diagnostic trace** is a
separate logging option and defaults to Off. The normal Metal bridge restores USB
audio mode after trigger changes. **USB detail enhancement** defaults to **Strong**.
Select Standard for a lighter boost or Off for the original signal.

If the wired controller is muted or its output level cannot be read, WinMac keeps
ordinary vibration available. While USB output is silent, **F10 → DualSense** shows a note
at the top of the page. It clears when output recovers. Highlight **USB haptics** for details.
For a controller stuck at minimum volume, you can opt into **Advanced → Temporary USB volume** (off by default)
before launch. Leave the headphone jack empty and the cable connected until exit.
The [volume helper](macos.md#temporary-usb-volume) raises only an eligible controller
to −12 dB during USB playback and restores its previous level afterward.
If the helper is interrupted, the pad stays unplugged for over 90 seconds, or it becomes
a default output, the temporary level can remain. Reconnect the same pad with an empty
jack, select a different Mac output, and use the same Wine prefix with temporary volume
enabled. The helper checks the saved level before the next adjustment. A different manual
volume takes priority. Check the controller’s output level before using headphones.

For navigation and ringing, choose **Controller speaker → On** under **Basic** before starting
the game. Setup and updates build the [wired speaker component](macos.md#wired-controller-speaker-trial).
The speaker bridge and volume helper are optional builds. If either fails, setup and
updates can still finish. Rebuild the affected bridge before using the missing feature.
Turning the speaker on enables the required audio options. Temporary USB volume still needs
a separate opt-in. Leave the controller's headphone jack empty and start with **Speaker volume** at 3.
Keep USB playback enabled and USB strength above zero. In F10, use **Test speaker**
to play two notes. This works even when the scanner is off.

- **Navigation and phone**. Enable GPS tones or voice in the game's own settings. The wired
  trial has reproduced both, plus phone ringing. A caller's voice can stay on the Mac.
  Only sounds the game sends to the controller mix are copied. Normal game audio stays intact.
- **Police scanner**. Dispatch follows the game when it provides scanner audio. An explicit
  Off stays off. Environmental radio adds nearby chatter instead of dispatch. Automatic
  gives dispatch priority and plays nearby chatter during gaps.
- **Silent controller**. If **Test speaker** is missing, turn on **Controller speaker** before
  the next launch and check that the game build is supported. Reconnecting a cable cannot load
  the speaker component during play.
  Check F10 for a ready wired device and a saved mute or zero level.
  The controller's own audio output can also be muted. WinMac never changes the Mac’s default output.

See [all live controls](tuning.md#dualsense-page), [launch defaults](tuning.md#dualsense-launch-defaults)
and [diagnostics](macos.md#dualsense-diagnostics).
