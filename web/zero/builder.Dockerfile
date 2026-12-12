# The Cardputer Zero build environment (scripts/build/zero-release.sh): Debian 13 arm64 with
# the toolchain preinstalled, so a build doesn't download it every time. zero-release.sh
# builds it once, tagged with this file's hash: change the packages here and the next build
# makes a new image (and removes the old one).
FROM debian:trixie
RUN apt-get update -qq \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
      cmake ninja-build g++ git ca-certificates python3 curl pkg-config \
      libgtkmm-3.0-dev libfontconfig-dev libcurl4-openssl-dev \
 && rm -rf /var/lib/apt/lists/*
