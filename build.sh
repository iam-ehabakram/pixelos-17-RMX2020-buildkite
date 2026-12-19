#!/bin/bash
# PixelOS 17 for the Realme C3 / RMX2020, built inside an Ubuntu 24.04 container.
# The source tree lives on the job volume mounted at /android.
set -eo pipefail
mkdir -p /artifacts
exec 3>&1
exec >> /artifacts/run.log 2>&1
export DEBIAN_FRONTEND=noninteractive
export TZ=UTC
echo "=== build started $(date -u +%H:%M:%S) on $(uname -m), $(nproc) cores, $(df -BG --output=avail /android | tail -1) free on /android" >&3

stage() { echo; echo "########## $* ##########"; df -h /android | tail -n 1; echo "=== stage: $* $(df -BG --output=avail /android | tail -n 1 | tr -d ' ')" >&3; }

on_exit() {
  rc=$?
  echo "=== build exited $rc at $(date -u +%H:%M:%S)" >&3
  {
    echo "=== exit code: $rc"
    echo "=== disk at exit:"; df -h /android || true
    echo "=== stage lines with free space at each stage:"
    grep -E '^=== (stage|sync watchdog|build watchdog)' /artifacts/run.log 2>/dev/null | tail -n 40 || true
    echo "=== biggest directories:"
    du -sh /android/* 2>/dev/null | sort -h | tail -n 12 || true
    echo "=== last 60 lines of the build output:"
    tail -n 60 /artifacts/build.log 2>/dev/null || true
    echo "=== error lines (last 60):"
    grep -i -E "error:|fatal error|FAILED:|No such file|MISSING|No space left|ninja: build stopped" /artifacts/build.log /artifacts/run.log 2>/dev/null | tail -n 60 || true
  } >> /artifacts/diagnostics.txt
  rm -f /artifacts/run.log /artifacts/build.log
  chmod -R a+rX /artifacts || true
}
trap on_exit EXIT

stage "apt packages"
apt-get update
apt-get install -y --no-install-recommends \
  bc bison build-essential curl flex fontconfig git git-lfs gnupg gperf imagemagick \
  lib32z1-dev libc6-dev-i386 libelf-dev libgl1-mesa-dev liblz4-tool libncurses-dev \
  libssl-dev libx11-dev libxml2 libxml2-utils lzop openjdk-21-jdk-headless pngcrush \
  python3 python-is-python3 python3-pyelftools rsync schedtool squashfs-tools unzip \
  x11proto-core-dev xsltproc zip zlib1g-dev openssl ca-certificates
apt-get clean
rm -rf /var/cache/apt/archives /var/lib/apt/lists/*
find /usr/share/doc /usr/share/man /usr/share/info -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
echo "=== free after the package cleanup: $(df -BG --output=avail /android | tail -1)" >&3
java -version >&3 2>&1 || true

stage "repo tool"
curl -fsSL https://storage.googleapis.com/git-repo-downloads/repo -o /usr/local/bin/repo
chmod a+x /usr/local/bin/repo
repo --version | head -n 2

stage "repo init (pixelos seventeen)"
mkdir -p /android
cd /android
git config --global user.name "iam-ehabakram"
git config --global user.email "ehabakram2010@gmail.com"
git config --global color.ui false
repo init -u https://github.com/PixelOS-AOSP/android_manifest.git -b seventeen --depth=1 --git-lfs -g default,-darwin,-mips,-notdefault

mkdir -p .repo/local_manifests
cat > .repo/local_manifests/drop.xml <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
<manifest>
  <remove-project name="platform/test/vts-testcase/hal" />
  <remove-project name="platform/test/vts-testcase/kernel" />
  <remove-project name="platform/prebuilts/qemu-kernel" />
  <remove-project name="platform/prebuilts/android-emulator" />
</manifest>
XML
echo "=== local manifest in place"

stage "repo sync"
( while :; do
    sleep 120
    avail=$(df -BG --output=avail /android | tail -n 1 | tr -dc '0-9' || true)
    msg="=== sync watchdog $(date -u +%H:%M:%S) free=${avail}G tree=$(du -sBG /android 2>/dev/null | cut -f1 || true)"; echo "$msg"; echo "$msg" >&3
    if [ "${avail:-999}" -lt 10 ]; then
      echo "=== under 10G free, stopping the sync so the log survives"
      df -h /android; pkill -f "repo sync" || true
    fi
  done ) &
WATCH=$!
sync_rc=0
repo sync -c -j8 --force-sync --no-clone-bundle --no-tags --optimized-fetch --prune || sync_rc=$?
kill "$WATCH" 2>/dev/null || true
if [ "$sync_rc" -ne 0 ]; then echo "=== repo sync exited $sync_rc"; df -h /android; exit "$sync_rc"; fi
echo "=== disk after sync"; df -h /android

stage "drop the repo metadata and the git history"
cd /android
du -sh .repo 2>/dev/null || true
rm -rf .repo
find . -type d -name .git -prune -exec rm -rf {} + 2>/dev/null || true
rm -rf prebuilts/*/darwin-x86 prebuilts/*/*/darwin-x86 prebuilts/*/windows* prebuilts/*/*/windows*
echo "=== disk after dropping the metadata"; df -h /android

stage "clone the device, kernel and vendor trees"
for spec in \
  "device/realme/RMX2020|pixelos-17|https://github.com/szyryjn911/android_device_realme_RMX2020.git" \
  "kernel/realme/RMX2020|17.0|https://github.com/szyryjn911/android_kernel_realme_RMX2020.git" \
  "vendor/realme/RMX2020|seventeen|https://github.com/szyryjn911/proprietary_vendor_realme_rmx2020.git" \
  "vendor/realme/RMX2020-ims|seventeen|https://github.com/szyryjn911/proprietary_vendor_realme_rmx2020-ims.git" \
  "hardware/mediatek|seventeen|https://github.com/yaap/hardware_mediatek.git" \
  "device/mediatek/sepolicy_vndr|seventeen|https://github.com/yaap/device_mediatek_sepolicy_vndr.git" ; do
  path=${spec%%|*}; rest=${spec#*|}; br=${rest%%|*}; url=${rest#*|}
  rm -rf "$path"
  git clone --depth=1 -b "$br" "$url" "$path" || { echo "=== clone failed: $path"; exit 1; }
  echo "cloned $path ($br)"
done
echo "=== disk after the device trees"; df -h /android

stage "check the trees landed"
for f in build/envsetup.sh \
         device/realme/RMX2020/custom_RMX2020.mk \
         device/realme/RMX2020/device.mk \
         device/realme/RMX2020/BoardConfig.mk \
         vendor/realme/RMX2020/RMX2020-vendor.mk \
         kernel/realme/RMX2020/Makefile \
         prebuilts/sdk/Android.bp ; do
  if [ -e "$f" ]; then echo "HAVE $f"; else echo "MISSING $f"; exit 1; fi
done

stage "signing keys"
mkdir -p /root/.android-certs
subject='/C=EG/ST=Giza/L=Giza/O=PixelOS/OU=Android/CN=PixelOS/emailAddress=ehabakram2010@gmail.com'
for x in releasekey platform shared media networkstack nfc testkey bluetooth sdk_sandbox verifiedboot; do
  echo "" | ./development/tools/make_key /root/.android-certs/$x "$subject" >/dev/null 2>&1 || echo "=== make_key failed for $x"
done
ls -1 /root/.android-certs
if ! grep -q PRODUCT_DEFAULT_DEV_CERTIFICATE device/realme/RMX2020/custom_RMX2020.mk; then
  echo "PRODUCT_DEFAULT_DEV_CERTIFICATE := /root/.android-certs/releasekey" >> device/realme/RMX2020/custom_RMX2020.mk
fi
echo "=== throwaway signing keys generated for this build"

stage "reclaim space the build never reads"
cd /android
CLANG_DIR=prebuilts/clang/host/linux-x86
KEEP=$( ( grep -m1 -oE 'clang-r[0-9]+[a-z]?' build/soong/cc/config/global.go 2>/dev/null || true; \
          grep -rhoE 'clang-r[0-9]+[a-z]?' "$CLANG_DIR/Android.bp" 2>/dev/null || true; \
          grep -rhoE --include='*.mk' --include='*.bp' --include='*.sh' 'clang-r[0-9]+[a-z]?' device vendor 2>/dev/null || true ) \
        | sort -u | tr '\n' ' ' )
if [ -z "$KEEP" ]; then
  echo "=== no clang version could be read; keeping every toolchain"
else
  echo "=== clang versions kept: $KEEP"
  for d in "$CLANG_DIR"/clang-r*; do
    [ -d "$d" ] || continue
    b=$(basename "$d"); keep=0
    for k in $KEEP; do case "$b" in "$k"*) keep=1 ;; esac; done
    if [ "$keep" = 1 ]; then echo "KEEP $b"; else echo "REMOVE $b"; rm -rf "$d"; fi
  done
fi
for k in $KEEP; do
  d=$(ls -d "$CLANG_DIR/$k"* 2>/dev/null | head -n 1 || true)
  if [ -n "$d" ] && [ ! -d "$d/lib/clang" ]; then echo "=== WARNING: $d has no lib/clang"; fi
done
du -sh prebuilts/clang/host/linux-x86 2>/dev/null || true
echo "=== cts before: $(du -sh cts 2>/dev/null | cut -f1)"
find cts -type f -size +1M -delete 2>/dev/null || true
find cts -type l -delete 2>/dev/null || true
find cts -depth -type d -empty -delete 2>/dev/null || true
echo "=== cts after: $(du -sh cts 2>/dev/null | cut -f1)"
echo "=== free after the reclaim: $(df -BG --output=avail /android | tail -1)"

stage "measure the tree and decide whether there is room to build"
TREE_G=$(du -sBG /android 2>/dev/null | cut -f1 | tr -dc '0-9')
FREE_G=$(df -BG --output=avail /android | tail -n 1 | tr -dc '0-9')
echo "=== tree: ${TREE_G}G   free: ${FREE_G}G   (job volume total: $(df -BG --output=size /android | tail -n 1 | tr -d ' '))"
echo "=== tree ${TREE_G}G free ${FREE_G}G" >&3
du -sh /android/* 2>/dev/null | sort -h | tail -n 12
if [ "${FREE_G:-0}" -lt 55 ]; then
  echo "=== NOT ENOUGH ROOM: ${FREE_G}G free after the tree, the build needs about 55G for out/. Stopping before the compile."
  echo "=== not enough room: ${FREE_G}G free after the tree" >&3
  exit 90
fi
echo "=== headroom is fine, going into the build" >&3

stage "lunch and build"
cd /android
export USE_CCACHE=0
export WITH_DEXPREOPT=false
export _JAVA_OPTIONS="-Xmx6g"
export LC_ALL=C
source build/envsetup.sh
for f in frameworks/base/media/lib/remotedisplay/Android.bp frameworks/base/libs/usb/Android.bp frameworks/base/location/lib/Android.bp; do
  perl -0pi -e 's/(java_sdk_library \{\s*\n\s*name: "[^"]+",)/$1\n    unsafe_ignore_missing_latest_api: true,/' "$f"
  if grep -q 'unsafe_ignore_missing_latest_api: true' "$f"; then echo "patched $f"; else echo "PATCH FAILED $f"; exit 1; fi
done
RELEASE_TAG=$(ls build/release/aconfig/ 2>/dev/null | grep -E '^(bp|cp|ap)[0-9][a-z]' | sort | tail -n 1 || true)
[ -z "$RELEASE_TAG" ] && RELEASE_TAG="cp2a"
echo "=== lunch custom_RMX2020-${RELEASE_TAG}-userdebug"
lunch "custom_RMX2020-${RELEASE_TAG}-userdebug"
( while :; do
    sleep 120
    avail=$(df -BG --output=avail /android | tail -n 1 | tr -dc '0-9' || true)
    last=$(grep -aF -- ']' /artifacts/build.log 2>/dev/null | grep -aE '^\[[ 0-9]+%' | tail -n 1 | cut -c1-120 || true)
    load=$(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null || true)
    mem=$(free -m 2>/dev/null | awk '/^Mem:/{print $7"MB free"}' || true)
    msg="=== build watchdog $(date -u +%H:%M:%S) free=${avail}G load=${load} ${mem} last: ${last:-no output yet}"; echo "$msg"; echo "$msg" >&3
    if [ "${avail:-999}" -lt 5 ]; then
      echo "=== under 5G free, stopping the build so the log survives"
      df -h /android; pkill -f soong_ui || true; pkill -f ninja || true
    fi
  done ) &
BUILD_WATCH=$!
build_rc=0
m pixelos -j8 > /artifacts/build.log 2>&1 || build_rc=$?
kill "$BUILD_WATCH" 2>/dev/null || true
if [ "$build_rc" -ne 0 ]; then echo "=== m pixelos exited $build_rc"; df -h /android; exit "$build_rc"; fi

stage "collect the ROM"
PROD=/android/out/target/product/RMX2020
ls -lh "$PROD" 2>/dev/null | head -n 40 || true
cp -v "$PROD"/PixelOS*.zip /artifacts/ || true
for i in boot.img recovery.img dtbo.img; do cp -v "$PROD/$i" /artifacts/ 2>/dev/null || true; done
ls -lh /artifacts
df -h /android
