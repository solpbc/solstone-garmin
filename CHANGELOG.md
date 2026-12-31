# Changelog

all notable changes to `solstone-garmin` are documented in this file.

## [Unreleased]

### Changed

- the app's main screen now shows two controls, each beside the button that does the same thing. the start button starts a session and the back button stops it, with one press or one tap; pressing start twice no longer stops it, and back no longer opens details during a session.
- touch now stays on during a session. if the screen has dimmed, the first tap or press only wakes it.
- to lock the touchscreen during a session, press start again or tap `lock`. while it's locked, press back once to unlock and again to stop the session. the start button shows details.
- when the microphone won't start, the watch now says `microphone unavailable` and suggests trying again before reinstalling.
- the app icon on your watch now shows the sun with an open center, so your watch's own background shows through the ring.

### Fixed

- if the watch app closed at the wrong moment, or couldn't read its place in the audio waiting for your phone, a new session could overwrite clips your phone didn't have yet. the watch now finds its place again from the clips themselves, and won't start a new session until it can.
- when a session stopped, was interrupted, or ended because you closed the app, the last moment of sound could be lost or end up at the start of the next clip. sound already on your watch now stays with the clip it belongs to.
- stopping a session could leave its last clip unfinished on your phone until you started another one. the last clip now finishes when you stop.
- on the details screen, long labels and values such as `under a minute` and `couldn't check` could clip at the screen edges, and long headings on round watches could clip near the top; rows now stack onto two lines and headings wrap to fit.
- on round watches, longer recovery notes on the details screen could drop their last words; the full note now fits on the round watch sizes tested in Garmin's simulator.
- the `open on your phone` button no longer appears when the app is opened in a way Garmin closes after about 2 minutes, when the microphone is unavailable, or while your phone is disconnected in Garmin Connect.
- while a session is starting or stopping, the details screen now shows `starting` or `stopping` instead of `ready`, and shows `watch storage is full` if storage fills during a session.
- when you open solstone right after installing from the Connect IQ Store, it now says it was opened after install and closes after about 2 minutes, instead of saying it was opened from a glance or a watch face.
- when watch storage is full and the top control reads `details`, pressing start now opens details instead of trying to start a new session.
- if you changed phones, or reinstalled the solstone app on your phone, while your watch still had audio to send, your phone couldn't always tell which audio was still on your watch. some could be lost, or new clips could stay on the watch until it was full. now the watch tells your phone where to start. this needs the latest solstone app on your phone.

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
