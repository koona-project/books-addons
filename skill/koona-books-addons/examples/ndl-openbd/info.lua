-- Japanese National Diet Library (NDL Search) + openBD metadata and cover add-on.
local OPENBD_GET = "https://api.openbd.jp/v1/get?isbn="
local NDL_OPENSEARCH = "https://ndlsearch.ndl.go.jp/api/opensearch"

local function trim(s)
  if type(s) ~= "string" then return nil end
  s = s:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  if s == "" then return nil end
  return s
end

local function isbn_digits(raw)
  local s = trim(raw)
  if not s then return nil end
  local clean = s:gsub("[%-%s]", ""):upper()
  if clean:match("^%d%d%d%d%d%d%d%d%d%d%d%d%d$") or clean:match("^%d%d%d%d%d%d%d%d%d[%dX]$") then
    return clean
  end
  return nil
end

local function clean_author(raw)
  local s = trim(raw)
  if not s then return nil end
  -- Strip birth/death years e.g. "夏目, 漱石, 1867-1916" -> "夏目 漱石"
  s = s:gsub(",%s*%d%d%d%d%-?%d*%s*$", "")
  s = s:gsub(",%s*", " ")
  -- Strip trailing Japanese role markers only when separated from the name (preserving given names
  -- ending in 絵 like 幸絵 / 夏絵 and stripping compound markers like 編訳). Avoid multibyte UTF-8
  -- characters inside Lua `[...]` byte classes.
  local role_markers = { "編訳", "共著", "監修", "著", "編", "訳", "絵" }
  local sep_suffixes = { " ", "\t", "/", "／", "　" }
  local changed = true
  while changed do
    changed = false
    for _, suf in ipairs(role_markers) do
      if #s > #suf and s:sub(-#suf) == suf then
        local prefix = s:sub(1, -#suf - 1)
        local had_sep = false
        local stripping = true
        while stripping do
          stripping = false
          for _, sep in ipairs(sep_suffixes) do
            if #prefix >= #sep and prefix:sub(-#sep) == sep then
              prefix = prefix:sub(1, -#sep - 1)
              had_sep = true
              stripping = true
              break
            end
          end
        end
        if had_sep and trim(prefix) then
          s = trim(prefix)
          changed = true
          break
        end
      end
    end
  end
  return trim(s)
end

local function parse_date(raw)
  local s = trim(raw)
  if not s then return nil end
  local y, m, d = s:match("^(%d%d%d%d)[%-%.]?(%d%d)[%-%.]?(%d%d)")
  if y and m and d and m ~= "00" and d ~= "00" then
    return y .. "-" .. m .. "-" .. d
  end
  y, m = s:match("^(%d%d%d%d)[%-%.]?(%d%d)")
  if y and m and m ~= "00" then
    return y .. "-" .. m
  end
  return s:match("(%d%d%d%d)")
end

local function openbd_cover(entry)
  local sum = type(entry.summary) == "table" and entry.summary or nil
  local url = sum and trim(sum.cover) or nil
  if url and url:match("^https://cover%.openbd%.jp/") then
    return { url = url }
  end
  local col = type(entry.onix) == "table" and type(entry.onix.CollateralDetail) == "table"
    and entry.onix.CollateralDetail.SupportingResource or nil
  if type(col) == "table" then
    for _, res in ipairs(col) do
      local rv = type(res) == "table" and type(res.ResourceVersion) == "table" and res.ResourceVersion[1]
      local link = type(rv) == "table" and trim(rv.ResourceLink)
      if link and link:match("^https://cover%.openbd%.jp/") then
        return { url = link }
      end
    end
  end
  return nil
end

local function openbd_candidate(entry)
  if type(entry) ~= "table" then return nil end
  local onix = type(entry.onix) == "table" and entry.onix or {}
  local sum = type(entry.summary) == "table" and entry.summary or {}
  local dd = type(onix.DescriptiveDetail) == "table" and onix.DescriptiveDetail or {}
  local td = type(dd.TitleDetail) == "table" and type(dd.TitleDetail.TitleElement) == "table"
    and dd.TitleDetail.TitleElement or {}

  local title = (type(td.TitleText) == "table" and trim(td.TitleText.content))
    or trim(sum.title)
  if not title then return nil end
  local subtitle = type(td.Subtitle) == "table" and trim(td.Subtitle.content) or nil

  local authors, seen_a = {}, {}
  local function push_author(name, role)
    local clean = clean_author(name)
    if clean and not seen_a[role .. "\0" .. clean] then
      seen_a[role .. "\0" .. clean] = true
      authors[#authors + 1] = { name = clean, role = role }
    end
  end
  if type(dd.Contributor) == "table" then
    for _, c in ipairs(dd.Contributor) do
      if type(c) == "table" and type(c.PersonName) == "table" then
        local role = "author"
        if type(c.ContributorRole) == "table" then
          for _, r in ipairs(c.ContributorRole) do
            if r == "B06" then role = "translator"
            elseif r == "B01" then role = "editor"
            elseif r == "A12" then role = "illustrator"
            end
          end
        end
        push_author(c.PersonName.content, role)
      end
    end
  end
  if #authors == 0 and trim(sum.author) then
    push_author(sum.author, "author")
  end

  local series
  local col = type(dd.Collection) == "table" and type(dd.Collection.TitleDetail) == "table"
    and dd.Collection.TitleDetail.TitleElement
  if type(col) == "table" then
    local elems = col[1] and col or { col }
    for _, el in ipairs(elems) do
      local st = type(el) == "table" and type(el.TitleText) == "table" and trim(el.TitleText.content)
      if st then
        local idx = el.PartNumber and tonumber(tostring(el.PartNumber):match("(%d+)")) or nil
        series = { name = st, index = idx }
        break
      end
    end
  end
  if not series and trim(sum.series) then
    series = { name = trim(sum.series) }
  end

  local description
  local cd = type(onix.CollateralDetail) == "table" and onix.CollateralDetail.TextContent
  if type(cd) == "table" then
    local best = ""
    for _, item in ipairs(cd) do
      local txt = type(item) == "table" and trim(item.Text)
      if txt and #txt > #best then best = txt end
    end
    if best ~= "" then description = best end
  end

  local pd = type(onix.PublishingDetail) == "table" and onix.PublishingDetail or {}
  local publisher = (type(pd.Imprint) == "table" and trim(pd.Imprint.ImprintName))
    or trim(sum.publisher)
  local pub_raw = type(pd.PublishingDate) == "table" and type(pd.PublishingDate[1]) == "table"
    and pd.PublishingDate[1].Date or sum.pubdate
  local published = parse_date(pub_raw)

  local language = "ja"
  if type(dd.Language) == "table" and type(dd.Language[1]) == "table" then
    local tag = trim(dd.Language[1].LanguageCode)
    if tag then language = koona.lang.tag(tag) or "ja" end
  end

  local identifiers = {}
  local isbn = isbn_digits(sum.isbn or onix.RecordReference)
  if isbn then identifiers.isbn = { isbn } end

  return {
    kind = "edition",
    title = title,
    subtitle = subtitle,
    language = language,
    authors = authors,
    publisher = publisher,
    published = published,
    series = series,
    description = description,
    identifiers = identifiers,
    cover = openbd_cover(entry),
  }
end

local function parse_ndl_rss(xml_text)
  local ok, root = pcall(koona.xml.parse, xml_text)
  if not ok or type(root) ~= "table" then return nil, "not_understood" end
  local items = {}
  local function find_items(node)
    if type(node) ~= "table" then return end
    if node.name == "item" then
      items[#items + 1] = node
      return
    end
    for _, c in ipairs(node) do find_items(c) end
  end
  find_items(root)

  local rows = {}
  for _, item in ipairs(items) do
    local title, creator, publisher, published, series_name, link
    local isbns, tags, desc_parts = {}, {}, {}
    local seen_isbn, seen_tag = {}, {}
    for _, child in ipairs(item) do
      local t = trim(child.text)
      if t then
        if child.name == "title" then
          title = title or t
        elseif child.name == "link" then
          link = link or t
        elseif child.name == "creator" and not creator then
          creator = t
        elseif child.name == "author" and not creator then
          creator = t
        elseif child.name == "publisher" and not publisher then
          publisher = t
        elseif child.name == "issued" or child.name == "date" then
          published = published or parse_date(t)
        elseif child.name == "seriesTitle" then
          series_name = series_name or t
        elseif child.name == "subject" and not seen_tag[t] and #tags < 10 then
          seen_tag[t] = true
          tags[#tags + 1] = t
        elseif child.name == "description" and child.ns and child.ns ~= "" then
          desc_parts[#desc_parts + 1] = t
        elseif child.name == "identifier" then
          local d = isbn_digits(t)
          if d and not seen_isbn[d] then
            seen_isbn[d] = true
            isbns[#isbns + 1] = d
          end
        end
      end
    end
    if title then
      table.sort(isbns, function(a, b) return #a > #b end)
      local authors = {}
      if creator then
        local c = clean_author(creator)
        if c then authors[1] = { name = c, role = "author" } end
      end
      local identifiers = {}
      if #isbns > 0 then identifiers.isbn = isbns end
      local ndl_id = link and link:match("/books/([%w%-]+)") or nil
      if ndl_id then identifiers.ndl = { ndl_id } end
      local page = (link and link:match("^https://ndlsearch%.ndl%.go%.jp/")) and link or nil
      rows[#rows + 1] = {
        kind = "edition",
        title = title,
        language = "ja",
        authors = authors,
        publisher = publisher,
        published = published,
        series = series_name and { name = series_name } or nil,
        description = #desc_parts > 0 and table.concat(desc_parts, "\n") or nil,
        tags = #tags > 0 and tags or nil,
        identifiers = identifiers,
        page = page,
      }
    end
  end
  return rows
end

local function fetch_openbd_batch(isbn_list)
  if #isbn_list == 0 then return {} end
  local r = koona.http.request{ url = OPENBD_GET .. table.concat(isbn_list, ","), timeout = 20 }
  if r.status ~= 200 then return {}, (r.status == 0 and (r.error or "unreachable") or "refused") end
  local ok, arr = pcall(koona.json.decode, r.body)
  if not ok or type(arr) ~= "table" then return nil, "not_understood" end
  local by_isbn = {}
  -- openBD returns positional JSON `null` for missing ISBNs (becoming `nil` holes in Lua), so
  -- iterate with `pairs` rather than `ipairs` to avoid stopping at the first missing entry.
  for _, entry in pairs(arr) do
    local c = openbd_candidate(entry)
    if c and c.identifiers.isbn and c.identifiers.isbn[1] then
      by_isbn[c.identifiers.isbn[1]] = c
    end
  end
  return by_isbn
end

local function merge_ndl_into_openbd(bd, ndl)
  if not bd then return ndl end
  if not ndl then return bd end
  if not bd.publisher then bd.publisher = ndl.publisher end
  if not bd.published then bd.published = ndl.published end
  if not bd.series then bd.series = ndl.series end
  if not bd.description then bd.description = ndl.description end
  if not bd.tags then bd.tags = ndl.tags end
  if not bd.page then bd.page = ndl.page end
  if ndl.identifiers and ndl.identifiers.ndl then
    bd.identifiers.ndl = ndl.identifiers.ndl
  end
  return bd
end

local function lookup_all(query)
  local isbns = type(query.isbns) == "table" and #query.isbns > 0 and query.isbns
    or (query.identifiers and query.identifiers.isbn) or {}
  if #isbns > 0 then
    local bd_url = OPENBD_GET .. table.concat(isbns, ",", 1, math.min(#isbns, 10))
    local ndl_url = NDL_OPENSEARCH .. "?isbn=" .. koona.url.encode(isbns[1]) .. "&cnt=5"
    local replies = koona.http.all({
      { url = bd_url, timeout = 20 },
      { url = ndl_url, timeout = 20 },
    })
    local bd_map, bd_err = {}, nil
    if replies[1].status == 200 then
      local ok, arr = pcall(koona.json.decode, replies[1].body)
      if ok and type(arr) == "table" then
        for _, entry in pairs(arr) do
          local c = openbd_candidate(entry)
          if c and c.identifiers.isbn and c.identifiers.isbn[1] then
            bd_map[c.identifiers.isbn[1]] = c
          end
        end
      else
        bd_err = "not_understood"
      end
    elseif replies[1].status == 0 then
      bd_err = replies[1].error or "unreachable"
    elseif replies[1].status == 429 or replies[1].status == 503 then
      bd_err = "limited"
    elseif replies[1].status ~= 404 then
      bd_err = "refused"
    end
    local ndl_rows, ndl_err = {}, nil
    if replies[2].status == 200 then
      ndl_rows, ndl_err = parse_ndl_rss(replies[2].body)
      ndl_rows = ndl_rows or {}
    elseif replies[2].status == 0 then
      ndl_err = replies[2].error or "unreachable"
    elseif replies[2].status == 429 or replies[2].status == 503 then
      ndl_err = "limited"
    elseif replies[2].status ~= 404 then
      ndl_err = "refused"
    end

    local out, used_bd = {}, {}
    for _, ndl in ipairs(ndl_rows) do
      local key = ndl.identifiers.isbn and ndl.identifiers.isbn[1]
      local bd = key and bd_map[key] or nil
      if bd and key then used_bd[key] = true end
      out[#out + 1] = merge_ndl_into_openbd(bd, ndl)
    end
    for _, isbn in ipairs(isbns) do
      local bd = bd_map[isbn]
      if bd and not used_bd[isbn] then
        used_bd[isbn] = true
        out[#out + 1] = bd
      end
    end
    -- Append any remaining openBD entries (e.g. ISBN-10 queries returned under ISBN-13 keys).
    for key, bd in pairs(bd_map) do
      if not used_bd[key] then
        used_bd[key] = true
        out[#out + 1] = bd
      end
    end
    if #out > 0 then return out end
    if (bd_err or ndl_err) and query.title == "" then
      return nil, bd_err or ndl_err
    end
  end

  local title = trim(query.title or "")
  if not title then return {} end
  local author = query.authors and query.authors[1] and trim(query.authors[1]) or nil
  local url = NDL_OPENSEARCH .. "?title=" .. koona.url.encode(title) .. "&cnt=10"
  if author then url = url .. "&creator=" .. koona.url.encode(author) end
  local r = koona.http.request{ url = url, timeout = 20 }
  if r.status ~= 200 then
    if r.status == 0 then return nil, r.error or "unreachable" end
    if r.status == 404 then return nil, "not_found" end
    if r.status == 429 or r.status == 503 then return nil, "limited" end
    return nil, "refused"
  end
  local ndl_rows, err = parse_ndl_rss(r.body)
  if not ndl_rows then return nil, err end
  local enrich_isbns, seen = {}, {}
  for _, row in ipairs(ndl_rows) do
    local isbn = row.identifiers and row.identifiers.isbn and row.identifiers.isbn[1]
    if isbn and not seen[isbn] and #enrich_isbns < 10 then
      seen[isbn] = true
      enrich_isbns[#enrich_isbns + 1] = isbn
    end
  end
  local bd_map = fetch_openbd_batch(enrich_isbns) or {}
  for i, row in ipairs(ndl_rows) do
    local isbn = row.identifiers and row.identifiers.isbn and row.identifiers.isbn[1]
    if isbn and bd_map[isbn] then
      ndl_rows[i] = merge_ndl_into_openbd(bd_map[isbn], row)
    end
  end
  return ndl_rows
end

local m = {}

function m.search(ctx, query)
  local rows, err = lookup_all(query)
  if not rows then return { error = err } end
  local out = {}
  for i = 1, math.min(#rows, 10) do out[i] = rows[i] end
  return { rows = out }
end

function m.covers(ctx, query)
  local rows, err = lookup_all(query)
  if not rows then return { error = err } end
  local out, seen = {}, {}
  for _, row in ipairs(rows) do
    if row.cover and not seen[row.cover.url] then
      seen[row.cover.url] = true
      out[#out + 1] = row.cover
      if #out == 20 then break end
    end
  end
  return { rows = out }
end

return m
