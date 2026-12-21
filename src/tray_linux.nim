## Pure-Nim Linux System Tray (StatusNotifierItem + com.canonical.dbusmenu)
## Speaks the D-Bus session wire protocol directly over Unix sockets so NimEcho
## compiles as a zero-dependency static musl binary on Linux x86_64 and ARM64.

import std/[os, posix, strutils]

const
  TrayIdToggle*     = 1001'i32
  TrayIdReconnect*  = 1002'i32
  TrayIdAutostart*  = 1003'i32
  TrayIdExit*       = 1004'i32
  TrayIdStatus*     = 1005'i32
  TrayIdSep1*       = 1010'i32
  TrayIdSep2*       = 1011'i32
  TrayIdSep3*       = 1012'i32
  TrayIdSrcMenu*    = 1020'i32
  TrayIdDstMenu*    = 1021'i32
  TrayIdNoDevSrc*   = 1022'i32
  TrayIdNoDevDst*   = 1023'i32
  TrayIdSourceBase* = 2000'i32
  TrayIdTargetBase* = 3000'i32
  TrayMaxMenuDevs*  = 64'i32

  TrayStatusActive*  = 0'i32
  TrayStatusPaused*  = 1'i32
  TrayStatusWaiting* = 2'i32

  SniObjPath  = "/StatusNotifierItem"
  MenuObjPath = "/MenuBar"
  SniIface    = "org.kde.StatusNotifierItem"
  MenuIface   = "com.canonical.dbusmenu"
  PropsIface  = "org.freedesktop.DBus.Properties"
  IntroIface  = "org.freedesktop.DBus.Introspectable"
  PeerIface   = "org.freedesktop.DBus.Peer"
  WatcherBus  = "org.kde.StatusNotifierWatcher"
  WatcherPath = "/StatusNotifierWatcher"

type
  TrayDevice* = object
    name*: string
    isSource*: bool
    isTarget*: bool

  TrayActionProc* = proc(actionId: int32)
  TrayRefreshProc* = proc()

  DbusMsgType = enum
    mtInvalid = 0'u8
    mtMethodCall = 1'u8
    mtMethodReturn = 2'u8
    mtError = 3'u8
    mtSignal = 4'u8

  DbusHeaderField = enum
    hfPath = 1'u8
    hfInterface = 2'u8
    hfMember = 3'u8
    hfErrorName = 4'u8
    hfReplySerial = 5'u8
    hfDestination = 6'u8
    hfSender = 7'u8
    hfSignature = 8'u8

  DbusMessage = object
    msgType: DbusMsgType
    flags: uint8
    serial: uint32
    replySerial: uint32
    path: string
    iface: string
    member: string
    errorName: string
    sender: string
    dest: string
    sig: string
    body: seq[byte]
    bigEndian: bool

  DbusWriter = object
    buf: seq[byte]

  DbusReader = object
    data: ptr UncheckedArray[byte]
    len: int
    pos: int
    bigEndian: bool

  MenuNode = object
    id: int32
    label: string
    isSeparator: bool
    enabled: bool
    toggleType: string   # "", "checkmark", "radio"
    toggleState: int32   # -1=none, 0=unchecked, 1=checked
    isSubmenu: bool
    children: seq[MenuNode]

  LinuxTray* = ref object
    fd: cint
    connected: bool
    uniqueName: string
    wellKnownName: string
    nextSerial: uint32
    rxBuf: seq[byte]
    statusCode: int32
    statusLabel: string
    tooltipSubtitle: string
    autostartEnabled: bool
    devices: seq[TrayDevice]
    menuRevision: uint32
    icons: array[3, seq[byte]]  # 32x32 ARGB32 network-order pixels
    onAction: TrayActionProc
    onRefresh: TrayRefreshProc

# ---------------------------------------------------------------------------
# D-Bus binary writer (always little-endian 'l')
# ---------------------------------------------------------------------------

