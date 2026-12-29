<#
.SYNOPSIS
    Automated build script for ZFS kernel modules and packages (DEB/RPM) targeting WSL2 environments.

.DESCRIPTION
    This script automatically generates ZFS kernel modules and related packages (.deb / .rpm)
    tailored to the running kernel in a WSL2 (Windows Subsystem for Linux) environment.

    [Design Philosophy & Architecture]
    1. Sequential Cross-Container Build Architecture
       When building ZFS Debian packages (.deb), Azure Linux (Mariner) toolchains configure and
       compile the kernel modules (.ko), while Ubuntu toolchains build userspace packages and
       assemble all Debian packages (.deb). Intermediate kernel module artifacts are handed off
       sequentially via the shared host directory (`wslc_bridge`), keeping toolchains consistent
       without background polling.

    2. Toolchain Consistency & Reproducibility
       The script detects the host's active WSL2 kernel version, builds a reusable kbuild archive
       (`kbuild-${K_RELEASE}.tar`) from matching kernel sources, verifies and synchronizes `.BTF`
       against `/sys/kernel/btf/vmlinux`, and compiles ZFS against it. This avoids module loading
       errors caused by BTF/symbol mismatches or GCC version discrepancies.

    3. Idempotency & Skip Logic
       If target build artifacts (`kbuild` archive / RPM / DEB) already exist in `pkg_output`,
       the corresponding build steps are automatically skipped to minimize build times.

    [Execution Steps]
    - Pre-checks: Verify `wslc.exe`, container images, and detect active WSL kernel version.
    - STEP 1 [Kernel Build / Azure Linux]:
      Build and export the reusable `kbuild-${K_RELEASE}.tar` archive (`pkg_output/kbuild`),
      and build `kernel-devel` and `kernel-debuginfo` RPMs when -BuildRpm is set.
    - STEP 2 [ZFS RPM Build / Azure Linux] (Only when -BuildRpm switch is set):
      Build ZFS RPM packages for Azure Linux using `kbuild-${K_RELEASE}.tar` from STEP 1.
    - STEP 3 [ZFS DEB Build / Azure Linux Build -> Ubuntu Packaging]:
      - 3.1: Configure and compile ZFS kernel modules (.ko) in Azure Linux and archive artifacts
             to `wslc_bridge`.
      - 3.2: Build ZFS userspace DEBs and package the pre-built kernel modules (.ko) into DEBs in
             Ubuntu.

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
$KERNEL_SRC_DIR = "WSL2-Linux-Kernel-linux-msft-wsl-$K_VERSION"
$ZFS_SRC_DIR = $ZFS_TARGET

$HOST_WORK_DIR = Get-Location
$HOST_PKG_DIR = Join-Path $HOST_WORK_DIR "pkg_output"
$HOST_RPM_DIR = Join-Path $HOST_PKG_DIR "rpm"
$HOST_DEB_DIR = Join-Path $HOST_PKG_DIR "deb"
$HOST_KBUILD_DIR = Join-Path $HOST_PKG_DIR "kbuild"
$KBUILD_TAR = Join-Path $HOST_KBUILD_DIR "kbuild-${K_RELEASE}.tar"
$HOST_BRIDGE = Join-Path $HOST_WORK_DIR "wslc_bridge"

# Create directories
New-Item -ItemType Directory -Force -Path $HOST_RPM_DIR, $HOST_DEB_DIR, $HOST_KBUILD_DIR, $HOST_BRIDGE | Out-Null

# Set default UID / GID to general 1000:1000 in Windows environment instead of Linux UID / GID
# Please adjust according to your environment as needed
$CURRENT_UID = 1000
$CURRENT_GID = 1000

# Common shell snippet: Extract kbuild tarball and setup /tmp/k-src_build structure
$extractKbuildSnippet = @'
# 1. Identify kbuild tarball in /host_kbuild matching the exact kernel release ($K_RELEASE)
KBUILD_TAR="/host_kbuild/kbuild-${K_RELEASE}.tar"

