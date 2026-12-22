# Appifier

Appifier turns the Docker Compose file of a self-hosted web app into a native Mac app. The app runs the services in a small Linux virtual machine (Apple's [Containerization](https://github.com/apple/containerization) framework), shows the web page in its own window, and keeps all data in a document that Finder shows as one file.

## Requirements

- A Mac with Apple silicon and macOS 26 or later
- Xcode 26 or later
- Go 1.26 or later (`mise install` gets the right one)

## Build an app

```sh
./appifier build examples/paperless/appifier.yaml
open dist/Paperless.app
```

The first build also compiles Appifier and downloads a Linux kernel (290 MB). The app downloads its images when it is first opened (1.1 GB for Paperless).

For another app, write a config file next to its compose file:

```yaml
name: My App
compose: docker-compose.yml
secrets: [APP_SECRET_KEY]  # variables that get a random value in every document
```

`./appifier check <config>` says whether a compose file is supported and, if not, lists every reason. All settings are described in [internal/config/config.go](internal/config/config.go). These matter most:

| Setting | Default | |
|---|---|---|
| `frontend` | the only published port | `service:port` of the web page |
| `internet` | `false` | lets the services reach the internet |
| `disk_sync` | `full` | `fsync` is faster, but a power cut can lose recent changes |
| `disk_gib` | `256` | the most a document can hold; cannot be changed later |
| `memory_mib` | `2048` | memory of the virtual machine |
| `listens` | from the image | corrects the ports of a service, such as `{worker: []}` |

## Known limits

- Apps are signed for this Mac only. There is no Developer ID signature or notarization.
- All services share one network, so two of them cannot use the same port. Conflicts that neither the compose file nor the image declares are not detected.
- Not supported: building images, Intel-only images, mounts from outside the compose folder, existing configuration files as mounts, compose `configs` and `secrets`, extra capabilities, devices, host networking, the Docker socket.
- Folders such as `./consume` live inside the document and cannot be opened from Finder.
- Documents cannot be kept in iCloud Drive or on network drives.
- With `internet: true`, macOS listens on port 53 while a document is open, and programs on this Mac that have Local Network permission may be able to connect to the services directly.
- An app keeps the image versions it was built with. Build it again to update them. There is no way back after a service has upgraded its data, so copy the document first.

## Tests

```sh
make test

./appifier build --automation --output build/check checks/fixture/appifier.yaml
checks/crash_safety.py "build/check/Appifier Check.app"   # crash safety, ports, isolation

./appifier build --automation --output build/check examples/paperless/appifier.yaml
checks/paperless.py "build/check/Paperless Check.app"     # the whole app, end to end
```

`--automation` makes a separate test app that scripts can control. It shares nothing with the real one. Do not use it for real data.
