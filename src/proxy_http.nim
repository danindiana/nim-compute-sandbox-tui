# HTTP gateway forwarding and CONNECT tunneling handlers for egress_proxy.
import asyncdispatch, asyncnet, asyncstreams, httpclient, json, net, strutils, tables, times, uri
import proxy_policy

const
  ReadTimeoutMs* = 10_000
  UpstreamTimeoutMs* = 20_000

proc logLine*(parts: varargs[string]) =
  stderr.writeLine now().format("HH:mm:ss") & " " & parts.join(" ")

proc reply*(c: AsyncSocket, code: int, reason, ctype, body: string) {.async.} =
  let safeCt = sanitizeHeaderVal(ctype)
  let head = "HTTP/1.1 " & $code & " " & reason & "\r\nContent-Type: " & safeCt &
             "\r\nContent-Length: " & $body.len & "\r\nConnection: close\r\n\r\n"
  await c.send(head & body)

proc safeClose*(s: AsyncSocket) =
  if not s.isClosed:
    try: s.close()
    except CatchableError: discard

proc toHttpMethod*(m: string): HttpMethod =
  case m
  of "GET": HttpGet
  of "POST": HttpPost
  of "PUT": HttpPut
  of "PATCH": HttpPatch
  of "DELETE": HttpDelete
  of "HEAD": HttpHead
  of "OPTIONS": HttpOptions
  else: raise newException(ValueError, "unsupported method " & m)

proc handleGateway*(rules: Rules, c: AsyncSocket, meth, target: string,
                    hdrs: seq[(string, string)], clen: int) {.async.} =
  if target == "/gw" or target == "/gw/":
    var names = newJArray()
    for a in rules.gateways.keys: names.add %a
    logLine("GW", "list", "200")
    await c.reply(200, "OK", "application/json", $(%*{"gateways": names}))
    return
  let rest0 = target[4 .. ^1]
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
  var fh = newHttpHeaders()
  for (k, v) in hdrs:
    let lk = k.toLowerAscii
    if lk in ["content-type", "accept", "user-agent"]:
      fh[k] = v
  for (k, v) in gw.inject: fh[k] = v
  let pathOnly = tail.split('?')[0]
  let url = gw.upstream & tail
  let client = newAsyncHttpClient(userAgent = "sandbox-egress-proxy/0.1", maxRedirects = 0)
  try:
    let fut = client.request(url, httpMethod = toHttpMethod(meth), body = body, headers = fh)
    if not await withTimeout(fut, UpstreamTimeoutMs):
      logLine("GW", alias, pathOnly, "504 upstream timeout")
      await c.reply(504, "Gateway Timeout", "text/plain", "upstream timeout\n")
      return
    let resp = fut.read()
    if resp.headers.hasKey("content-length"):
      try:
        let declLen = parseInt($resp.headers["content-length"])
        if declLen > gw.maxResponse:
          logLine("GW", alias, pathOnly, "502 response too large (declared)")
          await c.reply(502, "Bad Gateway", "text/plain", "upstream response too large\n")
          return
      except ValueError:
        discard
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
    rb = redact(rules, rb)
    let ct = resp.headers.getOrDefault("content-type", @["application/octet-stream"].HttpHeaderValues)
    let code = resp.code.int
    logLine("GW", alias, meth, pathOnly, $code, $rb.len & "B")
    await c.reply(code, "Upstream", $ct, rb)
  except CatchableError as e:
    logLine("GW", alias, pathOnly, "502 " & e.msg.splitLines()[0])
    await c.reply(502, "Bad Gateway", "text/plain", "upstream error\n")
  finally:
    client.close()

proc pump(a, b: AsyncSocket) {.async.} =
  try:
    while not a.isClosed and not b.isClosed:
      let d = await recv(AsyncFD(a.getFd()), 65536)
      if d.len == 0: break
      await send(AsyncFD(b.getFd()), d)
  except CatchableError:
    discard
  safeClose(a)
  safeClose(b)

proc handleConnect*(rules: Rules, c: AsyncSocket, target: string) {.async.} =
  let hp = target.rsplit(':', 1)
  var port = 443
  if hp.len == 2:
    try: port = parseInt(hp[1])
    except ValueError: port = -1
  let host = hp[0].toLowerAscii
  let (ok, exact) = domainAllowed(rules, host)
  if not ok or port notin rules.allowPorts:
    logLine("CONNECT", target, "403 not allowlisted")
    await c.reply(403, "Forbidden", "text/plain", "forbidden by egress policy\n")
    return
  let ips = resolveV4All(host, port)
  if ips.len == 0:
    logLine("CONNECT", target, "502 dns failure")
    await c.reply(502, "Bad Gateway", "text/plain", "dns failure\n")
    return
  if not exact:
    for ip in ips:
      if privateV4(ip):
        logLine("CONNECT", target, "403 resolves to private address")
        await c.reply(403, "Forbidden", "text/plain", "forbidden by egress policy\n")
        return
  let up = newAsyncSocket()
  try:
    let f = up.connect(ips[0], Port(port))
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
