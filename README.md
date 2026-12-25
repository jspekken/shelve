<p align="center">
  <img src="docs/logo.png" width="128" height="128" alt="Shelve logo: four books on a shelf">
</p>

# Shelve: put .acsm ebooks on your Kobo from a Mac

Shelve is a small, open-source macOS app that puts your Adobe DRM ebooks on your e-reader. Drop an `.acsm` file on the window and Shelve downloads the book and copies it to the connected Kobo or other device. Plain `.epub` and `.pdf` files work too.

It is a simple alternative to Adobe Digital Editions for Mac. It exists because Adobe Digital Editions crashes a lot, and the other route, Calibre with plugins, is more than most people need for this one job.

**Shelve does not remove DRM.** The books stay protected, exactly as they would be with Adobe Digital Editions. Your e-reader opens them because it is authorized with the same Adobe ID.

<p align="center">
  <img src="docs/screenshot.png" width="420" alt="The Shelve window. It shows an e-reader and a USB plug, with the text: Connect your e-reader to add books">
</p>

## How it works

1. Connect your e-reader with USB.
2. Drop one or more `.acsm`, `.epub` or `.pdf` files on the window, or click "Choose files…".
3. Shelve downloads each `.acsm` book with your Adobe ID and copies all books to the e-reader.
4. Click "Eject" and disconnect.

If a download or a copy fails, click "Retry". You can cancel a running download, and you can remove a book from the list with the cross next to it.

An `.acsm` file is not a book. It is a small ticket from the shop or library that says where to download the book and under which license. Shelve hands that ticket to Adobe's content server, the same way Adobe Digital Editions does.

## More than drag and drop

All of this is optional and lives behind the links at the bottom of the window.

