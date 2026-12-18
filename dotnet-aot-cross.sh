#!/usr/bin/env bash
# dotnet-aot-cross: builds a C# project as a Native AOT Windows exe on Linux, with no Windows machine,
# Wine or Visual Studio. .NET's own ILCompiler makes the object file; LLVM's lld-link links it
# against Microsoft's C runtime and Windows SDK import libraries, which xwin downloads from
# Microsoft once into a cache (they're never put in the Nix store or a binary cache).
#
#   dotnet-aot-cross <project.csproj | dir> [--output <dir>] [--arch x64|arm64] [-- <dotnet publish args>]
#
#       Publishes the project for win-<arch> (default x64) into <dir> (default
#       bin/aot/win-<arch> beside the project). Extra arguments after -- go to `dotnet publish`.
#
# Using it means accepting Microsoft's license for the CRT and Windows SDK
# (https://go.microsoft.com/fwlink/?LinkId=2086102): set DOTNET_AOT_CROSS_ACCEPT_LICENSE=1, or pass
# --accept-license.
#
# Environment:
#   DOTNET_AOT_CROSS_SDK_DIR      where the CRT and SDK go (default ${XDG_CACHE_HOME:-~/.cache}/dotnet-aot-cross)
#   DOTNET_AOT_CROSS_SDK_VERSION  Windows SDK version (default 10.0.22621; xwin can't splat 10.0.26100 yet)
set -euo pipefail

usage() { sed -n '/^# dotnet-aot-cross:/,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }

project='' output='' arch=x64 accept=${DOTNET_AOT_CROSS_ACCEPT_LICENSE:-0}
while [ $# -gt 0 ]; do
  case $1 in
    -h|--help) usage; exit 0 ;;
    --output) output=$2; shift 2 ;;
    --arch) arch=$2; shift 2 ;;
    --accept-license) accept=1; shift ;;
    --) shift; break ;;
    -*) echo "dotnet-aot-cross: unknown option $1" >&2; exit 2 ;;
    *) [ -z "$project" ] || { echo "dotnet-aot-cross: one project only" >&2; exit 2; }; project=$1; shift ;;
  esac
done
[ -n "$project" ] || { usage >&2; exit 2; }
case $arch in
  x64) xarch=x86_64 ;;
  arm64) xarch=aarch64 ;;
  *) echo "dotnet-aot-cross: --arch is x64 or arm64, not $arch" >&2; exit 2 ;;
esac
[ "$accept" = 1 ] || {
  echo "dotnet-aot-cross: this downloads Microsoft's CRT and Windows SDK. Accept their license" >&2
  echo "  (https://go.microsoft.com/fwlink/?LinkId=2086102) with --accept-license or DOTNET_AOT_CROSS_ACCEPT_LICENSE=1." >&2
  exit 2
}

if [ -d "$project" ]; then dir=$project; else dir=$(dirname "$project"); fi
output=${output:-$dir/bin/aot/win-$arch}

version=${DOTNET_AOT_CROSS_SDK_VERSION:-10.0.22621}
root=${DOTNET_AOT_CROSS_SDK_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/dotnet-aot-cross}
sdk=$root/$version-$xarch
if [ ! -f "$sdk/.done" ]; then
  echo "Downloading the Windows SDK $version and CRT for $xarch into $sdk (once)..." >&2
  rm -rf "$sdk" "$sdk.part"
  # The libraries' many case variants (Kernel32.lib, KERNEL32.lib) are symlinks, which lld-link
  # needs because Windows code names them in any case.
  xwin --accept-license --arch "$xarch" --sdk-version "$version" --cache-dir "$root/downloads" \
    splat --output "$sdk.part"
  rm -rf "$root/downloads"
  touch "$sdk.part/.done"
  mv "$sdk.part" "$sdk"
fi

LIB="$sdk/crt/lib/$xarch;$sdk/sdk/lib/um/$xarch;$sdk/sdk/lib/ucrt/$xarch"
export LIB DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1

# Windows code names import libraries in any case (Synchronization.lib), but xwin's case variants
# don't cover every spelling. Each library has an all-lowercase copy, so this wrapper lowercases
# bare library names, in the arguments and in the response file the ILCompiler targets pass.
linker=$root/lld-link
cat > "$linker.part" <<WRAP
#!$(command -v bash)
set -euo pipefail
lower() { sed -E 's#^("?)([A-Za-z0-9_.+-]+\.[Ll][Ii][Bb])("?)\r?\$#\1\L\2\3#; s#^("?/DEFAULTLIB:)([^/]*)\$#\1\L\2#I'; }
args=()
for a in "\$@"; do
  case \$a in
    @*) lower < "\${a#@}" > "\${a#@}.lower"; args+=("@\${a#@}.lower") ;;
    *) args+=("\$(printf '%s\n' "\$a" | lower)") ;;
  esac
done
exec "$(command -v lld-link)" /ignore:4099 "\${args[@]}"
WRAP
chmod +x "$linker.part"
mv "$linker.part" "$linker"

# The ILCompiler that .NET 8 and 9 restore from NuGet is a generic Linux binary. NixOS can't run
# it until it uses Nix's dynamic linker and libraries. (nixpkgs ships a ready one for 10 and up.)
dotnet restore "$project" -r "win-$arch" -p:PublishAot=true "$@"
packages=${NUGET_PACKAGES:-$HOME/.nuget/packages}
find "$packages" -path '*/runtime.linux-*.microsoft.dotnet.ilcompiler/*/tools/*' -type f \
  \( -name ilc -o -name '*.so' \) 2>/dev/null | while read -r f; do
  if [ "$(basename "$f")" = ilc ]; then patchelf --set-interpreter "$DOTNET_AOT_CROSS_LD" "$f"; fi
  patchelf --set-rpath "$DOTNET_AOT_CROSS_RPATH:$(dirname "$f")" "$f"
done

# DisableUnsupportedError lifts .NET's Windows-only check for win-* AOT; IlcUseEnvironmentalTools
# skips its search for Visual Studio and uses CppLinker and LIB instead. SourceLink is off because
# lld-link has no /SOURCELINK.
dotnet publish "$project" -c Release -r "win-$arch" -o "$output" \
  -p:PublishAot=true \
  -p:DisableUnsupportedError=true \
  -p:IlcUseEnvironmentalTools=true \
  -p:CppLinker="$linker" \
  -p:EnableSourceLink=false \
  "$@"

echo "Built $(find "$output" -maxdepth 1 -name '*.exe' -printf '%f ' 2>/dev/null)into $output" >&2
