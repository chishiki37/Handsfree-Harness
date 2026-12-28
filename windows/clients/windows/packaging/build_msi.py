#!/usr/bin/env python3
"""Build the Windows installer on Linux, in one command:

    python3 clients/windows/packaging/build_msi.py

Needs Rust with the x86_64-pc-windows-gnu target, mingw-w64, msitools, wixl
0.103 or later, uv and Python 3.13. On Windows use build-msi.ps1 instead: it
bundles python.org's signed Python, this one python-build-standalone's.
Hash-locked packages, exact pins, and no paths of this machine in the result.
"""
import argparse, hashlib, json, os, re, shutil, subprocess, sys, tarfile, tomllib, urllib.request, uuid, zipfile
from pathlib import Path
from xml.sax.saxutils import quoteattr as q

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
TARGET = "x86_64-pc-windows-gnu"
# Bump the version, the release and the checksum (its SHA256SUMS) together.
RUNTIME = "cpython-3.13.18+20261124-x86_64-pc-windows-msvc-install_only_stripped.tar.gz"
RUNTIME_SHA256 = "a455077dd29dd8637b3ab6d745fc0a210d3504a0dd6bd31195ce1e11a81ec9ae"
RUNTIME_URL = "https://github.com/astral-sh/python-build-standalone/releases/download/20261124/" + RUNTIME.replace("+", "%2B")
# The GUIDs identify the app to Windows: keep them, and in step with Handsfree.wxs.
P = dict(name="Handsfree", folder="Handsfree", exe="handsfree-windows.exe", app="handsfree-app.exe", entry="handsfree.cmd",
    cmds=["handsfree.cmd", "handsfree-brain.cmd", "bin/handsfree-brain.cmd"],
    upgrade="8CE23E8A-4ACA-422D-93C7-FC73103F1D20", path_guid="5B0D6E43-2C55-4B7A-9E0E-4C1E8F0B9A21",
    menu_guid="3F6C1B7A-9D2E-4E51-A8C4-6B0F2D9E7C13", desc="Ask about what is on your screen, by voice or typing",
    reg="Software\\Handsfree", msi="Handsfree-{v}-x64.msi", url="https://github.com/walidboulanouar/freefall")
PRUNE_SITE = ["setuptools", "setuptools-*.dist-info", "_distutils_hack", "distutils-precedence.pth", "adodbapi", "isapi",
    "pythonwin", "win32com", "win32comext", "pythoncom.py", "win32/Demos", "win32/test", "win32/scripts", "win32/include",
    "win32/libs", "bin", "pip", "pip-*.dist-info", "README.txt", "PyWin32.chm", "Scripts"]
PRUNE_RT = ["include", "libs", "tcl", "Scripts", "pythonw.exe", "Lib/test", "Lib/idlelib", "Lib/tkinter", "Lib/turtledemo",
    "Lib/turtle.py", "Lib/ensurepip", "Lib/pydoc_data", "Lib/EXTERNALLY-MANAGED", "DLLs/_test*.pyd", "DLLs/_ctypes_test.pyd",
    "DLLs/_tkinter.pyd", "DLLs/tcl86t.dll", "DLLs/tk86t.dll", "DLLs/zlib1.dll"]
WIN32_KEEP = {"win32api.pyd", "win32job.pyd", "_win32sysloader.pyd"}

def run(*a, **k):
    print("+", " ".join(map(str, a))[:200], flush=True)
    return subprocess.run(list(map(str, a)), check=True, **k)

def prune(root, patterns):
    gone = []
    for pat in patterns:
        for p in root.glob(pat):
            shutil.rmtree(p) if p.is_dir() else p.unlink()
            gone.append(p.name)
    return gone

def client():
    """The client, with the C runtime linked in and this machine's paths mapped away."""
    home = Path(os.environ.get("CARGO_HOME") or Path.home() / ".cargo")
    sysroot = subprocess.check_output(["rustc", "--print", "sysroot"], text=True).strip()
    env = os.environ | {"RUSTFLAGS": f"-C target-feature=+crt-static --remap-path-prefix={ROOT}=handsfree "
        f"--remap-path-prefix={home}=cargo --remap-path-prefix={sysroot}=rust"}
    env.setdefault("CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER", "x86_64-w64-mingw32-gcc")
    run("cargo", "build", "--locked", "--release", "--target", TARGET, "--manifest-path", ROOT / "clients/Cargo.toml",
        "-p", "handsfree-windows", "--bin", "handsfree-windows", "--bin", "handsfree-app", env=env)
    exe = ROOT / "clients/target" / TARGET / "release" / P["exe"]
    for name in (P["exe"], P["app"]): run(sys.executable, ROOT / "scripts/ci/check_msi.py", "imports", exe.with_name(name))
    return exe

