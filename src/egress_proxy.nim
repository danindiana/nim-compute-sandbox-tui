# Egress proxy for the compute sandbox (Nim, stdlib; build with -d:ssl).
#
# Models the part of Perplexity's published Sandbox API design that says: sandboxes
# have no direct network; outbound traffic goes through a proxy OUTSIDE the sandbox
# that matches destination domains and injects credentials, so sandboxed code never
# sees raw keys.  Two ways to use it:
#   1. Gateway   GET|POST /gw/<alias>/<path>   -> proxy calls the configured upstream
#      over TLS and ADDS the configured headers (client-supplied auth is dropped).
#   2. CONNECT   CONNECT host:port             -> plain tunnel, domain/port allowlist
#      only (no injection: that would need TLS interception, deliberately not done).
#
# Secrets live only in the rules file (mode 600 enforced). They are never logged, and
# any occurrence of an injected value in an upstream response body is redacted.
# NOT a hardening claim by itself: secret isolation only holds if sandboxed code cannot
# read the rules file or reach the network any other way (see README, deployment).
import algorithm, asyncdispatch, asyncnet, asyncstreams, httpclient, json, net, nativesockets,
       os, strutils, tables, times, uri

const
  DefaultRules = "~/.config/sandbox-proxy/rules.json"
  MaxHead = 16 * 1024
  MaxHeaders = 100
  ReadTimeoutMs = 10_000
  UpstreamTimeoutMs = 20_000
  MaxClients = 64
  StripOnForward = ["authorization", "cookie", "host", "proxy-authorization", "x-api-key"]

type
  Gateway = object
    upstream: string
    inject: seq[(string, string)]
    methods: seq[string]
    maxBody: int
    maxResponse: int
  Rules = object
    host: string
    port: int
    allowDomains: seq[string]
    allowPorts: seq[int]
    gateways: Table[string, Gateway]

var
  rules: Rules
  clients = 0
  secretValues: seq[string]   # for response redaction

proc logLine(parts: varargs[string]) =
  stderr.writeLine now().format("HH:mm:ss") & " " & parts.join(" ")

# ---------------------------------------------------------------- rules

proc isLoopback(h: string): bool = h in ["127.0.0.1", "localhost", "::1"]

proc parseHostPort(s: string): tuple[host: string, port: int] =
  let lp = s.rsplit(':', 1)
  if lp.len != 2 or lp[0].len == 0:
    quit "invalid host:port: " & s, 2
  try:
    let p = parseInt(lp[1])
    if p < 1 or p > 65535:
      quit "port out of range (1..65535): " & s, 2
    return (lp[0], p)
  except ValueError:
    quit "invalid port in host:port: " & s, 2

proc loadRules(path: string): Rules =
  let full = path.expandTilde
  if not fileExists(full):
    quit "rules file not found: " & full, 2
  let perms = getFilePermissions(full)
  if perms * {fpGroupRead, fpGroupWrite, fpGroupExec, fpOthersRead, fpOthersWrite, fpOthersExec} != {}:
    quit "refusing to start: " & full & " must be mode 600 (it holds credentials)", 2
  let j = parseFile(full)
  let listen = j{"listen"}.getStr("127.0.0.1:8899")
  let hp = parseHostPort(listen)
  result.host = hp.host
  result.port = hp.port
  for d in j{"allow_domains"}: result.allowDomains.add d.getStr().toLowerAscii
  if j.hasKey("allow_ports"):
    for p in j["allow_ports"]: result.allowPorts.add p.getInt()
  else:
    result.allowPorts = @[443]
  result.gateways = initTable[string, Gateway]()
  if j.hasKey("gateways"):
    for alias, g in j["gateways"]:
      if alias.len == 0 or not alias.allCharsInSet({'a'..'z', 'A'..'Z', '0'..'9', '_', '-'}):
        quit "bad alias name: " & alias, 2
      var gw = Gateway(upstream: g["upstream"].getStr().strip(chars = {'/'}, leading = false),
                       methods: @["GET", "POST"], maxBody: g{"max_body"}.getInt(1_000_000),
                       maxResponse: g{"max_response"}.getInt(5_000_000))
      let u = parseUri(gw.upstream)
      if not (u.scheme == "https" or (u.scheme == "http" and isLoopback(u.hostname))):
        quit "alias " & alias & ": upstream must be https (http only for loopback testing)", 2
      if g.hasKey("methods"):
        gw.methods = @[]
        for m in g["methods"]: gw.methods.add m.getStr().toUpperAscii
      if g.hasKey("inject"):
        for k, v in g["inject"]:
          if '\r' in k or '\n' in k or '\r' in v.getStr() or '\n' in v.getStr():
            quit "alias " & alias & ": CR/LF in inject header", 2
          gw.inject.add (k, v.getStr())
          if v.getStr().len >= 8: secretValues.add v.getStr()
          # also redact the bare token (value after "Bearer " etc.)
          let parts = v.getStr().splitWhitespace()
          if parts.len == 2 and parts[1].len >= 8: secretValues.add parts[1]
      result.gateways[alias] = gw
  # Redact longest secret values first so full header values ("Bearer <tok>") are replaced before bare tokens
  secretValues.sort(proc(a, b: string): int = cmp(b.len, a.len))