- **Straight from the browser.** In "Settings" you can make Shelve the app that opens `.acsm` files, and you can let it pick up new `.acsm` files from your Downloads folder. Shelve downloads the book immediately, because the link in an `.acsm` file expires. The book then waits until you connect your e-reader, also if you quit Shelve in between. Files that were already in Downloads are left alone.
- **Clean up.** Shelve can move an `.acsm` file to the Trash after its download.
- **Automatic eject.** Shelve can eject the e-reader after the last copy. It does not eject while a download runs or after a copy that failed.
- **Notifications.** Shelve can tell you when a book is ready, when it is on the e-reader, when something fails, and two days before a loan ends. The loan reminder also shows when Shelve does not run.
- **New versions.** Shelve can ask GitHub for a new version one time each day. This is off until you turn it on in "Settings".
- **Books on the e-reader.** The "Books" link shows which books Shelve copied to the connected e-reader, and the window shows the free space. You can remove a library loan from the e-reader after its end date. Shelve never removes a file that it did not copy itself. Books from Shelve 0.3.0 and earlier do not show in this list.
- **Send again.** The "Sent books" link shows the copies on your Mac. You can send a bought book again, for example to a new e-reader. A library loan needs a new `.acsm` file.
- **Library loans.** When you have borrowed books, a "Loans" link shows when each loan ends and lets you return a book early. Shelve only knows the loans that it downloaded itself.
- **Authorize a new e-reader.** If the connected e-reader has no Adobe authorization and shows its `.adobe-digital-editions` folder, Shelve offers to authorize it for your Adobe ID. It never replaces an authorization that is already on the device. This is experimental: it is built after the same function in the [ACSM plugin for Calibre](https://github.com/Leseratte10/acsm-calibre-plugin), and it has not been tested against a real device yet.

## Supported devices

| Device | Status | Book folder | Adobe ID check |
| --- | --- | --- | --- |
| Kobo | Supported | Top folder | Yes |
| Tolino Shine 5, Shine Color, Vision Color | Untested. These run Kobo software, so Shelve shows them as Kobo. | Top folder | Yes |
| Tolino Shine 1 to 3, Vision 1 to 5, Epos 1 and 2 | Untested | `Books` | No |
| Sony Reader PRS-T1, T2, T3 | Untested | `Sony_Reader/media/books` | No |
| PocketBook | Untested. Tap "PC-Link" on the e-reader after you connect it. | `Books` if it exists, else the top folder | Yes |

"Untested" means that the entry comes from documentation and from the device drivers of [Calibre](https://github.com/kovidgoyal/calibre/tree/master/src/calibre/devices), and that nobody ran Shelve with a real device yet. If you have one of these e-readers, please open an issue and say if it worked. "Copy problem report" in "Settings" copies the facts that help: the model, the firmware, the Shelve version and the last error. It leaves out your account data, the serial number and the titles of your books.

The Adobe ID check compares the Adobe ID of your Mac with the one on the e-reader and warns you if they differ. It needs the file `.adobe-digital-editions/activation.xml` on the device. Sony readers do not show that file ([source](https://github.com/Leseratte10/acsm-calibre-plugin#authorizing-ereaders)), and for the older Tolino models the location is unknown.

These cannot work:

- Kindle, because it does not support Adobe DRM.
- Tolino Vision 6, Shine 4 and Epos 3, because they connect with MTP and macOS does not show them as a disk ([source](https://mytolino.com/faq/my-tolino-vision-6-is-no-longer-recognized-by-adobe-digital-editions-what-can-i-do/)).

## Requirements

- The release ZIP requires macOS 15 or later on Apple silicon. The Swift source targets macOS 13, but a local build also depends on the macOS versions required by Homebrew libraries. Intel Macs are untested, and the build script assumes Homebrew in `/opt/homebrew`.
- A ByteBooks ID. It is free, and it replaces the Adobe ID (see [Registration](#registration)).
- An e-reader that is authorized with that same account

## Download

Get the newest `Shelve-<version>-arm64.zip` from the [releases page](https://github.com/jspekken/shelve/releases), unzip it, and move `Shelve.app` to your Applications folder.

The app is not notarized, so macOS blocks it on first start. Open System Settings, go to "Privacy & Security", and click "Open Anyway".

## Build

To build Shelve yourself, you need the Xcode command line tools and [Homebrew](https://brew.sh).

```sh
brew install openssl libzip pugixml
./scripts/build.sh
open build/Shelve.app
```

Run `swift test` to test transfers and loan sync with temporary files. The build script also runs C++ tests for loan export and for the ByteBooks keys. No test needs an account or a connected device.

The build script:

- downloads [libgourou](https://forge.soutade.fr/soutade/libgourou) and uPDFParser at pinned commits into `vendor/`
- builds three of its command-line tools: `acsmdownloader`, `adept_activate` and `adept_loan_mgt`
- builds `tools/authorize_reader.cpp`, the tool of this project that authorizes an e-reader
- runs the tools against a stand-in for the servers, with `Tests/bytebooks.cpp`
- builds the SwiftUI app with SwiftPM
- puts everything in `build/Shelve.app` with an ad-hoc code signature
- starts each tool without access to Homebrew, to make sure that the app works on other Macs

The app is not notarized. If you copy a build to another Mac, macOS Gatekeeper blocks it until you allow it in System Settings.

## Registration

The ebook service needs to know the computer that downloads a book. In 2026, ByteBooks (Wipro) took over this service from Adobe. Since 23 June 2026, a new registration needs a [ByteBooks ID](https://dtsbytebooks.com/register) and not an Adobe ID. If you have an Adobe ID, create the ByteBooks ID with the same email address, and select that you already have an Adobe account. If you do not, your books and your e-reader do not match the new account.

A registration from before that date, or from Adobe Digital Editions 4.5, has only the old Adobe keys. According to [ByteBooks](https://dtsbytebooks.com/products/digital-edition/faq), these work until 30 June 2027, and not with library servers that use the new addresses. "Settings" tells you if your registration is an old one. Then create a ByteBooks ID, remove the registration, and sign in again.

Shelve offers two ways to register on first start.

**Use the Adobe Digital Editions registration.** If Adobe Digital Editions is already authorized on this Mac, Shelve can reuse that registration. It needs no password and does not use up one of the computer registrations of your Adobe ID. macOS asks for your login password once, because Shelve reads the device key that Adobe Digital Editions stores in the keychain.

**Sign in with your ByteBooks ID.** Shelve registers this Mac as a new computer. This counts against the limit of registered computers on your account. Your account gets two sets of keys: Shelve uses the ByteBooks keys, and it uses the Adobe keys for an older library server that refuses the ByteBooks keys.

"Remove registration…" in "Settings" deletes only Shelve's own copy, and the backups of e-reader authorizations in it. Shelve keeps the loan records, and shows them again after you register with the same account. It never touches the registration of Adobe Digital Editions. If you signed in with your ByteBooks ID, the registration still counts on the side of ByteBooks after you remove it locally.

## Privacy and security

Shelve has no analytics and no server of its own. It talks only to the activation server of ByteBooks, which replaced the one of Adobe, and to the content server named in the `.acsm` file. If you turn on the check for new versions, it also asks `api.github.com` for the newest release, at most one time each day. That request contains no data about you or your books.

What it stores, all under `~/Library/Application Support/Shelve`:

| Path | Content |
| --- | --- |
| `adept/` | Your Adobe registration: `activation.xml`, `device.xml`, `devicesalt`. Readable only by your user account. Treat this folder like a password. |
| `adept/loans/`, `adept/LoanTokens/` | Loan return records and the latest signed loan data for each provider |
| `Queue/` | Copies of `.acsm` files that Shelve did not download yet |
| `adept/ReaderBackups/` | The `activation.xml` of each e-reader as it was before Shelve changed it for the first time. It contains Adobe credentials. |
| `SavedLoans/` | Loan records that Shelve keeps after "Remove registration…", for each Adobe ID |
| `Pending/` | Books waiting for transfer and their associated signed loan data |
| `Sent/` | A copy of each book that was put on the e-reader. The "Sent books" link shows the size and can move the copies to the Trash. |
| `SentBooks.json` | The titles, e-readers and loan end dates of the books that Shelve copied |

Your Adobe password is passed to `adept_activate` through stdin and is not stored.

The code that handles credentials is in `Sources/Shelve/AppModel.swift`, in `signIn`, `useADERegistration` and `authorizeReader`, and in `tools/authorize_reader.cpp`. When Shelve authorizes an e-reader, it writes your Adobe credentials to that device, because the device needs them to open your books. Reviews of that code are welcome.

## Limitations

- Only Kobo is tested. The other devices in the list come from documentation.
- The app is not sandboxed and not notarized.
- Authorizing an e-reader is experimental and uses one of the e-reader registrations of your account. The e-reader gets only the Adobe keys, because [a Kobo refused books](https://github.com/Leseratte10/acsm-calibre-plugin/issues/202) when it also had ByteBooks keys.
- Nobody tested yet if a Kobo opens a book from a library server that uses the new ByteBooks addresses.
- Shelve adds a number to duplicate filenames, so sending a book twice can leave two copies.
- The check that warns about a different Adobe ID on the e-reader reads `.adobe-digital-editions/activation.xml` on the device. It has had little testing.
- Shelve depends on a reimplementation of Adobe's protocol. Adobe can change its servers at any time and break it.

## Questions

### How do I open an .acsm file on a Mac?

An `.acsm` file is a download ticket, not the ebook itself. You need an app that hands the ticket to Adobe's content server with your Adobe ID. Adobe Digital Editions does that, and so does Shelve: drop the `.acsm` file on the Shelve window and you get the EPUB or PDF.

### Adobe Digital Editions keeps crashing on my Mac. What can I use instead?

Shelve does the one thing most people use Adobe Digital Editions for: download the book behind an `.acsm` file and copy it to an e-reader. It can reuse the authorization that Adobe Digital Editions already has on your Mac, so you do not have to sign in again.

### How do I transfer an .acsm ebook to a Kobo?

Connect the Kobo with USB, drop the `.acsm` file on Shelve, wait for the copy, and click "Eject". The Kobo must be authorized with the same Adobe ID as your Mac.

### Does Shelve remove DRM or convert .acsm to a DRM-free EPUB?

No. The book you get is the same protected EPUB or PDF that Adobe Digital Editions gives you. Shelve does not remove DRM and never will.

### Does it work with ebooks from the library?

Library loan transfers are experimental. Open a fresh library `.acsm` file in Shelve. Earlier versions discarded the signed loan token, so copying an old EPUB or PDF alone cannot repair a failed transfer.

On a reader authorized for the same account, Shelve updates the signed loan token and matching license service in `.adobe-digital-editions/activation.xml`. It keeps the reader's registration, newer tokens and other providers' loans. Before the first change, it saves the original file on your Mac in `~/Library/Application Support/Shelve/adept/ReaderBackups`. To restore it, copy that file back to the reader with the name `activation.xml`. Quit Adobe Digital Editions before transferring. For readers that hide the authorization file, use Adobe Digital Editions.

If you try [a Libby loan on Kobo](https://github.com/jspekken/shelve/issues/3), please report the model, firmware, format and whether it opened. Keep your registration and loan files private.

### Do I need Calibre or Adobe Digital Editions installed?

No. Shelve works on its own. If Adobe Digital Editions is already authorized on your Mac, Shelve can reuse that registration, but it does not need the app.

### Does Shelve work on Windows or Linux?

No, macOS only. On Linux, the [libgourou](https://forge.soutade.fr/soutade/libgourou) command-line tools do the same download.

## Adding a device

A device is one entry in `SupportedDevice.all` in `Sources/Shelve/AppModel.swift`:

- `marker`: a file or folder on the USB volume that identifies the device
- `bookFolders`: the folders where the device looks for books, in order of preference
- `activationPath`: where the device keeps its Adobe authorization file, or `nil` if it does not show one
- `tested`: `true` only after someone ran Shelve with a real device

Test the entry with a real device and open a pull request that says which model you tested. A report for one of the untested devices is just as welcome.

## Project layout

```
Sources/Shelve/ShelveApp.swift   Window, views, and the plug animation
Sources/Shelve/AppModel.swift    Registration, download queue, device detection, copy
Sources/Shelve/BookTransfer.swift  Stages books and copies them to the reader
Sources/Shelve/Notices.swift     Notifications and loan reminders
Sources/Shelve/Updates.swift     Asks GitHub for a new version
Sources/Shelve/ProblemReport.swift  Facts for a bug report, without account data
Sources/Shelve/SentBooks.swift   Remembers which books are on which e-reader
Sources/Shelve/LoanSync.swift    Merges signed loan data into a matching reader
tools/loan-export.patch          Extends the downloader in the build directory
tools/loan_export.h              Extracts the signed loan data
tools/network-timeout.patch      Stops a download when the server does not answer
tools/openssl-module.patch       Lets the tools find the OpenSSL module in the app
tools/bytebooks.patch            Adds the ByteBooks server and keys to libgourou
Tests/bytebooks.cpp              Runs the tools against a stand-in for the servers
Sources/Shelve/Tool.swift        Runs the bundled libgourou tools
Sources/Shelve/Services.swift    The contact with the Mac: tools, disks, Trash. Tests replace it
tools/authorize_reader.cpp       Authorizes an e-reader for your Adobe ID
scripts/build.sh                 Builds the tools and the app bundle
scripts/make-icon.sh             Draws the app icon and the README logo
scripts/make-social.swift        Draws docs/social-preview.png for the repository settings
Resources/AppIcon.icns           The app icon
Info.plist                       App bundle metadata
```

## Legal

Shelve is an independent project. It is not affiliated with, endorsed by, or supported by Adobe or Rakuten Kobo. Adobe and Adobe Digital Editions are trademarks of Adobe Inc. Kobo is a trademark of Rakuten Kobo Inc.

Shelve is meant for books that you bought or borrowed, on devices that you own. It does not remove or weaken DRM, and the build script deliberately leaves out libgourou's DRM removal tool. Requests to add DRM removal will be declined.

The law on interoperability with DRM systems differs per country. You are responsible for checking that your use is allowed where you live.

## Credits

All the work of talking to Adobe's servers is done by [libgourou](https://forge.soutade.fr/soutade/libgourou) by Grégory Soutadé, licensed under the LGPL-3.0. Shelve is a thin front end around it.

## License

The Shelve source code is released under the [MIT License](LICENSE).

A built `Shelve.app` contains tools compiled from libgourou and uPDFParser (LGPL-3.0), and copies of OpenSSL, pugixml, libzip, xz, and zstd under their own licenses. If you distribute a build, you must follow those licenses as well.
