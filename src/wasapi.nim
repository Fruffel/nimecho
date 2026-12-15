import std/[atomics, locks, os, strformat, strutils, times]

const headerPath = currentSourcePath().parentDir() / "wasapi_com.h"
{.pragma: wasapiH, header: headerPath.}
{.passL: "-lole32 -lwinmm -lavrt".}

proc am_co_init(): cint {.importc, wasapiH.}
proc am_co_uninit() {.importc, wasapiH.}
proc am_timer_begin() {.importc, wasapiH.}
proc am_timer_end() {.importc, wasapiH.}
proc am_sleep_ms(ms: cuint) {.importc, wasapiH.}
proc am_mmcss_enter(out_task_idx: ptr cuint): pointer {.importc, wasapiH.}
proc am_mmcss_leave(handle: pointer) {.importc, wasapiH.}

proc am_find_render_device(
  needle: cstring,
  out_dev: ptr pointer,
  out_name: cstring,
  name_cap: cint
): cint {.importc, wasapiH.}

proc am_list_render_devices(out_buf: cstring, cap: cint): cint {.importc, wasapiH.}

proc am_open_loopback(
  dev_ptr: pointer,
  out_client: ptr pointer,
  out_cap: ptr pointer,
  out_wfx: ptr pointer,
  out_buf_frames: ptr cuint
): cint {.importc, wasapiH.}

proc am_open_render(
  dev_ptr: pointer,
  wfx_ptr: pointer,
  out_client: ptr pointer,
  out_ren: ptr pointer,
  out_buf_frames: ptr cuint
): cint {.importc, wasapiH.}

proc am_wfx_info(
  wfx_ptr: pointer,
  sample_rate: ptr cuint,
  channels: ptr cushort,
  block_align: ptr cushort,
  bits_per_sample: ptr cushort,
  is_float: ptr cint
) {.importc, wasapiH.}

proc am_cap_next_size(cap_ptr: pointer, out_frames: ptr cuint): cint {.importc, wasapiH.}
proc am_cap_get_buf(
  cap_ptr: pointer,
  out_data: ptr pointer,
  out_frames: ptr cuint,
  out_flags: ptr cuint
): cint {.importc, wasapiH.}
proc am_cap_release_buf(cap_ptr: pointer, frames: cuint): cint {.importc, wasapiH.}

proc am_ren_get_padding(client_ptr: pointer, out_padding: ptr cuint): cint {.importc, wasapiH.}
proc am_ren_get_buf(ren_ptr: pointer, frames: cuint, out_data: ptr pointer): cint {.importc, wasapiH.}
proc am_ren_release_buf(ren_ptr: pointer, frames: cuint, flags: cuint): cint {.importc, wasapiH.}

proc am_client_stop(client_ptr: pointer) {.importc, wasapiH.}
proc am_release_com(p: pointer) {.importc, wasapiH.}
proc am_free_wfx(p: pointer) {.importc, wasapiH.}

const
  AUDCLNT_BUFFERFLAGS_SILENT = 0x00000002'u32

type
  StatusCallback* = proc(statusCode: int32, label: string) {.gcsafe.}

  MirrorWorkerOpts* = object
    smokeTestMs*: int
    onStatus*: StatusCallback

  MirrorControl* = object
    stopFlag*: Atomic[bool]
    pausedFlag*: Atomic[bool]
    reconnectFlag*: Atomic[bool]
    smokeOk*: Atomic[bool]
    packetsCopied*: Atomic[int64]
    cfgLock*: Lock
    sourceNeedle*: string
    targetNeedles*: seq[string]

  RenderTarget = object
    dev: pointer
    client: pointer
    ren: pointer
    bufFrames: cuint
    name: string
    wasIdle: bool

var gLogPath {.global.}: string

proc initControl*(ctrl: var MirrorControl, source: string, targets: seq[string]) =
  initLock(ctrl.cfgLock)
  withLock(ctrl.cfgLock):
    ctrl.sourceNeedle = source
    ctrl.targetNeedles = targets

proc deinitControl*(ctrl: var MirrorControl) =
  deinitLock(ctrl.cfgLock)

proc getRouting*(ctrl: ptr MirrorControl): tuple[source: string, targets: seq[string]] {.gcsafe.} =
  withLock(ctrl[].cfgLock):
    result = (ctrl[].sourceNeedle, ctrl[].targetNeedles)

proc setRouting*(ctrl: ptr MirrorControl, source: string, targets: seq[string]) {.gcsafe.} =
  withLock(ctrl[].cfgLock):
    ctrl[].sourceNeedle = source
    ctrl[].targetNeedles = targets
  ctrl[].reconnectFlag.store(true)

