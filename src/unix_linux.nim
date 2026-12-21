import std/[json, os, osproc, posix, strformat, strutils, times]
import tray_linux

const AppVersion* = "0.2.0"

type
  LinuxSink = object
    name: string
    description: string

  LoadedLoopback = object
    sinkName: string
    sinkDesc: string
    modId: string

var
  gActiveModules: seq[LoadedLoopback] = @[]
  gActiveMainSink = ""
  gKeepRunning = true
  gLockFd: cint = -1

  gCfgPath = ""
  gSourceNeedle = ""
  gTargetNeedles: seq[string] = @[]
  gPaused = false
  gLatencyMs = 15
  gNeedResync = true
  gForceReload = false

  gTray: LinuxTray = nil
  gMenuSinks: seq[LinuxSink] = @[]

# ---------------------------------------------------------------------------
# Signal handling & single-instance lock
# ---------------------------------------------------------------------------

proc onTermSignal(sig: cint) {.noconv.} =
  discard sig
  gKeepRunning = false

proc installSignalHandlers() =
  signal(SIGINT, onTermSignal)
  signal(SIGTERM, onTermSignal)

const
  LOCK_EX_VAL = 2'i32
  LOCK_NB_VAL = 4'i32

proc cFlock(fd: cint, operation: cint): cint {.importc: "flock", header: "<sys/file.h>".}

proc acquireSingleInstance(): bool =
  let base = getEnv("XDG_RUNTIME_DIR")
  let lockPath =
    if base.len > 0: base / "nimecho.lock"
    else: "/tmp/nimecho-" & $getuid() & ".lock"
  let fd = posix.open(lockPath.cstring, O_CREAT or O_RDWR, 0o600)
  if fd < 0:
    return true # Don't block startup if runtime dir is unusual
  if cFlock(fd, cint(LOCK_EX_VAL or LOCK_NB_VAL)) != 0:
    discard close(fd)
    return false
  gLockFd = fd
  true

proc releaseSingleInstance() =
  if gLockFd >= 0:
    discard close(gLockFd)
    gLockFd = -1

# ---------------------------------------------------------------------------
# PipeWire / PulseAudio helpers via pactl
# ---------------------------------------------------------------------------

proc matchesDevice(dev: LinuxSink, pattern: string): bool =
  if pattern.len == 0: return false
  if cmpIgnoreCase(dev.description, pattern) == 0 or cmpIgnoreCase(dev.name, pattern) == 0:
    return true
  let p = pattern.toLowerAscii()
  dev.name.toLowerAscii().contains(p) or dev.description.toLowerAscii().contains(p)

proc listLinuxSinks(): seq[LinuxSink] =
  let (output, code) = execCmdEx("pactl list sinks")
  if code != 0:
    return @[]
  var curName = ""
  var curDesc = ""
  for rawLine in output.splitLines():
    let line = rawLine.strip()
    if line.startsWith("Sink #"):
      if curName.len > 0:
        result.add(LinuxSink(name: curName, description: if curDesc.len > 0: curDesc else: curName))
      curName = ""
      curDesc = ""
    elif line.startsWith("Name:"):
      curName = line["Name:".len .. ^1].strip()
    elif line.startsWith("Description:"):
      curDesc = line["Description:".len .. ^1].strip()
  if curName.len > 0:
    result.add(LinuxSink(name: curName, description: if curDesc.len > 0: curDesc else: curName))

proc listLoadedModuleIds(): seq[string] =
  let (output, code) = execCmdEx("pactl list short modules")
  if code != 0: return @[]
  for line in output.splitLines():
    let cols = line.split('\t')
    if cols.len > 0:
      let id = cols[0].strip()
      if id.len > 0:
        result.add(id)

proc unloadAllLoopbacks() =
  for m in gActiveModules:
    discard execCmdEx("pactl unload-module " & m.modId)
  gActiveModules.setLen(0)
  gActiveMainSink = ""

# ---------------------------------------------------------------------------
# Config persistence
# ---------------------------------------------------------------------------

proc configPath(): string =
  let xdg = getEnv("XDG_CONFIG_HOME")
  let base = if xdg.len > 0: xdg else: getHomeDir() / ".config"
  base / "nimecho" / "config.json"

