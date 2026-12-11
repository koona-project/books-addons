# OPDS catalogs

Opens a book or comic catalog from Add books, so you can browse it, search it and add its books to
your library. A catalog is a server you name: your own Calibre, Calibre-Web, Kavita, Komga or COPS
at home (or on localhost / Tailscale), or a public catalog such as Standard Ebooks or Project
Gutenberg.

## Adding a catalog

1. Add books, From a catalog.
2. Type the catalog address as its server shows it (for example `192.168.1.10:8080/opds` or
   `localhost:8083/opds`), or pick one of the public presets. If you type a server's root page, the
   add-on looks for its OPDS feed link automatically.
3. If the catalog asks for them, type your user name and password (HTTP Basic and HTTP Digest are
   both supported). Test connection checks whether the catalog answers and accepts them.

## What it does

- Reads OPDS 1.x (Atom XML + OpenSearch 1.1) and OPDS 2.0 (JSON + RFC 6570) feeds.
- Supports EPUB, FB2, FB2.ZIP, CBZ, CBR, AZW3, MOBI and PDF, plus series, publisher, year and tags.
- Tells Koona Books where a book file or cover is. Koona Books downloads it (including book files on
  public HTTPS mirrors or CDNs, without forwarding credentials), verifies the file bytes, and
  imports it.

## What it may do

It reaches the catalog address you name, and nothing else; when a catalog entry points a book file at
a public HTTPS mirror or CDN (or redirects there), Koona Books downloads that book file itself
without sending your credentials. What you search for, which pages you open and any cover images go
only to that catalog. Your user name and password for it are kept in the keychain of your computer
and are sent only to that catalog. It never sees a book file, your library or anything else on your
computer.

## What it does not do

- Buy or borrow. A book that has no free file is listed with a link to its page at the catalog.
