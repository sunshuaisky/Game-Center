#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
request="$1"
output="$2"
work="$(mktemp -d "${TMPDIR:-/tmp}/game-center-ios.XXXXXX")"
trap 'rm -rf -- "$work"' EXIT
app="$work/Payload/Game Center.app"
mkdir -p "$app/Frameworks"
cp "$root/Mobile/Info.plist" "$app/Info.plist"
cp "$request/platforms.json" "$request/catalog.json" "$app/"
/usr/bin/python3 - "$request/catalog.json" "$app" <<'PY'
from concurrent.futures import ThreadPoolExecutor
import json, os, pathlib, subprocess, sys, uuid
artwork = pathlib.Path.home() / 'Library/Application Support/Game Center/Artwork'
destination = pathlib.Path(sys.argv[2]) / 'Covers'
jobs = []
for item in json.loads(pathlib.Path(sys.argv[1]).read_bytes()):
    try:
        key = str(uuid.UUID(item['id'])).upper()
    except (ValueError, KeyError):
        continue
    for ext in ('.jpg', '.jpeg', '.png', '.webp'):
        source = artwork / (key + ext)
        if source.is_file():
            jobs.append((source, destination / (key + '.jpg')))
            break
if jobs:
    destination.mkdir(exist_ok=True)
    def resize(pair):
        src, dst = pair
        subprocess.run(['/usr/bin/sips', '-Z', '512', '-s', 'format', 'jpeg', str(src), '--out', str(dst)],
                       stdout=subprocess.DEVNULL)
    with ThreadPoolExecutor(max_workers=min(8, os.cpu_count() or 4)) as pool:
        list(pool.map(resize, jobs))
PY

sdk="${GAME_CENTER_IOS_SDK:-iphoneos}"
target="arm64-apple-ios26.0"
if [[ "$sdk" == iphonesimulator ]]; then
  target="$target-simulator"
fi
sdk_path="$(xcrun --sdk "$sdk" --show-sdk-path)"
printf 'GC_MOBILE_STAGE\t2\t正在准备 NX2Apple 共享运行环境\n'
nx_root="$(/bin/bash "$root/scripts/prepare-nx-shell.sh")"
nx_app="$nx_root/frontend-ios/Shell/App"
cp "$nx_root/LICENSE" "$app/NX2Apple-LICENSE"
cp "$nx_root/NOTICE" "$app/NX2Apple-NOTICE"
cp "$root/Mobile/NXShellLibrary.h" "$work/DmShell-Swift.h"
cat "$root/Mobile/RetroCore.h" "$root/Mobile/PS3Core.h" "$nx_app/ShellEngine.h" "$root/Mobile/S2ArmRuntime.h" "$root/Mobile/ThreeDSBridge.h" "$root/Mobile/VitaArchive.h" > "$work/GameCenter-Bridging.h"
printf 'GC_MOBILE_STAGE\t3\t正在编译游戏库和运行宿主\n'
xcrun --sdk "$sdk" clang -target "$target" -isysroot "$sdk_path" -O2 \
  -Wall -Wextra -I "$root/Mobile" -c "$root/Mobile/RetroVulkanHost.c" -o "$work/RetroVulkanHost.o"
xcrun --sdk "$sdk" clang -target "$target" -isysroot "$sdk_path" -O2 \
  -Wall -Wextra -I "$root/Mobile" -c "$root/Mobile/RetroCore.c" -o "$work/RetroCore.o"
cp "$nx_app/ShellMain.m" "$work/ShellMain.m"
cat >> "$work/ShellMain.m" <<'OBJC'

