import asyncio
import datetime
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
import traceback
import types

_BRIDGE_VER = "v11"
_REMOTE_ID = "16BAC974-F7D5-490F-8DCD-4D336664F3F6"
_LOG_FILE_PATH = None


def _init_log(pairing_path: str):
    global _LOG_FILE_PATH
    try:
        base_dir = os.path.dirname(os.path.abspath(pairing_path))
        _LOG_FILE_PATH = os.path.join(base_dir, "locsp_debug.log")
        with open(_LOG_FILE_PATH, "w", encoding="utf-8") as f:
            f.write("")
    except Exception:
        _LOG_FILE_PATH = os.path.join(os.path.expanduser("~"), "Documents", "locsp_debug.log")


def _log(msg: str):
    ts = datetime.datetime.now().strftime("%H:%M:%S.%f")[:-3]
    line = f"[{ts}] [{_BRIDGE_VER}] {msg}\n"
    if _LOG_FILE_PATH:
        try:
            with open(_LOG_FILE_PATH, "a", encoding="utf-8") as f:
                f.write(line)
        except Exception:
            pass


# 0. Evita PackageNotFoundError quando mancano cartelle .dist-info nel bundle iOS
_orig_metadata_version = importlib.metadata.version


def _safe_metadata_version(distribution_name: str) -> str:
    try:
        return _orig_metadata_version(distribution_name)
    except importlib.metadata.PackageNotFoundError:
        return "1.0.0"


importlib.metadata.version = _safe_metadata_version


# 0b. Polyfill cryptography < 42: aggiunge public_bytes_raw / private_bytes_raw a X25519 e Ed25519
def _patch_cryptography_raw_bytes():
    try:
        from cryptography.hazmat.primitives.serialization import (
            Encoding,
            PublicFormat,
            PrivateFormat,
            NoEncryption,
        )
        from cryptography.hazmat.primitives.asymmetric import x25519, ed25519

        for mod, priv_name in ((x25519, "X25519PrivateKey"), (ed25519, "Ed25519PrivateKey")):
            priv_cls = getattr(mod, priv_name, None)
            if priv_cls is None:
                continue
            priv_inst = priv_cls.generate()
            pub_inst = priv_inst.public_key()
            real_priv_cls = type(priv_inst)
            real_pub_cls = type(pub_inst)

            if not hasattr(real_pub_cls, "public_bytes_raw"):
                setattr(
                    real_pub_cls,
                    "public_bytes_raw",
                    lambda self: self.public_bytes(Encoding.Raw, PublicFormat.Raw),
                )
            if not hasattr(real_priv_cls, "private_bytes_raw"):
                setattr(
                    real_priv_cls,
                    "private_bytes_raw",
                    lambda self: self.private_bytes(Encoding.Raw, PrivateFormat.Raw, NoEncryption()),
                )
    except Exception:
        pass


_patch_cryptography_raw_bytes()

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


class _DummyObject:
    def __init__(self, *a, **kw):
        pass

    def __getattr__(self, name):
        if name.startswith("__") and name.endswith("__"):
            raise AttributeError(name)
        return _DUMMY_OBJ

    def __call__(self, *a, **kw):
        return _DUMMY_OBJ

    def __iter__(self):
        return iter(())

    def __bool__(self):
        return False

    def __getitem__(self, item):
        return _DUMMY_OBJ

    def __or__(self, other):
        return _DUMMY_OBJ

    def __ror__(self, other):
        return _DUMMY_OBJ

    def __mro_entries__(self, bases):
        return (object,)


_DUMMY_OBJ = _DummyObject()


class _DummyModule(types.ModuleType):
    def __getattr__(self, name):
        if name.startswith("__") and name.endswith("__"):
            raise AttributeError(name)
        return _DUMMY_OBJ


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
    if "." not in name:
        _purge_module_tree(name)
    sys.modules[name] = _make_dummy_module(name, attrs)


