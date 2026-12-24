Name:           m5-x86-containers
Version:        1.0
Release:        1%{?dist}
Summary:        x86-64 programs and containers on a Mac with 16 KB pages
License:        MIT
ExclusiveArch:  aarch64
Source0:        %{name}-%{version}.tar.gz
BuildRequires:  gcc
BuildRequires:  make
BuildRequires:  systemd-rpm-macros
Requires:       qemu-user-static-x86
Requires:       python3
Requires:       policycoreutils
Requires(post): qemu-user-static-x86 python3 policycoreutils systemd
Recommends:     podman
%global debug_package %{nil}

%description
Fedora's QEMU runs x86 programs in containers, but many of them crash on kernels
with 16 KB pages. This package registers a copy of Fedora's QEMU that asks the
Aurora kernel for 4 KB pages when it starts, and keeps x86-64 addresses below 2^47.
QEMU's own code is unchanged, and the copy is made again after every QEMU update.

  m5-x86 status   shows whether it is in use
  m5-x86 test     runs eleven official container images

%prep
%autosetup

%build
%make_build CC=gcc

%install
install -Dm755 m5-x86 %{buildroot}%{_bindir}/m5-x86
install -Dm755 -t %{buildroot}%{_libexecdir}/m5-x86 add-start-hook update-qemu
install -Dm644 -t %{buildroot}%{_libexecdir}/m5-x86 start-hook-x86_64 start-hook-i386
install -Dm644 binfmt.conf %{buildroot}%{_binfmtdir}/zzzz-m5-x86.conf
touch %{buildroot}%{_libexecdir}/m5-x86/qemu-{x86_64,i386}

%triggerin -- qemu-user-static-x86
%{_libexecdir}/m5-x86/update-qemu || :

%preun
if [ $1 -eq 0 ]; then
  for n in m5-x86_64 m5-i386 m5-i486; do
    [ ! -e /proc/sys/fs/binfmt_misc/$n ] || echo -1 > /proc/sys/fs/binfmt_misc/$n || :
  done
fi

%files
%{_bindir}/m5-x86
%dir %{_libexecdir}/m5-x86
%{_libexecdir}/m5-x86/add-start-hook
%{_libexecdir}/m5-x86/update-qemu
%{_libexecdir}/m5-x86/start-hook-x86_64
%{_libexecdir}/m5-x86/start-hook-i386
%ghost %attr(0755,root,root) %{_libexecdir}/m5-x86/qemu-x86_64
%ghost %attr(0755,root,root) %{_libexecdir}/m5-x86/qemu-i386
%{_binfmtdir}/zzzz-m5-x86.conf

%changelog
