import asyncio
import importlib
import importlib.abc
import importlib.machinery
import importlib.metadata
import inspect
import os
import platform
import plistlib
import re
import socket
import sys
import sysconfig
import types

_BRIDGE_VER = "v4"

# 0. Evita PackageNotFoundError quando mancano cartelle .dist-info nel bundle iOS
_orig_metadata_version = importlib.metadata.version


def _safe_metadata_version(distribution_name: str) -> str:
    try:
        return _orig_metadata_version(distribution_name)
    except importlib.metadata.PackageNotFoundError:
        return "1.0.0"


importlib.metadata.version = _safe_metadata_version

# 1. Pre-inizializza sysconfig PRIMA di cambiare sys.platform in 'darwin'
_orig_platform = sys.platform
_multiarch = getattr(sys.implementation, "_multiarch", "arm64-iphoneos")
_abiflags = getattr(sys, "abiflags", "")
_real_sysconfig_name = f"_sysconfigdata_{_abiflags}_{_orig_platform}_{_multiarch}"
_darwin_sysconfig_name = f"_sysconfigdata_{_abiflags}_darwin_{_multiarch}"

try:
    sysconfig.get_config_vars()
except Exception:
    pass

try:
    _real_sc_mod = importlib.import_module(_real_sysconfig_name)
    sys.modules[_darwin_sysconfig_name] = _real_sc_mod
except Exception:
    _fallback_sc = types.ModuleType(_darwin_sysconfig_name)
    _fallback_sc.build_time_vars = {}
    sys.modules[_darwin_sysconfig_name] = _fallback_sc

# 2. Maschera iOS come macOS ('darwin')
if sys.platform == "ios":
    sys.platform = "darwin"
platform.system = lambda: "Darwin"


class _DummyException(Exception):
    pass


class _DummyMeta(type):
    def __getattr__(cls, name):
        if name.startswith("__") and name.endswith("__"):
            raise AttributeError(name)
        return _DummyClass


class _DummyClass(metaclass=_DummyMeta):
    def __init__(self, *a, **kw):
        pass

    def __getattr__(self, name):
        if name.startswith("__") and name.endswith("__"):
            raise AttributeError(name)
        return _DummyClass

    def __call__(self, *a, **kw):
        return self

    def __iter__(self):
        return iter(())


class _DummyModule(types.ModuleType):
    def __getattr__(self, name):
        if name.startswith("__") and name.endswith("__"):
            raise AttributeError(name)
        return _DummyClass


class _DummyTunTapDevice:
    def __init__(self, *a, **kw):
        self.name = "utun0"
        self.mtu = 1500
    def close(self):
        pass


def _make_dummy_module(name: str, attrs: dict = None) -> types.ModuleType:
    mod = _DummyModule(name)
    mod.__path__ = []
    mod.__file__ = f"<ios-stub:{name}>"
    mod.__version__ = "1.0.0"
    if attrs:
        for k, v in attrs.items():
            setattr(mod, k, v)
    return mod


def _purge_module_tree(prefix: str):
    for mod_name in list(sys.modules.keys()):
        if mod_name == prefix or mod_name.startswith(prefix + "."):
            sys.modules.pop(mod_name, None)


def _register_stub(name: str, attrs: dict = None):
    """Pulisce eventuali moduli già caricati e forza lo stub."""
    if "." not in name:
        _purge_module_tree(name)
    sys.modules[name] = _make_dummy_module(name, attrs)


def _register_stub_if_missing(name: str, attrs: dict = None):
    """Inietta lo stub SOLO se il modulo stdlib reale non è presente."""
    if name in sys.modules:
        return
    try:
        importlib.import_module(name)
    except Exception:
        sys.modules[name] = _make_dummy_module(name, attrs)


# 3. Stub per moduli stdlib POSIX/macOS assenti o vietati su iOS
for _std_mod in (
    "_posixsubprocess",
    "_scproxy",
    "termios",
    "tty",
    "pty",
    "resource",
    "grp",
    "pwd",
    "readline",
    "_multiprocessing",
    "syslog",
    "_curses",
):
    attrs = {}
    if _std_mod == "_posixsubprocess":
        attrs["fork_exec"] = lambda *a, **kw: (_ for _ in ()).throw(OSError("fork_exec non supportato su iOS"))
    elif _std_mod == "_scproxy":
        attrs["_get_proxy_settings"] = lambda: {}
        attrs["_get_proxies"] = lambda: {}
    elif _std_mod == "termios":
        attrs["tcgetattr"] = lambda fd: [0, 0, 0, 0, 0, 0, []]
        attrs["tcsetattr"] = lambda *a, **kw: None
        attrs["TCSANOW"] = 0
        attrs["ECHO"] = 8
        attrs["ICANON"] = 2
    elif _std_mod == "pwd":
        attrs["getpwuid"] = lambda uid: ("mobile", "x", uid, uid, "", "/var/mobile", "/bin/sh")
        attrs["getpwnam"] = lambda name: ("mobile", "x", 501, 501, "", "/var/mobile", "/bin/sh")
    elif _std_mod == "grp":
        attrs["getgrgid"] = lambda gid: ("mobile", "x", gid, [])
        attrs["getgrnam"] = lambda name: ("mobile", "x", 501, [])
    elif _std_mod == "syslog":
        attrs["syslog"] = lambda *a, **kw: None
        attrs["openlog"] = lambda *a, **kw: None
        attrs["closelog"] = lambda *a, **kw: None
        attrs["LOG_INFO"] = 6
        attrs["LOG_ERR"] = 3
    _register_stub_if_missing(_std_mod, attrs)

# 4. Stub forzati per pacchetti con estensioni C desktop assenti/rotte su iOS
_register_stub("psutil", {
    "__version__": "5.9.8",
    "Process": lambda *a, **kw: None,
    "process_iter": lambda *a, **kw: [],
    "pid_exists": lambda *a, **kw: False,
    "net_if_addrs": lambda *a, **kw: {},
})
_register_stub("psutil._psutil_osx")
_register_stub("psutil._psutil_posix")

_register_stub("sslpsk_pmd3", {
    "__version__": "1.2.2",
    "wrap_socket": lambda *a, **kw: a[0] if a else None,
})
_register_stub("pytun_pmd3", {
    "__version__": "1.0.0",
    "TunTapDevice": _DummyTunTapDevice,
    "IFF_TUN": 1,
    "IFF_TAP": 2,
    "IFF_NO_PI": 4096,
})
_register_stub("apple_compress", {
    "__version__": "1.0.0",
    "decompress": lambda data, *a, **kw: data,
    "compress": lambda data, *a, **kw: data,
})
_register_stub("lzss", {
    "__version__": "