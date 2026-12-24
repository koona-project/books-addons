# Shanling Q2

Sends books from Koona Books to a Shanling Q2, a music player that becomes an e-reader with the
[Q2 Pod](https://github.com/DiamondBond/q2-pod) firmware and the
[Books](https://github.com/lampsonlnguyen/q2-books) app.

## By cable or memory card

Connect the Q2 over USB, or put its memory card into your computer. It shows up under Devices by
itself: Koona Books knows it by the `.q2` folder Q2 Pod keeps on the card, or on older firmware by
`.books` and `Books`. Books go into `Books`, in a folder named after the author. Eject the card
before you unplug the cable.

## Over Wi-Fi

1. On the Q2, open System settings → Network Services → Wi-Fi File Transfer.
2. In Koona Books: Devices, +, Shanling Q2. Type the address the Q2 shows without `:8888`, for
   example `192.168.1.30`. The Q2 accepts books only at an address in numbers.
3. Keep the USB cable unplugged while books are sent: the Q2 stops an upload when a computer takes
   the card.

Books go straight into the folder you name, `/Books` unless you change it. The Books app looks only in
`Books` and the folders in it. A book of yours with the same name stays as it is, and the new one goes
beside it (`Dune (2).epub`). In a folder with so many files that the Q2 cannot list it in time, a book
whose name is taken is not sent; the others are.

## Formats

EPUB, MOBI and TXT go as they are. A book that has only an FB2 file is converted to EPUB by Koona
Books first. The Books app opens older MOBI files without DRM; it does not open files that hold only
the newer KF8 format, or files with HUFF/CDIC compression.

## What it may do

It may reach one device on your network, at the address you give, on port 8888. It has no access to
the internet, to other devices, or to any file on your computer: Koona Books hands the Q2 each book
itself. Wi-Fi File Transfer has no password and no encryption, so open it only on a network you trust.

## Needs

A Shanling Q2 with Q2 Pod and the Books app, installed on the Q2 from Library → App Store.