def _register_stub_if_missing(name: str, attrs: dict = None):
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
_register_stub("sslpsk_pmd3", {"__version__": "1.2.2", "wrap_socket": lambda *a, **kw: a[0] if a else None})
_register_stub("pytun_pmd3", {"__version__": "1.0.0", "TunTapDevice": _DummyTunTapDevice, "IFF_TUN": 1, "IFF_TAP": 2, "IFF_NO_PI": 4096})
_register_stub("apple_compress", {"__version__": "1.0.0", "decompress": lambda data, *a, **kw: data, "compress": lambda data, *a, **kw: data})
_register_stub("lzss", {"__version__": "0.3.9", "decompress": lambda data, *a, **kw: data, "compress": lambda data, *a, **kw: data})
_register_stub("pylzss", {"__version__": "0.3.9", "decompress": lambda data, *a, **kw: data, "compress": lambda data, *a, **kw: data})
_register_stub("lzfse", {"__version__": "0.4.2", "decompress": lambda data, *a, **kw: data, "compress": lambda data, *a, **kw: data})
_register_stub("pylzfse", {"__version__": "0.4.2", "decompress": lambda data, *a, **kw: data, "compress": lambda data, *a, **kw: data})
_register_stub("backports")
_register_stub("backports.zstd", {
    "__version__": "1.8.1",
    "ZstdError": _DummyException,
    "ZstdCompressor": _DUMMY_OBJ,
    "ZstdDecompressor": _DUMMY_OBJ,
    "compress": lambda data, *a, **kw: data,
    "decompress": lambda data, *a, **kw: data,
})
_register_stub("qh3", {"__version__": "1.9.4"})
_register_stub("qh3._hazmat", {"Error": _DummyException})
_register_stub("PIL", {"__version__": "10.4.0"})
_register_stub("PIL.Image", {"Image": _DUMMY_OBJ, "open": lambda *a, **kw: None})
_register_stub("Crypto", {"__version__": "3.20.0"})
_register_stub("Crypto.Cipher")
_register_stub("Crypto.Hash")
_register_stub("Crypto.Util")
_register_stub("Cryptodome", {"__version__": "3.20.0"})
_register_stub("Cryptodome.Cipher")
_register_stub("Cryptodome.Hash")
_register_stub("Cryptodome.Util")
_register_stub("pydantic_core", {"__version__": "2.20.0", "SchemaValidator": _DUMMY_OBJ, "ValidationError": _DummyException})
_register_stub("chardet", {"__version__": "5.2.0", "VERSION": "5.2.0", "detect": lambda b: {"encoding": "utf-8", "confidence": 1.0}})
_register_stub("wcwidth", {"__version__": "0.2.13", "wcwidth": lambda c: 1, "wcswidth": lambda s: len(s)})
_register_stub("usb", {"__version__": "1.2.1"})
_register_stub("usb.core", {"find": lambda *a, **kw: None, "USBError": _DummyException})
_register_stub("usb.util", {"find_descriptor": lambda *a, **kw: None})


class _IOSOptionalCExtFallback(importlib.abc.MetaPathFinder, importlib.abc.Loader):
    _BLOCKED_ROOTS = (
        "PIL", "Crypto", "Cryptodome", "qh3", "apple_compress",
        "lzss", "pylzss", "lzfse", "pylzfse", "pytun_pmd3",
        "psutil", "pydantic_core", "chardet", "sslpsk_pmd3", "usb",
    )

    def find_spec(self, fullname, path, target=None):
        if fullname.endswith(".__version__"):
            return None
        root = fullname.split(".", 1)[0]
        if root in self._BLOCKED_ROOTS:
            return importlib.machinery.ModuleSpec(fullname, self)
        return None

    def create_module(self, spec):
        return _make_dummy_module(spec.name, {"Error": _DummyException})

    def exec_module(self, module):
        pass


