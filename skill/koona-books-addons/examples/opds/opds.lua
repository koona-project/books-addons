-- OPDS catalogues: an import source for Koona Books.
--
-- Reads OPDS 1.x (Atom XML + OpenSearch 1.1) and OPDS 2.0 (JSON + RFC 6570) catalogues:
-- sections to open and books with links to their files and metadata. It never fetches a book
-- or a cover; the app downloads and verifies every file itself under its own rules.

local ATOM = "http://www.w3.org/2005/Atom"
local OPENSEARCH = "http://a9.com/-/spec/opensearch/1.1/"
local CALIBRE = "http://calibre.kovidgoyal.net/2009/metadata"
local DC = { ["http://purl.org/dc/terms/"] = true, ["http://purl.org/dc/elements/1.1/"] = true }
local THREAD_COUNT = "{http://purl.org/syndication/thread/1.0}count"
local ACQUISITION = "http://opds-spec.org/acquisition"
local OPDS = "http://opds-spec.org/2010/catalog"

-- A link's type as the format the app reads.
local FORMATS = {
  ["application/epub+zip"] = "epub",
  ["application/epub"] = "epub",
  ["application/x-fictionbook+xml"] = "fb2",
  ["application/x-fictionbook"] = "fb2",
  ["application/fb2+xml"] = "fb2",
  ["text/fb2+xml"] = "fb2",
  ["application/fb2"] = "fb2",
  ["application/fb2+zip"] = "fbz",
  ["application/x-fb2+zip"] = "fbz",
  ["application/x-zip-compressed-fb2"] = "fbz",
  ["application/x-mobipocket-ebook"] = "mobi",
  ["application/mobi"] = "mobi",
  ["application/x-mobi8-ebook"] = "azw3",
  ["application/vnd.amazon.mobi8-ebook"] = "azw3",
  ["application/pdf"] = "pdf",
  ["application/vnd.comicbook+zip"] = "cbz",
  ["application/x-cbz"] = "cbz",
  ["application/comicbook+zip"] = "cbz",
  ["application/vnd.comicbook-rar"] = "cbr",
  ["application/x-cbr"] = "cbr",
  ["application/comicbook-rar"] = "cbr",
}

local GENERIC_TYPES = {
  [""] = true,
  ["application/octet-stream"] = true,
  ["application/zip"] = true,
  ["application/x-zip-compressed"] = true,
  ["application/vnd.rar"] = true,
  ["application/x-rar-compressed"] = true,
}

-- What a link that is not a free file is for.
local OTHER = { ["/buy"] = "buy", ["/borrow"] = "borrow", ["/subscribe"] = "subscribe", ["/sample"] = "sample" }
local OTHER_JSON = {
  ["http://opds-spec.org/acquisition/buy"] = "buy",
  ["http://opds-spec.org/acquisition/borrow"] = "borrow",
  ["http://opds-spec.org/acquisition/subscribe"] = "subscribe",
  ["http://opds-spec.org/acquisition/sample"] = "sample",
  ["preview"] = "sample",
}

local COVERS = {
  ["http://opds-spec.org/image/thumbnail"] = 1,
  ["http://opds-spec.org/thumbnail"] = 1,
  ["x-stanza-cover-image-thumbnail"] = 1,
  ["http://opds-spec.org/image"] = 2,
  ["http://opds-spec.org/cover"] = 2,
  ["x-stanza-cover-image"] = 2,
}

local FEED_TYPES = {
  ["application/atom+xml"] = true,
  ["application/opds+json"] = true,
}

local MAX_ROWS = 500
local MAX_ADDRESSES = 1500000

local function trim(text)
  return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function amount(text)
  local n = tonumber(text)
  if n and n == n and n >= 0 and n < 1e15 then return math.floor(n) end
  return nil
end

local function kind_of(type_str)
  if not type_str then return "" end
  return trim((type_str:match("^[^;]*") or "")):lower()
end

local function format_from_url(url)
  local path = (url:match("^[^?#]+") or ""):lower()
  if path:sub(-8) == ".fb2.zip" or path:sub(-4) == ".fbz" then return "fbz" end
  if path:sub(-5) == ".epub" then return "epub" end
  if path:sub(-4) == ".fb2" then return "fb2" end
  if path:sub(-4) == ".cbz" then return "cbz" end
  if path:sub(-4) == ".cbr" then return "cbr" end
  if path:sub(-5) == ".azw3" then return "azw3" end
  if path:sub(-5) == ".mobi" then return "mobi" end
  if path:sub(-4) == ".pdf" then return "pdf" end
  return nil
end

local function format_of(kind, url)
  local f = FORMATS[kind]
  if f then return f end
  if GENERIC_TYPES[kind] and url then return format_from_url(url) end
  return nil
end

local function priced(link)
  for _, part in ipairs(link) do
    if part.name == "price" and part.ns == OPDS then return true end
  end
  return false
end

local function cost(row)
  local n = #(row.url or "") + #(row.cover or "") + #(row.page or "")
  for _, file in ipairs(row.files or {}) do n = n + #file.url end
  for _, other in ipairs(row.other or {}) do n = n + #other.url end
  return n
end

local function join(base, href)
  if type(href) ~= "string" then return nil end
  local joined, url = pcall(koona.url.join, base, href)
  if joined then return url end
  return nil
end