void gc_nx_set_library_controller(UIViewController *controller) { g_library_vc = controller; }
void gc_nx_focus(int state) { if (g_focus) g_focus(state); }
UIInterfaceOrientationMask gc_nx_orientations(UITraitCollection *traits) { return shell_orientations(traits); }
OBJC
host_flags=(-DGC_NX_PRIMARY_HOST=1)
swift_flags=(-module-name GameCenterMobile)
binary="$app/GameCenter"
if [[ "$sdk" == iphoneos ]]; then
  s2arm_root="${GAME_CENTER_S2ARM_ROOT:-$HOME/Library/Application Support/Game Center/SwitchEngines/S2Arm}"
  [[ -f "$s2arm_root/Shell/manifest.json" ]] || {
    echo '请先在 Switch 构建设置中安装或更新 S2Arm 内置引擎，再生成包含运行时的 IPA。' >&2
    exit 1
  }
  printf 'GC_MOBILE_DETAIL\t正在校验并嵌入 S2Arm 共享宿主\n'
  s2arm_shell="$(/usr/bin/python3 "$root/scripts/prepare-s2arm-exit-host.py" "$s2arm_root")"
  /usr/bin/python3 "$root/scripts/embed-s2arm-host.py" "$s2arm_shell" "$app"
  cp "$s2arm_root/Engine/LICENSE" "$app/S2Arm-LICENSE"
  if [[ -d "$s2arm_root/Licenses" ]]; then
    ditto "$s2arm_root/Licenses" "$app/S2Arm-Licenses"
  fi
  if [[ -f "$s2arm_root/Engine/shell/NOTICE" ]]; then
    cp "$s2arm_root/Engine/shell/NOTICE" "$app/S2Arm-Shell-NOTICE"
  fi
  /usr/libexec/PlistBuddy -c 'Set :UIApplicationSceneManifest:UISceneConfigurations:UIWindowSceneSessionRoleApplication:0:UISceneDelegateClassName S2ASceneDelegate' "$app/Info.plist"
  host_flags=(-Dmain=gc_nx_unused_main)
  framework="$app/Frameworks/GameCenterMobile.framework"
  mkdir -p "$framework"
  binary="$framework/GameCenterMobile"
  swift_flags=(-emit-library -module-name GameCenterMobile -Xlinker -install_name -Xlinker '@rpath/GameCenterMobile.framework/GameCenterMobile')
  /usr/libexec/PlistBuddy -c 'Clear dict' \
    -c 'Add CFBundleIdentifier string com.phoenixicarus.gamecenter.mobile-runtime' \
    -c 'Add CFBundleExecutable string GameCenterMobile' -c 'Add CFBundlePackageType string FMWK' \
    -c 'Add CFBundleVersion string 1' -c 'Add CFBundleShortVersionString string 1.0' "$framework/Info.plist"
fi
xcrun --sdk "$sdk" clang -target "$target" -isysroot "$sdk_path" -fobjc-arc -O2 -I "$work" -I "$nx_app" \
  "${host_flags[@]}" -c "$work/ShellMain.m" -o "$work/NXShellMain.o"
xcrun --sdk "$sdk" clang -target "$target" -isysroot "$sdk_path" -fobjc-arc -O2 -I "$root/Mobile" \
  -c "$root/Mobile/S2ArmRuntime.m" -o "$work/S2ArmRuntime.o"
xcrun --sdk "$sdk" clang -target "$target" -isysroot "$sdk_path" -fobjc-arc -O2 -I "$root/Mobile" \
  -c "$root/Mobile/ThreeDSBridge.m" -o "$work/ThreeDSBridge.o"
xcrun --sdk "$sdk" clang -target "$target" -isysroot "$sdk_path" -fobjc-arc -O2 -I "$root/Mobile" \
  -c "$root/Mobile/PS3Core.m" -o "$work/PS3Core.o"