proc initLog*(path: string) =
  gLogPath = path
  try:
    createDir(path.parentDir())
    writeFile(path, "")
  except CatchableError:
    discard

proc logMsg*(msg: string) {.gcsafe.} =
  let ts = now().format("yyyy-MM-dd HH:mm:ss")
  let line = fmt"[{ts}] {msg}" & "\n"
  {.cast(gcsafe).}:
    if gLogPath.len > 0:
      try:
        let f = open(gLogPath, fmAppend)
        defer: f.close()
        f.write(line)
      except CatchableError:
        discard

proc listRenderDevices*(): seq[string] {.gcsafe.} =
  discard am_co_init()
  defer: am_co_uninit()
  var buf = newString(16384)
  if am_list_render_devices(buf.cstring, cint(buf.len)) == 0:
    let raw = $buf.cstring
    for line in raw.splitLines():
      let trimmed = line.strip()
      if trimmed.len > 0:
        result.add(trimmed)

proc shortName(devName: string): string =
  # Compact friendly name for tray tooltip (127-char Win32 limit)
  let openIdx = devName.find('(')
  let closeIdx = devName.rfind(')')
  if openIdx >= 0 and closeIdx > openIdx + 1:
    result = devName[openIdx + 1 ..< closeIdx].strip()
  else:
    result = devName.strip()
  if result.len > 28:
    result = result[0 ..< 25] & "..."

proc resampleFloatLinear(
  srcPtr: pointer,
  dstPtr: pointer,
  inFrames: int,
  outFrames: int,
  channels: int
) {.inline.} =
  let src = cast[ptr UncheckedArray[float32]](srcPtr)
  let dst = cast[ptr UncheckedArray[float32]](dstPtr)
  if outFrames <= 1 or inFrames <= 1:
    copyMem(dstPtr, srcPtr, min(inFrames, outFrames) * channels * sizeof(float32))
    return
  let scale = float64(inFrames - 1) / float64(outFrames - 1)
  for i in 0 ..< outFrames:
    let pos = float64(i) * scale
    let idx0 = int(pos)
    let idx1 = if idx0 + 1 < inFrames: idx0 + 1 else: inFrames - 1
    let frac = float32(pos - float64(idx0))
    let invFrac = 1.0'f32 - frac
    let dstBase = i * channels
    let srcBase0 = idx0 * channels
    let srcBase1 = idx1 * channels
    for c in 0 ..< channels:
      dst[dstBase + c] = src[srcBase0 + c] * invFrac + src[srcBase1 + c] * frac

proc writeSilence(ren: pointer, frames: uint32): cint {.inline.} =
  if frames == 0: return 0
  var dstPtr: pointer = nil
  let rc = am_ren_get_buf(ren, cuint(frames), addr dstPtr)
  if rc != 0: return rc
  return am_ren_release_buf(ren, cuint(frames), AUDCLNT_BUFFERFLAGS_SILENT)

proc closeTarget(t: var RenderTarget) =
  if t.client != nil:
    am_client_stop(t.client)
  if t.ren != nil:
    am_release_com(t.ren)
    t.ren = nil
  if t.client != nil:
    am_release_com(t.client)
    t.client = nil
  if t.dev != nil:
    am_release_com(t.dev)
    t.dev = nil

