when defined(windows):
  import std/[atomics, json, os, strformat, strutils]
  import wasapi, tray

  const
    AppVersion = "0.1.0"
    DefaultSource = "FiiO USB DAC-E10"
    DefaultTarget = "Arctis 7 Game"

  var
    gCtrl: MirrorControl
    gConfigPath: string
    gMenuDevices: seq[string] = @[]

  proc matchesDevice(deviceName, pattern: string): bool =
    if pattern.len == 0: return false
    if cmpIgnoreCase(deviceName, pattern) == 0: return true
    deviceName.toLowerAscii().contains(pattern.toLowerAscii())

  proc loadConfig(path: string): tuple[source: string, targets: seq[string]] =
    result = (DefaultSource, @[DefaultTarget])
    if not fileExists(path):
      return
    try:
      let node = parseJson(readFile(path))
      if node.hasKey("source") and node["source"].kind == JString:
        result.source = node["source"].getStr()
      if node.hasKey("targets") and node["targets"].kind == JArray:
        result.targets = @[]
        for item in node["targets"]:
          if item.kind == JString and item.getStr().len > 0:
            result.targets.add(item.getStr())
    except CatchableError as e:
      logMsg("Failed to parse config.json, using defaults: " & e.msg)

  proc saveConfig(path, source: string, targets: seq[string]) =
    try:
      createDir(path.parentDir())
      var arr = newJArray()
      for t in targets:
        arr.add(%t)
      let obj = %*{
        "source": source,
        "targets": arr
      }
      writeFile(path, obj.pretty() & "\n")
    except CatchableError as e:
      logMsg("Failed to save config.json: " & e.msg)

  proc onAudioStatus(statusCode: int32, label: string) {.gcsafe.} =
    am_tray_set_status(cint(statusCode), label.cstring)

  proc onTrayRefresh() {.cdecl.} =
    gMenuDevices = listRenderDevices()
    let (curSrc, curTargets) = getRouting(addr gCtrl)

    var srcIdx = -1
    for i, dev in gMenuDevices:
      if cmpIgnoreCase(dev, curSrc) == 0:
        srcIdx = i
        break
    if srcIdx < 0:
      for i, dev in gMenuDevices:
        if matchesDevice(dev, curSrc):
          srcIdx = i
          break

    am_tray_clear_devices()
    for i, dev in gMenuDevices:
      if i >= AM_MAX_MENU_DEVS: break
      let isSrc = (i == srcIdx)
      var isDst = false
      if not isSrc:
        for t in curTargets:
          if matchesDevice(dev, t):
            isDst = true
            break
      am_tray_add_device(dev.cstring, if isSrc: 1 else: 0, if isDst: 1 else: 0)

  proc onTrayAction(actionId: cint) {.cdecl.} =
    let id = int32(actionId)

    if id >= AM_ID_SOURCE_BASE and id < AM_ID_SOURCE_BASE + AM_MAX_MENU_DEVS:
      let idx = int(id - AM_ID_SOURCE_BASE)
      if idx >= 0 and idx < gMenuDevices.len:
        let chosen = gMenuDevices[idx]
        var (_, curTargets) = getRouting(addr gCtrl)
        var filtered: seq[string] = @[]
        for t in curTargets:
          if not matchesDevice(chosen, t):
            filtered.add(t)
        setRouting(addr gCtrl, chosen, filtered)
        saveConfig(gConfigPath, chosen, filtered)
        logMsg("Main output changed to: " & chosen)
      return

    if id >= AM_ID_TARGET_BASE and id < AM_ID_TARGET_BASE + AM_MAX_MENU_DEVS:
      let idx = int(id - AM_ID_TARGET_BASE)
      if idx >= 0 and idx < gMenuDevices.len:
        let chosen = gMenuDevices[idx]
        let (curSrc, curTargets) = getRouting(addr gCtrl)
        if matchesDevice(chosen, curSrc):
          return
        var nextTargets: seq[string] = @[]
        var removed = false
        for t in curTargets:
          if matchesDevice(chosen, t):
            removed = true
          else:
            nextTargets.add(t)
        if not removed:
          nextTargets.add(chosen)
        setRouting(addr gCtrl, curSrc, nextTargets)
        saveConfig(gConfigPath, curSrc, nextTargets)
        logMsg(if removed: "Removed mirror target: " & chosen else: "Added mirror target: " & chosen)
      return

    case id
    of AM_ID_TOGGLE:
      let nextPaused = not gCtrl.pausedFlag.load()
      gCtrl.pausedFlag.store(nextPaused)
      logMsg(if nextPaused: "Mirroring paused by user" else: "Mirroring resumed by user")
    of AM_ID_RECONNECT:
      gCtrl.reconnectFlag.store(true)
    of AM_ID_AUTOSTART:
      let nextEnable = not isAutostartEnabled()
      if setAutostartEnabled(nextEnable):
        am_tray_set_autostart_flag(if nextEnable: 1 else: 0)
        logMsg(fmt"Start with Windows set to: {nextEnable}")
    of AM_ID_EXIT:
      logMsg("Exit requested from tray menu")
      gCtrl.stopFlag.store(true)
      am_tray_quit()
    else:
      discard

  proc main() =
    let appDir = getEnv("LOCALAPPDATA", getTempDir()) / "NimEcho"
    gConfigPath = appDir / "config.json"
    let logPath = appDir / "nimecho.log"
    initLog(logPath)

    var (sourceNeedle, targetNeedles) = loadConfig(gConfigPath)
    var cliTargets: seq[string] = @[]
    var smokeTestMs = 0
    var listOnly = false
    var setAuto = 0

    for arg in commandLineParams():
      if arg.startsWith("--source:"):
        sourceNeedle = arg["--source:".len .. ^1]
      elif arg.startsWith("--target:"):
        cliTargets.add(arg["--target:".len .. ^1])
      elif arg == "--smoke-test":
        smokeTestMs = 2500
      elif arg == "--list":
        listOnly = true
      elif arg == "--enable-autostart":
        setAuto = 1
      elif arg == "--disable-autostart":
        setAuto = -1
      elif arg == "--version":
        logMsg("NimEcho " & AppVersion)
        quit(0)

    if cliTargets.len > 0:
      targetNeedles = cliTargets

    if listOnly:
      let devs = listRenderDevices()
      for d in devs:
        logMsg("Device: " & d)
      quit(0)

    if setAuto != 0:
      let ok = setAutostartEnabled(setAuto == 1)
      logMsg(fmt"CLI autostart ({setAuto == 1}): ok={ok}")
      quit(if ok: 0 else: 1)

    if not fileExists(gConfigPath):
      saveConfig(gConfigPath, sourceNeedle, targetNeedles)

    initControl(gCtrl, sourceNeedle, targetNeedles)
    defer: deinitControl(gCtrl)

    if smokeTestMs > 0:
      let tgtSummary = targetNeedles.join(", ")
      logMsg(fmt"Running smoke test ({smokeTestMs} ms): '{sourceNeedle}' -> [{tgtSummary}]")
      var opts = MirrorWorkerOpts(smokeTestMs: smokeTestMs, onStatus: nil)
      var worker: Thread[tuple[opts: MirrorWorkerOpts, ctrl: ptr MirrorControl]]
      createThread(worker, mirrorWorker, (opts, addr gCtrl))
      joinThread(worker)
      let ok = gCtrl.smokeOk.load()
      let pkts = gCtrl.packetsCopied.load()
      logMsg(fmt"Smoke test finished: ok={ok}, packetsCopied={pkts}")
      quit(if ok: 0 else: 1)

    if am_acquire_single_instance() == 0:
      quit(0)
    defer: am_release_single_instance()

    let autoEnabled = isAutostartEnabled()
    if am_tray_init(onTrayAction, onTrayRefresh, if autoEnabled: 1 else: 0) != 0:
      logMsg("Failed to initialize system tray icon")
      quit(1)

    let tgtSummary = targetNeedles.join(", ")
    logMsg(fmt"Starting NimEcho v{AppVersion} tray app: '{sourceNeedle}' -> [{tgtSummary}]")
    var opts = MirrorWorkerOpts(smokeTestMs: 0, onStatus: onAudioStatus)

    var worker: Thread[tuple[opts: MirrorWorkerOpts, ctrl: ptr MirrorControl]]
    createThread(worker, mirrorWorker, (opts, addr gCtrl))

    am_tray_run_loop()

    gCtrl.stopFlag.store(true)
    joinThread(worker)
    logMsg("NimEcho exited cleanly")

  main()

elif defined(linux):
  import unix_linux
  runLinuxMain()

elif defined(macosx):
  import unix_macos
  runMacMain()

else:
  {.error: "Unsupported OS target. Supported: windows, linux, macosx.".}
