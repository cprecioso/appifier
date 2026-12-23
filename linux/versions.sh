# Everything that decides what the build in this folder produces.

# The toolchain: a Debian image by digest, with packages as they were on that day.
IMAGE=debian:trixie-20251208-slim@sha256:e711a7b30ec1261130d0a121050b4ed81d7fb28aeabcf4ea0c7876d4e9f5aca2
SNAPSHOT=20251208T000000Z

LINUX=linux-6.12.28
LINUX_URL=https://cdn.kernel.org/pub/linux/kernel/v6.x/$LINUX.tar.xz
LINUX_SHA256=e8a099182562aecff781de72ce769461e706d97af42d740dff20eb450dd5771e

E2FSPROGS=e2fsprogs-1.47.3
E2FSPROGS_URL=https://cdn.kernel.org/pub/linux/kernel/people/tytso/e2fsprogs/v1.47.3/$E2FSPROGS.tar.xz
E2FSPROGS_SHA256=857e6ef800feaa2bb4578fbc810214be5d3c88b072ea53c5384733a965737329
