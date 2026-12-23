# Appifier

Appifier turns the Docker Compose file of a self-hosted web app into a native Mac app. The app runs the services in a small Linux virtual machine (Apple's [Containerization](https://github.com/apple/containerization) framework), shows the web page in its own window, and keeps all data in a document that Finder shows as one file.

**This is an early experiment.** Nobody has used it for long, it has only been tested on one Mac, and documents made today may not open in later versions. Keep another copy of anything you cannot lose. It is not affiliated with the projects in [examples](examples).

## Requirements

- A Mac with Apple silicon and macOS 26 or later
- Xcode 26 or later, to build apps. Running them does not need it
- Go 1.26 or later (`mise install` gets the right one)

## Build an app

```sh
git clone https://github.com/cprecioso/appifier.git
cd appifier
./appifier build examples/paperless/appifier.yaml
open dist/Paperless.app
```

The first build also compiles Appifier, and downloads the Linux kernel of [Kata Containers](https://github.com/kata-containers/kata-containers) (290 MB), which takes a few minutes. Later ones take about 20 seconds, also for other apps. The app downloads its images when it is first opened (1.1 GB for Paperless).

For another app, write a config file next to its compose file:

```yaml
name: My App
compose: docker-compose.yml
secrets: [APP_SECRET_KEY]  # variables that get a random value in every document
```

[examples](examples) has working configs for Paperless, Karakeep, Immich and Memos, all with the official compose files. If a compose file needs changes, list a second one after it (`compose: [docker-compose.yml, compose.override.yaml]`), as [Memos](examples/memos) does. A `.env` file next to the compose file is used too, and `${APPIFIER_URL}` is the address of the page, for services that must know it.

The Paperless example opens without a login, because only the app can reach the page. It signs in as `admin`, with a random password that is kept in the document. A document that already has an account with another name still asks to log in, until that account is renamed to `admin`.

`./appifier check <config>` says whether a compose file is supported and, if not, lists every reason. All settings are described in [internal/config/config.go](internal/config/config.go). These matter most:

| Setting | Default | |
|---|---|---|
| `frontend` | the only published port | `service:port` of the web page |
| `icon` | the app's logo | an image file, such as `logo.svg` |
| `accent_color` | the one in System Settings | such as `"#17541f"`, for buttons and selections; `accent_color_dark` for dark mode. macOS only uses it when the accent color in System Settings is Multicolor |
| `disk_sync` | `full` | `fsync` is faster, but a power cut can lose recent changes |
| `disk_gib` | `256` | the most a document can hold; cannot be changed later |
| `libraryFile: encrypted` | `false` | see [Encryption](#encryption) |
| `memory_mib` | `2048` | memory of the virtual machine |
| `listens` | from the image | corrects the ports of a service, such as `{worker: []}` |

The icon is the app's logo on a white plate. Appifier looks for the logo in the image that serves the web page, by file name (`icon.svg`, `apple-touch-icon.png` and so on), so it asks nobody but the registry that the image comes from. Without a usable logo, the icon shows the first letter of the name. macOS makes the icon of documents from the one of the app.

## The Xcode project

`./appifier build` writes a small Xcode project for each app, and builds it with Xcode. Open `build/projects/<name>/<name>.xcodeproj` to run or debug the app there. It only has what is particular to the app: a `Main.swift` with its configuration, `Info.plist`, entitlements, icon, accent color and services. Everything else is in the Swift package in [runtime](runtime).

- The next build of the same app replaces the project. To keep changes, copy its folder to another name in `build/projects`.
- A project only builds inside this repository, at that depth, because it refers to `runtime` and `build/support` by relative paths. The repository itself can be anywhere.
- Projects are signed for this Mac only. `--sign` signs the finished app, so nothing about the identity is in the project.

## Encryption

```yaml
libraryFile:
  extension: paperlesslib       # these two are optional
  type_name: Paperless Library
  encrypted: true              # or optional
```

With `true`, as in the Paperless example, every new document is encrypted and needs a password. With `optional`, the dialog for a new document offers it. The default is `false`. Existing documents without encryption still open, but cannot be converted.

Encryption covers everything in the document: files, databases, generated secrets, logs and logins. The key is random. It is kept in the Keychain of this Mac, so that opening asks nothing, and in the document, protected by the password. On another Mac, the app asks for the password once.

- **Without both the password and the Keychain entry, the data is lost.** File > Change Password… sets a new password as long as this Mac has the key. Older copies keep the old one.
- It protects a closed document. While one is open, other programs that you run can read its decrypted contents, see [Known limits](#known-limits).
- It protects against reading, not against tampering: changes to the encrypted disk are not noticed. Anyone can see how much is stored.
- Files you download from the page are normal files, outside the document.
- Cookies and local storage of the page are kept in the document. IndexedDB, the web cache and logins that end with the session are gone when it closes.
- Without a signing identity, macOS takes every new build for a different app. It then asks to allow access to the Keychain, or the app asks for the password again. To avoid that, always build with the same identity, such as the one that Xcode makes for you: `./appifier build --sign "Apple Development" <config>`.

The data is in an encrypted disk image of Apple's, `data.asif`. To get at it without the app, open `Key.age` in the document with [age](https://age-encryption.org) and the password. [LibraryKey.swift](runtime/Sources/AppifierCore/LibraryKey.swift) says how the password of the disk image is made from that key, and `diskutil image attach` opens it. The file system inside is ext4.

## Sharing an app

Apps contain the Linux kernel, which is under the GPL. Whoever gives an app to others must also offer them its source. The kernel is the one in [Kata Containers 3.17.0](https://github.com/kata-containers/kata-containers/releases/tag/3.17.0), which has its [version, configuration and patches](https://github.com/kata-containers/kata-containers/tree/3.17.0/tools/packaging/kernel).

## Known limits

- While an encrypted document is open, other programs that run as the same user can read its decrypted contents. After a crash that also stops the helper processes of the app, this stays so until the app is opened again or the Mac restarts.
- Apps are made for the Mac that builds them. They are not notarized, so other Macs block a downloaded one until the user allows it, also with `--sign`.
- All services share one network, so two of them cannot use the same port. Conflicts that neither the compose file nor the image declares are not detected.
- Not supported: building images, Intel-only images, mounts from outside the compose folder, existing configuration files as mounts, compose `configs` and `secrets`, extra capabilities, devices, host networking, the Docker socket.
- Folders such as `./consume` live inside the document and cannot be opened from Finder.
- Documents cannot be kept in iCloud Drive or on network drives. One that is moved there while it is open, or to the Trash, is closed with a message.
- Close a document before you copy or move it to another disk: a copy of an open one can be damaged there. If you move an open one, or delete it, the app saves everything in a new document marked “(recovered)”. Moving, renaming and duplicating on the same disk is always safe.
- Services can use the internet, and can also connect to this Mac and the local network. A firewall blocks all connections to the services from outside.
- While a document is open, macOS itself listens on port 53 (DNS) on all addresses of the Mac.
- An app keeps the image versions it was built with. Build it again to update them. There is no way back after a service has upgraded its data, so copy the document first.

## Tests

```sh
make test

./appifier build --automation --output build/check checks/fixture/appifier.yaml
checks/crash_safety.py "build/check/Appifier Check.app"   # crash safety and ports
checks/encryption.py "build/check/Appifier Check.app"     # encrypted documents; needs the age tool; --sign <identity> for a signed app
checks/moving.py "build/check/Appifier Check.app"         # moving, copying and deleting documents; also with --encrypted
checks/network.py "build/check/Appifier Check.app"        # the firewall, being offline, several apps at once

./appifier build --automation --output build/check examples/paperless/appifier.yaml
checks/paperless.py "build/check/Paperless Check.app"     # the whole app, end to end

./appifier build --automation --output build/check examples/immich/appifier.yaml
checks/examples.py immich "build/check/Immich Check.app"  # also for karakeep and memos
```

`--automation` makes a separate test app that scripts can control. It shares nothing with the real one. Do not use it for real data.

## License

[MIT](LICENSE). Third-party files, such as the official compose examples, keep their own licenses: see [THIRD-PARTY.md](THIRD-PARTY.md).
