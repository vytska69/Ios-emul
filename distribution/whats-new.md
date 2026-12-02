# What's new

<!--
Shown to users in SideStore ("What's New") and on the Rolling release page.
Every change to the app adds a line here, in plain words for someone who just uses the app:
what they will notice, not how it was done. Changes made on the same day go under that day's
heading; a new day starts a new "## YYYY-MM-DD" section at the top. The newest sections are
published with each build (scripts/make-sidestore-source.py).
-->

## 2026-12-02
- Sound: when the emulated iPhone falls behind, the sound no longer jumps back a moment and replays; it drops out briefly instead.
- Fixed: now and then the emulated iPhone came up with no sound at all.

## 2026-12-01
- Sound: the emulated iPhone now has a speaker of its own that hands its sound straight to the app, instead of an emulated sound chip that needs every bit of sound on time. This should remove most of the crackles and gaps (on a new install).

## 2026-11-14
- Fixed: the clock in the emulated iPhone keeps the right time. It used to run about a minute an hour fast.

## 2026-11-12
- Fixed: the emulated iPhone no longer restarts now and then while it starts up on a busy device.

## 2026-11-11
- Changed: the emulator does less background work when nothing is waiting, which saves some battery.
- Fixed: the side and volume buttons work. The side button locks and wakes the screen, and holding it opens Siri. The volume buttons change the volume. Before, iOS treated every button as held down and ignored presses.

## 2026-11-10
- Faster: the emulator finds already translated code more often instead of searching for it.
- Faster: the emulated iPhone reading its clock and other system registers costs less.