proc padTo(w: var DbusWriter, align: int) =
  let rem = w.buf.len mod align
  if rem != 0:
    for _ in 0 ..< (align - rem):
      w.buf.add(0'u8)

proc writeU8(w: var DbusWriter, v: uint8) =
  w.buf.add(v)

proc writeU32(w: var DbusWriter, v: uint32) =
  w.padTo(4)
  w.buf.add(uint8(v and 0xFF'u32))
  w.buf.add(uint8((v shr 8) and 0xFF'u32))
  w.buf.add(uint8((v shr 16) and 0xFF'u32))
  w.buf.add(uint8((v shr 24) and 0xFF'u32))

proc writeI32(w: var DbusWriter, v: int32) =
  w.writeU32(cast[uint32](v))

proc writeBool(w: var DbusWriter, v: bool) =
  w.writeU32(if v: 1'u32 else: 0'u32)

proc writeStr(w: var DbusWriter, s: string) =
  w.writeU32(uint32(s.len))
  for ch in s:
    w.buf.add(uint8(ord(ch)))
  w.buf.add(0'u8)

proc writeObjPath(w: var DbusWriter, s: string) =
  w.writeStr(s)

proc writeSig(w: var DbusWriter, s: string) =
  w.writeU8(uint8(s.len))
  for ch in s:
    w.buf.add(uint8(ord(ch)))
  w.buf.add(0'u8)

proc patchU32(w: var DbusWriter, offset: int, v: uint32) =
  w.buf[offset + 0] = uint8(v and 0xFF'u32)
  w.buf[offset + 1] = uint8((v shr 8) and 0xFF'u32)
  w.buf[offset + 2] = uint8((v shr 16) and 0xFF'u32)
  w.buf[offset + 3] = uint8((v shr 24) and 0xFF'u32)

proc beginArray(w: var DbusWriter, elemAlign: int): tuple[lenOff, startOff: int] =
  w.padTo(4)
  let lenOff = w.buf.len
  w.writeU32(0'u32)
  w.padTo(elemAlign)
  (lenOff, w.buf.len)

proc endArray(w: var DbusWriter, mark: tuple[lenOff, startOff: int]) =
  let byteLen = uint32(w.buf.len - mark.startOff)
  w.patchU32(mark.lenOff, byteLen)

proc writeByteArray(w: var DbusWriter, bytes: openArray[byte]) =
  w.writeU32(uint32(bytes.len))
  if bytes.len > 0:
    let oldLen = w.buf.len
    w.buf.setLen(oldLen + bytes.len)
    copyMem(addr w.buf[oldLen], unsafeAddr bytes[0], bytes.len)

proc writeVariantStr(w: var DbusWriter, s: string) =
  w.writeSig("s")
  w.writeStr(s)

proc writeVariantObjPath(w: var DbusWriter, s: string) =
  w.writeSig("o")
  w.writeObjPath(s)

proc writeVariantBool(w: var DbusWriter, v: bool) =
  w.writeSig("b")
  w.writeBool(v)

proc writeVariantI32(w: var DbusWriter, v: int32) =
  w.writeSig("i")
  w.writeI32(v)

proc writeVariantU32(w: var DbusWriter, v: uint32) =
  w.writeSig("u")
  w.writeU32(v)

proc writeVariantEmptyStrArray(w: var DbusWriter) =
  w.writeSig("as")
  let m = w.beginArray(4)
  w.endArray(m)

proc writeVariantEmptyPixmapArray(w: var DbusWriter) =
  w.writeSig("a(iiay)")
  let m = w.beginArray(8)
  w.endArray(m)

proc writeVariantPixmap(w: var DbusWriter, size: int32, pixels: openArray[byte]) =
  w.writeSig("a(iiay)")
  let m = w.beginArray(8)
  w.padTo(8)
  w.writeI32(size)
  w.writeI32(size)
  w.writeByteArray(pixels)
  w.endArray(m)

proc writeVariantToolTip(w: var DbusWriter, title, subtitle: string) =
  w.writeSig("(sa(iiay)ss)")
  w.padTo(8)
  w.writeStr("")
  let pm = w.beginArray(8)
  w.endArray(pm)
  w.writeStr(title)
  w.writeStr(subtitle)

proc writeDictStr(w: var DbusWriter, key, val: string) =
  w.padTo(8)
  w.writeStr(key)
  w.writeVariantStr(val)

proc writeDictObjPath(w: var DbusWriter, key, val: string) =
  w.padTo(8)
  w.writeStr(key)
  w.writeVariantObjPath(val)

proc writeDictBool(w: var DbusWriter, key: string, val: bool) =
  w.padTo(8)
  w.writeStr(key)
  w.writeVariantBool(val)

proc writeDictI32(w: var DbusWriter, key: string, val: int32) =
  w.padTo(8)
  w.writeStr(key)
  w.writeVariantI32(val)

proc writeDictU32(w: var DbusWriter, key: string, val: uint32) =
  w.padTo(8)
  w.writeStr(key)
  w.writeVariantU32(val)

proc writeHeaderFieldStr(w: var DbusWriter, code: DbusHeaderField, sig: string, val: string) =
  w.padTo(8)
  w.writeU8(uint8(code))
  w.writeSig(sig)
  w.writeStr(val)

proc writeHeaderFieldSig(w: var DbusWriter, code: DbusHeaderField, val: string) =
  w.padTo(8)
  w.writeU8(uint8(code))
  w.writeSig("g")
  w.writeSig(val)

proc writeHeaderFieldU32(w: var DbusWriter, code: DbusHeaderField, val: uint32) =
  w.padTo(8)
  w.writeU8(uint8(code))
  w.writeSig("u")
  w.writeU32(val)

proc buildDbusMessage(
  msgType: DbusMsgType,
  serial: uint32,
  flags: uint8 = 0'u8,
  path = "",
  iface = "",
  member = "",
  errorName = "",
  dest = "",
  replySerial: uint32 = 0'u32,
  sig = "",
  body: openArray[byte] = []
): seq[byte] =
  var w: DbusWriter
  w.writeU8(uint8(ord('l')))
  w.writeU8(uint8(msgType))
  w.writeU8(flags)
  w.writeU8(1'u8)
  w.writeU32(uint32(body.len))
  w.writeU32(serial)

  let fields = w.beginArray(8)
  if path.len > 0:
    w.writeHeaderFieldStr(hfPath, "o", path)
  if iface.len > 0:
    w.writeHeaderFieldStr(hfInterface, "s", iface)
  if member.len > 0:
    w.writeHeaderFieldStr(hfMember, "s", member)
  if errorName.len > 0:
    w.writeHeaderFieldStr(hfErrorName, "s", errorName)
  if replySerial != 0'u32:
    w.writeHeaderFieldU32(hfReplySerial, replySerial)
  if dest.len > 0:
    w.writeHeaderFieldStr(hfDestination, "s", dest)
  if sig.len > 0:
    w.writeHeaderFieldSig(hfSignature, sig)
  w.endArray(fields)
  w.padTo(8)

  if body.len > 0:
    let oldLen = w.buf.len
    w.buf.setLen(oldLen + body.len)
    copyMem(addr w.buf[oldLen], unsafeAddr body[0], body.len)
  w.buf

# ---------------------------------------------------------------------------
# D-Bus binary reader
# ---------------------------------------------------------------------------

proc initReader(buf: openArray[byte], bigEndian: bool, startPos = 0): DbusReader =
  result.len = buf.len
  result.pos = startPos
  result.bigEndian = bigEndian
  if buf.len > 0:
    result.data = cast[ptr UncheckedArray[byte]](unsafeAddr buf[0])

proc alignTo(r: var DbusReader, align: int): bool =
  let rem = r.pos mod align
  if rem != 0:
    let pad = align - rem
    if r.pos + pad > r.len: return false
    r.pos += pad
  true

proc readU8(r: var DbusReader, v: var uint8): bool =
  if r.pos + 1 > r.len: return false
  v = r.data[r.pos]
  r.pos += 1
  true

proc readU32(r: var DbusReader, v: var uint32): bool =
  if not r.alignTo(4): return false
  if r.pos + 4 > r.len: return false
  let b0 = uint32(r.data[r.pos])
  let b1 = uint32(r.data[r.pos + 1])
  let b2 = uint32(r.data[r.pos + 2])
  let b3 = uint32(r.data[r.pos + 3])
  r.pos += 4
  if r.bigEndian:
    v = (b0 shl 24) or (b1 shl 16) or (b2 shl 8) or b3
  else:
    v = b0 or (b1 shl 8) or (b2 shl 16) or (b3 shl 24)
  true

proc readI32(r: var DbusReader, v: var int32): bool =
  var u: uint32
  if not r.readU32(u): return false
  v = cast[int32](u)
  true

proc readStr(r: var DbusReader, s: var string): bool =
  var n: uint32
  if not r.readU32(n): return false
  let ni = int(n)
  if ni < 0 or r.pos + ni + 1 > r.len: return false
  s = newString(ni)
  if ni > 0:
    copyMem(addr s[0], addr r.data[r.pos], ni)
  r.pos += ni + 1
  true

proc readSig(r: var DbusReader, s: var string): bool =
  var n: uint8
  if not r.readU8(n): return false
  let ni = int(n)
  if r.pos + ni + 1 > r.len: return false
  s = newString(ni)
  if ni > 0:
    copyMem(addr s[0], addr r.data[r.pos], ni)
  r.pos += ni + 1
  true

proc elemAlignForSig(sig: string, idx: int): int =
  if idx >= sig.len: return 1
  case sig[idx]
  of 'y', 'g', 'v': 1
  of 'n', 'q': 2
  of 'b', 'i', 'u', 's', 'o', 'h', 'a': 4
  of 'x', 't', 'd', '(', '{': 8
  else: 1

proc skipCompleteType(r: var DbusReader, sig: string, idx: var int): bool =
  if idx >= sig.len: return false
  let ch = sig[idx]
  idx += 1
  case ch
  of 'y':
    var v: uint8
    return r.readU8(v)
  of 'n', 'q':
    if not r.alignTo(2) or r.pos + 2 > r.len: return false
    r.pos += 2
    return true
  of 'b', 'i', 'u', 'h':
    var v: uint32
    return r.readU32(v)
  of 'x', 't', 'd':
    if not r.alignTo(8) or r.pos + 8 > r.len: return false
    r.pos += 8
    return true
  of 's', 'o':
    var s: string
    return r.readStr(s)
  of 'g':
    var s: string
    return r.readSig(s)
  of 'v':
    var inner: string
    if not r.readSig(inner): return false
    var subIdx = 0
    return r.skipCompleteType(inner, subIdx)
  of 'a':
    var byteLen: uint32
    if not r.readU32(byteLen): return false
    let ea = elemAlignForSig(sig, idx)
    if not r.alignTo(ea): return false
    let endPos = r.pos + int(byteLen)
    if endPos > r.len: return false
    # Advance idx past element type in signature
    var depth = 0
    while idx < sig.len:
      let c = sig[idx]
      idx += 1
      if c == '(' or c == '{': inc depth
      elif c == ')' or c == '}':
        dec depth
        if depth <= 0: break
      elif depth == 0 and c != 'a':
        break
    r.pos = endPos
    return true
  of '(':
    if not r.alignTo(8): return false
    while idx < sig.len and sig[idx] != ')':
      if not r.skipCompleteType(sig, idx): return false
    if idx >= sig.len or sig[idx] != ')': return false
    idx += 1
    return true
  of '{':
    if not r.alignTo(8): return false
    while idx < sig.len and sig[idx] != '}':
      if not r.skipCompleteType(sig, idx): return false
    if idx >= sig.len or sig[idx] != '}': return false
    idx += 1
    return true
  else:
    return false

proc skipVariant(r: var DbusReader): bool =
  var inner: string
  if not r.readSig(inner): return false
  var idx = 0
  r.skipCompleteType(inner, idx)

proc readStrArray(r: var DbusReader, arr: var seq[string]): bool =
  arr.setLen(0)
  var byteLen: uint32
  if not r.readU32(byteLen): return false
  if not r.alignTo(4): return false
  let endPos = r.pos + int(byteLen)
  if endPos > r.len: return false
  while r.pos < endPos:
    var s: string
    if not r.readStr(s): return false
    arr.add(s)
  r.pos = endPos
  true

proc readI32Array(r: var DbusReader, arr: var seq[int32]): bool =
  arr.setLen(0)
  var byteLen: uint32
  if not r.readU32(byteLen): return false
  if not r.alignTo(4): return false
  let endPos = r.pos + int(byteLen)
  if endPos > r.len: return false
  while r.pos < endPos:
    var v: int32
    if not r.readI32(v): return false
    arr.add(v)
  r.pos = endPos
  true

proc tryParseMessage(rx: var seq[byte], msg: var DbusMessage): bool =
  if rx.len < 16: return false
  let endian = char(rx[0])
  if endian != 'l' and endian != 'B':
    rx.setLen(0)
    return false
  let bigEndian = (endian == 'B')
  var r = initReader(rx, bigEndian, 0)
  var dummy: uint8
  discard r.readU8(dummy)
  var mt: uint8
  var fl: uint8
  var ver: uint8
  var bodyLen: uint32
  var serial: uint32
  var fieldsLen: uint32
  if not (r.readU8(mt) and r.readU8(fl) and r.readU8(ver) and
          r.readU32(bodyLen) and r.readU32(serial) and r.readU32(fieldsLen)):
    return false
  let fieldsStart = 16
  let fieldsEnd = fieldsStart + int(fieldsLen)
  let headerPad = (8 - (fieldsEnd mod 8)) mod 8
  let bodyStart = fieldsEnd + headerPad
  let totalLen = bodyStart + int(bodyLen)
  if rx.len < totalLen:
    return false

  msg = DbusMessage(
    msgType: if mt <= 4'u8: DbusMsgType(mt) else: mtInvalid,
    flags: fl,
    serial: serial,
    bigEndian: bigEndian
  )

  r.pos = fieldsStart
  while r.pos < fieldsEnd:
    if not r.alignTo(8): break
    if r.pos >= fieldsEnd: break
    var code: uint8
    var vsig: string
    if not (r.readU8(code) and r.readSig(vsig)): break
    case code
    of uint8(hfPath): discard r.readStr(msg.path)
    of uint8(hfInterface): discard r.readStr(msg.iface)
    of uint8(hfMember): discard r.readStr(msg.member)
    of uint8(hfErrorName): discard r.readStr(msg.errorName)
    of uint8(hfReplySerial): discard r.readU32(msg.replySerial)
    of uint8(hfDestination): discard r.readStr(msg.dest)
    of uint8(hfSender): discard r.readStr(msg.sender)
    of uint8(hfSignature): discard r.readSig(msg.sig)
    else:
      var idx = 0
      discard r.skipCompleteType(vsig, idx)

  if bodyLen > 0'u32:
    msg.body = newSeq[byte](int(bodyLen))
    copyMem(addr msg.body[0], addr rx[bodyStart], int(bodyLen))

  let remaining = rx.len - totalLen
  if remaining > 0:
    moveMem(addr rx[0], addr rx[totalLen], remaining)
  rx.setLen(remaining)
  true

# ---------------------------------------------------------------------------
# Headphone icon renderer (32x32 ARGB32 network byte order, 2x2 supersampled)
# Matches Windows tray_win32.h colors and geometry.
# ---------------------------------------------------------------------------

const IconSize = 32'i32

proc renderHeadphoneIcon(r, g, b: uint8): seq[byte] =
  result = newSeq[byte](int(IconSize) * int(IconSize) * 4)
  let bgR = 0x1E'u32
  let bgG = 0x20'u32
  let bgB = 0x26'u32

  for y in 0 ..< int(IconSize):
    for x in 0 ..< int(IconSize):
      var accA, accR, accG, accB: uint32 = 0
      # 2x2 supersampling for crisp edges on HiDPI bars
      for sy in 0 .. 1:
        for sx in 0 .. 1:
          let fx = float32(x) + (if sx == 0: 0.25'f32 else: 0.75'f32)
          let fy = float32(y) + (if sy == 0: 0.25'f32 else: 0.75'f32)
          let dx = fx - 16.0'f32
          let dy = fy - 16.0'f32
          let dist2 = dx * dx + dy * dy

          var pa, pr, pg, pb: uint32 = 0
          if dist2 <= 15.2'f32 * 15.2'f32:
            pa = 255; pr = bgR; pg = bgG; pb = bgB

          let ady = fy - 17.0'f32
          let adist2 = dx * dx + ady * ady
          var isFg = false
          if fy <= 17.5'f32 and adist2 >= 7.2'f32 * 7.2'f32 and adist2 <= 10.6'f32 * 10.6'f32:
            isFg = true
          if fy >= 15.0'f32 and fy <= 24.5'f32:
            if (fx >= 5.2'f32 and fx <= 10.5'f32) or (fx >= 21.5'f32 and fx <= 26.8'f32):
              isFg = true
          let cdy = fy - 20.8'f32
          if dx * dx + cdy * cdy <= 2.4'f32 * 2.4'f32:
            isFg = true

          if isFg:
            pa = 255; pr = uint32(r); pg = uint32(g); pb = uint32(b)

          accA += pa
          accR += pr * pa
          accG += pg * pa
          accB += pb * pa

      let outA = uint8(accA div 4'u32)
      let idx = (y * int(IconSize) + x) * 4
      if accA > 0'u32:
        # Straight ARGB32 in network byte order (A, R, G, B)
        result[idx + 0] = outA
        result[idx + 1] = uint8(accR div accA)
        result[idx + 2] = uint8(accG div accA)
        result[idx + 3] = uint8(accB div accA)

# ---------------------------------------------------------------------------
# Socket helpers
# ---------------------------------------------------------------------------

proc unescapeDbusAddr(s: string): string =
  var i = 0
  while i < s.len:
    if s[i] == '%' and i + 2 < s.len:
      try:
        result.add(char(parseHexInt(s[i + 1 .. i + 2])))
        i += 3
        continue
      except CatchableError:
        discard
    result.add(s[i])
    i += 1

proc parseUnixBusAddress(): tuple[ok: bool, abstract: bool, path: string] =
  var addrStr = getEnv("DBUS_SESSION_BUS_ADDRESS")
  if addrStr.len == 0:
    let xdg = getEnv("XDG_RUNTIME_DIR")
    if xdg.len > 0:
      addrStr = "unix:path=" & xdg & "/bus"
    else:
      addrStr = "unix:path=/run/user/" & $getuid() & "/bus"

  for entry in addrStr.split(';'):
    let e = entry.strip()
    if not e.startsWith("unix:"):
      continue
    for kv in e["unix:".len .. ^1].split(','):
      if kv.startsWith("path="):
        return (true, false, unescapeDbusAddr(kv["path=".len .. ^1]))
      elif kv.startsWith("abstract="):
        return (true, true, unescapeDbusAddr(kv["abstract=".len .. ^1]))
  (false, false, "")

proc sendAll(fd: cint, data: openArray[byte]): bool =
  var sent = 0
  while sent < data.len:
    let n = posix.send(SocketHandle(fd), unsafeAddr data[sent], data.len - sent, MSG_NOSIGNAL)
    if n < 0:
      if errno == EINTR: continue
      if errno == EAGAIN or errno == EWOULDBLOCK:
        var pfd = TPollfd(fd: fd, events: POLLOUT)
        if poll(addr pfd, 1, 2000) <= 0:
          return false
        continue
      return false
    if n == 0:
      return false
    sent += int(n)
  true

proc sendStr(fd: cint, s: string): bool =
  if s.len == 0: return true
  sendAll(fd, s.toOpenArrayByte(0, s.high))

proc readAuthLine(fd: cint, timeoutMs = 2000): string =
  var ch: char
  while result.len < 512:
    var pfd = TPollfd(fd: fd, events: POLLIN)
    let rc = poll(addr pfd, 1, cint(timeoutMs))
    if rc <= 0: return ""
    let n = posix.recv(SocketHandle(fd), addr ch, 1, 0)
    if n <= 0: return ""
    result.add(ch)
    if result.endsWith("\r\n"):
      return result
  ""

proc connectDbusSocket(): cint =
  let parsed = parseUnixBusAddress()
  if not parsed.ok or parsed.path.len == 0:
    return -1

  let sock = socket(AF_UNIX, SOCK_STREAM, 0)
  let fd = cint(sock)
  if fd < 0: return -1

  var sa: Sockaddr_un
  sa.sun_family = TSa_Family(AF_UNIX)
  let maxPath = sizeof(sa.sun_path) - 1
  if parsed.abstract:
    if parsed.path.len + 1 > sizeof(sa.sun_path):
      discard close(fd)
      return -1
    sa.sun_path[0] = '\0'
    copyMem(addr sa.sun_path[1], unsafeAddr parsed.path[0], parsed.path.len)
    let addrLen = SockLen(offsetOf(Sockaddr_un, sun_path) + 1 + parsed.path.len)
    if connect(sock, cast[ptr SockAddr](addr sa), addrLen) != 0:
      discard close(fd)
      return -1
  else:
    if parsed.path.len > maxPath:
      discard close(fd)
      return -1
    copyMem(addr sa.sun_path[0], unsafeAddr parsed.path[0], parsed.path.len)
    sa.sun_path[parsed.path.len] = '\0'
    let addrLen = SockLen(offsetOf(Sockaddr_un, sun_path) + parsed.path.len + 1)
    if connect(sock, cast[ptr SockAddr](addr sa), addrLen) != 0:
      discard close(fd)
      return -1

  # SASL EXTERNAL authentication
  let uidHex = toHex($getuid()).toLowerAscii()
  var authCmd = "\0AUTH EXTERNAL " & uidHex & "\r\n"
  if not sendStr(fd, authCmd):
    discard close(fd)
    return -1
  let resp = readAuthLine(fd)
  if not resp.startsWith("OK "):
    discard close(fd)
    return -1
  if not sendStr(fd, "BEGIN\r\n"):
    discard close(fd)
    return -1

  # Switch to non-blocking for event loop
  let flags = fcntl(fd, F_GETFL, 0)
  if flags >= 0:
    discard fcntl(fd, F_SETFL, flags or O_NONBLOCK)
  fd

# ---------------------------------------------------------------------------
# D-Bus sending helpers
# ---------------------------------------------------------------------------

proc allocSerial(t: LinuxTray): uint32 =
  inc t.nextSerial
  if t.nextSerial == 0'u32: t.nextSerial = 1'u32
  t.nextSerial

proc sendMsg(t: LinuxTray, raw: seq[byte]): bool =
  if not t.connected or t.fd < 0: return false
  if not sendAll(t.fd, raw):
    t.connected = false
    return false
  true

proc sendCall(
  t: LinuxTray,
  dest, path, iface, member: string,
  sig = "",
  body: openArray[byte] = []
): uint32 =
  let serial = t.allocSerial()
  let raw = buildDbusMessage(
    mtMethodCall, serial, 0'u8,
    path = path, iface = iface, member = member, dest = dest,
    sig = sig, body = body
  )
  if not t.sendMsg(raw): return 0'u32
  serial

proc sendReply(t: LinuxTray, req: DbusMessage, sig = "", body: openArray[byte] = []) =
  if (req.flags and 1'u8) != 0'u8: return  # NO_REPLY_EXPECTED
  let raw = buildDbusMessage(
    mtMethodReturn, t.allocSerial(), 0'u8,
    dest = req.sender, replySerial = req.serial,
    sig = sig, body = body
  )
  discard t.sendMsg(raw)

proc sendError(t: LinuxTray, req: DbusMessage, errName, errMsg: string) =
  if (req.flags and 1'u8) != 0'u8: return
  var w: DbusWriter
  w.writeStr(errMsg)
  let raw = buildDbusMessage(
    mtError, t.allocSerial(), 0'u8,
    errorName = errName, dest = req.sender, replySerial = req.serial,
    sig = "s", body = w.buf
  )
  discard t.sendMsg(raw)

proc sendSignal(t: LinuxTray, path, iface, member: string, sig = "", body: openArray[byte] = []) =
  let raw = buildDbusMessage(
    mtSignal, t.allocSerial(), 0'u8,
    path = path, iface = iface, member = member,
    sig = sig, body = body
  )
  discard t.sendMsg(raw)

proc waitForReply(t: LinuxTray, serial: uint32, timeoutMs = 2000): tuple[ok: bool, msg: DbusMessage] =
  var elapsed = 0
  var chunk: array[4096, byte]
  while elapsed < timeoutMs and t.connected:
    var m: DbusMessage
    while tryParseMessage(t.rxBuf, m):
      if (m.msgType == mtMethodReturn or m.msgType == mtError) and m.replySerial == serial:
        return (m.msgType == mtMethodReturn, m)
    var pfd = TPollfd(fd: t.fd, events: POLLIN)
    let rc = poll(addr pfd, 1, 100)
    if rc > 0:
      let n = posix.recv(SocketHandle(t.fd), addr chunk[0], chunk.len, 0)
      if n > 0:
        let oldLen = t.rxBuf.len
        t.rxBuf.setLen(oldLen + int(n))
        copyMem(addr t.rxBuf[oldLen], addr chunk[0], int(n))
      elif n == 0:
        t.connected = false
        break
    else:
      elapsed += 100
  (false, DbusMessage())

# ---------------------------------------------------------------------------
# Menu building & serialization (com.canonical.dbusmenu)
# ---------------------------------------------------------------------------

proc buildMenuTree(t: LinuxTray): MenuNode =
  result = MenuNode(id: 0, enabled: true, isSubmenu: true, toggleState: -1)

  # Status line (disabled header)
  result.children.add(MenuNode(
    id: TrayIdStatus,
    label: if t.statusLabel.len > 0: t.statusLabel else: "NimEcho",
    enabled: false,
    toggleState: -1
  ))
  result.children.add(MenuNode(id: TrayIdSep1, isSeparator: true, enabled: true, toggleState: -1))

  # Main Output (Source) submenu
  var srcMenu = MenuNode(
    id: TrayIdSrcMenu,
    label: "Main Output (Source)",
    enabled: true,
    isSubmenu: true,
    toggleState: -1
  )
  if t.devices.len == 0:
    srcMenu.children.add(MenuNode(
      id: TrayIdNoDevSrc,
      label: "(No active audio devices)",
      enabled: false,
      toggleState: -1
    ))
  else:
    for i, dev in t.devices:
      if i >= int(TrayMaxMenuDevs): break
      srcMenu.children.add(MenuNode(
        id: TrayIdSourceBase + int32(i),
        label: dev.name,
        enabled: true,
        toggleType: "radio",
        toggleState: if dev.isSource: 1'i32 else: 0'i32
      ))
  result.children.add(srcMenu)

  # Mirror To (Targets) submenu
  var dstMenu = MenuNode(
    id: TrayIdDstMenu,
    label: "Mirror To (Targets)",
    enabled: true,
    isSubmenu: true,
    toggleState: -1
  )
  if t.devices.len == 0:
    dstMenu.children.add(MenuNode(
      id: TrayIdNoDevDst,
      label: "(No active audio devices)",
      enabled: false,
      toggleState: -1
    ))
  else:
    for i, dev in t.devices:
      if i >= int(TrayMaxMenuDevs): break
      if dev.isSource:
        dstMenu.children.add(MenuNode(
          id: TrayIdTargetBase + int32(i),
          label: dev.name & "  (main)",
          enabled: false,
          toggleState: -1
        ))
      else:
        dstMenu.children.add(MenuNode(
          id: TrayIdTargetBase + int32(i),
          label: dev.name,
          enabled: true,
          toggleType: "checkmark",
          toggleState: if dev.isTarget: 1'i32 else: 0'i32
        ))
  result.children.add(dstMenu)

  result.children.add(MenuNode(id: TrayIdSep2, isSeparator: true, enabled: true, toggleState: -1))

  # Controls
  result.children.add(MenuNode(
    id: TrayIdToggle,
    label: if t.statusCode == TrayStatusPaused: "Resume Mirroring" else: "Pause Mirroring",
    enabled: true,
    toggleState: -1
  ))
  result.children.add(MenuNode(
    id: TrayIdReconnect,
    label: "Reconnect Audio Devices",
    enabled: true,
    toggleState: -1
  ))
  result.children.add(MenuNode(
    id: TrayIdAutostart,
    label: "Start at Login",
    enabled: true,
    toggleType: "checkmark",
    toggleState: if t.autostartEnabled: 1'i32 else: 0'i32
  ))

  result.children.add(MenuNode(id: TrayIdSep3, isSeparator: true, enabled: true, toggleState: -1))
  result.children.add(MenuNode(
    id: TrayIdExit,
    label: "Exit",
    enabled: true,
    toggleState: -1
  ))

proc findNode(node: MenuNode, targetId: int32): tuple[found: bool, item: MenuNode] =
  if node.id == targetId:
    return (true, node)
  for c in node.children:
    let r = findNode(c, targetId)
    if r.found: return r
  (false, MenuNode())

proc propRequested(filter: seq[string], name: string): bool =
  filter.len == 0 or (name in filter)

proc writeMenuProps(w: var DbusWriter, node: MenuNode, filter: seq[string]) =
  let props = w.beginArray(8)
  if node.isSeparator:
    if propRequested(filter, "type"):
      w.writeDictStr("type", "separator")
    if propRequested(filter, "visible"):
      w.writeDictBool("visible", true)
  else:
    if node.id != 0 and node.label.len > 0 and propRequested(filter, "label"):
      w.writeDictStr("label", node.label)
    if node.id != 0 and propRequested(filter, "enabled"):
      w.writeDictBool("enabled", node.enabled)
    if node.id != 0 and propRequested(filter, "visible"):
      w.writeDictBool("visible", true)
    if node.isSubmenu and propRequested(filter, "children-display"):
      w.writeDictStr("children-display", "submenu")
    if node.toggleType.len > 0:
      if propRequested(filter, "toggle-type"):
        w.writeDictStr("toggle-type", node.toggleType)
      if propRequested(filter, "toggle-state"):
        w.writeDictI32("toggle-state", node.toggleState)
  w.endArray(props)

proc writeMenuLayoutNode(w: var DbusWriter, node: MenuNode, depth: int32, filter: seq[string]) =
  w.padTo(8)
  w.writeI32(node.id)
  w.writeMenuProps(node, filter)
  let chArr = w.beginArray(1) # elements are variants 'v' (align 1)
  if depth != 0'i32:
    let nextDepth = if depth > 0'i32: depth - 1'i32 else: -1'i32
    for child in node.children:
      w.writeSig("(ia{sv}av)")
      w.writeMenuLayoutNode(child, nextDepth, filter)
  w.endArray(chArr)

# ---------------------------------------------------------------------------
# Introspection XML
# ---------------------------------------------------------------------------

const
  SniIntrospectionXml = """<!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN"
"http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
<node>
  <interface name="org.freedesktop.DBus.Introspectable">
    <method name="Introspect"><arg name="data" type="s" direction="out"/></method>
  </interface>
  <interface name="org.freedesktop.DBus.Peer">
    <method name="Ping"/>
  </interface>
  <interface name="org.freedesktop.DBus.Properties">
    <method name="Get">
      <arg name="interface" type="s" direction="in"/>
      <arg name="property" type="s" direction="in"/>
      <arg name="value" type="v" direction="out"/>
    </method>
    <method name="GetAll">
      <arg name="interface" type="s" direction="in"/>
      <arg name="properties" type="a{sv}" direction="out"/>
    </method>
  </interface>
  <interface name="org.kde.StatusNotifierItem">
    <property name="Category" type="s" access="read"/>
    <property name="Id" type="s" access="read"/>
    <property name="Title" type="s" access="read"/>
    <property name="Status" type="s" access="read"/>
    <property name="WindowId" type="i" access="read"/>
    <property name="IconName" type="s" access="read"/>
    <property name="IconPixmap" type="a(iiay)" access="read"/>
    <property name="OverlayIconName" type="s" access="read"/>
    <property name="OverlayIconPixmap" type="a(iiay)" access="read"/>
    <property name="AttentionIconName" type="s" access="read"/>
    <property name="AttentionIconPixmap" type="a(iiay)" access="read"/>
    <property name="AttentionMovieName" type="s" access="read"/>
    <property name="ToolTip" type="(sa(iiay)ss)" access="read"/>
    <property name="ItemIsMenu" type="b" access="read"/>
    <property name="Menu" type="o" access="read"/>
    <method name="ContextMenu"><arg name="x" type="i" direction="in"/><arg name="y" type="i" direction="in"/></method>
    <method name="Activate"><arg name="x" type="i" direction="in"/><arg name="y" type="i" direction="in"/></method>
    <method name="SecondaryActivate"><arg name="x" type="i" direction="in"/><arg name="y" type="i" direction="in"/></method>
    <method name="Scroll"><arg name="delta" type="i" direction="in"/><arg name="orientation" type="s" direction="in"/></method>
    <signal name="NewTitle"/>
    <signal name="NewIcon"/>
    <signal name="NewAttentionIcon"/>
    <signal name="NewOverlayIcon"/>
    <signal name="NewToolTip"/>
    <signal name="NewStatus"><arg name="status" type="s"/></signal>
  </interface>
</node>"""

  MenuIntrospectionXml = """<!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN"
"http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
<node>
  <interface name="org.freedesktop.DBus.Introspectable">
    <method name="Introspect"><arg name="data" type="s" direction="out"/></method>
  </interface>
  <interface name="org.freedesktop.DBus.Peer">
    <method name="Ping"/>
  </interface>
  <interface name="org.freedesktop.DBus.Properties">
    <method name="Get">
      <arg name="interface" type="s" direction="in"/>
      <arg name="property" type="s" direction="in"/>
      <arg name="value" type="v" direction="out"/>
    </method>
    <method name="GetAll">
      <arg name="interface" type="s" direction="in"/>
      <arg name="properties" type="a{sv}" direction="out"/>
    </method>
  </interface>
  <interface name="com.canonical.dbusmenu">
    <property name="Version" type="u" access="read"/>
    <property name="TextDirection" type="s" access="read"/>
    <property name="Status" type="s" access="read"/>
    <property name="IconThemePath" type="as" access="read"/>
    <method name="GetLayout">
      <arg name="parentId" type="i" direction="in"/>
      <arg name="recursionDepth" type="i" direction="in"/>
      <arg name="propertyNames" type="as" direction="in"/>
      <arg name="revision" type="u" direction="out"/>
      <arg name="layout" type="(ia{sv}av)" direction="out"/>
    </method>
    <method name="GetGroupProperties">
      <arg name="ids" type="ai" direction="in"/>
      <arg name="propertyNames" type="as" direction="in"/>
      <arg name="properties" type="a(ia{sv})" direction="out"/>
    </method>
    <method name="GetProperty">
      <arg name="id" type="i" direction="in"/>
      <arg name="name" type="s" direction="in"/>
      <arg name="value" type="v" direction="out"/>
    </method>
    <method name="Event">
      <arg name="id" type="i" direction="in"/>
      <arg name="eventId" type="s" direction="in"/>
      <arg name="data" type="v" direction="in"/>
      <arg name="timestamp" type="u" direction="in"/>
    </method>
    <method name="EventGroup">
      <arg name="events" type="a(isvu)" direction="in"/>
      <arg name="idErrors" type="ai" direction="out"/>
    </method>
    <method name="AboutToShow">
      <arg name="id" type="i" direction="in"/>
      <arg name="needUpdate" type="b" direction="out"/>
    </method>
    <method name="AboutToShowGroup">
      <arg name="ids" type="ai" direction="in"/>
      <arg name="updatesNeeded" type="ai" direction="out"/>
      <arg name="idErrors" type="ai" direction="out"/>
    </method>
    <signal name="LayoutUpdated">
      <arg name="revision" type="u"/>
      <arg name="parent" type="i"/>
    </signal>
  </interface>
</node>"""

# ---------------------------------------------------------------------------
# D-Bus property & method handlers
# ---------------------------------------------------------------------------

proc currentIconIdx(t: LinuxTray): int =
  if t.statusCode >= 0 and t.statusCode <= 2: int(t.statusCode) else: 2

proc tooltipTitle(t: LinuxTray): string =
  if t.statusLabel.len > 0: t.statusLabel else: "NimEcho"

proc writeSniProperty(t: LinuxTray, w: var DbusWriter, prop: string): bool =
  case prop
  of "Category": w.writeVariantStr("ApplicationStatus")
  of "Id": w.writeVariantStr("nimecho")
  of "Title": w.writeVariantStr("NimEcho")
  of "Status": w.writeVariantStr("Active")
  of "WindowId": w.writeVariantI32(0'i32)
  of "IconName": w.writeVariantStr("")
  of "IconPixmap": w.writeVariantPixmap(IconSize, t.icons[t.currentIconIdx()])
  of "OverlayIconName": w.writeVariantStr("")
  of "OverlayIconPixmap": w.writeVariantEmptyPixmapArray()
  of "AttentionIconName": w.writeVariantStr("")
  of "AttentionIconPixmap": w.writeVariantEmptyPixmapArray()
  of "AttentionMovieName": w.writeVariantStr("")
  of "ToolTip": w.writeVariantToolTip(t.tooltipTitle(), t.tooltipSubtitle)
  of "ItemIsMenu": w.writeVariantBool(false)
  of "Menu": w.writeVariantObjPath(MenuObjPath)
  else: return false
  true

proc writeAllSniProperties(t: LinuxTray, w: var DbusWriter) =
  let dict = w.beginArray(8)
  w.writeDictStr("Category", "ApplicationStatus")
  w.writeDictStr("Id", "nimecho")
  w.writeDictStr("Title", "NimEcho")
  w.writeDictStr("Status", "Active")
  w.writeDictI32("WindowId", 0'i32)
  w.writeDictStr("IconName", "")
  w.padTo(8); w.writeStr("IconPixmap"); w.writeVariantPixmap(IconSize, t.icons[t.currentIconIdx()])
  w.writeDictStr("OverlayIconName", "")
  w.padTo(8); w.writeStr("OverlayIconPixmap"); w.writeVariantEmptyPixmapArray()
  w.writeDictStr("AttentionIconName", "")
  w.padTo(8); w.writeStr("AttentionIconPixmap"); w.writeVariantEmptyPixmapArray()
  w.writeDictStr("AttentionMovieName", "")
  w.padTo(8); w.writeStr("ToolTip"); w.writeVariantToolTip(t.tooltipTitle(), t.tooltipSubtitle)
  w.writeDictBool("ItemIsMenu", false)
  w.writeDictObjPath("Menu", MenuObjPath)
  w.endArray(dict)

proc writeMenuIfaceProperty(w: var DbusWriter, prop: string): bool =
  case prop
  of "Version": w.writeVariantU32(3'u32)
  of "TextDirection": w.writeVariantStr("ltr")
  of "Status": w.writeVariantStr("normal")
  of "IconThemePath": w.writeVariantEmptyStrArray()
  else: return false
  true

proc writeAllMenuIfaceProperties(w: var DbusWriter) =
  let dict = w.beginArray(8)
  w.writeDictU32("Version", 3'u32)
  w.writeDictStr("TextDirection", "ltr")
  w.writeDictStr("Status", "normal")
  w.padTo(8); w.writeStr("IconThemePath"); w.writeVariantEmptyStrArray()
  w.endArray(dict)

proc emitLayoutUpdated*(t: LinuxTray, parentId: int32 = 0'i32) =
  if not t.connected: return
  inc t.menuRevision
  var w: DbusWriter
  w.writeU32(t.menuRevision)
  w.writeI32(parentId)
  t.sendSignal(MenuObjPath, MenuIface, "LayoutUpdated", "ui", w.buf)

proc registerWithWatcher(t: LinuxTray) =
  if not t.connected: return
  var w: DbusWriter
  w.writeStr(SniObjPath)
  discard t.sendCall(
    WatcherBus, WatcherPath, WatcherBus,
    "RegisterStatusNotifierItem", "s", w.buf
  )

proc handleSniCall(t: LinuxTray, msg: DbusMessage) =
  if msg.iface == IntroIface or (msg.iface.len == 0 and msg.member == "Introspect"):
    var w: DbusWriter
    w.writeStr(SniIntrospectionXml)
    t.sendReply(msg, "s", w.buf)
    return

  if msg.iface == PeerIface:
    if msg.member == "Ping":
      t.sendReply(msg)
    else:
      t.sendError(msg, "org.freedesktop.DBus.Error.UnknownMethod", "Unknown method")
    return

  if msg.iface == PropsIface:
    var r = initReader(msg.body, msg.bigEndian)
    if msg.member == "Get":
      var iface, prop: string
      if r.readStr(iface) and r.readStr(prop):
        var w: DbusWriter
        if (iface == SniIface or iface.len == 0) and t.writeSniProperty(w, prop):
          t.sendReply(msg, "v", w.buf)
        else:
          t.sendError(msg, "org.freedesktop.DBus.Error.UnknownProperty", "Unknown property: " & prop)
      else:
        t.sendError(msg, "org.freedesktop.DBus.Error.InvalidArgs", "Invalid arguments")
      return
    elif msg.member == "GetAll":
      var iface: string
      if r.readStr(iface):
        var w: DbusWriter
        if iface == SniIface or iface.len == 0:
          t.writeAllSniProperties(w)
        else:
          let empty = w.beginArray(8)
          w.endArray(empty)
        t.sendReply(msg, "a{sv}", w.buf)
      else:
        t.sendError(msg, "org.freedesktop.DBus.Error.InvalidArgs", "Invalid arguments")
      return

  if msg.iface == SniIface or msg.iface.len == 0:
    case msg.member
    of "Activate":
      t.sendReply(msg)
      if t.onAction != nil: t.onAction(TrayIdToggle)
    of "SecondaryActivate":
      t.sendReply(msg)
      if t.onAction != nil: t.onAction(TrayIdReconnect)
    of "ContextMenu", "Scroll":
      t.sendReply(msg)
    else:
      t.sendError(msg, "org.freedesktop.DBus.Error.UnknownMethod", "Unknown method: " & msg.member)
    return

  t.sendError(msg, "org.freedesktop.DBus.Error.UnknownInterface", "Unknown interface: " & msg.iface)

proc handleMenuCall(t: LinuxTray, msg: DbusMessage) =
  if msg.iface == IntroIface or (msg.iface.len == 0 and msg.member == "Introspect"):
    var w: DbusWriter
    w.writeStr(MenuIntrospectionXml)
    t.sendReply(msg, "s", w.buf)
    return

  if msg.iface == PeerIface:
    if msg.member == "Ping":
      t.sendReply(msg)
    else:
      t.sendError(msg, "org.freedesktop.DBus.Error.UnknownMethod", "Unknown method")
    return

  if msg.iface == PropsIface:
    var r = initReader(msg.body, msg.bigEndian)
    if msg.member == "Get":
      var iface, prop: string
      if r.readStr(iface) and r.readStr(prop):
        var w: DbusWriter
        if (iface == MenuIface or iface.len == 0) and writeMenuIfaceProperty(w, prop):
          t.sendReply(msg, "v", w.buf)
        else:
          t.sendError(msg, "org.freedesktop.DBus.Error.UnknownProperty", "Unknown property: " & prop)
      else:
        t.sendError(msg, "org.freedesktop.DBus.Error.InvalidArgs", "Invalid arguments")
      return
    elif msg.member == "GetAll":
      var iface: string
      if r.readStr(iface):
        var w: DbusWriter
        if iface == MenuIface or iface.len == 0:
          writeAllMenuIfaceProperties(w)
        else:
          let empty = w.beginArray(8)
          w.endArray(empty)
        t.sendReply(msg, "a{sv}", w.buf)
      else:
        t.sendError(msg, "org.freedesktop.DBus.Error.InvalidArgs", "Invalid arguments")
      return

  if msg.iface == MenuIface or msg.iface.len == 0:
    var r = initReader(msg.body, msg.bigEndian)
    case msg.member
    of "GetLayout":
      var parentId, depth: int32
      var propNames: seq[string]
      if not (r.readI32(parentId) and r.readI32(depth) and r.readStrArray(propNames)):
        t.sendError(msg, "org.freedesktop.DBus.Error.InvalidArgs", "Invalid GetLayout args")
        return
      if parentId == 0'i32 and t.onRefresh != nil:
        t.onRefresh()
      let root = t.buildMenuTree()
      let found = findNode(root, parentId)
      let node = if found.found: found.item else: root
      var w: DbusWriter
      w.writeU32(t.menuRevision)
      w.writeMenuLayoutNode(node, depth, propNames)
      t.sendReply(msg, "u(ia{sv}av)", w.buf)
      return

    of "GetGroupProperties":
      var ids: seq[int32]
      var propNames: seq[string]
      if not (r.readI32Array(ids) and r.readStrArray(propNames)):
        t.sendError(msg, "org.freedesktop.DBus.Error.InvalidArgs", "Invalid GetGroupProperties args")
        return
      let root = t.buildMenuTree()
      var w: DbusWriter
      let outer = w.beginArray(8)
      for id in ids:
        let found = findNode(root, id)
        if found.found:
          w.padTo(8)
          w.writeI32(found.item.id)
          w.writeMenuProps(found.item, propNames)
      w.endArray(outer)
      t.sendReply(msg, "a(ia{sv})", w.buf)
      return

    of "GetProperty":
      var id: int32
      var name: string
      if not (r.readI32(id) and r.readStr(name)):
        t.sendError(msg, "org.freedesktop.DBus.Error.InvalidArgs", "Invalid GetProperty args")
        return
      let root = t.buildMenuTree()
      let found = findNode(root, id)
      if not found.found:
        t.sendError(msg, "org.freedesktop.DBus.Error.InvalidArgs", "Unknown item id")
        return
      var w: DbusWriter
      case name
      of "label": w.writeVariantStr(found.item.label)
      of "enabled": w.writeVariantBool(found.item.enabled)
      of "visible": w.writeVariantBool(true)
      of "type": w.writeVariantStr(if found.item.isSeparator: "separator" else: "standard")
      of "children-display": w.writeVariantStr(if found.item.isSubmenu: "submenu" else: "")
      of "toggle-type": w.writeVariantStr(found.item.toggleType)
      of "toggle-state": w.writeVariantI32(found.item.toggleState)
      else:
        t.sendError(msg, "org.freedesktop.DBus.Error.InvalidArgs", "Unknown property: " & name)
        return
      t.sendReply(msg, "v", w.buf)
      return

    of "AboutToShow":
      var id: int32
      discard r.readI32(id)
      if t.onRefresh != nil:
        t.onRefresh()
      inc t.menuRevision
      var w: DbusWriter
      w.writeBool(true)
      t.sendReply(msg, "b", w.buf)
      return

    of "AboutToShowGroup":
      var ids: seq[int32]
      discard r.readI32Array(ids)
      if t.onRefresh != nil:
        t.onRefresh()
      inc t.menuRevision
      var w: DbusWriter
      let upd = w.beginArray(4)
      for id in ids:
        w.writeI32(id)
      w.endArray(upd)
      let errs = w.beginArray(4)
      w.endArray(errs)
      t.sendReply(msg, "aiai", w.buf)
      return

    of "Event":
      var id: int32
      var eventId: string
      var ts: uint32
      let ok = r.readI32(id) and r.readStr(eventId) and r.skipVariant() and r.readU32(ts)
      t.sendReply(msg)
      if ok and eventId == "clicked" and t.onAction != nil:
        t.onAction(id)
      return

    of "EventGroup":
      var byteLen: uint32
      var clickedIds: seq[int32] = @[]
      if r.readU32(byteLen) and r.alignTo(8):
        let endPos = r.pos + int(byteLen)
        if endPos <= r.len:
          while r.pos < endPos:
            if not r.alignTo(8): break
            var id: int32
            var eventId: string
            var ts: uint32
            if not (r.readI32(id) and r.readStr(eventId) and r.skipVariant() and r.readU32(ts)):
              break
            if eventId == "clicked":
              clickedIds.add(id)
      var w: DbusWriter
      let errs = w.beginArray(4)
      w.endArray(errs)
      t.sendReply(msg, "ai", w.buf)
      if t.onAction != nil:
        for id in clickedIds:
          t.onAction(id)
      return

    else:
      t.sendError(msg, "org.freedesktop.DBus.Error.UnknownMethod", "Unknown method: " & msg.member)
      return

  t.sendError(msg, "org.freedesktop.DBus.Error.UnknownInterface", "Unknown interface: " & msg.iface)

proc handleIncoming(t: LinuxTray, msg: DbusMessage) =
  case msg.msgType
  of mtMethodCall:
    if msg.path == SniObjPath:
      t.handleSniCall(msg)
    elif msg.path == MenuObjPath:
      t.handleMenuCall(msg)
    elif msg.iface == IntroIface:
      var w: DbusWriter
      w.writeStr("""<!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN"
"http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
<node>
  <node name="StatusNotifierItem"/>
  <node name="MenuBar"/>
</node>""")
      t.sendReply(msg, "s", w.buf)
    else:
      t.sendError(msg, "org.freedesktop.DBus.Error.UnknownObject", "Unknown object: " & msg.path)

  of mtSignal:
    # Auto re-register if the bar/shell (StatusNotifierWatcher) restarts
    if msg.iface == "org.freedesktop.DBus" and msg.member == "NameOwnerChanged":
      var name, oldOwner, newOwner: string
      var r = initReader(msg.body, msg.bigEndian)
      if r.readStr(name) and r.readStr(oldOwner) and r.readStr(newOwner):
        if name == WatcherBus and newOwner.len > 0:
          t.registerWithWatcher()
  else:
    discard

# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------

proc initLinuxTray*(
  onAction: TrayActionProc,
  onRefresh: TrayRefreshProc,
  autostartEnabled: bool
): LinuxTray =
  let fd = connectDbusSocket()
  if fd < 0:
    return nil

  result = LinuxTray(
    fd: fd,
    connected: true,
    nextSerial: 0'u32,
    statusCode: TrayStatusWaiting,
    statusLabel: "NimEcho: Starting...",
    tooltipSubtitle: "",
    autostartEnabled: autostartEnabled,
    menuRevision: 1'u32,
    onAction: onAction,
    onRefresh: onRefresh
  )

  # Pre-render green (active), gray (paused), amber (waiting) headphone icons
  result.icons[TrayStatusActive]  = renderHeadphoneIcon(46, 204, 113)
  result.icons[TrayStatusPaused]  = renderHeadphoneIcon(149, 165, 166)
  result.icons[TrayStatusWaiting] = renderHeadphoneIcon(243, 156, 18)

  # 1. Hello on session bus
  let helloSerial = result.sendCall(
    "org.freedesktop.DBus", "/org/freedesktop/DBus",
    "org.freedesktop.DBus", "Hello"
  )
  let helloReply = result.waitForReply(helloSerial)
  if not helloReply.ok:
    discard close(fd)
    return nil
  var r = initReader(helloReply.msg.body, helloReply.msg.bigEndian)
  discard r.readStr(result.uniqueName)

  # 2. Request standard SNI well-known name
  result.wellKnownName = "org.kde.StatusNotifierItem-" & $getpid() & "-1"
  var rnBody: DbusWriter
  rnBody.writeStr(result.wellKnownName)
  rnBody.writeU32(0'u32)
  let rnSerial = result.sendCall(
    "org.freedesktop.DBus", "/org/freedesktop/DBus",
    "org.freedesktop.DBus", "RequestName", "su", rnBody.buf
  )
  discard result.waitForReply(rnSerial)

  # 3. Subscribe to StatusNotifierWatcher restarts so icon survives bar reload
  var matchBody: DbusWriter
  matchBody.writeStr("type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='" & WatcherBus & "'")
  discard result.sendCall(
    "org.freedesktop.DBus", "/org/freedesktop/DBus",
    "org.freedesktop.DBus", "AddMatch", "s", matchBody.buf
  )

  # 4. Register with StatusNotifierWatcher
  result.registerWithWatcher()

proc isConnected*(t: LinuxTray): bool =
  t != nil and t.connected and t.fd >= 0

proc closeLinuxTray*(t: LinuxTray) =
  if t == nil: return
  if t.fd >= 0:
    discard close(t.fd)
    t.fd = -1
  t.connected = false

proc setDevices*(t: LinuxTray, devices: seq[TrayDevice]) =
  if t == nil: return
  let changed = (t.devices != devices)
  t.devices = devices
  if changed:
    t.emitLayoutUpdated(0'i32)

proc setAutostart*(t: LinuxTray, enabled: bool) =
  if t == nil: return
  if t.autostartEnabled != enabled:
    t.autostartEnabled = enabled
    t.emitLayoutUpdated(0'i32)

proc setStatus*(t: LinuxTray, statusCode: int32, label: string, subtitle = "") =
  if t == nil: return
  let iconChanged = (t.statusCode != statusCode)
  let textChanged = (t.statusLabel != label or t.tooltipSubtitle != subtitle)
  t.statusCode = statusCode
  t.statusLabel = label
  t.tooltipSubtitle = subtitle
  if not t.connected: return

  if iconChanged:
    t.sendSignal(SniObjPath, SniIface, "NewIcon")
    var sw: DbusWriter
    sw.writeStr("Active")
    t.sendSignal(SniObjPath, SniIface, "NewStatus", "s", sw.buf)
  if textChanged:
    t.sendSignal(SniObjPath, SniIface, "NewToolTip")
    t.sendSignal(SniObjPath, SniIface, "NewTitle")
  if iconChanged or textChanged:
    t.emitLayoutUpdated(0'i32)

proc pollTray*(t: LinuxTray, timeoutMs: int32) =
  if not t.isConnected():
    if timeoutMs > 0:
      sleep(int(timeoutMs))
    return

  var pfd = TPollfd(fd: t.fd, events: POLLIN)
  let rc = poll(addr pfd, 1, cint(timeoutMs))
  if rc < 0:
    if errno != EINTR:
      t.connected = false
    return

  if rc > 0 and (pfd.revents and (POLLIN or POLLHUP or POLLERR)) != 0:
    var chunk: array[8192, byte]
    while true:
      let n = posix.recv(SocketHandle(t.fd), addr chunk[0], chunk.len, 0)
      if n > 0:
        let oldLen = t.rxBuf.len
        t.rxBuf.setLen(oldLen + int(n))
        copyMem(addr t.rxBuf[oldLen], addr chunk[0], int(n))
      elif n == 0:
        t.connected = false
        break
      else:
        if errno == EAGAIN or errno == EWOULDBLOCK or errno == EINTR:
          break
        t.connected = false
        break

  var msg: DbusMessage
  while t.connected and tryParseMessage(t.rxBuf, msg):
    t.handleIncoming(msg)