sys.meta_path[:] = [f for f in sys.meta_path if not isinstance(f, _IOSOptionalCExtFallback)]
sys.meta_path.insert(0, _IOSOptionalCExtFallback())


_loop = None
_active_lockdown = None
_active_tunnel_cm = None
_active_tunnel = None
_active_rsd = None
_active_dvt_cm = None
_active_dvt = None
_active_loc_sim = None


def _run(val):
    global _loop
    if inspect.isawaitable(val):
        if _loop is None or _loop.is_closed():
            _loop = asyncio.new_event_loop()
            asyncio.set_event_loop(_loop)
        return _loop.run_until_complete(val)
    return val


def _close_all():
    global _active_lockdown, _active_tunnel_cm, _active_tunnel, _active_rsd, _active_dvt_cm, _active_dvt, _active_loc_sim
    for obj in (_active_loc_sim, _active_dvt_cm, _active_dvt, _active_rsd, _active_tunnel_cm, _active_tunnel, _active_lockdown):
        if obj is not None:
            try:
                if hasattr(obj, "__aexit__"):
                    _run(obj.__aexit__(None, None, None))
                elif hasattr(obj, "close"):
                    _run(obj.close())
            except Exception:
                pass
    _active_loc_sim = None
    _active_dvt = None
    _active_dvt_cm = None
    _active_rsd = None
    _active_tunnel = None
    _active_tunnel_cm = None
    _active_lockdown = None


def _locate_and_import_class(class_names: tuple, allow_abstract: bool = False):
    import pymobiledevice3
    pkg_root = os.path.dirname(pymobiledevice3.__file__)
    patterns = [(cname, re.compile(rf"^class\s+{re.escape(cname)}\b", re.MULTILINE)) for cname in class_names]
    last_import_err = None

    for root, _, files in os.walk(pkg_root):
        for fname in files:
            if not fname.endswith(".py"):
                continue
            fpath = os.path.join(root, fname)
            try:
                with open(fpath, "r", encoding="utf-8", errors="ignore") as f:
                    src = f.read()
            except Exception:
                continue

            for cname, pat in patterns:
                if pat.search(src):
                    rel = os.path.relpath(fpath, pkg_root)
                    mod_part = rel[:-3].replace(os.sep, ".")
                    if mod_part.endswith(".__init__"):
                        mod_part = mod_part[:-9]
                    mod_name = f"pymobiledevice3.{mod_part}"
                    try:
                        mod = importlib.import_module(mod_name)
                        if hasattr(mod, cname):
                            cls = getattr(mod, cname)
                            if not allow_abstract and inspect.isabstract(cls):
                                continue
                            return cls
                    except Exception as e:
                        last_import_err = f"{mod_name}.{cname}: {type(e).__name__}: {e}"

    if last_import_err:
        raise RuntimeError(f"Errore import {class_names}: {last_import_err}")
    raise RuntimeError(f"Classe concreta non trovata per {class_names}")


def _open_rsd_from_tunnel(tunnel_cm):
    global _active_tunnel_cm, _active_tunnel, _active_rsd
    RSD = _locate_and_import_class(("RemoteServiceDiscoveryService",))

    if inspect.isawaitable(tunnel_cm):
        tunnel_cm = _run(tunnel_cm)

    if hasattr(tunnel_cm, "__aenter__"):
        _active_tunnel_cm = tunnel_cm
        tunnel_res = _run(tunnel_cm.__aenter__())
    else:
        tunnel_res = tunnel_cm
    _active_tunnel = tunnel_res
    _log(f"Tunnel result: {type(tunnel_res).__name__} -> {repr(tunnel_res)}")

    if isinstance(tunnel_res, tuple) and len(tunnel_res) >= 2:
        rsd_addr, rsd_port = tunnel_res[0], tunnel_res[1]
    else:
        rsd_addr = getattr(tunnel_res, "address", None) or getattr(tunnel_res, "host", None)
        rsd_port = getattr(tunnel_res, "port", None)

    if not rsd_addr or not rsd_port:
        raise RuntimeError(f"Indirizzo RSD non valido: {rsd_addr}:{rsd_port}")

    _log(f"Connecting RSD at {rsd_addr}:{rsd_port}")
    rsd = RSD((rsd_addr, int(rsd_port)))
    if hasattr(rsd, "__aenter__"):
        _run(rsd.__aenter__())
    elif hasattr(rsd, "connect"):
        _run(rsd.connect())
    _active_rsd = rsd
    _log("RSD connected OK")
    return rsd


