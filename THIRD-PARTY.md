# Third-party files

These files come from other projects and keep their licenses. Everything else in this repository is under the [MIT license](LICENSE).

| Files | From | License |
|---|---|---|
| `docker-compose.postgres.yml` and `docker-compose.env` in [examples/paperless](examples/paperless), unchanged | [Paperless-ngx 3.6.3](https://github.com/paperless-ngx/paperless-ngx/tree/v3.6.3/docker/compose) | [GPL-3.0](examples/paperless/LICENSE) |
| `docker-compose.yml` and `.env` in [examples/immich](examples/immich), unchanged | [Immich 4.0.1](https://github.com/immich-app/immich/releases/tag/v4.0.1) | [AGPL-3.0](examples/immich/LICENSE) |
| `docker-compose.yml` in [examples/karakeep](examples/karakeep), unchanged | [Karakeep 0.36.0](https://github.com/karakeep-app/karakeep/tree/v0.36.0/docker) | [AGPL-3.0](examples/karakeep/LICENSE) |
| `compose.yaml` in [examples/memos](examples/memos), unchanged | [Memos 0.31.0](https://github.com/usememos/memos/blob/v0.31.0/scripts/compose.yaml) | [MIT](examples/memos/LICENSE) |
| [linux/kernel.config](linux/kernel.config), with dm-crypt and what it needs added, and reduced to what differs from the defaults | [Kata Containers 3.17.0](https://github.com/kata-containers/kata-containers/tree/3.17.0/tools/packaging/kernel) | [Apache-2.0](linux/kernel.config.LICENSE) |

The sources of the Linux kernel (GPL-2.0) and e2fsprogs (GPL-2.0 and others) are not in this repository. The build downloads them, and every generated app contains programs made from them. See [Sharing an app](README.md#sharing-an-app). Generated apps also contain the logo of the app they were made from, and download its container images when they start.