# Microsoft's own loader of WebView2, for the Home window. It comes with the
# webview2-com-sys crate, which Cargo.lock pins; checked again here.
LOADER_SHA256 = "86545b66cdb0603bc26b626fb9ad610cb6e71f28d468f5ea66df23b03dda96d5"

def ship_app(release, bin):
    """The app and its loader, next to the terminal client."""
    shutil.copyfile(release / P["app"], bin / P["app"])
    dll = next(release.glob("build/webview2-com-sys*/**/x64/WebView2Loader.dll"))
    assert hashlib.sha256(dll.read_bytes()).hexdigest() == LOADER_SHA256, "not the WebView2 loader expected"
    shutil.copyfile(dll, bin / dll.name)

def runtime(out):
    archive = out / RUNTIME
    if not archive.exists():
        print("downloading", RUNTIME, flush=True)
        urllib.request.urlretrieve(RUNTIME_URL, archive)
    if hashlib.sha256(archive.read_bytes()).hexdigest() != RUNTIME_SHA256:
        archive.unlink(); raise SystemExit("the Python archive does not match its checksum; deleted it")
    shutil.rmtree(out / "runtime", ignore_errors=True)
    with tarfile.open(archive) as t: t.extractall(out / "runtime", filter="data")
    return out / "runtime/python"

