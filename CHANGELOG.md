# Changelog

all notable changes to `solstone-garmin` are documented in this file.

## [Unreleased]

## [1.2.2] - 2026-12-14

### Fixed

- if the microphone fell behind during a five-minute window, that clip could still be saved as a full five minutes; short clips are now labeled with their shorter length.

## [1.2.1] - 2026-12-11

### Fixed

- on round watches, longer notes on the details screen during a running session could lose their last words; the full note now fits.

## [1.2] - 2026-12-09

### Fixed

- long voice sessions could stop unexpectedly on some watches; audio now stays continuous instead of restarting every few minutes.
- watch storage cleanup no longer interrupts Bluetooth delivery to your phone.
- when the microphone keeps slowing down, the session stops cleanly with a notice instead of retrying in a loop.

## [1.1] - 2026-12-05

### Changed

- watch recovery notes now tell you to open the solstone app on your phone, and the details screen now says that audio moves from your watch to the solstone app on your phone and into your journal.

### Fixed

- background transfers wait until you close the watch app instead of waking alongside an active voice session.
- microphone slowdowns are caught and shown on the app's screen, and shortened clips report their estimated audio length instead of elapsed time.

## [1.0] - 2026-11-30

### Added

- initial Connect IQ release of the solstone app for supported Garmin watches with a built-in microphone; works with the solstone app on android, with iphone companion support in progress.
- the app's main screen shows the sun's path across the day behind one control, with a short note only when something needs you. one press down shows the session's time, the audio waiting on your watch, and the next step.
- voice sessions you start from the watch's apps menu or a button shortcut, built to move over Bluetooth through Garmin Connect and the solstone app on your phone into your journal.
- over half an hour of on-watch voice storage when your phone is out of reach; the session stops when storage fills without overwriting audio that has not reached your phone yet, and waiting audio moves oldest first in the background after you close the watch app.
