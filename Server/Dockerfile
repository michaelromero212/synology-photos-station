# Multi-stage build for the FrameStation server.
#
# Build context is the REPOSITORY ROOT, not Server/ — the server depends on
# ../Packages/FrameStationAPI by path, so that sibling must be inside the
# context. Build with:
#
#   docker build -f Server/Dockerfile .
#
# docker-compose.yml already sets this up. Target platform is linux/amd64; the
# DS920+ is an Intel Celeron J4125. See README.md "Building the image" for why
# you probably do not want to run this build on the NAS itself.

# The Swift toolchain, pinned to the patch release. Three other places name it,
# and CI fails the build when any of them disagree: .swift-version (what swiftly
# and cloud sessions install), the server-linux job's container in ci.yml, and
# the Swift in the Xcode the apps build with — the one that resolves
# Server/Package.resolved. A toolchain older than the lockfile doesn't
# fail on its own: it quietly resolves older dependencies instead, which is how
# this image shipped older TLS and certificate code than the lockfile named
# for as long as this line said 6.0.
ARG SWIFT_VERSION=6.4.2

# Both stages, and the server-linux job's container in ci.yml, are Debian 13
# (trixie), with security support to 2028-08-09 and LTS to 2030-06-30. It
# replaced Ubuntu 26.04 on 2026-12-15 for the decoders: in Ubuntu, ffmpeg,
# vips and libde265 are in universe, whose security fixes go only to Ubuntu
# Pro, and the image lacked 53 of them. Debian's security team fixes all
# three for everyone (52 of those 53 were fixed in trixie that day; the last
# is a minor ffmpeg one Debian postponed). The analyzer image was already on
# trixie. CI's version check doesn't look at this part of the tag, so move
# all three together.
#
# trixie lists its archives in deb822 form, in
# /etc/apt/sources.list.d/debian.sources, main only, trixie-security among
# them; there is no /etc/apt/sources.list. Its coreutils are GNU's, which the
# server runs twice: `cp --reflink=always` for File Station copies
# (CloneRoute.swift), where a clone that fails is an error, never a quiet
# copy, and `chown`.

# ==============================================================================
# Build
# ==============================================================================
FROM swift:${SWIFT_VERSION}-trixie AS build

RUN export DEBIAN_FRONTEND=noninteractive DEBCONF_NONINTERACTIVE_SEEN=true \
    && apt-get -q update \
    && apt-get -q dist-upgrade -y \
    && apt-get -q install -y libjemalloc-dev \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /build

# Manifests first so dependency resolution caches independently of source edits.
# The lockfile is required, not optional: without it every build would resolve
# whatever happened to be newest that day.
COPY ./Packages/FrameStationAPI/Package.swift ./Packages/FrameStationAPI/
COPY ./Server/Package.swift ./Server/Package.resolved ./Server/
WORKDIR /build/Server
# Exactly the pinned versions, or stop. Left to itself SwiftPM re-resolves when
# a pin doesn't fit the toolchain and carries on with whatever does.
RUN swift package resolve --force-resolved-versions

WORKDIR /build
# FrameStationAPI only — deliberately not all of ./Packages. FrameStationKit is
# Apple-only (Keychain, ImageIO) and the server never imports it, but copying the
# whole directory put it in this layer's hash, so every FrameStationKit edit
# invalidated the cache and bought a full release rebuild the server did not
# need. That is the difference between a ~16 minute image job and a ~30 second
# one on an app-only commit. If the server ever does gain a second local package
# dependency, add it as its own COPY line rather than widening this back out.
COPY ./Packages/FrameStationAPI ./Packages/FrameStationAPI
COPY ./Server ./Server

WORKDIR /build/Server
RUN swift build -c release --product FrameStationServer --force-resolved-versions \
        -Xlinker -ljemalloc

WORKDIR /staging

RUN BIN_PATH="$(swift build --package-path /build/Server -c release --show-bin-path)" \
    && cp "$BIN_PATH/FrameStationServer" ./ \
    # The SQL migrations ship in a resource bundle that must sit beside the
    # binary. SwiftPM named it `<target>.resources` until Swift 6.4, which calls
    # it `<target>.bundle`; take either. A pattern that matches nothing copies
    # nothing without complaint, and the server then dies at launch looking for
    # its migrations, so the last line refuses to build an image without them.
    && find -L "$BIN_PATH/" -maxdepth 1 \( -name '*.resources' -o -name '*.bundle' \) \
         -exec cp -Ra {} ./ \; \
    && ls -d FrameStationServer_FrameStationServer.* >/dev/null