proc domainAllowed(host: string): tuple[ok: bool, exact: bool] =
  let h = host.toLowerAscii
  for d in rules.allowDomains:
    if d == h: return (true, true)
    if d.startsWith("*.") and h.endsWith(d[1 .. ^1]) and h.len > d.len - 1: return (true, false)
  (false, false)

proc privateV4(ip: string): bool =
  let p = ip.split('.')
  if p.len != 4: return true          # unknown format: treat as unsafe
  try:
    let a = parseInt(p[0]); let b = parseInt(p[1])
    return a == 10 or a == 127 or a == 0 or (a == 169 and b == 254) or
           (a == 172 and b in 16 .. 31) or (a == 192 and b == 168) or
           (a == 100 and b in 64 .. 127) or a >= 224
  except ValueError:
    return true

proc resolveV4All(host: string, port: int): seq[string] =
  let ai = getAddrInfo(host, Port(port), AF_INET)
  if ai == nil: return @[]
  defer: freeAddrInfo(ai)
  var cur = ai
  while cur != nil:
    if cur.ai_addr != nil:
      let ip = getAddrString(cur.ai_addr)
      if ip.len > 0 and ip notin result:
        result.add ip
    cur = cur.ai_next

# ---------------------------------------------------------------- http helpers

proc sanitizeHeaderVal(s: string): string =
  result = newStringOfCap(s.len)
  for ch in s:
    if ch != '\r' and ch != '\L' and ch != '\0':
      result.add ch

proc reply(c: AsyncSocket, code: int, reason, ctype, body: string) {.async.} =
  let safeCt = sanitizeHeaderVal(ctype)
  let head = "HTTP/1.1 " & $code & " " & reason & "\r\nContent-Type: " & safeCt &
             "\r\nContent-Length: " & $body.len & "\r\nConnection: close\r\n\r\n"
  await c.send(head & body)

proc safeClose(s: AsyncSocket) =
  if not s.isClosed:
    try: s.close()
    except CatchableError: discard

proc redact(s: string): string =
  result = s
  for v in secretValues:
    result = result.replace(v, "[REDACTED]")

proc badPath(rest: string): bool =
  if rest.len > 2048: return true
  if rest.startsWith("//"): return true
  for ch in rest:
    if ch < ' ' or ch == '\x7f' or ch == '\\' or ch == ' ' or ch == '#': return true
  let lower = rest.toLowerAscii
  for bad in ["%2e", "%2f", "%5c", "%00", "%0d", "%0a", "%23"]:
    if bad in lower: return true
  for seg in rest.split('?')[0].split('/'):
    if seg == "..": return true
  false

# ---------------------------------------------------------------- gateway

proc toHttpMethod(m: string): HttpMethod =
  case m
  of "GET": HttpGet
  of "POST": HttpPost
  of "PUT": HttpPut
  of "PATCH": HttpPatch
  of "DELETE": HttpDelete
  of "HEAD": HttpHead
  of "OPTIONS": HttpOptions
  else: raise newException(ValueError, "unsupported method " & m)

