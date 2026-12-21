import std/[dynlib, json, os, strformat, strutils]

const AppVersion* = "0.2.0"

type
  AudioObjectID = uint32
  AudioObjectPropertyAddress {.bycopy.} = object
    mSelector: uint32
    mScope: uint32
    mElement: uint32

  MacDevice = object
    id: AudioObjectID
    uid: string
    name: string

  CFStringCreateWithCStringProc = proc(alloc: pointer, cStr: cstring, encoding: uint32): pointer {.cdecl.}
  CFStringGetCStringProc = proc(theString: pointer, buf: cstring, bufSize: clong, encoding: uint32): bool {.cdecl.}
  CFDictionaryCreateMutableProc = proc(alloc: pointer, cap: clong, keyCb: pointer, valCb: pointer): pointer {.cdecl.}
  CFDictionarySetValueProc = proc(dict: pointer, key: pointer, val: pointer) {.cdecl.}
  CFArrayCreateMutableProc = proc(alloc: pointer, cap: clong, cb: pointer): pointer {.cdecl.}
  CFArrayAppendValueProc = proc(arr: pointer, val: pointer) {.cdecl.}
  CFNumberCreateProc = proc(alloc: pointer, theType: clong, valPtr: pointer): pointer {.cdecl.}
  CFReleaseProc = proc(cf: pointer) {.cdecl.}

  AudioObjectGetPropertyDataSizeProc = proc(
    inObjectID: AudioObjectID,
    inAddress: ptr AudioObjectPropertyAddress,
    inQualifierDataSize: uint32,
    inQualifierData: pointer,
    outDataSize: ptr uint32
  ): int32 {.cdecl.}

  AudioObjectGetPropertyDataProc = proc(
    inObjectID: AudioObjectID,
    inAddress: ptr AudioObjectPropertyAddress,
    inQualifierDataSize: uint32,
    inQualifierData: pointer,
    ioDataSize: ptr uint32,
    outData: pointer
  ): int32 {.cdecl.}

  AudioHardwareCreateAggregateDeviceProc = proc(inDescription: pointer, outDeviceID: ptr AudioObjectID): int32 {.cdecl.}
  AudioHardwareDestroyAggregateDeviceProc = proc(inDeviceID: AudioObjectID): int32 {.cdecl.}

const
  kCFStringEncodingUTF8 = 0x08000100'u32
  kCFNumberSInt32Type = 3
  kAudioObjectSystemObject = 1'u32
  kAudioHardwarePropertyDevices = 0x64657623'u32  # 'dev#'
  kAudioObjectPropertyName = 0x6C6E616D'u32       # 'lnam'
  kAudioDevicePropertyDeviceUID = 0x75696420'u32  # 'uid '
  kAudioDevicePropertyStreams = 0x73746D23'u32    # 'stm#'
  kAudioObjectPropertyScopeGlobal = 0x676C6F62'u32 # 'glob'
  kAudioObjectPropertyScopeOutput = 0x6F757470'u32 # 'outp'
  kAudioObjectPropertyElementMain = 0'u32

var
  gDestroyAgg: AudioHardwareDestroyAggregateDeviceProc
  gAggregateId: AudioObjectID = 0
  gKeepRunning = true

proc cleanupMac() {.noconv.} =
  gKeepRunning = false
  if gAggregateId != 0 and gDestroyAgg != nil:
    discard gDestroyAgg(gAggregateId)
    gAggregateId = 0

proc configPath(): string =
  getHomeDir() / "Library" / "Application Support" / "NimEcho" / "config.json"

proc loadConfig(path: string): tuple[source: string, targets: seq[string]] =
  result = ("", @[])
  if not fileExists(path): return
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
    for t in targets: arr.add(%t)
    writeFile(path, (%*{"source": source, "targets": arr}).pretty() & "\n")
  except CatchableError:
    discard

proc matchesDevice(dev: MacDevice, pattern: string): bool =
  if pattern.len == 0: return false
  let p = pattern.toLowerAscii()
  dev.name.toLowerAscii().contains(p) or dev.uid.toLowerAscii().contains(p)

proc printHelp() =
  echo fmt"""NimEcho v{AppVersion} (macOS CoreAudio Multi-Output)

Usage:
  nimecho [options]

Options:
  --list                List active macOS audio output devices
  --pick                Interactively pick Main Output and Mirror Target(s)
  --source:"<name>"     Main output device (clock master)
  --target:"<name>"     Mirror target device (repeatable for multiple targets)
  --version             Show version
  --help                Show this help
"""

