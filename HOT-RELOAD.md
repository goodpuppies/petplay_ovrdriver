# Driver hot reload

`zig build` while SteamVR runs, and vrserver swaps in the new driver within half a second. The
headset, controllers, live eyes and an open control-socket session carry on as they were.

On by the `driver_petplay.hotReload` setting (default off; `deno task lab` turns it on). The
driver log says `hot reload on: watching …` at start and `hot reload N: new build running` after
each swap, or why it refused.

## How

SteamVR loads `bin/linux64/driver_petplay.so`, the shim (`src/shim.zig`). The driver itself is
`driver_petplay_impl.so` beside it. The two share only `src/impl_api.zig`.

- **Stand-ins.** SteamVR only holds shim objects: the provider, each device, the display and
  virtual-display components. Each forwards every call to the current build's object through
  one atomic pointer. The build sees the host and input interfaces through stand-ins too.
- **A new build starts normally.** The shim gives it the same context, so it runs its ordinary
  provider init. The host stand-in recognises each serial it registers again and binds the new
  object to the existing device instead of adding a second one. The shim replays every
  activation SteamVR made (same index). The input stand-in answers each component the build
  creates again with the handle SteamVR already gave it.
- **Runtime state travels in the handover** (`src/handover.zig`): the control socket's
  listener, lock, directory, the connected client mid-session with any partial packet, and
  the actor id; held head and hand poses, inputs and hidden models; the live eyes; and the
  pose-ring mappings. The old build stops its threads and writes it (`suspend_to`). The new
  build reads it during init (`handover.resuming`).
- **Loading.** The watcher polls the file every 250 ms and waits until it stops changing. It
  then `dlopen`s a memfd copy, because the same path would return the library that is already
  loaded. Old builds are never unloaded: a call in flight finishes on the build it started on.
  Each reload keeps one more build mapped (about 25 MB for a debug build).
- **Failure.** If the new build fails to load, the old one keeps running untouched. If it
  loads but its init fails, the old build resumes from the same handover.

## What a reload can change

Anything in the driver: command handlers and new commands, motion, properties (rewritten by
the replayed activation), new input components, new devices (a new serial is registered with
SteamVR as usual).

It can't:

- **Change the handover's shape.** Fields are append-only: a newer build keeps defaults for
  fields an older one didn't write. Reshaping or removing one means bumping
  `handover.layout`; the shim then refuses and you restart SteamVR. The same goes for
  `impl_api.contract`, and for changes to the shim itself.
- **Hand over driver-direct or the camera.** Their GPU state doesn't transfer, so a build
  using them refuses to suspend and keeps running.
- **Reload vrcompositor's side** (the compositor plugin, `libpetplay_capture.so`). Those load
  once per compositor.
- **Remove a device.** SteamVR keeps it; its stand-in keeps pointing at the old build.

## Test

`zig build test` runs `tests/hot_reload_test.cpp`. It loads the shim against fake SteamVR
interfaces, brings up the HMD and controllers, holds a control session, sets live eyes, and
swaps the driver file twice. Then it checks that no device or input component was registered
twice, that the eyes held, and that the same session still answers.
