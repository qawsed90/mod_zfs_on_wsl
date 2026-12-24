<#
.SYNOPSIS
    Automated build script for ZFS kernel modules and packages (DEB/RPM) targeting WSL2 environments.

.DESCRIPTION
    This script automatically generates ZFS kernel modules and related packages (.deb / .rpm)
    tailored to the running kernel in a WSL2 (Windows Subsystem for Linux) environment.

    [Design Philosophy & Architecture]
    1. Cross-Container IPC Architecture
       When building ZFS Debian packages (.deb), Ubuntu toolchains handle packaging metadata while
       Azure Linux (Mariner) toolchains compile the kernel modules (.ko). This script bridges two
       containers via a shared host directory (`wslc_bridge`) and a PowerShell background job
       (Bridge Watcher) to transfer sources and build artifacts in real-time, enabling seamless
       cross-distribution builds.

    2. Toolchain Consistency & Reproducibility
       The script detects the host's active WSL2 kernel version, builds/extracts `kernel-devel` RPMs
       from matching kernel sources, and compiles ZFS against them. This avoids module loading errors
       caused by BTF/symbol mismatches or GCC version discrepancies.

    3. Idempotency & Skip Logic
       If target build artifacts (RPM/DEB) already exist in the output directory (`pkg_output`),
       the corresponding build steps are automatically skipped to minimize build times.

    [Execution Steps]
    - Pre-checks: Verify `wslc.exe`, container images, and detect active WSL kernel version.
    - STEP 1 [Kernel Build / Azure Linux]:
      Build `linux-headers` and `linux-image-dbg` DEBs (staged in Azure Linux, packaged in Ubuntu),
      and build `kernel-devel` and `kernel-debuginfo` RPMs when -BuildRpm is set.
    - STEP 2 [ZFS RPM Build / Azure Linux] (Only when -BuildRpm switch is set):
      Build ZFS RPM packages for Azure Linux using kernel-devel RPMs from STEP 1.
    - STEP 3 [ZFS DEB Build / Ubuntu Trigger -> Azure Linux Build]:
      - 3.1: Start the Bridge Watcher job and persistent Azure Linux container on the host.
      - 3.2: Trigger Debian package build in Ubuntu. Module compilation requests are offloaded to
             Azure Linux via `wslc_bridge`, and compiled artifacts (.ko) are returned to finalize the DEB.

.PARAMETER ZFS_TARGET
    ZFS source directory name or version tag to build. (Default: "zfs-2.4.4")

.PARAMETER BuildRpm
    Switch to enable building kernel and ZFS RPM packages (for Azure Linux / RHEL).
    If omitted, RPM building is skipped and only DEB packages are generated.

.PARAMETER UseTmpfs
    Switch or boolean to enable/disable mounting /tmp as tmpfs during build sessions.
    (Default: $true). Use -UseTmpfs:$false to disable tmpfs usage.

.EXAMPLE
    .\build_openzfs_for_wsl2.ps1
    Standard execution. Builds only ZFS 2.4.4 DEB packages using tmpfs for /tmp.

.EXAMPLE
    .\build_openzfs_for_wsl2.ps1 -BuildRpm
    Builds both ZFS 2.4.4 DEB and RPM packages.

.EXAMPLE
    .\build_openzfs_for_wsl2.ps1 -UseTmpfs:$false
    Builds ZFS DEB packages without using tmpfs (useful when RAM is limited).

.EXAMPLE
    .\build_openzfs_for_wsl2.ps1 -ZFS_TARGET "zfs-2.5.0" -BuildRpm
    Specifies ZFS version as zfs-2.5.0 and builds both DEB and RPM packages.
#>
param(
    [string]$ZFS_TARGET = "zfs-2.4.4",
    [switch]$BuildRpm,
    [bool]$UseTmpfs =$true
)

$ErrorActionPreference = "Stop"

# Check for the existence of wslc.exe
if (-not (Get-Command "wslc.exe" -ErrorAction SilentlyContinue)) {
    Write-Error "Error: wslc.exe was not found."
    exit 1
}

$IMAGE_AZURE_NAME = "wslkernelbuilder:3.0"
$AZURE_CONTAINER   = "Azure"

$IMAGE_UBUNTU_NAME = "ubuntubuilder:26.0"
$UBUNTU_CONTAINER  = "Ubuntu"

# Check for the existence of the container image
$imageExists = wslc.exe images -f "reference=$IMAGE_AZURE_NAME" -q 2>$null
if ([string]::IsNullOrWhiteSpace($imageExists)) {
    Write-Error "Error: Build container image '$IMAGE_AZURE_NAME' was not found. Please create the image and try again."
    exit 1
}

# Check Ubuntu image existence
$ubuntuImageExists = wslc.exe images -f "reference=$IMAGE_UBUNTU_NAME" -q 2>$null
if ([string]::IsNullOrWhiteSpace($ubuntuImageExists)) {
    Write-Error "Error: Build container image '$IMAGE_UBUNTU_NAME' not found. Please create the image and try again."
    exit 1
}

# Get running WSL kernel version (e.g., 6.18.40.1-microsoft-standard-WSL2 -> 6.18.40.1)
$wslKernelRelease = (wsl.exe --system uname -r 2>$null).Trim()
if ([string]::IsNullOrWhiteSpace($wslKernelRelease)) {
    Write-Error "Error: Failed to retrieve WSL kernel version via 'wsl --system uname -r'."
    exit 1
}
$K_VERSION = ($wslKernelRelease -split '-')[0]
$K_RELEASE = $wslKernelRelease
$K_RELEASE_LOWER = $K_RELEASE.ToLower()
$KERNEL_SRC_DIR = "WSL2-Linux-Kernel-linux-msft-wsl-$K_VERSION"
$ZFS_SRC_DIR = $ZFS_TARGET

