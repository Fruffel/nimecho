import std/[json, os, osproc, strformat, strutils]

const AppVersion* = "0.1.0"

type
  LinuxSink = object
    name: string
    description: string

var gLoadedModules: seq[string] = @[]
var gKeepRunning = true

proc matchesDevice(dev: LinuxSink, pattern: string): bool =
  if pattern.len == 0: return false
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

proc cleanupModules() {.noconv.} =
  gKeepRunning = false
  for modId in gLoadedModules:
    discard execCmdEx("pactl unload-module " & modId)
  gLoadedModules.setLen(0)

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
  echo fmt"""NimEcho v{AppVersion} (Linux PipeWire / PulseAudio)

Usage:
  nimecho [options]

Options:
  --list                List active audio output devices
  --pick                Interactively pick Main Output and Mirror Target(s)
  --source:"<name>"     Main output device (name or substring)
  --target:"<name>"     Mirror target device (repeatable for multiple targets)
  --latency:<ms>        Loopback latency in milliseconds (default: 15)
  --version             Show version
  --help                Show this help
"""

proc runLinuxMain*() =
  let cfgPath = configPath()
  var (sourceNeedle, targetNeedles) = loadConfig(cfgPath)
  var cliTargets: seq[string] = @[]
  var listOnly = false
  var forcePick = false
  var latencyMs = 15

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
    elif arg.startsWith("--source:"):
      sourceNeedle = arg["--source:".len .. ^1]
    elif arg.startsWith("--target:"):
      cliTargets.add(arg["--target:".len .. ^1])
    elif arg.startsWith("--latency:"):
      try:
        latencyMs = max(5, parseInt(arg["--latency:".len .. ^1]))
      except CatchableError:
        discard

  if cliTargets.len > 0:
    targetNeedles = cliTargets

  let sinks = listLinuxSinks()
  if sinks.len == 0:
    stderr.writeLine("Error: Could not list audio sinks via `pactl`. Make sure PipeWire (pipewire-pulse) or PulseAudio is running.")
    quit(1)

  if listOnly:
    for i, s in sinks:
      echo fmt"[{i + 1}] {s.description} ({s.name})"
    quit(0)

  if forcePick or sourceNeedle.len == 0 or targetNeedles.len == 0:
    let picked = pickInteractive(sinks)
    sourceNeedle = picked.source
    targetNeedles = picked.targets
    saveConfig(cfgPath, sourceNeedle, targetNeedles)

  var mainSink: LinuxSink
  var foundMain = false
  for s in sinks:
    if matchesDevice(s, sourceNeedle):
      mainSink = s
      foundMain = true
      break

  if not foundMain:
    stderr.writeLine(fmt"Error: Main output '{sourceNeedle}' not found. Run `nimecho --list` to see devices.")
    quit(1)

  var resolvedTargets: seq[LinuxSink] = @[]
  for needle in targetNeedles:
    for s in sinks:
      if s.name != mainSink.name and matchesDevice(s, needle):
        var dup = false
        for ex in resolvedTargets:
          if ex.name == s.name: dup = true
        if not dup:
          resolvedTargets.add(s)
        break

  if resolvedTargets.len == 0:
    stderr.writeLine("Error: No matching mirror target devices found. Run `nimecho --list` to see devices.")
    quit(1)

  saveConfig(cfgPath, mainSink.description, targetNeedles)
  setControlCHook(cleanupModules)

  let monitorSrc = mainSink.name & ".monitor"
  echo fmt"NimEcho v{AppVersion} — mirroring:"
  echo fmt"  Main Output : {mainSink.description}"
  for t in resolvedTargets:
    let cmd = fmt"pactl load-module module-loopback source={quoteShell(monitorSrc)} sink={quoteShell(t.name)} latency_msec={latencyMs}"
    let (outStr, code) = execCmdEx(cmd)
    if code != 0:
      stderr.writeLine(fmt"  Failed to attach target '{t.description}': {outStr.strip()}")
    else:
      let modId = outStr.strip()
      gLoadedModules.add(modId)
      echo fmt"  Mirror To   : {t.description} (module #{modId}, {latencyMs}ms)"

  if gLoadedModules.len == 0:
    stderr.writeLine("Error: Could not load any loopback modules.")
    quit(1)

  echo "\nActive! Select your Main Output in system sound settings. Press Ctrl+C to stop and clean up."
  while gKeepRunning:
    sleep(250)

  cleanupModules()
  echo "\nNimEcho stopped cleanly."
