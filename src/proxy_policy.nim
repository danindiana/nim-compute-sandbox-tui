# Policy, rule parsing, SSRF checks, path validation, and secret redaction for egress_proxy.
import algorithm, json, nativesockets, net, os, strutils, tables, uri

type
  Gateway* = object
    upstream*: string
    inject*: seq[(string, string)]
    methods*: seq[string]
    maxBody*: int
    maxResponse*: int
  Rules* = object
    host*: string
    port*: int
    allowDomains*: seq[string]
    allowPorts*: seq[int]
    gateways*: Table[string, Gateway]
    secretValues*: seq[string]

proc isLoopback*(h: string): bool = h in ["127.0.0.1", "localhost", "::1"]

proc parseHostPort*(s: string): tuple[host: string, port: int] =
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

proc loadRules*(path: string): Rules =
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
          if v.getStr().len >= 8: result.secretValues.add v.getStr()
          let parts = v.getStr().splitWhitespace()
          if parts.len == 2 and parts[1].len >= 8: result.secretValues.add parts[1]
      result.gateways[alias] = gw
  # Redact longest secrets first so full header values ("Bearer <tok>") are replaced before bare tokens
  result.secretValues.sort(proc(a, b: string): int = cmp(b.len, a.len))

proc domainAllowed*(rules: Rules, host: string): tuple[ok: bool, exact: bool] =
  let h = host.toLowerAscii
  for d in rules.allowDomains:
    if d == h: return (true, true)
    if d.startsWith("*.") and h.endsWith(d[1 .. ^1]) and h.len > d.len - 1: return (true, false)
  (false, false)

proc privateV4*(ip: string): bool =
  let p = ip.split('.')
  if p.len != 4: return true
  try:
    let a = parseInt(p[0]); let b = parseInt(p[1])
    return a == 10 or a == 127 or a == 0 or (a == 169 and b == 254) or
           (a == 172 and b in 16 .. 31) or (a == 192 and b == 168) or
           (a == 100 and b in 64 .. 127) or a >= 224
  except ValueError:
    return true

proc resolveV4All*(host: string, port: int): seq[string] =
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

proc sanitizeHeaderVal*(s: string): string =
  result = newStringOfCap(s.len)
  for ch in s:
    if ch != '\r' and ch != '\L' and ch != '\0':
      result.add ch

proc redact*(rules: Rules, s: string): string =
  result = s
  for v in rules.secretValues:
    result = result.replace(v, "[REDACTED]")

proc badPath*(rest: string): bool =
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