$HOST_WORK_DIR = Get-Location
$HOST_PKG_DIR = Join-Path $HOST_WORK_DIR "pkg_output"
$HOST_RPM_DIR = Join-Path $HOST_PKG_DIR "rpm"
$HOST_DEB_DIR = Join-Path $HOST_PKG_DIR "deb"
$HOST_BRIDGE = Join-Path $HOST_WORK_DIR "wslc_bridge"

# Create directories
New-Item -ItemType Directory -Force -Path $HOST_RPM_DIR, $HOST_DEB_DIR, $HOST_BRIDGE | Out-Null

# Set default UID / GID to general 1000:1000 in Windows environment instead of Linux UID / GID
# Please adjust according to your environment as needed
$CURRENT_UID = 1000
$CURRENT_GID = 1000

# Common shell snippet: Extract kernel RPMs and setup /tmp/k-src_build structure
$extractKernelSrcSnippet = @"
# 1. Identify kernel RPM files in /host_rpm matching the exact kernel version ($K_VERSION)
DEVEL_RPM=`$(ls /host_rpm/kernel-devel-${K_VERSION}_*.rpm 2>/dev/null | head -n1)
DEBUGINFO_RPM=`$(ls /host_rpm/kernel-debuginfo-${K_VERSION}_*.rpm 2>/dev/null | head -n1)

if [ -z "`${DEVEL_RPM}" ] || [ -z "`${DEBUGINFO_RPM}" ]; then
	echo "Error: Required kernel RPMs were not found in /host_rpm."
	exit 1
fi

# 2. Extract cpio locally in container (/tmp)
TMP_EXTRACT=/tmp/k-src_extract
rm -rf "`${TMP_EXTRACT}"
mkdir -p "`${TMP_EXTRACT}"

cd "`${TMP_EXTRACT}"
rpm2cpio "`${DEVEL_RPM}" | cpio -idm > /dev/null 2>&1
rpm2cpio "`${DEBUGINFO_RPM}" | cpio -idm "*/vmlinux" > /dev/null 2>&1

KSRC_TMP=`$(ls -d "`${TMP_EXTRACT}"/usr/src/kernels/* 2>/dev/null | head -n1)
KVER=`$(basename "`${KSRC_TMP}")
echo "Detected Kernel Version from RPM: `${KVER}"

# 3. Copy kernel source into /tmp
LOCAL_KSRC=/tmp/k-src_build
rm -rf "`${LOCAL_KSRC}"
mkdir -p "`${LOCAL_KSRC}"
cp -rf "`${KSRC_TMP}"/* "`${LOCAL_KSRC}/"
find "`${TMP_EXTRACT}" -name vmlinux -exec cp -f {} "`${LOCAL_KSRC}/" \;

# Ensure .BTF matches the running kernel's exact type ordering (after verifying identical layouts)
if [ -r /sys/kernel/btf/vmlinux ] && command -v objcopy >/dev/null 2>&1; then
	if command -v pahole >/dev/null 2>&1; then
		pahole -E -F btf --sort /sys/kernel/btf/vmlinux > /tmp/btf_sys.sort
		pahole -E -F btf --sort "`${LOCAL_KSRC}/vmlinux" > /tmp/btf_built.sort
		if ! cmp -s /tmp/btf_sys.sort /tmp/btf_built.sort; then
			echo "Error: Struct layouts differ between running /sys/kernel/btf/vmlinux and built vmlinux." >&2
			rm -f /tmp/btf_sys.sort /tmp/btf_built.sort
			exit 1
		fi
		rm -f /tmp/btf_sys.sort /tmp/btf_built.sort
	fi
	objcopy --remove-section .BTF "`${LOCAL_KSRC}/vmlinux"
	objcopy --add-section .BTF=/sys/kernel/btf/vmlinux "`${LOCAL_KSRC}/vmlinux"
fi

export KSRC="`${LOCAL_KSRC}"
export KOBJ="`${LOCAL_KSRC}"

# 4. Create build and source structure in /tmp/lib/modules/`${KVER}/
TMP_MODULES_DIR="/tmp/lib/modules/`${KVER}"
rm -rf "`${TMP_MODULES_DIR}"
mkdir -p "`${TMP_MODULES_DIR}"
ln -snf "`${LOCAL_KSRC}" "`${TMP_MODULES_DIR}/build"
ln -snf "`${LOCAL_KSRC}" "`${TMP_MODULES_DIR}/source"

# Remove temporary extraction directory
rm -rf "`${TMP_EXTRACT}"
"@

# Common shell snippet: Extract kernel DEBs and setup /tmp/k-src_build structure
$extractKernelDebSnippet = @"
# 1. Identify kernel DEB files in /host_deb matching the exact kernel release ($K_RELEASE_LOWER)
HEADERS_DEB=`$(ls /host_deb/linux-headers-${K_RELEASE_LOWER}_${K_VERSION}-*.deb 2>/dev/null | head -n1)
DBG_DEB=`$(ls /host_deb/linux-image-${K_RELEASE_LOWER}-dbg_${K_VERSION}-*.deb 2>/dev/null | head -n1)

if [ -z "`${HEADERS_DEB}" ] || [ -z "`${DBG_DEB}" ]; then
	echo "Error: Required kernel DEBs (linux-headers / linux-image-dbg) were not found in /host_deb."
	exit 1
fi

# 2. Extract DEBs locally in container (/tmp)
TMP_EXTRACT=/tmp/k-src_extract
rm -rf "`${TMP_EXTRACT}"
mkdir -p "`${TMP_EXTRACT}"

extract_deb_data() {
	DEB_FILE="`$1"
	DEST_DIR="`$2"
	shift 2
	if command -v dpkg-deb >/dev/null 2>&1; then
		if [ "`$#" -eq 0 ]; then
			dpkg-deb -x "`${DEB_FILE}" "`${DEST_DIR}"
		else
			dpkg-deb --fsys-tarfile "`${DEB_FILE}" | tar -xf - -C "`${DEST_DIR}" "`$@"
		fi
	else
		DATA_MEM=`$(ar t "`${DEB_FILE}" | grep '^data\.tar' | head -n1)
		case "`${DATA_MEM}" in
			*.zst) ar p "`${DEB_FILE}" "`${DATA_MEM}" | zstd -dc  | tar -xf - -C "`${DEST_DIR}" "`$@" ;;
			*.xz)  ar p "`${DEB_FILE}" "`${DATA_MEM}" | xz -dc    | tar -xf - -C "`${DEST_DIR}" "`$@" ;;
			*.gz)  ar p "`${DEB_FILE}" "`${DATA_MEM}" | gzip -dc  | tar -xf - -C "`${DEST_DIR}" "`$@" ;;
			*.bz2) ar p "`${DEB_FILE}" "`${DATA_MEM}" | bzip2 -dc | tar -xf - -C "`${DEST_DIR}" "`$@" ;;
			*.tar) ar p "`${DEB_FILE}" "`${DATA_MEM}"             | tar -xf - -C "`${DEST_DIR}" "`$@" ;;
			*) echo "Error: Unsupported .deb data member '`${DATA_MEM}' in `${DEB_FILE}." >&2; exit 1 ;;
		esac
	fi
}

extract_deb_data "`${HEADERS_DEB}" "`${TMP_EXTRACT}"
extract_deb_data "`${DBG_DEB}" "`${TMP_EXTRACT}" --wildcards '*/vmlinux'

