# Andarium

Andarium is the iOS application that runs one Android (LineageOS 24, Android
17) guest on the Darwin runtime. Android ships inside the app; what the user
creates, sizes and erases is the guest. [Kernarium](../Kernarium/README.md)
stays the developer application for Linux guests and for Android bundles.
Andarium also runs on an Apple silicon Mac in Designed for iPad mode, whose
minimum is macOS 27.0 (`LSMinimumSystemVersion`; the iOS minimum alone would
map to macOS 26.0), and it
builds for the iOS Simulator, where the guest renders on the CPU for UI tests
([`graphics.md`](../docs/graphics.md#ios-simulator-software-renderer)).

## Ownership

```text
Andarium/Shared/      screens and model both targets build
Andarium/Preview/     mock screens, data and launch arguments (Simulator)
Andarium/Live/        the runtime, storage and session of the device app
AndariumCore/         Swift package: the model and the adb client, no UIKit; it
                      re-exports GuestHostCore (../GuestHost/Core)
AndariumTests/        hosted tests of the device app
AndariumUITests/      UI tests of the device app in the Simulator
AndariumPreviewUITests/ UI tests of the Simulator preview
Config/               entitlements, Info.plist, privacy manifest, bridging header,
                      build settings (Andarium.xcconfig)
scripts/              system staging, acknowledgements, screen capture
Andarium.xcodeproj/   JSON project (project.xcproj) and its shared schemes
../GuestHost/Sources  host code shared with Kernarium: the runtime loader, the
                      display and touch view, the shader caches
```

The project file is the JSON format Xcode 27 reads, kept in the canonical form
`xcrun xcprojformatter --update Andarium/Andarium.xcodeproj` produces: format
after every hand edit. Every configuration takes its base settings from
`Config/Andarium.xcconfig`, which includes
`../GuestHost/Config/Signing.xcconfig` and sets what decides
[Send feedback](#send-feedback) and
[Follow developer on X](#follow-developer-on-x); the
signer's team is only in the ignored `Signing.local.xcconfig` beside the
signing file ([`GuestHost/README.md`](../GuestHost/README.md#signing)), so the
project names no team.

## Targets

`Andarium` is the device application (iPhone and iPad, and an Apple silicon
Mac in Designed for iPad mode). It embeds the Android runtime frameworks and
carries the system image. The guest runs while Andarium is in the foreground
and is paused when it leaves, except while Android's own media plays on an image
that passes it through, and while a Picture in Picture window shows it
([Background](#runtime)). It runs one scene
and one guest per process, and needs the increased memory limit entitlement,
which also gives it the large address space; extended virtual addressing is
optional (`Config/Andarium.entitlements` requests both). The model
and the runtime belong to the process (`AndariumProcess`), so a scene that
connects again shows the same ones.

`AndariumUITests` is the UI-test target of `Andarium`, in the scheme's test
action. It is never part of the application.

`AndariumPreview` is a Simulator-only target built from `Shared` and `Preview`
with mock data. It embeds no runtime and boots nothing. Its launch arguments
(`-screen <name>` and the others in `Preview/AppEntry.swift`) open any screen
or state directly, and `scripts/capture-screens.py` (`--help`) captures them:

```sh
xcodebuild -project Andarium/Andarium.xcodeproj -scheme AndariumPreview \
    -destination 'platform=iOS Simulator,name=iPad Pro 11-inch (M5)' build
```

`AndariumPreviewUITests` drives the preview through those arguments; the
scheme's `test` action runs it.

## Devices

The guest is drawn with Metal 4, which the A14 and later chips have. No
capability key names the chip, so `UIRequiredDeviceCapabilities` names `metal`
and the application asks the GPU for the Metal 4 family at launch
(`HostDevice.runsGuestGraphics`), refusing to start a guest without it; the
Simulator draws on the CPU and always passes. iPhone and iPad are supported,
and so is an Apple silicon Mac in Designed for iPad mode: every configuration
sets `SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD` to YES, which gives Xcode its Mac
destination and adds nothing to the built application.
`ITSAppUsesNonExemptEncryption` is NO in `Config/Info.plist`.

The iPhone interface is portrait-only and the guest owns its rotation:
Android turns its own display and the sensor axes stay fixed. A guest whose
image has a device-orientation sensor (the boot request's `orientation` host
feature, [Kernarium](../Kernarium/README.md#automation-runs)) follows the
device's orientation as iOS reports it, which already includes the person's
Portrait Orientation Lock: while a session is in front the application
observes `UIDevice` (`DeviceOrientationObserver`) and sends the orientation
over the motion connection (`MotionOrientation.swift`), which Android treats as
a rotation proposal that its own policy still decides on. That is the display's
own behaviour and uses no accelerometer or gyroscope reading, which are the
guest's separately ([Runtime](#runtime), Motion). A guest whose image has no
such sensor judges the accelerometer as before. On iPad
the interface turns with the device in a session as it does at Home, full screen
or in a window, and the host drives the guest: it is held at display rotation
zero, its display follows the scene, and the sensor axes follow the scene's
interface orientation (`MotionMount`, `SessionOrientationPolicy`). An
application that asks for one fixed orientation is letterboxed in the other
one, as in a window. The guest's own rotation preferences are restored when
the host stops driving it. The display keeps the last frame's proportions
while it turns, until Android draws the new layout.

A folding iPhone (iPhone Duo) has two displays. Its cover is an iPhone's, and
its inner display turns with the device as an iPad's does, the host driving the
guest. The layout follows the display the system lights, which the scene's root
reads from the hinge and the view's reserved regions (`FoldSceneReader`) and
`AndariumCore/FoldLayout.swift` decides as pure functions; a device that
reports no hinge keeps every layout it has. Only the inner display bent at the
fold is placed around the hinge (`FoldPose.spreads`): flat, upright or turned,
every screen is laid out as on an iPad of the same size and shape.

- **Cover.** The guest is an iPhone's width beside the strip the camera keeps,
  which holds the side keys as an always-open column and the statistics. Under
  Whole screen the keys are the closed, expanding keys of an iPhone on the
  display's own edge below the camera from the start of a run, with the strip
  holding only their handle until the guest takes the camera's column too (once
  Android has been told the camera), and the statistics and notices hang from
  the safe area's top: no column sits over Android's content. The column
  returns only once an exchange with Android has failed, until one is answered.
- **Inner display, upright.** The guest is one display across both halves, so
  moving the hinge never resizes Android, and the side keys stay on its edge.
  Bent, the statistics and notices hang from the trailing half and Andarium's
  own pieces never sit on the fold; flat, they hang from the top of the display.
- **Inner display, turned.** Flat, the guest fills the display, with the keys
  on its edge and the statistics and notices at its top. Bent, the device
  stands like a laptop: the guest is the upper half and the lower half is a
  deck with the keys in one row and the statistics and notices above them.
- **Screen area.** Home's "Screen area" ([below](#the-screen-area)) applies on
  both displays: the cover is a display with a housing, the inner display one
  without. The guest takes the strip the home indicator keeps at the foot of
  the display (`FoldReading.sessionGuestArea`) where the session defers the
  bottom edge's system gesture (`SessionGestureDeferral`): a first swipe from
  the bottom then reaches Android, and the indicator is drawn over it. On the
  inner display, held upright, flat or bent, and turned flat, the guest is the
  whole display; on the cover it is the display's full height beside the
  camera's column, and takes the column too only under "Whole screen", once
  Android has been told the camera. Standing, the guest is the upper half,
  which does not reach the bottom edge, and the choice changes nothing.
  Recovery, and a scene that does not fill its screen, defer nothing, so the
  guest stays above the strip there. The closed side keys and the deck stay
  in the safe area (`SessionPlan.controls`), and the statistics and the notices
  hang from its top, below the housing under Whole screen
  ([below](#the-screen-area)).
  The cover's column is beside the guest, in the strip, under Safe area and
  Extend to bottom, and under Whole screen only after a failed exchange; the
  keys are the closed ones through a boot, a fold, Android's answer and a fall
  back, and the session keeps whether they are open through every change of
  form.
- **Other screens.** Bent, Home is one page each side of the fold; flat it is
  Home as on an iPad, one scrolling list with Start at the foot of the screen.
  Flat, Welcome, the boot, the busy, low-space and end cards, and the cards
  inside a sheet (the system's) are laid out as on a display with no hinge,
  centred in the safe area as the Start bar and the system's alerts are. While
  the device is bent they keep to the half where the system puts its alerts,
  and the boot of a standing device to the upper half. While bent, Welcome
  and the end screen scroll when taller than their half. System alerts stay
  where iOS puts them, inside the device's own safe area. A sheet turned and
  bent rises to a little below the fold (Send feedback's stays full height); a
  sheet keeps the placement it opened
  with, and what has been typed in it, until it closes, whatever the hinge or
  the turn does meanwhile.
  On the cover the file browser's Import is a round button in the toolbar's
  column beside the camera, between More and Done, and the bar keeps Export.

### The screen area

Home's "Screen area" (`ScreenAreaRow`, in the Virtual machine group after
Resolution) is on every device that has a sensor housing, a home indicator's
strip or rounded corners to gain from, whether or not the installed release
carries the display edges helper (the Android release's
`android.display_edges`, which the [Android README](../android/lineage-24/README.md)
owns), and not on a Mac, a Vision Pro or a phone with a home button. The row
states the choice the display will get, and Change opens a list of the
display's choices, each with a picture and a line (`ScreenAreaSheet`). The
guest's display is sized when Android starts, so a change applies at the next
start, as Resolution's does.

- **Safe area** keeps Android clear of the housing, the corners and the strip.
  Android is told nothing, or `off` with the helper.
- **Extend to bottom** carries the safe area down to the window's bottom edge
  and keeps every other inset, so that Android's status bar stays below the
  housing and its keys sit above the strip's indicator. With the helper Android
  is told the strip (a band 0.4 of the guest's width, the guest's whole width
  beside the cover's camera) and the corners the guest meets, never a housing or
  a top piece.
- **Whole screen** takes every edge, and Android is told what the screen does
  not show so that its status bar, navigation bar and apps keep clear of it:
  the housing, the strip, and the corners' radii and padding, in the guest's own
  pixels at rotation 0. It needs the helper on a display with a housing (an
  island or notch iPhone, the folding phone's cover), where the list dims it
  without. A display without a housing (an iPad, the folding phone's inner
  display) lists two choices, and its whole screen is Extend to bottom's area;
  an iPad window keeps the guest in its safe area and is told the window's
  corners. It is the default. While the guest has the whole display, in a
  normal run (Android told, the bottom edge deferred), the session's statistics
  capsule hangs centred below the housing, a fixed gap under its bottom edge,
  and the notices below it follow it (`HudPlacement`, `WholeScreenLayout.hud`,
  `SessionPlan.hud` on the cover). Every other state keeps the placement of its
  pose, as does a window held sideways and a housing that is not over the safe
  area (the cover's camera, in the strip beside it): the statistics and the
  notices hang from the safe area's top, or from the half or the deck of a
  folding display, and the cover's statistics are in its strip until Android is
  told the camera. The side keys stay where they are.

One value is stored for every display (`ScreenAreaPreference`,
`andarium.screenArea`: `safeArea`, `bottom` or `whole`; `whole` by default), and
what a display makes of it is `ScreenArea.inForce`: the option the guest runs
with, which rewrites nothing, so that a stored `whole` returns to Whole screen
when the release gains the helper. A display that shows only two choices shows
a stored `bottom` as Whole screen, and Save writes only when the ticked row
changed. An earlier install's switch (`andarium.wholeInnerDisplay`) is carried
over once at a person's launch, and a harness launch starts with the default
and keeps nothing.

The rules are `AndariumCore`'s pure functions and value types, and the app only
reads and runs them:

- **Readings** are public APIs only: the safe area, the reserved regions (iOS
  27.1 and later), a corner probe the size of the window, the scene's coverage
  of its screen, and a table by model for the housing, which has no API
  (`ScreenSceneReader`, `GuestEdges`, `HousingTable`). A model the table lacks
  has its island estimated from the reserved band, or keeps its top inset.
  `HousingTableDriftTests` is an opt-in check on a Mac with the Simulator: it
  regenerates the notch rows from the device types' masks, requires a row for
  each island model they list, and checks the running Simulator's own island
  row, so one run checks the island of the model it runs on.
- **One exchange at a time** (`EdgesLink`, run by `EdgesRuntime`). The state is
  one value per guest boot, and the application only runs the exchanges it
  hands out. Nothing is sent before Android has finished booting. A trigger
  (Android's boot finishing, a return to the foreground, a settled change of what
  the scene needs or of the window's size) states the whole shape the scene
  needs: one adb shell that checks the user, writes the key and waits for the
  helper's answer, in 30 s at most, with an id of its own (`EdgesProtocol`,
  `EdgesShell`). A trigger while one runs asks for exactly one follow-up, sent
  when it ends, or after the quiet period while a settle is pending; a change
  of the scene that leaves the exchange stating another shape or window is such
  a trigger at once, not at the settle, so its answer raises nothing. The
  exchange is looked at when the change is reported, in the next turn once the
  model has it, and just before its answer is judged. An answer counts only with
  the boot and the id of the exchange in flight, and is read as bytes: one ASCII
  line and its line ending. A start (a launch, a restart in the process, the
  end of a run) cancels the exchange that runs, and what it brings back is
  ignored. Once init's record of accepting a power-off or restart (`Clear action
  queue and start shutdown trigger`, a whole console line) appears, nothing more
  is sent in that boot, a reply to the exchange in flight changes nothing, what
  the boot came to and what Android holds stand, and the display's rotation is
  not set either; a request init refuses is no such record. A boot that Android
  completes again after it starts clean, as a new boot does. A start of a
  release that names
  `edges` among its boot options tells Android the shape at its boot
  (`androidboot.kernarium.edges=`,
  `EdgesBootValue`, for the guest display's own size): the link then holds the
  shape from the start, the first exchange after boot is its check and its
  repair, and a restart in place begins with what Android held, for the
  display's size once any resize has ended. Only a normal start of a release
  with the helper whose scene needs a shape, on a display the window fills (not
  an iPad window), tells it; Recovery, reached by a start or by a restart in
  place, is told none and stands in the safe area. A start at launch (the
  automated one, a request to open an Android app) waits for the scene's first
  reading, for 0.5 s at most, and past that starts as a release without the
  option does. On a folding iPhone (`FoldingModels`) it waits for the hinge's
  first report and a settled reading too, for 1.5 s at most in all, and past
  that is made from the reading it has. A boot that told a shape leaves a file from just before the
  guest runs until that boot completes in Android, or the guest is erased, or
  its memory is refused: while it is there, whatever ended the boot (a crash
  that needs a relaunch, the person's stop, a power-off, a Recovery), the next
  start that would tell a shape tells none, once, and removes it. A boot that
  told nothing leaves the file of an earlier boot as it is, and so does a
  Recovery, except the one that a restart after a completed boot armed the file
  for. The scene is read again once it has stopped changing for 300 ms, and
  while its readings disagree nothing is needed. What Android holds is what its
  last answer confirmed; a failure, a need that neither it nor the exchange in
  flight covers (at the trigger, and once Android is up at the scene's change
  itself, for another display too, whether or not an exchange runs), and a
  start forget it, so that Whole screen, once dropped, is
  not raised again before an answer to a check sent after the trigger. An
  answer that a later trigger overtook moves it to the shape confirmed while
  something is held, so that a grant the new shape still covers stands. A
  release without the helper is asked nothing.
- **What the guest takes** (`EdgesAreaRule`) follows from the option, the
  helper, whether Extend to bottom's area is the safe area, and what the boot's
  exchanges have come to. Safe area takes the safe area. Extend to bottom takes
  its area from the first outcome, an answer or a failure, on, from the start
  of a boot that was told the shape, and from the start without the helper.
  Whole screen takes the whole screen only while Android holds, and any
  exchange in flight carries, a shape that covers what the scene needs now (a
  boot that was told the shape holds it from the start); while Android holds
  another shape it takes Extend to bottom's area, and before the first answer
  of a boot that was not told, and after a failure, the safe area.
  The area follows the answer, so that a fold, a turn or a change of the
  window's size changes it as Android is told; the application keeps no frame
  of the old size.
- **The notice** (`EdgesNoticeBanner`, `EdgesNotice.Kind`) says that Android was
  not told what the guest takes, after a failed exchange: "Android kept to the
  safe area" under "Whole screen", and "Android may be partly covered" under
  "Extend to bottom" where the area stands below the safe area. The person's
  dismissal holds for that boot of Android only: a restart in place that fails
  again shows it again. A release without the helper never shows one.

The guest is resized only where its shape changes: between the cover and the
inner display, between standing and the other turned poses, and where it takes
or leaves the home indicator's strip (a run that stops deferring the bottom
edge; the switch changes only on Home, between runs). It is resized through
the display's ordinary resize, not animated. Telling Android where the crease
is is not done.

While the guest's display is shown (the boot and the run) everything behind it
is black, in the light appearance too: the scene's root view and its window
carry it, so the area outside the safe area stays black through a rotation or
a window resize. Home and sheets follow the system appearance
(`AndariumHostingController`).

## Build

The [sideload workflow](../.github/workflows/build-andarium-ipa.yml) produces
an unsigned device IPA for re-signing. It rebuilds the AOT artifact on Linux,
refreshes its notices in the runner checkout and uses an ordinary Release
build. The archive acceptance descriptors remain unchanged.

On Xcode 26 the workflow derives a device-only `project.pbxproj` from the
JSON project for the shared Andarium scheme. The app uses the iOS 26 paths
for media and sensors and omits iOS 27 fold and Shortcuts integration.

Packaging the Android runtime alone, and staging the system from the accepted
release, need no Linux runtime build:

```sh
cmake --preset kernarium-ios-device-android
cmake --build --preset kernarium-ios-device-android
Kernarium/scripts/package-ios-frameworks.sh --runtimes android
Andarium/scripts/stage-system-image.py
xcodebuild -project Andarium/Andarium.xcodeproj -scheme Andarium \
    -destination 'generic/platform=iOS' build
```

The frameworks go to `.build/kernarium-xcframeworks`, which Kernarium shares,
so package the runtime a build needs just before it. A runtime that links the
ahead-of-time framework is packaged with `UmlArm64Aot.xcframework`: the
Simulator runtime takes the accepted AOT artifact, and the device runtime
takes it only when `accepted-aot.env` accepts it for archives (a device build
that measures it names an artifact, `-DUML_AOT_ARTIFACT=DIR`, when it
configures the runtime). The staging script checks
the accepted release against its manifest and layout and stages the system
disk, partition layout, kernel command line and manifest into
`.build/andarium-system`, which the application bundles as it stands. A release
that carries Magisk root files (a `root/` directory and the manifest's `root`
record) has them verified by this checkout's `verify-magisk-boot.py`, first at
the source and again on the staged copy, and staged with the rest; a `root/`
with no record is refused.
A developer build can stage an unsigned proof image instead
(`stage-system-image.py --release DIR --unsigned-proof`), whose manifest stays
a proof's, completed from the tracked image line and the accepted Android
kernel, and which a Release archive refuses. A proof image runs with its own
private AOT artifact, the one `tools/aot/release_artifact.py build --release
DIR` makes from the proof as built, or from the staged directory: a proof
that commits to its disk (`producer.system_disk_sha256`) is staged with the
digest of the proof as built, recorded only after the staged copy of the disk
was hashed and verified (`proof_staging.staged_disk_sha256`), and its launch
accepts either manifest digest; a directory staged without that record is
named by its own manifest alone, and one whose recorded disk digest the layout
contradicts (`guest/` refreshed with another disk) is named by nothing, so no
artifact matches it.
`--aot-artifact DIR` compares the artifact, its blob's own header included,
with the staged release before anything is staged and refuses another's, and
an artifact that does not match is reported at the start (`Darwin AOT: not
entered:`). The
application starts it only on a fresh or isolated guest instance
(`ANDARIUM_GUEST_INSTANCE`): a guest with data of another system cannot start
until it is erased, and nor can a guest made from a proof start another system.

The `AndariumTests` bundle runs hosted in the application on an iPad, in the
iOS Simulator or, as an iPad app, on an Apple silicon Mac (whose derived data
must be outside the temporary directories,
[`docs/testing.md`](../docs/testing.md#apple-builds-and-kernarium)). For the Simulator,
package its slices first (below), then:

```sh
xcodebuild test -project Andarium/Andarium.xcodeproj -scheme Andarium \
    -destination 'platform=iOS Simulator,name=iPad Pro 11-inch (M5)' \
    -only-testing:AndariumTests
```

The scheme's test action asks the Simulator's runtime for its null audio
output, so the run makes no sound on the Mac
([`docs/testing.md`](../docs/testing.md#apple-builds-and-kernarium)).

The `Andarium` scheme also builds for the Simulator with the software
renderer: build the `kernarium-ios-simulator-android` runtime preset, package
it with `package-ios-frameworks.sh --sdk simulator --runtimes android` and
build for a concrete Simulator
([`docs/testing.md`](../docs/testing.md#apple-builds-and-kernarium) has the
destination rules).

### Configurations

The project has Debug and Release. Release is the distributed build; it reads
the automation environment and prints the console lines the iPad harness
reads, as Debug does. A launch that sets no `ANDARIUM_` or
`KERNARIUM_` name uses none of that.

- The launch environment (`Live/LaunchEnvironment.swift`), the harness's
  console lines (`Shared/ConsoleReport.swift`), the launch's deferred work
  (create, erase, start), the isolated guest instance and the UI tests' probes
  are in both configurations.
- The JIT's status and policy (`Shared/Jit.swift`), its row
  (`Shared/JitStatusRow.swift`) and debugger side (`Live/JitDebugger.swift`)
  are in the application and not in AndariumCore.
- The document picker of Install APK, of the file browser's Import and of
  Send feedback's Files is the one in copy mode
  (`Shared/CopyDocumentPicker.swift`): it moves each copy at once into a folder
  of its own under `tmp/PickedFiles/` and removes it when the install, import
  or draft that uses it is over (Install anyway and Try Again still find it)
  and at the next launch. A picker that fails shows an alert.
  The build phase "Check document pickers" runs
  [`scripts/check-document-pickers.py`](scripts/check-document-pickers.py) on
  every build: the sources hold no SwiftUI `fileImporter` and no document
  picker made without `asCopy: true` outside that file, and the three call
  sites present the copy-mode picker.
- A launch removes what an ended process staged in the temporary directory
  (`BugReports/`, `GuestFiles/`, `PickedFiles/`) and `Feedback/`, where a draft
  of Send feedback stages its files (`Shared/LegacyFeedbackFolder.swift`; the
  hosted `LaunchSweepTests`). A build without a receiver removes it too, for
  what an older build or one made with a receiver left. The sweep runs once as
  the process starts, before any sheet exists, so it never meets a live draft.
- The scheme's Archive action uses Release, the build offered to Macs as an
  iPad app too. The app icon is `DuskJade` (`Shared/DuskJade.icon`).
- An archive refuses an embedded artifact that is behind the archived commit: a
  build phase of Release runs
  [`scripts/check-embedded-artifacts.py`](../scripts/check-embedded-artifacts.py)
  when the action is install, which an archive and an explicit install of
  Release both run, and an ordinary Release build is not checked.
  The check compares the accepted Android release and kernel descriptors with
  the commit's inputs, and the staged and packaged system and runtime with the
  descriptors, and fails naming the changed paths and commits. The staged and
  packaged system disk must be the one of the accepted release installed below
  `.build/android/releases`, not only the one their own layout names, and the
  Magisk root files and `root` record they carry are the installed release's
  (none when it has none). It also
  refuses a packaged kernel whose Linux banner names a build user or host other
  than the neutral `kernarium@kernarium`. With `--aot` it also checks the AOT
  artifact: an archive embeds `UmlArm64Aot.framework` (made by the packaging
  step when the runtime links it, and embedded only then) only when
  `android/lineage-24/metadata/accepted-aot.env` accepts it for archives, and
  the framework's blob is the accepted one. With `--acknowledgements` it also
  refuses an Acknowledgements list that was not generated from the notices of
  the accepted AOT artifact, or that cannot be compared with them because the
  artifact is not installed ([Acknowledgements](#acknowledgements)), whatever
  the user decides about pending changes. A release that records no input
  trees, a dirty input, or a staged or packaged artifact that is not the
  accepted one (an unsigned proof image included) stops the archive; only the
  user decides to ship pending changes, by naming the release ID in
  `PENDING_INPUTS_DECISION`.
- [Follow developer on X](#follow-developer-on-x) is carried by Release when
  the handle is in the ignored `Config/Developer.local.xcconfig` and the logo
  in the ignored `Config/Local/`. The same build phase runs
  [`scripts/check-release-archive.py`](scripts/check-release-archive.py), which
  refuses a handle that is not a handle of X and the placeholder of
  `Developer.local.xcconfig.example` in any letter case (no handle is no link);
  a Send feedback receiver the mail cannot go to, the example receiver of
  `Feedback.local.xcconfig.example` and any receiver at a domain RFC 2606 or
  RFC 6761 reserves (example.com, .org and .net; the .example, .invalid,
  .localhost and .test top-level domains) in any letter case (no receiver is
  no Send feedback); a home, volume or temporary-directory path in the host code of the
  executable or of an embedded framework (the guest's sections are not host
  code); the linker's debug map in an embedded framework; a test bundle or the
  frameworks that run tests (XCTest, XCUIAutomation, Swift Testing and the
  SDK's other test frameworks), embedded or only named by a load command; a
  linked test-support library (`AndariumCoreTestSupport`); and the name of a
  setting that only the Simulator's runtimes read (`KERNARIUM_AUDIO_OUTPUT`). It
  refuses an update address the notice cannot read and the example host of
  `Update.local.xcconfig.example` (see [Update notice](#update-notice)).
- [Send feedback](#send-feedback) is carried by Release and Debug alike when
  the receiver is in the ignored `Config/Feedback.local.xcconfig`; an archive
  made without it has none, and its Info is the plain button.
- Bluetooth for the guest ([Bluetooth controller](#runtime)) is compiled into
  both configurations: `BLUETOOTH_CONDITION` in `Config/Andarium.xcconfig` is
  `ANDARIUM_BLUETOOTH`, and every Core Bluetooth file of `Live/` sits under
  that condition. The `Andarium` target carries
  `NSBluetoothAlwaysUsageDescription` in both (the prompt's text, with its
  translations in `InfoPlist.xcstrings`); `AndariumPreview` inherits the
  condition but has no `Live/` code and no usage key. The feature is central
  only, with no background mode, and is not offered unless the launch says so
  (`ANDARIUM_BLUETOOTH_LE=on`); the usage text and the CoreBluetooth load stay in
  every archive. `check-release-archive.py` requires the usage
  text, and a load command for the system's CoreBluetooth (its install name,
  strong or weak) in every slice of the executable the Info.plist names, or of
  its own `<executable>.debug.dylib` where a debug build keeps its code; the
  executable must be there and be a Mach-O whose load commands lie within it.
  It refuses `NSBluetoothPeripheralUsageDescription`, a `UIBackgroundModes`
  entry or a `UIRequiredDeviceCapabilities` entry that names Bluetooth, whether
  the array lists it or the dictionary sets it to true or false.

An archive is made after the steps of [Build](#build), with
`xcodebuild -project Andarium/Andarium.xcodeproj -scheme Andarium archive`.

The privacy manifests of the application (`Config/PrivacyInfo.xcprivacy`) and
of the frameworks (`Kernarium/PrivacyManifests`) declare the required-reason
APIs the binaries use, which `scripts/check-privacy-manifests.py` checks for
the frameworks as they are packaged. The application also reads the system
uptime for its thermal report, which its manifest does not declare.

### Send feedback

Home's toolbar menu and a running session's Settings open a sheet that writes
an email to the developer (`Shared/Feedback/`, the system's Mail composer sends
it). It is compiled in, under the `FEEDBACK_MAIL` condition, exactly when the
build names a receiver: the ignored `Config/Feedback.local.xcconfig` (from
`Feedback.local.xcconfig.example`) sets `FEEDBACK_RECEIVER`, and
`FEEDBACK_ADDRESS` takes it in Debug and Release alike, so a sideload build
made by a maker who names one has the sheet, and a fork or a clone holds none
of it and no address (Info is then the plain button). The address reaches the
build in `Info.plist` alone. Tests and captures state
`FEEDBACK_ADDRESS=feedback@example.com` on the `xcodebuild` line, which wins
over the local file, so none of them carries the maker's receiver;
`AndariumPreview` takes that arrangement only, never the local receiver. Its
logic (`Shared/Feedback/Logic`) is also built, and tested, by AndariumCore's
tests through a symlinked target no product links.
The feature's words are looked up in the `Feedback` string table (zh-Hans,
zh-Hant and ja are in [Languages](#languages)); the mail's subject prefix and
its information block are English whatever the interface language, and the bug
report's overlay text is the app's own.

The sheet's installation picker is optional and Send never waits for it. The
choice is kept on the device (`andarium.feedbackInstallMethod`) until the
neutral row is chosen again, and the information block names it on its second
line, `Installed with: <tool>` or `Installed with: not stated`; a line
`Memory capabilities: <name> <status>, ...` after the free space says whether the
copy has Increased Memory Limit and Extended Virtual Addressing (not applicable
where the limited address space still holds a virtual machine).

Send needs both a problem (the mail's subject) and details (its body); white
space counts as empty, and a file or the start log is neither. Send stays
enabled while one is empty: its tap opens no composer and shows one alert that
names what is missing, and the first empty field takes the focus after OK. With
both written, no bug report attached and one that can be made now, Send asks
first (Create bug report, which stays in the sheet, or Send without bug report),
and the bug report's row leads in to read-only pages inside the sheet's own
navigation (Back, no Done): the file as the mail carries it, its top level as
folders and files (at most sixteen levels of folders: what a deeper path has
beyond them is the file's name), a text as one page that scrolls on with a thumb on the edge (only a band
around it takes a touch, until it is held),
and the screenshot (a PNG, rebuilt from its critical chunks before it is decoded
as a bounded thumbnail; a JPEG is not shown). Nothing is
extracted, and a file that is not text is dimmed and opens nothing. The start
log's row shows its text the same way
(`Shared/Feedback/Logic/SendFeedbackArchive*.swift`, `SendFeedbackReportPages.swift`). Once
the mail is sent, the Feedback sent notice stays over the sheet, which keeps what
was sent and takes no touch; the notice's Done closes both and ends the draft,
and a swipe down or the toolbar's close does nothing meanwhile.

The sheet attaches the bug report, a screenshot, photos and videos from the
photo library, and any number of files from Files, except an Android package
(`.apk`, `.apks`, `.xapk`, `.apkm`, told by the name or the type a provider
gives, never by opening it), which mail services reject: one alert per pick
says so and asks for a download link in the details. The bar has three buttons:
Bug report, Screenshot and Add, a paperclip whose menu offers Photos and Files
(the system's menu, anchored on the button). A file comes from the document
picker in copy mode, as Install APK's does (`Shared/CopyDocumentPicker.swift`,
which the sheet presents): Files hands over a copy in the application's own
temporary folder, and that copy is moved at once into a folder of its own under
`tmp/PickedFiles/`. The row is attached from that copy and not copied again:
the copy goes with its row (one that was refused goes at once), the folder with
the sheet when it closes, and a launch removes what an ended process left. An
original that a provider hands over as it is keeps the access the pick gave
until its row goes, each start stopped once. Send maps the file from where it
is for the composer, so a file of any size is never read into memory. A file
the composer cannot map (its volume refuses mapping) is copied into the sheet's
folder instead, after a free-space check, under the app's progress overlay with
Cancel; a copy that is cancelled or fails leaves nothing. A pick that does not
arrive says what a file that cannot be read says. Cancel ends the whole batch:
what was attached before it
stays, the files that were not yet taken in are not. Send looks at every file
again and maps it before the composer opens: one that is gone or can no longer
be mapped is taken out of the list, and nothing is sent. The mail names
what the app makes itself `bugreport-yyyyMMdd-HHmmss.zip` and
`screenshot-yyyyMMdd-HHmmss.png`: fixed English words and a fixed date (Gregorian,
ASCII digits, the device's time zone) whatever the interface language or the
device's calendar and digits. The mail carries a picked
file's name as written, in any script; only path separators, control
characters (the ones that reverse text among them) and a leading dot are
replaced or removed, and a long name is cut to 100 characters and 200 bytes
with its extension kept; a name another attachment has is numbered. The row
keeps the name as the person knows it. Above 20 MiB in all, files included,
the sheet warns that a mail service may refuse the mail; Send is never
blocked. Nothing about a picked file (name, size, place) is logged or kept
once the sheet closes.

### Follow developer on X

Info has one passive outward link more: Follow developer on X, a row in the
section of Project on GitHub, which opens the developer's profile through the
system (`openURL`: the X app when it is installed, the browser otherwise;
`Shared/FollowX/`). It has no badge, prompt or counter, and nothing is
remembered about a tap. The name X in its text is the service's logo, drawn
inline at the text's size and colour as a template image, and the same logo is
the row's leading icon; VoiceOver reads "Follow developer on X" with the link
trait. The profile and the logo belong to the developer and are tracked nowhere:
the row is compiled in, under the `FOLLOW_X` condition, only in a Release build
whose ignored `Config/Developer.local.xcconfig` (from
`Developer.local.xcconfig.example`) names the handle (`DEVELOPER_X_HANDLE`: a
handle, never an address, as `//` starts an xcconfig comment; the code builds
the address) and whose ignored `Config/Local/` directory holds `x-logo.svg`, a
single-colour vector that `XLogoLocal.xcassets` links to. A build with the
handle and without the logo fails its first build phase, and an archive
refuses a handle that is no handle of X and the example one
(`scripts/check-release-archive.py`). A fork or a Debug
build holds none of it (no row, handle, logo or `FollowX` strings table).
Tests and captures turn the row on in a Debug build with
`FOLLOW_X_HANDLE=example_handle` on the `xcodebuild` line, with a glyph drawn
for them (`XLogoGlyph.xcassets`) in place of the logo; adding
`FOLLOW_X_LOGO_SOURCE=local` takes the logo from `Config/Local/`.
`AndariumPreview` takes the arrangement only, never the local handle. The
handle's shape and the address are in `Shared/FollowX/Logic`, which
AndariumCore's tests build through a symlinked target no product links, and the
words are in the `FollowX` string table.

### Update notice

A sideloaded build tells the person when a newer version exists: Home's first
notice (`Shared/AppUpdateCard.swift`: a title, one line, one button, and a close
button that puts away that build only), a detail the button opens, and Info's
Updates section with the Check for Updates switch (on by default). Which
version exists comes from one AltStore-format file the maker hosts; what is
read, checked and sent is
[GuestHost's Update notice](../GuestHost/README.md#update-notice), whose
`GuestHostCore` model and `GuestHost/Sources/UpdateNoticeViews.swift` the
Kernarium application can use as well. Andarium supplies its name, the moment
and the launch (`Live/AppUpdateLaunch.swift`).

- `sideload/source.json` is that file for Andarium: the AltStore source that
  [the README's sideloading section](../README.md#sideloading) tells people to
  add, served from `main`. It is updated after a release is published, with
  the size and the day of that release's IPA, so it may trail the version the
  project builds; its newest version is never newer than the build, the entry
  for the built build agrees with the project, no entry needs more iOS than the
  project, and every app file and release page is the complete https address
  under the repository the file names (`guest-host-core` reads it with the
  application's own reader).
- The address is compiled in, under the `UPDATE_NOTICE` definition, only in a
  Release build whose ignored `GuestHost/Config/Update.local.xcconfig` (from
  `Update.local.xcconfig.example`: a host, a path and the hosts links may name
  besides the file's own, never a whole address) names a host. The build writes
  the `UpdateSourceHost`, `UpdateSourcePath`, `UpdateLinkHosts` and
  `UpdateAppIdentifier` keys of `Info.plist`, with the original bundle
  identifier, and the two `LSApplicationQueriesSchemes` (`altstore`,
  `sidestore`; `stikdebug` is declared by every build) that let the detail offer
  an installed tool. A fork or a Debug
  build has no address, no read and no notice. An archive refuses the
  example host and a malformed address
  (`scripts/check-release-archive.py`). Tests and captures name
  `UPDATE_SOURCE_HOST=example.com UPDATE_SOURCE_PATH=/source.json` on the
  `xcodebuild` line to build the keys into a Debug build; `AndariumPreview`
  sets the host empty and shows a made-up file through the real reader.
- The read is at most one a day, a few seconds after Home shows, while no run
  is active, starting or pending, and never in a test or harness launch
  (`announcesWhatsNew` is false there) or under Low Data Mode. Nothing waits
  for it: a start cancels it.
- The detail lists the version, its day, its size, the iOS it needs and the
  installed version; "Update with AltStore" and "Update with SideStore" appear
  only for an installed tool, then the app file and the release page, and Skip
  This Version. On a Mac or Vision Pro the card shows and the detail offers the
  app file and the release page, with the steps in words instead of the tool
  rows.
- The sentences are `UpdateWords` in the package's catalog, in the four
  languages; the application's name is the only value inserted besides the
  version, its build and its day.

### Home toolbar menu

When Send feedback is compiled in, Home's toolbar holds one menu in place of
the Info button: it keeps Info's glyph and accessibility label, so the toolbar
looks as it does without a menu, and holds Info, a separator, then Send
feedback (`Shared/HomeMenu.swift`). Welcome has the menu too, so Send feedback
is reachable before a virtual machine is set up. Without it Info stays the
plain button and the build holds no menu code that names a feature.

## Model and storage

`AndariumCore` holds everything the screens decide with, so it is tested on
the host (`andarium-core`, [`testing.md`](../docs/testing.md#andarium)): limits,
the memory policy, the guest and its life (`Lifecycle`), storage, boot
milestones, the adb client, motion and statistics. The application adds only
what a screen holds. A screen shows a control only when the capability behind
it exists (`Capabilities`); a build whose runtime cannot do a thing leaves its
control out.

- **Memory.** A guest has at most the shared
  [vCPU limit](../docs/architecture.md#memory-and-executable-code) and the RAM
  the runtime loader answers for that count
  (`kernarium_runtime_loader_maximum_guest_memory_mib`); a new guest gets the
  loader's default for it, which stops at 4 GiB however much is offered
  (`kernarium_runtime_loader_default_guest_memory_mib`). Android is usable
  from 1.5 GiB, so a guest has at least that (`Limits.minimumMemoryMiB`,
  Andarium's own: the runtime still accepts less for Kernarium's guests); a
  stored smaller size is raised to it on load, and a device whose bound is
  lower offers the bound alone, and a bound of zero (the loader's answer where
  the process has no room for even the smallest window) offers none: the
  System sheet leaves the memory row out, and the guest shows zero for that
  run alone: a save keeps the size the person had, and a guest set up there
  takes the default once there is room. The runtime starts every size the picker
  offers: a start whose memory the loader refuses
  (`kernarium_runtime_loader_guest_memory_admitted`) ends before the run with
  that reason. `MemoryPolicy` holds those bounds, defaults
  and the estimates and no formula of its own. A guest with more than the
  runtime's conservative size for its vCPU count (`safeMemoryMiB`) is likely
  to be closed by iOS: Home shows a notice and the memory ruler a line and red
  ticks, both following the guest's memory and vCPU count (`MemoryWarning`).
  A guest above the graphics line (`MemoryPolicy.graphicsLineMiB`) may run out
  of graphics memory (VRAM, the host GPU's budget): the System sheet turns the
  ticks past it orange and warns that games may (`GraphicsMemoryWarning`), and
  Home says nothing. The line is the default where the runtime lowered the
  default to keep the GPU 992 MiB
  (`kernarium_runtime_loader_default_guest_memory_holds_gpu_budget`), and
  elsewhere the largest size whose estimate of VRAM is still 992 MiB or more
  (`Limits.minimumDefaultGraphicsMemoryMiB`), so a range above 4 GiB warns
  only where the estimate falls. The sheet also shows the loader's estimate of
  VRAM for the chosen memory and vCPUs and says it is separate from the
  guest's RAM.
  The memory ruler follows the range, which on a Mac with much RAM has about
  a thousand positions: it labels only the round numbers of gibibytes that do
  not touch and draws the ticks that have room (`RulerThinning`), and
  VoiceOver's increment and decrement then move to the next labelled one.
  A copy signed without Increased Memory Limit, which also brings the large
  address space, gets a card on Home and Welcome, and one whose address space
  holds no virtual machine at all gets the card of Extended Virtual Addressing,
  which is otherwise optional and shows nothing; each has a How to fix button
  that opens the project's wiki page on sideloading (`EntitlementNotice`). The
  card has no close button, Start stays possible, a session shows none, and an
  installation the loader cannot judge, the Simulator and a Mac show nothing
  (`kernarium_runtime_loader_memory_entitlements`, read once at launch; the
  mail's information block, the bug report's `andarium/entitlements.txt` and the
  session record carry one line of the status).
- **Storage.** A guest's files live in `Library/Guest/` of the application's
  container behind `GuestStorage`. The system disk is Android's, read-only, and
  stays in the release directory; the runtime creates the data disk `data.img`
  at the first start, sized by the guest's capacity, and only grows it after.
  A larger size chosen in Resize waits on Home and applies as the next start,
  of any kind, is handed to the runtime (`Lifecycle.start`), which grows the
  disk then; the guest records the new capacity at that point, so a start that
  ends early leaves no growth pending beside a disk that already has it.
  The runtime passes both paths to Linux in a kernel argument, so they stay at
  paths free of spaces and the other characters `DiskPath` refuses (which is
  why the guest is not in `Application Support`).
- **Updates.** `InstanceRules.decide` applies the rules of the
  [Android README](../android/lineage-24/README.md#guest-instance-storage) and
  `StartPlan` is what Home shows of them before Start. An update clones
  `data.img` first (the update's copy, until the updated Android has booted),
  and Erase virtual machine deletes everything the guest has stored, its snapshots,
  the adb key, its installation identity, the sender of the last text message
  sent to it and the notice of a text message whose outcome was not yet shown
  included.
- **Backup.** The guest is left out of iCloud and computer backups unless the
  user turns on Include in backups. Its snapshots are never backed up.
- **Snapshots.** A snapshot is an APFS clone of `data.img` with a copy of
  `instance.json`, in `Library/Guest/Snapshots/` (`SnapshotStore`): it costs
  nothing when made and then the blocks the guest rewrites. It keeps the data
  and the record of its Android, not the guest's choices, the system disk or
  the adb key; a restore keeps the installation's identity. Create, Restore and
  Delete run only while the guest is stopped
  (Home, with no run active, pending or launching, since iOS takes no file lock
  on the disk), and Create only after Android's own shut down and with no
  update unfinished and on a volume that clones. Restore replaces the data and
  keeps nothing of the state it replaces; a snapshot of an older Android then
  updates at the next start, and one of a newer Android or an older layout is
  refused. Rename runs at any time.
  Each operation has one commit point (the snapshot's rename into place, the
  set-aside rename of a delete, the rename of a restore's clone over
  `data.img`): an error before it changes nothing, and one after it does not
  fail the operation. A restore that took effect and did not finish completes
  at the next start or launch (`TwoDiskStorage.recoverSnapshots` runs before
  the guest is read); until then Create and Restore are refused and every
  snapshot but that one can be deleted, and the start plan is the one that
  start finds, from the snapshot's own record. The update's copy is not a
  snapshot.
  The store's file calls are injected (`SnapshotFileOperations`).
  `SnapshotDriver` is what the screens call, and a refusal is a
  `SnapshotRefusal`. The driver reports what it does as `SnapshotActivity`,
  which the model keeps (`AppModel.snapshotGate`, observable); no start begins
  and the update's Restore waits while an operation runs; a rename waits for
  nothing and is waited for. A listing is never older than the last finished
  operation (`revision`), can come without its figures, and names the release
  the data is on; a cancelled one stops measuring.
  Home's Virtual machine section has a Snapshots row (how many, the space they
  use, Manage) that opens the Snapshots sheet: the list newest first, a page
  per snapshot (Restore, its name, Delete) and a page on the space they use,
  with Take snapshot at the foot as Start is on Home. `SnapshotsModel` holds
  what Home and the sheet show (names first, then the figures; they give way
  to the measuring state when an operation other than a rename finishes or a
  run begins or ends, and are measured when nothing was read, after an
  operation and when a run ends, never because a view appeared or while the
  guest starts) and runs
  each operation;
  `SnapshotWords` says every refusal, plan and figure in one place. A restore
  closes the sheet and Home says what happened, Start being next. The preview
  plays the same screens on mock snapshots (`-screen snapshots-…`).
- **Release notes.** The notes are one file of `Shared`, `WhatsNew.json`, that
  lists them per build, for every build (from build 9: build 5, the first
  public release, and builds 6 to 8 and 10 have none). One string table,
  `Localization/WhatsNew.xcstrings`, serves them.
  The first launch of an update that carries notes shows a ribbon above Start,
  on at most three launches, that opens them; a build shows the notes up to its
  own number and no later ones. An entry can name the devices it is for (more
  guest memory than a limit, an iPad, a device with haptics, a compass or a
  camera): the ribbon and its sheet announce only the entries the device meets.
  An entry can also name the feature it is about (Add to Home Screen, Send
  feedback, Screen area); the ribbon and its sheet show it only where the
  feature's own rule offers it (for Send feedback, a build that names a
  receiver; for Screen area, a device whose scene has read a screen it suits),
  asked each time they are drawn, so an answer that waits for the first layout
  shows its entry then. Info keeps every entry as written
  (`WhatsNewRules`, `WhatsNewStore`). A launch with a launch setting, or one a
  test runs, shows no ribbon and keeps no record, and neither does a launch
  whose notes cannot be read, which also has no What's New row in Info.

## Runtime

The device application drives the Android runtime through the same loader as
Kernarium. A run starts when the guest's display has its size and the disk is
ready, on a thread of its own. Android's clean power-off releases the kernel's
resources and guest RAM and returns to Home, which states the storage the data
disk then holds and where Start boots again in the same process; an unclean
shutdown, a host stop or a cleanup that fails keeps the failure screen and
requires reopening Andarium. A run the host cannot give the guest's memory
ends before the kernel starts with a result of its own
(`KERNARIUM_RUNTIME_RESULT_MEMORY_REFUSED`), which the library's bare
out-of-memory status is not, and the failure screen names the
memory and says to lower it; the settings offer only sizes the process's
address space holds, so this is a fallback.

- **Background.** A guest left behind the screen is paused (`PauseController`),
  except in the media mode (`BackgroundMode.media`) and in Picture in Picture
  (below). A test's launch setting `ANDARIUM_BACKGROUND_MODES=off`
  (`BackgroundModeAvailability`) turns the two modes off: the mode in force is
  then Pause for every guest whatever it stores (the stored choice is neither
  read nor changed), nothing on screen names the modes, and Now Playing shows
  no card. Android's background audio hardening, which mutes an app that is not
  in front unless a foreground service of it may control audio, is off for the
  guest's apps in every setting: the run sends the shell's
  `cmd audio set-hardening disable` once at each Android boot
  (`AudioHardeningOff`), as soon as the shell answers and again until Android
  takes it, for 10 minutes of the guest's running time at most; a guest the
  host holds still is asked again at its resume, a Recovery start is asked for
  the Android its reboot starts, and a framework restart that keeps the kernel
  (init starts the zygote again) is asked again at its completion. In the media
  mode, while an Android app plays
  local media and its sound reaches the host's output (`MediaRule`), the guest
  keeps running with its screen off (the power key, the GPU held, the page
  cache trimmed, and the vCPUs at the system's background priority while no
  sound reaches the output: the sound path has about 20 ms of slack; while it
  does, the vCPUs run at the user-initiated quality of service, which is the
  lift of the throttle and ends with it), its
  storage is
  written back every minute and at a memory warning, and iOS shows the Now
  Playing card and the remote commands (`NowPlayingCenter`) that reach Android's
  session through the media channel (`MediaChannel`); a command is for the card
  that stood when iOS handed it over (`RemoteCardBinding`) and reaches nobody if
  another session or run became current while it waited; a card that waits to be
  taken away or replaced keeps the run it was shown for. While the GPU is held
  for a guest that keeps running, the app processes with a GPU request waiting
  that have no activity, no sound, no foreground service of their own and are
  not persistent (a process that is foreground only through a service bound
  by its own app (the same package and uid), as Chrome's GPU process is while
  the browser plays, may be frozen) are frozen with Android's freezer, and
  thawed at every release
  and again while the application is in front if Android did not
  (`HeldGPUFreezeSession`). The guest pauses once the
  media has ended, or once the guest has not told its session for 40 s (a read
  that stalls, fails or cannot be read renews nothing). The person's Play from
  iOS that reaches a guest in that grace runs its vCPUs at full speed until the
  output starts or 2 s pass and restarts the grace once, so that a throttled
  guest has time to start its sound. A Pause the host asked
  for (a route lost, a call) is held to a deadline of its own: a guest whose
  session still plays 8 s after it, or at the next edge, is paused whether or
  not Android obeyed and whatever the stream did meanwhile; a call over a
  session that offers no Pause counts as asked, and a Play the host sends
  answers the ask. A person who plays again in Android's own app within about a
  second of the Pause is not told from Android ignoring it, and the guest is
  paused all the same. The GPU hold has its own 1.5 s deadline (`GuestGPUHoldBound`),
  which holds through a camera's shutdown, and the release in front is the last
  word over a hold of it that is under way. The hold that follows the screen's
  going off is taken once the guest's GPU requests have been quiet for 0.2 s
  (`hold_gpu_when_idle`, runtime API 52), at that deadline at the latest: the
  app in front tears its windows down as the screen goes off. A hold that
  follows no screen-off (the pause modes, a Picture in Picture window) is
  immediate. While the GPU is held the host answers what needs none of it and
keeps in order what only changes the guest's graphics state (queries, Virgl
state and teardown commands, a fence with them), so that Android's UI threads
do not wait for the release on them; what needs the GPU waits for it
([`darwin/device/gpu/README.md`](../darwin/device/gpu/README.md)). The media
channel reads at most once
  a second (the request is stamped when the channel asks, so two source entries
  can be closer when the main actor was busy; a change the bridge pushes is read
  at once), gives a read 15 s and drops its
  late answer by the clock at receipt, asks a source nothing
  while a read it gave up on is still out, and sends or reads only for the run
  that asked: a call that waits for the source's own queue is cancelled with the
  run, and a source checks `Task.checkCancellation()` where it is entered. Work that waits on the runtime's queue (the minute's and the memory
  warning's write-back, the page-cache trim) is for the run that asked and starts
  only while that run stands (`GuestRunOwner`, which a restart's beginning ends
  for the old guest too), except the final trim-off of a run that ended, which
  is made once; a page-cache trim the guest
  refuses is asked again, a few times, unless a later request or the run's end
  comes first. Writes to iOS's Now Playing display are a second apart at least
  (`NowPlayingCenter`): a change inside the interval waits and the state that is
  true at its end is the one written, except that a change between playing and
  paused waits a quarter of a second at most. While the guest's own session
  says it does not play, in the Keep media playing mode (never in a Picture in
  Picture window, and not for a run that ends), the output is told so
  (`set_audio_media_paused`, from the machine after the guest's own answer) and
  rests its engine for the guest's silence. While the output keeps a media
  cushion (`MediaCushionPlan`, carried by the machine), what the machine asked
  of the guest (a person's command, a Toggle or a queued command: one decision)
  and the guest's own session decide what it does. A Pause holds it at once, a
  Play resumes it, and a session that pauses, at any point of a track, holds it
  and one that plays again resumes it. A skip, a seek, a fast forward or a
  rewind the host sends flushes it at once, once: what the guest reports of it
  later flushes nothing more. Another application's session, a change of
  names over a reading that had paused while the output is held (another
  track picked) and a session that is gone before its track ended flush it; a
  new length of the track, a change of names over a reading that played (the
  track's own advance however late its notice, or a skip made in the Android
  app, which plays up to the depth of the old sound first) and a session that
  is gone within the depth and 2 s of its track's end (by the host's clock)
  flush nothing. A position the
  guest reports never flushes it: the guest counts sound it could not give the
  held output, and sound a flush dropped, as written, so no position tells a
  seek from that, and a seek made inside the Android app plays up to the depth
  of the sound the cushion held first.
  A stop of a playing session plays its sound out, through the session's
  stopped reading and its removal (the stop is for that session, and another
  one ends it), and sound held for a pause is dropped, as it
  is when the session stops or is gone, the mode stops passing media through,
  or the run ends. A Pause the
  guest does not answer within three seconds of its running time ends the
  hold (a guest the host suspended has refused nothing). A Toggle follows the Play or Pause
  the host last sent, or kept waiting for a wake, until the guest answers with
  another session or contradicts it, or 2 s pass, so two taps in a row ask for
  the opposite things. A card looks again when it may change with
  no input: the sound window of a stream that stopped ends, and a paused card ages
  out (`NowPlayingPlan.look`). The Android app's label and icon come from the
  host's cache through a lookup that runs off the main actor
  (`MediaAppLookup.resolver`): the card never waits on the catalog's lock and is
  shown again when the lookup lands, a run's end empties the cache (16 packages at
  most), and a lookup that lands after it is dropped. The microphone is closed first at every edge, whatever
  happens to the guest, and opened again on the return: a recording guest would
  keep iOS's audio session, and the process, alive behind the screen. A guest
  whose start is ready behind the screen (the person left while the files were
  prepared) is registered paused and boots at the return, not before
  (`LaunchHold`); a leave before the boot went holds it again. One after it went,
  inside the runtime's own start-up, reaches no guest yet: the runtime's first
  boot runs as asked and gives the host no registration signal. A guest whose
  sound has no media session behind it (a game) is paused at the edge in the
  media mode. Picture in Picture keeps the guest for a window of its own,
  whether or not media plays, and no grace period ends it. Picture in Picture
  (`BackgroundMode.pictureInPicture`) holds the GPU at
  the edge and waits 3 s for iOS to show a floating window of Android's display
  (`GuestPictureInPicture`, in `GuestHost`; its playback session does not mix
  with other audio, so Now Playing works); once it shows, iOS keeps the GPU and
  the process, the guest runs with its page cache trimmed and Android's
  screen on, at background priority while it plays nothing and at full speed
  while sound reaches the output. The priority follows the output's sound
  window (a stream that runs, or stopped less than 3 s ago, and is not
  digitally silent): it lifts when sound starts and returns 3 s after it
  stops, so a gap between two tracks changes nothing. A release of a
  stream that ran counts as a stop at that moment (one of a stream that stopped
  keeps the stop's time), so the guest's recovery from an underrun (stop,
  release, prepare, start within milliseconds) flips nothing, and a standby
  returns the priority 3 s after its stop. A window also lifts it when the media
  reader reports a session that began to play while no stream runs, before the
  guest's stream opens, and keeps it lifted until the output starts or 2 s pass:
  the 2 s are all the lift it has until an output has started. Closing the window, a window that does not show, a call, a route
  lost that nothing could end, a pause for space and the return end it. In
  both running modes the microphone stays closed in the
  background, a call pauses the guest, and the Now Playing passthrough stays;
  a call that has not ended, a Pause that Android has not obeyed and a route
  lost that nothing could end at the edge pause the guest instead of keeping it
  for a window. A call ends at the interruption's own end, or at the
  return when CallKit's observer (`LiveCallProbe`) says none is connected: iOS
  tells an application suspended through a call nothing of its end. The
  observer is asked again at every input and tells the policy when a call
  begins or ends. No guest is kept running while it says a call is connected,
  whatever the audio session reported: not at an edge, not for a stream that
  starts, not by a change of mode, and one already kept is paused when a call
  begins. A call that ends away starts nothing. Where it says no call, an
  interruption whose end the audio session never delivered does not stand;
  where it cannot be asked (the Simulator, an iPad application on a Mac), the
  interruption stands until its own end. A Play from the Lock Screen wakes a guest paused
  behind the edge in the media mode only: in Picture in Picture a paused guest
  stays paused, and the commands reach Android while it is kept. The mode is
  read at each edge, so a change applies at the next. The `audio` background mode
  of `Config/Info.plist` and the Picture in Picture window are what keep the
  process running. The
  output's state comes from the runtime's audio-activity query, and iOS's
  interruptions and route loss from the application's own observers
  (`AudioActivityBridge`, `AudioSessionObserver`). A session that says
  "playing" while its stream is started and handed nothing stops qualifying when
  the runtime publishes SILENT, about 60 s after the last audible period. Two
  limits stand: periods a sink discards while the output is unavailable still
  count as sound, and the tally is guest-wide, so another app's sound can stand
  in for a silent player. What the guest says of its
  media (title, artist, album, artwork, durations) reaches iOS only through the
  sanitiser and the bounds of `AndariumCore` (`MediaText`, `MediaSession`).
  The passthrough is offered only where the image carries the media reader tool
  (`android.media_bridge` of the release manifest, `SystemInfo.mediaBridge`) and
  the application has a client that speaks its protocol
  (`MediaPassthrough.clientVersions`, the versions of `MediaBridgeProtocol`):
  `LiveRuntime.makeMediaSource` makes the reader (a `MediaSource`) of such an
  image, `MediaBridgeChannel`, and nothing of it exists on any other image or
  on a boot without the adb key; the output's sound alone is heard on every
  image, which a Picture in Picture window kept for a game needs. The reader
  is `MediaBridgeClient` of `AndariumCore`: it runs the image's
  `kernarium_media serve` over an
  interactive adb stream and treats the guest as hostile. The decoder
  (`MediaBridgeDecoder`) enforces every bound of the golden frames again
  (frame and payload lengths before any allocation, exact layouts, strict
  UTF-8, ranges, picture sizes with overflow-checked arithmetic, the hello
  first and once) and the host's own limits, which count frames and bytes in
  windows and never require a gap between two arrivals (frames, bytes and
  state frames per second with a burst allowance, unknown frames, pictures and
  their bytes per minute, a stalled frame, the shell traffic that carries no
  media, and the reader's own work in messages and packets); the host applies
  at most four state frames a second, and only a new frame anchors the
  position: a read that returns the frame the host holds
  (`MediaSession.frame`) renews the reading's age and leaves the position
  where it has come to stand. A violation,
  a stall, an end inside a frame (whose time runs from its first byte,
  whichever adb messages carry it) and an end after HELLO was due, with none
  said, close the stream as violations, and what the stream does is timed by
  when the message that carried it was received, before the host answers it,
  and not by when the host got to it; an answer that came before a protocol
  error is delivered to its caller, whether or not the same message carried
  both, and the stream then ends in the violation; a stream that failed is
  shown as no media, and the tool is started again with a growing wait up to
  a count. Every deadline of the client (the hold of a state
  frame for its turn, a command's answer time, the wait before a restart) runs
  on the guest run clock, which stands still while the guest is paused, so a
  paused guest costs no wake-up. A read or a command belongs to its run: the
  channel cancels it with the run, and the client touches no guest for a
  cancelled call and gives it no result. A command is owed to the tool from
  the moment its bytes are handed to the transport, after adb's wait for the
  write before: one given up on or overtaken meanwhile is not sent. A picture belongs to the session whose
  state frame names it and is keyed on the host's token of the frame it
  received, never on the tool's id; the tokens stay distinct across the
  streams of a run. It is built from the guest's RGBA bytes at their exact
  size, with no image decoder (`AlbumArtImage`). `DumpMediaSource` (a
  `dumpsys media_session` reader that reaches only the media button session) is
  for tests. The opt-in `MediaBackgroundGuestTests` run a real guest through the
  edges ([`docs/testing.md`](../docs/testing.md)).
- **No Google apps, on purpose.** The boot screen of a new installation's
  first Android boot (a first start, and the retry of one that ended before
  Android booted) carries a panel saying that Android has no Google apps.
  Every presentation of Send feedback opens with a line that answers the same
  question in place, closed; closing it takes it away from that presentation
  alone, and nothing about it is kept. Their strings are the only ones that
  name Google, which `scripts/localization.py` allows by key.
- **Slow start.** A start still on the boot screen after three minutes
  (`SlowStart`; eight for a guest's first start and the first start after an
  update, which also get a title that does not say the start is slower than
  usual; a first start that ended before Android booted is still the first,
  by the guest's `first-boot-pending` record, kept until `sys.boot_completed`
  is seen) puts a notice above the steps: the step under way and the time, Stop
  and, where Send feedback is compiled in, Send feedback. The boot goes on
  behind it and the notice goes with the boot; it has no dismissal. It sits
  above the steps and pushes them down; where the screen is short, the screen
  scrolls. The time is the start's, on the runtime's pause-aware run clock
  (`GuestRunClock`, which stops while the guest is held and while the
  application is away before the runtime runs) and kept through the restarts
  of a start that had not finished. Stop asks first (an alert with Stop and Cancel, in the
  screen's own appearance: the boot's dark screen asks the window for dark, so the
  alert and the Send feedback sheet over it are dark whatever the system's is, and Recovery's
  light screen leaves them to the system), then the
  application states the intent at once and the runtime's stop is requested
  off the main actor, on the queue of the runtime's other waiting calls, again
  every second until the run has ended (`RunStop`: the runtime drops a stop
  that arrives before its run begins). The first delivery that reaches a guest
  asks it to write its storage back before the host stops it (the runtime's
  `sync`, `StopSettle`: four seconds at most, as a lifecycle edge's budget); a
  delivery that finds none goes on to the host's stop and the next asks again,
  and the ask of a run that has ended is dropped before it calls the runtime.
  Stopping covers that wait. A stopped Android guest cannot be
  released, so the end is the end screen with its own wording
  (`RunEnd.stoppedByUser`), not Home, and a stop before the runtime runs ends
  at Home. A start the person stopped leaves its preparation to end: the
  guest's files stay its own until then, and a start asked for since, Erase,
  Create, the update's Restore and a snapshot rename wait for it. Send
  feedback opens the sheet the root presents (`feedbackFromBoot`), which stays
  up with its draft when the boot completes or the run ends. During the start
  its tip says that a bug report and a screenshot wait for the start to finish
  and that the start log is attached, and the sheet attaches the log
  once, when it opens: the step, the time on the notice's clock, the kind of
  start and this boot's printed output, from the session record's last 4 KiB.
  Only the running record of the boot under way counts (this process, with the
  run's count of the guest's restarts, and not the record the file held as the
  run began: `BootRecordBinding`, which compares no clock); an ended record,
  another process's or an earlier boot's gives "(nothing yet)". What
  identifies the installation is masked: the serial, the adb key, the hardware
  addresses (eth0's and the Bluetooth controller's), the Bluetooth salt and the
  time zone the application knows, wherever they stand, and by
  shape every `adb_key=`, `serialno=` and `timezone=` value,
  init's `Init cannot set 'NAME' to 'VALUE'`, any UUID, any IPv6 address
  (`::1` stays), any colon hardware address and the application's folders. Its
  name in the mail is
  `start-log-yyyyMMdd-HHmmss.txt`, the moment it was made, in the device's
  clock and never localized (English, Gregorian, ASCII digits). It is a row the person can remove, counted in the total;
  a removed log is not made again, and the file is not refreshed while the sheet
  is open. When the boot completes the tip becomes the running one and the log
  stays. The information block gains a Boot line with the step, the time and
  the restarts. A process that ended in the
  boot leaves the runtime's session record with the console's last output of
  that boot, which the next bug report carries as the previous session's
  record.
- **Recovery the guest asked for.** `init: starting service 'recovery'` on the
  console (`ConsoleScanner.recoveryStartedCount`) makes the session a recovery
  session, as the launch's recovery mode does, whatever the start was: `adb
  reboot recovery`, the recovery image's own menu, Android's rescue after
  failed boots. The recovery's reboot is a restart into a normal session.
- **Time zone.** Every start gives the guest the host's zone
  (`GuestTimeZone`, the boot request's `android_time_zone`); the system image
  applies it unless the guest's user chose a zone
  ([Android README](../android/lineage-24/README.md#time-zone)).
- **Haptics.** On a device with a Taptic Engine the boot request states the
  haptics bit (`android_host_features`), which gives the guest a vibrator, and
  the application plays the vibrator's scores on Core Haptics. It connects to
  the guest's HAL over vsock 5557 (`HapticsSession`), plays only while it is in
  front and holds the guest running, and lets everything go the moment it is
  not. The HAL sends the effect or primitive and its duration, and
  `HapticShapes` decides what fills it, so the feel is tuned in an app update.
  Android's own vibration settings decide what the guest asks for. Haptics
  under Capabilities, a per-guest switch that is on until the person turns it
  off, decides whether this device plays it: off, the application holds no
  connection and no engine for the Taptic Engine and the guest keeps its
  vibrator. A harness launch can keep it off for its run
  ([Automation](#automation)). A game controller's rumble is not governed by
  it. An iPad, a Mac or the Simulator, which have no Taptic Engine, give the
  guest no vibrator and
  Capabilities no Haptics row. The wire is `HapticsProtocol`, whose golden frames
  the HAL's test shares (`tests/unit/andarium/fixtures`); the
  [Android README](../android/lineage-24/README.md) owns the HAL.
- **Heat.** The application tells the guest's thermal HAL how hot the device is
  over vsock 5559 (`ThermalSession`; the wire is `ThermalProtocol`, whose
  golden frames the HAL's test shares in `tests/unit/andarium/fixtures`).
  Android hears of heat only from iOS's critical state: nominal, fair and
  serious are none, critical is Android's critical, and the host never sends
  any other level. The severity is the hottest reported state of the last
  120 s: it rises at once and falls 120 s after critical ended, so a state
  that flickers around critical is one steady cap. A state Android is told
  nothing of, serious included, has no hold. While critical is told Android
  lowers the guest's frame rate to 30, and the first time in a run that this
  starts the session screen says so once. The session and stall records, the
  statistics and the feedback information keep iOS's real state, serious
  included. A system without the HAL hears nothing and shows no notice; the
  [Android README](../android/lineage-24/README.md) owns the HAL.
  Settings' Performance section, after Stats in a normal session, has "When
  hot": Limit frame rate, the default, or Full frame rate
  (`HeatLimitPreference`, stored until it is turned back on; the feedback
  information says it in "Frame rate limit when hot"). Full frame rate tells
  Android none at every state of iOS's, critical included, at once when it is
  chosen, and shows no notice at any heat; Limit frame rate again tells it the
  policy's severity at once. The policy runs either way (`deviceIsHot` says
  the device is held at critical, for the section's footnote). The notice's
  words are a button that opens an alert whose Turn Off chooses Full frame
  rate in one tap; Dismiss only dismisses. A harness launch runs with the
  default and keeps nothing; `ANDARIUM_HEAT_LIMIT` (`1` or `0`) states it for
  the run ([Automation](#automation)).
  Home's Performance section has "120 Hz" (`HighRefreshPreference`, off by
  default) as its first group, drawn only where the screen shows at least 100 frames a
  second (an iPhone Pro, an iPad Pro; a screen between 61 and 99 does not
  qualify), where the display size the next start would have can carry the 120
  Hz mode, and never on a Mac or Vision Pro; Settings has no row of it,
  because Home, which shows only while no guest runs, is where the guest's
  configuration is. The section is one heading over a group for each setting
  that has an explanation (120 Hz, then JIT's status), each a panel with
  its note beneath it where it has one, closer together than two sections are;
  JIT's note, that it is experimental, is there in every state of the status.
  The
  heading is drawn when one of the groups is, and a group that is not offered
  leaves out its note too.
  Turned on, the next start of Android asks the runtime for the 120 Hz display
  ([Display refresh rate](../Kernarium/README.md#display-refresh-rate)); a
  change applies at that start. The runtime
  decides once, at boot, whether the run has the mode, and the application
  uses what it granted (`display_refresh_hz` of the runtime's statistics) for
  the run. While iOS is in Low Power Mode, or after the window moves to a
  screen that shows under 100 frames a second, a granted run tells Android
  MODERATE (the thermal wire's severity between light and severe), which holds
  Android's render rate to 60 Hz; "When hot" still decides the heat levels,
  and the heavier severity wins. The screen's maximum is read again at each
  geometry update. A harness launch starts with the setting off, and
  `ANDARIUM_HIGH_REFRESH` (`1` or `0`) states it for the run, which keeps
  nothing.
- **Game controllers.** Each game controller iOS has connected is a HID
  device in the guest, made through the guest's relay over vsock 5558
  (`GamepadSession`; the wire is `GamepadProtocol`, whose golden frames the
  relay's test shares in `tests/unit/andarium/fixtures`). A DualSense,
  DualSense Edge, DualShock 4 or Xbox Wireless Controller presents as that
  device, bound by the guest's own driver, and any other as a plain HID
  gamepad that lists only what the controller has. Controllers are looked for
  during a normal run, and nothing is scanned for or paired. Their input
  reaches the guest only while Andarium is in front, and leaving the front
  lets every button go; what a controller holds on the return reaches the
  guest with its next report. Home, Menu, Options and Share are taken from iOS's
  gestures while a controller is held and reach Android as buttons (iOS's own
  Home setting decides whether Andarium may have Home). A button going down
  wakes a guest that suspended itself (`wake_for_input`, runtime API 34).
  Rumble, the light and the player number follow the guest's drivers onto
  the controller, and `Config/Info.plist` declares the extended gamepad
  profile. There is no switch. An image without the relay is given up on
  quietly after boot; the [Android README](../android/lineage-24/README.md)
  owns the relay.
- **Bluetooth controller.** `AndariumCore` carries the emulated LE controller
  that the Android guest's Bluetooth stack talks to over the guest HAL's vsock
  stream on port 5561 (`HciController`; the wire is `BluetoothWire`, whose
  golden frames in `tests/unit/andarium/fixtures` the HAL's test shares). It
  answers every HCI command at once and never waits for the radio, which it
  reaches only through `HciLinkLayer` (address-based; the layer keeps the
  radio's keys, posts its results instead of calling back from inside its own
  call, and answers each connect attempt at most once) and reports every close
  to its owner through `onClose`. The guest is hostile: each length, count and
  table it drives has a named bound in `BluetoothLimits`, and a stream that
  breaks the format or a bound is closed (`BluetoothViolation`) and opened
  again with a backoff, not after a third such close in a run. Logs and
  counters carry numbers and classes, never an address, a name or a value.
  `BluetoothBridge` is the layer under it. It turns each advertisement the
  radio hears into advertising data and a scan response, names a peer for the
  guest by a static random address derived from the peer's key and the
  installation's salt, speaks the fixed L2CAP channels, refuses pairing, and
  serves ATT from a table of the connected peer's services (synthetic GAP and
  GATT services first, the peer's after, with the Client Characteristic
  Configuration the guest's subscriptions go through). It reaches the radio
  only through `BluetoothRadio`, hears it only through `BluetoothRadioEvents`
  (the radio's own calls into it are deferred, and a radio that answers late,
  twice or never is tolerated), says once that the guest needs the radio (at
  its first scan or connect, so that the radio can create its central manager
  only then), numbers each connect and discovery so that the radio's answers
  name the one they answer (the radio's obligations are in `Radio.swift`), and
  asks for no wake while no link, scan or procedure is open. The radio itself
  is the application's; the package's
  `ScriptedRadio` (in `AndariumCoreTestSupport`) is a room of virtual
  peripherals for tests. The package's test-only `andarium-bluetooth-probe`
  runs the controller and the bridge over a scripted radio against a TCP port
  that the macOS launcher's `--vsock-forward` points at the guest's stream.

  The application on a device runs it
  (`ANDARIUM_BLUETOOTH`, [Configurations](#configurations)), for a run that
  asks for it: Bluetooth LE is available in the launch
  (`BluetoothLEAvailability`, below), the guest's Bluetooth switch is on, iOS
  allows Bluetooth, the Android release offers it
  (`ReleaseBootOptions.bluetooth`) and this is not the Simulator, which has no
  radio and never makes a central manager (`BluetoothStart`).
  `BluetoothSession` is the run's one object: each boot
  gets its own radio, gate, bridge, controller and stream, and its counters
  and the run's totals are what the bug report says. The first round of
  attempts to open the guest's stream starts with the boot, tries every
  250 ms and gives up 60 s after boot completed (one log line; an open that
  succeeds later is closed); a stream that closes is reopened after the
  controller's backoff (0.5 s, doubling to 8 s), at 250 ms for 60 s and then
  every 8 s, and the third violation close of a run ends all connecting for it
  (a later boot still has its own counters). `CoreBluetoothRadio` is the radio, central role only:
  the central manager is made at the first `radioNeeded` with iOS's power
  alert on, no state restoration and no background mode, and a link iOS ends
  stays ended (it never reconnects a peripheral). A connection callback of a
  peripheral object the radio replaced is dropped (`PeripheralTable.isKept`).
  The decisions Core
  Bluetooth's callbacks make hard (which operation a callback answers, what
  holds a connect back, what an id names, where a discovery stands) are the
  package's pure types (`RadioAttribution`, `RadioAttributes`,
  `DiscoveryChain`), tested without Core Bluetooth; `AndariumCore` never
  imports it. `BluetoothRadioGate` scans only while Andarium is in front, holds
  a first need for the radio until the return (the system's power alert is
  never raised from the background; a return that a later update already
  replaced starts nothing, and the check of the latest state the owner
  submitted and the call that starts the work are one step, which the owner's
  next submission waits for), and an absence of 180 s (the monotonic clock, which counts through sleep) ends
  every link and pending connect: the guest hears the disconnections and
  keeps its pending creates, and the return issues the scan and each pending
  connect once (`BluetoothSessionPolicy`). The
  controller's address and the salt are the installation's when the
  runtime's Bluetooth file and identity file pass every rule of its reader
  and the files show this start used them (`IdentityObservation`, seen before
  the runtime prepares the installation and after: on a data disk that was
  there, the same files hold the same pair; otherwise the values differ from
  what was there, in files that replaced the old ones); they are made for the
  run alone when no usable pair is saved, and a start whose files are not
  shown to be the start's (a name that could not be looked at, a pair replaced
  after the runtime read it, a new disk that kept the old pair) has no
  controller, which the report counts (`ControllerIdentity.choose`). They are
  masked in logs and reports like the other identifiers. The bug report
  carries `andarium/bluetooth.txt` (`BluetoothReport`): the switch, iOS's
  access, what the release offers, whether the run asked, and the counters of
  the session, controller, bridge, gate and radio, as fixed words and
  numbers. Where Bluetooth LE is not available it reads the switch as off,
  gives no iOS access ("not read in this launch"), says the run asked for
  nothing and adds "bluetooth LE in this launch: not available".
- **Location.** Location is a per-guest switch under Capabilities on Home,
  off for a new guest and for one stored before. iOS is asked, for
  when-in-use access, only when the person turns it on; Andarium has no
  background or Always access. The position is read only while the switch is
  on, iOS allows it, Andarium is in front, a normal run goes on and the
  guest's GNSS receiver is powered, and goes to the
  [GNSS device](../darwin/device/gnss/README.md) through the runtime, which
  holds the newest position while the reading is live: a device that stands
  still gets none from iOS for long stretches, and silence means unchanged.
  Every change starts a new reading: an answer of iOS's access that differs
  from the last (the first answer of a launch excepted when it is Precise), the switch
  going off, a refusal iOS reports (which also ends the reading until the
  access changes), the run ending, and a step of the wall clock (the system's
  notification, or the two clocks disagreeing between two events). Starting
  one drops the position the guest's receiver holds, discards the location
  manager and its delegate and makes a new one, and ties every position and
  failure to its reading, so a callback of an earlier reading is ignored
  whatever its timestamp says. Nothing is seeded from the system's cache: the
  first position of a reading is one its own manager delivers. Within a reading
  the only position offered again, when the receiver powers on again or
  Andarium returns to the front, is the one that reading accepted; leaving the
  front or the guest stopping its receiver is a pause, not a change. A
  position is judged on the monotonic clock, never by comparing wall-clock
  times: its measurement instant is the monotonic now less how far its time
  lies behind the wall clock, and one measured at or before the instant the
  reading began, one dated ahead of the wall clock, and one an earlier reading
  accepted are not passed on. A position is passed as the class of the
  reading's grant, whatever it is tagged, and under reduced access only if it
  is no finer than 1 km, the finest area iOS gives. An error that it cannot
  place the device now drops nothing (it says so when it has nothing new) and
  shows in the session's state. The guest owns what apps see of it. The row is dimmed and off when iOS refuses, the device restricts
  location or Location Services are off, and says Approximate location, with an
  explanation and Settings, when Precise Location is off. No test reads a real
  location. The session's Settings has no Location row: the switch stays on
  Home.

  While the switch shows off, an Android that powers the guest's receiver
  raises a notice over its screen, once in a run of Android
  (`LocationNoticeBanner`, decided by `LocationNoticeState`): Turn On, which
  goes the way of Home's switch and asks iOS first when it never has, and Not
  now, followed by a short "Location is on". Where iOS refuses Andarium, or
  Location Services are off, its button is Open Settings; a restricted device
  and an approximate position have no notice. The host learns that the
  receiver is powered and nothing else, so the notice names no app. It stays
  while the receiver is powered and 2 s after, and at least 8 s once it came,
  not counting time Andarium is away, and goes at once when its cause ends.
  The run's end clears it and Android booting again in the process starts a
  new run. VoiceOver is told once when it comes. A bug report carries
  `andarium/location.txt`: the switch as shown, iOS's access and how many
  times the receiver powered up in the run, never a position, an accuracy, a
  time of a fix or an app (`LocationReport`). The preview shows each state
  (`-screen session-location-off`, `-not-allowed`, `-services-off` and `-on`).
- **Camera.** Camera is a per-guest switch under Capabilities on Home, after
  Microphone; it is off for a new guest and for one stored before. iOS is asked
  for camera access only when the person turns it on. The guest always lists
  the host's cameras (the layout is composed from them, with no permission
  asked), and the switch decides one thing: whether the host captures. It is
  read once, when the guest starts, as the boot request's
  `android_camera_mode` (runtime API 37): live only while it is on and iOS
  allows it, otherwise blocked, which gives the guest black frames, opens no
  capture session and reports Android's camera lens cover. The row is off with
  its reason when iOS refuses or the device restricts the camera, and turning
  it on then explains why and, for a refusal, offers Settings. A device with no
  camera shows the row off and disabled with a note and keeps the person's
  choice; a device has one when it has a built-in front camera, the rule the
  guest's layout follows, and the iPad app running on a Mac or on an Apple
  Vision Pro has none and looks for none (`CameraAvailability`; the system
  answers for a Vision Pro from iOS 26.1, and below it the hardware's name
  does: `IPadAppHost`). On an iPad, a
  session that other apps share the screen with pauses the camera (black
  frames) and shows a notice that goes with the interruption. When a guest app
  opens a camera while the session is blocked, the runtime reports it
  (`KERNARIUM_RUNTIME_CAMERA_STATE_BLOCKED_IN_USE`, runtime API 39) and the
  session shows a notice that Camera is off and can be turned on only from
  Home, for the next start. A dismissal holds for the run; an undismissed
  notice goes shortly after the guest closes the camera and returns at a
  later open; it is not shown on a device with no camera to share. Camera apps
  in the guest save a photo taken
  sideways the right way up from the guest's accelerometer, which the guest has
  wherever the device has sensors (see Motion below); an iPad app on a Mac and
  the Simulator have none. Where the
  host owns the rotation (an iPad window) it tells the runtime how the device
  body is turned from portrait (`CameraRotation`): each start derives every
  camera's sensor orientation from it, and a later turn turns the picture
  ([orientation](../darwin/device/camera/README.md#orientation)). The colour
  data a Bayer still teaches is kept in a folder of Application Support that
  backups leave out. The memory a live session's cameras hold comes out of the
  graphics budget ([camera device](../darwin/device/camera/README.md)): with
  Camera on, the VRAM the System sheet and the statistics show is the pool,
  the budget less that reserve, and the ruler's graphics warning follows the
  pool too; the memory offered and the default are unchanged. The reserve is the
  figure the runtime answers for this device's cameras and the colour data they
  have learned (`plan_camera_reserve`, which asks iOS for no permission and
  opens no session), read again while Camera is on whenever either may have
  changed; until the first answer, and where the runtime cannot discover the
  cameras, the sheet uses the tier's ceiling. The Simulator has
  no camera: the preview states the access (`-systemCamera` reads the
  Simulator's own permission) and the runtime serves a synthetic camera
  (`KERNARIUM_CAMERA_SOURCE`) to a run that has none, and no camera at all for a
  value it does not know. No test
  captures a real camera. The default suites boot no guest; the opt-in
  `CameraGuestTests` boots one through this runtime on the synthetic camera and
  reads the vendor SKU, the camera IDs and the lens cover of a live and a
  blocked session.
- **Bluetooth LE switch.** Bluetooth LE exists behind the launch setting
  `ANDARIUM_BLUETOOTH_LE=on` (`BluetoothLEAvailability`) for testing and is not
  offered: without it no row names it, no session is made, no Core Bluetooth
  controller is made (so iOS is never asked), the boot request carries no
  Bluetooth bit, the feedback has no line for it and a guest's stored switch is
  neither read into behaviour nor changed. With the setting, Bluetooth LE is a
  per-guest switch under Capabilities on Home, after Camera and before Haptics;
  it is off for a new guest and for one stored before. Its tile shows the
  Bluetooth mark, a template image of the
  asset catalog (`BluetoothMark.imageset`, a stroke drawn from the mark's
  geometry: SF Symbols has no public glyph for it), where the other rows show
  symbols. The row exists only in a build that has Bluetooth
  (`BluetoothFeature.compiledIn`, the `ANDARIUM_BLUETOOTH` of
  [Configurations](#configurations)) and only for a release that names it
  (`ReleaseBootOptions.bluetooth`). iOS is asked only when the person turns it
  on, by a Core Bluetooth manager made for the question with the power alert
  off and let go as it answers (`SystemBluetoothSource`); reading the access,
  at launch, whenever Andarium becomes active and as a start reads it, asks
  nothing and makes none. The switch is read once, when the guest starts, and
  asks the runtime for Bluetooth only while it is on and iOS allows it (the
  start rule of the [Bluetooth controller](#runtime)). The row is dimmed and
  says why when iOS refuses or the device restricts Bluetooth, and turning it
  on then explains why and, for a refusal, offers Settings; access the person
  gives there turns the switch they tapped on when Andarium is active again.
  Where the device has no Bluetooth (the Simulator, which never makes a
  manager) the row is off and disabled with a note and keeps the person's
  choice. The preview shows each state (`-screen home-bluetooth-on`, `-denied`,
  `-restricted`, `-unavailable`, `-alert`, `-restricted-alert` and
  `-not-offered`, each with `-bluetoothLE on`). The information block of a
  feedback mail ends with a line
  for it, in English.
- **Root.** Root is a per-guest switch in a section of its own on Home, after
  Capabilities (`RootSection`; the guest's `RootState`, off for a new guest and
  for one stored before). Home shows only while Android is stopped, so a change
  applies at the next start. Turning it on asks first (what an app allowed in
  Magisk can do); turning it off applies at once. The row exists only where the
  release this copy carries holds root (`RootRelease`: the manifest's `root`
  object and the files in the release's `root/`, which the
  [Android release](../android/lineage-24/README.md) makes and
  `stage-system-image.py` stages); without it nothing of the feature shows and a
  start boots the release's own ramdisk. A start with root asks the runtime for
  the release's Magisk-patched ramdisk (`android_root`, runtime API 46;
  [boot selection](../darwin/device/block/README.md#boot-selection)).
  Before the boot screen ends, a start with root asks the guest whether the
  official Magisk app is there (`RootAppStep`, over the application's adb
  channel) and puts the release's own copy in when it is not (a regular file
  reached under `root/` with no link in its path, opened once without following
  one and sent from that descriptor, `RootRelease.openApk`): the screen adds
  a fifth step, Magisk app, after Startup only for a start that installs, and
  the check, the install and the opening of the app are bound together to
  45 s. The app is opened by the activity the package manager names as its
  launcher (`MagiskAppOpening`: `am start` resolves default activities only, so
  the launcher intent never resolves): after a bounded wait for user 0's unlock,
  up to five tries, each checked against the activity manager's one current
  focus record. The tries run even when the unlock never shows: a start while
  locked either fails, and is recorded as not opened, or succeeds. An app that
  does not open is no failure and no alert; `andarium/root.txt` says so. The step belongs to its boot and to the period of the switch it began in:
  after a Stop, a restart, a later start or a change of the switch its result
  adds nothing to the state and raises no alert or step (an app that is in
  the guest and not recorded is installed over at the next start). A package of that name at the
  carried version that the application did not put in is installed over like
  an older one, since only its signature says whose it is and the package
  manager checks it and refuses another signer; a newer one is left alone,
  since Android refuses a downgrade, and none is ever uninstalled. A failure is an alert and
  the boot goes on with root on. A start with root that ends before Android
  boots (a guest panic or exit the previous session's record shows, a restart
  loop, or a Stop by the person) is the fallback's: starts boot without root
  until the person chooses, and a Home card offers Try with root again, which
  also starts Android with root through the Start button's path, and Turn
  off root (or, after a Stop, Start without root); a panic ends the process, so
  the next launch reads the previous session's record, which names the ramdisk
  of the boot that ended (`SessionRecord.ramdisk`) and how far it got: a boot
  with the Magisk ramdisk that ended in a guest panic or an error exit before
  Android's boot completed, whether or not init had printed anything, is a
  failed start, and one that restarted into recovery or never began is not.
  What a start asks for (`RootState.startRooted`) is never saved. The same
  record decides the rest: the Magisk app step and a stopped start's card
  follow the boot the record names (a boot that restarted in place into
  recovery, or never began, installs nothing), the end of a run reads it too
  (a kernel's error exit pauses root without a relaunch), and the bug report
  says from it which ramdisk the last boot used. The previous session's record
  stays where the runtime wrote it until the pause decided from it is saved,
  no run begins while that save is owed, and a start with root whose settings
  cannot be saved begins without root. The record of a run is moved aside as
  the next run is asked for (`RunRecord`), so the one at its place is always
  the current run's and no time has to tell them apart; one that cannot be
  moved is emptied, and one that can be neither moved nor emptied is not read.
  The record a failed start's pause was decided from is moved aside as soon as
  the pause is saved, so that a relaunch after Try with root again does not
  read it again. Restoring a snapshot forgets what the application
  remembers of the Magisk app (`RootState.dataDiskReplaced`), since the
  snapshot's disk may not have it, and so does a restore that replaced the
  disk and could not finish, at once and not at the recovery that ends it; the
  switch stays. The bug report carries `andarium/root.txt` (the
  switch, the ramdisk of the last start, the Magisk version the release
  carries, why the last install of the Magisk app was made and whether the app was then on the screen). The wording is in `RootWords`. Three rules are one constant each in AndariumCore:
  when an absent Magisk app is installed again (`RootInstallRule`), what becomes
  of the app when root is off (`RootOffRule`), and what a failed start with root
  does to the switch (`RootFallbackRule`).
  Where the carried release's manifest lists the `safe_mode` boot option
  (`ReleaseBootOptions`: its image has the init file the option names), the
  stopped and paused Root cards, and the unfinished-update card when no Root
  card is up and the update can be tried again, offer Start in safe mode after
  one confirmation. It answers a pause or a stop as Try with root again and Start
  without root do and goes through Start's path, so an unfinished update is
  tried again: Magisk's ramdisk, with the run's first boot asking Android for
  its safe mode (`android_safe_mode`, runtime API 47; never saved, so a restart
  and any later start boot as usual), in which Magisk keeps its modules and
  Zygisk off until the person turns them on in the Magisk app. A release
  without the option has no such button. The Magisk app step waits for the next
  boot, as Android's safe mode does not open the app, and a start with root that
  is an update offers Stop after the ordinary patience. Before an update of a
  rooted guest, a "Root is on" card under the update card offers a snapshot and
  closes for that release (`RootState.updateNoticeClosed`). When the last start
  with root found the Magisk app absent and left it out
  (`RootState.appAbsentKept`), the Root section shows a Magisk app row with
  Reinstall, which starts Android with the app's record forgotten.
- **Input.** The shared [GuestHost input](../GuestHost/README.md) maps up to
  ten fingers onto the guest's display; the hardware keyboard and mouse are
  the next item. A touch the system takes over reaches
  Android as a cancelled touch, not a lift, so no tap follows. Only the side
  keys take touches: while they are open, a touch that begins anywhere else
  reaches Android from its first event and closes the keys
  (`SessionState.closeSideKeys`, called by the display's `touchDidBegin`).
  The closed keys fade to Settings' "Side keys opacity when idle" (20 to 100
  percent; 60 percent until the person sets one, on a fresh install and an
  update alike; kept as `SideKeysPreference`, where a stored value below 20
  reads as 20) three seconds after they appear, after a drag, after they
  close, after a rotation or a window resize and after their tip closes, and
  are opaque again from the first touch of a drag. They stay opaque while a
  finger drags them (a finger that rests on them without moving past the
  drag's six points does not hold them: they fade under it), while VoiceOver,
  Switch Control, Reduce Transparency or Increase Contrast is on, and while
  their tip shows; a change of one of these starts the wait again
  (`SideKeysFade`). Only what they draw fades: they take touches where they
  are. A harness launch starts them fully opaque and keeps nothing, and the
  preview's are opaque unless `-sideKeysIdleOpacity` says otherwise, so a
  capture never catches a fade.
  Beside the closed keys their tip, while it shows, takes touches on its card
  alone (on a Mac, where an iPad app's popover keeps its dimming view, every
  touch), and it goes with the closed keys when they open or the session ends.
- **VoiceOver.** A new screen, the start of a run and how an operation ended
  are announced (`VoiceOver`), the busy and low-space screens are modal, and the
  closed side keys carry actions that move them. Android's display is one
  element (`GuestDisplayAccessibility`) whose value is Android's screen reader's
  state and whose activation sends Android no touch; while the screen reader is
  on the display is a container of one direct-touch element, so touches reach
  Android and it speaks instead of VoiceOver, with no rotor setting needed
  ([Android's screen reader](#android-operations)). The sentence of a run's
  start is announced at high priority, which VoiceOver's own speech of the
  element its cursor lands on after the screen change does not cut off; the
  display's element takes VoiceOver's focus once it has been spoken, with
  nothing over the display, and the card that asks waits for it too (at most 15
  seconds, where VoiceOver reports no end); the card then takes the focus on its
  own title. Each option row on Home
  reads as one element, its control, which carries the row's title as its label
  (the title is no second stop), followed by the line under it. Settings' side
  keys row is one stop too: its slider carries the title and the value.
- **Keyboard and mouse.** The guest has a hardware keyboard and a mouse
  (virtio-input devices, plugged and unplugged at run time) while iOS has the
  hardware. Every key goes to Android as its position (the usage on the HID
  Keyboard/Keypad page), Android owns the layout and the repeat, and Andarium
  keeps no key command or reserved combination: what iOS keeps for itself
  (Command-Tab, Command-H, the Globe key) never reaches the app. The display
  holds the keyboard focus, which shows no software keyboard, and gives it up to
  a sheet, an alert or the bug report's share sheet while one is open, so
  Andarium's own text fields take the keys then and a sheet without a field
  takes them from the guest all the same. The keyboard is plugged while iOS
  reports one and by the first key that goes down, and unplugged 3 s after the
  last report or key and once no key is held (`HardwareInputPolicy`). The system
  pointer is the guest's mouse on an iPad: Android draws its cursor and the
  system pointer is hidden over the display. The mouse is plugged once iOS
  reports one and the person has moved it over the display, clicked or scrolled,
  so a mouse the Simulator reports without one being there plugs nothing; the
  pointer's position uses the touchscreen's range and its buttons and scroll are
  the mouse's, once the guest has registered the pointer (runtime API 35 reports
  the registration of the keyboard and of the pointer and publishes both off
  when a boot ends); until then, and for good on a kernel that never registers
  it, the system pointer's clicks are touches and its use only plugs the mouse.
  The devices need a kernel that follows configuration changes (the hot-plug
  topic of the virtio-input devices), which the accepted kernels have; on a
  kernel without it they plug and nothing sees them, and input sent is
  dropped. A touch of the pointer is the
  mouse's or a finger's from its beginning to its end. An iPhone has no pointer
  to give the guest, and Settings' "Use the pointer as touch" (off for a fresh
  install, kept as `PointerPreference`, absent on an iPhone) leaves the guest
  without a mouse so that the pointer's clicks are touches. An Android
  application that captures the pointer lights an LED on its mouse; the
  application then asks the scene for the pointer lock and sends the mouse's raw
  motion, buttons and scroll from Game Controller, and where iOS refuses the
  lock (a window that is not full screen) the raw motion goes on while the
  pointer is over the display (`PointerCapture`); the capture waits while a
  sheet or an alert is up and ends with the guest's boot. Leaving the front, the
  end of a run, a sheet, a keyboard that goes and the window losing key release
  every key and button and end the pointer's contact; the devices exist only
  while a run goes on, and plug once the guest's console has answered
  (`KeyboardMouse`). Caps Lock is Android's: the application taps it once before
  a key when iOS's state differs from the light Android reports
  (`CapsLockReconciler`). Android hides its on-screen keyboard while it has a
  hardware keyboard.
- **Resolution.** Home's Guest system section has a Resolution row: the pixels
  the guest's display will have, and the end's name where the choice is an
  end (Native, Fastest), with Change opening the list of every choice with its
  pixels and density. The choices (`ResolutionChoices`) are 1.0, every 0.5 step
  that is at least a quarter below the screen's native scale, then native. The
  guest's pixels are the display's points times the choice, rounded down, and
  its density is 160 dpi a point of choice (`GuestDisplayLayout`), so
  Android's interface keeps its size at every choice. The row states what the
  next start gives: the display is the window less the session's safe area
  (`SessionDisplayArea`, read by `DisplayAreaProbe`; on a folding display the
  session plan's guest, `SessionPlan`), and follows a window as it resizes. A
  choice applies at the next start. Native is stored as the symbol
  and follows the screen, and a stored number that is no choice of this screen
  goes to the nearest one. A person who never chose gets the choice nearest 1.5
  (240 dpi) where the system holds the application to 4 GiB of memory or less,
  else the choice nearest 2.0 (320 dpi), which is native only where native is
  that near (`DisplayOptions`). The Retina mode an earlier version stored is no
  choice, so everyone coming from it gets this default; a choice made on Home
  is stored as a scale and stays. Native's host allocations count against the
  same iOS process limit as guest RAM; neither the graphics-memory estimate
  nor the memory default counts the display's pixels.
- **Background.** Unless a test's launch turns the modes off
  (`ANDARIUM_BACKGROUND_MODES=off`, which leaves Pause as the only mode and
  neither Home nor Settings with the section), Home's Background section (`BackgroundSection`) has "When
  you leave", a menu of the modes that work on the image (`BackgroundModeOffer`:
  Pause Android; Keep media playing where the media passes through; Picture in
  Picture where the system supports it, `HostDevice.supportsPictureInPicture`),
  with the mode in force under the title and its note under the panel. It is
  drawn only where there is a choice, below Performance. The choice is the
  guest's own (`Guest.background`, Keep media playing by default) and applies at
  the next leave; a stored mode that does not work on the device or the image is
  kept and in force as Pause, and a stored value that is no mode takes the
  default. In a normal session Settings has a
  Background section of its own, below the others and drawn where Home's is, with
  Home's row (`BackgroundRows`: the same view and words over the same stored
  choice, so the two agree). The choice can change while Android runs: the leave
  after reads it, the window is armed for Picture in Picture or let go of, and a
  call or a Pause Android has not obeyed stand across the change. The Preview
  screens `home-background`, `home-background-pause`, `home-background-picture`,
  `home-background-no-bridge`, `home-background-mac`,
  `home-background-mac-picture`, `settings-background-pause`,
  `settings-background-media` and `settings-background-picture` show it.
- **JIT.** A build on an iPhone or an iPad has a JIT status as the last group
  of Home's Performance section, below 120 Hz where that is offered, drawn only
  once a virtual machine exists and never on the Simulator, a Mac or a Vision Pro; there is no switch
  (`JitStatus`, one value, with the row in `Shared/JitStatusRow.swift`). An iOS
  device gives the JIT its executable memory only through a debugger attached to
  the process ([`docs/architecture.md`](../docs/architecture.md#executable-code)):
  the person opens Andarium from StikDebug, or attaches StikDebug to the running
  Andarium, with StikDebug's universal script, and the JIT turns on by itself.
  StikDebug spins until its request is served and the system ends it within a
  minute, so Andarium asks an attached debugger at once
  (`AppModel.prepareJitIfAttached`), on a worker, and Home does not wait for it:
  when it opens, when it becomes the active application with Home showing, when
  Home's group appears and at a start, and never while the guest runs. It asks
  once for each answer a retry could change. It prepares the memory for the
  guest, or for the guest Create offers when there is none yet, and the debugger
  leaves within seconds. The status is Off (nothing is attached, or a debugger
  left before it answered), Preparing, Active, Needs reopen or Failed (a debugger
  answered and the memory could not be prepared, for the rest of the process).
  The memory is prepared once per process and stays wired, whether a start uses
  it or not (the runtime's GPU plan counts it). The loader asks the runtime
  whether it holds the guest as it is (`jit_matches_prepared`, runtime API 49),
  so a change of memory that leaves the gadget cache's budget as it was keeps
  the status Active, and a change that does not (the vCPU count) says to close
  Andarium and open it from StikDebug again, until the value is set back. A row
  with a step opens the wiki's JIT page. Where StikDebug can be opened
  (`canOpenURL`; `stikdebug` is among `LSApplicationQueriesSchemes` in every
  build), an Off row has "Turn on JIT" under it, on Home with no guest running
  and in no other state. The control opens
  `stikdebug://enable-jit?bundle-id=<own>&pid=<own>&script-name=universal.js`
  (`StikDebugRequest`; the bundle identifier is read at run time, because a
  sideloading tool signs a copy under another one) and nothing else. The row
  says "Waiting for StikDebug" while Andarium reads whether a debugger is
  attached every half second, for at most 90 seconds, only while Andarium is
  the active application and Home shows with a virtual machine
  (`JitStatus.call`, `AppModel.turnOnJit`); the 90 seconds hold whether or not
  the system says that StikDebug was opened. The first attached read prepares
  the memory as above. A return to the front serves an attached debugger
  first, then goes on with the wait; leaving Home, erasing the virtual machine
  or a start (which boots on the interpreter engine as ever) ends it. A
  deadline or a call that could not be made ends it with "StikDebug did not
  respond. Try again." (read out by VoiceOver, still opening the JIT page) and
  the control again, until StikDebug can no longer be opened. A Debug build
  offers the control too, but asks a debugger only as `ANDARIUM_JIT_DEBUGGER=1`
  says, so there it times out unless that is set; the control completes in a
  Release build. A start on an Active status boots on
  the JIT engine (with "Preparing JIT" on the boot screen while a request it
  caught is under way); otherwise it boots on gadgets, and says nothing,
  because the row said so before. No
  request is made while no debugger is attached, and a debugger that vanishes
  unanswered is a start on gadgets, never a crash. A debugger is asked only
  where it serves the request, which an attached lldb would not (the request
  stops every thread): a Release build asks any attached debugger unless the
  launch says `ANDARIUM_JIT_DEBUGGER=0`, which is how a developer runs a Release
  build under Xcode; a Debug build, started from Xcode with lldb attached, asks
  only when the launch says `ANDARIUM_JIT_DEBUGGER=1` (the test harness's
  stand-in debugger does). A harness launch states its engine:
  `ANDARIUM_JIT=0` or `KERNARIUM_EXECUTION_ENGINE=gadgets` keeps the gadgets and
  tells an attached debugger to leave, and `ANDARIUM_JIT=1` requires the JIT and
  logs why when a start ran without it. Every start states the engine it runs
  on to the runtime, so `KERNARIUM_EXECUTION_ENGINE=jit` asks for nothing
  beyond what a debugger prepared. The JIT compiles every process's code
  again for itself
  ([cold code](../darwin/cpu/arm64/jit/README.md#cold-code)), so an Android
  guest's boot, application launches and background work run several times
  slower than on gadgets, and a long single-process computation runs faster.
- **AOT.** Android's system libraries and boot image run from machine code
  translated ahead of time
  ([`docs/architecture.md`](../docs/architecture.md#ahead-of-time-code)). A
  build that embeds `UmlArm64Aot.framework` (what Acknowledgements reads) starts
  every Android with it, on the JIT and on gadgets alike, and Home has no
  control for it. The boot request states the release to the emulator, which
  enters the component for the release it was made from
  (`TranslatedLibrariesStart`); the notices of the translated libraries are the
  page "Translated system libraries" under the Android Open Source Project in
  Acknowledgements. Only a harness launch keeps it out of a run:
  `ANDARIUM_AOT=0` makes the boot request keep the release out of the launch
  (`android_aot_disabled`,
  [Kernarium](../Kernarium/README.md#automation-runs)), and Android runs on the
  engine alone, as in a build without the framework. The value an earlier
  version stored for its switch (`andarium.translatedLibraries`) is not read
  and stays where it is. Each start writes what it chose, and the engine it
  ran on, beside the session record (`start.txt`, `StartRecord`), kept with
  it at the next launch, and a bug report carries both as
  `andarium/start-current.txt` and `andarium/start-previous.txt`:
  `translated-libraries` is `on`, `off` or `unavailable` (a build without the
  framework), and `engine` is `jit` or `gadgets`, whichever ran: a start that
  found the JIT not prepared says `gadgets`. A record of an
  earlier layout (`uml-start 1`) has no `engine` line, and its
  `translated-libraries` may say `not-used-with-jit`, the word a start on the
  JIT used while the JIT did not use the translated code. The
  record names the process and the second of its start, and is a session's
  only when that session's record names the same process and began no earlier;
  a choice whose start left no session record is copied as
  `andarium/start-current-unmatched.txt` or
  `andarium/start-previous-unmatched.txt`, and the session records are always
  copied.
- **Motion.** The guest has the device's accelerometer and gyroscope wherever
  the device has them, with no setting and no permission. An iPad app on a Mac
  and the Simulator have none, so nothing is read there, and Android still
  lists both sensors. The host reads a sensor only while the guest is in front
  and an application in it uses the sensor, and sends samples over private
  vsock port 5556 from the process's one Core Motion manager, which is never
  released (a released manager crashes inside Core Motion). A failure of the
  device's sensors stops them and keeps the connection, which also carries the
  orientation; they are tried again when the guest's demand changes or the
  application next updates the session. The system image must include the
  [motion sub-HAL](../android/lineage-24/README.md#motion-sensors).
  The magnetometer, for an image that lists it (the `compass` host feature),
  is Core Motion's calibrated device-motion field with Core Motion's accuracy
  as Android's, read while an application uses it, with no setting and no
  permission. Core Motion's request to move the device for calibration is no
  failure; a start that delivers nothing in 5 s without that request, or any
  other Core Motion error, turns it off for the rest of the run, where the
  accelerometer and gyroscope are tried again as above. A run ends with the
  foreground, a changed mount or a restart, not with a reconnect. From iOS 27.2
  a motion status of denied or restricted hides it from the guest; nothing is
  requested. A launch with `ANDARIUM_COMPASS_READOUT=1`
  prints, at most about twice a second, the Core Motion sample behind the
  guest's field with iOS's own attitude and heading.
- **Text messages.** The Developer section of Settings has Send text
  message… under ADB over network, in every build configuration, while Android
  runs in a normal start (`Capabilities.device`). Pressed, the row closes
  Settings and a bar rises over the running Android, above the keyboard, which
  does not move Android. While an iPad's keyboard floats or is detached, the
  bar goes by the keyboard's own frame, its suggestions and handle included
  (`TextBarKeyboard`): it stays at the bottom unless the keyboard covers it
  there, then sits directly above the keyboard if the whole bar fits below the
  top safe area, and otherwise stays at the bottom. The frame is the keyboard's
  notification, asked for again after the screen turns (never while an input
  method is composing, and only of the bar's own fields), and the keyboard
  layout guide's top once the keyboard has been dragged
  (`UndockedKeyboardReader`). The bar has a
  title (the row's symbol, "Text message" as the heading VoiceOver starts on,
  and a line saying Android receives it as an incoming text) with Close, a
  sender (the last one used, else Andarium; it is cleaned before it is judged),
  a message box, which alone asks iOS for a one-time code, and Send. While a
  message is being sent the fields refuse edits and keep the keyboard. The
  session owns the bar (`TextMessageState`): a send that is under way ends
  with the run, and its late answer is dropped. Send waits while Android is
  paused for lack of space, and the keyboard goes while it is, so the pause
  card does not cover the bar's title. The words say only what is known: that
  Android took the message, already had it, did not receive it, did not confirm
  it, or cannot tell, and VoiceOver hears them. Sending again, within the run, a
  message that Android did not confirm asks about the first send instead of
  handing it over again (`GuestSms.Retries`); "not sent" is said only of a first
  send. When a message may have arrived, the bar says so, also the next time it
  opens after a session that ended before a send's result was shown, and sending
  it again is then a new message (`TextMessageNotice`). Sixteen messages waiting
  for Android to confirm them refuse a new draft until Android restarts. Each
  message goes to the guest over vsock port 5560 (`GuestSmsChannel`), not over
  adb. The sender and text rules and the limits are `GuestSms`'s; the system
  image must include the
  [SMS service](../android/lineage-24/README.md#text-messages). The row does
  not check for it: a running image without the service leaves the connection
  unanswered, and the bar says the message was not sent after about 5 s.
- **Free space.** Free space is the space a write can use (`HostStorage`,
  `statfs(2)`), the one figure the watch, the start and transfer checks and
  every screen use; it leaves out the purgeable space iOS Settings counts, so
  Settings may show more. Once Android has booted a normal start, the
  application reads it (`RunSpace.nextCheck`: every 2 s near the limit, every
  30 s on a roomy device) and pauses the guest below 1 GiB
  (`RunSpace.pauseBelowBytes`), before the data disk can fail to grow. A full
  volume holds the guest's disk I/O until it has room instead of
  failing it ([kernel contract](../kernel/common/README.md#block-devices-and-filesystems)),
  and the pause stays the guard. The pause is the runtime's
  suspension with the storage written back first and the RAM kept in the
  process: no image of it goes to the device that is short of space
  ([lifecycle](../docs/architecture.md#guest-lifecycle)). The suspension is
  confirmed by the guest's processor time standing still (`SuspensionCheck`);
  a guest that does not hold still is woken and suspended once more, and one
  that still runs is left running behind a screen that says so and offers
  Shut down and Check again, never Resume. A paused guest is asked nothing and
  no lifecycle edge wakes it, the background included: the application stays
  resident rather than hibernate. Settings closes and an adb operation and ADB
  over network end. A screen over the session offers Resume, which reads the
  space again and wakes the guest at 1.5 GiB (a start's reserve,
  `RunSpace.resumeAtBytes`) or more, and Shut down, which wakes the guest and
  has Android power off. The thresholds and the pause itself are
  [GuestHostCore](../GuestHost/README.md), shared with Kernarium; the reading
  comes from `AppEntry.makeModel(freeSpace:)`, which a test replaces.
- **Statistics.** The session's capsule and Settings' Stats rows show the
  runtime's readings ([`Kernarium/README.md`](../Kernarium/README.md#statistics)),
  read only while a view shows them, the application is active and the guest
  runs (`StatsSampling.isWanted`). Memory is the guest's in use against its
  size, and VRAM the host GPU's usage against the guest's budget
  ([`docs/graphics.md`](../docs/graphics.md#device-memory-budget)), a dash
  without one; each has a bar of its share, orange from 90%. The readings go
  on every second, but one reaches the views only when it draws something
  other than they show (`StatsPublishGate`, `Readout.Drawn`: the figures as
  written, the bars to a thousandth and the sparkline's slots), so a steady
  guest redraws nothing; the harness's console report prints every reading.
  Settings' Show on screen is kept for the install and restored at launch,
  off on a fresh one
  (`StatsPreference`, its own stored value beside `DisplayOptions`). A launch
  with any launch setting is a harness's and starts with them off, so a
  measured run never inherits the overlay; `ANDARIUM_STATS` (`1` or `0`) states
  the value. Such a launch keeps nothing, and neither does one that states
  the resolution, so what the person stored stays (`PreferenceKeeper`).
- **Graphics memory.** The runtime counts the graphics allocations the host
  refused the guest ([`docs/graphics.md`](../docs/graphics.md#device-memory-budget)).
  While a normal session runs in the foreground the model reads the count every
  2 s, with or without a statistics view (`AppModel.refreshGraphicsNotice`), and
  a rise shows `GraphicsNoticeBanner`: a banner that takes touches only
  where it is drawn, dismissible and gone after 30 s. It tells the person to
  swipe a broken app away in Recents, which restarts the process that lost its
  graphics. `GraphicsNotice` decides: the first reading is a baseline, and
  refusals less than a minute apart are one burst, which shows one notice
  whether or not it was dismissed. Recovery runs no app and is not read. In the
  same loop `GraphicsReclaim` frees the budget silently: when it stays nearly
  full or the guest is refused, it ends the cached background app that holds
  the most, over the guest's shell. It acts only on a holder the guest kernel
  names by process, never on the foreground, visible, perceptible or home app.
  It stands down while the guest's own low-memory killer reclaims the budget
  (`guest_reclaims`, runtime API 29), which is then the only one that ends an
  app.
- **Network denied.** While the application is active and has a guest, the
  model watches the system's network path (`NetworkAccessWatcher`, an
  `NWPathMonitor` that calls back for a change of the path alone and makes no
  request). A path unsatisfied because iOS denies Andarium cellular data or
  Wi-Fi shows one notice per cause, a card on Home and a banner in a session
  (`NetworkWords`), with Open Settings and a dismissal that holds until the
  path has been allowed; no network at all, an inactive VPN and the Local
  Network permission are not this notice. The runtime is told which denial is
  in force (runtime API 36), and the session record notes it beside the counts
  of the guest's network (`NetworkRecord`), which the bug report carries in
  words.
- **Memory low.** The runtime answers iOS's memory pressure itself
  ([`docs/architecture.md`](../docs/architecture.md#memory-and-executable-code))
  and the session record keeps its level. The application shows no notice for
  it at any level and registers no handler for it: the level is the system's,
  not a measure of how near Andarium is to its own limit. The notices of a
  session share one column, which scrolls when they are together taller than
  its room.
- **Notices over Android's screen.** The network, graphics memory, heat,
  camera, location, app opening and app failing to open notices, the card that
  says Android is paused for lack of space (`LowSpaceOverlay`), the card that
  asks about Android's screen reader (`ScreenReaderCard`) and the card that
  covers the screens while a task runs (`BusyOverlay`) are read over a
  screen the person cannot choose, in a session the one Android draws, so each
  is an opaque card,
  the colour of the app's other cards with no glass under it, a hairline edge
  (one point with Increase Contrast) and a soft shadow, and its second line is
  the text colour at 62% (75% with Increase Contrast), the text message bar's
  second rank, not the system's secondary grey (`View.noticeBacking`,
  `noticeTitleText`, `noticeBodyText` and `noticeLineColor` in
  `Shared/NoticeBacking.swift`). The words on a bordered button are a deeper
  shade of the accent than the system's, on the system's fill
  (`noticeButtonWords`), and a prominent button's fill in dark mode is the
  accent's light-mode shade under its white words (`noticePrimaryButton`). Every
  word reaches 4.5:1 over any screen. A notice added over Android's screen takes
  the same modifiers. Glass stays on the side keys and the statistics capsule.
  The preview draws the six notices in one column
  (`-screen session-notices`) over a white, a black or a photo-like Android
  screen (`-androidScreen white|black|photo`).
- **Session ends.** The runtime records how each session ended
  ([`docs/architecture.md`](../docs/architecture.md)). The next launch keeps
  that record as the previous session's (`PreviousSession`) and, after an end
  that was neither Android's own nor a stop, Home shows a notice with its cause
  (`SessionRecord.notice`). A bug report carries the previous process's record
  for the whole life of the process, and beside it the last earlier run of
  this process (`RunRecord`), kept apart from it. At launch, an earlier run
  the process before left is not this process's: it becomes the previous
  session's when that process left no other record (a failed start whose
  pause was saved), and is dropped otherwise (`PreviousSession`). The runtime writes the record without the serial
  number, the adb key and the time zone the launch stated and without any
  hardware address in its colon spelling, so neither the bug report nor the
  previous session's copy has them.
  `ExitReports` keeps the exit and diagnostic reports
  MetricKit delivers beside the records. The record's stall slot (`StallRecord`)
  says when the guest's vCPUs stopped running on the host and what the host was
  doing; the bug report carries it in words, with the guest's `/proc` counters
  (`GuestProcFiles`), which adds at most 10 s in all to a report and says per
  file why one is missing. Everything Andarium keeps or copies of a session is
  bounded: a record longer than the runtime writes (16 KiB at most) is not read
  or copied, and a line says so; a report of the stalls is under 80 KiB per
  session whatever a record claims; and MetricKit reports are 30 at most, of
  1 MiB at most each.

## Android operations

Andarium is the adb host for its one guest. The runtime opens a connected
stream socket to the guest's vsock port 5555
(`kernarium_runtime_loader_connect_vsock`), so adbd is reached by no other
process and through no listening socket of the device's unless ADB over network
is on. `AndariumCore/Adb` speaks the protocol.

- **Key.** `AdbKeyStore` keeps one RSA-2048 key per guest in the Keychain, this
  device only and not synchronized. Its public key goes in each boot request
  (`android_adb_public_key`), which adbd authorizes for that boot.
- **Android's screen reader.** In a normal session, the Accessibility section,
  last in Settings, turns Android's screen reader (TalkBack) on and off by
  editing `enabled_accessibility_services` and `accessibility_enabled` in one
  adb shell command that reads the list it writes, so every other service the
  virtual machine has on stays on (`ScreenReader`, `Capabilities.screenReader`).
  Each command acts on the foreground user (`--user`), checks that lookup and
  the live list (split without pathname expansion; a list that is not a list of
  services is refused before anything is written), and fails when any write or
  the delete fails; another user's own setting stays as it is. Its reply, like a
  read's, is exactly the report `ScreenReader.parse` defines, ending with its
  terminator, and the screen reader is on only where the list names it and
  `accessibility_enabled` is on: any other reply is "couldn't check", never a
  state, and a change that left the two apart is not a change. Opening Android's
  Accessibility page needs a shell result with status 0. A change, a read it
  asks for and the opening of that page are the session's operations: the
  session's end (a power off, Android's own restart) cancels them, they ask
  nothing of Android once it has ended, and nothing they report reaches the next
  session. The switch follows what Android reports while Settings is open
  and, while VoiceOver runs, every few seconds. While VoiceOver runs and the
  screen reader is off, a card over Android says that VoiceOver cannot read
  Android's screen, that the screen reader can and how to come back (touch the
  side keys, on the edge they are on: the keys report their side as they move;
  open, or in the cover's column or the deck, they name no edge), and
  asks; nothing turns the screen reader on but the person's own action, and
  turning it off, in Settings or in Android, ends the asking for the run.
  Turning it on says so with the way back, and so does the first read of a run
  that finds it on already while something covers the display; where the
  display takes VoiceOver's focus its own words carry it, and its hint ends with
  the way back. The card that says a system has no screen reader shows once per
  run, not once per virtual machine. The system image carries TalkBack and
  eSpeak NG ([Android README](../android/lineage-24/README.md#accessibility)); a
  virtual machine whose system has none shows the switch as unavailable and the
  card says so.
- **Create bug report and Install APK** are in every build, in a normal
  session. Settings lists Install APK and the file browser first, above the
  statistics, and the side keys' tip adds a line saying where Install APK is
  exactly where the row is offered (`Capabilities.offersApkInstall`). A bug
  report is Android's zip with Andarium's session records and
  MetricKit reports added under `andarium/`, the application's container paths
  taken out (`BugReportAttachments`); a zip that cannot be amended safely is
  shared as Android made it. An install streams the file to the package
  manager in pieces that never outlive their read (`FileChunkReader`). It
  reads the file's size once the coordinated read has the file, and refuses
  before the first byte when the device (`TransferRoom`) or the virtual
  machine's data partition lacks room for the app and its reserve
  (`InstallRoom`), or when the file is a single .apk of 4 GiB or more, which
  Android cannot install (`InstallRefusal.tooLarge`). The first attempt is
  always the plain install. When Android's own answer is the refusal of an app
  built for a much older version (`INSTALL_FAILED_DEPRECATED_SDK_VERSION`),
  and for no other answer, an alert asks whether to install it anyway, and
  Install anyway sends the same file again with the package manager's
  `--bypass-low-target-sdk-block`, once (`LegacyInstallFlow`). Nothing else in
  Andarium sends that flag, and the choice is kept nowhere.
- **An app in parts** installs from one file: .apks, .xapk or .apkm, never
  .zip, and an .aab is refused. The file is recognised by its content, not its
  name: an APK under one of those names installs as an APK, and a file that is
  not a ZIP, or is cut short, is damaged. It is read in place, never unpacked
  or copied, under bounds on what a hostile file can ask for (the entry count,
  the sizes, and the time, which a cancel ends; `ZipArchive`). The APKs inside
  are never opened. A bundletool .apks is read through its table of contents,
  and the Android and the processor of each variant and APK are matched as
  bundletool's matchers do, from the values and the alternatives each lists:
  exactly one variant must fit the guest, and a sibling made for a newer
  Android that the guest has excludes a variant (there is no falling back
  across it; a level a variant does not state is 0). A processor or any other
  restriction the reader has no name for, in a list of values or of
  alternatives and whatever its wire type, never means no restriction: it
  leaves its variant or APK out, and targeting it does not weigh on an APK
  that would be installed (a graphics API, a device tier) refuses the file. A
  variant for several processors together (the standalone builds of old
  Androids) or for a density is not weighed and is not chosen. A table that
  states a singular field twice, more than one SDK value, or a processor as
  its own alternative is damaged. Each variant keeps its own description of an
  APK; a path described twice in one variant is a damaged table. The parts of
  the chosen variant were each matched to the guest by their own targeting and
  none is dropped after that. The one variant installed
  has the splits of the processor the guest prefers, and a universal .apks
  installs as one APK; a table that cannot be read, or names no variant for the
  guest, is a damaged file and nothing is guessed from the names. The slices of
  the table's install-time asset packs go in the same session, as `bundletool
  install-apks` does, when their own targeting fits the guest (a language or a
  density is not weighed: every such slice is sent; a slice with a texture
  format refuses the file, since the guest's formats are not asked, while an
  app's own texture splits are sent). A
  fast-follow or on-demand pack, or one the table does not say is install-time,
  is not installed, and the result says the app's data was not all copied.
  The other layouts are
  classified by entry names and the container's own metadata. The parts go
  into one install session over the same connection, each read from the
  archive as it is written and checked when it ends; a session that was not
  committed is abandoned on a fresh connection when the install fails or is
  cancelled (not when the guest is gone or the session's creation was not
  answered, which leaves it to Android), and the older-app retry opens a new
  session with the flag. Only the package manager's whole answer being
  `Success` installs. Each APK inside is held to the 4 GiB limit; the file
  itself may be larger, and its footprint does not grow with it. A file with
  encrypted entries, no app, or parts that do not fit together is refused, and
  nothing is installed. The OBB files of an .xapk, or an .apkm that lists
  them, are copied once the app is in, to `Android/obb/<package>/` of
  internal storage and nowhere else, and only for a package the package
  manager has checked against the base APK: the session is created for the
  package the file names. Each goes to a hidden partial name as an import
  does, covered by the same ledger, and is moved into place only after it has
  been verified. Other data in the file (`Android/data`, say) is not placed.
  The copy has its own Cancel, and a stop or a failure in it leaves the app
  installed, with a result that says its data was not all copied. That
  result is a warning, not a success: the caution symbol in the caution
  colour, and a title of its own (`ApkInstallOutcome.words`).
- **Old app compatibility** (Settings > Apps) makes Android run one app built
  for an Android before 4.0 more like the older versions did, for an app that
  crashes. The image's `kernarium_oldapp` command lists the
  installed apps it can apply to and writes the switch
  ([`android/lineage-24`](../android/lineage-24/README.md)); `OldAppCompatibility`
  in `AndariumCore` is the only code that knows its words and its output, and
  everything else sees `OldApp`, `OldAppListing` and `OldAppWrite`. The
  Settings row exists only in a normal session, once a listing has found an
  app. Andarium lists once at the start of every run, with Settings closed,
  again after an install and each time the page opens; a listing that is
  older than a change the page made is dropped. The page's switches are off
  while the virtual machine cannot be asked (Recovery, paused for space). An image without the command, one
  that answers `list` as a usage error, or one that speaks a version of its
  listing this Andarium does not know, offers nothing. Turning the switch on is
  always asked; turning it off only when the app is open (`pidof`; the command
  does not say), and the image closes the app either way. A change the image
  does not take is said, and the list is read again. After Install anyway of
  an app that Android refused for a level below 14, the install card says where
  the switch is when the listing taken as the file went again and the one after
  the install differ by an app: the card's detail gains two sentences. The
  switch is the person's choice per app; Andarium keeps nothing of it.
- **Add to Home Screen** (Settings > Apps) puts an Android app's own icon and
  name on the iOS Home Screen, through Apple's Shortcuts. An App Intent
  (`OpenAndroidAppIntent`, `Shared/AndroidAppIntents.swift`) has one entity per
  launchable app, `AndroidAppEntity`, identified by the `package/class` of its
  launcher activity, so an icon made before Android was erased finds its app
  again once the app is reinstalled. A held tile in Shortcuts adds the icon; the
  row opens a chooser and a guide with Apple's Shortcuts button. There is no URL
  scheme, extension or shared container: the intent runs in Andarium's process.
  The list comes from the image's `kernarium_apps` tool
  ([`android/lineage-24`](../android/lineage-24/README.md)) through
  `AndroidAppsTool` and `AndroidAppRefresh` in `AndariumCore`, and is cached by
  `AndroidAppStore` (catalog, icons, and a small record per icon that survives
  an erase), so the tiles and the chooser answer while Android is off. The
  automatic listing of a run is its first: it is made 60 s after Android
  reports its boot complete, so that nothing starts in the guest while it
  settles, and again when a pause for space, or the application's being away,
  kept it from being made and is over. Earlier asks come from opening the chooser, from an installed app, from
  a launch that found its app missing, and, at once and with its app still
  opening, from the request that began the boot for an app the cached list does
  not name. The row is offered in a normal session until a listing finds that
  the image has no tool. A Mac and a Vision Pro have no Home Screen: there the
  intent runs, but the apps are no entities, nothing is written to Spotlight,
  the tiles are not told of them, and Android is asked only when an app is
  opened by name: every open takes one listing, with no icons, before it
  resolves the app, and a launch that found its app missing lists again to
  learn why. The guest is asked for one listing at a time. An icon
  is stored only as a picture the host drew itself (`FlatteningAppsTool`), and a
  label as the tool's own sanitising makes it, whatever the tool or the cache
  file says.
  A request from an icon follows the Start button's rules (`AppOpenPlanner`): a
  running Android opens the app once `AndroidAppReadiness` says it is ready
  (setup finished for the foreground user; for a request that began the boot or
  arrived during it, the home screen's first resume observed, and once the boot
  is over another app in front is no obstacle; a launch that was sent is never
  sent again), a stopped one is started, and a
  start that needs the person's answer (an unfinished update, too little space,
  a restore under way) waits for it in a card above Home's notice; a request
  during an erase is dropped. The request is in memory only and Don't open
  drops it. A failure is a banner over Android. The switch on the chooser governs Spotlight (Search) only: every
  write to the index takes one ordered path (`AndroidAppsIndexWriter`), judged
  against the switch and the catalog as they are when it runs, and a launch
  finishes a write that failed. The tiles, the entities and the Siri phrase do
  not follow the switch. Shortcuts shows a tile for each app from iOS 27 only,
  so the host offers the feature from there
  (`IPadAppHost.offersAddToHomeScreen`): an iOS 26 host is treated as a Mac or a
  Vision Pro is, and the entity, its query, the action and its automatic
  shortcut are all declared `@available(iOS 27.0, *)`, so Shortcuts lists no
  Android action before it, the Find action the system makes for an entity
  included (`andarium-open-intent-availability` reads the declarations and, for
  a built application, its extracted App Intents metadata). The feature is in every build
  configuration. Tests:
  `AndariumCore`'s `AppOpen*`, `AndroidApp*` suites, the hosted
  `AndroidApps*Tests` and the preview's `AddToHomeUITests`
  (`-screen add-home-*`, `Preview/AddToHomePreview.swift`).
- **File browser** in Settings browses the guest's internal storage
  (`/storage/emulated/0/`, the guest Files app's root) and imports and exports
  files over the same channel, in a normal session and whatever the guest's USB
  debugging setting is, since adbd serves the application's key either way
  (`Live/LiveGuestFiles.swift`, `AdbSync`, `GuestFiles`). On a page 520 pt or
  wider the list has Name, Modified and Size columns; Modified is as wide as the
  widest date the language writes, English's width at least, so a date stays on
  one line and Name gives up the room (`FileDateProbe`). One transfer runs
  at a time; Install APK and Create bug report wait for it. An import is
  written to a hidden `.andarium-*.part` name beside its destination and moved
  into place, so a stopped or failed one leaves nothing and a Replace keeps the
  original until the new file is whole. A partial file that the guest's abrupt
  end or iOS ending the application left behind is removed by the next boot
  that may find one, whatever its folder and with no import or open Settings
  needed: the boot looks when an import did not end cleanly, when an older data
  disk was put in place (a snapshot or update restore), and on the first boot
  of a guest an earlier version made, and an ordinary boot does not
  (`PartialFileSweep`, `PartialSweepLedger`). An import in progress is never
  touched. The move's own shell command then has
  the guest's media index complete the file's row (a file the shell user
  writes has only a pending one, which MediaStore keeps from other apps).
  A transfer stops when the application leaves the foreground, and its files
  say so. Turning USB debugging off restarts adbd, which ends a transfer in
  flight: it fails, and Try Again runs it whole. Android reports its boot done
  before internal storage is mounted, so the browser is unavailable until a
  check in the guest finds the storage mounted, writable and holding a
  standard folder (`InternalStorage`); nothing is imported or exported before
  then.
- **ADB over network** is off at every run and never persisted, and is
  available only while the guest's USB debugging is on. `AdbNetworkBridge`
  listens on IPv4 TCP 5555 and relays each client to a fresh vsock stream,
  serving at most 8 at once; it understands no byte of adb, so the guest's adbd
  authenticates the client and Android asks to allow each new key. Every
  client is served alike wherever it connects from: a computer on the network,
  and a process of the device itself (another application, or adb on the same
  Mac when Andarium runs on that Mac) through 127.0.0.1 or the device's own
  address; `::1` is not served. A client is answered only while Android runs,
  which is while Andarium is in the foreground. A listener that ends on its
  own (iOS can end a listening socket while the application is suspended) is
  opened again when Andarium is active and the guest awake, never for a run
  that has ended, keeping the connections already made, and one that ends
  before accepting anyone is opened again three times at most, a second
  apart, whatever else asks for a listener meanwhile; when it cannot be, the
  switch goes off and says why.
  iOS asks for Local Network access once, through
  `NSLocalNetworkUsageDescription`. Nothing listens before the toggle.
- **Privacy.** The adb features add no required-reason API beyond the
  disk-space API with reason E174.1 (the start's own space check already uses
  it) and, for the file browser, the file-timestamp API: an import reads the
  date of a file the person picked (3B52.1) and an export sets the date of its
  staged copy inside the application's container (C617.1), so both keep the
  file's own date.

### Reporting a problem

A public problem report is a GitHub issue that gives the facts a report needs:
the version and build (Info on Home), the installation route and Apple ID kind,
the device and system, JIT, the settings changed and the steps.

A bug report is never attached to a public issue: an attachment is readable by
anyone and stays reachable after it is deleted, and Android's own report holds
what an Android device's report holds, account names, installed apps,
notifications, logs, the position while Location is on, and the installation's
serial number, adb key, time zone and eth0 address (never the Bluetooth values)
([installation identity](../darwin/device/block/README.md#installation-identity)).
The reporter sends it by e-mail from the application with Send feedback, which
attaches the bug report, and names the issue's number in the message so the two
can be matched. A build without a feedback address, a fork or a self-built copy,
has no Send feedback, and its reporter describes the problem in the issue alone.

## Acknowledgements

The application's Info screen lists every project it carries and shows its
copyright holders, license and full license text. The list covers what the
application itself links; components that ship only inside the Android image
are attributed by the image's NOTICE files. The list is the bundled resource
`Andarium/Shared/Acknowledgements.json`, generated by
`scripts/acknowledgements.py` from the verified dependency sources and the
kernel's license files (never fetched; `--verify` compares the resource with
them). A tooling test fails when the Andarium project embeds a framework, or the
iOS device prefixes it links (GPU, network) declare a component, that no entry
covers ([`docs/testing.md`](../docs/testing.md#andarium)). Adding a library therefore
means adding its entry to the script's table and running it. Magisk and BusyBox,
which the Android release carries only with root, are listed only where the
release the application carries has root (`requires_root`, answered from
`AppModel.rootAvailable`): Magisk's page holds the GPL-3.0 text, which the
generator takes from two upstream projects' own copies and refuses unless they
agree, and each page says where the source of both is available (the Magisk
project, at the tag of the version the release carries). The resource records
the digest of the `licences.json` it was generated from
(`generated_from.aot_licences_sha256`), and an archive build refuses a list
whose digest is not the accepted AOT artifact's, or whose Translated system
libraries entry (text, parent and required framework) is not the one that
artifact's notices produce: run `scripts/acknowledgements.py` again. The
machine code translated from the Android libraries (`UmlArm64Aot.framework`)
carries its own notices: the generator reads the AOT artifact's `licences.json`
(`--aot-artifact`, else the accepted artifact installed below
`.build/android/aot`) and lists each distinct notice once as "Translated system
libraries", a page opened from the page of Android Open Source Project, with the
paragraph the application's code carries above its row, in an application that
embeds the framework only.

## Languages

Andarium is in English, Simplified Chinese, Traditional Chinese (Taiwan usage)
and Japanese, and follows the language of iOS and the per-app language setting.
The strings are String Catalogs in `Localization/` (screens, permission texts,
What's New notes) and in `AndariumCore`'s resources. The JIT texts are their own
catalog, table `JIT`. The texts of Send feedback and Follow developer on X are
catalogs of their own, tables `Feedback` and `FollowX`, built only where their
feature is compiled in (`EXCLUDED_SOURCE_FILE_NAMES` in
`Config/Andarium.xcconfig`). English is the key (a readout or a
joined list has a named key whose comment says which readout it serves), and
the person's virtual machine is "virtual machine" in English, 虚拟机, 虛擬機器
and 仮想マシン, and its storage is 存储空间 in Simplified Chinese; the name of
iOS's own Settings page there keeps Apple's 储存空间. Chinese says 你 and writes no space next to Latin text; a
number keeps its space before its unit. Bug report and session record text, log
lines and technical names stay English. Text shown on a card, an alert or an
overlay passes `String.keepingTogether`, so a number stays with its unit and a
quoted Chinese or Japanese name is not cut across two lines (up to
`String.quotedNameLimit` characters, the longest the catalogs carry, which
`LineBreaksTests` checks against them). The note under a row's title is shown
whole: the row grows to the lines a translation or a narrow window needs.

`scripts/localization.py check` is the catalogs' gate. After a build with
`SWIFT_EMIT_LOC_STRINGS=YES`, `scripts/localization.py sync --check
--stringsdata <DerivedData>` fails on a key the code uses and a catalog lacks,
or the reverse, and on a key of no text (a title written as a literal `""`;
a label closure with `Text(verbatim: "")` has none). It runs on a development
build made with `FEEDBACK_ADDRESS=feedback@example.com` and
`FOLLOW_X_HANDLE=example_handle` (the output of
`Andarium` and `AndariumPreview` together; one without a feature has none of
its strings and fails). A
string no catalog reaches (a `String` built in code) shows as English under
Xcode's Accented Pseudolanguage, so a run with it on is part of adding a
screen.

## Automation

A harness launch (`xcrun devicectl device process launch`, environment given
as `DEVICECTL_CHILD_` variables) reaches a state without touching the screen.
The names are the application's, in `Live/LaunchEnvironment.swift`;
`AndariumCore` knows the settings
(`LaunchOverrides.Setting`) and not the names. The `KERNARIUM_` names mean what
they mean in Kernarium; the automation Android runtime
(`package-ios-frameworks.sh --runtimes android --android-automation`)
additionally reads `KERNARIUM_ANDROID_ADB_AUTH`
([`Kernarium/README.md`](../Kernarium/README.md#automation-runs)).
`KERNARIUM_DISPLAY_SCALE` (`native` or a number of guest pixels to a point)
states the resolution; the earlier `KERNARIUM_RETINA_MODE` (`1` native, `0`
one pixel to a point) is read where it is not stated.
`ANDARIUM_THERMAL_STATE` (`nominal`, `fair`, `serious` or `critical`) stands
for iOS's thermal state in the Simulator and in automation; only `critical`
reaches the guest as heat. `ANDARIUM_HEAT_LIMIT` (`1` or `0`) states
Settings' "When hot" for the run: `0` tells the guest nothing of the heat.
`ANDARIUM_HIGH_REFRESH` (`1` or `0`) states Home's "120 Hz" for the run.
`ANDARIUM_AOT=0` keeps the translated libraries (AOT) out of the run, whose
start record then says `off`; `1` changes no start, and
`run_ios_device_android.py` fails a run that states it when the
console's `Darwin AOT:` line says the blob was not entered, at the guest's
boot and again for the whole run, where every start needs a line of its own and
a console that was truncated or replaced after the boot check fails the run. A UI test's probe session (`ANDARIUM_INPUT_PROBE`) that states the thermal state
runs the thermal session against a stand-in for the guest's HAL, and its log
says what the guest would be told (`heat told <severity>`).
`ANDARIUM_FOLLOW_ORIENTATION` (`1` or `0`) states whether the guest follows the
device's orientation, where the device's idiom (an iPhone follows) would
otherwise decide. `ANDARIUM_SCREEN_AREA` (`safeArea`, `bottom` or `whole`), or
`-screenArea` as the preview reads it, states Home's "Screen area" for the run;
the stored choice stays, and a launch of any harness starts on the default and
keeps nothing.
`ANDARIUM_BACKGROUND_MODES=off` turns the two background modes off for the run
(`BackgroundModeAvailability`, read once at the launch), leaving Pause as the
only mode; any other value, and none, offers them. It states nothing else, so a
launch that states only it is still the person's own, and the Preview takes
`-backgroundModes off`.
`ANDARIUM_BACKGROUND_QOS` (`user-initiated`, the default, or `default`) states
whether the vCPUs run at the user-initiated quality of service while a sound is
lifted behind the screen; `default` leaves them as the system has them.
`ANDARIUM_AUDIO_CUSHION_MS` (a number of milliseconds, 3000 by default, at most
6000) states how much sound the output may hold ahead for the guest's media
behind the screen; `0` leaves the output as it is without the cushion, and the
policy tells it nothing. It keeps nothing, and a launch that states only it is
still the person's own.
`ANDARIUM_HAPTICS=0` plays none of the guest's haptics on the device for that
launch, as with the Haptics switch off, and leaves the stored switch alone; any
other value states nothing. A launch that states only it is still the person's
own. The device runners state it unless a run tests haptics (`--haptics`), and
a hosted test on an iPhone gives it as `TEST_RUNNER_ANDARIUM_HAPTICS=0`. It
silences the side keys' and rulers' own touch feedback too, which the Haptics
switch does not govern; a game controller's rumble is governed by neither.
`ANDARIUM_INPUT_PROBE=1` is the UI tests' launch: the session opens at once
with no guest behind it, and what the guest's keyboard and mouse would receive,
and the touches that reach its touchscreen, go to one accessibility element
(`inputProbeLog`) instead of the runtime; Settings carries a text field
(`inputProbeField`) that takes the keys a sheet keeps. The probe's guest
registers each device it is plugged; `unregistered` makes it one that never
does. The launch states "Use the pointer as touch" off, hides the tips (but for
`ANDARIUM_INPUT_PROBE_TIP=1`, which shows the side keys' tip anew) and keeps
nothing.
`ANDARIUM_OLD_APPS_PROBE` (`apps`, `refuse` or `none`), with the probe, gives its
session a scripted list of two made-up old apps in place of the image's command:
`apps` lists them (one on and open), `refuse` also refuses every change, `none` is
an image without the command.
`ANDARIUM_ANDROID_APPS_PROBE=1`, with the probe, gives its session the played list of
made-up Android apps that Add to Home Screen's preview screens use, in the cache and
the App Shortcuts, so that Apple's Shortcuts shows their tiles under Andarium.
`ANDARIUM_BLUETOOTH_LE=on` makes Bluetooth LE available for the run
(`BluetoothLEAvailability`, read once at the launch); any other value, and none,
leaves it off. It states nothing else, so a launch that states only it is still
the person's own, and the Preview takes `-bluetoothLE on`.
`ANDARIUM_BLUETOOTH_REPORT_SECONDS` (5 to 600; a Debug build only) prints the run's
Bluetooth report on the console every that many seconds while a normal run goes on
and once more when it ends, each line behind `Andarium bluetooth report: `.
`ANDARIUM_GUEST_INSTANCE=<name>` runs an isolated guest under
`Library/TestGuests/<name>`, for tests that need a fresh guest while the
ordinary guest or its pending update must be preserved. A file `free-space-mib`
in that directory, holding a number, stands for the device's free space in the
run's low-space watch while it exists, so a harness drives the pause without
filling the disk; a file `space-answer` there (`resume`, `shutdown` or
`check`) answers the screen over a paused guest once it offers that answer.
`run_ios_device_android.py --engine jit` runs the guest on the JIT, with the
stand-in debugger of `tests/integration/support/ios_jit_debugger.py` serving
the request that StikDebug serves for a person (`--jit-debugger none` shows the
fall back to gadgets); `--engine gadgets` states `ANDARIUM_JIT=0`, so that the
run keeps the gadgets whatever is attached.

On an Apple silicon Mac, `xcodebuild test -scheme Andarium -destination
'platform=macOS,variant=Designed for iPad'
-only-testing:AndariumTests/AutomationHoldTests` is the launcher, with each
setting given as a `TEST_RUNNER_`-prefixed variable. The test run ends the
application, so `TEST_RUNNER_ANDARIUM_HOLD_SECONDS` keeps the host up that
long. The opt-in test switches are in
[`docs/testing.md`](../docs/testing.md#andarium). The console lines the harness
reads are `Shared/ConsoleReport.swift`'s.

The container's `Documents` is the harness's; Andarium never deletes a file it
did not create. The guest is under `Library/Guest/` and is not the harness's to
write. A launch boots the system the build carries, so another release means
another staged build. iOS asks to allow local network access only when the
guest itself reaches the local network, and only a person answers; a harness
run that provokes it waits for the focus
(`run_ios_device_android.py --wait-active`).