def _short_tb(exc: Exception) -> str:
    tb = traceback.extract_tb(exc.__traceback__)
    if not tb:
        return ""
    last = tb[-1]
    fname = os.path.basename(last.filename)
    return f" @{fname}:{last.lineno}({last.name})"


def _try_lockdown_rsd(ip: str, pair_record: dict):
    """Percorso Lockdown (62078) -> CoreDeviceProxy -> RSD usando pairingFile.plist."""
    global _active_lockdown
    _log(f"Trying Lockdown on {ip}:62078")
    try:
        from pymobiledevice3.lockdown import create_using_tcp

        lockdown = _run(create_using_tcp(
            hostname=ip,
            pair_record=pair_record,
            autopair=False,
        ))
        _active_lockdown = lockdown
        _log("Lockdown connected OK!")

        CoreDeviceProxy = _locate_and_import_class(("CoreDeviceProxy",))
        if hasattr(CoreDeviceProxy, "create"):
            proxy = _run(CoreDeviceProxy.create(lockdown))
        else:
            proxy = CoreDeviceProxy(lockdown)
            if hasattr(proxy, "connect"):
                _run(proxy.connect())
        _log("CoreDeviceProxy ready -> starting TCP tunnel")

        if hasattr(proxy, "start_tcp_tunnel"):
            return _open_rsd_from_tunnel(proxy.start_tcp_tunnel())
        if hasattr(proxy, "create_tcp_tunnel"):
            return _open_rsd_from_tunnel(proxy.create_tcp_tunnel())
        raise RuntimeError("CoreDeviceProxy non supporta start_tcp_tunnel")
    except Exception as e:
        _log(f"ERROR Lockdown {ip}:62078 -> {type(e).__name__}: {e}")
        _log("TRACEBACK Lockdown:\n" + traceback.format_exc())
        raise RuntimeError(f"{ip}:62078 {type(e).__name__}: {e}{_short_tb(e)}")


def _try_remote_pairing(ip: str):
    """Percorso RemotePairing su 10.7.0.2:49152 + dump di _validate_pairing."""
    RemotePairing = _locate_and_import_class((
        "RemotePairingTunnelService",
        "RemotePairingTcpTunnelService",
    ))

    _log(f"Trying {RemotePairing.__name__} on {ip}:49152 with remote_identifier={_REMOTE_ID}")
    rp = None
    try:
        rp = RemotePairing(remote_identifier=_REMOTE_ID, hostname=ip, port=49152, connect_timeout=4.0)
        _run(rp.connect())
        _log("rp.connect() OK -> starting TCP tunnel")
        return _open_rsd_from_tunnel(rp.start_tcp_tunnel())
    except Exception as e:
        _log(f"ERROR RemotePairing {ip}:49152 -> {type(e).__name__}: {e}")
        if rp is not None:
            for mname in ("_validate_pairing", "_get_remote_pairing_record_filename", "pair"):
                if hasattr(rp, mname):
                    try:
                        _log(f"SOURCE {mname}:\n" + inspect.getsource(getattr(rp, mname)))
                    except Exception:
                        pass
            _log(f"RP attrs: { {k: repr(v)[:120] for k, v in vars(rp).items()} }")
        raise RuntimeError(f"{ip}:49152 {type(e).__name__}: {e}{_short_tb(e)}")