proc runMirrorSession(
  opts: MirrorWorkerOpts,
  ctrl: ptr MirrorControl,
  startTimeMs: int64
): bool {.gcsafe.} =
  let (sourceNeedle, targetNeedles) = getRouting(ctrl)

  if sourceNeedle.len == 0:
    if opts.onStatus != nil:
      opts.onStatus(2, "Select a Main Output device")
    return false

  if targetNeedles.len == 0:
    if opts.onStatus != nil:
      opts.onStatus(1, "No mirror targets selected")
    return false

  var srcDev: pointer = nil
  var srcNameBuf = newString(512)
  let rcSrc = am_find_render_device(sourceNeedle.cstring, addr srcDev, srcNameBuf.cstring, cint(srcNameBuf.len))
  defer:
    if srcDev != nil: am_release_com(srcDev)

  if rcSrc != 0 or srcDev == nil:
    logMsg(fmt"Waiting for main output device: '{sourceNeedle}'")
    if opts.onStatus != nil:
      opts.onStatus(2, fmt"Waiting: {shortName(sourceNeedle)}")
    return false

  let srcName = $srcNameBuf.cstring

  var capClient, capSvc, wfx: pointer = nil
  var capBufFrames: cuint = 0
  let hrCap = am_open_loopback(srcDev, addr capClient, addr capSvc, addr wfx, addr capBufFrames)
  if hrCap != 0:
    logMsg(fmt"Failed to open loopback on '{srcName}': hr=0x{toHex(cast[uint32](hrCap), 8)}")
    if opts.onStatus != nil:
      opts.onStatus(2, "Waiting: loopback init failed")
    return false

  defer:
    if capClient != nil: am_client_stop(capClient)
    if capSvc != nil: am_release_com(capSvc)
    if capClient != nil: am_release_com(capClient)
    if wfx != nil: am_free_wfx(wfx)

  var targets: seq[RenderTarget] = @[]
  defer:
    for i in 0 ..< targets.len:
      closeTarget(targets[i])

  for needle in targetNeedles:
    var dstDev: pointer = nil
    var dstNameBuf = newString(512)
    if am_find_render_device(needle.cstring, addr dstDev, dstNameBuf.cstring, cint(dstNameBuf.len)) != 0 or dstDev == nil:
      logMsg(fmt"Target not currently active: '{needle}'")
      continue

    let dstName = $dstNameBuf.cstring
    if cmpIgnoreCase(dstName, srcName) == 0:
      am_release_com(dstDev)
      continue

    # Avoid opening the exact same target twice
    var dup = false
    for existing in targets:
      if cmpIgnoreCase(existing.name, dstName) == 0:
        dup = true
        break
    if dup:
      am_release_com(dstDev)
      continue

    var renClient, renSvc: pointer = nil
    var renBufFrames: cuint = 0
    let hrRen = am_open_render(dstDev, wfx, addr renClient, addr renSvc, addr renBufFrames)
    if hrRen != 0:
      logMsg(fmt"Failed to open render on '{dstName}': hr=0x{toHex(cast[uint32](hrRen), 8)}")
      am_release_com(dstDev)
      continue

    targets.add(RenderTarget(
      dev: dstDev,
      client: renClient,
      ren: renSvc,
      bufFrames: renBufFrames,
      name: dstName,
      wasIdle: true
    ))

  if targets.len == 0:
    logMsg("Waiting for mirror target device(s)...")
    if opts.onStatus != nil:
      opts.onStatus(2, "Waiting for target device(s)")
    return false

  var sampleRate: cuint = 0
  var channels, blockAlign, bitsPerSample: cushort = 0
  var isFloatInt: cint = 0
  am_wfx_info(wfx, addr sampleRate, addr channels, addr blockAlign, addr bitsPerSample, addr isFloatInt)
  let isFloat = isFloatInt != 0

  var targetNames: seq[string] = @[]
  for t in targets:
    targetNames.add(t.name)
  let joinedTargets = targetNames.join(", ")
  logMsg(fmt"Connected: '{srcName}' -> [{joinedTargets}] ({sampleRate} Hz, {channels} ch, {bitsPerSample}-bit, float={isFloat}, capBuf={capBufFrames})")

  if opts.onStatus != nil:
    if targets.len == 1:
      opts.onStatus(0, fmt"Active: {shortName(srcName)} -> {shortName(targets[0].name)}")
    else:
      opts.onStatus(0, fmt"Active: {shortName(srcName)} -> {targets.len} devices")

  ctrl[].smokeOk.store(true)

  let sr = int(sampleRate)
  let preRollFrames = uint32(max(1, sr * 8 div 1000))
  let lowFrames     = uint32(max(1, sr * 5 div 1000))
  let highFrames    = uint32(max(1, sr * 22 div 1000))
  let high2Frames   = uint32(max(1, sr * 30 div 1000))
  let maxFrames     = uint32(max(1, sr * 42 div 1000))

  var idleCycles = 0

  while not ctrl[].stopFlag.load():
    if ctrl[].pausedFlag.load() or ctrl[].reconnectFlag.load():
      return true

    if opts.smokeTestMs > 0:
      let elapsedMs = int64(epochTime() * 1000.0) - startTimeMs
      if elapsedMs >= int64(opts.smokeTestMs):
        ctrl[].stopFlag.store(true)
        return true

    var packetFrames: cuint = 0
    let hrNext = am_cap_next_size(capSvc, addr packetFrames)
    if hrNext != 0:
      logMsg(fmt"Loopback stream interrupted (hr=0x{toHex(cast[uint32](hrNext), 8)}), reconnecting...")
      return false

    if packetFrames == 0:
      inc idleCycles
      if idleCycles > 20:
        for i in 0 ..< targets.len:
          targets[i].wasIdle = true
      am_sleep_ms(3)
      continue

    idleCycles = 0

    while packetFrames > 0 and not ctrl[].stopFlag.load() and not ctrl[].pausedFlag.load() and not ctrl[].reconnectFlag.load():
      var srcPtr: pointer = nil
      var numFrames: cuint = 0
      var capFlags: cuint = 0
      let hrGet = am_cap_get_buf(capSvc, addr srcPtr, addr numFrames, addr capFlags)
      if hrGet != 0:
        logMsg(fmt"Capture GetBuffer failed (hr=0x{toHex(cast[uint32](hrGet), 8)}), reconnecting...")
        return false

      let isSilent = (capFlags and AUDCLNT_BUFFERFLAGS_SILENT) != 0
      var targetFailed = false

      if numFrames > 0:
        for i in 0 ..< targets.len:
          var padding: cuint = 0
          let hrPad = am_ren_get_padding(targets[i].client, addr padding)
          if hrPad != 0:
            logMsg(fmt"Render padding failed on '{targets[i].name}' (hr=0x{toHex(cast[uint32](hrPad), 8)}), reconnecting...")
            targetFailed = true
            break

          if targets[i].wasIdle:
            targets[i].wasIdle = false
            if padding < preRollFrames and targets[i].bufFrames > padding:
              let toPad = min(preRollFrames - padding, targets[i].bufFrames - padding)
              if toPad > 0:
                discard writeSilence(targets[i].ren, toPad)
                padding += toPad

          if padding > maxFrames:
            continue

          var outFrames = uint32(numFrames)
          if isFloat and numFrames >= 32:
            if padding > high2Frames:
              outFrames = uint32(numFrames) - 2
            elif padding > highFrames:
              outFrames = uint32(numFrames) - 1
            elif padding < lowFrames:
              outFrames = uint32(numFrames) + 1

          let avail = if targets[i].bufFrames > padding: uint32(targets[i].bufFrames - padding) else: 0'u32
          if outFrames > avail:
            outFrames = avail

          if outFrames > 0:
            var dstPtr: pointer = nil
            let hrRenGet = am_ren_get_buf(targets[i].ren, cuint(outFrames), addr dstPtr)
            if hrRenGet != 0:
              logMsg(fmt"Render GetBuffer failed on '{targets[i].name}' (hr=0x{toHex(cast[uint32](hrRenGet), 8)}), reconnecting...")
              targetFailed = true
              break

            if isSilent or srcPtr == nil:
              if am_ren_release_buf(targets[i].ren, cuint(outFrames), AUDCLNT_BUFFERFLAGS_SILENT) != 0:
                targetFailed = true
                break
            else:
              if outFrames == uint32(numFrames):
                copyMem(dstPtr, srcPtr, int(numFrames) * int(blockAlign))
              elif isFloat:
                resampleFloatLinear(srcPtr, dstPtr, int(numFrames), int(outFrames), int(channels))
              else:
                copyMem(dstPtr, srcPtr, int(min(outFrames, uint32(numFrames))) * int(blockAlign))

              if am_ren_release_buf(targets[i].ren, cuint(outFrames), 0) != 0:
                targetFailed = true
                break

            discard ctrl[].packetsCopied.fetchAdd(1)

      let hrCapRel = am_cap_release_buf(capSvc, numFrames)
      if targetFailed or hrCapRel != 0:
        return false

      if am_cap_next_size(capSvc, addr packetFrames) != 0:
        return false

  return true