proc loadConfig(path: string): tuple[source: string, targets: seq[string]] =
  result = ("", @[])
  if not fileExists(path):
    return
  try:
    let node = parseJson(readFile(path))
    if node.hasKey("source") and node["source"].kind == JString:
      result.source = node["source"].getStr()
    if node.hasKey("targets") and node["targets"].kind == JArray:
      for item in node["targets"]:
        if item.kind == JString and item.getStr().len > 0:
          result.targets.add(item.getStr())
  except CatchableError:
    discard

proc saveConfig(path, source: string, targets: seq[string]) =
  try:
    createDir(path.parentDir())
    var arr = newJArray()
    for t in targets:
      arr.add(%t)
    let obj = %*{"source": source, "targets": arr}
    writeFile(path, obj.pretty() & "\n")
  except CatchableError:
    discard

# ---------------------------------------------------------------------------
# Linux autostart (systemd user unit, with XDG desktop fallback)
# ---------------------------------------------------------------------------

proc systemdUnitPath(): string =
  let xdg = getEnv("XDG_CONFIG_HOME")
  let base = if xdg.len > 0: xdg else: getHomeDir() / ".config"
  base / "systemd" / "user" / "nimecho.service"

proc xdgAutostartPath(): string =
  let xdg = getEnv("XDG_CONFIG_HOME")
  let base = if xdg.len > 0: xdg else: getHomeDir() / ".config"
  base / "autostart" / "nimecho.desktop"

proc hasSystemdUser(): bool =
  let (_, code) = execCmdEx("systemctl --user show-environment")
  code == 0

proc isLinuxAutostartEnabled(): bool =
  if hasSystemdUser():
    let (outStr, code) = execCmdEx("systemctl --user is-enabled nimecho.service")
    if code == 0 and outStr.strip() == "enabled":
      return true
  fileExists(xdgAutostartPath())

proc setLinuxAutostartEnabled(enable: bool): bool =
  let exePath = getAppFilename()
  if hasSystemdUser():
    let unitFile = systemdUnitPath()
    if enable:
      try:
        createDir(unitFile.parentDir())
        let unitContent = fmt"""[Unit]
Description=NimEcho Audio Mirror
After=pipewire-pulse.service wireplumber.service
Wants=pipewire-pulse.service
StartLimitIntervalSec=0

[Service]
Type=simple
ExecStart={exePath}
KillSignal=SIGINT
Restart=on-failure
RestartSec=5

[Install]
WantedBy=default.target
"""
        writeFile(unitFile, unitContent)
      except CatchableError:
        return false
      discard execCmdEx("systemctl --user daemon-reload")
      let (_, code) = execCmdEx("systemctl --user enable nimecho.service")
      return code == 0
    else:
      discard execCmdEx("systemctl --user disable nimecho.service")
      if fileExists(unitFile):
        try: removeFile(unitFile)
        except CatchableError: discard
      discard execCmdEx("systemctl --user daemon-reload")
      return true
  else:
    let desktopFile = xdgAutostartPath()
    if enable:
      try:
        createDir(desktopFile.parentDir())
        let desktopContent = fmt"""[Desktop Entry]
Type=Application
Name=NimEcho
Comment=Mirror audio from one output to multiple headphones
Exec={exePath}
Terminal=false
Categories=AudioVideo;Audio;
X-GNOME-Autostart-enabled=true
"""
        writeFile(desktopFile, desktopContent)
        return true
      except CatchableError:
        return false
    else:
      if fileExists(desktopFile):
        try: removeFile(desktopFile)
        except CatchableError: return false
      return true

# ---------------------------------------------------------------------------
# Routing resolution & PipeWire loopback synchronization
# ---------------------------------------------------------------------------

proc resolveRouting(sinks: seq[LinuxSink]): tuple[foundMain: bool, mainSink: LinuxSink, targets: seq[LinuxSink]] =
  var mainIdx = -1
  for i, s in sinks:
    if cmpIgnoreCase(s.description, gSourceNeedle) == 0 or cmpIgnoreCase(s.name, gSourceNeedle) == 0:
      mainIdx = i
      break
  if mainIdx < 0:
    for i, s in sinks:
      if matchesDevice(s, gSourceNeedle):
        mainIdx = i
        break
  if mainIdx < 0:
    return (false, LinuxSink(), @[])

  result.foundMain = true
  result.mainSink = sinks[mainIdx]
  for needle in gTargetNeedles:
    for s in sinks:
      if s.name != result.mainSink.name and matchesDevice(s, needle):
        var dup = false
        for ex in result.targets:
          if ex.name == s.name: dup = true
        if not dup:
          result.targets.add(s)
        break