# ==============================================================================
# Run
# ==============================================================================
FROM swift:${SWIFT_VERSION}-trixie-slim

# Offline reverse-geocoding dataset, baked in so the container is
# self-contained — no volume to mount, no network at runtime, and the family's
# coordinates never leave the NAS. GeoNames cities1000, CC BY 4.0. Trimmed from
# 19 columns to the 10 the geocoder reads, ~30 MB of text down to ~9 MB, and the
# country table to the 3 a trip abroad is named with. See Scripts/fetch-geonames.sh.
RUN export DEBIAN_FRONTEND=noninteractive \
    && apt-get -q update && apt-get -q install -y --no-install-recommends ca-certificates curl unzip \
    && mkdir -p /opt/geonames /tmp/gn \
    && curl -fsSL -o /tmp/gn/cities.zip https://download.geonames.org/export/dump/cities1000.zip \
    && curl -fsSL -o /tmp/gn/admin1.txt https://download.geonames.org/export/dump/admin1CodesASCII.txt \
    && curl -fsSL -o /tmp/gn/countries.txt https://download.geonames.org/export/dump/countryInfo.txt \
    && unzip -qo /tmp/gn/cities.zip -d /tmp/gn \
    && awk -F'\t' 'NF>=15 && $5 != "" && $6 != "" { printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", $3, $5, $6, $9, $11, $8, $12, $13, $14, $15 }' \
         /tmp/gn/cities1000.txt > /opt/geonames/cities.tsv \
    && awk -F'\t' 'NF>=2 { printf "%s\t%s\n", $1, $2 }' /tmp/gn/admin1.txt > /opt/geonames/admin1.tsv \
    && awk -F'\t' '!/^#/ && NF>=9 { printf "%s\t%s\t%s\n", $1, $5, $9 }' /tmp/gn/countries.txt > /opt/geonames/countries.tsv \
    && printf 'GeoNames (https://www.geonames.org/) - CC BY 4.0\n' > /opt/geonames/ATTRIBUTION.txt \
    && rm -rf /tmp/gn \
    && apt-get -q purge -y unzip && apt-get -q autoremove -y \
    && rm -rf /var/lib/apt/lists/* \
    && wc -l /opt/geonames/cities.tsv

# Debian's security fixes, fetched fresh every day. Without this the build
# cache hands each build the packages of whichever build first ran this step:
# the image built on 2026-12-14 still carried the libheif and libarchive of
# 12-07, days after they had been fixed. CI passes the UTC date, so the first
# build of a day runs this step and everything below it again, and the rest
# that day reuse it. A local build leaves the date unset and keeps its cache;
# give it --build-arg PACKAGES_DATE="$(date -u +%F)" to refresh. The place
# names above come first so they aren't downloaded again with these; their
# step installs ca-certificates itself, since it runs before this one, on the
# bare base image.
ARG PACKAGES_DATE=unset
RUN echo "Debian packages as of $PACKAGES_DATE" \
    && export DEBIAN_FRONTEND=noninteractive DEBCONF_NONINTERACTIVE_SEEN=true \
    && apt-get -q update \
    && apt-get -q dist-upgrade -y \
    && apt-get -q install -y --no-install-recommends ca-certificates tzdata libjemalloc2 \
    # Media pipeline. The server shells out to all three; without them the
    # derivation worker refuses to start and logs which are missing.
    #   libvips-tools  thumbnails and the ThumbHash source render
    #   libheif1       HEIC/HEIF decode — most of an iPhone library
    #   libexif / libimage-exiftool-perl  EXIF, including lens and exposure.
    #                  Named as itself: `exiftool` is only a name it provides,
    #                  which apt resolves to it while nothing else claims it
    #   ffmpeg         video probe and poster frames, HDR ones tone-mapped
    #                  with zscale (Debian's ffmpeg links libzimg for it)
    #
    # --no-install-recommends matters here more than anywhere else in the file.
    # ffmpeg and exiftool each recommend a long tail of extra codecs, docs and
    # Perl modules that nothing in this server calls; apt installs them by
    # default. The HEIF check below is what keeps this from being reckless — if
    # trimming ever costs vips its HEIC loader, the build fails rather than
    # shipping an image that can't thumbnail an iPhone photo.
    #
    # libheif has to be 1.18 or later: nothing older can read the HEICs iOS 18
    # and later write, an HDR gain map (`tmap`, grouped by `grpl`) beside the
    # picture. vips failed on them with "bad seek" and "Invalid input", and 77
    # photos from the Synology Shared Space import stayed gray. trixie-security
    # has 1.23, so every package here comes from Debian's archive and nothing
    # else is trusted to sign one. It is also new enough for vips 8.18.6 and
    # later, which treat their HEIF loader as untrusted beside a libheif older
    # than 1.23.2, and so would refuse every HEIC under UntrustedMedia.swift's
    # rules; the check below fails the build if that ever happens.
    # From 1.15 on, the HEVC decoder is a plugin package of its own, and
    # without it libheif loads and then decodes nothing. The checks below
    # catch either going wrong.
    && apt-get -q install -y --no-install-recommends \
         libvips-tools libheif1 libheif-plugin-libde265 libexif12 libimage-exiftool-perl ffmpeg \
    # Intel's media driver, the build with its encoders: what lets an HDR clip's
    # away-from-home ladder be 10-bit HEVC made by the NAS processor itself
    # (see HDRVideo.swift). The free build only decodes HEVC on a J4125, and
    # 10-bit HEVC in software takes twice as long as the 8-bit H.264 it
    # replaces. It is in non-free, and does nothing without the GPU passed in
    # (docker-compose.yml): the server then makes the H.264 ladder as before.
    #
    # non-free is added to the deb822 sources directly and then checked: every
    # Components line has to list it, as a word of its own (non-free-firmware
    # is another component). Debian signs non-free as it does main.
    && sed -i -E '/^Components:/{/ non-free( |$)/!s/$/ non-free/;}' /etc/apt/sources.list.d/debian.sources \
    && grep -q '^Components:' /etc/apt/sources.list.d/debian.sources \
    && ! grep '^Components:' /etc/apt/sources.list.d/debian.sources | grep -vqE ' non-free( |$)' \
    && apt-get -q update \
    && apt-get -q install -y --no-install-recommends intel-media-va-driver-non-free \
    && rm -rf /var/lib/apt/lists/*

# Fail the build rather than ship an image that cannot thumbnail an iPhone
# photo. Debian's libvips is normally built against libheif, but "normally" is
# not something to discover in production at 2am.
RUN vips -l 2>/dev/null | grep -q heif \
    && echo "vips: HEIF support present" \
    || (echo "ERROR: vips has no HEIF loader; HEIC photos would fail" && exit 1)

# And not just present but new enough, with its HEVC decoder, and able to
# decode what a current iPhone writes. The fixture is a synthetic gradient saved
# with an HDR gain map the way iOS does
# (Scripts/fixtures/make-hdr-gain-map-heic.swift), with the same `tmap`, `grpl`
# and `idat` boxes as the photos that failed.
COPY Scripts/fixtures/hdr-gain-map.heic /tmp/hdr-gain-map.heic
RUN version="$(dpkg-query -W -f='${Version}' libheif1)" \
    && (dpkg --compare-versions "$version" ge 1.18 \
        || (echo "ERROR: libheif $version is older than 1.18 and can't read iOS 18 HEICs" && exit 1)) \
    && (dpkg-query -W -f='${Status}' libheif-plugin-libde265 2>/dev/null | grep -q 'ok installed' \
        || (echo "ERROR: libheif has no HEVC decoder plugin; it would decode no HEIC at all" && exit 1)) \
    && (VIPS_BLOCK_UNTRUSTED=1 vips avg /tmp/hdr-gain-map.heic > /dev/null \
        || (echo "ERROR: vips can't decode a HEIC with an HDR gain map, as the server runs it" && exit 1)) \
    && echo "libheif $version: decodes HEICs with HDR gain maps" \
    && rm /tmp/hdr-gain-map.heic

# And able to make an HDR video's poster. zscale and tonemap turn an iPhone's
# HLG frame into the SDR picture its thumbnails are cut from
# (Derivatives.toneMapFilter); without them every HDR clip's poster is written
# as before, gray and flat. Listed, then run: flat 10-bit frames of HLG
# reference white (75%) and 18% gray (38%), through the chain the server uses
# for an iPhone clip, into a JPEG as a poster is written, and measured. White
# has to come out near white and gray near the middle, about 232 and 101 of
# 255, not the 191 and 97 they keep untoned. The server checks its own chain
# at boot as well, and Scripts/smoke-poster.sh checks that it's this one.
# Then the same frames through the chain a face circle is cut with, which is
# this one without its first step (full size, `toneMapFilter(fit: nil)`), into
# a PNG as a face's frame is written: a face whose chain failed on the NAS
# would keep a gray circle under its new version, and nothing would retry it.
RUN chain="scale=w='if(gte(iw,ih),min(2048,trunc(iw/2)*2),-2)':h='if(gte(iw,ih),-2,min(2048,trunc(ih/2)*2))':flags=lanczos,zscale=tin=arib-std-b67:pin=bt2020:min=bt2020nc:rin=limited:t=linear:p=bt2020:npl=203,format=gbrpf32le,zscale=p=bt709,tonemap=tonemap=mobius:param=0.6:desat=0:peak=4.926,zscale=t=iec61966-2-1:d=error_diffusion,format=gbrp"; \
    for filter in zscale tonemap; do \
      ffmpeg -hide_banner -filters 2>/dev/null | awk '{ print $2 }' | grep -qx "$filter" \
        || { echo "ERROR: ffmpeg has no $filter filter; HDR video posters would come out gray"; exit 1; }; \
    done; \
    level() { \
      ffmpeg -v error -y -f lavfi -i "nullsrc=s=64x64:d=1,format=yuv420p10le,lutyuv=y=$1:u=512:v=512" \
        -frames:v 1 -vf "$chain" -q:v 3 /tmp/hdr-poster.jpg \
      && vips avg /tmp/hdr-poster.jpg; \
    }; \
    white="$(level 721)" && gray="$(level 397)" \
      || { echo "ERROR: ffmpeg can't tone-map an HLG frame into a poster"; exit 1; }; \
    rm -f /tmp/hdr-poster.jpg; \
    awk -v w="$white" -v g="$gray" 'BEGIN { exit !(w >= 215 && w <= 250 && g >= 85 && g <= 120) }' \
      || { echo "ERROR: an HDR poster's white came out $white and its gray $gray of 255, not about 232 and 101"; exit 1; }; \
    echo "ffmpeg: tone-maps HDR posters, white $white and gray $gray of 255"; \
    face="${chain#*lanczos,}"; \
    flevel() { \
      ffmpeg -v error -y -f lavfi -i "nullsrc=s=64x64:d=1,format=yuv420p10le,lutyuv=y=$1:u=512:v=512" \
        -frames:v 1 -vf "$face" /tmp/hdr-face.png \
      && vips avg /tmp/hdr-face.png; \
    }; \
    fwhite="$(flevel 721)" && fgray="$(flevel 397)" \
      || { echo "ERROR: ffmpeg can't tone-map an HLG frame into a face"; exit 1; }; \
    rm -f /tmp/hdr-face.png; \
    awk -v w="$fwhite" -v g="$fgray" 'BEGIN { exit !(w >= 215 && w <= 250 && g >= 85 && g <= 120) }' \
      || { echo "ERROR: an HDR face's white came out $fwhite and its gray $fgray of 255, not about 232 and 101"; exit 1; }; \
    echo "ffmpeg: tone-maps HDR faces, white $fwhite and gray $fgray of 255"

RUN useradd --user-group --create-home --system --skel /dev/null --home-dir /app vapor

WORKDIR /app
COPY --from=build --chown=vapor:vapor /staging /app

# The commit this image was built from, reported by /health as `revision`. CI
# passes it; a local `docker compose build` leaves it unknown. Declared this
# late so a new commit only changes this one tiny layer and never the cache of
# the build above it.
ARG FRAMESTATION_REVISION=unknown
ENV FRAMESTATION_REVISION=${FRAMESTATION_REVISION}

USER vapor:vapor
EXPOSE 8080

ENTRYPOINT ["./FrameStationServer"]
CMD ["serve", "--env", "production", "--hostname", "0.0.0.0", "--port", "8080"]