proc mirrorWorker*(args: tuple[opts: MirrorWorkerOpts, ctrl: ptr MirrorControl]) {.thread, gcsafe.} =
  let (opts, ctrl) = args
  let hrCo = am_co_init()
  if hrCo != 0:
    logMsg(fmt"CoInitializeEx failed: 0x{toHex(cast[uint32](hrCo), 8)}")
    return
  defer: am_co_uninit()

  am_timer_begin()
  defer: am_timer_end()

  var taskIdx: cuint = 0
  let mmcss = am_mmcss_enter(addr taskIdx)
  defer: am_mmcss_leave(mmcss)

  let startTimeMs = int64(epochTime() * 1000.0)

  while not ctrl[].stopFlag.load():
    if ctrl[].pausedFlag.load():
      if opts.onStatus != nil:
        opts.onStatus(1, "Paused (Main output only)")
      while ctrl[].pausedFlag.load() and not ctrl[].stopFlag.load():
        am_sleep_ms(100)
      if ctrl[].stopFlag.load():
        break

    if ctrl[].reconnectFlag.load():
      ctrl[].reconnectFlag.store(false)
      logMsg("Reconnecting audio streams...")

    let cleanExit = runMirrorSession(opts, ctrl, startTimeMs)
    if ctrl[].stopFlag.load():
      break

    if opts.smokeTestMs > 0:
      let elapsedMs = int64(epochTime() * 1000.0) - startTimeMs
      if elapsedMs >= int64(opts.smokeTestMs):
        ctrl[].stopFlag.store(true)
        break

    if not cleanExit:
      for _ in 0 ..< 15:
        if ctrl[].stopFlag.load() or ctrl[].reconnectFlag.load():
          break
        am_sleep_ms(100)
