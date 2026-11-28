-- Goodreads: import CSV and GDPR review.json, export Goodreads CSV, and open books on Goodreads.

local M = {}

local function trim(s)
  if type(s) ~= "string" then
    return ""
  end
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function unguarded(cell)
  if type(cell) == "string" and cell:match("^'[=+%-@\t\r]") then
    return cell:sub(2)
  end
  return cell
end

local function strip_isbn(raw)
  local s = trim(unguarded(raw))
  if s == "" then
    return ""
  end
  -- Goodreads wraps ISBNs in Excel formula form: ="0441172717", =""0441172717"", or '="0441172717"
  s = s:gsub('^=*"*', ""):gsub('"*$', "")
  s = s:gsub("[%s%-]", ""):upper()
  if #s == 10 and s:match("^%d%d%d%d%d%d%d%d%d[%dX]$") then
    return s
  end
  if #s == 13 and s:match("^%d%d%d%d%d%d%d%d%d%d%d%d%d$") then
    return s
  end
  return ""
end

local function truncate_utf8(s, max_chars)
  local n = utf8.len(s)
  if not n or n <= max_chars then
    return s
  end
  local stop = utf8.offset(s, max_chars + 1)
  if stop then
    return s:sub(1, stop - 1)
  end
  return s
end

local DATE_PATTERNS = {
  "yyyy/M/d",
  "yyyy/M",
  "yyyy-MM",
  "yyyy",
  "MMM d, yyyy",
  "MMMM d, yyyy",
  "MMM d yyyy",
  "MMMM d yyyy",
}

local function parse_date(raw)
  local s = trim(raw)
  if s == "" then
    return nil
  end
  -- ISO or slash date, optionally followed by a time separated by T, t, or space.
  if #s >= 10 then
    local next_ch = #s == 10 and "" or s:sub(11, 11)
    if next_ch == "" or next_ch == "T" or next_ch == "t" or next_ch == " " then
      local head = s:sub(1, 10)
      local iso = koona.date.parse(head, "yyyy-MM-dd") or koona.date.parse(head, "yyyy/MM/dd")
      if iso then
        return iso
      end
    end
  end
  for i = 1, #DATE_PATTERNS do
    local iso = koona.date.parse(s, DATE_PATTERNS[i])
    if iso then
      return iso
    end
  end
  -- Goodreads GDPR / Ruby style: "Mon Jan 15 00:00:00 -0800 2024" or "Mon Jan 15 00:00:00 UTC 2024"
  local mon, day, year = s:match("^%a+%s+(%a+)%s+(%d%d?)%s+%d%d:%d%d:%d%d%s+[+-]%d%d%d%d%s+(%d%d%d%d)$")
  if not mon then
    mon, day, year = s:match("^%a+%s+(%a+)%s+(%d%d?)%s+%d%d:%d%d:%d%d%s+%a+%s+(%d%d%d%d)$")
  end
  if mon and day and year then
    local text = mon .. " " .. day .. " " .. year
    return koona.date.parse(text, "MMM d yyyy") or koona.date.parse(text, "MMMM d yyyy")
  end
  return nil
end

local EXCLUSIVE_SHELVES = {
  ["read"] = "finished",
  ["currently-reading"] = "reading",
  ["to-read"] = "unread",
  ["dnf"] = "set_aside",
  ["abandoned"] = "set_aside",
  ["did-not-finish"] = "set_aside",
}

local function map_status(raw)
  local key = trim(raw):lower()
  if key == "" then
    return nil
  end
  return EXCLUSIVE_SHELVES[key]
end

local function apply_rating_and_favorite(set, raw_rating, settings)
  local n = tonumber(raw_rating)
  if not n or not (n >= 1 and n <= 5) then
    return
  end
  local stars = math.floor(n + 0.5)
  if settings.import_ratings ~= false then
    set.rating = stars * 2
  end
  local fav = settings.favorite_from or "four_plus"
  if fav == "four_plus" and stars >= 4 then
    set.favorite = true
  elseif fav == "five_only" and stars >= 5 then
    set.favorite = true
  end
