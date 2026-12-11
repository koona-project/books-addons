-- Bibliothèque nationale de France (BnF) SRU metadata add-on (UNIMARC-XML).
local SRU = "https://catalogue.bnf.fr/api/SRU"

local function trim(s)
  if type(s) ~= "string" then return nil end
  s = s:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  if s == "" then return nil end
  return s
end

local function clean_subfield(s)
  s = trim(s)
  if not s then return nil end
  s = s:gsub("%s*[/:;=,]+$", "")
  return trim(s)
end

local function sru_url(cql)
  return SRU
    .. "?version=1.2&operation=searchRetrieve&recordSchema=unimarcxchange&maximumRecords=10&query="
    .. koona.url.encode(cql)
end

local function quote_cql(s)
  return '"' .. s:gsub('[\\"*?^]', " ") .. '"'
end

local function walk_records(node, out)
  if type(node) ~= "table" then return end
  if node.name == "record" and (not node.ns or node.ns:find("marcxchange", 1, true)) then
    out[#out + 1] = node
    return
  end
  for _, child in ipairs(node) do
    walk_records(child, out)
  end
end

local function subfields(datafield)
  local by_code = {}
  for _, sub in ipairs(datafield) do
    if sub.name == "subfield" and sub.attrs and sub.attrs.code then
      local code = sub.attrs.code
      local val = trim(sub.text)
      if val then
        if not by_code[code] then by_code[code] = {} end
        by_code[code][#by_code[code] + 1] = val
      end
    end
  end
  return by_code
end

local function first(map, code)
  local list = map[code]
  return list and list[1] or nil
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

local function parse_year(raw)
  local s = trim(raw)
  if not s then return nil end
  return s:match("(%d%d%d%d)")
end

local function parse_series_index(raw)
  local s = trim(raw)
  if not s then return nil end
  local num = s:match("(%d+%.?%d*)")
  return num and tonumber(num) or nil
end

local function person_role(tag, sf)
  local rel = first(sf, "4")
  if rel == "730" then return "translator" end
  if rel == "340" or rel == "651" then return "editor" end
  if rel == "440" then return "illustrator" end
  if rel == "070" or rel == nil or rel == "" then return "author" end
  if tag == "702" then return nil end
  return "author"
end

local function parse_record(rec)
  local ark = rec.attrs and trim(rec.attrs.id)
  local page
  local title, subtitle, publisher, published, language, description, series
  local authors, seen_authors = {}, {}
  local isbns, seen_isbns = {}, {}
  local tags, seen_tags = {}, {}

  local function add_isbn(raw)
    local d = isbn_digits(raw)
    if d and not seen_isbns[d] then
      seen_isbns[d] = true
      isbns[#isbns + 1] = d
    end
  end

  local function add_person(sf, role)
    if not role then return end
    local fam = clean_subfield(first(sf, "a"))
    local giv = clean_subfield(first(sf, "b"))
    local name = (fam and giv) and (giv .. " " .. fam) or fam or giv
    if not name then return end
    local key = role .. "\0" .. name
    if not seen_authors[key] then
      seen_authors[key] = true
      authors[#authors + 1] = { name = name, role = role }
    end
  end

  for _, field in ipairs(rec) do
    local tag = field.attrs and field.attrs.tag
    if field.name == "controlfield" and tag == "003" then
      local url = trim(field.text)
      if url and url:match("^https?://catalogue%.bnf%.fr/") then
        page = url:gsub("^http://", "https://")
      end
    elseif field.name == "datafield" and tag then
      local sf = subfields(field)
      if tag == "010" or tag == "073" then
        add_isbn(first(sf, "a"))
      elseif tag == "101" and not language then
        local code = first(sf, "a")
        if code then language = koona.lang.tag(code) end
      elseif tag == "200" and not title then
        title = clean_subfield(first(sf, "a"))
        subtitle = clean_subfield(first(sf, "e"))
      elseif (tag == "210" or tag == "214") then
        if not publisher then publisher = clean_subfield(first(sf, "c")) end
        if not published then published = parse_year(first(sf, "d")) end
      elseif (tag == "225" or tag == "410") and not series then
        local s_name = clean_subfield(first(sf, "a") or first(sf, "t"))
        if s_name then
          series = { name = s_name, index = parse_series_index(first(sf, "v")) }
        end
      elseif tag == "330" and not description then
        description = trim(first(sf, "a"))
      elseif (tag == "606" or tag == "608") and #tags < 12 then
        local t = clean_subfield(first(sf, "a"))
        if t and not seen_tags[t] then
          seen_tags[t] = true
          tags[#tags + 1] = t
        end
      elseif tag == "700" or tag == "701" or tag == "702" then
        add_person(sf, person_role(tag, sf))
      end
    end
  end

  if not title then return nil end
  table.sort(isbns, function(a, b) return #a > #b end)
  local identifiers = {}
  if #isbns > 0 then identifiers.isbn = isbns end
  local ark_id = ark and ark:match("(cb%w+)$")
  if ark_id then identifiers.bnf = { ark_id } end
  if not page and ark_id then
    page = "https://catalogue.bnf.fr/ark:/12148/" .. ark_id
  end
  return {
    kind = "edition",
    title = title,
    subtitle = subtitle,
    language = language or "fr",
    authors = authors,
    publisher = publisher,
    published = published,
    series = series,
    description = description,
    tags = #tags > 0 and tags or nil,
    identifiers = identifiers,
    page = page,
  }
end

local function parse_sru_reply(r)
  if r.status == 200 then
    local ok, root = pcall(koona.xml.parse, r.body)
    if not ok or type(root) ~= "table" then return nil, "not_understood" end
    local records, out = {}, {}
    walk_records(root, records)
    for _, rec in ipairs(records) do
      local c = parse_record(rec)
      if c then out[#out + 1] = c end
    end
    return out
  end
  if r.status == 0 then return nil, r.error or "unreachable" end
  if r.status == 404 then return nil, "not_found" end
  if r.status == 429 or r.status == 503 then return nil, "limited" end
  return nil, "refused"
end

local function ask_cql(cql)
  return parse_sru_reply(koona.http.request{ url = sru_url(cql), timeout = 20 })
end

local bnf = {}

function bnf.search(ctx, query)
  local isbns = type(query.isbns) == "table" and #query.isbns > 0 and query.isbns
    or (query.identifiers and query.identifiers.isbn) or {}
  if #isbns > 0 then
    local reqs = {}
    for i = 1, math.min(#isbns, 4) do
      reqs[i] = { url = sru_url("bib.isbn any " .. quote_cql(isbns[i])), timeout = 20 }
    end
    local replies = #reqs == 1 and { koona.http.request(reqs[1]) } or koona.http.all(reqs)
    local rows, seen, err = {}, {}, nil
    for _, r in ipairs(replies) do
      local parsed, e = parse_sru_reply(r)
      if parsed then
        for _, c in ipairs(parsed) do
          local key = c.page or c.title
          if not seen[key] then
            seen[key] = true
            rows[#rows + 1] = c
            if #rows == 10 then return { rows = rows } end
          end
        end
      else
        err = err or e
      end
    end
    if #rows > 0 then return { rows = rows } end
    local any_rows, any_err = ask_cql("bib.anywhere any " .. quote_cql(isbns[1]))
    if any_rows and #any_rows > 0 then return { rows = any_rows } end
    if (err or any_err) and query.title == "" then return { error = err or any_err } end
  end

  local title = trim(query.title or "")
  if not title then return { rows = {} } end
  local author = query.authors and query.authors[1] and trim(query.authors[1]) or ""
  local cql = author ~= ""
    and ("bib.title any " .. quote_cql(title) .. " and bib.author any " .. quote_cql(author))
    or ("bib.title any " .. quote_cql(title))
  local rows, err = ask_cql(cql)
  if rows and #rows > 0 then return { rows = rows } end
  if author ~= "" then
    rows, err = ask_cql("bib.title any " .. quote_cql(title))
    if rows and #rows > 0 then return { rows = rows } end
  end
  if not rows then return { error = err } end
  return { rows = rows }
end

return bnf
