# Loop for iOS

<img src="/Documentation/AppIcon.png?raw=true" alt="Loop app icon" width="128">

[![Join the chat at https://loop.zulipchat.com](https://img.shields.io/badge/zulip-join_chat-brightgreen.svg)](https://loop.zulipchat.com)

Loop is an open-source automated insulin delivery app for iPhone and Apple Watch. It reads glucose from a continuous glucose monitor (CGM), forecasts glucose from insulin, carbs and recent trends, and adjusts delivery on a compatible insulin pump. It is a stone resting on the boulders of work done by many others.

Loop is built on [LoopKit](https://github.com/LoopKit/LoopKit), a set of frameworks for data storage, retrieval and calculation. Pump and CGM support comes from separate plugins, and the app is built from [LoopWorkspace](https://github.com/LoopKit/LoopWorkspace).

Please understand that this project:
- Is highly experimental
- Is not approved for therapy

<a href="/Documentation/Screenshots/Phone%20Home.png"><img src="/Documentation/Screenshots/Phone%20Home.png?raw=true" alt="Status screen with glucose, active insulin, insulin delivery and active carbs charts" width="170"></a>
<a href="/Documentation/Screenshots/Phone%20Carb%20Entry.png"><img src="/Documentation/Screenshots/Phone%20Carb%20Entry.png?raw=true" alt="Carb entry with food type and absorption time" width="170"></a>
<a href="/Documentation/Screenshots/Phone%20Bolus.png"><img src="/Documentation/Screenshots/Phone%20Bolus.png?raw=true" alt="Meal bolus screen with a recommended bolus" width="170"></a>

<a href="/Documentation/Screenshots/Phone%20Presets.png"><img src="/Documentation/Screenshots/Phone%20Presets.png?raw=true" alt="Custom presets" width="170"></a>
<a href="/Documentation/Screenshots/Phone%20Live%20Activity.jpg"><img src="/Documentation/Screenshots/Phone%20Live%20Activity.jpg?raw=true" alt="Live Activity on the Lock Screen" width="170"></a>
<a href="/Documentation/Screenshots/Phone%20Add%20CGM.png"><img src="/Documentation/Screenshots/Phone%20Add%20CGM.png?raw=true" alt="Choosing a CGM" width="170"></a>

<a href="/Documentation/Screenshots/Watch%20Home.png"><img src="/Documentation/Screenshots/Watch%20Home.png?raw=true" alt="Apple Watch app with glucose and actions" width="141"></a>
<a href="/Documentation/Screenshots/Watch%20Carb%20Entry.png"><img src="/Documentation/Screenshots/Watch%20Carb%20Entry.png?raw=true" alt="Carb entry on Apple Watch" width="141"></a>
<a href="/Documentation/Screenshots/Watch%20Bolus.png"><img src="/Documentation/Screenshots/Watch%20Bolus.png?raw=true" alt="Bolus on Apple Watch" width="141"></a>

<sub>Screenshots are from the iOS Simulator with simulated CGM and pump data.</sub>

# Features

- **Automated insulin delivery.** Loop forecasts glucose several hours ahead and adjusts delivery with each new glucose reading, using either temporary basal rates or automatic boluses.
- **Meal and correction boluses** with a recommended amount and a forecast of where glucose is heading. Carb entries can include food type, absorption time and saved favorite foods.
- **Pre-meal targets and custom presets** that temporarily adjust overall insulin needs and the correction range, for exercise, illness or other situations. Presets can run for a set time or indefinitely, and can be scheduled to start later.
- **Live Activity** on the Lock Screen, in the Dynamic Island and on CarPlay.
- **Apple Watch app** with glucose and forecast, carb entry, bolus, pre-meal targets and presets.
- **Alerts** for glucose and device conditions, with critical alerts that sound even when the phone is silenced, and an option to temporarily mute alerts.
- **Algorithm experiments**: optional Glucose Based Partial Application and Integral Retrospective Correction.
- **Data sharing** with Apple Health, and upload to Nightscout and Tidepool through optional services.

# Supported devices

- **Pumps:** Omnipod 5, Omnipod DASH and Omnipod Classic (Eros, with RileyLink); older Medtronic pumps (with RileyLink); Medtrum Nano (200U and 300U).
- **CGMs:** Dexcom G5, G6, ONE, G7 and ONE+; FreeStyle Libre 1 and 2 (through MiaoMiao or Bubble transmitters, or EU Libre 2 directly); Eversense E3 and 365; and readings from Dexcom Share or Nightscout.

See [Loop Docs](https://loopkit.github.io/loopdocs/) for the exact models and requirements.

# AI Server Sync Fork (`feat/aiserver-sync`)

This branch extends Loop with **AI Server relay integration** while preserving full compatibility with upstream Loop pump and CGM plugins (including Omnipod DASH/Eros, Medtrum Nano, Dana, and Minimed):

- **Relay Status Reporting**: Periodically uploads glucose, trend, IOB, COB, loop mode, pump connection state, and active therapy profile snapshots to the AI Server relay.
- **Remote Command Execution & Receipts**: Polls pending commands from the relay (`BOLUS`, `CARBS`, `BASAL`, `EXTENDED`, `LOOP`, `TEMPTARGET`, `BG`, `PROFILE_SYNC`, `PROFILE_UPDATE`), executes them through Loop's safety limits, and posts execution receipts back.
- **Bidirectional Therapy Profile Sync**: Reports canonical `mg/dL` therapy profiles (basal, ISF, CR, target ranges, DIA, max bolus/basal, suspend threshold) and applies validated `PROFILE_UPDATE` patches directly to Loop therapy settings.
- **APNs Background Wakeups**: Supports silent push wakeups from the relay server when the iPhone is locked or Loop is in the background.
- **Optional Nightscout API Secret**: Paired with forked `NightscoutRemoteCGM` and `NightscoutService` submodules to allow connecting to read-only/open Nightscout instances without an API secret.

## Building & Deploying

Do not build this repository standalone. Always build through the companion workspace repository on the **`feat/aiserver-sync`** branch, which automatically pulls all required submodules:

```bash
git clone -b feat/aiserver-sync --recurse-submodules https://github.com/LiChengxi666/LoopWorkspace.git
```

See the full Mac/Xcode and GitHub Actions (TestFlight) deployment guide in [LiChengxi666/LoopWorkspace README](https://github.com/LiChengxi666/LoopWorkspace/blob/feat/aiserver-sync/README.md).

# Documentation

Please visit the [Loop Docs](https://loopkit.github.io/loopdocs/) for installation, algorithm, and other details. Loop is built from [LoopWorkspace](https://github.com/LoopKit/LoopWorkspace), in a web browser with GitHub Actions or on a Mac with Xcode.

For FAQs, how to contribute to open source aspects of Loop and other tips, refer to the [Wiki](https://github.com/LoopKit/Loop/wiki).

Questions and discussion are welcome on [Loop Zulip](https://loop.zulipchat.com).

# License and Code of Conduct

Please read the [LICENSE](/LICENSE.md) and [CODE_OF_CONDUCT](/CODE_OF_CONDUCT.md)