KSRC_TMP=`$(ls -d "`${TMP_EXTRACT}"/usr/src/linux-headers-* 2>/dev/null | head -n1)
if [ -z "`${KSRC_TMP}" ]; then
	echo "Error: Failed to locate usr/src/linux-headers-* inside `${HEADERS_DEB}."
	exit 1
fi
KVER=`$(basename "`${KSRC_TMP}" | sed 's/^linux-headers-//')
echo "Detected Kernel Version from DEB: `${KVER}"

# 3. Copy kernel headers/build artifacts into /tmp/k-src_build (including dotfiles like .config)
LOCAL_KSRC=/tmp/k-src_build
rm -rf "`${LOCAL_KSRC}"
mkdir -p "`${LOCAL_KSRC}"
cp -a "`${KSRC_TMP}/." "`${LOCAL_KSRC}/"

VMLINUX_BIN=`$(find "`${TMP_EXTRACT}/usr/lib/debug" -name vmlinux -type f 2>/dev/null | head -n1)
if [ -z "`${VMLINUX_BIN}" ]; then
	echo "Error: Failed to locate vmlinux inside `${DBG_DEB}."
	exit 1
fi
cp -f "`${VMLINUX_BIN}" "`${LOCAL_KSRC}/vmlinux"

# Ensure .BTF matches the running kernel's exact type ordering (after verifying identical layouts)
if [ -r /sys/kernel/btf/vmlinux ] && command -v objcopy >/dev/null 2>&1; then
	if command -v pahole >/dev/null 2>&1; then
		pahole -E -F btf --sort /sys/kernel/btf/vmlinux > /tmp/btf_sys.sort
		pahole -E -F btf --sort "`${LOCAL_KSRC}/vmlinux" > /tmp/btf_built.sort
		if ! cmp -s /tmp/btf_sys.sort /tmp/btf_built.sort; then
			echo "Error: Struct layouts differ between running /sys/kernel/btf/vmlinux and built vmlinux." >&2
			rm -f /tmp/btf_sys.sort /tmp/btf_built.sort
			exit 1
		fi
		rm -f /tmp/btf_sys.sort /tmp/btf_built.sort
	fi
	objcopy --remove-section .BTF "`${LOCAL_KSRC}/vmlinux"
	objcopy --add-section .BTF=/sys/kernel/btf/vmlinux "`${LOCAL_KSRC}/vmlinux"
fi

export KSRC="`${LOCAL_KSRC}"
export KOBJ="`${LOCAL_KSRC}"

# 4. Create build and source structure in /tmp/lib/modules/`${KVER}/
TMP_MODULES_DIR="/tmp/lib/modules/`${KVER}"
rm -rf "`${TMP_MODULES_DIR}"
mkdir -p "`${TMP_MODULES_DIR}"
ln -snf "`${LOCAL_KSRC}" "`${TMP_MODULES_DIR}/build"
ln -snf "`${LOCAL_KSRC}" "`${TMP_MODULES_DIR}/source"

# Remove temporary extraction directory
rm -rf "`${TMP_EXTRACT}"
"@

Write-Host "=========================================="
Write-Host " STEP 1: Kernel Build (wslc session 1)"
Write-Host "=========================================="

# Extract version string from KERNEL_SRC_DIR (e.g., WSL2-Linux-Kernel-linux-msft-wsl-6.18.40.1 -> 6.18.40.1)
$K_VER_STRING =$KERNEL_SRC_DIR -split '-' | Select-Object -Last 1

# Check for existing kernel-devel RPM and kernel DEB files matching the current kernel version
$develRpm = Get-ChildItem -Path $HOST_RPM_DIR -Filter "kernel-devel-${K_VER_STRING}_*.rpm" -ErrorAction SilentlyContinue
$debugInfoRpm = Get-ChildItem -Path $HOST_RPM_DIR -Filter "kernel-debuginfo-${K_VER_STRING}_*.rpm" -ErrorAction SilentlyContinue
$existingHeadersDeb = Get-ChildItem -Path $HOST_DEB_DIR -Filter "linux-headers-${K_RELEASE_LOWER}_${K_VER_STRING}-*.deb" -ErrorAction SilentlyContinue
$existingDbgDeb = Get-ChildItem -Path $HOST_DEB_DIR -Filter "linux-image-${K_RELEASE_LOWER}-dbg_${K_VER_STRING}-*.deb" -ErrorAction SilentlyContinue