if [ ! -f "${KBUILD_TAR}" ]; then
	echo "Error: Required kbuild archive '${KBUILD_TAR}' was not found."
	exit 1
fi

# 2. Extract kbuild archive locally in container (/tmp)
TMP_EXTRACT=/tmp/k-src_extract
LOCAL_KSRC=/tmp/k-src_build
rm -rf "${TMP_EXTRACT}" "${LOCAL_KSRC}"
mkdir -p "${TMP_EXTRACT}"

tar -xf "${KBUILD_TAR}" -C "${TMP_EXTRACT}"

if [ ! -f "${TMP_EXTRACT}/kernel.release" ] || [ ! -d "${TMP_EXTRACT}/build" ]; then
	echo "Error: Invalid kbuild archive '${KBUILD_TAR}' (missing kernel.release or build/)."
	exit 1
fi
KVER=$(tr -d '[:space:]' < "${TMP_EXTRACT}/kernel.release")
if [ -z "${KVER}" ]; then
	echo "Error: Empty kernel.release in '${KBUILD_TAR}'."
	exit 1
fi
echo "Detected Kernel Version from kbuild archive: ${KVER}"

mv "${TMP_EXTRACT}/build" "${LOCAL_KSRC}"
rm -rf "${TMP_EXTRACT}"

# 3. Ensure .BTF matches the running kernel's exact type ordering (after verifying identical layouts)
if [ -r /sys/kernel/btf/vmlinux ] && command -v objcopy >/dev/null 2>&1; then
	if command -v pahole >/dev/null 2>&1; then
		pahole -E -F btf --sort /sys/kernel/btf/vmlinux > /tmp/btf_sys.sort
		pahole -E -F btf --sort "${LOCAL_KSRC}/vmlinux" > /tmp/btf_built.sort
		if ! cmp -s /tmp/btf_sys.sort /tmp/btf_built.sort; then
			echo "Error: Struct layouts differ between running /sys/kernel/btf/vmlinux and built vmlinux." >&2
			rm -f /tmp/btf_sys.sort /tmp/btf_built.sort
			exit 1
		fi
		rm -f /tmp/btf_sys.sort /tmp/btf_built.sort
	fi
	objcopy --remove-section .BTF "${LOCAL_KSRC}/vmlinux"
	objcopy --add-section .BTF=/sys/kernel/btf/vmlinux "${LOCAL_KSRC}/vmlinux"
fi

export KSRC="${LOCAL_KSRC}"
export KOBJ="${LOCAL_KSRC}"

# 4. Create build and source structure in /tmp/lib/modules/${KVER}/
TMP_MODULES_DIR="/tmp/lib/modules/${KVER}"
rm -rf "${TMP_MODULES_DIR}"
mkdir -p "${TMP_MODULES_DIR}"
ln -snf "${LOCAL_KSRC}" "${TMP_MODULES_DIR}/build"
ln -snf "${LOCAL_KSRC}" "${TMP_MODULES_DIR}/source"
'@

Write-Host "=========================================="
Write-Host " STEP 1: Kernel Build (wslc session 1)"
Write-Host "=========================================="

# Extract version string from KERNEL_SRC_DIR (e.g., WSL2-Linux-Kernel-linux-msft-wsl-6.18.40.1 -> 6.18.40.1)
$K_VER_STRING =$KERNEL_SRC_DIR -split '-' | Select-Object -Last 1

# Check for existing kernel-devel RPMs and kbuild archive matching the current kernel version
$develRpm = Get-ChildItem -Path $HOST_RPM_DIR -Filter "kernel-devel-${K_VER_STRING}_*.rpm" -ErrorAction SilentlyContinue
$debugInfoRpm = Get-ChildItem -Path $HOST_RPM_DIR -Filter "kernel-debuginfo-${K_VER_STRING}_*.rpm" -ErrorAction SilentlyContinue

$needKernelRpm = $BuildRpm -and (-not ($develRpm -and $debugInfoRpm))
$needKbuild = -not (Test-Path -LiteralPath $KBUILD_TAR)