proc runMacMain*() =
  let cfgPath = configPath()
  var (sourceNeedle, targetNeedles) = loadConfig(cfgPath)
  var cliTargets: seq[string] = @[]
  var listOnly = false
  var forcePick = false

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

  if cliTargets.len > 0:
    targetNeedles = cliTargets

  let cfLib = loadLib("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
  let caLib = loadLib("/System/Library/Frameworks/CoreAudio.framework/CoreAudio")
  if cfLib == nil or caLib == nil:
    stderr.writeLine("Error: Failed to load CoreFoundation / CoreAudio frameworks.")
    quit(1)

  let cfStrCreate = cast[CFStringCreateWithCStringProc](cfLib.symAddr("CFStringCreateWithCString"))
  let cfStrGet = cast[CFStringGetCStringProc](cfLib.symAddr("CFStringGetCString"))
  let cfDictCreate = cast[CFDictionaryCreateMutableProc](cfLib.symAddr("CFDictionaryCreateMutable"))
  let cfDictSet = cast[CFDictionarySetValueProc](cfLib.symAddr("CFDictionarySetValue"))
  let cfArrCreate = cast[CFArrayCreateMutableProc](cfLib.symAddr("CFArrayCreateMutable"))
  let cfArrAppend = cast[CFArrayAppendValueProc](cfLib.symAddr("CFArrayAppendValue"))
  let cfNumCreate = cast[CFNumberCreateProc](cfLib.symAddr("CFNumberCreate"))
  let cfRelease = cast[CFReleaseProc](cfLib.symAddr("CFRelease"))
  let cfDictKeyCb = cfLib.symAddr("kCFTypeDictionaryKeyCallBacks")
  let cfDictValCb = cfLib.symAddr("kCFTypeDictionaryValueCallBacks")
  let cfArrCb = cfLib.symAddr("kCFTypeArrayCallBacks")
  let cfBoolTruePtr = cast[ptr pointer](cfLib.symAddr("kCFBooleanTrue"))

  let getPropSize = cast[AudioObjectGetPropertyDataSizeProc](caLib.symAddr("AudioObjectGetPropertyDataSize"))
  let getProp = cast[AudioObjectGetPropertyDataProc](caLib.symAddr("AudioObjectGetPropertyData"))
  let createAgg = cast[AudioHardwareCreateAggregateDeviceProc](caLib.symAddr("AudioHardwareCreateAggregateDevice"))
  gDestroyAgg = cast[AudioHardwareDestroyAggregateDeviceProc](caLib.symAddr("AudioHardwareDestroyAggregateDevice"))

  proc cfStr(s: string): pointer =
    cfStrCreate(nil, s.cstring, kCFStringEncodingUTF8)

  proc cfToNim(p: pointer): string =
    if p == nil: return ""
    var buf = newString(512)
    if cfStrGet(p, buf.cstring, clong(buf.len), kCFStringEncodingUTF8):
      result = $buf.cstring
    cfRelease(p)

  proc getDevString(id: AudioObjectID, sel: uint32): string =
    var adr = AudioObjectPropertyAddress(
      mSelector: sel,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    var cfVal: pointer = nil
    var sz = uint32(sizeof(pointer))
    if getProp(id, addr adr, 0, nil, addr sz, addr cfVal) == 0:
      return cfToNim(cfVal)

  proc hasOutputStreams(id: AudioObjectID): bool =
    var adr = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyStreams,
      mScope: kAudioObjectPropertyScopeOutput,
      mElement: kAudioObjectPropertyElementMain
    )
    var sz: uint32 = 0
    getPropSize(id, addr adr, 0, nil, addr sz) == 0 and sz > 0

  var devAddr = AudioObjectPropertyAddress(
    mSelector: kAudioHardwarePropertyDevices,
    mScope: kAudioObjectPropertyScopeGlobal,
    mElement: kAudioObjectPropertyElementMain
  )
  var bytes: uint32 = 0
  if getPropSize(kAudioObjectSystemObject, addr devAddr, 0, nil, addr bytes) != 0 or bytes == 0:
    stderr.writeLine("Error: No CoreAudio devices found.")
    quit(1)

  let count = int(bytes) div sizeof(AudioObjectID)
  var ids = newSeq[AudioObjectID](count)
  if getProp(kAudioObjectSystemObject, addr devAddr, 0, nil, addr bytes, addr ids[0]) != 0:
    stderr.writeLine("Error: Failed to enumerate CoreAudio devices.")
    quit(1)

  var outputs: seq[MacDevice] = @[]
  for id in ids:
    if hasOutputStreams(id):
      let name = getDevString(id, kAudioObjectPropertyName)
      let uid = getDevString(id, kAudioDevicePropertyDeviceUID)
      if name.len > 0 and uid.len > 0 and uid != "com.nimecho.multioutput":
        outputs.add(MacDevice(id: id, uid: uid, name: name))

  if listOnly:
    for i, d in outputs:
      echo fmt"[{i + 1}] {d.name} ({d.uid})"
    quit(0)

  if forcePick or sourceNeedle.len == 0 or targetNeedles.len == 0:
    echo "Available macOS audio outputs:"
    for i, d in outputs:
      echo fmt"  [{i + 1}] {d.name}"
    stdout.write("\nPick Main Output number (e.g. 1): ")
    stdout.flushFile()
    let srcIdx = parseInt(stdin.readLine().strip()) - 1
    if srcIdx < 0 or srcIdx >= outputs.len: quit("Invalid selection.", 1)
    sourceNeedle = outputs[srcIdx].name
    stdout.write("Pick 1 or more Mirror Target numbers, comma-separated (e.g. 2 or 2,3): ")
    stdout.flushFile()
    targetNeedles = @[]
    for part in stdin.readLine().strip().split(','):
      let p = part.strip()
      if p.len == 0: continue
      let idx = parseInt(p) - 1
      if idx >= 0 and idx < outputs.len and idx != srcIdx:
        targetNeedles.add(outputs[idx].name)
    if targetNeedles.len == 0: quit("No valid mirror targets selected.", 1)

  var mainDev: MacDevice
  var foundMain = false
  for d in outputs:
    if matchesDevice(d, sourceNeedle):
      mainDev = d
      foundMain = true
      break
  if not foundMain:
    stderr.writeLine(fmt"Error: Main output '{sourceNeedle}' not found. Run `nimecho --list`.")
    quit(1)

  var targets: seq[MacDevice] = @[]
  for needle in targetNeedles:
    for d in outputs:
      if d.uid != mainDev.uid and matchesDevice(d, needle):
        var dup = false
        for ex in targets:
          if ex.uid == d.uid: dup = true
        if not dup: targets.add(d)
        break
  if targets.len == 0:
    stderr.writeLine("Error: No matching mirror targets found. Run `nimecho --list`.")
    quit(1)

  saveConfig(cfgPath, mainDev.name, targetNeedles)

  let subArr = cfArrCreate(nil, 0, cfArrCb)
  var driftOn: int32 = 1
  let cfDrift = cfNumCreate(nil, kCFNumberSInt32Type, addr driftOn)

  # Main device (clock master)
  let mainSub = cfDictCreate(nil, 0, cfDictKeyCb, cfDictValCb)
  cfDictSet(mainSub, cfStr("uid"), cfStr(mainDev.uid))
  cfArrAppend(subArr, mainSub)

  # Mirrored target devices (with CoreAudio hardware drift compensation)
  for t in targets:
    let sub = cfDictCreate(nil, 0, cfDictKeyCb, cfDictValCb)
    cfDictSet(sub, cfStr("uid"), cfStr(t.uid))
    cfDictSet(sub, cfStr("drift"), cfDrift)
    cfArrAppend(subArr, sub)

  let desc = cfDictCreate(nil, 0, cfDictKeyCb, cfDictValCb)
  cfDictSet(desc, cfStr("uid"), cfStr("com.nimecho.multioutput"))
  cfDictSet(desc, cfStr("name"), cfStr("NimEcho Multi-Output"))
  cfDictSet(desc, cfStr("master"), cfStr(mainDev.uid))
  cfDictSet(desc, cfStr("stacked"), cfBoolTruePtr[])
  cfDictSet(desc, cfStr("subdevices"), subArr)

  let status = createAgg(desc, addr gAggregateId)
  if status != 0 or gAggregateId == 0:
    stderr.writeLine(fmt"Error: AudioHardwareCreateAggregateDevice failed (OSStatus={status}).")
    quit(1)

  setControlCHook(cleanupMac)
  echo fmt"NimEcho v{AppVersion} — created CoreAudio device 'NimEcho Multi-Output':"
  echo fmt"  Main Output : {mainDev.name}"
  for t in targets:
    echo fmt"  Mirror To   : {t.name} (drift compensation on)"
  echo "\nSelect 'NimEcho Multi-Output' in macOS Sound settings. Press Ctrl+C to stop and remove it."

  while gKeepRunning:
    sleep(250)

  cleanupMac()
  echo "\nNimEcho stopped cleanly."