$needKernelRpm = $BuildRpm -and (-not ($develRpm -and $debugInfoRpm))
$needKernelDeb = -not ($existingHeadersDeb -and $existingDbgDeb)

if (-not $needKernelRpm -and -not $needKernelDeb) {
    Write-Host "Skipping Kernel build because matching kernel packages already exist."
} else {
    if ($needKernelDeb) {
        Remove-Item -Path "$HOST_BRIDGE\*" -Recurse -Force -ErrorAction SilentlyContinue
    }
    $buildKdebFlag = if ($needKernelDeb) { "1" } else { "0" }
    $buildKrpmFlag = if ($needKernelRpm) { "1" } else { "0" }
    $step1Script = @"
set -xe

rm -rf /tmp/build_kernel /tmp/kdeb_stage
mkdir -p /tmp/build_kernel /tmp/kdeb_stage
tar xfz /host_src/${KERNEL_SRC_DIR}.tar.gz -C /tmp/build_kernel

cd /tmp/build_kernel/${KERNEL_SRC_DIR}
zcat /proc/config.gz > .config
make olddefconfig LOCALVERSION=

if [ "${buildKdebFlag}" = "1" ]; then
    make -j`$(nproc) all LOCALVERSION=

    cat << 'EOF_STAGE' > /tmp/stage_kdeb.sh
#!/bin/sh
set -eu

STAGE_ROOT="/tmp/kdeb_stage"
HDR_STAGE="`${STAGE_ROOT}/headers"
DBG_STAGE="`${STAGE_ROOT}/dbg"

echo "`${KERNELRELEASE}" > "`${STAGE_ROOT}/kernel.release"

# 1. Stage linux-headers (force CC=HOSTCC so install-extmod-build never rebuilds host tools)
mkdir -p "`${HDR_STAGE}/usr/src/linux-headers-`${KERNELRELEASE}"
CC="`${HOSTCC}" "`${srctree}/scripts/package/install-extmod-build" "`${HDR_STAGE}/usr/src/linux-headers-`${KERNELRELEASE}"
cp -f .config "`${HDR_STAGE}/usr/src/linux-headers-`${KERNELRELEASE}/.config"
[ -f System.map ] && cp -f System.map "`${HDR_STAGE}/usr/src/linux-headers-`${KERNELRELEASE}/System.map"
mkdir -p "`${HDR_STAGE}/lib/modules/`${KERNELRELEASE}"
ln -snf "/usr/src/linux-headers-`${KERNELRELEASE}" "`${HDR_STAGE}/lib/modules/`${KERNELRELEASE}/build"
ln -snf "/usr/src/linux-headers-`${KERNELRELEASE}" "`${HDR_STAGE}/lib/modules/`${KERNELRELEASE}/source"

# 2. Stage linux-image-dbg (vmlinux + .ko debug symbols via Azure3 readelf/objcopy)
mkdir -p "`${DBG_STAGE}/usr/lib/debug/lib/modules/`${KERNELRELEASE}"
cp -f vmlinux "`${DBG_STAGE}/usr/lib/debug/lib/modules/`${KERNELRELEASE}/vmlinux"
mkdir -p "`${DBG_STAGE}/usr/lib/debug/boot"
ln -snf "../lib/modules/`${KERNELRELEASE}/vmlinux" "`${DBG_STAGE}/usr/lib/debug/boot/vmlinux-`${KERNELRELEASE}"
ln -snf "lib/modules/`${KERNELRELEASE}/vmlinux" "`${DBG_STAGE}/usr/lib/debug/vmlinux-`${KERNELRELEASE}"

if grep -q "^CONFIG_MODULES=y" include/config/auto.conf && [ -f modules.order ]; then
	while read -r mod; do
		mod="`${mod%.o}.ko"
		[ -f "`${mod}" ] || continue
		dbg="`${DBG_STAGE}/usr/lib/debug/lib/modules/`${KERNELRELEASE}/kernel/`${mod}"
		buildid=`$("`${READELF}" -n "`${mod}" | sed -n 's@^.*Build ID: \(..\)\(.*\)@\1/\2@p' | head -n1)
		mkdir -p "`${dbg%/*}"
		"`${OBJCOPY}" --only-keep-debug "`${mod}" "`${dbg}"
		if [ -n "`${buildid}" ]; then
			link="`${DBG_STAGE}/usr/lib/debug/.build-id/`${buildid}.debug"
			mkdir -p "`${link%/*}"
			ln -snf --relative "`${dbg}" "`${link}"
		fi
	done < modules.order
fi
EOF_STAGE
    chmod +x /tmp/stage_kdeb.sh

    make -s run-command LOCALVERSION= KBUILD_RUN_COMMAND="sh /tmp/stage_kdeb.sh"
    tar -cf /host_bridge/kdeb_stage.tar -C /tmp/kdeb_stage .
fi

if [ "${buildKrpmFlag}" = "1" ]; then
    make -j`$(nproc) binrpm-pkg LOCALVERSION=
    cp rpmbuild/RPMS/`$(uname -m)/*.rpm /host_rpm/
fi
"@

    $step1TmpfsArgs = @()
    if ($UseTmpfs) {
        $step1TmpfsArgs = @("--tmpfs", "/tmp:exec,rw,size=16g,mode=1777")
    }

    wslc.exe run --rm -u "${CURRENT_UID}:${CURRENT_GID}" `
        $step1TmpfsArgs `
        --volume="${HOST_WORK_DIR}:/host_src" `
        --volume="${HOST_RPM_DIR}:/host_rpm" `
        --volume="${HOST_BRIDGE}:/host_bridge" `
        -w /tmp `
        $IMAGE_AZURE_NAME `
        sh -c $step1Script

    if ($LASTEXITCODE -ne 0) {
        Write-Error "Error: STEP 1 (Azure3 kernel build) failed with exit code $LASTEXITCODE."
        exit $LASTEXITCODE
    }

    if ($needKernelDeb) {
        $step1bScript = @"
set -xe

WORK_DIR="/tmp/kdeb_pkg"
STAGE_DIR="`${WORK_DIR}/stage"
rm -rf "`${WORK_DIR}"
mkdir -p "`${STAGE_DIR}" "`${WORK_DIR}/debian"

tar -xpf /host_bridge/kdeb_stage.tar -C "`${STAGE_DIR}"

KVER=`$(cat "`${STAGE_DIR}/kernel.release" | tr -d '[:space:]')
KVER_LOWER=`$(echo "`${KVER}" | tr '[:upper:]' '[:lower:]')
PKG_VERSION="${K_VERSION}-1"
DEB_ARCH=`$(dpkg --print-architecture)

HDR_PKG="linux-headers-`${KVER_LOWER}"
DBG_PKG="linux-image-`${KVER_LOWER}-dbg"

cd "`${WORK_DIR}"

DEB_DATE=`$(date -R)
cat << EOF > debian/changelog
linux-upstream (`${PKG_VERSION}) unstable; urgency=medium

  * Custom WSL2 kernel headers and debug symbols for `${KVER}.

 -- Custom WSL2 Builder <builder@local>  `${DEB_DATE}
EOF

cat << EOF > debian/copyright
This package contains Linux kernel headers and debugging symbols compiled
with the Azure Linux toolchain for WSL2 (`${KVER}).
Licensed under the GNU General Public License version 2 (GPL-2.0).
EOF

cat << EOF > debian/control
Source: linux-upstream
Section: kernel
Priority: optional
Maintainer: Custom WSL2 Builder <builder@local>
Standards-Version: 4.5.0

Package: `${HDR_PKG}
Architecture: `${DEB_ARCH}
Section: kernel
Priority: optional
Description: Linux kernel headers for `${KVER}
 This package provides kernel header files and build scripts for `${KVER},
 compiled with the Azure Linux toolchain for WSL2.

Package: `${DBG_PKG}
Architecture: `${DEB_ARCH}
Section: debug
Priority: optional
Description: Linux kernel debugging symbols for `${KVER}
 This package provides debugging symbols (vmlinux and .debug files) for `${KVER},
 compiled with the Azure Linux toolchain for WSL2.
EOF

build_deb_pkg() {
	PKG_NAME="`$1"
	SRC_SUBDIR="`$2"
	PKG_DIR="`${WORK_DIR}/debian/`${PKG_NAME}"

	rm -rf "`${PKG_DIR}"
	mkdir -p "`${PKG_DIR}"
	cp -a "`${STAGE_DIR}/`${SRC_SUBDIR}/." "`${PKG_DIR}/"

	mkdir -p "`${PKG_DIR}/usr/share/doc/`${PKG_NAME}"
	cp -f debian/copyright "`${PKG_DIR}/usr/share/doc/`${PKG_NAME}/copyright"
	cp -f debian/changelog "`${PKG_DIR}/usr/share/doc/`${PKG_NAME}/changelog.Debian"
	gzip -n -9 -f "`${PKG_DIR}/usr/share/doc/`${PKG_NAME}/changelog.Debian"

	chmod -R go-w,a+rX,ug-s "`${PKG_DIR}"

	mkdir -m 755 -p "`${PKG_DIR}/DEBIAN"
	(
		cd "`${PKG_DIR}"
		find . -type f ! -path './DEBIAN/*' -printf '%P\0' | xargs -0 -r md5sum > DEBIAN/md5sums
	)
	chmod 644 "`${PKG_DIR}/DEBIAN/md5sums"

	dpkg-gencontrol -p"`${PKG_NAME}" -P"`${PKG_DIR}"
	dpkg-deb --root-owner-group --build "`${PKG_DIR}" "/host_deb/`${PKG_NAME}_`${PKG_VERSION}_`${DEB_ARCH}.deb"
}

build_deb_pkg "`${HDR_PKG}" "headers"
build_deb_pkg "`${DBG_PKG}" "dbg"
"@

        wslc.exe run --rm -u "${CURRENT_UID}:${CURRENT_GID}" `
            $step1TmpfsArgs `
            --volume="${HOST_DEB_DIR}:/host_deb" `
            --volume="${HOST_BRIDGE}:/host_bridge" `
            -w /tmp `
            $IMAGE_UBUNTU_NAME `
            sh -c $step1bScript

        if ($LASTEXITCODE -ne 0) {
            Write-Error "Error: STEP 1 (Ubuntu kernel DEB packaging) failed with exit code $LASTEXITCODE."
            exit $LASTEXITCODE
        }

        Remove-Item -Path "$HOST_BRIDGE\*" -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host "=========================================="
Write-Host " STEP 2: ZFS RPM Build (wslc session 2)"
Write-Host "=========================================="

# Extract version string from ZFS_SRC_DIR (e.g., zfs-2.4.4 -> 2.4.4)
$Z_VER_STRING =$ZFS_SRC_DIR -split '-' | Select-Object -Last 1

# Check for existing zfs RPM files matching the current kernel version
$existingZfsRpm = Get-ChildItem -Path $HOST_RPM_DIR -Filter "*zfs-*$Z_VER_STRING*${K_VER_STRING}_*.rpm" -ErrorAction SilentlyContinue

if (-not $BuildRpm) {
    Write-Host "Skipping ZFS RPM build because -BuildRpm switch was not specified."
} elseif ($existingZfsRpm) {
    Write-Host "Skipping ZFS RPM build because matching zfs RPM already exists in $HOST_RPM_DIR."
} else {
    $step2Script = @"
set -e

$extractKernelSrcSnippet

# 5. Extract ZFS source and configure
rm -rf /tmp/build_zfs
mkdir -p /tmp/build_zfs
tar xfz /host_src/${ZFS_SRC_DIR}.tar.gz -C /tmp/build_zfs

cd /tmp/build_zfs/${ZFS_SRC_DIR}

# Rewrite prefix path check to /tmp/lib/modules/...
sed -i 's|`${prefix}/lib/modules/`${kernel}/|/tmp/lib/modules/`${kernel}/|g' scripts/kmodtool

# Replace hyphens with underscores in kernel release strings across RPM spec directives to prevent RPM naming and syntax errors.
sed -i '/^\s*\(Provides\|Requires\|BuildRequires\|%package\|%post\|%description\|%files\)/s/`${kernel_uname_r}/`${kernel_uname_r\/\/-\/_}/g' scripts/kmodtool

# Additional adjustments such as Mariner support
sed -i 's/\(alpine|arch|artix|debian|gentoo|ubuntu\))/\1|azurelinux)/' configure

./configure \
	--prefix=/usr \
	--sysconfdir=/etc \
	--libdir=/lib \
	--includedir=/usr/include \
	--datarootdir=/usr/share \
	--enable-linux-builtin=no \
	--with-linux="`${LOCAL_KSRC}" \
	--with-linux-obj="`${LOCAL_KSRC}" \
	--with-vendor=azurelinux

# 6. Build RPM
make -j1 rpm-utils rpm-kmod

cp -f *.rpm /host_rpm/

"@

    $step2TmpfsArgs = @()
    if ($UseTmpfs) {
        $step2TmpfsArgs = @("--tmpfs", "/tmp:exec,rw,mode=1777")
    }

    wslc.exe run --rm -u "${CURRENT_UID}:${CURRENT_GID}" `
        $step2TmpfsArgs `
        --volume="${HOST_WORK_DIR}:/host_src" `
        --volume="${HOST_RPM_DIR}:/host_rpm" `
        -w /tmp `
        $IMAGE_AZURE_NAME `
        sh -c $step2Script

    if ($LASTEXITCODE -ne 0) {
        Write-Error "Error: STEP 2 (ZFS RPM build) failed with exit code $LASTEXITCODE."
        exit $LASTEXITCODE
    }
}

Write-Host "=========================================="
Write-Host " STEP 3: ZFS DEB Build (wslc session 3)"
Write-Host "=========================================="

$Z_VER_STRING = ($ZFS_SRC_DIR -split '-')[-1]
$existingDeb  = Get-ChildItem -Path $HOST_DEB_DIR -Filter "*zfs-*$Z_VER_STRING*${K_VER_STRING}-*.deb" -ErrorAction SilentlyContinue

if ($existingDeb) {
    Write-Host "Skipping ZFS DEB build because matching DEB already exists in $HOST_DEB_DIR."
} else {
    # Clean up previous bridge temporary files
    Remove-Item -Path "$HOST_BRIDGE\*" -Recurse -Force -ErrorAction SilentlyContinue

    # ==========================================
    # Launch & Prepare Azure3 Persistent Container
    # ==========================================
    Write-Host "=========================================="
    Write-Host " [Host] Starting build container ($AZURE_CONTAINER)..."
    Write-Host "=========================================="
    wslc.exe rm -f $AZURE_CONTAINER 2>$null
    $azureTmpfsArgs = @()
    if ($UseTmpfs) {
        $azureTmpfsArgs = @("--tmpfs", "/tmp:exec,rw,mode=1777")
    }
    wslc.exe run -d -u "${CURRENT_UID}:${CURRENT_GID}" `
        $azureTmpfsArgs `
        --volume="${HOST_DEB_DIR}:/host_deb" `
        --volume="${HOST_BRIDGE}:/host_bridge" `
        --name $AZURE_CONTAINER $IMAGE_AZURE_NAME tail -f /dev/null
    if ($LASTEXITCODE -ne 0) {
        Write-Error "Error: Failed to start build container '$AZURE_CONTAINER'."
        exit $LASTEXITCODE
    }

    # ==========================================
    # STEP 3.1: Define & Start Background Watcher Job
    # ==========================================
    Write-Host "=========================================="
    Write-Host " [Host] Starting bridge watcher job in background..."
    Write-Host "  Trigger side: $UBUNTU_CONTAINER ($IMAGE_UBUNTU_NAME)"
    Write-Host "  Build side  : $AZURE_CONTAINER ($IMAGE_AZURE_NAME)"
    Write-Host "=========================================="

    $bridgeScript = {
        param($bridgeDir,$azureContainer,$zfsSrcDir)

        $jobFile  = Join-Path $bridgeDir "build.job"
        $doneFile = Join-Path $bridgeDir "build.done"
        $failFile = Join-Path $bridgeDir "build.failed"

        while ($true) {
            if (Test-Path $jobFile) {
                Remove-Item -Force -ErrorAction SilentlyContinue $doneFile, $failFile, (Join-Path $bridgeDir "artifacts.tar")
                try {
                    # 1. Extract shared source from /host_bridge into Azure3 /tmp
                    wslc.exe exec -w /tmp $azureContainer sh -c "rm -rf /tmp/$zfsSrcDir && mkdir -p /tmp/$zfsSrcDir && tar -xf /host_bridge/zfs_src.tar -C /tmp/$zfsSrcDir"
                    if ($LASTEXITCODE -ne 0) { throw "Failed to extract zfs_src.tar on Azure3." }

                    # 2. Run make modules in Azure3 container (GCC + BTF generation)
                    wslc.exe exec -w "/tmp/$zfsSrcDir" $azureContainer sh -c "stdbuf -oL -eL /usr/bin/make -j`$(nproc) -C /tmp/$zfsSrcDir/module modules > /host_bridge/make_modules.log 2>&1"
                    if ($LASTEXITCODE -ne 0) { throw "Failed to execute make modules on Azure3." }

                    # 3. Extract artifacts (.ko, Module.symvers, modules.order) directly to /host_bridge
                    wslc.exe exec -w "/tmp/$zfsSrcDir" $azureContainer sh -c "find module -type f \( -name '*.ko' -o -name 'Module.symvers' -o -name 'modules.order' \) | tar -cf /host_bridge/artifacts.tar -T -"
                    if ($LASTEXITCODE -ne 0) { throw "Failed to create artifacts.tar." }

                    # x. Debug: Output entire build directory in Azure3 to host
                    #$cmdAzureDebug = "wslc.exe exec $azureContainer sh -c `"tar -czf - -C /tmp/$zfsSrcDir .`" > `"$bridgeDir/azure3_debug.tar.gz`""
                    #cmd.exe /c $cmdAzureDebug

                    # 4. Signal success AFTER artifacts.tar is fully created
                    Remove-Item -Force $jobFile
                    New-Item -ItemType File -Force -Path $doneFile | Out-Null
                } catch {
                    # Output internal state of Azure3 even on error
                    #$cmdAzureDebug = "wslc.exe exec $azureContainer sh -c `"tar -czf - -C /tmp/$zfsSrcDir .`" > `"$bridgeDir/azure3_debug.tar.gz`""
                    #cmd.exe /c $cmdAzureDebug 2>$null

                    Remove-Item -Force -ErrorAction SilentlyContinue $jobFile
                    New-Item -ItemType File -Force -Path $failFile | Out-Null
                }
            }
            Start-Sleep -Milliseconds 250
        }
    }

    # Start background job
    $watcherJob = Start-Job -ScriptBlock $bridgeScript -ArgumentList $HOST_BRIDGE,$AZURE_CONTAINER,$ZFS_SRC_DIR
    Start-Sleep -Milliseconds 500
    if ($watcherJob.State -ne "Running") {
        $jobErr = Receive-Job -Job $watcherJob -ErrorAction SilentlyContinue
        Write-Error "Error: Failed to start bridge watcher job (State: $($watcherJob.State))`n$jobErr"
        exit 1
    }

    try {
        Write-Host " [Azure] Preparing kernel headers (/tmp/k-src_build) from *.deb..."
        $azurePrepScript = ("set -e`n$extractKernelDebSnippet" -replace "`r`n", "`n")
        wslc.exe exec $AZURE_CONTAINER sh -c $azurePrepScript
        if ($LASTEXITCODE -ne 0) {
            Write-Error "Error: Failed to extract kernel DEBs in $AZURE_CONTAINER."
            exit $LASTEXITCODE
        }

        Write-Host "=========================================="
        Write-Host " STEP 3.2: Running ZFS DEB Build ($UBUNTU_CONTAINER Trigger -> $AZURE_CONTAINER Build)"
        Write-Host "=========================================="

        $stepDebScript = @"
set -e

$extractKernelDebSnippet

# 2. Extract ZFS source and run configure
rm -rf /tmp/`${ZFS_SRC_DIR} && mkdir -p /tmp/`${ZFS_SRC_DIR}
tar xfz /host_src/`${ZFS_SRC_DIR}.tar.gz -C /tmp/`${ZFS_SRC_DIR} --strip-components=1
cd /tmp/`${ZFS_SRC_DIR}

# Apply patch (lowercase KVERS in contrib/debian/rules.in)
#
# WHY THIS PATCH IS NEEDED:
# 1. Debian packaging rules strictly require package names and version fields to be in lowercase.
#    Since WSL2 kernel release strings contain uppercase letters (e.g., "microsoft-standard-WSL2"),
#    they must be lowercased during package generation to avoid dpkg validation errors.
# 2. In this cross-container build architecture, actual kernel module compilation must be offloaded
#    from the Ubuntu container to the Azure container.
#
# WHAT THIS PATCH DOES:
# 1. Introduces KVERS_LOWER to ensure all generated Debian control and package filenames use lowercase kernel versions.
# 2. Replaces the local 'make modules' invocation with an IPC bridge process:
#    - Archives ZFS/kernel sources to the shared /host_bridge directory.
#    - Signals the host watcher job by creating 'build.job'.
#    - Polls for completion ('build.done') from the Azure build container.
#    - Extracts the compiled artifacts (.ko files) back into the working directory upon completion.
patch -p0 << 'EOF'
--- contrib/debian/rules.in
+++ contrib/debian/rules.in
@@ -13,8 +13,9 @@
 ifndef KVERS
 KVERS=`$(shell uname -r)
 endif
+KVERS_LOWER=`$(shell echo `$(KVERS) | tr '[:upper:]' '[:lower:]')
 
-non_epoch_version=`$(shell echo `$(KVERS) | perl -pe 's/^\d+://')
+non_epoch_version=`$(shell echo `$(KVERS) | perl -pe 's/^\d+://; `$`$_ = lc')
 PACKAGE=openzfs-zfs
 pmodules = `$(PACKAGE)-modules-`$(non_epoch_version)
 
@@ -172,9 +173,10 @@
 override_dh_prep-deb-files:
 	for templ in `$(wildcard `$(CURDIR)/debian/*_KVERS_*.in); do \
 		sed -e 's/##KVERS##/`$(KVERS)/g ; s/#KVERS#/`$(KVERS)/g ; s/_KVERS_/`$(KVERS)/g ; s/##KDREV##/`$(KDREV)/g ; s/#KDREV#/`$(KDREV)/g ; s/_KDREV_/`$(KDREV)/g ; s/_ARCH_/`$(DEB_HOST_ARCH)/' \
-		< `$`$templ > ``echo `$`$templ | sed -e 's/_KVERS_/`$(KVERS)/g ; s/_ARCH_/`$(DEB_HOST_ARCH)/g ; s/\.in`$$//'`` ; \
+		< `$`$templ > ``echo `$`$templ | sed -e 's/_KVERS_/`$(KVERS_LOWER)/g ; s/_ARCH_/`$(DEB_HOST_ARCH)/g ; s/\.in`$`$//'`` ; \
 	done
-	sed -e 's/##KVERS##/`$(KVERS)/g ; s/#KVERS#/`$(KVERS)/g ; s/_KVERS_/`$(KVERS)/g ; s/##KDREV##/`$(KDREV)/g ; s/#KDREV#/`$(KDREV)/g ; s/_KDREV_/`$(KDREV)/g ; s/_ARCH_/`$(DEB_HOST_ARCH)/g' \
+	sed -e 's/##KVERS##/`$(KVERS)/g ; s/#KVERS#/`$(KVERS)/g ; s/_KVERS_/`$(KVERS_LOWER)/g ; s/##KDREV##/`$(KDREV)/g ; s/#KDREV#/`$(KDREV)/g ; s/_KDREV_/`$(KDREV)/g ; s/_ARCH_/`$(DEB_HOST_ARCH)/g' \
 	< debian/control.modules.in > debian/control
+	sed -i -E 's/linux-image-[^,]+(\s*\|\s*raspberrypi-kernel)?\s*,?//g' debian/control

 override_dh_configure_modules: override_dh_configure_modules_stamp
@@ -190,7 +192,29 @@
        dh_testroot
        dh_prep

-	`$(MAKE) `$(NJOBS) -C `$(CURDIR)/module modules
+	@echo "[Trigger] Exporting source archives to shared area..."
+	tar -cf /host_bridge/zfs_src.tar -C `$(CURDIR) .
+	@echo "[Trigger] Issuing build request (build.job) to host..."
+	rm -f /host_bridge/build.done /host_bridge/build.failed
+	touch /host_bridge/build.job
+	while true; do \
+		if [ -f /host_bridge/build.done ]; then \
+			echo '#' ; \
+			echo "[Trigger] Module build completed on Azure3."; \
+			break; \
+		fi; \
+		if [ -f /host_bridge/build.failed ]; then \
+			echo '#' ; \
+			echo "[ERROR] Build on Azure3 failed." >&2; \
+			cat /host_bridge/make_modules.log >&2; \
+			exit 1; \
+		fi; \
+		echo -n '#' ; \
+		sleep 1; \
+	done
+	cat /host_bridge/make_modules.log
+	@echo "[Trigger] Extracting build artifacts..."
+	tar -xf /host_bridge/artifacts.tar -C `$(CURDIR)
EOF

./configure \
	--prefix=/usr \
	--sysconfdir=/etc \
	--libdir=/lib \
	--includedir=/usr/include \
	--datarootdir=/usr/share \
	--enable-linux-builtin=no \
	--with-linux="`${LOCAL_KSRC}" \
	--with-linux-obj="`${LOCAL_KSRC}" \
	--with-vendor=ubuntu

# 3. Create packages (Azure3 module build is automatically triggered via rules.in)
#trap 'echo "[Debug] Archiving current directory to /host_bridge/debug_zfs.tar.gz..."; tar -czf /host_bridge/debug_zfs.tar.gz -C /tmp/`${ZFS_SRC_DIR} . 2>/dev/null || true' EXIT

make -j`$(nproc) KSRC=/tmp/k-src_build KOBJ=/tmp/k-src_build native-deb-utils native-deb-kmod
cp -f ../*.deb /host_deb/

"@

        $currentJob = Get-Job -Id $watcherJob.Id
        Write-Host " [Host] Current watcher job state: $($currentJob.State)"

        $stepDebTmpfsArgs = @()
        if ($UseTmpfs) {
            $stepDebTmpfsArgs = @("--tmpfs", "/tmp:exec,rw,mode=1777")
        }

        wslc.exe run --rm -i -u "${CURRENT_UID}:${CURRENT_GID}" `
            $stepDebTmpfsArgs `
            -e ZFS_SRC_DIR="$ZFS_SRC_DIR" `
            --volume="${HOST_WORK_DIR}:/host_src" `
            --volume="${HOST_DEB_DIR}:/host_deb" `
            --volume="${HOST_BRIDGE}:/host_bridge" `
            -w /tmp `
            $IMAGE_UBUNTU_NAME sh -c $stepDebScript

        if ($LASTEXITCODE -ne 0) {
            Write-Error "Error: STEP 3 (ZFS DEB build) failed with exit code $LASTEXITCODE."
            exit $LASTEXITCODE
        }

    } finally {
        # ==========================================
        # Post-processing: Stop Background Watcher Job
        # ==========================================
        Write-Host "=========================================="
        Write-Host " Cleanup: Stopping watcher job and containers..."
        Write-Host "=========================================="
        Stop-Job $watcherJob -ErrorAction SilentlyContinue
        Remove-Job $watcherJob -ErrorAction SilentlyContinue
        Remove-Item -Path "$HOST_BRIDGE\*" -Recurse -Force -ErrorAction SilentlyContinue
        wslc.exe rm -f $AZURE_CONTAINER 2>$null
    }
}

Write-Host "=========================================="
Write-Host " All build processes completed successfully!"
Write-Host " Output packages are saved in:"
Write-Host "   RPMs: $HOST_RPM_DIR"
Write-Host "   DEBs: $HOST_DEB_DIR"
Write-Host "=========================================="
