-- Minimal MARC21-XML reader for SRU searchRetrieve responses.
local M = {}

local function trim(s)
  if type(s) ~= "string" then return nil end
  s = s:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  if s == "" then return nil end
  return s
end

-- Strips trailing ISBD punctuation (" /", " :", " ;", ",") used in MARC display subfields.
local function clean_subfield(s)
  s = trim(s)
  if not s then return nil end
  s = s:gsub("%s*[/:;=,]+$", "")
  s = trim(s)
  return s
end

local function walk_records(node, out)
  if type(node) ~= "table" then return end
  if node.name == "record" and (not node.ns or node.ns:find("MARC21", 1, true) or node.ns:find("marcxchange", 1, true)) then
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

local function relator_role(map)
  local rel = (first(map, "4") or ""):lower()
  local raw_term = first(map, "e") or ""
  local term = (koona.text and koona.text.fold and koona.text.fold(raw_term)) or raw_term:lower()
  if rel == "trl" or term:find("ubersetz", 1, true) or term:find("bersetz", 1, true) or term:find("translat", 1, true) then
    return "translator"
  end
  if rel == "edt" or term:find("herausgeb", 1, true) or term:find("editor", 1, true) then
    return "editor"
  end
  if rel == "ill" or term:find("illustr", 1, true) then
    return "illustrator"
  end
  if rel ~= "" and rel ~= "aut" and rel ~= "cre" then
    return nil
  end
  return "author"
end

-- Normalizes "Nachname, Vorname" into "Vorname Nachname" when it looks like a single inverted name.
local function display_person(raw)
  raw = clean_subfield(raw)
  if not raw then return nil end
  -- Strip MARC non-filing or role/date suffixes only if preceded by comma-separated birth/death years.
  local stripped = raw:gsub(",%s*%d%d%d%d%-?%d*%s*$", "")
  local last, rest = stripped:match("^([^,]+),%s*(.+)$")
  if last and rest and not rest:find(",", 1, true) then
    return trim(rest .. " " .. last)
  end
  return trim(stripped)
end

local function isbn_digits(raw)
  local s = trim(raw)
  if not s then return nil end
  -- Strip pre-RDA MARC21 020 $a qualifiers like "(Festeinband)" or ": EUR 12.00".
  local head = s:match("^([^(:]+)") or s
  local clean = head:gsub("[%-%s]", ""):upper()
  if clean:match("^%d%d%d%d%d%d%d%d%d%d%d%d%d$") or clean:match("^%d%d%d%d%d%d%d%d%d[%dX]$") then
    return clean
  end
  if koona.text and koona.text.isbns then
    local found = koona.text.isbns(s)
    if type(found) == "table" and found[1] then
      return found[1]
    end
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

function M.parse_record(rec)
  local id_001, lang_008
  local title, subtitle, publisher, published, language, description
  local series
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

  local function add_person(raw_name, role)
    if not role then return end
    local name = display_person(raw_name)
    if not name then return end
    local key = role .. "\0" .. name
    if not seen_authors[key] then
      seen_authors[key] = true
      authors[#authors + 1] = { name = name, role = role }
    end
  end

  for _, field in ipairs(rec) do
    local tag = field.attrs and field.attrs.tag
    if field.name == "controlfield" and tag == "001" then
      id_001 = trim(field.text)
    elseif field.name == "controlfield" and tag == "008" and type(field.text) == "string" and #field.text >= 38 then
      local code = trim(field.text:sub(36, 38))
      if code and code ~= "und" and code ~= "zxx" then
        lang_008 = koona.lang.tag(code)
      end
    elseif field.name == "datafield" and tag then
      local sf = subfields(field)
      if tag == "020" then
        add_isbn(first(sf, "a"))
        add_isbn(first(sf, "9"))
      elseif tag == "041" and not language then
        local code = first(sf, "a")
        if code then language = koona.lang.tag(code) end
      elseif tag == "100" then
        add_person(first(sf, "a"), "author")
      elseif tag == "700" then
        add_person(first(sf, "a"), relator_role(sf))
      elseif tag == "245" and not title then
        title = clean_subfield(first(sf, "a"))
        subtitle = clean_subfield(first(sf, "b"))
      elseif (tag == "260" or tag == "264") then
        if not publisher then publisher = clean_subfield(first(sf, "b")) end
        if not published then published = parse_year(first(sf, "c")) end
      elseif (tag == "490" or tag == "830") and not series then
        local s_name = clean_subfield(first(sf, "a"))
        if s_name then
          series = { name = s_name, index = parse_series_index(first(sf, "v")) }
        end
      elseif tag == "520" and not description then
        description = trim(first(sf, "a"))
      elseif (tag == "650" or tag == "655") and #tags < 12 then
        local t = clean_subfield(first(sf, "a"))
        if t and not seen_tags[t] then
          seen_tags[t] = true
          tags[#tags + 1] = t
        end
      end
    end
  end

  if not title then return nil end
  table.sort(isbns, function(a, b) return #a > #b end)
  return {
    id = id_001,
    title = title,
    subtitle = subtitle,
    language = language or lang_008,
    authors = authors,
    publisher = publisher,
    published = published,
    series = series,
    description = description,
    tags = tags,
    isbns = isbns,
  }
end

function M.parse_response(xml_text)
  local ok, root = pcall(koona.xml.parse, xml_text)
  if not ok or type(root) ~= "table" then return nil, "not_understood" end
  local records = {}
  walk_records(root, records)
  local out = {}
  for _, rec in ipairs(records) do
    local parsed = M.parse_record(rec)
    if parsed then out[#out + 1] = parsed end
  end
  return out
end

return M
