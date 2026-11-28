# Goodreads

Import your Goodreads library export (`goodreads_library_export.csv`) or unpacked GDPR data request (`review.json`), export your library in Goodreads CSV format, and open any book on Goodreads.

## What it does

- **Goodreads CSV import:** reads reading status (`read`, `currently-reading`, `to-read`, `dnf`), date read, star ratings, favorites, custom bookshelves (as collections or tags), and Goodreads Book IDs.
- **Goodreads GDPR reviews import:** reads unpacked `review.json` files with reading status, dates started and read, ratings, and favorites. Field mapping (`book`, `read_status`, `read_at`, `started_at`, `shelves`, `rating`) is best-effort and has not yet been verified against a live Goodreads GDPR export archive.
- **Goodreads CSV export:** writes a Goodreads-compatible CSV of your books.
- **Find on Goodreads:** opens the book's Goodreads page by its Goodreads ID, or searches by ISBN or title and author.

## What it may do

This add-on reaches no network and holds no account. Everything runs offline on files you pick; the only thing that leaves your computer is a Goodreads link when you click **Find on Goodreads**.