## 2026-11-09
- Groundwork for clearer sound: the emulated iPhone can now start sound on a USB audio device, even when it is slow to hand over the first sound.
- Hardware keyboard: what you type on a keyboard connected to your iPhone, iPad or Mac now goes to the emulated iPhone as a real USB keyboard (on by default; "Hardware keyboard" in the machine's settings). The side and volume button keys keep working.
- USB keyboard groundwork: the emulated iPhone no longer leaves a plugged-in USB device unused while it waits for bus power that an emulated phone never reports.

## 2026-11-08
- USB keyboard groundwork: when the emulated iPhone acts as a USB host, the USB controller no longer floods it with interrupts, which used to freeze it as soon as a keyboard was plugged in.
- Virtual graphics chip: round shapes (circles, and the rounded corners of icons, buttons and panels) are now drawn directly on your device too (on a new install).
- Smoother: when one of the emulated processor cores waits a long time for another, it now briefly rests and lets that other core run, instead of spinning and taking its time. In a test the screen kept up about 30% better while dragging.
- Faster drawing: groups of four decimal-number calculations, which iOS uses a lot when drawing, are now done in one step on your device's processor instead of one at a time.

## 2026-11-07
- Sound: softer and fewer crackles. Where the emulated iOS is too late with a bit of sound and it has to be left out, the sound around the gap now fades smoothly instead of jumping.
- The emulated iPhone no longer locks itself and turns its screen off a minute after you last touched it (Auto-Lock is set to Never on a new install).
- Faster: when iOS changes only an app's memory, the emulator keeps the iOS kernel's already-translated code instead of throwing it all away.

## 2026-11-06
- Faster again: the quick code lookup now also covers jumps from one part of a program to a distant part, about a third of all lookups.
- Virtual graphics chip: reading the pixels of pictures (icons, photos, the wallpaper) while drawing them on your device is quicker, because it remembers where in memory it was reading.
- Smoother while the screen changes: updating the picture you see no longer pauses the emulated iPhone's processor cores every time.
- Faster switching between apps and background tasks: the emulator now remembers where each recently used app's memory is instead of looking it all up again every time iOS switches to it. In a test this cut that lookup work by about half.

## 2026-11-05
- Virtual graphics chip: preparing each row of a picture for drawing, the step before its pixels are read, now runs directly on your device too, so pictures, icons and lists are drawn with less work (on a new install).
- Faster everywhere: the emulator now finds the next piece of already-translated code much more quickly each time iOS jumps to a function or returns from one, which took about a quarter of the emulator's time. In a test, about 40% less time went to this, leaving more for the phone itself.
- Faster again: the emulated processor no longer does a safety check on function calls that the real iPhone 11 processor does not have, and the quick code lookup above now also covers the second place where code can be found.
- A little faster: values the iOS kernel reads all the time (such as which task is running) are now read directly instead of through a slower detour.

## 2026-11-04
- Fewer restarts at boot on a slow or busy device: the emulated phone no longer gives up ("cannot find IOAESAccelerator") when its encryption engine takes more than a minute to come up.
- Virtual graphics chip: blending see-through layers over each other (iOS's image library, much used while you drag and scroll) now runs directly on your device, with the same pixels, and the drawing code's own see-through blending goes straight to it. Turning see-through pictures into solid ones, done for every pixel while you scroll, runs directly on your device too, and so does the colour effect behind blurred panels such as Control Center (on a new install). These run on whole runs of pixels at a time.
- Faster when several parts of the system wait for each other: a processor of the emulated phone that waits for a lock another one holds now just lets that one run, instead of stopping every time to check in with the rest of the emulator.
- Fewer restarts at boot: the emulated phone no longer sometimes crashes ("Kernel data abort") and starts over while its screen driver is still setting up, which happened in about one boot in ten (on a new install).
- Faster system: when the emulated phone's system calls one of its own functions on another part of memory, the emulator now jumps straight to the code it prepared for it, instead of looking it up on every call.
- Faster everywhere: the emulator no longer forgets all the code it prepared each time the phone reuses a piece of memory that once held code, which iOS does constantly.

## 2026-11-03
- Sharper text on the emulated screen: the picture is now scaled down to your screen with the highest-quality filter, so thin letters such as l and I stay visible.
- Faster everywhere: reading the clock (which iOS and every app do constantly), checking a processor-to-processor wake-up, entering and returning from a system call, a memory fault or an interrupt, noticing that an interrupt has to wait, and setting the system's timers no longer make all of the emulated phone's processors wait for each other.
- Faster switching between apps and system services: the emulator now keeps the code it prepared for each running process when the phone switches to another one, instead of looking it all up again.
- Faster drawing: the emulator's built-in versions of iOS's busiest drawing routines now read and write the screen's pixels directly instead of looking up every pixel's memory address. One more of them, used for images stretched up to their edges, now runs natively too. Their pixel blending now uses the iPhone's and Mac's own vector instructions.
- Groundwork for typing on the emulated iPhone: keys from the Mac app's window, or from a keyboard connected to your iPhone or iPad, are now sent to the phone. The phone does not use them yet; the next step gives it a USB keyboard to receive them, and its USB port can now power one.
- A first Mac version for Apple Silicon Macs: IOSEmul-mac.zip on the Rolling release. Add an IPSW, press Boot, and the phone opens in its own window; click and drag to touch, with Home, Lock and volume buttons in the toolbar. It is not notarized: after unzipping, right-click the app and choose Open the first time.
- New installs now include the apps iOS lets you delete: Music, Calendar, Weather, Mail, Notes, Maps, Contacts, Calculator, Files, Podcasts and the rest, on the home screen as on a new iPhone. The first start takes longer while iOS installs them. A switch on the machine card ("Include removable apps") leaves them out for a quicker, lighter install.

## 2026-11-02
- Faster: the emulator keeps two prepared versions of the same piece of the phone's code side by side, where it used to keep one and redo the lookup each time the system switched between them.
- Virtual graphics chip, second step: six more parts of the emulated phone's drawing (plain picture reads, tinting, blending and the color changes behind blurs) run directly on your device, with the same pixels (on a new install).
- Virtual graphics chip, first step: the part of the emulated phone's drawing that takes the most time (reading pictures to put on screen) now runs directly on your device, giving the same pixels (on a new install).
- Faster: the emulated screen no longer checks 60 times a second, on top of the refreshes the app already asks for, which parts of the picture changed.
- Groundwork for the virtual graphics chip: the emulator can now run chosen parts of the emulated phone's system directly on your device. The first are large memory copies and fills (on a new install).
- Faster: when the emulated phone's system clears what it remembers about one app, the emulator no longer stops all four of its processors and clears everything.
- Fewer freezes: the emulated phone's security chip now answers the system's credential requests at once. Unanswered, each one held parts of the system (keychain, VoiceOver, Settings) for 5 to 10 seconds, often enough to look frozen or to have VoiceOver ended as hung.
- The interpreter engine (for running without JIT) is in the app again: it had not been built since the last few updates, so the app said it would come with a newer build.
- Sound: ringtones play when you pick them in Settings → Sounds & Haptics. The emulated phone has no vibration motor, and a ringtone played with vibration made no sound at all; vibration for rings and alerts is now off on a new install (on an existing one, turn off "Vibrate on Ring" and "Vibrate on Silent" there).

## 2026-11-01
- Faster: when the emulated phone switches between apps and services (hundreds of times a second), the emulator now forgets only what belongs to the app it leaves, instead of everything it knew about the phone's system as well.
- Faster: the emulator remembers four times as many places in the emulated phone's code it has already prepared to run, so it looks them up less often.
- Faster: the everyday decimal-number math of the emulated phone (most of what it does to draw the screen, since there is no graphics chip) now runs directly on your device's processor; only unusual cases are still calculated step by step in software.
- Faster: the pixel blending the emulated phone does when drawing also runs directly on your device's processor, several pixels at once.
- Faster: the emulator no longer stops and restarts its fast path every time the emulated phone's system switches between apps or handles an event, so less time goes to overhead.
- Sound: the emulated phone no longer freezes about half a minute after it starts playing a sound (a ringtone, VoiceOver). Its system crashed whenever a sound stopped.
- Sound: no more stop-and-start when the emulated phone is slower than real time. Its sound now plays a little slower, at the same pitch, without gaps; Settings → Emulator → Sound shows how fast it plays.
- Sound: less crackle. The tiny silent holes left where the emulated phone fell behind are now taken out of the sound however short they are, not only the longer ones.

## 2026-10-31
- Sound: the emulated phone's sound no longer stutters. It was cut into short pieces with gaps of silence in between, because the emulated phone produces sound unevenly; the app now keeps a quarter second in hand and plays it smoothly, waiting briefly when the phone falls behind instead of breaking up every sound.
- iPhone 11 iOS 14: fixed the phone crashing (restarting) shortly after the home screen appeared, which the sound change above caused in the previous build.
- Faster: new boots now use 4 emulated CPU cores instead of 2 on iPhones and iPads with 6 or more cores (unless you changed the number in Settings), and the boot no longer writes a log line for every driver it loads.
- Sound: no more echo. When the emulated phone could not keep up, its sound chip played the last part of the sound again (every third of a second); those repeats are now left out, so you hear each sound once, with short pauses instead of an echo when the phone falls behind.
- Sound: fewer clicks and crackles. The tiny silent gaps the emulated phone left between bits of a sound when it fell behind are now skipped, so sounds and speech play through smoothly; real pauses longer than 40 ms are kept.

## 2026-10-28
- iPhone 11 iOS 14: the emulated phone now makes sound. Its audio system used to stay switched off (no speaker was ever set up), so nothing played, VoiceOver included; now the speaker is found and what the phone plays reaches the app (new installs).
- iPhone 11 iOS 14: the emulated phone now has 32 GB of storage instead of 8 GB, of which only about 200 MB were free; about 25 GB are now free for apps and data (new installs).

## 2026-10-27
- iPhone 11 iOS 14: no more passcode. Swiping up on the lock screen now opens the home screen; before, iOS asked for a passcode that was never set (new installs).
- iPhone 11 iOS 14: Setup no longer jumps back to the "Hello" screen after you swipe up. The screen-drawing part of iOS crashed there because the emulated phone has no graphics chip; now the swipe leads on (for now to the passcode screen) (new installs).
- Sound: the app's audio no longer stays off when it stops on its own while a machine runs; it is checked every second and started again. Settings → Emulator → Sound now also shows whether the emulated phone has played any sound at all and the last audio error.
- Settings → Emulator has a new Sound section: a "Play test tone" button that plays a short tone through the app's own audio (no emulator involved), and a live sound status. If the tone is heard but the emulated phone is silent, the app's audio works and the phone is making no sound; if the tone is not heard either, the app's audio output is the problem.
- Sound: the emulated phone's sound should now actually play. The app could not reach the emulator's audio at all — the function it reads sound from was missing from the build it loads, so nothing ever came out (for example VoiceOver could not be heard). That connection is now in place, together with the earlier fix that waits for the emulator to finish loading before hooking up the sound.

- The emulated touch screen now keeps reporting a finger that is held still, which should make taps that do not move (for example with a stylus or a mouse) register (not yet confirmed).
- iPhone 11 iOS 14: the touch screen setup no longer depends on the exact iOS 14.0 build, so it can work on other iOS 14 versions too (not yet tried).
- iPhone 11 iOS 14: an experimental change for the passcode screen that appears after unlocking: try entering any passcode.
- iPhone 11 iOS 14: the touch screen works. Swiping up on the lock screen now opens it (new installs). iOS then asks for a passcode even though none was set; that is not solved yet.

## 2026-10-26

- iPhone 11 iOS 14: the installer now puts the touch screen's firmware where iOS looks for it, so the emulated touch screen can be switched on (new installs; work in progress, touches may not work yet).
- iPhone 11 iOS 14: if the first start after installing was interrupted (the app closed or the machine was stopped), the emulated phone no longer restarts in an endless loop with a black screen; the next start finishes setting it up.
- iPhone 11 iOS 14: the emulated touch screen is now picked up by iOS. Before, iOS started a touch driver that cannot work without Apple's authentication chip, and every touch was ignored (new installs).
- Sound: the emulated phone's sound now plays through your phone's speaker (before, the app had no sound output at all, so for example VoiceOver was silent).
- Touches at the very bottom edge of the emulated screen now register, so swiping up from the bottom to unlock or go home can work (before, they landed outside the screen).
- "Skip setup" now really skips the setup assistant on iOS 14: before, iOS showed the Hello screen anyway. The installer marks setup as finished for this iOS version and turns off iOS's checks for it (new installs; not yet tried on a phone).

## 2026-10-25

- The Home and Lock buttons now work: Lock presses the emulated phone's side button, and Home swipes up from the bottom edge as on a Face ID iPhone (the home button on older models). Before, both did nothing. New volume down and up buttons next to them.
- The emulated phone now keeps running when you leave the app or lock your phone, so a long first start can go on while you do something else (Settings > Emulator > Run in background, on by default). It uses battery and warms the phone, and iOS can still close the app if memory runs short.
- New Settings > Diagnostics page: shows whether the app was installed with everything the emulator needs (JIT permission, extra memory, large address space) and how much memory iOS allows it, with a button to copy the report. Some installers quietly leave these out, and then the emulator does not start.
- While the emulated phone starts, the screen now shows how far it has got (machine built, kernel started, drivers, system disk, iOS starting, waiting for the first screen) with the time spent on each step, instead of a black screen that looks stuck. A kernel panic is shown there too.
- Once the emulated screen shows the Apple logo, the start-up progress moves to a small bar at the top of the screen instead of covering the logo; tap it to see all the steps. It also says whether the emulated processor is moving, so a slow start can be told apart from a stuck one.
- Start-up progress no longer ticks off every step within seconds: it was reading the previous start's log.
- The start-up bar now counts all emulated processor cores ("3 of 4 CPUs working · running"), so a core that is simply waiting for work no longer reads as "not moving".
- Installing iOS no longer piles up memory while it unpacks the system: the phone stays responsive and the app is no longer closed by iOS partway through the install.
- Faster emulation: the translation cache now defaults to 512 MB. With 256 MB the emulator kept throwing away all translated code and starting over while iOS booted. A build earlier today used 1024 MB, which with 4 GB of guest memory was too much for the phone and the app closed right after "Building the machine"; reopen the app (through StikDebug) after updating.
- iPhone 11 iOS 14: the first start reaches the setup screen several minutes sooner; the emulated phone no longer runs the data migration a new install does not need (new installs).
- iOS no longer keeps re-saving its encryption keys several times a second in the background, which left less of the processor for everything else.

## 2026-10-24

- iPhone 11 iOS 14: the screen now shows iOS instead of staying black. The emulated phone has no graphics chip, so the installer adjusts a few spots in iOS so it draws everything on the processor (new installs; first start takes about 20 minutes).
- The emulated display now refreshes on its own at 60 Hz, so iOS keeps drawing even when no screen is watching (for example with the app in the background).
- iPhone 11 iOS 14: the emulated Secure Enclave now reports the phone as unlocked (no passcode), which the Photos service waits for on the first start (experimental).
- iPhone 11 iOS 14: the phone (cellular) service is switched off, as the emulated phone has no modem; it kept crashing and held up the first start (experimental).
- iPhone 11 iOS 14: the installed system is marked as already migrated to its version (part of the work on the black screen after the first start).
- iPhone 11 iOS 14: iOS no longer kills the home screen and apps for starting too slowly, which they always do under emulation (new installs).

## 2026-10-23

- iPhone 11 iOS 14 now starts past the first-start setup into the system: the display backlight comes on. Fixed a crash ("spinlock timeout") that came soon after.
- iPhone 11 iOS 14: the first-start erase no longer starts over on every restart.
- iPhone 11 iOS 14: on the first start the user data storage is kept and prepared in place, so iOS can save its encryption keybag (experimental).
- The emulator debug log now also records what iOS asks of the emulated Secure Enclave, to help get iPhone 11 past its first start.
- iPhone 11 iOS 14: the first start can now erase and recreate the user data storage, as a real iPhone does. Existing iPhone 11 machines reinstall iOS once on their next start.
- Experimental fix for the first start of iPhone 11 iOS 14 stopping at "Failed to write effaceable.": the emulated storage that holds iOS's encryption lockers is now accepted when blank.
- Settings → Emulator → Engine is always shown, and says when a build has only one engine.
- New Enable JIT with StikDebug button (Settings → Emulator, and on the firmware page when JIT is off): it opens StikDebug with the right script for this app, then prepares JIT memory once it has attached. No need to pick a script in StikDebug yourself.
- Fixed the no-JIT interpreter missing from the app (it failed to build).
- JIT on iOS 26 and later (iPhone 15 Pro, 16, 16e, 17 and newer): the app now asks StikDebug for its JIT memory the way these devices require, so machines no longer stop right after starting. In StikDebug, use the universal.js script for iOS Emul.
- The app now runs without JIT too: it includes a slower interpreter and uses it automatically when JIT is not enabled. You can also pick JIT or Interpreter yourself under Settings → Emulator → Engine, e.g. if a machine stops right after starting with JIT on.
- iPod touch 1G/2G firmware is now marked as not supported yet in the app, instead of asking for a boot ROM file it could not use.
- While waiting for the display, the screen shows where the emulated processor is and whether it is moving, to tell a slow start from a stuck one.
- While a machine starts, the screen now tells you whether QEMU is still building it or the machine is already running and the display is not on yet.
- Each firmware now shows a badge for its iOS version, in that release's colours, in the library, the download list and the firmware page.
- The machine screen no longer gets stuck on "Starting QEMU…": it keeps trying to show the display and counts how long it has been waiting.
- While the display is not up yet, you see what the emulated device prints as it starts (or QEMU's own messages before that), so you can tell whether it is still working.
- Fixed machines failing to start with "could not read keymap file 'en-us'".
- New look: redesigned screens, themes, and a separate Settings tab.
- New About page with the version and a link to the source code. Tap the version number 7 times to unlock Experimental features.
- Experimental: settings applied inside the emulated iOS from its first start, such as VoiceOver, larger text, dark mode, language and region, device name and skipping the setup screens.
- Experimental: machine tools (pause, resume, reset, screenshot, QEMU console), log viewer, IPSW file explorer and DeviceTree browser.
- The app stays smooth while an IPSW downloads or installs, and an interrupted download resumes where it stopped.
- Fixed installs failing with "Corrupt compressed data (deflate)".
- Instead of the app closing, you now get a clear message when JIT is not enabled or the device does not have enough free memory.
- Fixed the emulator failing with "allocate … bytes for jit buffer: Operation not permitted" when JIT is enabled.