xcrun --sdk "$sdk" swiftc -target "$target" -sdk "$sdk_path" -O -parse-as-library "${swift_flags[@]}" \
  -import-objc-header "$work/GameCenter-Bridging.h" \
  "$root/Sources/GameCenter/GameMetadataPlatform.swift" "$root/Sources/GameCenter/GameTitleMatcher.swift" "$root/Sources/GameCenter/MetadataRefreshPolicy.swift" "$root/Sources/GameCenter/GameMetadataService.swift" "$root/Sources/GameCenterSaveSupport/GameSaveLayout.swift" "$root/Sources/GameCenter/MobileLibraryFormat.swift" "$root/Sources/GameCenter/CloudSaveSyncView.swift" "$root/Sources/GameCenter/CloudSaveDirectorySync.swift" "$root/Sources/GameCenter/CloudSaveLocation.swift" "$root"/Mobile/*.swift "$work/RetroCore.o" "$work/RetroVulkanHost.o" "$work/NXShellMain.o" "$work/S2ArmRuntime.o" "$work/ThreeDSBridge.o" "$work/PS3Core.o" \
  -larchive -o "$binary"

printf 'GC_MOBILE_STAGE\t4\t正在准备 iOS 模拟器核心，首次生成需要下载\n'
if [[ "$sdk" == iphoneos ]]; then
  core_dir="${GAME_CENTER_IOS_CORE_DIR:-${XDG_CACHE_HOME:-$HOME/Library/Caches}/GameCenter/iOS-Cores}"
  bundled_core_dir="$root/build/ios-cores"
  [[ -d "$bundled_core_dir" ]] || bundled_core_dir="$root/iOSCores"
  /usr/bin/python3 - "$request/platforms.json" <<'PYMODULES' > "$work/modules"
import json, sys
for item in json.load(open(sys.argv[1])):
    if item.get("runtime") or item.get("id") in ("psp", "threeDS"):
        # Native runtimes (cemu/vita3k) and Manic EMU Azahar/PPSSPP are staged via fetch-ios-native.py.
        continue
    name = item["module"]
    if not name.endswith(".dylib"):
        raise SystemExit("原生核心缺少运行类型配置：" + name)
    print(name)
PYMODULES
  sort -u -o "$work/modules" "$work/modules"
  missing_core=0
  while IFS= read -r module; do
    [[ -n "$module" ]] || continue
    if [[ ! -s "$bundled_core_dir/$module" && ! -s "$core_dir/$module" ]]; then missing_core=1; fi
    if [[ "$module" == dolphin_libretro.dylib && ! -f "$core_dir/System/Wii/dolphin-emu/Sys/codehandler.bin" ]]; then missing_core=1; fi
  done < "$work/modules"
  if /usr/bin/python3 -c 'import json,sys; sys.exit(0 if any(p.get("id")=="psp" for p in json.load(open(sys.argv[1]))) else 1)' "$request/platforms.json"; then
    if [[ ! -d "$core_dir/System/PSP/PPSSPP/flash0" ]]; then missing_core=1; fi
  fi
  if [[ "$missing_core" == 1 && -z "${GAME_CENTER_IOS_CORE_DIR:-}" ]]; then
    /bin/zsh "$root/scripts/fetch-ios-cores.sh" "$core_dir"
  fi
  while IFS= read -r module; do
    printf 'GC_MOBILE_DETAIL\t正在嵌入 %s\n' "$module"
    if [[ -s "$bundled_core_dir/$module" ]]; then
      source="$bundled_core_dir/$module"
    else
      source="$core_dir/$module"
    fi
    platform="$(xcrun vtool -arch arm64 -show-build "$source")"
    if ! grep -Eq 'platform[[:space:]]+IOS$|LC_VERSION_MIN_IPHONEOS' <<< "$platform"; then
      echo "核心不是 iOS 真机二进制：$module" >&2
      exit 1
    fi
    name="${module%.dylib}"
    framework="$app/Frameworks/$name.framework"
    mkdir -p "$framework"
    cp "$source" "$framework/$name"
    chmod 755 "$framework/$name"
    /usr/libexec/PlistBuddy -c "Clear dict" \
      -c "Add CFBundleIdentifier string org.gamecenter.core.${name//_/-}" \
      -c "Add CFBundleExecutable string $name" -c 'Add CFBundlePackageType string FMWK' \
      -c 'Add CFBundleVersion string 1' -c 'Add CFBundleShortVersionString string 1.0' \
      "$framework/Info.plist"
  done < "$work/modules"
  if [[ -d "$core_dir/System" ]]; then
    ditto "$core_dir/System" "$app/CoreAssets"
  fi
  # Stage BIOS and console firmware from Game Center's managed SystemFiles store,
  # repo build/system-files, or local desktop emulators into CoreAssets/ so the
  # generated iOS IPA works out of the box without manual per-emulator imports.
  system_files="$root/build/system-files"
  [[ -d "$system_files" ]] || system_files="$root/../SystemFiles"
  /usr/bin/python3 - "$system_files" "$app/CoreAssets" <<'PYSYSFILES'
import hashlib, os, pathlib, shutil, subprocess, sys

repo_sys = pathlib.Path(sys.argv[1])
core_assets = pathlib.Path(sys.argv[2])
support = pathlib.Path.home() / "Library/Application Support"
gc_sys = support / "Game Center/SystemFiles"

def ditto_copy(src: pathlib.Path, dst: pathlib.Path):
    dst.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(["/usr/bin/ditto", str(src), str(dst)], check=True)

def valid_pup(p: pathlib.Path) -> bool:
    try:
        with p.open("rb") as f:
            return f.read(5) == b"SCEUF"
    except OSError:
        return False

# 1. PS1 BIOS -> CoreAssets/ps1/
ps1_canonical = {
    "8dd7d5296a650fac7319bce665a6a53c": "scph5500.bin",
    "490f666e1afb15b7362b407c39bd3050": "scph5501.bin",
    "490f666e1afb15b7362b406ed1cea246": "scph5501.bin",
    "32736f17079d0b2b7024407c39bd3050": "scph5502.bin",
    "924e392ed05558ffdb115408c263dccf": "scph1001.bin",
    "c53ca5908936d412331790f4426c6c33": "psxonpsp660.bin",
}
ps1_dirs = [
    gc_sys / "PS1BIOS",
    repo_sys / "PS1BIOS",
    support / "Game Center/CoreSystem/ps1",
    support / "DuckStation/bios",
]
ps1_dst = core_assets / "ps1"
ps1_written = set()
ps1_fallback_bins = []
for d in ps1_dirs:
    if not d.is_dir():
        continue
    for item in sorted(d.iterdir()):
        if not item.is_file() or item.suffix.lower() not in {".bin", ".rom"}:
            continue
        size = item.stat().st_size
        if not (128 * 1024 <= size <= 8 * 1024 * 1024):
            continue
        digest = hashlib.md5(item.read_bytes()).hexdigest()
        cname = ps1_canonical.get(digest)
        if cname and cname not in ps1_written:
            ps1_dst.mkdir(parents=True, exist_ok=True)
            shutil.copy2(item, ps1_dst / cname)
            ps1_written.add(cname)
        elif len(ps1_fallback_bins) < 6:
            ps1_fallback_bins.append(item)
if not ps1_written and ps1_fallback_bins:
    ps1_dst.mkdir(parents=True, exist_ok=True)
    for item in ps1_fallback_bins:
        target = ps1_dst / item.name.lower()
        if not target.exists():
            shutil.copy2(item, target)

# 2. PS2 BIOS -> CoreAssets/ps2/pcsx2/bios/
ps2_exts = {".bin", ".rom0", ".rom1", ".rom2", ".erom", ".mec", ".nvm"}
ps2_dst = core_assets / "ps2/pcsx2/bios"
explicit_ps2_dirs = [gc_sys / "PS2BIOS", repo_sys / "PS2BIOS"]
staged_ps2 = False
for d in explicit_ps2_dirs:
    if not d.is_dir():
        continue
    files = [f for f in sorted(d.iterdir()) if f.is_file() and f.suffix.lower() in ps2_exts]
    if any(f.suffix.lower() == ".bin" and f.stat().st_size >= 2 * 1024 * 1024 for f in files):
        ps2_dst.mkdir(parents=True, exist_ok=True)
        for f in files:
            shutil.copy2(f, ps2_dst / f.name)
        staged_ps2 = True
        break

if not staged_ps2:
    for d in [support / "PCSX2/bios", support / "Game Center/CoreSystem/ps2/pcsx2/bios"]:
        if not d.is_dir():
            continue
        files = [f for f in sorted(d.iterdir()) if f.is_file() and f.suffix.lower() in ps2_exts]
        main_bins = [f for f in files if f.suffix.lower() == ".bin" and 2 * 1024 * 1024 <= f.stat().st_size <= 8 * 1024 * 1024]
        if not main_bins:
            continue
        total_bytes = sum(f.stat().st_size for f in files)
        ps2_dst.mkdir(parents=True, exist_ok=True)
        if total_bytes <= 32 * 1024 * 1024:
            for f in files:
                shutil.copy2(f, ps2_dst / f.name)
        else:
            # Pick a compact multi-region subset instead of copying 100+ MB of duplicate dumps.
            chosen_bins = []
            seen_buckets = set()
            for b in main_bins:
                low = b.stem.lower()
                bucket = "jp" if ("10000" in low or "jp" in low or "j" in low[-2:]) else (
                    "us" if ("39001" in low or "70012" in low or "us" in low or "a" in low[-2:]) else (
                    "eu" if ("70004" in low or "eu" in low or "e" in low[-2:]) else "other"))
                if bucket not in seen_buckets or len(chosen_bins) < 2:
                    seen_buckets.add(bucket)
                    chosen_bins.append(b)
                if len(chosen_bins) >= 4:
                    break
            stems = {b.stem.lower() for b in chosen_bins}
            for f in files:
                if f in chosen_bins or f.stem.lower() in stems:
                    shutil.copy2(f, ps2_dst / f.name)
        break

# 3. Wii U keys -> CoreAssets/wiiu/
for wiiu_src in [gc_sys / "WiiU", repo_sys / "WiiU"]:
    if wiiu_src.is_dir():
        ditto_copy(wiiu_src, core_assets / "wiiu")
        break
cemu_keys = support / "Cemu/keys.txt"
if cemu_keys.is_file() and not (core_assets / "wiiu/keys.txt").is_file():
    (core_assets / "wiiu").mkdir(parents=True, exist_ok=True)
    shutil.copy2(cemu_keys, core_assets / "wiiu/keys.txt")

# 4. PS3 Firmware -> CoreAssets/ps3/ (prefer pre-extracted dev_flash for 0-second phone readiness)
ps3_flash_sources = [
    gc_sys / "PS3Firmware/dev_flash",
    repo_sys / "PS3Firmware/dev_flash",
    repo_sys / "PS3/dev_flash",
    support / "rpcs3/dev_flash",
]
staged_ps3 = False
for flash in ps3_flash_sources:
    if (flash / "vsh/module/vsh.self").is_file():
        print("GC_MOBILE_DETAIL\t正在内嵌已安装的 PS3 系统固件 (dev_flash)", flush=True)
        ditto_copy(flash, core_assets / "ps3/dev_flash")
        staged_ps3 = True
        break
if not staged_ps3:
    for pup_dir in [gc_sys / "PS3Firmware", repo_sys / "PS3Firmware", repo_sys / "PS3"]:
        if not pup_dir.is_dir():
            continue
        pups = [p for p in sorted(pup_dir.iterdir()) if p.is_file() and p.suffix.lower() == ".pup" and valid_pup(p)]
        if pups:
            print("GC_MOBILE_DETAIL\t正在内嵌 PS3 固件安装包 (PS3UPDAT.PUP)", flush=True)
            (core_assets / "ps3").mkdir(parents=True, exist_ok=True)
            shutil.copy2(pups[0], core_assets / "ps3/PS3UPDAT.PUP")
            break

# 5. PS Vita Firmware -> CoreAssets/psv/ (prefer vs0/os0/pd0/sa0 partitions + any supplementary .PUP)
psv_fs_sources = [
    gc_sys / "PSVFirmware",
    repo_sys / "PSVFirmware",
    support / "Vita3K/Vita3K/fs",
]
staged_psv_vs0 = False
staged_psv_pd0 = False
for fs_root in psv_fs_sources:
    vs0 = fs_root / "vs0"
    if vs0.is_dir() and any(x.name != ".DS_Store" for x in vs0.iterdir()):
        print("GC_MOBILE_DETAIL\t正在内嵌已安装的 PS Vita 系统固件分区", flush=True)
        for part in ("vs0", "os0", "pd0", "sa0"):
            part_src = fs_root / part
            if part_src.is_dir() and any(x.name != ".DS_Store" for x in part_src.iterdir()):
                ditto_copy(part_src, core_assets / "psv" / part)
                if part == "vs0":
                    staged_psv_vs0 = True
                elif part == "pd0":
                    staged_psv_pd0 = True
        break

for pup_dir in [gc_sys / "PSVFirmware", repo_sys / "PSVFirmware"]:
    if not pup_dir.is_dir():
        continue
    for pup in sorted(pup_dir.iterdir()):
        if not (pup.is_file() and pup.suffix.lower() == ".pup" and valid_pup(pup)):
            continue
        is_font = "PSP2" in pup.name.upper()
        if (is_font and not staged_psv_pd0) or (not is_font and not staged_psv_vs0):
            (core_assets / "psv").mkdir(parents=True, exist_ok=True)
            shutil.copy2(pup, core_assets / "psv" / pup.name)
PYSYSFILES
  native_runtimes=$(/usr/bin/python3 - "$request/platforms.json" <<'PYNATIVE'
import json, sys
platforms = json.load(open(sys.argv[1]))
wanted = {p["runtime"] for p in platforms if p.get("runtime") in {"cemu", "vita3k", "rpcs3"}}
if any(p.get("id") == "threeDS" for p in platforms):
    wanted.add("manic-azahar")
if any(p.get("id") == "psp" for p in platforms):
    wanted.add("manic-ppsspp")
# Stage manic-azahar/manic-ppsspp before cemu so MuffinEMU's newer MoltenVK 1.4.3 wins cleanly
# (required by Vita3KCore and Cemu Vulkan, and ABI-compatible with Azahar/PPSSPP).
order = ["manic-azahar", "manic-ppsspp", "cemu", "vita3k", "rpcs3"]
print(",".join(r for r in order if r in wanted))
PYNATIVE
)
  if [[ -n "$native_runtimes" ]]; then
    /usr/bin/python3 "$root/scripts/fetch-ios-native.py" "${GAME_CENTER_IOS_NATIVE_CACHE:-$HOME/Library/Caches/GameCenter/iOS-Native}" "$app" "$native_runtimes"
  fi
fi

# Compile after embedding the host so Game Center's icon takes precedence.
xcrun --sdk "$sdk" actool "$root/Mobile/Assets.xcassets" \
  --compile "$app" --platform "$sdk" --minimum-deployment-target 26.0 \
  --target-device iphone --target-device ipad --app-icon AppIcon \
  --output-partial-info-plist "$work/app-icon-info.plist"
/usr/bin/python3 - "$app/Info.plist" "$work/app-icon-info.plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], 'rb') as source:
    info = plistlib.load(source)
with open(sys.argv[2], 'rb') as source:
    info.update(plistlib.load(source))
with open(sys.argv[1], 'wb') as destination:
    plistlib.dump(info, destination)
PY

printf 'GC_MOBILE_STAGE\t5\t正在签名应用并校验核心\n'
identity="${GAME_CENTER_IOS_SIGN_IDENTITY:--}"
sign_args=(--force --sign "$identity")
if [[ -n "${GAME_CENTER_IOS_PROFILE:-}" ]]; then
  [[ "$identity" != - ]] || { echo "提供描述文件时，请同时设置 GAME_CENTER_IOS_SIGN_IDENTITY。" >&2; exit 1; }
  security cms -D -i "$GAME_CENTER_IOS_PROFILE" -o "$work/profile.plist"
  plutil -extract Entitlements xml1 -o "$work/entitlements.plist" "$work/profile.plist"
  application_id="$(plutil -extract application-identifier raw "$work/entitlements.plist")"
  bundle_id="${GAME_CENTER_IOS_BUNDLE_ID:-com.phoenixicarus.gamecenter.ios}"
  [[ "${application_id#*.}" == "$bundle_id" || "${application_id#*.}" == '*' ]] || {
    echo "描述文件不匹配 $bundle_id" >&2
    exit 1
  }
  plutil -replace application-identifier -string "${application_id%%.*}.$bundle_id" "$work/entitlements.plist"
  /usr/bin/python3 - "$work/entitlements.plist" <<'PY'
import plistlib, sys
path = sys.argv[1]
with open(path, "rb") as source:
    entitlements = plistlib.load(source)
entitlements["keychain-access-groups"] = [
    entitlements["application-identifier"] if item.endswith(".*") else item
    for item in entitlements.get("keychain-access-groups", [])
]
# Keep only the entitlements used by the application.
used = {"application-identifier", "com.apple.developer.team-identifier", "get-task-allow", "keychain-access-groups",
        "com.apple.developer.kernel.increased-memory-limit"}
with open(path, "wb") as output:
    plistlib.dump({key: value for key, value in entitlements.items() if key in used}, output)
PY
  plutil -replace CFBundleIdentifier -string "$bundle_id" "$app/Info.plist"
  cp "$GAME_CENTER_IOS_PROFILE" "$app/embedded.mobileprovision"
  app_sign_args=(--entitlements "$work/entitlements.plist")
else
  app_sign_args=()
  if [[ "$sdk" == iphoneos ]]; then
    # Preserve the official host's memory entitlement in the unsigned export.
    # A real device signature must use a profile authorizing this capability.
    /usr/bin/python3 - "$work/entitlements.plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], "wb") as output:
    plistlib.dump({"com.apple.developer.kernel.increased-memory-limit": True}, output)
PY
    app_sign_args=(--entitlements "$work/entitlements.plist")
  fi
fi
sign_pids=()
for framework in "$app"/Frameworks/*.framework; do
  [[ -d "$framework" ]] || continue
  codesign "${sign_args[@]}" "$framework" &
  sign_pids+=($!)
done
if [[ ${#sign_pids[@]} -gt 0 ]]; then
  for pid in "${sign_pids[@]}"; do
    wait "$pid"
  done
fi
if [[ ${#app_sign_args[@]} -gt 0 ]]; then
  codesign "${sign_args[@]}" "${app_sign_args[@]}" "$app"
else
  codesign "${sign_args[@]}" "$app"
fi
codesign --verify --deep --strict "$app"
printf 'GC_MOBILE_STAGE\t6\t正在压缩并写入输出目录\n'
if [[ "$sdk" == iphonesimulator ]]; then
  rm -rf "$output"
  ditto "$app" "$output"
else
  output_stage="$(mktemp "$(dirname "$output")/.game-center-ipa.XXXXXX")"
  trap 'rm -rf -- "$work"; rm -f -- "$output_stage"' EXIT
  ditto -c -k --norsrc --keepParent "$work/Payload" "$output_stage"
  chmod 644 "$output_stage"
  mv -f "$output_stage" "$output"
fi