def _open_dvt_and_sim(DvtCls, LocationSimulation, service_provider):
    global _active_dvt_cm
    _log(f"Opening DVT with {DvtCls.__name__}")
    dvt_obj = DvtCls(service_provider)
    if hasattr(dvt_obj, "__aenter__"):
        _active_dvt_cm = dvt_obj
        dvt = _run(dvt_obj.__aenter__())
    else:
        dvt = dvt_obj
        if hasattr(dvt, "connect"):
            _run(dvt.connect())
        elif hasattr(dvt, "perform_handshake"):
            _run(dvt.perform_handshake())

    _log(f"Opening LocationSimulation with {LocationSimulation.__name__}")
    loc_sim = LocationSimulation(dvt)
    if hasattr(loc_sim, "__aenter__"):
        loc_sim = _run(loc_sim.__aenter__())
    _log("DVT + LocationSimulation ready")
    return dvt, loc_sim


def _ensure_connected(pairing_path: str):
    global _active_dvt, _active_loc_sim

    if _active_loc_sim is not None:
        return

    with open(pairing_path, "rb") as f:
        pair_record = plistlib.load(f)

    DvtCls = _locate_and_import_class(("DvtProvider", "DtxServiceProvider", "DvtSecureSocketProxyService", "RemoteServer"))
    LocationSimulation = _locate_and_import_class(("LocationSimulation",))

    errors = []

    # 1. Prova Lockdown 10.7.0.2:62078 (usa direttamente il tuo pairingFile.plist)
    try:
        rsd = _try_lockdown_rsd("10.7.0.2", pair_record)
        dvt, loc_sim = _open_dvt_and_sim(DvtCls, LocationSimulation, rsd)
        _active_dvt = dvt
        _active_loc_sim = loc_sim
        return
    except Exception as e:
        errors.append(str(e))
        _close_all()

    # 2. Prova RemotePairing 10.7.0.2:49152
    try:
        rsd = _try_remote_pairing("10.7.0.2")
        dvt, loc_sim = _open_dvt_and_sim(DvtCls, LocationSimulation, rsd)
        _active_dvt = dvt
        _active_loc_sim = loc_sim
        return
    except Exception as e:
        errors.append(str(e))
        _close_all()

    raise RuntimeError(" | ".join(errors))


def set_location(pairing_path: str, lat: float, lon: float) -> str:
    _init_log(pairing_path)
    _log(f"=== set_location({lat}, {lon}) ===")
    try:
        _ensure_connected(pairing_path)
        if _active_loc_sim is not None:
            if hasattr(_active_loc_sim, "set"):
                _run(_active_loc_sim.set(lat, lon))
            elif hasattr(_active_loc_sim, "simulate_location"):
                _run(_active_loc_sim.simulate_location(lat, lon))
            else:
                return f"ERR [{_BRIDGE_VER}]: Metodo set/simulate_location non trovato"
            _log("set_location OK")
            return "OK"
        return f"ERR [{_BRIDGE_VER}]: Nessuna sessione GPS attiva"
    except Exception as e:
        _log("FATAL set_location:\n" + traceback.format_exc())
        _close_all()
        return f"ERR [{_BRIDGE_VER}]: {type(e).__name__}: {e}"


def clear_location() -> str:
    _log("=== clear_location() ===")
    try:
        if _active_loc_sim is not None:
            if hasattr(_active_loc_sim, "clear"):
                _run(_active_loc_sim.clear())
            elif hasattr(_active_loc_sim, "stop"):
                _run(_active_loc_sim.stop())
        _close_all()
        _log("clear_location OK")
        return "OK"
    except Exception as e:
        _log("FATAL clear_location:\n" + traceback.format_exc())
        _close_all()
        return f"ERR [{_BRIDGE_VER}]: {type(e).__name__}: {e}"