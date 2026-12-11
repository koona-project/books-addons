# What changed

## 2.0.0 — 2026-12-10

- Upgrades to API level 3 (`min_app` `2.5.0`): queries all known ISBNs in parallel with `koona.http.all`, falls back to `query.original` and `koona.text.romanize` when non-Latin primary searches return nothing, and distinguishes `edition` vs `work` results.

## 1.0.0

First version: finds a book by its ISBN or by its title and author, and gives the edition's title,
authors, publisher, year, ISBN and cover.