proc updateTrayDevices(sinks: seq[LinuxSink]) =
  if gTray == nil: return
  gMenuSinks = sinks
  let routing = resolveRouting(sinks)
  var devs: seq[TrayDevice] = @[]
  for s in sinks:
    let isSrc = routing.foundMain and (s.name == routing.mainSink.name)
    var isDst = false
    if not isSrc:
      for t in gTargetNeedles:
        if matchesDevice(s, t):
          isDst = true
          break
    devs.add(TrayDevice(name: s.description, isSource: isSrc, isTarget: isDst))
  gTray.setDevices(devs)

proc syncAudio(force: bool) =
  let sinks = listLinuxSinks()
  updateTrayDevices(sinks)

  if gPaused:
    if gActiveModules.len > 0:
      unloadAllLoopbacks()
      echo "NimEcho: Mirroring paused."
    if gTray != nil:
      gTray.setStatus(TrayStatusPaused, "NimEcho: Paused", "Click tray icon to resume")
    return

  if gSourceNeedle.len == 0 or gTargetNeedles.len == 0:
    if gActiveModules.len > 0:
      unloadAllLoopbacks()
    if gTray != nil:
      gTray.setStatus(
        TrayStatusPaused,
        "NimEcho: No devices selected",
        "Right-click tray icon to choose Main Output and Mirror To"
      )
    return

  let routing = resolveRouting(sinks)
  if not routing.foundMain or routing.targets.len == 0:
    if gActiveModules.len > 0:
      unloadAllLoopbacks()
    let waitLabel =
      if not routing.foundMain:
        "NimEcho: Waiting for " & gSourceNeedle
      else:
        "NimEcho: Waiting for mirror target(s)"
    if gTray != nil:
      gTray.setStatus(TrayStatusWaiting, waitLabel, "Will reconnect automatically")
    return

  # Check if current loopbacks already match and are still alive in PipeWire
  if not force and gActiveMainSink == routing.mainSink.name and gActiveModules.len == routing.targets.len:
    let liveMods = listLoadedModuleIds()
    var allAlive = true
    for t in routing.targets:
      var found = false
      for m in gActiveModules:
        if m.sinkName == t.name and (m.modId in liveMods):
          found = true
          break
      if not found:
        allAlive = false
        break
    if allAlive:
      return

  unloadAllLoopbacks()
  gActiveMainSink = routing.mainSink.name
  let monitorSrc = routing.mainSink.name & ".monitor"
  echo fmt"NimEcho v{AppVersion} — mirroring:"
  echo fmt"  Main Output : {routing.mainSink.description}"

  var targetNames: seq[string] = @[]
  for t in routing.targets:
    let cmd = fmt"pactl load-module module-loopback source={quoteShell(monitorSrc)} sink={quoteShell(t.name)} latency_msec={gLatencyMs}"
    let (outStr, code) = execCmdEx(cmd)
    if code != 0:
      stderr.writeLine(fmt"  Failed to attach target '{t.description}': {outStr.strip()}")
    else:
      let modId = outStr.strip()
      gActiveModules.add(LoadedLoopback(sinkName: t.name, sinkDesc: t.description, modId: modId))
      targetNames.add(t.description)
      echo fmt"  Mirror To   : {t.description} (module #{modId}, {gLatencyMs}ms)"

  if gActiveModules.len > 0:
    let suffix = if gActiveModules.len == 1: "target" else: "targets"
    let lbl = fmt"Active: {routing.mainSink.description} -> {gActiveModules.len} {suffix}"
    if gTray != nil:
      gTray.setStatus(TrayStatusActive, lbl, "Mirroring to: " & targetNames.join(", "))
  else:
    if gTray != nil:
      gTray.setStatus(TrayStatusWaiting, "NimEcho: Waiting for audio devices", "Failed to load PipeWire loopback")

# ---------------------------------------------------------------------------
# Tray menu callbacks
# ---------------------------------------------------------------------------

proc onTrayRefresh() =
  let sinks = listLinuxSinks()
  updateTrayDevices(sinks)
  if gTray != nil:
    gTray.setAutostart(isLinuxAutostartEnabled())