def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out", type=Path, default=HERE / "out"); ap.add_argument("--host-python", default="python3.13")
    a = ap.parse_args(); root, pack, out = ROOT, HERE, a.out.resolve(); out.mkdir(parents=True, exist_ok=True)
    exe, python = client(), runtime(out)
    version = tomllib.loads((root / "pyproject.toml").read_text())["project"]["version"]
    stage = out / "stage"; shutil.rmtree(stage, ignore_errors=True)
    (stage / "bin").mkdir(parents=True); (stage / "brain").mkdir()
    # 1. client and launchers (CRLF: cmd can miss a goto label in LF-only files)
    shutil.copyfile(exe, stage / "bin" / P["exe"]); ship_app(exe.parent, stage / "bin")
    for c in P["cmds"]:
        t = (pack / c).read_bytes(); t.decode("ascii")
        (stage / c).write_bytes(re.sub(rb"\r?\n", b"\r\n", t))
    shutil.copyfile(root / "LICENSE", stage / "LICENSE.txt"); shutil.copyfile(pack / "NOTICES.txt", stage / "NOTICES.txt")
    # 2. runtime, without what the engine never runs; the ._pth file is the whole sys.path
    py = stage / "brain/python"; shutil.copytree(python, py)
    print("runtime left out:", ", ".join(prune(py, PRUNE_RT)))
    site = py / "Lib/site-packages"; shutil.rmtree(site); site.mkdir()
    dll = next(py.glob("python3[0-9]*.dll")); minor = dll.stem.removeprefix("python3")
    (py / f"{dll.stem}._pth").write_bytes(b"Lib\r\nDLLs\r\n.\r\nLib\\site-packages\r\nimport site\r\n")
    host = subprocess.check_output([a.host_python, "-c", "import sys;print(sys.version_info[1])"], text=True).strip()
    assert host == minor, f"host Python 3.{host}, runtime 3.{minor}"
    # 3. locked wheels for Windows, then the package itself
    lock = root / "scripts/brain-lock-windows.txt"; report = out / "pip-report.json"
    run(sys.executable, root / "scripts/dmg_brain.py", "check-lock", "--target", "windows")
    env = {k: v for k, v in os.environ.items() if not k.startswith("PIP_")} | {"PIP_CONFIG_FILE": os.devnull, "PIP_NO_INPUT": "1"}
    if "PIP_CERT" in os.environ: env["PIP_CERT"] = os.environ["PIP_CERT"]
    run(a.host_python, "-I", "-m", "pip", "install", "--disable-pip-version-check", "--no-cache-dir", "--no-compile", "--no-deps",
        "--require-hashes", "--only-binary", ":all:", "--platform", "win_amd64", "--python-version", f"3.{minor}",
        "--implementation", "cp", "--index-url", "https://pypi.org/simple", "-r", lock, "--target", site, "--report", report, "-q", env=env)
    run(sys.executable, root / "scripts/dmg_brain.py", "check-report", "--target", "windows", "--report", report)
    wheels = out / "wheel"; shutil.rmtree(wheels, ignore_errors=True)
    clean = out / "src"; shutil.rmtree(clean, ignore_errors=True); clean.mkdir()
    for f in ("pyproject.toml", "README.md", "LICENSE"): shutil.copyfile(root / f, clean / f)
    shutil.copytree(root / "src", clean / "src", ignore=shutil.ignore_patterns("__pycache__", "*.egg-info", ".DS_Store"))
    run("uv", "build", "-q", "--wheel", "--python", a.host_python, "-o", wheels, clean)
    whl = next(wheels.glob("handsfree-*.whl")); assert whl.name.endswith("py3-none-any.whl")
    zipfile.ZipFile(whl).extractall(site)
    gone = prune(site, PRUNE_SITE)
    for p in [*(site / "win32").glob("*.pyd"), *(site / "win32").glob("*.exe"), *(site / "win32").glob("*.dll")]:
        if p.name not in WIN32_KEEP: p.unlink(); gone.append(p.name)
    for p in (site / "pywin32_system32").glob("pythoncom*.dll"): p.unlink(); gone.append(p.name)
    assert "pythonwin" in gone, "pywin32's layout changed"
    for p in site.rglob("direct_url.json"): p.unlink()
    for p in list(py.rglob("__pycache__")): shutil.rmtree(p)
    run(a.host_python, "-I", "-B", "-m", "compileall", "-f", "-q", "-j", "0", "--invalidation-mode", "unchecked-hash",
        "-s", py, "-p", "brain/python", py / "Lib")
    # 4. nothing may name this machine
    needles = [str(x).encode() for x in (root, out, Path.home())]
    own = [*(stage / "bin").iterdir(), *(site / "handsfree").rglob("*")]
    bad = [p for p in stage.rglob("*") if p.is_file() and any(n in p.read_bytes() for n in (needles if p in own else needles[:2]))]
    assert not bad, f"build paths in {bad}"
    # 5. MSI (wixl's license page reads License.rtf from the -I folder)
    body = (root / "LICENSE").read_text("ascii").replace("\\", "\\\\").replace("{", "\\{").replace("}", "\\}").replace("\n", "\\par\r\n")
    rtf = out / "License.rtf"; rtf.write_text("{\\rtf1\\ansi\\deff0{\\fonttbl{\\f0 Tahoma;}}\\f0\\fs16 " + body + "}", newline="")
    ns, ids, n = uuid.UUID(P["upgrade"]), [], 0
    def tree(d, ind):
        nonlocal n; s = ""
        for p in sorted(d.iterdir()):
            rel = p.relative_to(stage).as_posix(); n += 1; k = n
            if p.is_dir(): s += f'{ind}<Directory Id="d{k}" Name={q(p.name)}>\n{tree(p, ind + " ")}{ind}</Directory>\n'
            else:
                ids.append(f"c{k}"); g = str(uuid.uuid5(ns, rel)).upper()
                s += f'{ind}<Component Id="c{k}" Guid="{g}" Win64="yes"><File Id="f{k}" Name={q(p.name)} Source={q(str(p))} KeyPath="yes"/></Component>\n'
        return s
    files = tree(stage, "      ")
    product = str(uuid.uuid5(ns, hashlib.sha256("".join(sorted(hashlib.sha256(p.read_bytes()).hexdigest() for p in stage.rglob("*") if p.is_file())).encode()).hexdigest())).upper()
    refs = "\n".join(f'      <ComponentRef Id="{i}"/>' for i in [*ids, "PathEntry", "StartMenuEntry"])
    links = f'    <Property Id="ARPURLINFOABOUT" Value="{P["url"]}"/>\n    <Property Id="ARPHELPLINK" Value="{P["url"]}/issues"/>\n'
    wxs = out / "installer.wxs"; wxs.write_text(f'''<?xml version="1.0" encoding="utf-8"?>
<Wix xmlns="http://schemas.microsoft.com/wix/2006/wi">
  <Product Id="{product}" Name={q(P["name"])} Manufacturer="Handsfree" Version="{version}" Language="1033" UpgradeCode="{P["upgrade"]}">
    <Package InstallerVersion="500" Compressed="yes" InstallScope="perMachine" Description={q(P["name"])}/>
    <MajorUpgrade DowngradeErrorMessage={q("A newer version of " + P["name"] + " is already installed.")}/>
    <Media Id="1" Cabinet="files.cab" EmbedCab="yes"/>
    <Icon Id="Handsfree.ico" SourceFile={q(str(pack / "handsfree.ico"))}/>
    <Property Id="ARPPRODUCTICON" Value="Handsfree.ico"/>
    <Directory Id="TARGETDIR" Name="SourceDir">
     <Directory Id="ProgramFiles64Folder">
      <Directory Id="INSTALLFOLDER" Name={q(P["folder"])}>
{files}      <Component Id="PathEntry" Guid="{P["path_guid"]}" Win64="yes">
        <CreateFolder/>
      </Component>
      </Directory>
     </Directory>
     <Directory Id="ProgramMenuFolder">
      <Component Id="StartMenuEntry" Guid="{P["menu_guid"]}" Win64="yes">
        <Shortcut Id="HandsfreeStart" Name={q(P["name"])} Description={q(P["desc"])} Target="[INSTALLFOLDER]bin\\{P["app"]}" WorkingDirectory="INSTALLFOLDER" Icon="Handsfree.ico" IconIndex="0"/>
        <Shortcut Id="HandsfreeTerminal" Name={q(P["name"] + " (terminal)")} Description="Handsfree in a terminal window" Target="[INSTALLFOLDER]{P["entry"]}" WorkingDirectory="INSTALLFOLDER" Icon="Handsfree.ico" IconIndex="0"/>
        <RegistryValue Root="HKCU" Key={q(P["reg"])} Name="StartMenuEntry" Type="integer" Value="1" KeyPath="yes"/>
      </Component>
     </Directory>
    </Directory>
    <Feature Id="Main" Title={q(P["name"])} Level="1">
{refs}
    </Feature>
{links}    <UIRef Id="WixUI_Minimal"/>
    <CustomAction Id="SetExitText" Property="WIXUI_EXITDIALOGOPTIONALTEXT" Value={q(P["name"] + " is installed in [INSTALLFOLDER]. Start it from the Start menu: " + P["name"] + ".")}/>
    <InstallUISequence><Custom Action="SetExitText" After="CostFinalize"/></InstallUISequence>
  </Product>
</Wix>
''')
    msi = out / P["msi"].format(v=version); msi.unlink(missing_ok=True)
    run("wixl", "-a", "x64", "--ext", "ui", "-I", out, "-o", msi, wxs, cwd=out)
    # wixl has no <Environment>: add the table and its two standard actions, what
    # WiX writes for Action="set" Part="last" Permanent="no" System="yes".
    idt = out / "Environment.idt"
    idt.write_bytes(b"Environment\tName\tValue\tComponent_\r\ns72\tl255\tL255\ts72\r\nEnvironment\tEnvironment\r\n"
                    b"HandsfreePath\t=-*PATH\t[~];[INSTALLFOLDER]bin\tPathEntry\r\n")
    run("msibuild", msi, "-i", idt)
    for action, at in (("RemoveEnvironmentStrings", 3300), ("WriteEnvironmentStrings", 5200)):
        run("msibuild", msi, "-q", f"INSERT INTO `InstallExecuteSequence` (`Action`, `Sequence`) VALUES ('{action}', {at})")
    # A rebuild keeps the version, so it must replace an installed copy of the same version
    # too (VersionMax inclusive, 512) instead of listing the app twice.
    # Attributes is part of the key, so the row is replaced, not updated.
    run("msibuild", msi, "-q", "DELETE FROM `Upgrade` WHERE `ActionProperty` = 'WIX_UPGRADE_DETECTED'")
    run("msibuild", msi, "-q", "INSERT INTO `Upgrade` (`UpgradeCode`, `VersionMax`, `Attributes`, `ActionProperty`) "
        f"VALUES ('{{{P['upgrade']}}}', '{version}', 513, 'WIX_UPGRADE_DETECTED')")
    print("built", msi, msi.stat().st_size, "sha256", hashlib.sha256(msi.read_bytes()).hexdigest())

if __name__ == "__main__":
    main()
