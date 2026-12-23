# Egress proxy for the compute sandbox (Nim, stdlib; build with -d:ssl).
# Policy/SSRF/redaction live in proxy_policy.nim; gateway & CONNECT handlers live in proxy_http.nim.
import asyncdispatch, asyncnet, net, os, strutils, tables
import proxy_policy, proxy_http

const
  DefaultRules = "~/.config/sandbox-proxy/rules.json"
  MaxHead = 16 * 1024
  MaxHeaders = 100
  MaxClients = 64

var
  rules: Rules
  clients = 0

proc handleClient(c: AsyncSocket) {.async.} =
  inc clients
  try:
    var lines: seq[string]
    var total = 0
    while true:
      let f = c.recvLine(maxLength = MaxHead)
      if not await withTimeout(f, ReadTimeoutMs):
        return
      let l = f.read()
      if l.len == 0 and lines.len == 0: return
      total += l.len
      if total > MaxHead or lines.len > MaxHeaders:
        await c.reply(431, "Request Header Fields Too Large", "text/plain", "headers too large\n")
        return
      if l == "\r\L" or l == "": break
      lines.add l.strip(chars = {'\r', '\L'}, leading = false)
    if lines.len == 0: return
    let rl = lines[0].splitWhitespace()
    if rl.len != 3 or rl[2] notin ["HTTP/1.0", "HTTP/1.1"]:
      await c.reply(400, "Bad Request", "text/plain", "bad request line\n")
      return
    let meth = rl[0].toUpperAscii
    var target = rl[1]
    let targetLower = target.toLowerAscii
    for pre in ["http://127.0.0.1:" & $rules.port, "http://localhost:" & $rules.port,
                "http://" & rules.host.toLowerAscii & ":" & $rules.port]:
      if targetLower.startsWith(pre & "/"):
        target = target[pre.len .. ^1]
        break
    var hdrs: seq[(string, string)]
    var clen = 0
    var seenClen = false
    for l in lines[1 .. ^1]:
      let i = l.find(':')
      if i <= 0: continue
      let k = l[0 ..< i].strip
      let v = l[i + 1 .. ^1].strip
      hdrs.add (k, v)
      case k.toLowerAscii
      of "content-length":
        if seenClen:
          await c.reply(400, "Bad Request", "text/plain", "duplicate content-length\n")
          return
        seenClen = true
        try: clen = parseInt(v)
        except ValueError:
          await c.reply(400, "Bad Request", "text/plain", "bad content-length\n")
          return
        if clen < 0:
          await c.reply(400, "Bad Request", "text/plain", "bad content-length\n")
          return
      of "transfer-encoding":
        await c.reply(400, "Bad Request", "text/plain", "chunked requests not supported\n")
        return
      else: discard
    if meth == "CONNECT":
      if seenClen:
        await c.reply(400, "Bad Request", "text/plain", "CONNECT must not include Content-Length\n")
        return
      await handleConnect(rules, c, target)
    elif target == "/gw" or target.startsWith("/gw/"):
      await handleGateway(rules, c, meth, target, hdrs, clen)
    else:
      logLine(meth, target.split('?')[0], "403 not a gateway/CONNECT request")
      await c.reply(403, "Forbidden", "text/plain", "forbidden by egress policy\n")
  except CatchableError as e:
    logLine("ERR", e.msg.splitLines()[0])
  finally:
    dec clients
    safeClose(c)

proc rejectBusy(c: AsyncSocket) {.async.} =
  try:
    await c.reply(503, "Service Unavailable", "text/plain", "busy\n")
  except CatchableError:
    discard
  finally:
    safeClose(c)

proc serve() {.async.} =
  let s = newAsyncSocket()
  s.setSockOpt(OptReuseAddr, true)
  s.bindAddr(Port(rules.port), rules.host)
  s.listen()
  logLine("listening on", rules.host & ":" & $rules.port, "|", $rules.gateways.len,
          "gateway(s),", $rules.allowDomains.len, "allowed domain(s)")
  while true:
    let c = await s.accept()
    if clients >= MaxClients:
      asyncCheck rejectBusy(c)
    else:
      asyncCheck handleClient(c)

when isMainModule:
  var path = getEnv("SANDBOX_PROXY_RULES", DefaultRules)
  var listenOverride = ""
  var i = 1
  while i <= paramCount():
    let a = paramStr(i)
    if a == "--listen" and i < paramCount():
      listenOverride = paramStr(i + 1); inc i
    elif a in ["-h", "--help"]:
      echo "usage: egress_proxy [--listen host:port] [rules.json]   (default rules: " & DefaultRules & ")"
      quit 0
    else: path = a
    inc i
  rules = loadRules(path)
  if listenOverride.len > 0:
    let hp = parseHostPort(listenOverride)
    rules.host = hp.host
    rules.port = hp.port
  waitFor serve()