-- Resolves a URI template (`{?query}`, `{&query}`, `/find/{searchTerms}`, etc.) against `base`
-- while preserving `{...}` expressions unmangled across `koona.url.join`.
local function join_template(base, raw_href)
  if type(raw_href) ~= "string" or raw_href == "" then return nil end
  if not raw_href:find("{", 1, true) then
    return join(base, raw_href)
  end
  local tag = "koonatpl"
  while raw_href:find(tag, 1, true) or base:find(tag, 1, true) do
    tag = tag .. "x"
  end
  local tokens = {}
  local prefix2 = raw_href:sub(1, 2)
  if prefix2 == "{?" or prefix2 == "{&" then
    local target_base = (prefix2 == "{&" and base:find("?", 1, true))
        and (base:match("^[^#]+") or base)
        or (base:match("^[^?#]+") or base)
    local canon_base = join(target_base, "")
    if not canon_base then return nil end
    local safe = raw_href:gsub("{[^}]*}", function(m)
      tokens[#tokens + 1] = m
      return tag .. #tokens .. "z"
    end)
    -- Validate any literal characters outside `{...}` through `koona.url.join`.
    local sep = canon_base:find("?", 1, true) and "&" or "?"
    local checked = join(canon_base, canon_base .. sep .. safe)
    if not checked then return nil end
    local tail = safe:gsub(tag .. "(%d+)z", function(idx)
      return tokens[tonumber(idx)] or ""
    end)
    return canon_base .. tail
  end
  local safe = raw_href:gsub("{[^}]*}", function(m)
    tokens[#tokens + 1] = m
    return tag .. #tokens .. "z"
  end)
  local joined = join(base, safe)
  if not joined then return nil end
  return (joined:gsub(tag .. "(%d+)z", function(idx)
    return tokens[tonumber(idx)] or ""
  end))
end

local function path_and_query(url)
  local pq = url:match("^https?://[^/]+(/[^#]*)")
  return pq or "/"
end

local function is_tchar(b)
  if not b then return false end
  return (b >= 48 and b <= 57)
      or (b >= 65 and b <= 90)
      or (b >= 97 and b <= 122)
      or b == 33 or b == 35 or b == 36 or b == 37 or b == 38 or b == 39 or b == 42
      or b == 43 or b == 45 or b == 46 or b == 94 or b == 95 or b == 96 or b == 124 or b == 126
end

-- Splits an RFC 9110 `WWW-Authenticate` header into `{ { scheme = "digest", params = {...} }, ... }`.
local function parse_www_authenticate(www)
  if type(www) ~= "string" or www == "" then return {} end
  local len = #www
  local i = 1
  local saw_comma = true
  local out = {}
  local current = nil

  while i <= len do
    while i <= len do
      local b = www:byte(i)
      if b == 32 or b == 9 then
        i = i + 1
      elseif b == 44 then
        saw_comma = true
        i = i + 1
      else
        break
      end
    end
    if i > len then break end

    if www:byte(i) == 34 then
      i = i + 1
      while i <= len do
        local b = www:byte(i)
        if b == 92 and i + 1 <= len then
          i = i + 2
        elseif b == 34 then
          i = i + 1
          break
        else
          i = i + 1
        end
      end
      saw_comma = false
    else
      local start = i
      while i <= len and is_tchar(www:byte(i)) do i = i + 1 end
      if i == start then
        i = i + 1
      else
        local tok = www:sub(start, i - 1)
        while i <= len and (www:byte(i) == 32 or www:byte(i) == 9) do i = i + 1 end

        local is_param = false
        if current and i <= len and www:byte(i) == 61 then
          local j = i + 1
          while j <= len and (www:byte(j) == 32 or www:byte(j) == 9) do j = j + 1 end
          if j <= len and (www:byte(j) == 34 or is_tchar(www:byte(j))) then
            is_param = true
          end
        end

        if is_param then
          i = i + 1
          while i <= len and (www:byte(i) == 32 or www:byte(i) == 9) do i = i + 1 end
          local val
          if i <= len and www:byte(i) == 34 then
            i = i + 1
            local chars = {}
            while i <= len do
              local b = www:byte(i)
              if b == 34 then
                i = i + 1
                break
              elseif b == 92 and i + 1 <= len then
                chars[#chars + 1] = www:sub(i + 1, i + 1)
                i = i + 2
              else
                chars[#chars + 1] = www:sub(i, i)
                i = i + 1
              end
            end
            val = table.concat(chars)
          else
            local vstart = i
            while i <= len do
              local b = www:byte(i)
              if b == 32 or b == 9 or b == 44 then break end
              i = i + 1
            end
            val = www:sub(vstart, i - 1)
          end
          local lk = tok:lower()
          if current.params[lk] == nil then
            current.params[lk] = val
          end
          saw_comma = false
        elseif saw_comma then
          if current then out[#out + 1] = current end
          current = { scheme = tok:lower(), params = {} }
          saw_comma = false
        else
          while i <= len and www:byte(i) == 61 do i = i + 1 end
        end
      end
    end
  end
  if current then out[#out + 1] = current end
  return out
end

local DIGEST_RANK = {
  ["SHA-256"] = 4,
  ["SHA-256-SESS"] = 3,
  ["MD5"] = 2,
  ["MD5-SESS"] = 1,
}

local function quote_digest(s)
  return (s:gsub("\\", "\\\\"):gsub('"', '\\"'))
end

local function has_non_header_byte(s)
  return type(s) == "string" and s:find("[^\032-\126]") ~= nil
end

-- HTTP Digest Auth (RFC 2617 / RFC 7616: SHA-256 preferred over MD5, plus `-sess`) for Calibre's content server.
local function parse_digest_challenge(challenges)
  local best, best_rank, best_qop
  for _, ch in ipairs(challenges) do
    if ch.scheme == "digest" then
      local p = ch.params
      if p.realm ~= nil and p.nonce and p.nonce ~= ""
          and not has_non_header_byte(p.realm)
          and not has_non_header_byte(p.nonce)
          and not (p.opaque and has_non_header_byte(p.opaque)) then
        local alg = (p.algorithm or "MD5"):upper()
        local rank = DIGEST_RANK[alg]
        if rank then
          local qop
          local qop_ok = true
          if p.qop then
            qop_ok = false
            for token in p.qop:gmatch("[^,%s]+") do
              if token:lower() == "auth" then
                qop = "auth"
                qop_ok = true
                break
              end
            end
          end
          if qop_ok and (not best_rank or rank > best_rank) then
            best, best_rank, best_qop = p, rank, qop
          end
        end
      end
    end
  end
  return best, best_qop
end

local function digest_authorization(challenges, method, url, user, password)
  local p, qop = parse_digest_challenge(challenges)
  if not p then return nil end
  local alg = (p.algorithm or "MD5"):upper()
  local hash = (alg == "SHA-256" or alg == "SHA-256-SESS") and koona.hash.sha256 or koona.hash.md5
  local is_sess = alg:sub(-5) == "-SESS"
  local uri = path_and_query(url)
  local nc = "00000001"
  local cnonce
  if qop or is_sess then
    cnonce = koona.hash.md5(user .. ":" .. p.nonce .. ":" .. uri):sub(1, 16)
  end
  local ha1 = hash(user .. ":" .. p.realm .. ":" .. password)
  if is_sess then
    ha1 = hash(ha1 .. ":" .. p.nonce .. ":" .. cnonce)
  end
  local ha2 = hash(method .. ":" .. uri)
  local response
  if qop == "auth" then
    response = hash(ha1 .. ":" .. p.nonce .. ":" .. nc .. ":" .. cnonce .. ":auth:" .. ha2)
  else
    response = hash(ha1 .. ":" .. p.nonce .. ":" .. ha2)
  end
  local parts = {
    'username="' .. quote_digest(user) .. '"',
    'realm="' .. quote_digest(p.realm) .. '"',
    'nonce="' .. quote_digest(p.nonce) .. '"',
    'uri="' .. quote_digest(uri) .. '"',
    'response="' .. response .. '"',
  }
  if p.algorithm then
    local canon_alg = alg:gsub("%-SESS$", "-sess")
    parts[#parts + 1] = "algorithm=" .. canon_alg
  end
  if p.opaque then parts[#parts + 1] = 'opaque="' .. quote_digest(p.opaque) .. '"' end
  if qop then
    parts[#parts + 1] = "qop=auth"
    parts[#parts + 1] = "nc=" .. nc
    parts[#parts + 1] = 'cnonce="' .. quote_digest(cnonce) .. '"'
  elseif is_sess then
    parts[#parts + 1] = 'cnonce="' .. quote_digest(cnonce) .. '"'
  end
  local hdr = "Digest " .. table.concat(parts, ", ")
  if #hdr > 4000 or has_non_header_byte(hdr) then
    return nil
  end
  return hdr
end

local function has_ctrl(s)
  return type(s) == "string" and s:find("%c") ~= nil
end

local function basic_authorization(user, password)
  local hdr = "Basic " .. koona.base64.encode(user .. ":" .. password)
  if #hdr > 4000 then return nil end
  return hdr
end

local function base_headers(ctx, is_https)
  local h = {
    accept = "application/atom+xml, application/opds+json;q=0.95, application/xml;q=0.9, application/json;q=0.8, */*;q=0.5",
    ["accept-encoding"] = "gzip, deflate, identity",
  }
  -- Preemptive Basic goes out only over `https://`; plain `http://` waits for a `401` challenge.
  if is_https then
    local user = ctx.settings and ctx.settings.user
    if user and user ~= "" and not has_ctrl(user) then
      local password = koona.secret.get("password") or ""
      if not has_ctrl(password) then
        local auth = basic_authorization(user, password)
        if auth then h.authorization = auth end
      end
    end
  end
  return h
end

local function raw_request(ctx, url)
  url = join(url, "") or url
  local is_https = url:sub(1, 8):lower() == "https://"
  local h = base_headers(ctx, is_https)
  local r = koona.http.request{ url = url, headers = h, timeout = 30 }
  local effective_url = (type(r.url) == "string" and r.url ~= "") and r.url or url
  if r.status == 401 then
    local user = ctx.settings and ctx.settings.user
    if user and user ~= "" and not has_ctrl(user) then
      local password = koona.secret.get("password") or ""
      if not has_ctrl(password) then
        local www = r.headers and r.headers["www-authenticate"]
        local challenges = parse_www_authenticate(www)
        local dig = digest_authorization(challenges, "GET", effective_url, user, password)
        if dig then
          h.authorization = dig
          r = koona.http.request{ url = effective_url, headers = h, timeout = 30 }
          if type(r.url) == "string" and r.url ~= "" then
            effective_url = r.url
          end
        elseif not is_https then
          local has_digest = false
          for _, ch in ipairs(challenges) do
            if ch.scheme == "digest" then has_digest = true; break end
          end
          if not has_digest then
            local auth = basic_authorization(user, password)
            if auth then
              h.authorization = auth
              r = koona.http.request{ url = effective_url, headers = h, timeout = 30 }
              if type(r.url) == "string" and r.url ~= "" then
                effective_url = r.url
              end
            end
          end
        end
      end
    end
  end
  return r, effective_url
end

local function strip_safe_doctype(body)
  local head = body:sub(1, 512)
  if not head:find("<!DOCTYPE", 1, true) and not head:find("<!doctype", 1, true) then
    return nil
  end
  if not (body:find("<feed", 1, true) or body:find(":feed", 1, true) or body:find("<entry", 1, true) or body:find("OpenSearchDescription", 1, true)) then
    return nil
  end
  local cleaned, count = body:gsub("^(%s*<%?xml[^?]*%?%s*>)%s*<![Dd][Oo][Cc][Tt][Yy][Pp][Ee]%s+[^%[%<>]*>", "%1", 1)
  if count == 0 then
    cleaned, count = body:gsub("^%s*<![Dd][Oo][Cc][Tt][Yy][Pp][Ee]%s+[^%[%<>]*>", "", 1)
  end
  if count > 0 then return cleaned end
  return nil
end

local function parse_document(body, content_type)
  local ct = kind_of(content_type)
  local trimmed = body:match("^%s*(.)") or ""
  if ct == "application/opds+json" or ct == "application/json" or trimmed == "{" then
    local parsed, doc = pcall(koona.json.decode, body)
    if parsed and type(doc) == "table" then
      if type(doc.metadata) == "table" or type(doc.navigation) == "table"
          or type(doc.publications) == "table" or type(doc.groups) == "table" then
        return "opds2", doc
      end
    elseif not parsed then
      local msg = tostring(doc)
      if msg:find("too_large", 1, true) or msg:find("too_many", 1, true) then
        return nil, "too_large"
      end
    end
    if trimmed == "{" then return nil, "not_a_catalogue" end
  end
  local parsed, root = pcall(koona.xml.parse, body)
  if not parsed then
    local msg = tostring(root)
    if msg:find("dtd", 1, true) then
      local without = strip_safe_doctype(body)
      if without then
        parsed, root = pcall(koona.xml.parse, without)
      end
    end
    if not parsed then
      return nil, "not_a_catalogue"
    end
  end
  return "xml", root
end

local function html_opds_href(body)
  local fallback
  for tag in body:sub(1, 65536):gmatch("<[Ll][Ii][Nn][Kk]%s+[^>]+>") do
    local ltag = tag:lower()
    local href = tag:match('[Hh][Rr][Ee][Ff]%s*=%s*"([^"]+)"') or tag:match("[Hh][Rr][Ee][Ff]%s*=%s*'([^']+)'")
    if href and href ~= "" then
      if ltag:find("application/opds+json", 1, true) then
        return href
      elseif ltag:find("application/atom+xml", 1, true) then
        if ltag:find("opds", 1, true) then
          return href
        elseif not ltag:find('rel%s*=%s*"alternate"', 1) and not ltag:find("rel%s*=%s*'alternate'", 1) and not fallback then
          fallback = href
        end
      end
    end
  end
  return fallback
end

local function fetch(ctx, url)
  local r, effective_url = raw_request(ctx, url)
  if r.status == 0 then return nil, r.error or "unreachable", nil, effective_url end
  if r.status == 401 or r.status == 403 then return nil, "sign_in", nil, effective_url end
  if r.status == 404 or r.status == 410 then return nil, "not_found", nil, effective_url end
  if r.status >= 300 and r.status < 400 then return nil, "moved", nil, effective_url end
  if r.status ~= 200 then return nil, "refused", nil, effective_url end
  if not r.body then return nil, "not_a_catalogue", nil, effective_url end
  local ct = r.headers and r.headers["content-type"] or ""
  local kind, doc = parse_document(r.body, ct)
  if not kind then return nil, doc, r.body, effective_url end
  return kind, doc, r.body, effective_url
end

local BLOCKS = { p = true, div = true, br = true, li = true, tr = true, h1 = true, h2 = true, h3 = true, h4 = true }

local function text_of(node, out)
  out = out or {}
  if node.text ~= "" then out[#out + 1] = node.text end
  for _, child in ipairs(node) do
    text_of(child, out)
    if BLOCKS[child.name] then out[#out + 1] = " " end
    if child.tail then out[#out + 1] = child.tail end
  end
  return out
end

local ENTITIES = {
  amp = "&",
  lt = "<",
  gt = ">",
  quot = '"',
  apos = "'",
  nbsp = " ",
  mdash = utf8.char(0x2014),
  ndash = utf8.char(0x2013),
  rsquo = utf8.char(0x2019),
  lsquo = utf8.char(0x2018),
  ldquo = utf8.char(0x201C),
  rdquo = utf8.char(0x201D),
  hellip = utf8.char(0x2026),
}

local function decode_entity(ent)
  if ent:byte(1) == 35 then
    local cp
    local hex = ent:match("^#[xX](%x+)$")
    if hex then
      if #hex <= 6 then cp = tonumber(hex, 16) end
    else
      local dec = ent:match("^#(%d+)$")
      if dec and #dec <= 7 then cp = tonumber(dec, 10) end
    end
    if cp then
      if cp == 9 or cp == 10 or cp == 13 then return " " end
      if cp >= 0x20 and cp <= 0x10FFFF and (cp < 0xD800 or cp > 0xDFFF) and cp ~= 0x7F then
        return utf8.char(cp)
      end
    end
    return " "
  end
  return ENTITIES[ent] or ENTITIES[ent:lower()] or " "
end

local function clean_html_text(text)
  text = text:gsub("<[^>]*>", " "):gsub("&(#?[%w]+);", decode_entity)
  text = trim(text:gsub("%s+", " "))
  if text == "" then return nil end
  if #text > 4000 then
    local at = 4000
    while at > 0 and text:byte(at + 1) >= 128 and text:byte(at + 1) < 192 do at = at - 1 end
    return text:sub(1, at)
  end
  return text
end

local function plain(node)
  if not node then return nil end
  local type_attr = node.attrs and node.attrs.type or "text"
  local text
  if type_attr == "xhtml" then
    text = table.concat(text_of(node))
  else
    text = node.text
    if type_attr == "html" or type_attr == "text/html" then
      return clean_html_text(text)
    end
  end
  text = trim(text:gsub("%s+", " "))
  if text == "" then return nil end
  if #text > 4000 then
    local at = 4000
    while at > 0 and text:byte(at + 1) >= 128 and text:byte(at + 1) < 192 do at = at - 1 end
    return text:sub(1, at)
  end
  return text
end

local function atom(node, name)
  return node.ns == ATOM and node.name == name
end

local function extract_isbn(text)
  if type(text) ~= "string" then return nil end
  local lower = text:lower()
  local raw = text
  if lower:sub(1, 9) == "urn:isbn:" then
    raw = text:sub(10)
  elseif lower:sub(1, 5) == "isbn:" then
    raw = text:sub(6)
  else
    return nil
  end
  local digits = raw:gsub("[^%dXx]", ""):upper()
  if #digits == 10 or #digits == 13 then return digits end
  return nil
end

local function extract_year(text)
  if type(text) ~= "string" then return nil end
  local t = trim(text)
  local y = t:match("^(%d%d%d%d)")
  return y
end

local function entry_row(entry, at)
  local row = { title = "", authors = {}, categories = {}, files = {}, other = {} }
  local cover, cover_rank, section, summary, content
  for _, part in ipairs(entry) do
    if atom(part, "title") then
      row.title = trim(part.text)
    elseif atom(part, "author") then
      for _, field in ipairs(part) do
        if atom(field, "name") and trim(field.text) ~= "" and #row.authors < 8 then
          row.authors[#row.authors + 1] = trim(field.text)
        end
      end
    elseif atom(part, "summary") then
      summary = part
    elseif atom(part, "content") then
      content = part
    elseif atom(part, "category") and part.attrs and #row.categories < 12 then
      local cat = trim(part.attrs.label or part.attrs.term or "")
      if cat ~= "" then row.categories[#row.categories + 1] = cat end
    elseif part.name == "language" and DC[part.ns or ""] then
      row.language = trim(part.text)
    elseif part.name == "publisher" and DC[part.ns or ""] and not row.publisher then
      local pub = trim(part.text)
      if pub ~= "" then row.publisher = pub end
    elseif (part.name == "issued" or part.name == "date") and DC[part.ns or ""] and not row.published then
      row.published = extract_year(part.text)
    elseif (part.name == "identifier" and DC[part.ns or ""] or atom(part, "id")) and not row.isbn then
      row.isbn = extract_isbn(part.text)
    elseif part.ns == CALIBRE and part.name == "series" then
      local s = trim(part.text)
      if s ~= "" then row.series = s end
    elseif part.ns == CALIBRE and part.name == "series_index" then
      local idx = tonumber(trim(part.text))
      if idx then row.series_index = idx end
    elseif part.ns == OPDS and part.name == "belongsTo" then
      for _, sub in ipairs(part) do
        if sub.name == "collection" or sub.name == "Series" then
          local s = trim(sub.text)
          if s ~= "" then row.series = row.series or s end
          local pos = sub.attrs and tonumber(sub.attrs.position or "")
          if pos then row.series_index = row.series_index or pos end
        end
      end
    elseif atom(part, "link") and part.attrs and part.attrs.href then
      local rel = part.attrs.rel or ""
      local kind = kind_of(part.attrs.type)
      local url = join(at, part.attrs.href)
      if not url then
        -- An address that is not one: the link is not there.
      elseif rel:sub(1, #ACQUISITION) == ACQUISITION then
        local what = rel:sub(#ACQUISITION + 1)
        if FEED_TYPES[kind] and (what == "" or what == "/open-access") then
          section = section or { url = url }
        elseif what == "" and priced(part) then
          if #row.other < 6 then row.other[#row.other + 1] = { kind = "buy", url = url } end
        elseif what == "" or what == "/open-access" then
          local format = format_of(kind, url)
          if format and #row.files < 12 then
            row.files[#row.files + 1] = { url = url, format = format, size = amount(part.attrs.length) }
          end
        elseif OTHER[what] and #row.other < 6 then
          row.other[#row.other + 1] = { kind = OTHER[what], url = url }
        end
      elseif COVERS[rel] then
        if not cover or COVERS[rel] < cover_rank then cover, cover_rank = url, COVERS[rel] end
      elseif rel == "alternate" and kind == "text/html" then
        row.page = url
      elseif FEED_TYPES[kind]
          and rel ~= "related" and rel ~= "self" and rel ~= "replies"
          and rel ~= "edit" and rel ~= "via" and rel ~= "enclosure" and rel ~= "license"
          and (rel ~= "alternate" or (part.attrs.type or ""):lower():find("opds", 1, true) ~= nil)
          and not section then
        section = { url = url, count = amount(part.attrs[THREAD_COUNT]) }
      end
    end
  end
  row.summary = plain(summary) or plain(content)
  if #row.categories == 0 then row.categories = nil end
  if #row.files > 0 or #row.other > 0 then
    row.kind = "book"
    row.cover = cover
    return row
  end
  if section then
    return { kind = "folder", title = row.title, summary = row.summary, url = section.url, count = section.count }
  end
  return nil
end

local function entry_has_opds_signal(entry)
  for _, part in ipairs(entry) do
    if part.ns == OPDS or part.ns == CALIBRE or DC[part.ns or ""] then
      return true
    elseif atom(part, "link") and part.attrs then
      local rel = part.attrs.rel or ""
      local raw_type = (part.attrs.type or ""):lower()
      if rel == "subsection" or rel:sub(1, 20) == "http://opds-spec.org" or COVERS[rel] or raw_type:find("opds", 1, true) then
        return true
      end
    end
  end
  return false
end

local function xml_page(feed, at)
  if atom(feed, "entry") then
    local row = entry_row(feed, at)
    if not row then return { error = "not_a_catalogue" } end
    return { title = row.title or "", rows = { row } }
  end
  if not atom(feed, "feed") then return { error = "not_a_catalogue" } end
  local out = { title = "", rows = {} }
  local spent = 0
  local full = false
  local entry_count = 0
  local has_opds_signal = false
  local has_blog_alternate = false
  for _, part in ipairs(feed) do
    if atom(part, "title") then
      out.title = trim(part.text)
    elseif part.ns == OPENSEARCH and part.name == "totalResults" then
      has_opds_signal = true
      out.total = amount(part.text)
    elseif part.ns == OPDS or part.ns == CALIBRE or part.ns == OPENSEARCH then
      has_opds_signal = true
    elseif atom(part, "link") and part.attrs and part.attrs.href then
      local rel = part.attrs.rel or ""
      local raw_type = (part.attrs.type or ""):lower()
      local kind = kind_of(part.attrs.type)
      if raw_type:find("opds", 1, true) or rel:sub(1, 20) == "http://opds-spec.org" or rel == "start" then
        has_opds_signal = true
      elseif rel == "alternate" and kind == "text/html" then
        has_blog_alternate = true
      end
      if rel == "next" then
        local url = join(at, part.attrs.href)
        if url then out.next = url end
      elseif rel == "search" then
        local url = join_template(at, part.attrs.href)
        if url then
          if kind == "application/opensearchdescription+xml" then
            has_opds_signal = true
            out.search = out.search or ("d " .. url)
          elseif kind == "application/atom+xml" then
            has_opds_signal = true
            out.search = "t " .. url
          elseif kind == "application/opds+json" then
            has_opds_signal = true
            out.search = "j " .. url
          end
        end
      end
    elseif atom(part, "entry") then
      entry_count = entry_count + 1
      if not has_opds_signal and entry_has_opds_signal(part) then
        has_opds_signal = true
      end
      if not full and #out.rows < MAX_ROWS then
        local row = entry_row(part, at)
        if row then
          has_opds_signal = true
          spent = spent + cost(row)
          if spent > MAX_ADDRESSES then
            full = true
          else
            out.rows[#out.rows + 1] = row
          end
        end
      end
    end
  end
  if not has_opds_signal and #out.rows == 0 and (entry_count > 0 or has_blog_alternate) then
    return { error = "not_a_catalogue" }
  end
  return out
end

-- OPDS 2.0 JSON reader
local NON_LABEL_KEYS = {
  role = true,
  roles = true,
  identifier = true,
  sortAs = true,
  sort_as = true,
  code = true,
  scheme = true,
  position = true,
  links = true,
}

local function localized_text(val)
  if type(val) == "string" then return trim(val) end
  if type(val) == "table" then
    if val.name ~= nil then return localized_text(val.name) end
    if val.role ~= nil or val.roles ~= nil or val.identifier ~= nil
        or val.sortAs ~= nil or val.sort_as ~= nil
        or val.code ~= nil or val.scheme ~= nil or val.position ~= nil then
      return ""
    end
    if type(val.en) == "string" then return trim(val.en) end
    if type(val.und) == "string" then return trim(val.und) end
    local keys = {}
    for k, v in pairs(val) do
      if type(k) == "string" and not NON_LABEL_KEYS[k] and type(v) == "string" and trim(v) ~= "" then
        keys[#keys + 1] = k
      end
    end
    table.sort(keys)
    if keys[1] then return trim(val[keys[1]]) end
  end
  return ""
end

local function opds2_names(val, max_count)
  local out = {}
  if type(val) == "string" or (type(val) == "table" and val[1] == nil) then
    local name = localized_text(val)
    if name ~= "" then out[1] = name end
    return out
  end
  if type(val) == "table" then
    for _, item in ipairs(val) do
      local name = localized_text(item)
      if name ~= "" and #out < max_count then
        out[#out + 1] = name
      end
    end
  end
  return out
end

local function opds2_rels(link)
  if type(link.rel) == "string" then return { link.rel } end
  if type(link.rel) == "table" then return link.rel end
  return {}
end

local RASTER_IMAGE_TYPES = {
  [""] = true,
  ["image/jpeg"] = true,
  ["image/jpg"] = true,
  ["image/png"] = true,
  ["image/webp"] = true,
  ["image/gif"] = true,
}

local function opds2_book(pub, at)
  if type(pub) ~= "table" then return nil end
  local meta = type(pub.metadata) == "table" and pub.metadata or {}
  local row = {
    title = localized_text(meta.title),
    authors = opds2_names(meta.author, 8),
    files = {},
    other = {},
  }
  local desc = localized_text(meta.description or meta.subtitle)
  if desc ~= "" then row.summary = clean_html_text(desc) end
  if type(meta.language) == "string" then
    row.language = trim(meta.language)
  elseif type(meta.language) == "table" and type(meta.language[1]) == "string" then
    row.language = trim(meta.language[1])
  end
  local pubs = opds2_names(meta.publisher, 1)
  if pubs[1] then row.publisher = pubs[1] end
  if type(meta.published) == "string" then
    row.published = extract_year(meta.published)
  end
  if type(meta.identifier) == "string" then
    row.isbn = extract_isbn(meta.identifier)
  end
  local cats = opds2_names(meta.subject, 12)
  if #cats > 0 then row.categories = cats end
  if type(meta.belongsTo) == "table" and meta.belongsTo.series then
    local ser = meta.belongsTo.series
    if type(ser) == "table" and ser[1] ~= nil then ser = ser[1] end
    local sname = localized_text(ser)
    if sname ~= "" then
      row.series = sname
      if type(ser) == "table" and tonumber(ser.position) then
        row.series_index = tonumber(ser.position)
      end
    end
  end

  local cover, fallback_cover
  if type(pub.images) == "table" then
    for _, img in ipairs(pub.images) do
      if type(img) == "table"
          and type(img.href) == "string"
          and img.templated ~= true
          and not img.href:find("{", 1, true) then
        local u = join(at, img.href)
        if u then
          if RASTER_IMAGE_TYPES[kind_of(img.type)] then
            cover = u
            break
          elseif not fallback_cover then
            fallback_cover = u
          end
        end
      end
    end
  end
  cover = cover or fallback_cover

  if type(pub.links) == "table" then
    for _, link in ipairs(pub.links) do
      if type(link) == "table" and type(link.href) == "string" then
        local url = join(at, link.href)
        local kind = kind_of(link.type)
        local size = type(link.properties) == "table" and amount(link.properties.length) or amount(link.length)
        local has_price = type(link.properties) == "table" and type(link.properties.price) == "table"
        if url then
          for _, rel in ipairs(opds2_rels(link)) do
            if rel == "http://opds-spec.org/acquisition" or rel == "http://opds-spec.org/acquisition/open-access" then
              if has_price then
                if #row.other < 6 then row.other[#row.other + 1] = { kind = "buy", url = url } end
              else
                local format = format_of(kind, url)
                if format and #row.files < 12 then
                  row.files[#row.files + 1] = { url = url, format = format, size = size }
                end
              end
            elseif OTHER_JSON[rel] and #row.other < 6 then
              row.other[#row.other + 1] = { kind = OTHER_JSON[rel], url = url }
            elseif COVERS[rel] and not cover and link.templated ~= true and not link.href:find("{", 1, true) then
              cover = url
            elseif rel == "alternate" and kind == "text/html" and not row.page then
              row.page = url
            end
          end
        end
      end
    end
  end

  if #row.files > 0 or #row.other > 0 then
    row.kind = "book"
    row.cover = cover
    return row
  end
  return nil
end

local function opds2_folder(nav, at)
  if type(nav) ~= "table" or type(nav.href) ~= "string" then return nil end
  if nav.templated == true or kind_of(nav.type) == "text/html" or nav.href:find("{", 1, true) then
    return nil
  end
  local url = join(at, nav.href)
  if not url then return nil end
  local count = type(nav.properties) == "table" and amount(nav.properties.numberOfItems) or nil
  return {
    kind = "folder",
    title = localized_text(nav.title),
    url = url,
    count = count,
  }
end

local function opds2_page(doc, at)
  local meta = type(doc.metadata) == "table" and doc.metadata or {}
  local out = {
    title = localized_text(meta.title),
    total = amount(meta.numberOfItems),
    rows = {},
  }
  local spent = 0
  local function push(row)
    if not row or #out.rows >= MAX_ROWS then return false end
    spent = spent + cost(row)
    if spent > MAX_ADDRESSES then return false end
    out.rows[#out.rows + 1] = row
    return true
  end

  if type(doc.links) == "table" then
    for _, link in ipairs(doc.links) do
      if type(link) == "table" and type(link.href) == "string" then
        for _, rel in ipairs(opds2_rels(link)) do
          if rel == "next" and link.templated ~= true and not link.href:find("{", 1, true) then
            out.next = join(at, link.href)
          elseif rel == "search" then
            local raw_href = link.href
            local joined = join_template(at, raw_href)
            if joined then
              local kind = kind_of(link.type)
              if kind == "application/opensearchdescription+xml" and not raw_href:find("{", 1, true) then
                out.search = out.search or ("d " .. joined)
              elseif kind == "application/atom+xml" then
                out.search = "t " .. joined
              else
                out.search = "j " .. joined
              end
            end
          end
        end
      end
    end
  end

  if type(doc.navigation) == "table" then
    for _, nav in ipairs(doc.navigation) do push(opds2_folder(nav, at)) end
  end
  if type(doc.publications) == "table" then
    for _, pub in ipairs(doc.publications) do push(opds2_book(pub, at)) end
  end
  if type(doc.groups) == "table" then
    for _, grp in ipairs(doc.groups) do
      if type(grp) == "table" then
        local gmeta = type(grp.metadata) == "table" and grp.metadata or {}
        local gtitle = localized_text(gmeta.title)
        local glink
        if type(grp.links) == "table" then
          for _, l in ipairs(grp.links) do
            if type(l) == "table"
                and type(l.href) == "string"
                and l.templated ~= true
                and not l.href:find("{", 1, true)
                and kind_of(l.type) ~= "text/html" then
              local u = join(at, l.href)
              if u then glink = u; break end
            end
          end
        end
        if glink and gtitle ~= "" and type(grp.publications) == "table" and #grp.publications > 0 then
          push({ kind = "folder", title = gtitle, url = glink, count = amount(gmeta.numberOfItems) })
        end
        if type(grp.navigation) == "table" then
          for _, nav in ipairs(grp.navigation) do push(opds2_folder(nav, at)) end
        end
        if type(grp.publications) == "table" then
          for _, pub in ipairs(grp.publications) do push(opds2_book(pub, at)) end
        end
      end
    end
  end
  return out
end

local function read_page(kind, doc, at)
  if kind == "opds2" then return opds2_page(doc, at) end
  return xml_page(doc, at)
end

local function start_of(ctx)
  return ctx.base .. (ctx.start or "/")
end

local function same_base(ctx, url)
  if not ctx.base then return false end
  return url:sub(1, #ctx.base) == ctx.base
      and (url:sub(#ctx.base + 1, #ctx.base + 1) == "/" or #url == #ctx.base)
end

-- Auto-discovers an OPDS feed when the person typed a server's root or HTML page.
local function discover(ctx, html_body, base_url)
  if not ctx.base then return nil, nil, nil end
  local candidates = {}
  if type(html_body) == "string" then
    local href = html_opds_href(html_body)
    if href then
      local full = join(base_url or start_of(ctx), href)
      if full and same_base(ctx, full) then
        candidates[#candidates + 1] = full
      end
    end
  end
  if (ctx.start or "/") == "/" then
    for _, suffix in ipairs({ "/opds", "/opds/v2", "/opds/v2/catalog", "/opds/v1.2/catalog", "/catalog.xml" }) do
      candidates[#candidates + 1] = ctx.base .. suffix
    end
  end
  local saw_sign_in = false
  for _, candidate in ipairs(candidates) do
    local kind, doc, _, effective_url = fetch(ctx, candidate)
    if kind then
      local at = effective_url or candidate
      local first = read_page(kind, doc, at)
      if not first.error then
        return first, path_and_query(at), nil
      end
    elseif doc == "sign_in" then
      saw_sign_in = true
    end
  end
  if saw_sign_in then
    return nil, nil, "sign_in"
  end
  return nil, nil, nil
end

local function browse_at(ctx, url, is_root)
  local kind, doc, raw_html, effective_url = fetch(ctx, url)
  local at = effective_url or url
  if not kind then
    if is_root and (doc == "not_a_catalogue" or (doc == "not_found" and (ctx.start or "/") == "/")) then
      local found, _, why = discover(ctx, raw_html, at)
      if found then return found end
      if why then return { error = why } end
    end
    return { error = doc }
  end
  local page = read_page(kind, doc, at)
  if page.error == "not_a_catalogue" and is_root then
    local found, _, why = discover(ctx, raw_html, at)
    if found then return found end
    if why then return { error = why } end
  end
  return page
end

local function unescape_braces(template)
  template = template:gsub("%%7[Bb]", "{"):gsub("%%7[Dd]", "}")
  return (template:gsub("{([^}]*)}", function(inner)
    inner = inner:gsub("%%3[Ff]", "?"):gsub("%%26", "&"):gsub("%%2[Cc]", ",")
    return "{" .. inner .. "}"
  end))
end

local function has_var(var_list, target)
  for raw in var_list:gmatch("[^,%s]+") do
    local name = raw:match("^([%w_:]+)") or ""
    if name == target then return true end
  end
  return false
end

local function fill_opensearch(template, query)
  local words = koona.url.encode(query)
  local fixed = {
    searchTerms = words, startPage = "1", startIndex = "1", count = "50",
    language = "*", inputEncoding = "UTF-8", outputEncoding = "UTF-8",
  }
  template = unescape_braces(template)
  local placed = false
  template = template:gsub("{([?&])([^}]*)}", function(op, vars)
    if has_var(vars, "searchTerms") and not placed then
      placed = true
      return "\1" .. op .. "searchTerms=" .. words
    end
    return ""
  end)
  while true do
    local s, e = template:find("\1[?&]")
    if not s then break end
    local before = template:sub(1, s - 1)
    local sep = before:find("?", 1, true) and "&" or "?"
    template = before .. sep .. template:sub(e + 1)
  end
  template = template:gsub("{([%w:]+)(%??)}", function(name)
    if name == "searchTerms" then
      placed = true
      return words
    end
    return fixed[name] or ""
  end)
  if not placed then return nil end
  return template
end

local function pick_search_var(var_list)
  local has_search_terms = false
  local has_q = false
  for raw in var_list:gmatch("[^,%s]+") do
    local name = raw:match("^([%w_:]+)") or ""
    if name == "query" then return "query" end
    if name == "searchTerms" then has_search_terms = true end
    if name == "q" then has_q = true end
  end
  if has_search_terms then return "searchTerms" end
  if has_q then return "q" end
  return nil
end

local function fill_opds2(template, query)
  local words = koona.url.encode(query)
  template = unescape_braces(template)
  local had_braces = template:find("{", 1, true) ~= nil
  local placed = false

  -- 1. RFC 6570 query/continuation expansions: `{?query}`, `{?searchTerms}`, `{&query,limit}`, etc.
  template = template:gsub("{([?&])([^}]*)}", function(op, vars)
    local chosen = pick_search_var(vars)
    if chosen and not placed then
      placed = true
      return "\1" .. op .. chosen .. "=" .. words
    end
    return ""
  end)
  while true do
    local s, e = template:find("\1[?&]")
    if not s then break end
    local before = template:sub(1, s - 1)
    local sep = before:find("?", 1, true) and "&" or "?"
    template = before .. sep .. template:sub(e + 1)
  end

  -- 2. Mid-URL or query-value `{query}` / `{searchTerms}` (and optional OpenSearch siblings).
  local fixed = {
    query = words, searchTerms = words, startPage = "1", startIndex = "1", count = "50",
    language = "*", inputEncoding = "UTF-8", outputEncoding = "UTF-8",
  }
  template = template:gsub("{([%w_:]+)(%??)}", function(name)
    if name == "query" or name == "searchTerms" then
      placed = true
      return words
    end
    return fixed[name] or ""
  end)

  if placed then
    return template
  end
  if had_braces then
    template = template:gsub("{[^}]*}", "")
  end
  local sep = template:find("?", 1, true) and "&" or "?"
  return template .. sep .. "query=" .. words
end

local function template_of(ctx, url)
  local kind, doc, _, effective_url = fetch(ctx, url)
  local at = effective_url or url
  if not kind then return nil, doc end
  if kind ~= "xml" or doc.name ~= "OpenSearchDescription" or doc.ns ~= OPENSEARCH then
    return nil, "no_search"
  end
  local json_tpl
  for _, part in ipairs(doc) do
    if part.name == "Url" and part.attrs and part.attrs.template then
      local ukind = kind_of(part.attrs.type)
      if ukind == "application/atom+xml" then
        local template = join_template(at, part.attrs.template)
        if template then return "t", template end
      elseif ukind == "application/opds+json" and not json_tpl then
        json_tpl = join_template(at, part.attrs.template)
      end
    end
  end
  if json_tpl then return "j", json_tpl end
  return nil, "no_search"
end

local t = {}

function t.check(ctx)
  local url = start_of(ctx)
  local kind, doc, raw_html, effective_url = fetch(ctx, url)
  local at = effective_url or url
  if not kind then
    if doc == "not_a_catalogue" or (doc == "not_found" and (ctx.start or "/") == "/") then
      local found, discovered_start, why = discover(ctx, raw_html, at)
      if found then
        return { name = found.title, start = discovered_start }
      end
      if why then
        return { error = why }
      end
    end
    return { error = doc }
  end
  local first = read_page(kind, doc, at)
  if first.error then
    if first.error == "not_a_catalogue" then
      local found, discovered_start, why = discover(ctx, raw_html, at)
      if found then
        return { name = found.title, start = discovered_start }
      end
      if why then
        return { error = why }
      end
    end
    return first
  end
  return { name = first.title }
end

function t.browse(ctx, ask)
  local url = ask and ask.url
  return browse_at(ctx, url or start_of(ctx), not url)
end

function t.search(ctx, ask)
  local how, where = (ask.note or ""):match("^(%a) (.+)$")
  local mode, template, why
  if how == "t" then
    mode, template = "t", where
  elseif how == "j" then
    mode, template = "j", where
  elseif how == "d" then
    mode, template, why = template_of(ctx, where)
  end
  if not template then return { error = why or "no_search" } end
  local url = mode == "j" and fill_opds2(template, ask.query or "") or fill_opensearch(template, ask.query or "")
  if not url then return { error = "no_search" } end
  return browse_at(ctx, url, false)
end

return t