if (-not $needKernelRpm -and -not $needKbuild) {
    Write-Host "Skipping Kernel build because matching kbuild archive (and RPMs if requested) already exist."
} else {
    $buildKbuildFlag = if ($needKbuild) { "1" } else { "0" }
    $buildKrpmFlag = if ($needKernelRpm) { "1" } else { "0" }
    $step1Script = @'
set -xe

rm -rf /tmp/build_kernel /tmp/kbuild_stage
mkdir -p /tmp/build_kernel /tmp/kbuild_stage
tar xfz /host_src/${KERNEL_SRC_DIR}.tar.gz -C /tmp/build_kernel

cd /tmp/build_kernel/${KERNEL_SRC_DIR}
zcat /proc/config.gz > .config
make olddefconfig LOCALVERSION=

if [ "${BUILD_KBUILD}" = "1" ]; then
    make -j$(nproc) all LOCALVERSION=
fi

if [ "${BUILD_KBUILD}" = "1" ]; then
    cat << 'EOF_KBUILD' > /tmp/stage_kbuild.sh
#!/bin/sh
set -eu

KBUILD_STAGE="/tmp/kbuild_stage"
KBUILD_DEST="${KBUILD_STAGE}/build"

echo "${KERNELRELEASE}" > "${KBUILD_STAGE}/kernel.release"
mkdir -p "${KBUILD_DEST}"
CC="${HOSTCC}" "${srctree}/scripts/package/install-extmod-build" "${KBUILD_DEST}"
cp -f .config "${KBUILD_DEST}/.config"
[ -f System.map ] && cp -f System.map "${KBUILD_DEST}/System.map"
cp -f vmlinux "${KBUILD_DEST}/vmlinux"
EOF_KBUILD
    chmod +x /tmp/stage_kbuild.sh

    make -s run-command LOCALVERSION= KBUILD_RUN_COMMAND="sh /tmp/stage_kbuild.sh"
    tar -cf "/host_kbuild/kbuild-${K_RELEASE}.tar.tmp" -C /tmp/kbuild_stage .
    mv -f "/host_kbuild/kbuild-${K_RELEASE}.tar.tmp" "/host_kbuild/kbuild-${K_RELEASE}.tar"
fi

if [ "${BUILD_KRPM}" = "1" ]; then
    make -j$(nproc) binrpm-pkg LOCALVERSION=
    cp rpmbuild/RPMS/$(uname -m)/*.rpm /host_rpm/
fi
'@

    $step1TmpfsArgs = @()
    if ($UseTmpfs) {
        $step1TmpfsArgs = @("--tmpfs", "/tmp:exec,rw,size=16g,mode=1777")
    }

    wslc.exe run --rm -u "${CURRENT_UID}:${CURRENT_GID}" `
        $step1TmpfsArgs `
        -e KERNEL_SRC_DIR="$KERNEL_SRC_DIR" `
        -e K_RELEASE="$K_RELEASE" `
        -e BUILD_KBUILD="$buildKbuildFlag" `
        -e BUILD_KRPM="$buildKrpmFlag" `
        --volume="${HOST_WORK_DIR}:/host_src" `
        --volume="${HOST_RPM_DIR}:/host_rpm" `
        --volume="${HOST_KBUILD_DIR}:/host_kbuild" `
        -w /tmp `
        $IMAGE_AZURE_NAME `
        sh -c ($step1Script -replace "`r`n", "`n")

    if ($LASTEXITCODE -ne 0) {
        Write-Error "Error: STEP 1 (Azure3 kernel build) failed with exit code $LASTEXITCODE."
        exit $LASTEXITCODE
    }
}

Write-Host "=========================================="
Write-Host " STEP 2: ZFS RPM Build (wslc session 2)"
Write-Host "=========================================="

# Extract version string from ZFS_SRC_DIR (e.g., zfs-2.4.4 -> 2.4.4)
$Z_VER_STRING =$ZFS_SRC_DIR -split '-' | Select-Object -Last 1

# Check for existing zfs RPM files matching the current kernel version
$existingZfsRpm = Get-ChildItem -Path $HOST_RPM_DIR -Filter "*zfs-*$K_VER_STRING*${Z_VER_STRING}-*.rpm" -ErrorAction SilentlyContinue

if (-not $BuildRpm) {
    Write-Host "Skipping ZFS RPM build because -BuildRpm switch was not specified."
} elseif ($existingZfsRpm) {
    Write-Host "Skipping ZFS RPM build because matching zfs RPM already exists in $HOST_RPM_DIR."
} else {
    $step2Script = "set -e`n`n$extractKbuildSnippet`n`n" + @'
# 5. Extract ZFS source and configure
rm -rf /tmp/build_zfs
mkdir -p /tmp/build_zfs
tar xfz /host_src/${ZFS_SRC_DIR}.tar.gz -C /tmp/build_zfs

cd /tmp/build_zfs/${ZFS_SRC_DIR}

# Rewrite prefix path check to /tmp/lib/modules/...
sed -i 's|${prefix}/lib/modules/${kernel}/|/tmp/lib/modules/${kernel}/|g' scripts/kmodtool

# Replace hyphens with underscores in kernel release strings across RPM spec directives to prevent RPM naming and syntax errors.
sed -i '/^\s*\(Provides\|Requires\|BuildRequires\|%package\|%post\|%description\|%files\)/s/${kernel_uname_r}/${kernel_uname_r\/\/-\/_}/g' scripts/kmodtool

# Additional adjustments such as Mariner support
sed -i 's/\(alpine|arch|artix|debian|gentoo|ubuntu\))/\1|azurelinux)/' configure

./configure \
	--prefix=/usr \
	--sysconfdir=/etc \
	--libdir=/lib \
	--includedir=/usr/include \
	--datarootdir=/usr/share \
	--enable-linux-builtin=no \
	--with-linux="${LOCAL_KSRC}" \
	--with-linux-obj="${LOCAL_KSRC}" \
	--with-vendor=azurelinux

# 6. Build RPM
make -j1 rpm-utils rpm-kmod

cp -f *.rpm /host_rpm/

'@

    $step2TmpfsArgs = @()
    if ($UseTmpfs) {
        $step2TmpfsArgs = @("--tmpfs", "/tmp:exec,rw,mode=1777")
    }

    wslc.exe run --rm -u "${CURRENT_UID}:${CURRENT_GID}" `
        $step2TmpfsArgs `
        -e K_RELEASE="$K_RELEASE" `
        -e ZFS_SRC_DIR="$ZFS_SRC_DIR" `
        --volume="${HOST_WORK_DIR}:/host_src" `
        --volume="${HOST_RPM_DIR}:/host_rpm" `
        --volume="${HOST_KBUILD_DIR}:/host_kbuild" `
        -w /tmp `
        $IMAGE_AZURE_NAME `
        sh -c ($step2Script -replace "`r`n", "`n")

    if ($LASTEXITCODE -ne 0) {
        Write-Error "Error: STEP 2 (ZFS RPM build) failed with exit code $LASTEXITCODE."
        exit $LASTEXITCODE
    }
}

Write-Host "=========================================="
Write-Host " STEP 3: ZFS DEB Build (wslc session 3)"
Write-Host "=========================================="

$Z_VER_STRING = ($ZFS_SRC_DIR -split '-')[-1]
$existingDeb  = Get-ChildItem -Path $HOST_DEB_DIR -Filter "*zfs-*$K_VER_STRING*${Z_VER_STRING}-*.deb" -ErrorAction SilentlyContinue

if ($existingDeb) {
    Write-Host "Skipping ZFS DEB build because matching DEB already exists in $HOST_DEB_DIR."
} else {
    # Clean up previous bridge temporary files
    Remove-Item -Path "$HOST_BRIDGE\*" -Recurse -Force -ErrorAction SilentlyContinue

    $step3TmpfsArgs = @()
    if ($UseTmpfs) {
        $step3TmpfsArgs = @("--tmpfs", "/tmp:exec,rw,mode=1777")
    }

    try {
        Write-Host "=========================================="
        Write-Host " STEP 3.1: Configuring & Building ZFS Kernel Modules ($IMAGE_AZURE_NAME)"
        Write-Host "=========================================="

        $step3aScript = "set -e`n`n$extractKbuildSnippet`n`n" + @'
rm -rf "/tmp/${ZFS_SRC_DIR}" && mkdir -p "/tmp/${ZFS_SRC_DIR}"
tar xfz "/host_src/${ZFS_SRC_DIR}.tar.gz" -C "/tmp/${ZFS_SRC_DIR}" --strip-components=1
cd "/tmp/${ZFS_SRC_DIR}"

./configure \
	--prefix=/usr \
	--sysconfdir=/etc \
	--libdir=/lib \
	--includedir=/usr/include \
	--datarootdir=/usr/share \
	--enable-linux-builtin=no \
	--with-config=kernel \
	--with-linux="${LOCAL_KSRC}" \
	--with-linux-obj="${LOCAL_KSRC}" \
	--with-vendor=ubuntu

[ -x scripts/make_gitrev.sh ] && sh scripts/make_gitrev.sh
make -j$(nproc) -C module modules
find module -type f \( -name '*.ko' -o -name 'Module.symvers' -o -name 'modules.order' \) | tar -cf /host_bridge/artifacts.tar -T -
'@

        wslc.exe run --rm -u "${CURRENT_UID}:${CURRENT_GID}" `
            $step3TmpfsArgs `
            -e K_RELEASE="$K_RELEASE" `
            -e ZFS_SRC_DIR="$ZFS_SRC_DIR" `
            --volume="${HOST_WORK_DIR}:/host_src" `
            --volume="${HOST_KBUILD_DIR}:/host_kbuild" `
            --volume="${HOST_BRIDGE}:/host_bridge" `
            -w /tmp `
            $IMAGE_AZURE_NAME `
            sh -c ($step3aScript -replace "`r`n", "`n")

        if ($LASTEXITCODE -ne 0) {
            Write-Error "Error: STEP 3.1 (Azure3 ZFS module build) failed with exit code $LASTEXITCODE."
            exit $LASTEXITCODE
        }

        Write-Host "=========================================="
        Write-Host " STEP 3.2: Packaging ZFS DEBs ($IMAGE_UBUNTU_NAME)"
        Write-Host "=========================================="

        $step3bScript = @'
set -e

rm -rf "/tmp/${ZFS_SRC_DIR}" && mkdir -p "/tmp/${ZFS_SRC_DIR}"
tar xfz "/host_src/${ZFS_SRC_DIR}.tar.gz" -C "/tmp/${ZFS_SRC_DIR}" --strip-components=1
cd "/tmp/${ZFS_SRC_DIR}"

# Apply patch (lowercase KVERS in contrib/debian/rules.in and consume pre-built module artifacts)
patch -p0 << 'EOF'
--- contrib/debian/rules.in
+++ contrib/debian/rules.in
@@ -13,8 +13,9 @@
 ifndef KVERS
 KVERS=$(shell uname -r)
 endif
+KVERS_LOWER=$(shell echo $(KVERS) | tr '[:upper:]' '[:lower:]')
 
-non_epoch_version=$(shell echo $(KVERS) | perl -pe 's/^\d+://')
+non_epoch_version=$(shell echo $(KVERS) | perl -pe 's/^\d+://; $$_ = lc')
 PACKAGE=openzfs-zfs
 pmodules = $(PACKAGE)-modules-$(non_epoch_version)
 
@@ -172,8 +173,9 @@
 override_dh_prep-deb-files:
 	for templ in $(wildcard $(CURDIR)/debian/*_KVERS_*.in); do \
 		sed -e 's/##KVERS##/$(KVERS)/g ; s/#KVERS#/$(KVERS)/g ; s/_KVERS_/$(KVERS)/g ; s/##KDREV##/$(KDREV)/g ; s/#KDREV#/$(KDREV)/g ; s/_KDREV_/$(KDREV)/g ; s/_ARCH_/$(DEB_HOST_ARCH)/' \
-		< $$templ > `echo $$templ | sed -e 's/_KVERS_/$(KVERS)/g ; s/_ARCH_/$(DEB_HOST_ARCH)/g ; s/\.in$$//'` ; \
+		< $$templ > `echo $$templ | sed -e 's/_KVERS_/$(KVERS_LOWER)/g ; s/_ARCH_/$(DEB_HOST_ARCH)/g ; s/\.in$$//'` ; \
 	done
-	sed -e 's/##KVERS##/$(KVERS)/g ; s/#KVERS#/$(KVERS)/g ; s/_KVERS_/$(KVERS)/g ; s/##KDREV##/$(KDREV)/g ; s/#KDREV#/$(KDREV)/g ; s/_KDREV_/$(KDREV)/g ; s/_ARCH_/$(DEB_HOST_ARCH)/g' \
+	sed -e 's/##KVERS##/$(KVERS)/g ; s/#KVERS#/$(KVERS)/g ; s/_KVERS_/$(KVERS_LOWER)/g ; s/##KDREV##/$(KDREV)/g ; s/#KDREV#/$(KDREV)/g ; s/_KDREV_/$(KDREV)/g ; s/_ARCH_/$(DEB_HOST_ARCH)/g' \
 	< debian/control.modules.in > debian/control
+	sed -i -E 's/linux-image-[^,]+(\s*\|\s*raspberrypi-kernel)?\s*,?//g' debian/control
 
@@ -185,11 +187,11 @@
 		--with-linux-obj=$(KOBJ)
 	touch override_dh_configure_modules_stamp
 
-override_dh_binary-modules: override_dh_prep-deb-files override_dh_configure_modules
+override_dh_binary-modules: override_dh_prep-deb-files
 	dh_testdir
 	dh_testroot
 	dh_prep
 
-	$(MAKE) $(NJOBS) -C $(CURDIR)/module modules
+	tar -xf /host_bridge/artifacts.tar -C $(CURDIR)
 
 	dh_install -p${pmodules}
EOF

./configure \
	--prefix=/usr \
	--sysconfdir=/etc \
	--libdir=/lib \
	--includedir=/usr/include \
	--datarootdir=/usr/share \
	--enable-linux-builtin=no \
	--with-config=user \
	--with-vendor=ubuntu

make -j$(nproc) native-deb-utils
make -j$(nproc) native-deb-kmod
cp -f ../*.deb /host_deb/
'@

        wslc.exe run --rm -i -u "${CURRENT_UID}:${CURRENT_GID}" `
            $step3TmpfsArgs `
            -e ZFS_SRC_DIR="$ZFS_SRC_DIR" `
            --volume="${HOST_WORK_DIR}:/host_src" `
            --volume="${HOST_DEB_DIR}:/host_deb" `
            --volume="${HOST_BRIDGE}:/host_bridge" `
            -w /tmp `
            $IMAGE_UBUNTU_NAME sh -c ($step3bScript -replace "`r`n", "`n")

        if ($LASTEXITCODE -ne 0) {
            Write-Error "Error: STEP 3.2 (Ubuntu ZFS DEB packaging) failed with exit code $LASTEXITCODE."
            exit $LASTEXITCODE
        }

    } finally {
        Remove-Item -Path "$HOST_BRIDGE\*" -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host "=========================================="
Write-Host " All build processes completed successfully!"
Write-Host " Output packages are saved in:"
Write-Host "   RPMs: $HOST_RPM_DIR"
Write-Host "   DEBs: $HOST_DEB_DIR"
Write-Host "   Kbuild: $HOST_KBUILD_DIR"
Write-Host "=========================================="