proc onTrayAction(actionId: int32) =
  if actionId >= TrayIdSourceBase and actionId < TrayIdSourceBase + TrayMaxMenuDevs:
    let idx = int(actionId - TrayIdSourceBase)
    if idx >= 0 and idx < gMenuSinks.len:
      let chosen = gMenuSinks[idx]
      gSourceNeedle = chosen.description
      var filtered: seq[string] = @[]
      for t in gTargetNeedles:
        if not matchesDevice(chosen, t):
          filtered.add(t)
      gTargetNeedles = filtered
      saveConfig(gCfgPath, gSourceNeedle, gTargetNeedles)
      echo "Main output changed to: " & chosen.description
      gNeedResync = true
      gForceReload = true
    return

  if actionId >= TrayIdTargetBase and actionId < TrayIdTargetBase + TrayMaxMenuDevs:
    let idx = int(actionId - TrayIdTargetBase)
    if idx >= 0 and idx < gMenuSinks.len:
      let chosen = gMenuSinks[idx]
      let routing = resolveRouting(gMenuSinks)
      if routing.foundMain and routing.mainSink.name == chosen.name:
        return
      var nextTargets: seq[string] = @[]
      var removed = false
      for t in gTargetNeedles:
        if matchesDevice(chosen, t):
          removed = true
        else:
          nextTargets.add(t)
      if not removed:
        nextTargets.add(chosen.description)
      gTargetNeedles = nextTargets
      saveConfig(gCfgPath, gSourceNeedle, gTargetNeedles)
      echo (if removed: "Removed mirror target: " else: "Added mirror target: ") & chosen.description
      gNeedResync = true
      gForceReload = true
    return

  case actionId
  of TrayIdToggle:
    gPaused = not gPaused
    gNeedResync = true
    gForceReload = true
  of TrayIdReconnect:
    gPaused = false
    gNeedResync = true
    gForceReload = true
  of TrayIdAutostart:
    let nextEnable = not isLinuxAutostartEnabled()
    if setLinuxAutostartEnabled(nextEnable):
      if gTray != nil:
        gTray.setAutostart(nextEnable)
      echo fmt"Start at Login set to: {nextEnable}"
  of TrayIdExit:
    echo "Exit requested from tray menu."
    gKeepRunning = false
  else:
    discard

# ---------------------------------------------------------------------------
# Interactive CLI picker & help
# ---------------------------------------------------------------------------

proc pickInteractive(sinks: seq[LinuxSink]): tuple[source: string, targets: seq[string]] =
  echo "Available audio outputs:"
  for i, s in sinks:
    echo fmt"  [{i + 1}] {s.description} ({s.name})"
  stdout.write("\nPick Main Output number (e.g. 1): ")
  stdout.flushFile()
  let srcLine = stdin.readLine().strip()
  let srcIdx = parseInt(srcLine) - 1
  if srcIdx < 0 or srcIdx >= sinks.len:
    quit("Invalid selection.", 1)
  let mainSink = sinks[srcIdx]

  stdout.write("Pick 1 or more Mirror Target numbers, comma-separated (e.g. 2 or 2,3): ")
  stdout.flushFile()
  let dstLine = stdin.readLine().strip()
  var targets: seq[string] = @[]
  for part in dstLine.split(','):
    let p = part.strip()
    if p.len == 0: continue
    let idx = parseInt(p) - 1
    if idx >= 0 and idx < sinks.len and idx != srcIdx:
      targets.add(sinks[idx].description)
  if targets.len == 0:
    quit("No valid mirror targets selected.", 1)
  (mainSink.description, targets)

proc printHelp() =
  echo fmt"""NimEcho v{AppVersion} (Linux PipeWire / PulseAudio + System Tray)

Usage:
  nimecho [options]

Options:
  --list                List active audio output devices
  --pick                Interactively pick Main Output and Mirror Target(s)
  --source:"<name>"     Main output device (name or substring)
  --target:"<name>"     Mirror target device (repeatable for multiple targets)
  --latency:<ms>        Loopback latency in milliseconds (default: 15)
  --no-tray             Run headless without registering a system tray icon
  --enable-autostart    Enable NimEcho autostart on login
  --disable-autostart   Disable NimEcho autostart on login
  --version             Show version
  --help                Show this help
"""

# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

proc runLinuxMain*() =
  gCfgPath = configPath()
  let loaded = loadConfig(gCfgPath)
  gSourceNeedle = loaded.source
  gTargetNeedles = loaded.targets

  var cliTargets: seq[string] = @[]
  var listOnly = false
  var forcePick = false
  var noTray = false
  var setAuto = 0

  for arg in commandLineParams():
    if arg == "--help" or arg == "-h":
      printHelp()
      quit(0)
    elif arg == "--version" or arg == "-v":
      echo fmt"NimEcho {AppVersion}"
      quit(0)
    elif arg == "--list":
      listOnly = true
    elif arg == "--pick":
      forcePick = true
    elif arg == "--no-tray":
      noTray = true
    elif arg == "--enable-autostart":
      setAuto = 1
    elif arg == "--disable-autostart":
      setAuto = -1
    elif arg.startsWith("--source:"):
      gSourceNeedle = arg["--source:".len .. ^1]
    elif arg.startsWith("--target:"):
      cliTargets.add(arg["--target:".len .. ^1])
    elif arg.startsWith("--latency:"):
      try:
        gLatencyMs = max(5, parseInt(arg["--latency:".len .. ^1]))
      except CatchableError:
        discard

  if cliTargets.len > 0:
    gTargetNeedles = cliTargets

  if setAuto != 0:
    let ok = setLinuxAutostartEnabled(setAuto == 1)
    echo fmt"Autostart ({setAuto == 1}): ok={ok}"
    quit(if ok: 0 else: 1)

  if listOnly:
    let sinks = listLinuxSinks()
    if sinks.len == 0:
      stderr.writeLine("Error: Could not list audio sinks via `pactl`. Make sure PipeWire (pipewire-pulse) or PulseAudio is running.")
      quit(1)
    for i, s in sinks:
      echo fmt"[{i + 1}] {s.description} ({s.name})"
    quit(0)

  if forcePick:
    let sinks = listLinuxSinks()
    if sinks.len == 0:
      stderr.writeLine("Error: Could not list audio sinks via `pactl`. Make sure PipeWire (pipewire-pulse) or PulseAudio is running.")
      quit(1)
    let picked = pickInteractive(sinks)
    gSourceNeedle = picked.source
    gTargetNeedles = picked.targets
    saveConfig(gCfgPath, gSourceNeedle, gTargetNeedles)
  elif (gSourceNeedle.len == 0 or gTargetNeedles.len == 0) and isatty(0) != 0 and noTray:
    let sinks = listLinuxSinks()
    if sinks.len == 0:
      stderr.writeLine("Error: Could not list audio sinks via `pactl`. Make sure PipeWire (pipewire-pulse) or PulseAudio is running.")
      quit(1)
    let picked = pickInteractive(sinks)
    gSourceNeedle = picked.source
    gTargetNeedles = picked.targets
    saveConfig(gCfgPath, gSourceNeedle, gTargetNeedles)

  if not acquireSingleInstance():
    echo "NimEcho is already running."
    quit(0)
  defer: releaseSingleInstance()

  if gSourceNeedle.len > 0 and gTargetNeedles.len > 0:
    saveConfig(gCfgPath, gSourceNeedle, gTargetNeedles)

  installSignalHandlers()

  if not noTray:
    gTray = initLinuxTray(onTrayAction, onTrayRefresh, isLinuxAutostartEnabled())
    if gTray != nil:
      echo "System tray icon registered (StatusNotifierItem)."
    else:
      echo "No D-Bus session bus available; running in CLI mode."
  defer:
    if gTray != nil:
      closeLinuxTray(gTray)

  syncAudio(true)
  var lastSync = epochTime()

  if gTray == nil:
    echo "\nActive! Select your Main Output in system sound settings. Press Ctrl+C to stop and clean up."

  while gKeepRunning:
    if gNeedResync:
      gNeedResync = false
      let force = gForceReload
      gForceReload = false
      syncAudio(force)
      lastSync = epochTime()

    if gTray != nil and gTray.isConnected():
      gTray.pollTray(250)
    else:
      sleep(250)

    let now = epochTime()
    if now - lastSync >= 1.5:
      syncAudio(false)
      lastSync = now

  unloadAllLoopbacks()
  echo "\nNimEcho stopped cleanly."