proc handleGateway(c: AsyncSocket, meth, target: string, hdrs: seq[(string, string)],
                   clen: int) {.async.} =
  # target = /gw  or /gw/<alias>/<rest>
  if target == "/gw" or target == "/gw/":
    var names = newJArray()
    for a in rules.gateways.keys: names.add %a
    logLine("GW", "list", "200")
    await c.reply(200, "OK", "application/json", $(%*{"gateways": names}))
    return
  let rest0 = target[4 .. ^1]                       # after "/gw/"
  let slash = rest0.find('/')
  let qmark = rest0.find('?')
  var alias, tail: string
  if slash >= 0 and (qmark < 0 or slash < qmark):
    alias = rest0[0 ..< slash]
    tail = rest0[slash .. ^1]
  elif qmark >= 0:
    alias = rest0[0 ..< qmark]
    tail = rest0[qmark .. ^1]
  else:
    alias = rest0
    tail = ""
  if alias notin rules.gateways:
    logLine("GW", alias, "404 unknown alias")
    await c.reply(404, "Not Found", "text/plain", "unknown gateway alias\n")
    return
  let gw = rules.gateways[alias]
  # If query-only tail and upstream has no path component, prepend "/" so HTTP request-target is "/?..."
  if tail.startsWith("?") and parseUri(gw.upstream).path.len == 0:
    tail = "/" & tail
  if badPath(tail):
    logLine("GW", alias, "400 bad path")
    await c.reply(400, "Bad Request", "text/plain", "bad path\n")
    return
  if meth notin gw.methods:
    logLine("GW", alias, "405 method " & meth)
    await c.reply(405, "Method Not Allowed", "text/plain", "method not allowed for this gateway\n")
    return
  if clen > gw.maxBody:
    logLine("GW", alias, "413 body too large")
    await c.reply(413, "Payload Too Large", "text/plain", "request body too large\n")
    return
  var body = ""
  if clen > 0:
    var remaining = clen
    let deadline = epochTime() + float(ReadTimeoutMs) / 1000.0
    while remaining > 0:
      let leftMs = int((deadline - epochTime()) * 1000.0)
      if leftMs <= 0:
        await c.reply(408, "Request Timeout", "text/plain", "body timeout\n")
        return
      let f = c.recv(remaining)
      if not await withTimeout(f, leftMs):
        await c.reply(408, "Request Timeout", "text/plain", "body timeout\n")
        return
      let chunk = f.read()
      if chunk.len == 0:
        await c.reply(400, "Bad Request", "text/plain", "incomplete request body\n")
        return
      body.add chunk
      remaining -= chunk.len
  # forward only a small safe set of client headers, then inject ours
  var fh = newHttpHeaders()
  for (k, v) in hdrs:
    let lk = k.toLowerAscii
    if lk in ["content-type", "accept", "user-agent"]:
      fh[k] = v
  for (k, v) in gw.inject: fh[k] = v
  let pathOnly = tail.split('?')[0]                 # logged without query string
  let url = gw.upstream & tail
  let client = newAsyncHttpClient(userAgent = "sandbox-egress-proxy/0.1", maxRedirects = 0)
  try:
    let fut = client.request(url, httpMethod = toHttpMethod(meth),
                             body = body, headers = fh)
    if not await withTimeout(fut, UpstreamTimeoutMs):
      logLine("GW", alias, pathOnly, "504 upstream timeout")
      await c.reply(504, "Gateway Timeout", "text/plain", "upstream timeout\n")
      return
    let resp = fut.read()
    # Reject declared oversized responses BEFORE reading body into memory (OOM protection).
    if resp.headers.hasKey("content-length"):
      try:
        let declLen = parseInt($resp.headers["content-length"])
        if declLen > gw.maxResponse:
          logLine("GW", alias, pathOnly, "502 response too large (declared)")
          await c.reply(502, "Bad Gateway", "text/plain", "upstream response too large\n")
          return
      except ValueError:
        discard
    # Read body in bounded chunks so chunked/unbounded responses cannot OOM the proxy.
    var rb = newStringOfCap(min(gw.maxResponse, 65536))
    let bodyDeadline = epochTime() + float(UpstreamTimeoutMs) / 1000.0
    while true:
      let leftMs = int((bodyDeadline - epochTime()) * 1000.0)
      if leftMs <= 0:
        await c.reply(504, "Gateway Timeout", "text/plain", "upstream body timeout\n")
        return
      let rf = resp.bodyStream.read()
      if not await withTimeout(rf, leftMs):
        await c.reply(504, "Gateway Timeout", "text/plain", "upstream body timeout\n")
        return
      let (hasData, chunk) = rf.read()
      if not hasData: break
      if rb.len + chunk.len > gw.maxResponse:
        logLine("GW", alias, pathOnly, "502 response too large")
        await c.reply(502, "Bad Gateway", "text/plain", "upstream response too large\n")
        return
      rb.add chunk
    rb = redact(rb)
    let ct = resp.headers.getOrDefault("content-type", @["application/octet-stream"].HttpHeaderValues)
    let code = resp.code.int
    logLine("GW", alias, meth, pathOnly, $code, $rb.len & "B")
    await c.reply(code, "Upstream", $ct, rb)
  except CatchableError as e:
    logLine("GW", alias, pathOnly, "502 " & e.msg.splitLines()[0])
    await c.reply(502, "Bad Gateway", "text/plain", "upstream error\n")
  finally:
    client.close()

