# Changelog

All notable changes are documented here. The format loosely follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions are SemVer. Each bullet is one line, because a version's section becomes the description of its GitHub release, where line breaks show.

The GitHub releases of 1.0.0 to 1.2.2 were removed; their headings link to the source each was built from.

## [Unreleased]

## [1.3.0] - 2026-12-02

### Added

- **Speed, pace and distance in the watch's units.** The screen shows mph, /mi and mi when the watch is set to statute units. The limits in the settings and the recorded developer fields stay metric.
- **A stopped belt is noticed on consoles that keep sending the last speed.** When the console's elapsed time was counting and then stands still for 3 s, the belt is treated as stopped: no time or distance is added and nothing is sent.
- **`BLE busy` when the watch has no free Bluetooth connection.** Other Connect IQ fields share the watch's connections; a pairing that fails for that reason is now named, and tried again.
- **A device that rejects the pairing is skipped at once** instead of after the connect timeout, and a guessed device is not tried again.

### Changed

- **A `%` in step notes is an incline only when it says so or stands alone.** `1% incline`, `grade 2%` and `incline: 3 %` always count. A bare `%` counts when no word follows it and it is 15 or less (`12 km/h, 1%`). `80% effort`, `HR under 35% HRR` and `70% of max` are ignored, so `1% easy` no longer sets an incline: write `1% incline`.
- **The "Big number" options are called Speed and Pace**, without a unit.
- **GitHub releases describe themselves.** A release's description is now its section of this file, followed by the install hint and GitHub's list of changes.

### Fixed

- **A console Stop could be undone.** While the belt slowed down after Stop, a new workout step (or Resume on the watch) sent the next speed, and a console that refused it got an FTMS start on top. Nothing is sent now until the belt is restarted from the console.
- **Lap fields added up across workout steps.** The per-lap distance, speed, climb and incline now start again at every workout step, not only at a manual or automatic lap.
- **`80% effort, 5% incline` gave no incline**, because only the first `%` in a note was read. Every one is looked at now.
- **`Rep 2-12 km/h` was read as the range 2-12 (7 km/h)** and `2%-12 km/h` as a negative speed. A dash before a speed is punctuation unless it reads like a range (`12-13 km/h` is still 12.5).
- **Control switched on during an activity waited 4 s per command**, because the Control Point responses were only asked for when the link was set up.
- **A distance counter that never moves gave 0 km.** After 30 m on the belt without a change (2 m of climb for the elevation counter) the field works distance and climb out from the speed and incline for the rest of the activity.
- **Distance run during a long link dropout was lost** when it was more than 1000 m. It now counts, with its time.

## [1.2.2] - 2026-11-16

### Added

- **The version is part of the field's name** (`FTMS Treadmill 1.2.2`), so a sideloaded build can be told apart from the one it replaces.

## [1.2.1] - 2026-11-16

### Fixed

- **A range in step notes is read as its middle:** `12-13 km/h` is 12.5, `5-7%` is 6.
- **A slow console found by its name gets a second try** before it is skipped.
- **Control Point responses are still waited for after one goes missing**; only two in a row switch to not waiting.
- **The scan restarts even while weak treadmills are listed**, so devices no longer heard drop out.
- **A failed notification set-up is retried**, and the field says `Notify failed` when it gives up.
- **A treadmill that refuses the connection is given up on sooner.**
- **A refusal is shown only for the step it belongs to.**
- **Blind probes are left out of the `Found` count.**

## [1.2.0] - 2026-11-13

### Added

- **Consoles that only name themselves in the scan response are found.** Garmin watches never see that part of a Bluetooth announcement, so after 10 s the field connects to the strongest nearby devices one by one and keeps the first that is a treadmill (`Checking -58`).

## [1.1.0] - 2026-11-12

### Added

- **Treadmills that hide FTMS in their advertising are found**: the service data and the raw advertising bytes are checked too, and treadmill-like names are tried when nothing advertises FTMS.

## [1.0.0] - 2026-11-12

- First release: shows a Bluetooth FTMS treadmill's speed, incline and distance, records them in the activity as developer fields, and sets speed and incline from the steps of a Garmin workout.

[Unreleased]: https://github.com/mladimatija/garmin-treadmill-ftms-field/compare/v1.3.0...HEAD
[1.3.0]: https://github.com/mladimatija/garmin-treadmill-ftms-field/releases/tag/v1.3.0
[1.2.2]: https://github.com/mladimatija/garmin-treadmill-ftms-field/tree/f911800
[1.2.1]: https://github.com/mladimatija/garmin-treadmill-ftms-field/tree/9ea5e09
[1.2.0]: https://github.com/mladimatija/garmin-treadmill-ftms-field/tree/07665a5
[1.1.0]: https://github.com/mladimatija/garmin-treadmill-ftms-field/tree/7df59ab
[1.0.0]: https://github.com/mladimatija/garmin-treadmill-ftms-field/tree/b7f948f