end

local function split_comma(raw)
  local out = {}
  local seen = {}
  if type(raw) ~= "string" then
    return out
  end
  for part in raw:gmatch("[^,]+") do
    local item = trim(part)
    if item ~= "" and not seen[item] then
      seen[item] = true
      out[#out + 1] = item
    end
  end
  return out
end

local function csv_columns(text)
  local ok, rows, names = pcall(koona.csv.decode, text, { lenient = true })
  if not ok and tostring(rows):find("too_large", 1, true) then
    return nil, "too_large"
  end
  local plain = not ok
  if plain then
    ok, rows = pcall(koona.csv.decode, text, { header = false, lenient = true })
    if not ok then
      return nil, tostring(rows):find("too_large", 1, true) and "too_large" or "not_a_list"
    end
    names = table.remove(rows, 1) or {}
  end
  if type(rows) ~= "table" or type(names) ~= "table" then
    return nil, "not_a_list"
  end
  local at = {}
  for i, raw_name in ipairs(names) do
    local name = trim(raw_name)
    if name ~= "" then
      local key = name:lower()
      if not at[key] then
        at[key] = plain and i or raw_name
      end
    end
  end
  if not at["title"] then
    return nil, "not_a_list"
  end
  if not (at["exclusive shelf"] or at["bookshelves"] or at["my rating"] or at["book id"] or at["date read"]) then
    return nil, "not_a_list"
  end
  return rows, at
end

local function read_csv(ctx, file)
  local rows, at = csv_columns(file.text)
  if not rows then
    return { error = at }
  end

  local function cell(r, key)
    return unguarded(at[key] and r[at[key]])
  end

  local settings = ctx.settings or {}
  local shelves_as = settings.shelves_as or "collections"
  local out = {}

  for i = 1, #rows do
    local r = rows[i]
    local title = trim(cell(r, "title"))
    local authors = {}
    local main_author = trim(cell(r, "author"))
    if main_author ~= "" then
      authors[#authors + 1] = main_author
    end
    for _, extra in ipairs(split_comma(cell(r, "additional authors"))) do
      if extra ~= main_author then
        authors[#authors + 1] = extra
      end
    end

    local isbns = {}
    local isbn13 = strip_isbn(cell(r, "isbn13"))
    if isbn13 ~= "" then
      isbns[#isbns + 1] = isbn13
    end
    local isbn10 = strip_isbn(cell(r, "isbn"))
    if isbn10 ~= "" and isbn10 ~= isbn13 then
      isbns[#isbns + 1] = isbn10
    end

    local book_id = trim(cell(r, "book id"))
    if not book_id:match("^%d+$") then
      book_id = ""
    end

    local match_ids = {}
    if #isbns > 0 then
      match_ids.isbn = isbns
    end
    if book_id ~= "" then
      match_ids.goodreads = { book_id }
    end

    local find = {}
    if next(match_ids) ~= nil then
      find.identifiers = match_ids
    end
    if title ~= "" then
      find.title = title
    end
    if #authors > 0 then
      find.authors = authors
    end

    local set = {}
    local excl = trim(cell(r, "exclusive shelf")):lower()
    local status = map_status(excl)
    if status then
      set.status = status
    end

    local finished = parse_date(cell(r, "date read"))
    if finished then
      set.finished_at = finished
    end

    apply_rating_and_favorite(set, cell(r, "my rating"), settings)

    if shelves_as ~= "ignore" then
      local custom = {}
      local seen = {}
      for _, shelf in ipairs(split_comma(cell(r, "bookshelves"))) do
        local low = shelf:lower()
        if not EXCLUSIVE_SHELVES[low] and not (status ~= nil and low == excl) and not seen[low] then
          seen[low] = true
          custom[#custom + 1] = shelf
        end
      end
      if #custom > 0 then
        if shelves_as == "tags" then
          set.tags = custom
        else
          set.collections = custom
        end
      end
    end

    if book_id ~= "" then
      set.identifiers = { goodreads = { book_id } }
    end

    if next(set) ~= nil and (find.title ~= nil or find.identifiers ~= nil) then
      out[#out + 1] = { match = find, set = set }
    end
  end

  return { rows = out }
end

local function as_list(t)
  if type(t) ~= "table" then
    return nil
  end
  local max_i = 0
  for k in pairs(t) do
    if type(k) ~= "number" or k < 1 or k % 1 ~= 0 then
      return nil
    end
    if k > max_i then
      max_i = k
    end
  end
  return max_i
end

local function read_gdpr_reviews(ctx, file)
  local ok, decoded = pcall(koona.json.decode, file.text)
  if not ok then
    local msg = tostring(decoded)
    if msg:find("text_too_long", 1, true)
      or msg:find("too_many_values", 1, true)
      or msg:find("too_much_text", 1, true)
    then
      return { error = "too_large" }
    end
    return { error = "not_a_list" }
  end
  if type(decoded) ~= "table" then
    return { error = "not_a_list" }
  end

  local list = nil
  local max_i = as_list(decoded)
  if max_i ~= nil then
    list = decoded
  elseif type(decoded.reviews) == "table" then
    max_i = as_list(decoded.reviews)
    if max_i ~= nil then
      list = decoded.reviews
    end
  end
  if not list then
    return { error = "not_a_list" }
  end

  local settings = ctx.settings or {}
  local out = {}

  for i = 1, max_i do
    local item = list[i]
    if type(item) == "table" then
      local title = ""
      if type(item.book) == "string" then
        title = trim(item.book)
      elseif type(item.book) == "table" and type(item.book.title) == "string" then
        title = trim(item.book.title)
      elseif type(item.title) == "string" then
        title = trim(item.title)
      end

      if title ~= "" then
        local find = { title = title }
        if type(item.author) == "string" and trim(item.author) ~= "" then
          find.authors = { trim(item.author) }
        elseif type(item.authors) == "table" then
          local authors_max = as_list(item.authors) or 0
          local authors = {}
          for j = 1, authors_max do
            local a = item.authors[j]
            if type(a) == "string" and trim(a) ~= "" then
              authors[#authors + 1] = trim(a)
            end
          end
          if #authors > 0 then
            find.authors = authors
          end
        end

        local set = {}
        local status = map_status(item.read_status)
          or map_status(item.exclusive_shelf)
          or map_status(item.shelf)
        if not status and type(item.shelves) == "table" then
          local shelves_max = as_list(item.shelves) or 0
          for j = 1, shelves_max do
            local sh = item.shelves[j]
            if type(sh) == "string" then
              status = map_status(sh)
              if status then
                break
              end
            end
          end
        end
        if status then
          set.status = status
        end

        local finished = parse_date(item.read_at)
        if finished then
          set.finished_at = finished
        end
        local started = parse_date(item.started_at)
        if started then
          set.started_at = started
        end

        apply_rating_and_favorite(set, item.rating, settings)

        if next(set) ~= nil then
          out[#out + 1] = { match = find, set = set }
        end
      end
    end
  end

  return { rows = out }
end

function M.read(ctx, file)
  if ctx.id == "gdpr_reviews" then
    return read_gdpr_reviews(ctx, file)
  end
  return read_csv(ctx, file)
end

local EXPORT_HEADER = {
  "Book Id",
  "Title",
  "Author",
  "Author l-f",
  "Additional Authors",
  "ISBN",
  "ISBN13",
  "My Rating",
  "Publisher",
  "Year Published",
  "Original Publication Year",
  "Date Read",
  "Date Added",
  "Bookshelves",
  "Exclusive Shelf",
}

local STATUS_TO_SHELF = {
  finished = "read",
  reading = "currently-reading",
  unread = "to-read",
  set_aside = "dnf",
}

local function format_gr_date(iso)
  if type(iso) ~= "string" or iso == "" then
    return ""
  end
  return koona.date.format(iso, "yyyy/MM/dd")
    or koona.date.format(iso, "yyyy/MM")
    or koona.date.format(iso, "yyyy")
    or ""
end

local function year_of(published)
  if type(published) ~= "string" then
    return ""
  end
  return published:match("^(%d%d%d%d)") or ""
end

function M.write(ctx, books)
  local rows = {}
  for i = 1, #books do
    local b = books[i]
    local authors = b.authors or {}
    local first_name = ""
    local first_sort = ""
    local additional = {}
    for j = 1, #authors do
      local a = authors[j]
      if j == 1 then
        first_name = a.name or ""
        first_sort = a.sort or first_name
      elseif a.name and a.name ~= "" then
        additional[#additional + 1] = a.name
      end
    end

    local ids = b.identifiers or {}
    local gr_id = (ids.goodreads and ids.goodreads[1]) or ""
    local isbn10 = ""
    local isbn13 = ""
    if ids.isbn then
      for _, val in ipairs(ids.isbn) do
        local clean = strip_isbn(val)
        if #clean == 13 and isbn13 == "" then
          isbn13 = clean
        elseif #clean == 10 and isbn10 == "" then
          isbn10 = clean
        end
      end
    end

    local rating = 0
    if type(b.rating) == "number" and b.rating >= 1 and b.rating <= 10 then
      rating = math.floor((b.rating + 1) / 2)
    end

    local shelves = {}
    local seen = {}
    local function add_shelf(name)
      if type(name) == "string" and name ~= "" then
        local low = name:lower()
        if not seen[low] then
          seen[low] = true
          shelves[#shelves + 1] = name
        end
      end
    end
    if b.collections then
      for _, c in ipairs(b.collections) do
        add_shelf(c)
      end
    end
    if b.tags then
      for _, t in ipairs(b.tags) do
        add_shelf(t)
      end
    end

    local excl = STATUS_TO_SHELF[b.status] or "to-read"
    local year = year_of(b.published)

    rows[#rows + 1] = {
      ["Book Id"] = gr_id,
      ["Title"] = b.title or "",
      ["Author"] = first_name,
      ["Author l-f"] = first_sort,
      ["Additional Authors"] = table.concat(additional, ", "),
      ["ISBN"] = isbn10,
      ["ISBN13"] = isbn13,
      ["My Rating"] = rating,
      ["Publisher"] = b.publisher or "",
      ["Year Published"] = year,
      ["Original Publication Year"] = "",
      ["Date Read"] = format_gr_date(b.finished_at),
      ["Date Added"] = format_gr_date(b.added_at),
      ["Bookshelves"] = table.concat(shelves, ", "),
      ["Exclusive Shelf"] = excl,
    }
  end

  local ok, text = pcall(koona.csv.encode, rows, { header = EXPORT_HEADER })
  if not ok then
    if tostring(text):find("too_large", 1, true) then
      return { error = "too_large" }
    end
    error(text)
  end
  return { text = text }
end

function M.run(ctx, books)
  local book = books[1]
  if not book then
    return { error = "missing" }
  end
  local ids = book.identifiers or {}
  if ids.goodreads and type(ids.goodreads[1]) == "string" and ids.goodreads[1]:match("^%d+$") then
    return {
      link = "https://www.goodreads.com/book/show/" .. koona.url.encode(ids.goodreads[1]),
    }
  end
  if ids.isbn and type(ids.isbn[1]) == "string" and ids.isbn[1] ~= "" then
    return {
      link = "https://www.goodreads.com/search?q=" .. koona.url.encode(ids.isbn[1]),
    }
  end
  local parts = {}
  if book.title and book.title ~= "" then
    parts[#parts + 1] = book.title
  end
  if book.authors and book.authors[1] and book.authors[1].name and book.authors[1].name ~= "" then
    parts[#parts + 1] = book.authors[1].name
  end
  if #parts == 0 then
    return { error = "missing" }
  end
  local query = truncate_utf8(table.concat(parts, " "), 150)
  return {
    link = "https://www.goodreads.com/search?q=" .. koona.url.encode(query),
  }
end

return M