# ---------------------------------------------------------------- CONNECT

proc pump(a, b: AsyncSocket) {.async.} =
  try:
    while not a.isClosed and not b.isClosed:
      # raw fd I/O: AsyncSocket.recv on a buffered socket waits for the full size
      let d = await recv(AsyncFD(a.getFd()), 65536)
      if d.len == 0: break
      await send(AsyncFD(b.getFd()), d)
  except CatchableError:
    discard
  safeClose(a)
  safeClose(b)

proc handleConnect(c: AsyncSocket, target: string) {.async.} =
  let hp = target.rsplit(':', 1)
  var port = 443
  if hp.len == 2:
    try: port = parseInt(hp[1])
    except ValueError: port = -1
  let host = hp[0].toLowerAscii
  let (ok, exact) = domainAllowed(host)
  if not ok or port notin rules.allowPorts:
    logLine("CONNECT", target, "403 not allowlisted")
    await c.reply(403, "Forbidden", "text/plain", "forbidden by egress policy\n")
    return
  let ips = resolveV4All(host, port)
  if ips.len == 0:
    logLine("CONNECT", target, "502 dns failure")
    await c.reply(502, "Bad Gateway", "text/plain", "dns failure\n")
    return
  # wildcard matches must not resolve to ANY private/loopback/metadata address
  if not exact:
    for ip in ips:
      if privateV4(ip):
        logLine("CONNECT", target, "403 resolves to private address")
        await c.reply(403, "Forbidden", "text/plain", "forbidden by egress policy\n")
        return
  let ip = ips[0]
  let up = newAsyncSocket()
  try:
    let f = up.connect(ip, Port(port))
    if not await withTimeout(f, UpstreamTimeoutMs):
      up.close()
      await c.reply(504, "Gateway Timeout", "text/plain", "connect timeout\n")
      return
    f.read()
  except CatchableError as e:
    up.close()
    logLine("CONNECT", target, "502 " & e.msg.splitLines()[0])
    await c.reply(502, "Bad Gateway", "text/plain", "connect failed\n")
    return
  logLine("CONNECT", target, "200 tunnel")
  await c.send("HTTP/1.1 200 Connection Established\r\n\r\n")
  asyncCheck pump(c, up)
  await pump(up, c)

# ---------------------------------------------------------------- server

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
      if l.len == 0 and lines.len == 0: return        # closed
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
    # absolute-form request addressed to this proxy itself (case-insensitive scheme/host match)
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
      await handleConnect(c, target)
    elif target == "/gw" or target.startsWith("/gw/"):
      await handleGateway(c, meth, target, hdrs, clen)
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
